#if os(macOS)
import AppKit
#else
import CoreGraphics
import ImageIO
#endif
import FileProvider
import Foundation
import Testing
import UniformTypeIdentifiers
#if os(iOS)
@testable import DriveMobile
#else
@testable import ATProtoDrive
#endif
@testable import DriveCore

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

    #if os(iOS)
    @Test func mobileLargeFileIsStreamedAndCancellationLeavesNoOutput() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, _) = makeLocalEngine(dir)
        let source = try dir.file("large.bin", bytes: Data())
        let writer = try FileHandle(forWritingTo: source)
        let count = 128
        for index in 0..<count {
            try writer.write(contentsOf: Data(repeating: UInt8(index), count: DriveFormat.blockSize))
        }
        try writer.close()
        let length = Int64(DriveFormat.blockSize * count)
        let file = try await engine.createItem(
            basedOn: TestItemTemplate(name: "large.bin", type: .data, size: length),
            fields: [.filename, .contents], contents: source)
        let folder = dir.root.appendingPathComponent("materializations")
        let cancelled = Progress(totalUnitCount: length)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await engine.fetchContents(for: file.itemIdentifier, destinationDirectory: folder, progress: cancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let fetched = try await engine.fetchContents(for: file.itemIdentifier, destinationDirectory: folder)
        let reader = try FileHandle(forReadingFrom: fetched.url)
        defer { try? reader.close() }
        for index in 0..<count {
            let part = try reader.read(upToCount: DriveFormat.blockSize)
            #expect(part == Data(repeating: UInt8(index), count: DriveFormat.blockSize))
        }
        #expect(try reader.offset() == UInt64(length))
        #expect(DriveFileProviderEngine.maxConcurrentBlockDownloads * DriveFormat.blockSize <= 3 * 1024 * 1024)
    }
    #endif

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

    #if os(macOS)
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

    #endif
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

    #if os(macOS)
    @Test func catalogLevelConflictReconcilesAcrossReplicaDomainStateAndSharedConfig() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:engineconflict-\(UUID().uuidString.lowercased())"
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let locksRoot = dir.root.appendingPathComponent("Locks")

        let serverA = DriveTestSpace().drive()
        var initial = DriveCatalog()
        _ = try initial.createFolder(named: "Initial", parent: nil)
        _ = try await serverA.save(initial, replacing: DriveCatalog(), from: dir.disk)
        let divergedServerB = DriveTestSpace().drive()

        actor RemoteBox {
            var current: any DriveStorage
            init(_ storage: any DriveStorage) { self.current = storage }
            func set(_ storage: any DriveStorage) { self.current = storage }
            func get() -> any DriveStorage { current }
        }
        let remoteBox = RemoteBox(serverA)

        let replica = DriveReplica(root: offlineRoot, account: accountDID)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let recorder = SignalRecorder()

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - conflict.test",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { await remoteBox.get() },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: accountDID, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            onNotifyChange: { id, ws in recorder.record(id, ws) }
        )

        try await engine.ensureInitialized()
        #expect(await stateStore.hasConflict() == false)
        #expect(configStore.loadStatus(for: domainID)?.state == .upToDate)

        // Point remote to a diverged drive (revision 0 < base revision 1) to trigger DriveError.offlineConflict.
        await remoteBox.set(divergedServerB)
        await engine.invalidateRemoteStorage()
        let notificationsBefore = recorder.count
        await #expect(throws: DriveError.offlineConflict) {
            _ = try await engine.syncWithRemote(force: true)
        }

        // Authoritative replica, domain state store, sync anchor, and shared config status must all mirror the conflict.
        let conflictedSnapshot = try #require(try await replica.snapshot())
        #expect(conflictedSnapshot.status.catalogLevelConflict == true)
        #expect(conflictedSnapshot.status.hasConflicts == true)
        #expect(await stateStore.hasCatalogLevelConflict() == true)
        #expect(await stateStore.hasConflict() == true)
        #expect(await stateStore.currentAnchor(generation: conflictedSnapshot.catalog.revision).conflictFlag == true)
        #expect(configStore.loadStatus(for: domainID)?.state == .conflict)
        #expect(recorder.count > notificationsBefore)

        // Resolving via preserveAndRefresh + sync clears all three stores back to upToDate.
        _ = try await replica.preserveAndRefresh(with: divergedServerB, owner: accountDID, library: dir.disk)
        _ = try await engine.syncWithRemote(force: true)
        let resolvedSnapshot = try #require(try await replica.snapshot())
        #expect(resolvedSnapshot.status.catalogLevelConflict == false)
        #expect(resolvedSnapshot.status.hasConflicts == false)
        #expect(await stateStore.hasCatalogLevelConflict() == false)
        #expect(await stateStore.hasConflict() == false)
        #expect(await stateStore.currentAnchor(generation: resolvedSnapshot.catalog.revision).conflictFlag == false)
        #expect(configStore.loadStatus(for: domainID)?.state == .upToDate)
    }
    #endif

    private func makeTestPDFData() throws -> Data {
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var mediaBox = CGRect(x: 0, y: 0, width: 300, height: 200)
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.beginPDFPage(nil)
        context.setFillColor(red: 0.15, green: 0.35, blue: 0.75, alpha: 1.0)
        context.fill(CGRect(x: 24, y: 24, width: 252, height: 152))
        context.endPDFPage()
        context.closePDF()
        return output as Data
    }

    @Test func pdfAndImageThumbnailsCacheRespectSizePreserveExtensionAndFallbackGracefully() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        let pdfData = try makeTestPDFData()
        let pdfURL = try dir.file("report.pdf", bytes: pdfData)
        let pdfItem = try await engine.createItem(
            basedOn: TestItemTemplate(name: "report.pdf", type: .pdf, size: Int64(pdfData.count)),
            fields: [.filename, .contents],
            contents: pdfURL
        )

        // FetchContents preserves file extension for QuickLook/Finder UTI detection
        let fetched = try await engine.fetchContents(
            for: pdfItem.itemIdentifier,
            destinationDirectory: dir.root.appendingPathComponent("FetchExt")
        )
        #expect(fetched.url.pathExtension == "pdf")

        // PDF thumbnail renders cleanly to PNG respecting requestedSize
        let pdfThumb = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: CGSize(width: 160, height: 160))
        let thumbBytes = try #require(pdfThumb)
        #expect(thumbBytes.count > 100)
        let imageSource = try #require(CGImageSourceCreateWithData(thumbBytes as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
        #expect(max(cgImage.width, cgImage.height) <= 160)
        #expect(cgImage.width > cgImage.height) // preserves 300x200 landscape aspect ratio

        // Second request at the same size hits the in-memory thumbnail cache
        let cachedThumb = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: CGSize(width: 160, height: 160))
        #expect(cachedThumb == thumbBytes)

        // Zero / non-finite requestedSize falls back cleanly without crashing
        let defaultSizeThumb = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: .zero)
        #expect(defaultSizeThumb != nil)

        // Unsupported binary type returns nil without error
        let binURL = try dir.file("opaque.bin", bytes: Data([0xDE, 0xAD, 0xBE, 0xEF]))
        let binItem = try await engine.createItem(
            basedOn: TestItemTemplate(name: "opaque.bin", type: .data, size: 4),
            fields: [.filename, .contents],
            contents: binURL
        )
        let binThumb = try await engine.fetchThumbnail(for: binItem.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(binThumb == nil)

        // Hidden trashed item returns nil cleanly
        try await engine.deleteItem(identifier: pdfItem.itemIdentifier)
        await engine.clearThumbnailCache()
        #expect(await !stateStore.hiddenTrashIDs().isEmpty)
        let hiddenThumb = try await engine.fetchThumbnail(for: pdfItem.itemIdentifier, requestedSize: CGSize(width: 128, height: 128))
        #expect(hiddenThumb == nil)
    }

    #if os(macOS)
    @Test func cloudQuickLookThumbnailSkipsUnhydratedFilesToAvoidSurpriseDownloads() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let owner = "did:plc:qlthumbowner1234567890"
        let server = DriveTestSpace().drive()
        let uploaded = try await DriveFiles.importItems(
            [try dir.file("notes.md", bytes: Data("# Hello ATProtoDrive\nBody text".utf8))],
            into: nil,
            catalog: DriveCatalog(),
            storage: server
        )
        let docID = try #require(uploaded.selection.first)
        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: owner)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - ql.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { server },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: dir.root.appendingPathComponent("Locks"))
            ),
            stateStore: DriveDomainStateStore(domainID: domainID, root: stateRoot),
            configStore: DriveSharedConfigStore(root: stateRoot)
        )
        try await engine.ensureInitialized()

        let fpID = NSFileProviderItemIdentifier(docID.uuidString.lowercased())
        let version = try #require(try await replica.snapshot()?.catalog.items[docID]?.current)
        #expect(await !replica.contains(version))

        // Unhydrated QuickLook-tier cloud file returns nil without downloading blocks
        let unhydrated = try await engine.fetchThumbnail(for: fpID, requestedSize: CGSize(width: 128, height: 128))
        #expect(unhydrated == nil)
        #expect(await !replica.contains(version))
    }

    @Test func customActionsBuildCanonicalDeepLinksCopyLinksAndPinEvictCloudItems() async throws {
        final class ActionCapture: @unchecked Sendable {
            private let lock = NSLock()
            var openedURLs: [URL] = []
            var copiedStrings: [String] = []
            func recordURL(_ url: URL) -> Bool {
                lock.withLock { openedURLs.append(url) }
                return true
            }
            func recordCopy(_ text: String) -> Bool {
                lock.withLock { copiedStrings.append(text) }
                return true
            }
        }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let capture = ActionCapture()
        let owner = "did:plc:actionowner1234567890"
        let host = DriveV3FakeHost()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let other = try DriveV3Desk(host, in: dir.root).storage()
        _ = try await other.create(recoveryCode: code)
        let desk = try DriveV3Desk(host, in: dir.root, code: code)
        let payload = Data(repeating: 0x5A, count: 64 * 1024)
        let folderBase = try await other.load()
        var folderDraft = folderBase
        let projectsID = try folderDraft.createFolder(named: "Projects", parent: nil)
        let nestedFolderID = try folderDraft.createFolder(named: "Specs", parent: projectsID)
        let withFolder = try await other.save(folderDraft, replacing: folderBase)
        let imported = try await DriveFiles.importItems(
            [try dir.file("spec.pdf", bytes: payload)],
            into: projectsID,
            catalog: withFolder,
            storage: other
        )
        let fileID = try #require(imported.selection.first)

        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: owner)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let configStore = DriveSharedConfigStore(root: stateRoot)

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - actions.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: {
                    try DriveV3Storage(
                        store: desk.mac.store(DriveV3PacedHost(host, policy: .stop)),
                        vaultStore: desk.mac.vaults,
                        journal: DriveV3Journal(file: desk.journalFile),
                        known: DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space)
                    )
                },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: dir.root.appendingPathComponent("Locks"))
            ),
            stateStore: stateStore,
            configStore: configStore,
            onOpenURL: { url in capture.recordURL(url) },
            onCopyString: { str in capture.recordCopy(str) }
        )
        try await engine.ensureInitialized()

        let fileFPID = NSFileProviderItemIdentifier(fileID.uuidString.lowercased())

        // Initial unhydrated state
        let beforeItem = try #require(try await engine.item(for: fileFPID).value as? DriveFileProviderItem)
        #expect(beforeItem.userInfo?["atdIsCloud"] as? Bool == true)
        #expect(beforeItem.userInfo?["atdDownloaded"] as? Bool == false)
        #expect(beforeItem.userInfo?["atdCanEvict"] as? Bool == false)
        #expect(beforeItem.contentPolicy == .inherited)

        // Reveal in ATProtoDrive builds canonical deep link with domain, account, folder, item, section
        try await engine.performAction(identifier: DriveCustomActionID.revealInApp, itemIDs: [fileFPID])
        let revealURL = try #require(capture.openedURLs.last)
        let revealComps = try #require(URLComponents(url: revealURL, resolvingAgainstBaseURL: false))
        #expect(revealComps.scheme == "atprotodrive")
        #expect(revealComps.host == "reveal")
        let query = Dictionary(uniqueKeysWithValues: (revealComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["domain"] == domainID)
        #expect(query["account"] == owner)
        #expect(query["folder"] == projectsID.uuidString.lowercased())
        #expect(query["item"] == fileID.uuidString.lowercased())
        #expect(query["section"] == "files")

        // Copy ATProtoDrive Link copies the exact reveal deep link
        try await engine.performAction(identifier: DriveCustomActionID.copyLink, itemIDs: [fileFPID])
        #expect(capture.copiedStrings.last == revealURL.absoluteString)

        // Nested folder reveal preserves parent folder context (`folder=<projectsID>&item=<nestedFolderID>`)
        let nestedFolderFPID = NSFileProviderItemIdentifier(nestedFolderID.uuidString.lowercased())
        try await engine.performAction(identifier: DriveCustomActionID.revealInApp, itemIDs: [nestedFolderFPID])
        let nestedRevealURL = try #require(capture.openedURLs.last)
        let nestedComps = try #require(URLComponents(url: nestedRevealURL, resolvingAgainstBaseURL: false))
        let nestedQuery = Dictionary(uniqueKeysWithValues: (nestedComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(nestedQuery["folder"] == projectsID.uuidString.lowercased())
        #expect(nestedQuery["item"] == nestedFolderID.uuidString.lowercased())
        #expect(nestedQuery["section"] == "files")

        // Resolve Conflict opens conflicts route with domain, account, and item
        try await engine.performAction(identifier: DriveCustomActionID.resolveConflict, itemIDs: [fileFPID])
        let conflictURL = try #require(capture.openedURLs.last)
        let conflictComps = try #require(URLComponents(url: conflictURL, resolvingAgainstBaseURL: false))
        #expect(conflictComps.scheme == "atprotodrive")
        #expect(conflictComps.host == "conflicts")
        let conflictQuery = Dictionary(uniqueKeysWithValues: (conflictComps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(conflictQuery["domain"] == domainID)
        #expect(conflictQuery["account"] == owner)
        #expect(conflictQuery["item"] == fileID.uuidString.lowercased())

        // Keep Downloaded pins the item locally and updates contentPolicy & userInfo + emits incremental change
        let prePinAnchor = try await engine.currentSyncAnchor()
        try await engine.performAction(identifier: DriveCustomActionID.keepOffline, itemIDs: [fileFPID])
        let pinDiff = try await engine.enumerateChanges(container: .workingSet, from: prePinAnchor)
        #expect(pinDiff.updated.contains { $0.itemIdentifier == fileFPID })
        let pinnedItem = try #require(try await engine.item(for: fileFPID).value as? DriveFileProviderItem)
        #expect(pinnedItem.contentPolicy == .downloadEagerlyAndKeepDownloaded)
        #expect(pinnedItem.userInfo?["atdDownloaded"] as? Bool == true)
        #expect(pinnedItem.userInfo?["atdPinned"] as? Bool == true)
        #expect(pinnedItem.userInfo?["atdCanEvict"] as? Bool == true)
        #expect(pinnedItem.isMostRecentVersionDownloaded == true)

        // Free Up Local Space unpins, evicts local cached blocks, and emits incremental change
        try await engine.performAction(identifier: DriveCustomActionID.evictLocal, itemIDs: [fileFPID])
        let evictDiff = try await engine.enumerateChanges(container: .workingSet, from: pinDiff.nextAnchor)
        #expect(evictDiff.updated.contains { $0.itemIdentifier == fileFPID })
        let evictedItem = try #require(try await engine.item(for: fileFPID).value as? DriveFileProviderItem)
        #expect(evictedItem.contentPolicy == .inherited)
        #expect(evictedItem.userInfo?["atdPinned"] as? Bool == false)
        #expect(evictedItem.userInfo?["atdDownloaded"] as? Bool == false)
        #expect(evictedItem.isMostRecentVersionDownloaded == false)

        // Failed evictLocal (e.g. item has pending unsynced edits) MUST preserve pinned state in stateStore
        try await engine.performAction(identifier: DriveCustomActionID.keepOffline, itemIDs: [fileFPID])
        let beforePending = try await replica.load()
        var pendingDraft = beforePending
        try pendingDraft.star([fileID], value: true)
        try await replica.commit(try pendingDraft.nextRevision(), replacing: beforePending.revision, waitForLock: .seconds(5))
        await #expect(throws: DriveError.pendingChanges) {
            try await engine.performAction(identifier: DriveCustomActionID.evictLocal, itemIDs: [fileFPID])
        }
        #expect(await stateStore.pinnedItemIDs().contains(fileID))
        let stillPinned = try #require(try await engine.item(for: fileFPID).value as? DriveFileProviderItem)
        #expect(stillPinned.contentPolicy == .downloadEagerlyAndKeepDownloaded)
        #expect(stillPinned.userInfo?["atdPinned"] as? Bool == true)
    }

    #endif
    @Test func itemMetadataCapabilitiesSharedReadOnlyUploadingErrorAndErrorDomains() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        // Root item uses domain displayName
        let rootItem = try await engine.item(for: .rootContainer).value
        #expect(rootItem.filename == "On My Mac")

        var catalog = DriveCatalog()
        let activeFolder = try catalog.createFolder(named: "Work", parent: nil)
        let trashedFolder = try catalog.createFolder(named: "OldStuff", parent: nil)
        let sharedViewerFolderID = UUID()
        let sharedMount = DriveSharedMount(
            spaceURI: "at:space/did:plc:otherowner/blue.catbird.drive.shared/1",
            ownerDID: "did:plc:otherowner",
            latestKeyVersion: 1,
            role: .view,
            memberCount: 2
        )
        try catalog.insert(DriveItem(id: sharedViewerFolderID, parent: nil, name: "SharedReadOnly", kind: .shared, sharedMount: sharedMount))
        let empty = DriveVersion(size: 0, blocks: [])
        let mdID = UUID()
        let nestedTrashedID = UUID()
        let sharedChildID = UUID()
        try catalog.insert(DriveItem(id: mdID, parent: activeFolder, name: "README.md", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: nestedTrashedID, parent: trashedFolder, name: "buried.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: sharedChildID, parent: sharedViewerFolderID, name: "readonly.txt", kind: .file, versions: [empty]))
        try catalog.trash([trashedFolder])
        _ = try await dir.disk.save(catalog)

        // Declared UTType fallback for Markdown and lastUsedDate on active files
        let mdFP = try #require(try await engine.item(for: NSFileProviderItemIdentifier(mdID.uuidString.lowercased())).value as? DriveFileProviderItem)
        #expect(mdFP.contentType.isDeclared)
        #expect(mdFP.lastUsedDate != nil)
        #expect(mdFP.uploadingError == nil)

        // Conflicted file exposes actionable uploadingError while ancestor folder gets badge without spurious file upload error
        _ = try await stateStore.setConflictItemIDs([mdID])
        let conflictedMD = try #require(try await engine.item(for: NSFileProviderItemIdentifier(mdID.uuidString.lowercased())).value as? DriveFileProviderItem)
        let conflictedParent = try #require(try await engine.item(for: NSFileProviderItemIdentifier(activeFolder.uuidString.lowercased())).value as? DriveFileProviderItem)
        #expect((conflictedMD.uploadingError as? NSFileProviderError)?.code == .cannotSynchronize)
        #expect(conflictedParent.decorations?.contains(DriveDecorationID.conflict) == true)
        #expect(conflictedParent.uploadingError == nil)
        _ = try await stateStore.setConflictItemIDs([])

        // Trashed folder supports .allowsContentEnumerating; child inside trashed folder is non-writable
        let trashedFolderFP = try #require(try await engine.item(for: NSFileProviderItemIdentifier(trashedFolder.uuidString.lowercased())).value as? DriveFileProviderItem)
        #expect(trashedFolderFP.capabilities.contains(.allowsContentEnumerating))
        #expect(!trashedFolderFP.capabilities.contains(.allowsWriting))
        #expect(trashedFolderFP.userInfo?["atdTrashed"] as? Bool == true)

        let nestedTrashedFP = try #require(try await engine.item(for: NSFileProviderItemIdentifier(nestedTrashedID.uuidString.lowercased())).value as? DriveFileProviderItem)
        #expect(nestedTrashedFP.isItemTrashed == true)
        #expect(nestedTrashedFP.lastUsedDate == nil)
        #expect(!nestedTrashedFP.capabilities.contains(.allowsWriting))
        #expect(!nestedTrashedFP.capabilities.contains(.allowsTrashing))

        // Read-only shared folder exposes isShared + read-only capabilities and rejects writes
        let sharedChildFP = try #require(try await engine.item(for: NSFileProviderItemIdentifier(sharedChildID.uuidString.lowercased())).value as? DriveFileProviderItem)
        #expect(sharedChildFP.isShared == true)
        #expect(sharedChildFP.isSharedByCurrentUser == false)
        #expect(sharedChildFP.capabilities == [.allowsReading])
        #expect(sharedChildFP.userInfo?["atdReadOnly"] as? Bool == true)

        await #expect(throws: CocoaError.self) {
            _ = try await engine.createItem(
                basedOn: TestItemTemplate(parent: NSFileProviderItemIdentifier(sharedViewerFolderID.uuidString.lowercased()), name: "blocked.txt"),
                fields: [.filename],
                contents: nil
            )
        }
        await #expect(throws: CocoaError.self) {
            _ = try await engine.modifyItem(
                TestItemTemplate(id: sharedChildID.uuidString.lowercased(), parent: NSFileProviderItemIdentifier(sharedViewerFolderID.uuidString.lowercased()), name: "renamed.txt"),
                baseVersion: sharedChildFP.itemVersion,
                changedFields: [.filename],
                contents: nil
            )
        }

        // Error mapping covers quota, disk space, read-only, vaultLocked, and wrapped URLError
        let quotaErr = await engine.mapToFileProviderError(DriveError.storageFull) as? NSFileProviderError
        #expect(quotaErr?.code == .insufficientQuota)
        let lockedErr = await engine.mapToFileProviderError(DriveError.vaultLocked) as? NSFileProviderError
        #expect(lockedErr?.code == .notAuthenticated)
        #expect(!(lockedErr?.localizedDescription.isEmpty ?? true))
        let spaceErr = await engine.mapToFileProviderError(DriveError.insufficientDiskSpace(required: 100, available: 10)) as? CocoaError
        #expect(spaceErr?.code == .fileWriteOutOfSpace)
        let readOnlyErr = await engine.mapToFileProviderError(DriveError.readOnly) as? CocoaError
        #expect(readOnlyErr?.code == .fileWriteNoPermission)
        let wrappedNetwork = NSError(
            domain: "TestWrapper",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: URLError(.notConnectedToInternet)]
        )
        let mappedNet = await engine.mapToFileProviderError(wrappedNetwork) as? NSFileProviderError
        #expect(mappedNet?.code == .serverUnreachable)
    }

    @Test func fetchContentsChecksRequestedVersionAndHiddenTrashPreservesMultiEnumeratorChanges() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let (engine, _, stateStore) = makeLocalEngine(dir)

        let folder = try await engine.createItem(
            basedOn: TestItemTemplate(name: "Archive", type: .folder),
            fields: [.filename],
            contents: nil
        )
        let fileURL = try dir.file("doc.txt", bytes: Data("hello world".utf8))
        let file = try await engine.createItem(
            basedOn: TestItemTemplate(parent: folder.itemIdentifier, name: "doc.txt", type: .plainText, size: 11),
            fields: [.filename, .contents],
            contents: fileURL
        )

        // Matching requestedVersion succeeds
        let okFetch = try await engine.fetchContents(
            for: file.itemIdentifier,
            requestedVersion: file.itemVersion,
            destinationDirectory: dir.root.appendingPathComponent("FetchMatch")
        )
        #expect(try Data(contentsOf: okFetch.url) == Data("hello world".utf8))

        // Stale requestedVersion throws versionNoLongerAvailable
        let staleVersion = NSFileProviderItemVersion(
            contentVersion: Data("stale-content-version".utf8),
            metadataVersion: file.itemVersion.metadataVersion
        )
        do {
            _ = try await engine.fetchContents(
                for: file.itemIdentifier,
                requestedVersion: staleVersion,
                destinationDirectory: dir.root.appendingPathComponent("FetchStale")
            )
            Issue.record("Expected versionNoLongerAvailable")
        } catch let fpError as NSFileProviderError {
            #if os(iOS)
            #expect(fpError.code == .noSuchItem)
            #else
            #expect(fpError.code == .versionNoLongerAvailable)
            #endif
        }

        // Trash the folder (making the nested file indirectly trashed), then delete the nested child cleanly
        let trashedFolder = try await engine.modifyItem(
            TestItemTemplate(id: folder.itemIdentifier.rawValue, parent: .trashContainer, name: "Archive", type: .folder),
            baseVersion: folder.itemVersion,
            changedFields: [.parentItemIdentifier],
            contents: nil
        )
        let preHideAnchor = try await engine.currentSyncAnchor()

        // Delete indirectly-trashed child must succeed (hide without throwing DriveError.missing)
        try await engine.deleteItem(identifier: file.itemIdentifier)
        await #expect(throws: NSFileProviderError.self) {
            _ = try await engine.item(for: file.itemIdentifier)
        }

        // Hiding a trashed item bumps stateVersion so BOTH .workingSet and .trashContainer enumerators see the deletion
        try await engine.deleteItem(identifier: trashedFolder.itemIdentifier)
        let wsDiff = try await engine.enumerateChanges(container: .workingSet, from: preHideAnchor)
        let trashDiff = try await engine.enumerateChanges(container: .trashContainer, from: preHideAnchor)
        #expect(wsDiff.deleted.contains(trashedFolder.itemIdentifier))
        #expect(trashDiff.deleted.contains(trashedFolder.itemIdentifier))
        #expect(await !stateStore.hiddenTrashIDs().isEmpty)
    }

    #if os(macOS)
    @Test func teamDriveEnsureInitializedAuthRetryUsesReplicaOwnerKey() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:teamuser1234567890abcd"
        let spaceURI = "at:space/did:plc:teamgroup1234567890/blue.catbird.drive.team/main"
        let replicaKey = TeamDriveMetadata.replicaKey(for: spaceURI)
        let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: spaceURI)
        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: replicaKey)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let backing = DriveTestSpace().drive()
        _ = try await DriveFiles.text("team doc", named: "handbook.txt", parent: nil, catalog: DriveCatalog(), storage: backing)

        actor FlakyAuthStorage: DriveStorage {
            let backing: any DriveStorage
            var calls = 0
            init(backing: any DriveStorage) { self.backing = backing }
            nonisolated var v3Space: String? { nil }
            func load() async throws -> DriveCatalog {
                calls += 1
                if calls == 1 {
                    throw DriveSyncAuthError.authenticationRequired
                }
                return try await backing.load()
            }
            func blocks(of version: DriveVersion) async throws -> [String] {
                try await backing.blocks(of: version)
            }
            func get(_ block: DriveBlock) async throws -> Data {
                try await backing.get(block)
            }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable, progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await backing.commit(catalog, replacing: before, from: source, progress: progress)
            }
        }

        let flaky = FlakyAuthStorage(backing: backing)
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "Team Drive - Eng",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { flaky },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: spaceURI, locksRoot: dir.root.appendingPathComponent("Locks"))
            ),
            stateStore: DriveDomainStateStore(domainID: domainID, root: stateRoot),
            configStore: DriveSharedConfigStore(root: stateRoot)
        )

        // First sync hits authenticationRequired, refreshes storage, and retries with owner: replica.ownerKey (NOT accountDID!)
        try await engine.ensureInitialized()
        #expect(await flaky.calls == 2)
        let items = try await engine.enumerateItems(container: .rootContainer)
        #expect(items.items.map(\.filename) == ["handbook.txt"])
        let teamFile = try #require(items.items.first as? DriveFileProviderItem)
        #expect(teamFile.isShared == true)
    }

    #endif
    @Test func crossProcessDomainStateAndStatusStoresSerializeConcurrentWriters() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = "concurrent-domain-test"

        let storeA = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let storeB = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let conflictID = UUID()
        let pinnedID = UUID()
        let hiddenID = UUID()
        let clientItemID = UUID()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try await storeA.setConflictItemIDs([conflictID])
            }
            group.addTask {
                _ = try await storeB.setPinned([pinnedID], pinned: true)
            }
            group.addTask {
                try await storeA.hideInFinderTrash(id: hiddenID, trashedAt: Date())
            }
            group.addTask {
                try await storeB.rememberClientID("client-concurrent-1", itemID: clientItemID)
            }
            try await group.waitForAll()
        }

        let verifier = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        #expect(await verifier.conflictItemIDs() == [conflictID])
        #expect(await verifier.pinnedItemIDs() == [pinnedID])
        #expect(await verifier.hiddenTrashIDs() == [hiddenID])
        #expect(await verifier.mappedUUID(forClientID: "client-concurrent-1") == clientItemID)

        // Concurrent status updates via updateStatus preserve prior timestamps
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let syncedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try configStore.saveStatus(DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: "did:plc:concurrent",
            displayName: "My Drive",
            state: .upToDate,
            lastSyncedAt: syncedAt
        ))
        let updated = try configStore.updateStatus(for: domainID) { existing in
            DriveDomainSyncStatus(
                domainID: domainID,
                accountDID: existing?.accountDID,
                displayName: existing?.displayName ?? "My Drive",
                state: .pendingUpload,
                lastSyncedAt: existing?.lastSyncedAt,
                pendingChangesCount: 2
            )
        }
        #expect(updated.lastSyncedAt == syncedAt)
        #expect(updated.pendingChangesCount == 2)

        // Deep-link URL builders produce well-formed canonical routes
        #expect(DriveDeepLink.openURL().absoluteString == "atprotodrive://open")
        #expect(DriveDeepLink.reconnectURL(accountDID: "did:plc:abc").absoluteString == "atprotodrive://reconnect?account=did:plc:abc")
        #expect(DriveDeepLink.settingsURL(tab: "finder").absoluteString == "atprotodrive://settings/finder")
    }

    #if os(macOS)
    @Test func extensionInfoPlistCustomActionsAndActivationPredicatesEvaluateAgainstItems() throws {
        // Locate ATProtoDriveFileProvider/Info.plist relative to this test file
        let thisFile = URL(fileURLWithPath: #filePath)
        let repoRoot = thisFile.deletingLastPathComponent().deletingLastPathComponent()
        let plistURL = repoRoot.appendingPathComponent("ATProtoDriveFileProvider/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let plist = try #require(try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        let nsExtension = try #require(plist["NSExtension"] as? [String: Any])
        let actions = try #require(nsExtension["NSExtensionFileProviderActions"] as? [[String: Any]])

        var rulesByID: [String: NSPredicate] = [:]
        for action in actions {
            let id = try #require(action["NSExtensionFileProviderActionIdentifier"] as? String)
            let name = try #require(action["NSExtensionFileProviderActionName"] as? String)
            let rule = try #require(action["NSExtensionFileProviderActionActivationRule"] as? String)
            #expect(!name.isEmpty)
            rulesByID[id] = NSPredicate(format: rule)
        }

        let expectedIDs: [String] = [
            DriveCustomActionID.revealInApp.rawValue,
            DriveCustomActionID.resolveConflict.rawValue,
            DriveCustomActionID.syncNow.rawValue,
            DriveCustomActionID.keepOffline.rawValue,
            DriveCustomActionID.evictLocal.rawValue,
            DriveCustomActionID.star.rawValue,
            DriveCustomActionID.unstar.rawValue,
            DriveCustomActionID.copyLink.rawValue,
        ]
        for expected in expectedIDs {
            #expect(rulesByID[expected] != nil)
        }

        var catalog = DriveCatalog()
        let empty = DriveVersion(size: 0, blocks: [])
        let activeID = UUID()
        let trashedID = UUID()
        try catalog.insert(DriveItem(id: activeID, parent: nil, name: "doc.txt", kind: .file, versions: [empty]))
        try catalog.insert(DriveItem(id: trashedID, parent: nil, name: "old.txt", kind: .file, versions: [empty]))
        try catalog.trash([trashedID])

        let localActive = DriveFileProviderItem(
            item: try #require(catalog.items[activeID]),
            catalog: catalog,
            isPendingUpload: false,
            isCloudDomain: false,
            isDownloadedLocally: true,
            canEvictLocally: false
        )
        let cloudUnhydratedConflicted = DriveFileProviderItem(
            item: try #require(catalog.items[activeID]),
            catalog: catalog,
            isPendingUpload: false,
            conflictItemIDs: [activeID],
            isCloudDomain: true,
            isDownloadedLocally: false,
            canEvictLocally: true
        )
        let cloudHydratedEvictable = DriveFileProviderItem(
            item: try #require(catalog.items[activeID]),
            catalog: catalog,
            isPendingUpload: false,
            isCloudDomain: true,
            isDownloadedLocally: true,
            canEvictLocally: true
        )
        let trashedItem = DriveFileProviderItem(
            item: try #require(catalog.items[trashedID]),
            catalog: catalog,
            isPendingUpload: false,
            isCloudDomain: true,
            isDownloadedLocally: true,
            canEvictLocally: true
        )

        func matches(_ actionID: NSFileProviderExtensionActionIdentifier, items: [DriveFileProviderItem]) -> Bool {
            guard let predicate = rulesByID[actionID.rawValue] else { return false }
            let context: [String: Any] = ["fileproviderItems": items]
            return predicate.evaluate(with: context)
        }

        // Local item: Reveal, Copy Link, Star active; Sync Now, Keep Offline, Evict, Resolve Conflict hidden
        #expect(matches(DriveCustomActionID.revealInApp, items: [localActive]))
        #expect(matches(DriveCustomActionID.copyLink, items: [localActive]))
        #expect(matches(DriveCustomActionID.star, items: [localActive]))
        #expect(!matches(DriveCustomActionID.unstar, items: [localActive]))
        #expect(!matches(DriveCustomActionID.syncNow, items: [localActive]))
        #expect(!matches(DriveCustomActionID.keepOffline, items: [localActive]))
        #expect(!matches(DriveCustomActionID.evictLocal, items: [localActive]))
        #expect(!matches(DriveCustomActionID.resolveConflict, items: [localActive]))

        // Cloud unhydrated conflicted item: Sync Now, Keep Offline, Resolve Conflict active; Evict hidden
        #expect(matches(DriveCustomActionID.syncNow, items: [cloudUnhydratedConflicted]))
        #expect(matches(DriveCustomActionID.keepOffline, items: [cloudUnhydratedConflicted]))
        #expect(matches(DriveCustomActionID.resolveConflict, items: [cloudUnhydratedConflicted]))
        #expect(!matches(DriveCustomActionID.evictLocal, items: [cloudUnhydratedConflicted]))

        // Cloud hydrated evictable item: Evict active; Keep Offline hidden
        #expect(matches(DriveCustomActionID.evictLocal, items: [cloudHydratedEvictable]))
        #expect(!matches(DriveCustomActionID.keepOffline, items: [cloudHydratedEvictable]))

        // Trashed item: Star/Unstar/Keep Offline/Evict all hidden; Reveal still works
        #expect(matches(DriveCustomActionID.revealInApp, items: [trashedItem]))
        #expect(!matches(DriveCustomActionID.star, items: [trashedItem]))
        #expect(!matches(DriveCustomActionID.unstar, items: [trashedItem]))
        #expect(!matches(DriveCustomActionID.keepOffline, items: [trashedItem]))
        #expect(!matches(DriveCustomActionID.evictLocal, items: [trashedItem]))
    }

    #endif
    @Test func isUploadingUpdatesMetadataVersionAndMatchesMakeStamp() throws {
        var catalog = DriveCatalog()
        let itemID = UUID()
        let version = DriveVersion(size: 512, blocks: nil)
        let item = DriveItem(id: itemID, parent: nil, name: "draft.txt", kind: .file, versions: [version])
        try catalog.insert(item)

        let idleItem = DriveFileProviderItem(
            item: item,
            catalog: catalog,
            isPendingUpload: true,
            isUploading: false
        )
        let uploadingItem = DriveFileProviderItem(
            item: item,
            catalog: catalog,
            isPendingUpload: true,
            isUploading: true
        )
        let uploadedItem = DriveFileProviderItem(
            item: item,
            catalog: catalog,
            isPendingUpload: false,
            isUploading: false
        )

        #expect(!idleItem.isUploading)
        #expect(!idleItem.isUploaded)
        #expect(uploadingItem.isUploading)
        #expect(!uploadingItem.isUploaded)
        #expect(!uploadedItem.isUploading)
        #expect(uploadedItem.isUploaded)

        #expect(idleItem.itemVersion.metadataVersion != uploadingItem.itemVersion.metadataVersion)
        #expect(uploadingItem.itemVersion.metadataVersion != uploadedItem.itemVersion.metadataVersion)
        #expect(idleItem.itemVersion.contentVersion == uploadingItem.itemVersion.contentVersion)

        let uploadingStamp = DriveFileProviderItem.makeStamp(
            item: item,
            catalog: catalog,
            isPendingUpload: true,
            isUploading: true
        )
        let idleStamp = DriveFileProviderItem.makeStamp(
            item: item,
            catalog: catalog,
            isPendingUpload: true,
            isUploading: false
        )
        #expect(uploadingStamp == uploadingItem.stamp)
        #expect(idleStamp == idleItem.stamp)
        #expect(uploadingStamp != idleStamp)
    }

    #if os(macOS)
    @Test func syncWithRemoteSignalsWorkingSetDuringActiveUploadAndClearsOnCompletion() async throws {
        actor GatedCloudStorage: DriveStorage {
            let underlying: any DriveStorage
            private var gateCommit = false
            private var gatedContinuation: CheckedContinuation<Void, Never>?
            private var arrivedContinuation: CheckedContinuation<Void, Never>?
            private var arrived = false

            nonisolated var v3Space: String? { nil }

            init(underlying: any DriveStorage) {
                self.underlying = underlying
            }

            func enableGate() {
                gateCommit = true
                arrived = false
            }

            func waitForGateArrival() async {
                if arrived { return }
                await withCheckedContinuation { continuation in
                    arrivedContinuation = continuation
                }
            }

            func releaseGate() {
                gateCommit = false
                gatedContinuation?.resume()
                gatedContinuation = nil
            }

            func load() async throws -> DriveCatalog {
                try await underlying.load()
            }

            func get(_ block: DriveBlock) async throws -> Data {
                try await underlying.get(block)
            }

            func commit(
                _ catalog: DriveCatalog,
                replacing before: DriveCatalog,
                from source: any DriveReadable,
                progress: @escaping DriveProgress
            ) async throws -> DriveCatalog {
                if gateCommit {
                    arrived = true
                    arrivedContinuation?.resume()
                    arrivedContinuation = nil
                    await withCheckedContinuation { continuation in
                        gatedContinuation = continuation
                    }
                }
                return try await underlying.commit(catalog, replacing: before, from: source, progress: progress)
            }
        }

        final class SignalCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [(domainID: String, workingSet: Bool)] = []

            func record(_ domainID: String, _ workingSet: Bool) {
                lock.lock()
                entries.append((domainID, workingSet))
                lock.unlock()
            }

            var workingSetCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return entries.filter(\.workingSet).count
            }
        }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let accountDID = "did:plc:uploadsignal-\(UUID().uuidString.lowercased())"
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let offlineRoot = dir.root.appendingPathComponent("Offline")
        let locksRoot = dir.root.appendingPathComponent("Locks")

        let baseRemote = DriveTestSpace().drive()
        let gatedRemote = GatedCloudStorage(underlying: baseRemote)
        let replica = DriveReplica(root: offlineRoot, account: accountDID)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let counter = SignalCounter()

        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - upload.test",
            backend: .cloud(
                accountDID: accountDID,
                replica: replica,
                remoteProvider: { gatedRemote },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: accountDID, locksRoot: locksRoot)
            ),
            stateStore: stateStore,
            configStore: configStore,
            workingSetSignalCoalesceDelay: .milliseconds(10),
            onNotifyChange: { id, ws in counter.record(id, ws) }
        )

        try await engine.ensureInitialized()

        // Create a local file while paused so pending upload stays queued until we explicitly trigger syncWithRemote.
        try await configStore.saveConfig(DriveFinderConfig(
            enabledAccountDIDs: [accountDID],
            accountHandles: [accountDID: "upload.test"],
            localDriveEnabled: false,
            backgroundSyncEnabled: false,
            showMenuBarExtra: false,
            syncPaused: true,
            pollIntervalSeconds: 60
        ))

        let tempFile = dir.root.appendingPathComponent("upload.txt")
        try Data("live upload payload".utf8).write(to: tempFile)
        let template = TestItemTemplate(
            id: "client-upload-1",
            parent: .rootContainer,
            name: "upload.txt",
            type: .plainText,
            size: 19
        )
        let created = try await engine.createItem(basedOn: template, fields: [.filename, .contents], contents: tempFile, options: [])
        let createdUUID = try #require(UUID(uuidString: created.itemIdentifier.rawValue))

        // Gate the remote commit inside syncWithRemote(force: true) to observe live upload state mid-flight.
        await gatedRemote.enableGate()
        let signalsBeforeSync = counter.workingSetCount
        let syncTask = Task {
            try await engine.syncWithRemote(force: true)
        }
        await gatedRemote.waitForGateArrival()

        // Poll boundedly for the 10ms coalesced working-set signal to flush while the upload is actively in flight.
        let signalDeadline = ContinuousClock.now + .seconds(2)
        while counter.workingSetCount <= signalsBeforeSync && ContinuousClock.now < signalDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await engine.activeUploadingItemIDs.contains(createdUUID))
        #expect(counter.workingSetCount > signalsBeforeSync)

        let liveItem = try #require(try await engine.item(for: created.itemIdentifier).value as? DriveFileProviderItem)
        #expect(liveItem.isUploading)
        #expect(!liveItem.isUploaded)
        let anchorWhileUploading = try await engine.currentSyncAnchor()

        // Release upload and verify activeUploadingItemIDs clears, sync anchor advances even at same revision, and item becomes uploaded.
        await gatedRemote.releaseGate()
        _ = try await syncTask.value
        await engine.waitForBackgroundSync()

        #expect(await engine.activeUploadingItemIDs.isEmpty)
        let finalAnchor = try await engine.currentSyncAnchor()
        #expect(finalAnchor != anchorWhileUploading)
        let finalItem = try #require(try await engine.item(for: created.itemIdentifier).value as? DriveFileProviderItem)
        #expect(!finalItem.isUploading)
        #expect(finalItem.isUploaded)
    }

    @Test func noOpEnumerateChangesSkipsOfflineAvailabilityAndListDecodes() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let host = DriveV3FakeHost()
        let owner = "did:plc:noop-changes"
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let desk = try DriveV3Desk(host, in: dir.root, code: code)
        let storage = try desk.storage()
        _ = try await storage.create(recoveryCode: code)
        _ = try await DriveFiles.text("payload", named: "Doc.txt", parent: nil, catalog: storage.load(), storage: storage)

        let replica = DriveReplica(root: dir.root.appendingPathComponent("Offline"), account: owner)
        _ = try await replica.sync(with: storage, owner: owner, enable: true)

        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: stateRoot)
        let configStore = DriveSharedConfigStore(root: stateRoot)
        let engine = DriveFileProviderEngine(
            domainID: domainID,
            displayName: "My Drive - noop.test",
            backend: .cloud(
                accountDID: owner,
                replica: replica,
                remoteProvider: { try desk.storage() },
                remoteLockURL: DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: dir.root.appendingPathComponent("Locks"))
            ),
            stateStore: stateStore,
            configStore: configStore
        )

        let anchor = try await engine.currentSyncAnchor()
        let availabilityCallsBefore = await replica.offlineAvailabilityCallCount
        let listDecodesBefore = await replica.listDecodeCount
        let stateWritesBefore = await stateStore.diskWriteCount

        // No-op enumerateChanges must short-circuit before offlineItemAvailability and Lists/ decodes.
        let changes = try await engine.enumerateChanges(container: .workingSet, from: anchor)
        #expect(changes.updated.isEmpty)
        #expect(changes.deleted.isEmpty)
        #expect(changes.nextAnchor == anchor)
        #expect(await replica.offlineAvailabilityCallCount == availabilityCallsBefore)
        #expect(await replica.listDecodeCount == listDecodesBefore)

        // Repeated currentSyncAnchor at same (generation, stateVersion) skips availability scan and snapshot writes.
        let repeatedAnchor = try await engine.currentSyncAnchor()
        #expect(repeatedAnchor == anchor)
        #expect(await replica.offlineAvailabilityCallCount == availabilityCallsBefore)
        #expect(await stateStore.diskWriteCount == stateWritesBefore)
    }

    @Test func domainStateStoreSeparatesSnapshotsFromMetadataCleansUpWindowAndUpgradesSchema1() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let stateRoot = dir.root.appendingPathComponent("SyncState")
        let domainID = "separated-snapshot-domain"
        let store = DriveDomainStateStore(domainID: domainID, root: stateRoot)

        var largeItems: [UUID: DriveItemStamp] = [:]
        var sampleID = UUID()
        for idx in 0..<120 {
            let id = UUID()
            if idx == 0 { sampleID = id }
            largeItems[id] = DriveItemStamp(
                parentRawID: NSFileProviderItemIdentifier.rootContainer.rawValue,
                name: "Document-\(idx)-with-a-longer-filename.txt",
                contentVersion: Data("v-\(idx)".utf8),
                metadataVersion: Data("m-\(idx)".utf8),
                isTrashed: false,
                isFolder: false,
                isHidden: false
            )
        }

        try await store.recordSnapshot(generation: 1, stateVersion: 1, items: largeItems)
        #expect(await store.snapshotDiskWriteCount == 1)

        // Updating pinnedItemIDs, conflictItemIDs, and finderHiddenTrash must NOT rewrite snapshot files.
        _ = try await store.setPinned([sampleID], pinned: true)
        _ = try await store.setConflictItemIDs([sampleID])
        try await store.hideInFinderTrash(id: sampleID, trashedAt: Date())
        #expect(await store.snapshotDiskWriteCount == 1)

        let primaryBytes = try Data(contentsOf: store.stateFileURL).count
        let snapshotFiles = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
            .filter { $0.hasSuffix(".json") }
        #expect(snapshotFiles.count == 1)
        let snapshotBytes = try Data(contentsOf: store.snapshotsDirectoryURL.appendingPathComponent(snapshotFiles[0])).count
        #expect(primaryBytes < snapshotBytes / 4)

        // Recording >64 snapshots automatically cleans up evicted snapshot files beyond the 64-snapshot window.
        let smallStamp = try #require(largeItems[sampleID])
        for gen in 2...70 {
            try await store.recordSnapshot(generation: gen, stateVersion: 1, items: [sampleID: smallStamp])
        }
        let retainedFiles = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
            .filter { $0.hasSuffix(".json") }
        #expect(retainedFiles.count == 64)
        #expect(await store.snapshot(forGeneration: 1, stateVersion: 1) == nil)
        #expect(await store.snapshot(forGeneration: 70, stateVersion: 1) == [sampleID: smallStamp])

        // Legacy single-file schema-1 domain-state/<hash>.json loads cleanly on upgrade and migrates on mutation.
        let legacyDomainID = "legacy-schema1-domain"
        let legacyStore = DriveDomainStateStore(domainID: legacyDomainID, root: stateRoot)
        let legacyItemID = UUID()
        let legacyStamp = DriveItemStamp(
            parentRawID: NSFileProviderItemIdentifier.rootContainer.rawValue,
            name: "Legacy.txt",
            contentVersion: Data("v1".utf8),
            metadataVersion: Data("m1".utf8),
            isTrashed: false,
            isFolder: false,
            isHidden: false
        )
        struct LegacySchema1Payload: Encodable {
            let schema = 1
            let snapshots: [DriveCatalogGenerationSnapshot]
            let finderHiddenTrash: [UUID: Date] = [:]
            let hiddenTrashVersion = 0
            let stateVersion = 3
            let conflictItemIDs: Set<UUID> = []
            let pinnedItemIDs: Set<UUID> = []
            let clientIDEntries: [DriveDomainStateStore.ClientIDEntry] = []
        }
        let legacyPayload = LegacySchema1Payload(
            snapshots: [DriveCatalogGenerationSnapshot(generation: 5, stateVersion: 3, items: [legacyItemID: legacyStamp])]
        )
        try PrivateFileStorage.writePrivateFile(try JSONEncoder().encode(legacyPayload), to: legacyStore.stateFileURL)

        #expect(await legacyStore.hasSnapshot(forGeneration: 5, stateVersion: 3))
        #expect(await legacyStore.snapshot(forGeneration: 5, stateVersion: 3) == [legacyItemID: legacyStamp])

        // Mutating metadata upgrades the file to schema 2 and moves the legacy snapshot to its external file.
        _ = try await legacyStore.setPinned([legacyItemID], pinned: true)
        #expect(await legacyStore.snapshot(forGeneration: 5, stateVersion: 3) == [legacyItemID: legacyStamp])
        let upgradedRaw = try String(contentsOf: legacyStore.stateFileURL, encoding: .utf8)
        #expect(!upgradedRaw.contains("Legacy.txt"))
    }
    #endif
}
