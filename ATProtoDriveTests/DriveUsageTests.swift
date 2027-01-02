import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Drive storage details")
struct DriveUsageTests {
    private func version(_ text: String) -> DriveVersion {
        let data = Data(text.utf8)
        return DriveVersion(size: Int64(data.count), blocks: data.isEmpty ? [] : [DriveFormat.digest(data)])
    }

    @Test func storageIsDisjointAcrossActiveFilesVersionsAndNestedTrash() async throws {
        var catalog = DriveCatalog()
        let active = try catalog.createFolder(named: "Active", parent: nil)
        let hidden = try catalog.createFolder(named: "Trash me", parent: nil)
        let deeper = try catalog.createFolder(named: "Archive", parent: hidden)
        let a = DriveItem(parent: active, name: "A", kind: .file, versions: [version("old"), version("book")])
        let b = DriveItem(parent: nil, name: "B", kind: .file, versions: [version("book")])
        let c = DriveItem(parent: deeper, name: "C", kind: .file, versions: [version("old"), version("removed")])
        let empty = DriveItem(parent: nil, name: "Empty", kind: .file, versions: [version("")])
        for file in [a, b, c, empty] { try catalog.insert(file) }
        try catalog.trash([c.id])
        try catalog.trash([hidden])
        try catalog.validate()
        let result = try await DriveUsage.measure(catalog)
        #expect(result.currentBytes == 8)
        #expect(result.previousBytes == 3)
        #expect(result.trashBytes == 10)
        #expect(result.total == 21)
        #expect(result.distinctBytes == 14)
        #expect(result.sharedBytes == 7)
        #expect(result.fileCount == 3)
        #expect(result.previousCount == 1)
        #expect(result.trashCount == 3)
        #expect(result.largest.map(\.id) == [a.id, b.id])
        #expect(result.currentItems.map(\.id) == [a.id, b.id])
        #expect(result.previousItems.map(\.id) == [a.id])
        #expect(result.previousItems.first?.bytes == 3)
        #expect(result.previousItems.first?.detailCount == 1)
        #expect(result.trashItems.count == 3)
        #expect(result.trashItems.first?.id == c.id)
        #expect(result.trashItems.first?.bytes == 10)
    }

    @Test func rankedCategoriesAreUncappedAndSortedDescendingBySize() async throws {
        var catalog = DriveCatalog()
        for number in 1...20 {
            let history = version(String(repeating: "x", count: 21 - number))
            let current = version(String(repeating: "a", count: number))
            try catalog.insert(DriveItem(name: String(number), kind: .file, versions: [history, current]))
        }
        let result = try await DriveUsage.measure(catalog)
        #expect(result.largest.count == 20)
        #expect(result.largest.prefix(6).map(\.name) == ["20", "19", "18", "17", "16", "15"])
        #expect(result.largest.last?.name == "1")
        #expect(result.previousItems.count == 20)
        #expect(result.previousItems.first?.item.name == "1")
        #expect(result.previousItems.first?.bytes == 20)
        #expect(result.previousItems.last?.item.name == "20")
        #expect(result.previousItems.last?.bytes == 1)
        #expect(result.sharedBytes == 0)
        #expect(result.total == 420)
        let empty = try await DriveUsage.measure(DriveCatalog())
        #expect(empty.total == 0)
        #expect(empty.largest.isEmpty)
        #expect(empty.previousItems.isEmpty)
        #expect(empty.trashItems.isEmpty)
    }

    @Test func catalogReclamationPrunesPreviousVersionsAndEmptiesTrash() async throws {
        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Old", parent: nil)
        let active = DriveItem(name: "Report.txt", kind: .file, versions: [version("v1"), version("v2-longer"), version("v3")])
        let trashed = DriveItem(parent: folder, name: "Scratch.txt", kind: .file, versions: [version("draft"), version("final")])
        try catalog.insert(active)
        try catalog.insert(trashed)
        try catalog.trash([folder])
        try catalog.validate()

        let pruned = try catalog.prunePreviousVersions()
        #expect(pruned == 2)
        let afterPrune = try await DriveUsage.measure(catalog)
        #expect(afterPrune.previousCount == 0)
        #expect(afterPrune.previousBytes == 0)
        #expect(afterPrune.currentBytes == 2)
        #expect(afterPrune.trashCount == 2)

        let emptied = try catalog.emptyTrash()
        #expect(emptied == 2)
        let afterEmpty = try await DriveUsage.measure(catalog)
        #expect(afterEmpty.trashCount == 0)
        #expect(afterEmpty.trashBytes == 0)
        #expect(afterEmpty.trashItems.isEmpty)
        #expect(afterEmpty.currentBytes == 2)
    }

