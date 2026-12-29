import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive

private final class TestItemTemplate: NSObject, NSFileProviderItem, @unchecked Sendable {
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let documentSize: NSNumber?
    let creationDate: Date?
    let contentModificationDate: Date?
    let symlinkTargetPath: String?
    let itemVersion: NSFileProviderItemVersion

    init(
        id: String = UUID().uuidString.lowercased(),
        parent: NSFileProviderItemIdentifier = .rootContainer,
        name: String,
        type: UTType = .plainText,
        size: Int64? = nil,
        modified: Date = Date(),
        symlinkTarget: String? = nil,
        version: NSFileProviderItemVersion = NSFileProviderItemVersion(contentVersion: Data("v1".utf8), metadataVersion: Data("m1".utf8))
    ) {
        self.itemIdentifier = NSFileProviderItemIdentifier(id)
        self.parentItemIdentifier = parent
        self.filename = name
        self.contentType = type
        self.capabilities = type == .folder
            ? [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting]
            : [.allowsReading, .allowsWriting, .allowsRenaming, .allowsReparenting, .allowsTrashing, .allowsDeleting]
        self.documentSize = size.map { NSNumber(value: $0) }
        self.creationDate = modified
        self.contentModificationDate = modified
        self.symlinkTargetPath = symlinkTarget
        self.itemVersion = version
        super.init()
    }
}

private final class SignalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(String, Bool)] = []

    func record(_ domainID: String, _ workingSet: Bool) {
        lock.lock()
        events.append((domainID, workingSet))
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return events.count
    }
}

@Suite("File Provider Engine")
struct DriveFileProviderEngineTests {
    private func makeLocalEngine(_ dir: DriveTestDirectory) -> (DriveFileProviderEngine, SignalRecorder, DriveDomainStateStore) {
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let stateStore = DriveDomainStateStore(domainID: "local-drive", root: stateRoot)
        let recorder = SignalRecorder()
        let engine = DriveFileProviderEngine(
            domainID: "local-drive",
            displayName: "On My Mac",
            backend: .local(disk: dir.disk),
            stateStore: stateStore,
            configStore: configStore,
            onNotifyChange: { id, ws in recorder.record(id, ws) }
        )
        return (engine, recorder, stateStore)
    }

