import CoreGraphics
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive

private actor DualSideConcurrencyProbe {
    private var inFlight = 0
    private(set) var maxConcurrent = 0
    private(set) var readCounts: [UUID: Int] = [:]
    private var waiting: CheckedContinuation<Void, Never>?

    func enter(versionID: UUID, waitForPeer: Bool) async {
        readCounts[versionID, default: 0] += 1
        inFlight += 1
        if inFlight > maxConcurrent {
            maxConcurrent = inFlight
        }
        if waitForPeer {
            if inFlight >= 2 {
                waiting?.resume()
                waiting = nil
            } else {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if inFlight >= 2 {
                        continuation.resume()
                    } else {
                        waiting = continuation
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            await self.releaseIfWaiting()
                        }
                    }
                }
            }
        }
    }

    func leave() {
        inFlight = max(0, inFlight - 1)
    }

    private func releaseIfWaiting() {
        waiting?.resume()
        waiting = nil
    }

    func count(for versionID: UUID) -> Int {
        readCounts[versionID, default: 0]
    }
}

private actor SuspendGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if released {
                cont.resume()
            } else {
                continuation = cont
            }
        }
    }

    func open() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@Suite("Comparison coordinator, caches, and concurrent loading")
struct DriveComparisonSessionTests {
    private static func makeTinyImage() -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        return context.makeImage()
    }

    // MARK: - Bounded Cache Tests

    @Test func textCacheEnforcesByteBudgetAndLRUEviction() {
        var cache = DriveComparisonTextCache(maxBytes: 10)
        let k1 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let k2 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let k3 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let oversized = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)

        cache.insert("aaaa", forKey: k1)
        cache.insert("bbbb", forKey: k2)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)

        // Touch k1 so k2 becomes the least recently used entry.
        #expect(cache.value(forKey: k1) == "aaaa")

        // Inserting k3 (4 bytes) exceeds 10 bytes and must evict k2, keeping k1 and k3.
        cache.insert("cccc", forKey: k3)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)
        #expect(cache.value(forKey: k2) == nil)
        #expect(cache.value(forKey: k1) == "aaaa")
        #expect(cache.value(forKey: k3) == "cccc")

        // Entry larger than the total budget is rejected without evicting valid entries.
        cache.insert(String(repeating: "x", count: 11), forKey: oversized)
        #expect(cache.value(forKey: oversized) == nil)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)

        cache.clear()
        #expect(cache.count == 0)
        #expect(cache.totalBytes == 0)
    }

    @Test func diffCacheEnforcesEntryCapAndLRUEviction() throws {
        var cache = DriveComparisonDiffCache(maxEntries: 2)
        let d1 = try DriveSideBySideDiff(left: "a\n", right: "b\n")
        let d2 = try DriveSideBySideDiff(left: "c\n", right: "d\n")
        let d3 = try DriveSideBySideDiff(left: "e\n", right: "f\n")

        let k1 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())
        let k2 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())
        let k3 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())

        cache.insert(d1, forKey: k1)
        cache.insert(d2, forKey: k2)
        #expect(cache.count == 2)

        // Access k1 so k2 becomes LRU.
        #expect(cache.value(forKey: k1)?.rows == d1.rows)

        cache.insert(d3, forKey: k3)
        #expect(cache.count == 2)
        #expect(cache.value(forKey: k2) == nil)
        #expect(cache.value(forKey: k1)?.rows == d1.rows)
        #expect(cache.value(forKey: k3)?.rows == d3.rows)

        cache.clear()
        #expect(cache.count == 0)
    }

    // MARK: - Manifest Indexing Tests

    @Test @MainActor func finderUpdateManifestIndexingAndFiltering() async throws {
        let incomingDir = try DriveTestDirectory()
        let libraryDir = try DriveTestDirectory()
        defer { incomingDir.cleanUp(); libraryDir.cleanUp() }

        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Docs", parent: nil)
        let existing = try await DriveFiles.text("v1", named: "Notes.txt", parent: folder, catalog: catalog, storage: libraryDir.disk)
        var updatedCatalog = existing.catalog
        _ = try updatedCatalog.createFolder(named: "Clash", parent: folder)

        let root = incomingDir.root.appendingPathComponent("Docs")
        _ = try incomingDir.file("Docs/Notes.txt", bytes: Data("v2".utf8))
        _ = try incomingDir.file("Docs/Sub/Readme.md", bytes: Data("hello".utf8))
        _ = try incomingDir.file("Docs/Clash", bytes: Data("file-vs-folder".utf8))

        let plan = try await DriveFinderUpdate.compare([root], into: nil, catalog: updatedCatalog)
        let session = DriveComparisonSession()
        session.configure(for: .finderUpdate(plan))

        #expect(session.finderRows.count == plan.rows.count)
        #expect(session.finderRowByID.count == plan.rows.count)
        #expect(session.finderPathByID.count == plan.rows.count)
        #expect(session.finderAdditions == plan.additions)
        #expect(session.finderSelectable == plan.selectable)
        #expect(session.finderSelected == plan.additions)
        #expect(session.activeFinderRow?.action == .version)
        #expect(session.visibleFinderRows.count == plan.rows.count)

        for row in plan.rows {
            #expect(session.finderPath(for: row.id) == plan.path(of: row))
            #expect(session.finderRowByID[row.id]?.id == row.id)
        }

        session.finderFilter = "readme"
        #expect(session.visibleFinderRows.count == 1)
        #expect(session.visibleFinderRows.first?.item.name == "Readme.md")

        session.finderFilter = ""
        #expect(session.visibleFinderRows.count == plan.rows.count)

        if let readmeRow = plan.rows.first(where: { $0.item.name == "Readme.md" }) {
            session.activeFinderRowID = readmeRow.id
            #expect(session.activeFinderRow?.id == readmeRow.id)
        }
    }

    @Test @MainActor func offlineConflictsManifestIndexing() {
        let firstItem = DriveItem(name: "Report.txt", kind: .file, versions: [DriveVersion(size: 10, blocks: [])])
        let secondItem = DriveItem(name: "Budget.csv", kind: .file, versions: [DriveVersion(size: 20, blocks: [])])
        let c1 = DriveConflictItem(
            id: firstItem.id,
            relativePath: "Work/Report.txt",
            reason: .concurrentEdit,
            localItem: firstItem,
            remoteItem: firstItem
        )
        let c2 = DriveConflictItem(
            id: secondItem.id,
            relativePath: "Finance/Budget.csv",
            reason: .nameCollision,
            localItem: secondItem,
            remoteItem: secondItem
        )

        let session = DriveComparisonSession()
        session.configure(for: .offlineConflicts([c1, c2]))

        #expect(session.conflictByID.count == 2)
        #expect(session.conflictByID[c1.id] == c1)
        #expect(session.conflictByID[c2.id] == c2)
        #expect(session.resolutions[c1.id] == .keepBoth)
        #expect(session.resolutions[c2.id] == .keepBoth)
        #expect(session.activeConflictRecord?.id == c1.id)

        session.activeConflictID = c2.id
        #expect(session.activeConflictRecord?.id == c2.id)
    }

    @Test @MainActor func serverRollbackManifestIndexingAndFiltering() {
        let missing = DriveItem(name: "Alpha.txt", kind: .file, versions: [DriveVersion(size: 12, blocks: [])])
        let outdated = DriveItem(name: "Beta.txt", kind: .file, versions: [DriveVersion(size: 24, blocks: [])])
        let lost = DriveItem(name: "Gamma.txt", kind: .file, versions: [DriveVersion(size: 36, blocks: [])])
        let serverState = DriveV3State(sequence: 1, rev: nil, entries: [:], hashes: [:])
        let plan = DriveRepair(
            missing: [missing],
            lost: [lost],
            outdated: [outdated],
            catalog: DriveCatalog(revision: 2, items: [missing.id: missing, outdated.id: outdated]),
            server: serverState,
            localRevision: 2,
            localCatalog: DriveCatalog(revision: 2, items: [missing.id: missing, outdated.id: outdated, lost.id: lost])
        )

        let session = DriveComparisonSession()
        session.configure(for: .serverRollback(plan))

        #expect(session.allRollbackRows.map(\.kind) == [.missing, .outdated, .lost])
        #expect(session.rollbackRowByID.count == 3)
        #expect(session.rollbackMissingIDs == [missing.id])
        #expect(session.rollbackSelectableIDs == [missing.id, outdated.id])
        #expect(session.rollbackSelected == [missing.id, outdated.id])
        #expect(session.activeRollbackRow?.id == missing.id)
        #expect(session.visibleRollbackRows.count == 3)

        session.rollbackFilter = "beta"
        #expect(session.visibleRollbackRows.map(\.id) == [outdated.id])

        session.rollbackFilter = ""
        #expect(session.visibleRollbackRows.count == 3)

        session.activeRollbackID = lost.id
        #expect(session.activeRollbackRow?.kind == .lost)
    }

    // MARK: - Scrub Settlement Tests

    @Test @MainActor func scrubSettlementCommitsOnDwellAndDragEndWithoutIntermediateThrashing() async {
        let session = DriveComparisonSession(scrubDwellDuration: .milliseconds(40))

        // Rapid drag across intermediate ticks updates only the live visual playhead.
        session.updateScrubIndex(1, count: 10)
        session.updateScrubIndex(3, count: 10)
        session.updateScrubIndex(6, count: 10)
        #expect(session.displayedVersionIndex(count: 10) == 6)
        #expect(session.committedVersionIndex(count: 10) == 0)

        // Dwelling past 40 ms commits the settled revision once.
        try? await Task.sleep(for: .milliseconds(90))
        #expect(session.committedVersionIndex(count: 10) == 6)

        // Drag-end commits immediately without waiting for the dwell timer.
        session.updateScrubIndex(8, count: 10)
        #expect(session.committedVersionIndex(count: 10) == 6)
        session.endScrub(at: 9, count: 10)
        #expect(session.committedVersionIndex(count: 10) == 9)
        #expect(session.scrubbingVersionIndex == nil)

        // Arrow key step commits immediately and cancels any pending dwell timer.
        session.updateScrubIndex(2, count: 10)
        #expect(session.stepVersion(by: -1, count: 10))
        #expect(session.committedVersionIndex(count: 10) == 8)
        try? await Task.sleep(for: .milliseconds(90))
        #expect(session.committedVersionIndex(count: 10) == 8)
    }

    // MARK: - Concurrent Loading, Caching, and Cancellation Tests

    @Test @MainActor func concurrentDualSideTextLoadingAndVersionHistoryCacheReuse() async {
        let probe = DualSideConcurrencyProbe()
        let v1 = DriveVersion(size: 5, blocks: [])
        let v2 = DriveVersion(size: 5, blocks: [])
        let current = DriveVersion(size: 7, blocks: [])
        let payloads: [UUID: String] = [
            v1.id: "one\n",
            v2.id: "two\n",
            current.id: "current\n"
        ]

        let session = DriveComparisonSession(
            textReader: { version, _, _ in
                let waitForPeer = version.id == v1.id || version.id == current.id
                await probe.enter(versionID: version.id, waitForPeer: waitForPeer)
                defer { Task { await probe.leave() } }
                return payloads[version.id] ?? ""
            }
        )

        let readable = DriveNoContents()
        let target1 = DriveComparisonTarget(
            id: "vh-v1-current",
            fileName: "Doc.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Revision v1",
            leftVersion: v1,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Current",
            rightVersion: current,
            rightReadable: readable,
            rightStorageIdentity: .primaryStorage
        )

        await session.loadComparison(for: target1)
        #expect(await probe.maxConcurrent == 2)
        #expect(await probe.count(for: v1.id) == 1)
        #expect(await probe.count(for: current.id) == 1)
        #expect(session.loadedTargetID == target1.id)
        if case .text(let diff) = session.contentState {
            #expect(diff.insertions == 1)
            #expect(diff.removals == 1)
        } else {
            Issue.record("Expected text diff contentState")
        }

        // Switching to v2 vs current must reuse cached `current` with zero redundant reads.
        let target2 = DriveComparisonTarget(
            id: "vh-v2-current",
            fileName: "Doc.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Revision v2",
            leftVersion: v2,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Current",
            rightVersion: current,
            rightReadable: readable,
            rightStorageIdentity: .primaryStorage
        )
        await session.loadComparison(for: target2)
        #expect(await probe.count(for: v2.id) == 1)
        #expect(await probe.count(for: current.id) == 1)

        // Revisiting v1 vs current hits the diff cache with zero additional storage reads.
        await session.loadComparison(for: target1)
        #expect(await probe.count(for: v1.id) == 1)
        #expect(await probe.count(for: current.id) == 1)
        #expect(session.cachedDiffCount == 2)
        #expect(session.cachedTextCount == 3)

        // Resetting clears all caches.
        session.reset()
        #expect(session.cachedTextCount == 0)
        #expect(session.cachedTextBytes == 0)
        #expect(session.cachedDiffCount == 0)
    }

    @Test @MainActor func concurrentDualSideThumbnailLoading() async throws {
        let probe = DualSideConcurrencyProbe()
        let leftVersion = DriveVersion(size: 512, blocks: [])
        let rightVersion = DriveVersion(size: 768, blocks: [])
        let sampleImage = try #require(Self.makeTinyImage())

        let session = DriveComparisonSession(
            thumbnailLoader: { version, _, _ in
                await probe.enter(versionID: version.id, waitForPeer: true)
                defer { Task { await probe.leave() } }
                return sampleImage
            }
        )

        let readable = DriveNoContents()
        let target = DriveComparisonTarget(
            id: "binary-dual",
            fileName: "Photo.png",
            fileExtension: "png",
            contentType: .png,
            isFolder: false,
            canEditText: false,
            leftTitle: "Left",
            leftVersion: leftVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: rightVersion,
            rightReadable: readable,
            rightStorageIdentity: .remoteStorage
        )

        await session.loadComparison(for: target)
        #expect(await probe.maxConcurrent == 2)
        if case .binary(let leftImg, let rightImg) = session.contentState {
            #expect(leftImg != nil)
            #expect(rightImg != nil)
        } else {
            Issue.record("Expected binary contentState")
        }
    }

    @Test @MainActor func supersededLoadCancellationDoesNotOverwriteNewerState() async {
        let slowGate = SuspendGate()
        let slowVersion = DriveVersion(size: 4, blocks: [])
        let fastVersion = DriveVersion(size: 4, blocks: [])

        let session = DriveComparisonSession(
            textReader: { version, _, _ in
                if version.id == slowVersion.id {
                    await slowGate.wait()
                    try Task.checkCancellation()
                    return "stale\n"
                }
                return "fresh\n"
            }
        )

        let readable = DriveNoContents()
        let slowTarget = DriveComparisonTarget(
            id: "slow-target",
            fileName: "Slow.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Left",
            leftVersion: slowVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: nil,
            rightReadable: nil,
            rightStorageIdentity: .primaryStorage
        )
        let fastTarget = DriveComparisonTarget(
            id: "fast-target",
            fileName: "Fast.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Left",
            leftVersion: fastVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: nil,
            rightReadable: nil,
            rightStorageIdentity: .primaryStorage
        )

        let slowTask = Task { @MainActor in
            await session.loadComparison(for: slowTarget)
        }
        await Task.yield()

        // Newer load starts and completes while slowTask is still suspended.
        await session.loadComparison(for: fastTarget)
        #expect(session.loadedTargetID == fastTarget.id)

        // Even if slowTask is released (cancelled or uncancelled), generation fencing prevents stale overwrite.
        slowTask.cancel()
        await slowGate.open()
        await slowTask.value

        #expect(session.loadedTargetID == fastTarget.id)
        if case .text(let diff) = session.contentState {
            #expect(diff.rows.first?.leftText == "fresh")
        } else {
            Issue.record("Expected fresh text diff to remain active")
        }
    }
}