    @MainActor @Test func storageLensOpensInPaneAndRecomputesLiveAfterCleanup() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("First", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: disk)
        let itemID = try #require(first.selection.first)
        let updated = try await DriveFiles.text("First updated", named: "Notes.txt", parent: nil, catalog: first.catalog, storage: disk, replacing: itemID)
        let trashItem = try await DriveFiles.text("Disposable", named: "Old.txt", parent: nil, catalog: updated.catalog, storage: disk)
        var trashedCatalog = trashItem.catalog
        try trashedCatalog.trash(trashItem.selection)
        _ = try await disk.save(trashedCatalog)

        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await model.load()
        model.showUsage()
        #expect(model.isShowingStorageLens)
        #expect(model.dialog == nil)

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while (model.isMeasuringUsage || model.usage == nil) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let initial = try #require(model.usage)
        #expect(initial.currentBytes == 13)
        #expect(initial.previousBytes == 5)
        #expect(initial.trashBytes == 10)

        model.prunePreviousVersions()
        while (model.busy != nil || model.isMeasuringUsage) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.usage?.previousBytes == 0)
        #expect(model.usage?.previousCount == 0)

        model.emptyTrash()
        while (model.busy != nil || model.isMeasuringUsage) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.usage?.trashBytes == 0)
        #expect(model.usage?.trashCount == 0)
        #expect(model.usage?.currentBytes == 13)

        model.closeStorageLens()
        #expect(!model.isShowingStorageLens)
    }

    @MainActor @Test func readOnlyStorageLensBlocksMutationsWhileKeepingUsageVisible() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("First", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: disk)
        let itemID = try #require(first.selection.first)
        _ = try await DriveFiles.text("Second", named: "Notes.txt", parent: nil, catalog: first.catalog, storage: disk, replacing: itemID)

        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory(), readOnly: true)
        await model.load()
        model.showUsage()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while (model.isMeasuringUsage || model.usage == nil) && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let before = try #require(model.usage)
        #expect(before.previousCount == 1)

        model.prunePreviousVersions()
        model.emptyTrash()
        #expect(model.usage == before)
    }

    @MainActor @Test func revealSelectsOnlyAVisibleItemBeforeOrAfterLoading() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Project", parent: nil)
        let file = DriveItem(parent: parent, name: "Notes", kind: .file, versions: [version("")])
        try catalog.insert(file)
        _ = try await library.disk.save(catalog)
        let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        model.navigate(to: parent, section: .files, selecting: file.id)
        await model.load()
        #expect(model.selected == file)
        model.navigate(to: nil, section: .files, selecting: file.id)
        #expect(model.selection.isEmpty)
        model.query.search = "Notes"
        model.navigate(to: parent, section: .files, selecting: file.id)
        #expect(model.query.search.isEmpty)
        #expect(model.selected == file)
        model.navigate(to: UUID(), section: .files, selecting: file.id)
        #expect(model.query.folder == nil)
        #expect(model.selection.isEmpty)
    }

    @MainActor @Test func storageLensQuickLookPopulatesPopOutPreviewWithoutMutatingStage() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("Draft body", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: disk)
        let notes = try #require(first.selection.first.flatMap { first.catalog.items[$0] })
        let second = try await DriveFiles.text("Large report contents", named: "Report.txt", parent: nil, catalog: first.catalog, storage: disk)
        let report = try #require(second.selection.first.flatMap { second.catalog.items[$0] })

        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await model.load()

        // Open a dirty Document Studio draft underneath Storage Lens.
        model.requestEdit(notes)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .document(let draft) = model.stage else {
            Issue.record("Expected Document Studio stage before opening Storage Lens")
            return
        }
        draft.text = "Unsaved edits"

        model.showUsage()
        while (model.isMeasuringUsage || model.usage == nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        model.selection = [report.id]
        #expect(model.requestQuickLook(report))
        let previewDeadline = ContinuousClock.now + .seconds(10)
        while (model.isPreparingPreview || model.popOutPreview == nil) && ContinuousClock.now < previewDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let popOutURL = try #require(model.popOutPreview)
        let popOutDir = try #require(model.popOutPreviewDirectory)
        #expect(FileManager.default.fileExists(atPath: popOutURL.path))
        #expect(model.preview == nil)
        #expect(model.stage == .document(draft))
        #expect(draft.text == "Unsaved edits")
        #expect(model.pendingStageTransition == nil)

        // Closing Storage Lens clears pop-out preview and temp directory without disturbing stage.
        model.closeStorageLens()
        #expect(!model.isShowingStorageLens)
        #expect(model.popOutPreview == nil)
        #expect(model.popOutPreviewDirectory == nil)
        #expect(!FileManager.default.fileExists(atPath: popOutDir.path))
        #expect(model.stage == .document(draft))
        #expect(draft.text == "Unsaved edits")
        model.closeStage()
    }

    @Test func formatSizeClampsNegativesAndMeasureUsesNaturalNameTieBreaker() async throws {
        #expect(DriveUsage.formatSize(0) == "0 bytes")
        #expect(DriveUsage.formatSize(-128) == "0 bytes")

        var catalog = DriveCatalog()
        let file10 = DriveItem(name: "Photo 10.png", kind: .file, versions: [version("same")])
        let file2 = DriveItem(name: "Photo 2.png", kind: .file, versions: [version("same")])
        try catalog.insert(file10)
        try catalog.insert(file2)

        let usage = try await DriveUsage.measure(catalog)
        #expect(usage.currentItems.map(\.item.name) == ["Photo 2.png", "Photo 10.png"])
        #expect(usage.sharedBytes == 4)
    }

    @Test func measureLocalDiskFootprintCountsRegularFilesAndSkipsSymlinksAndMissingDirs() async throws {
        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }

        let missing = dir.root.appendingPathComponent("DoesNotExist", isDirectory: true)
        #expect(await DriveUsage.measureLocalDiskFootprint(at: missing) == 0)

        let payload = Data(repeating: 0x41, count: 8_192)
        let realFile = try dir.file("nested/cache.bin", bytes: payload)
        let symlink = dir.root.appendingPathComponent("alias.bin")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: realFile)

        let footprint = await DriveUsage.measureLocalDiskFootprint(at: dir.root)
        #expect(footprint >= Int64(payload.count))

        // Footprint should match the single real file (symlink must not double-count).
        let singleFileValues = try realFile.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
        let expected = Int64(singleFileValues.totalFileAllocatedSize ?? singleFileValues.fileAllocatedSize ?? singleFileValues.fileSize ?? payload.count)
        #expect(footprint == expected)
    }

    @Test func localFootprintMeasuresObjectsOfflineAndBackupsAndSkipsSymlinks() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let objectsDir = folder.root.appendingPathComponent("Objects", isDirectory: true)
        let offlineDir = folder.root.appendingPathComponent("Offline/did-test", isDirectory: true)
        let backupsDir = folder.root.appendingPathComponent("Encrypted Backups", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: objectsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: offlineDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)

        let objFile = objectsDir.appendingPathComponent("a.bin")
        let offlineFile = offlineDir.appendingPathComponent("state.json")
        let backupFile = backupsDir.appendingPathComponent("backup.atdlock")
        try Data(repeating: 0xAA, count: 4096).write(to: objFile)
        try Data(repeating: 0xBB, count: 2048).write(to: offlineFile)
        try Data(repeating: 0xCC, count: 1024).write(to: backupFile)

        // Symlinks must be ignored so external files cannot inflate footprint
        let symlink = objectsDir.appendingPathComponent("link.bin")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: backupFile)

        let usage = try await DriveUsage.measure(DriveCatalog(), libraryRoot: folder.root)
        let footprint = try #require(usage.localFootprint)
        #expect(footprint.objectsCacheBytes >= 4096)
        #expect(footprint.offlineReplicaBytes >= 2048)
        #expect(footprint.encryptedBackupsBytes >= 1024)
        #expect(footprint.totalBytes == footprint.objectsCacheBytes + footprint.offlineReplicaBytes + footprint.encryptedBackupsBytes)
    }
}