    @Test func enumerateRootSubfolderTrashAndPagination() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)

        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Projects", parent: nil)
        let empty = DriveVersion(size: 0, blocks: [])
        for i in 1...5 {
            try catalog.insert(DriveItem(parent: nil, name: "File-\(i).txt", kind: .file, versions: [empty]))
        }
        try catalog.insert(DriveItem(parent: folder, name: "Nested.txt", kind: .file, versions: [empty]))
        let trashedID = UUID()
        try catalog.insert(DriveItem(id: trashedID, parent: nil, name: "Old.txt", kind: .file, versions: [empty]))
        try catalog.trash([trashedID])
        _ = try await dir.disk.save(catalog)

        // Root has 1 folder + 5 files = 6 active items; paginate by 2
        var collected: [String] = []
        var offset = 0
        while true {
            let page = try await engine.enumerateItems(container: .rootContainer, pageOffset: offset, pageSize: 2)
            collected.append(contentsOf: page.items.map(\.filename))
            guard let next = page.nextOffset else { break }
            offset = next
        }
        #expect(collected.count == 6)
        #expect(collected.contains("Projects"))
        #expect(!collected.contains("Nested.txt"))
        #expect(!collected.contains("Old.txt"))

        // Subfolder enumeration
        let sub = try await engine.enumerateItems(container: NSFileProviderItemIdentifier(folder.uuidString.lowercased()))
        #expect(sub.items.map(\.filename) == ["Nested.txt"])

        // Trash enumeration
        let trash = try await engine.enumerateItems(container: .trashContainer)
        #expect(trash.items.map(\.filename) == ["Old.txt"])

        // WorkingSet includes all active + visible trashed items, parents before children
        let ws = try await engine.enumerateItems(container: .workingSet)
        #expect(ws.items.count == 8)
        let folderIdx = try #require(ws.items.firstIndex { $0.filename == "Projects" })
        let nestedIdx = try #require(ws.items.firstIndex { $0.filename == "Nested.txt" })
        #expect(folderIdx < nestedIdx)
    }

    @Test func incrementalChangesAndExpiredAnchor() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        let baseAnchor = try await engine.currentSyncAnchor()
        let contentFile = try dir.file("hello.txt", bytes: Data("hello".utf8))
        let created = try await engine.createItem(
            basedOn: TestItemTemplate(name: "hello.txt", type: .plainText, size: 5),
            fields: [.filename, .contents],
            contents: contentFile
        )

        let changes = try await engine.enumerateChanges(container: .workingSet, from: baseAnchor)
        #expect(changes.updated.map(\.filename) == ["hello.txt"])
        #expect(changes.deleted.isEmpty)

        // Unchanged anchor produces empty diff
        let emptyChanges = try await engine.enumerateChanges(container: .workingSet, from: changes.nextAnchor)
        #expect(emptyChanges.updated.isEmpty && emptyChanges.deleted.isEmpty)

        // Rename item
        let renamed = try await engine.modifyItem(
            TestItemTemplate(id: created.itemIdentifier.rawValue, name: "renamed.txt", type: .plainText),
            baseVersion: created.itemVersion,
            changedFields: [.filename],
            contents: nil
        )
        let renameDiff = try await engine.enumerateChanges(container: .workingSet, from: changes.nextAnchor)
        #expect(renameDiff.updated.map(\.filename) == ["renamed.txt"])
        #expect(renameDiff.deleted.isEmpty)

        // Trash item → removed from rootContainer, appears in trashContainer
        let rootAnchor = try await engine.currentSyncAnchor()
        let trashed = try await engine.modifyItem(
            TestItemTemplate(id: renamed.itemIdentifier.rawValue, parent: .trashContainer, name: "renamed.txt"),
            baseVersion: renamed.itemVersion,
            changedFields: [.parentItemIdentifier],
            contents: nil
        )
        let rootDiff = try await engine.enumerateChanges(container: .rootContainer, from: rootAnchor)
        #expect(rootDiff.deleted == [trashed.itemIdentifier])
        let trashDiff = try await engine.enumerateChanges(container: .trashContainer, from: rootAnchor)
        #expect(trashDiff.updated.map(\.itemIdentifier) == [trashed.itemIdentifier])

        // Unknown / expired generation throws syncAnchorExpired
        let staleAnchor = DriveSyncAnchor(generation: 999_999, stateVersion: 1, hiddenTrashVersion: 0, conflictFlag: false)
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.enumerateChanges(container: .workingSet, from: staleAnchor)
        }
        _ = stateStore
    }

    @Test func createItemHandlesMultiBlockEmptyIdempotencyCollisionAndValidation() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, recorder, _) = makeLocalEngine(dir)

        // Multi-block file (>384 KiB)
        let payload = Data(repeating: 0x3A, count: DriveFormat.blockSize + 123)
        let multiURL = try dir.file("big.bin", bytes: payload)
        let clientID = "client-temp-id-1"
        let created = try await engine.createItem(
            basedOn: TestItemTemplate(id: clientID, name: "big.bin", type: .data, size: Int64(payload.count)),
            fields: [.filename, .contents],
            contents: multiURL
        )
        #expect(created.filename == "big.bin")
        #expect(recorder.count >= 1)

        // Crash replay with identical client ID returns the exact same server item
        let replayed = try await engine.createItem(
            basedOn: TestItemTemplate(id: clientID, name: "big.bin", type: .data, size: Int64(payload.count)),
            fields: [.filename, .contents],
            contents: multiURL
        )
        #expect(replayed.itemIdentifier == created.itemIdentifier)

        // Empty 0-byte file
        let emptyURL = try dir.file("empty.txt", bytes: Data())
        let emptyItem = try await engine.createItem(
            basedOn: TestItemTemplate(name: "empty.txt", type: .plainText, size: 0),
            fields: [.filename, .contents],
            contents: emptyURL
        )
        #expect(emptyItem.documentSize?.int64Value == 0)

        // Fetch multi-block file back and verify bytes
        let fetchDir = dir.root.appendingPathComponent("FetchOut")
        let fetched = try await engine.fetchContents(for: created.itemIdentifier, destinationDirectory: fetchDir)
        #expect(try Data(contentsOf: fetched.url) == payload)

        // Collision throws filenameCollision with colliding item attached
        do {
            _ = try await engine.createItem(
                basedOn: TestItemTemplate(name: "BIG.BIN", type: .data, size: 0),
                fields: [.filename, .contents],
                contents: emptyURL
            )
            Issue.record("Expected filenameCollision")
        } catch let error as NSError {
            #expect(error.domain == NSFileProviderErrorDomain)
            #expect(error.code == NSFileProviderError.filenameCollision.rawValue)
            let colliding = error.userInfo[NSFileProviderErrorItemKey] as? NSFileProviderItem
            #expect(colliding?.itemIdentifier == created.itemIdentifier)
        }

        // Symlink rejected with excludedFromSync
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.createItem(
                basedOn: TestItemTemplate(name: "link", type: .symbolicLink, symlinkTarget: "/tmp/x"),
                fields: [.filename],
                contents: nil
            )
        }

        // Invalid filename rejected
        await #expect(throws: CocoaError.self) {
            _ = try await engine.createItem(
                basedOn: TestItemTemplate(name: "bad:name.txt", type: .plainText),
                fields: [.filename],
                contents: nil
            )
        }

        // Missing parent rejected with noSuchItem
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.createItem(
                basedOn: TestItemTemplate(parent: NSFileProviderItemIdentifier(UUID().uuidString.lowercased()), name: "orphan.txt", type: .plainText),
                fields: [.filename],
                contents: nil
            )
        }
    }

    @Test func modifyItemVersionsIdenticalBytesMoveRenameAndRestoreFromTrash() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)

        let folderA = try await engine.createItem(
            basedOn: TestItemTemplate(name: "FolderA", type: .folder),
            fields: [.filename],
            contents: nil
        )
        let folderB = try await engine.createItem(
            basedOn: TestItemTemplate(name: "FolderB", type: .folder),
            fields: [.filename],
            contents: nil
        )
        let v1URL = try dir.file("note-v1.txt", bytes: Data("version one".utf8))
        let note = try await engine.createItem(
            basedOn: TestItemTemplate(parent: folderA.itemIdentifier, name: "note.txt", type: .plainText, size: 11),
            fields: [.filename, .contents],
            contents: v1URL
        )
        let noteUUID = try #require(UUID(uuidString: note.itemIdentifier.rawValue))

        // Identical bytes must NOT add a spurious version
        _ = try await engine.modifyItem(
            TestItemTemplate(id: note.itemIdentifier.rawValue, parent: folderA.itemIdentifier, name: "note.txt", type: .plainText),
            baseVersion: note.itemVersion,
            changedFields: [.contents],
            contents: v1URL
        )
        #expect(try await dir.disk.load().items[noteUUID]?.versions.count == 1)

        // Modified bytes append a new DriveVersion preserving history
        let v2URL = try dir.file("note-v2.txt", bytes: Data("version two".utf8))
        let updated = try await engine.modifyItem(
            TestItemTemplate(id: note.itemIdentifier.rawValue, parent: folderA.itemIdentifier, name: "note.txt", type: .plainText),
            baseVersion: note.itemVersion,
            changedFields: [.contents],
            contents: v2URL
        )
        #expect(try await dir.disk.load().items[noteUUID]?.versions.count == 2)

        // Atomic move + rename
        let moved = try await engine.modifyItem(
            TestItemTemplate(id: note.itemIdentifier.rawValue, parent: folderB.itemIdentifier, name: "notes-final.txt", type: .plainText),
            baseVersion: updated.itemVersion,
            changedFields: [.parentItemIdentifier, .filename],
            contents: nil
        )
        #expect(moved.parentItemIdentifier == folderB.itemIdentifier)
        #expect(moved.filename == "notes-final.txt")

        // Moving folder into itself fails cleanly
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.modifyItem(
                TestItemTemplate(id: folderA.itemIdentifier.rawValue, parent: folderA.itemIdentifier, name: "FolderA", type: .folder),
                baseVersion: folderA.itemVersion,
                changedFields: [.parentItemIdentifier],
                contents: nil
            )
        }

        // Trash then Put Back into rootContainer
        let trashed = try await engine.modifyItem(
            TestItemTemplate(id: note.itemIdentifier.rawValue, parent: .trashContainer, name: "notes-final.txt", type: .plainText),
            baseVersion: moved.itemVersion,
            changedFields: [.parentItemIdentifier],
            contents: nil
        )
        #expect(trashed.isItemTrashed == true)
        #expect(trashed.parentItemIdentifier == .trashContainer)

        let restored = try await engine.modifyItem(
            TestItemTemplate(id: note.itemIdentifier.rawValue, parent: .rootContainer, name: "notes-final.txt", type: .plainText),
            baseVersion: trashed.itemVersion,
            changedFields: [.parentItemIdentifier],
            contents: nil
        )
        #expect(restored.isItemTrashed == false)
        #expect(restored.parentItemIdentifier == .rootContainer)
    }

    @Test func deleteItemIsNonDestructiveAndRestoringInAppReexposesItem() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)

        let folder = try await engine.createItem(
            basedOn: TestItemTemplate(name: "Docs", type: .folder),
            fields: [.filename],
            contents: nil
        )
        let fileURL = try dir.file("keep.txt", bytes: Data("important".utf8))
        let file = try await engine.createItem(
            basedOn: TestItemTemplate(parent: folder.itemIdentifier, name: "keep.txt", type: .plainText, size: 9),
            fields: [.filename, .contents],
            contents: fileURL
        )

        // Non-empty folder delete without .recursive throws directoryNotEmpty
        await #expect(throws: NSFileProviderError.self) {
            try await engine.deleteItem(identifier: folder.itemIdentifier, baseVersion: folder.itemVersion, options: [])
        }

        // Delete active file → trashed in catalog AND hidden from Finder Trash
        try await engine.deleteItem(identifier: file.itemIdentifier, baseVersion: file.itemVersion, options: [])
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.item(for: file.itemIdentifier)
        }
        let trashListing = try await engine.enumerateItems(container: .trashContainer)
        #expect(trashListing.items.isEmpty)

        // Underlying DriveCatalog STILL holds the item in Trash (non-destructive invariant!)
        let fileUUID = try #require(UUID(uuidString: file.itemIdentifier.rawValue))
        var catalog = try await dir.disk.load()
        #expect(catalog.items[fileUUID]?.trashedAt != nil)

        // Restoring the item in ATProtoDrive makes it reappear in Finder automatically!
        try catalog.restore([fileUUID])
        _ = try await dir.disk.save(catalog)
        let reappeared = try await engine.item(for: file.itemIdentifier).value as? DriveFileProviderItem
        #expect(reappeared?.filename == "keep.txt")
        #expect(reappeared?.isItemTrashed == false)
    }

    @Test func thumbnailAndCustomStarAction() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)

        let source = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 200,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        source.bitmapData?.update(repeating: 180, count: source.bytesPerPlane)
        let png = try #require(source.representation(using: .png, properties: [:]))
        let imgURL = try dir.file("photo.png", bytes: png)

        let item = try await engine.createItem(
            basedOn: TestItemTemplate(name: "photo.png", type: .png, size: Int64(png.count)),
            fields: [.filename, .contents],
            contents: imgURL
        )
        let thumb = try await engine.fetchThumbnail(for: item.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(thumb != nil && (thumb?.count ?? 0) > 100)

        // Star via custom action and verify decoration + userInfo
        try await engine.performAction(identifier: DriveCustomActionID.star, itemIDs: [item.itemIdentifier])
        let starred = try await engine.item(for: item.itemIdentifier).value as? DriveFileProviderItem
        #expect(starred?.decorations?.contains(DriveDecorationID.starred) == true)
        #expect(starred?.userInfo?["atdStarred"] as? Bool == true)

        try await engine.performAction(identifier: DriveCustomActionID.unstar, itemIDs: [item.itemIdentifier])
        let unstarred = try await engine.item(for: item.itemIdentifier).value as? DriveFileProviderItem
        #expect(unstarred?.decorations?.contains(DriveDecorationID.starred) != true)
    }

    @Test func scopedConflictBadgesOnlyMarkConflictingItemsAndAncestorsAndClearOnResolution() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        var catalog = DriveCatalog()
        let projectsID = try catalog.createFolder(named: "Projects", parent: nil)
        let subID = try catalog.createFolder(named: "Sub", parent: projectsID)
        let otherID = try catalog.createFolder(named: "Other", parent: nil)
        let empty = DriveVersion(size: 0, blocks: [])
        let conflictID = UUID()
        let cleanSiblingID = UUID()
        let unrelatedID = UUID()
        try catalog.insert(DriveItem(id: conflictID, parent: subID, name: "conflict.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: cleanSiblingID, parent: subID, name: "clean-sibling.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: unrelatedID, parent: otherID, name: "unrelated.txt", kind: .file, versions: [empty]))
        _ = try await dir.disk.save(catalog)

        // Baseline anchor with no conflicts
        let baseAnchor = try await engine.currentSyncAnchor()
        #expect(baseAnchor.conflictFlag == false)

        // Persist conflictItemIDs: increments stateVersion only when set changes, keeps anchor < 500 bytes
        let changed1 = try await stateStore.setConflictItemIDs([conflictID])
        #expect(changed1 == true)
        let changedSame = try await stateStore.setConflictItemIDs([conflictID])
        #expect(changedSame == false)
        #expect(await stateStore.conflictItemIDs() == [conflictID])

        let conflictAnchor = await stateStore.currentAnchor(generation: catalog.revision)
        #expect(conflictAnchor.stateVersion == baseAnchor.stateVersion + 1)
        #expect(conflictAnchor.conflictFlag == true)
        let anchorBytes = try conflictAnchor.encoded()
        #expect(anchorBytes.count < 500)

        // Verify Finder badges attach ONLY to conflicting file and its ancestor folders
        let conflictItem = try await engine.item(for: NSFileProviderItemIdentifier(conflictID.uuidString.lowercased())).value as? DriveFileProviderItem
        let subFolder = try await engine.item(for: NSFileProviderItemIdentifier(subID.uuidString.lowercased())).value as? DriveFileProviderItem
        let projectsFolder = try await engine.item(for: NSFileProviderItemIdentifier(projectsID.uuidString.lowercased())).value as? DriveFileProviderItem
        let cleanSibling = try await engine.item(for: NSFileProviderItemIdentifier(cleanSiblingID.uuidString.lowercased())).value as? DriveFileProviderItem
        let otherFolder = try await engine.item(for: NSFileProviderItemIdentifier(otherID.uuidString.lowercased())).value as? DriveFileProviderItem
        let unrelatedFile = try await engine.item(for: NSFileProviderItemIdentifier(unrelatedID.uuidString.lowercased())).value as? DriveFileProviderItem

        #expect(conflictItem?.decorations?.contains(DriveDecorationID.conflict) == true)
        #expect(subFolder?.decorations?.contains(DriveDecorationID.conflict) == true)
        #expect(projectsFolder?.decorations?.contains(DriveDecorationID.conflict) == true)
        #expect(cleanSibling?.decorations?.contains(DriveDecorationID.conflict) != true)
        #expect(otherFolder?.decorations?.contains(DriveDecorationID.conflict) != true)
        #expect(unrelatedFile?.decorations?.contains(DriveDecorationID.conflict) != true)

        // Incremental change enumeration re-enumerates ONLY the affected items and ancestors
        let conflictDiff = try await engine.enumerateChanges(container: .workingSet, from: baseAnchor)
        let affectedIDs = Set(conflictDiff.updated.compactMap { UUID(uuidString: $0.itemIdentifier.rawValue) })
        #expect(affectedIDs == [conflictID, subID, projectsID])
        #expect(conflictDiff.deleted.isEmpty)

        // Clearing conflictItemIDs increments stateVersion and clears badges immediately
        let cleared = try await stateStore.setConflictItemIDs([])
        #expect(cleared == true)
        let resolvedDiff = try await engine.enumerateChanges(container: .workingSet, from: conflictDiff.nextAnchor)
        let resolvedIDs = Set(resolvedDiff.updated.compactMap { UUID(uuidString: $0.itemIdentifier.rawValue) })
        #expect(resolvedIDs == [conflictID, subID, projectsID])
        for updated in resolvedDiff.updated {
            let fpItem = updated as? DriveFileProviderItem
            #expect(fpItem?.decorations?.contains(DriveDecorationID.conflict) != true)
        }

        // Even with many conflicting UUIDs, DriveSyncAnchor stays strictly under 500 bytes
        let manyIDs = Set((0..<50).map { _ in UUID() })
        _ = try await stateStore.setConflictItemIDs(manyIDs)
        let manyAnchor = await stateStore.currentAnchor(generation: catalog.revision)
        #expect(try manyAnchor.encoded().count < 500)
    }

    @Test func stageFileContentPipelinesDeduplicatesPreservesOrderAndPropagatesCancellation() async throws {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int64] = []
            func record(_ value: Int64) { lock.withLock { values.append(value) } }
            var recorded: [Int64] { lock.withLock { values } }
        }

        actor TrackedStageStorage: DriveBlockStorage {
            private let inner: DiskDriveStorage
            private var delay: Duration = .milliseconds(25)
            private var activePuts = 0
            private var peakPuts = 0
            private var putCount = 0
            private var waitTarget = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            init(inner: DiskDriveStorage) { self.inner = inner }

            func setDelay(_ delay: Duration) { self.delay = delay }
            func resetStats() { activePuts = 0; peakPuts = 0; putCount = 0 }
            func stats() -> (putCount: Int, peakPuts: Int) { (putCount, peakPuts) }

            func waitForPuts(_ target: Int) async {
                if putCount >= target { return }
                waitTarget = target
                await withCheckedContinuation { continuation in
                    if putCount >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }

            func load() async throws -> DriveCatalog { try await inner.load() }
            func holds(_ key: String) async -> Bool { await inner.holds(key) }
            func get(_ key: String) async throws -> Data { try await inner.get(key) }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await inner.commit(catalog, replacing: before, from: source, progress: progress)
            }

            func put(_ data: Data, key: String) async throws {
                putCount += 1
                activePuts += 1
                peakPuts = max(peakPuts, activePuts)
                if waitTarget > 0, putCount >= waitTarget, let continuation = waitContinuation {
                    waitContinuation = nil
                    waitTarget = 0
                    continuation.resume()
                }
                defer { activePuts -= 1 }
                try await Task.sleep(for: delay)
                try await inner.put(data, key: key)
            }
        }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let dupA = Data(repeating: 0xAA, count: DriveFormat.blockSize)
        let dupB = Data(repeating: 0xBB, count: DriveFormat.blockSize)
        let chunks: [Data] = [
            Data(repeating: 0x01, count: DriveFormat.blockSize),
            dupA,
            Data(repeating: 0x02, count: DriveFormat.blockSize),
            dupB,
            Data(repeating: 0x03, count: DriveFormat.blockSize),
            dupA,
            Data(repeating: 0x04, count: DriveFormat.blockSize),
            dupB,
            Data(repeating: 0x05, count: 99)
        ]
        let payload = chunks.reduce(into: Data()) { $0.append($1) }
        let expectedKeys = chunks.map(DriveFormat.digest)
        let fileURL = try dir.file("Staged.bin", bytes: payload)

        let tracked = TrackedStageStorage(inner: dir.disk)
        let progress = ProgressRecorder()
        let staged = try await DriveFileProviderEngine.stageFileContent(
            from: fileURL,
            into: tracked,
            progress: { done, _ in progress.record(done) }
        )
        let stats = await tracked.stats()
        #expect(staged.size == Int64(payload.count))
        #expect(staged.blocks == expectedKeys)
        // 9 total chunks with 2 duplicates -> exactly 7 unique puts.
        #expect(stats.putCount == 7)
        #expect(stats.peakPuts > 1)
        #expect(stats.peakPuts <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(progress.recorded.last == Int64(payload.count))
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })

        // Cancellation propagates promptly and bounds started puts.
        await tracked.resetStats()
        await tracked.setDelay(.seconds(5))
        let task = Task {
            try await DriveFileProviderEngine.stageFileContent(from: fileURL, into: tracked)
        }
        await tracked.waitForPuts(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await tracked.stats().putCount <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test func domainStateStoreCachesAcrossReadsInvalidatesAcrossInstancesAndDeduplicatesSnapshots() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = "cache-test-domain"

        let writer = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let reader = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        let itemID = UUID()
        let stamp = DriveItemStamp(
            parentRawID: NSFileProviderItemIdentifier.rootContainer.rawValue,
            name: "Doc.txt",
            contentVersion: Data("v1".utf8),
            metadataVersion: Data("m1".utf8),
            isTrashed: false,
            isFolder: false,
            isHidden: false
        )

        // First write persists snapshot; repeating identical snapshot skips disk serialization.
        try await writer.recordSnapshot(generation: 1, stateVersion: 1, items: [itemID: stamp])
        #expect(await writer.diskWriteCount == 1)
        try await writer.recordSnapshot(generation: 1, stateVersion: 1, items: [itemID: stamp])
        #expect(await writer.diskWriteCount == 1)

        // Reader decodes once across multiple reads while file on disk is unchanged.
        #expect(await reader.diskDecodeCount == 0)
        _ = await reader.currentAnchor(generation: 1)
        _ = await reader.conflictItemIDs()
        _ = await reader.hiddenTrashIDs()
        _ = await reader.snapshot(forGeneration: 1, stateVersion: 1)
        #expect(await reader.diskDecodeCount == 1)

        // Cross-process write from writer invalidates reader cache on next read.
        let conflictChanged = try await writer.setConflictItemIDs([itemID])
        #expect(conflictChanged == true)
        #expect(await reader.conflictItemIDs() == [itemID])
        #expect(await reader.diskDecodeCount == 2)

        // Deleting the file clears cache instead of returning stale conflict IDs.
        try await writer.clear()
        #expect(await reader.conflictItemIDs().isEmpty)
    }

    @Test func multiPageEnumerationWritesDomainSnapshotAtMostOncePerGeneration() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        var catalog = DriveCatalog()
        let empty = DriveVersion(size: 0, blocks: [])
        for i in 1...1050 {
            try catalog.insert(DriveItem(parent: nil, name: "Item-\(i).txt", kind: .file, versions: [empty]))
        }
        _ = try await dir.disk.save(catalog)

        var collected = 0
        var offset = 0
        var pageCount = 0
        while true {
            let page = try await engine.enumerateItems(container: .rootContainer, pageOffset: offset, pageSize: 500)
            collected += page.items.count
            pageCount += 1
            guard let next = page.nextOffset else { break }
            offset = next
        }

        #expect(collected == 1050)
        #expect(pageCount == 3)
        #expect(await stateStore.diskWriteCount == 1)
    }

    @Test func makeStampMatchesDriveFileProviderItemStamp() async throws {
        var catalog = DriveCatalog()
        let projectsID = try catalog.createFolder(named: "Projects", parent: nil)
        let subID = try catalog.createFolder(named: "Sub", parent: projectsID)
        let trashedFolderID = try catalog.createFolder(named: "OldFolder", parent: nil)

        let emptyVersion = DriveVersion(size: 0, blocks: [])
        let nonEmptyVersion = DriveVersion(size: 1_024, blocks: nil)

        let activeFileID = UUID()
        let emptyNoVersionFileID = UUID()
        let nestedTrashedChildID = UUID()
        let trashedFileID = UUID()

        try catalog.insert(DriveItem(id: activeFileID, parent: subID, name: "report.txt", kind: .file, versions: [nonEmptyVersion]))
        try catalog.star([activeFileID], value: true)
        try catalog.insert(DriveItem(id: emptyNoVersionFileID, parent: nil, name: "placeholder.bin", kind: .file, versions: []))
        try catalog.insert(DriveItem(id: nestedTrashedChildID, parent: trashedFolderID, name: "inside-trashed.txt", kind: .file, versions: [emptyVersion]))
        try catalog.insert(DriveItem(id: trashedFileID, parent: nil, name: "trashed.txt", kind: .file, versions: [emptyVersion]))
        try catalog.trash([trashedFolderID, trashedFileID])

        let pendingIDs: Set<UUID> = [activeFileID, projectsID]
        let conflictItemIDs: Set<UUID> = [activeFileID]
        let badgedConflictIDs = DriveFileProviderItem.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)

        for item in catalog.items.values {
            let isPending = pendingIDs.contains(item.id)
            let fpItem = DriveFileProviderItem(
                item: item,
                catalog: catalog,
                isPendingUpload: isPending,
                conflictItemIDs: conflictItemIDs
            )
            let directStamp = DriveFileProviderItem.makeStamp(
                item: item,
                catalog: catalog,
                isPendingUpload: isPending,
                conflictItemIDs: conflictItemIDs
            )
            let precomputedConflictStamp = DriveFileProviderItem.makeStamp(
                item: item,
                catalog: catalog,
                isPendingUpload: isPending,
                badgedConflictIDs: badgedConflictIDs
            )
            #expect(directStamp == fpItem.stamp)
            #expect(precomputedConflictStamp == fpItem.stamp)
        }
    }

    @Test func folderChildItemCountExcludesTrashedAndHiddenChildrenAndPreservesTrashedFolderCounts() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        let baseAnchor = try await engine.currentSyncAnchor()

        var catalog = DriveCatalog()
        let activeFolderID = try catalog.createFolder(named: "ActiveFolder", parent: nil)
        let subFolderID = try catalog.createFolder(named: "SubFolder", parent: activeFolderID)
        let emptyFolderID = try catalog.createFolder(named: "EmptyFolder", parent: nil)
        let trashedFolderID = try catalog.createFolder(named: "TrashedFolder", parent: nil)

        let empty = DriveVersion(size: 0, blocks: [])
        let activeFileID = UUID()
        let grandchildFileID = UUID()
        let trashedChildInActiveID = UUID()
        let hiddenChildInActiveID = UUID()
        let visibleChildInTrashedID = UUID()
        let hiddenChildInTrashedID = UUID()

        try catalog.insert(DriveItem(id: activeFileID, parent: activeFolderID, name: "active.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: grandchildFileID, parent: subFolderID, name: "grandchild.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: trashedChildInActiveID, parent: activeFolderID, name: "trashed-child.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: hiddenChildInActiveID, parent: activeFolderID, name: "hidden-child.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: visibleChildInTrashedID, parent: trashedFolderID, name: "visible-in-trash.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: hiddenChildInTrashedID, parent: trashedFolderID, name: "hidden-in-trash.txt", kind: .file, versions: [empty]))

        try catalog.trash([trashedChildInActiveID, hiddenChildInActiveID, hiddenChildInTrashedID])
        try catalog.trash([trashedFolderID])
        catalog = try await dir.disk.save(catalog)

        let hiddenInActiveTrashedAt = try #require(catalog.items[hiddenChildInActiveID]?.trashedAt)
        let hiddenInTrashedTrashedAt = try #require(catalog.items[hiddenChildInTrashedID]?.trashedAt)
        try await stateStore.hideInFinderTrash(id: hiddenChildInActiveID, trashedAt: hiddenInActiveTrashedAt)
        try await stateStore.hideInFinderTrash(id: hiddenChildInTrashedID, trashedAt: hiddenInTrashedTrashedAt)

        func childCount(in items: [NSFileProviderItem], for id: UUID) -> Int? {
            let raw = id.uuidString.lowercased()
            return (items.first { $0.itemIdentifier.rawValue == raw } as? DriveFileProviderItem)?.childItemCount?.intValue
        }

        // Verify via workingSet enumeration
        let ws = try await engine.enumerateItems(container: .workingSet)
        #expect(childCount(in: ws.items, for: activeFolderID) == 2) // active.txt + SubFolder
        #expect(childCount(in: ws.items, for: subFolderID) == 1)    // grandchild.txt
        #expect(childCount(in: ws.items, for: emptyFolderID) == 0)
        #expect(childCount(in: ws.items, for: trashedFolderID) == 1) // visible-in-trash.txt only
        #expect(childCount(in: ws.items, for: activeFileID) == nil)

        // Verify via enumerateChanges
        let diff = try await engine.enumerateChanges(container: .workingSet, from: baseAnchor)
        #expect(childCount(in: diff.updated, for: activeFolderID) == 2)
        #expect(childCount(in: diff.updated, for: subFolderID) == 1)
        #expect(childCount(in: diff.updated, for: emptyFolderID) == 0)
        #expect(childCount(in: diff.updated, for: trashedFolderID) == 1)
        #expect(childCount(in: diff.updated, for: activeFileID) == nil)

        // Verify parity with single-item lookup
        let activeSingle = try await engine.item(for: NSFileProviderItemIdentifier(activeFolderID.uuidString.lowercased())).value as? DriveFileProviderItem
        let trashedSingle = try await engine.item(for: NSFileProviderItemIdentifier(trashedFolderID.uuidString.lowercased())).value as? DriveFileProviderItem
        #expect(activeSingle?.childItemCount?.intValue == 2)
        #expect(trashedSingle?.childItemCount?.intValue == 1)
    }

    @Test func multiPageEnumerationSkipsRedundantSnapshotAndRecordsOnRevisionChange() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        var catalog = DriveCatalog()
        let empty = DriveVersion(size: 0, blocks: [])
        for i in 1...6 {
            try catalog.insert(DriveItem(parent: nil, name: "Item-\(i).txt", kind: .file, versions: [empty]))
        }
        catalog = try await dir.disk.save(catalog)

        // Page 0 records the snapshot for the initial revision
        let page0 = try await engine.enumerateItems(container: .rootContainer, pageOffset: 0, pageSize: 2)
        #expect(page0.items.count == 2)
        #expect(page0.nextOffset == 2)
        #expect(await stateStore.hasSnapshot(forGeneration: catalog.revision, stateVersion: page0.syncAnchor.stateVersion))

        // Page 1 at the same revision reuses the existing snapshot without error and returns the next slice
        let page1 = try await engine.enumerateItems(container: .rootContainer, pageOffset: 2, pageSize: 2)
        #expect(page1.items.count == 2)
        #expect(page1.nextOffset == 4)
        #expect(page1.syncAnchor == page0.syncAnchor)

        // Mutate the catalog so revision advances before fetching page 2
        try catalog.insert(DriveItem(parent: nil, name: "Item-7.txt", kind: .file, versions: [empty]))
        catalog = try await dir.disk.save(catalog)
        #expect(!(await stateStore.hasSnapshot(forGeneration: catalog.revision, stateVersion: page1.syncAnchor.stateVersion)))

        // Page 2 with a new revision must still record a snapshot for the updated revision
        let page2 = try await engine.enumerateItems(container: .rootContainer, pageOffset: 4, pageSize: 2)
        #expect(page2.items.count == 2)
        #expect(page2.syncAnchor.generation == catalog.revision)
        #expect(await stateStore.hasSnapshot(forGeneration: catalog.revision, stateVersion: page2.syncAnchor.stateVersion))
    }

    @Test func fetchThumbnailSupportsPDFVideoCorruptedFallbackAndCacheHit() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)

        // PDF thumbnail
        let pdfData = try Self.makeTestPDFData(width: 400, height: 200)
        let pdfURL = try dir.file("spec.pdf", bytes: pdfData)
        let pdfItem = try await engine.createItem(
            basedOn: TestItemTemplate(name: "spec.pdf", type: .pdf, size: Int64(pdfData.count)),
            fields: [.filename, .contents],
            contents: pdfURL
        )
        let pdfThumb1 = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(pdfThumb1 != nil && (pdfThumb1?.count ?? 0) > 100)
        // Second fetch hits thumbnailCache and returns identical PNG bytes.
        let pdfThumb2 = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(pdfThumb2 == pdfThumb1)

        // Corrupted PDF returns nil cleanly without throwing.
        let brokenBytes = Data("corrupted-pdf-bytes".utf8)
        let brokenURL = try dir.file("broken.pdf", bytes: brokenBytes)
        let brokenItem = try await engine.createItem(
            basedOn: TestItemTemplate(name: "broken.pdf", type: .pdf, size: Int64(brokenBytes.count)),
            fields: [.filename, .contents],
            contents: brokenURL
        )
        let brokenThumb = try await engine.fetchThumbnail(for: brokenItem.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(brokenThumb == nil)

        // Video thumbnail
        let mp4Data = try await Self.makeTestMP4Data(in: dir.root)
        let mp4URL = try dir.file("demo.mp4", bytes: mp4Data)
        let mp4Item = try await engine.createItem(
            basedOn: TestItemTemplate(name: "demo.mp4", type: .mpeg4Movie, size: Int64(mp4Data.count)),
            fields: [.filename, .contents],
            contents: mp4URL
        )
        let videoThumb = try await engine.fetchThumbnail(for: mp4Item.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(videoThumb != nil && (videoThumb?.count ?? 0) > 100)
    }

    private static func makeTestPDFData(width: CGFloat = 400, height: CGFloat = 200) throws -> Data {
        let data = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw DriveError.invalidData
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 16, y: 16, width: max(1, width - 32), height: max(1, height - 32)))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private static func makePixelBuffer(width: Int, height: Int, attributes: [String: Any]) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height,
            kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { throw DriveError.invalidData }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, 0x70, CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private static func makeTestMP4Data(in directory: URL, width: Int = 160, height: Int = 90) async throws -> Data {
        let url = directory.appendingPathComponent("fp-fixture-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: attributes
        )
        guard writer.canAdd(input) else { throw DriveError.invalidData }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? DriveError.invalidData }
        writer.startSession(atSourceTime: .zero)

        for frame in 0..<2 {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(5))
            }
            let buffer = try makePixelBuffer(width: width, height: height, attributes: attributes)
            let time = CMTime(value: CMTimeValue(frame), timescale: 2)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? DriveError.invalidData
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? DriveError.invalidData }
        return try Data(contentsOf: url)
    }
}
