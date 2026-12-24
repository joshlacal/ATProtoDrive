import Foundation
import Testing
@testable import ATProtoDrive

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
    }

    @Test func largestFilesAreBoundedAndSortedByCurrentSize() async throws {
        var catalog = DriveCatalog()
        for number in 1...20 {
            let history = version(String(repeating: "x", count: 21 - number))
            let current = version(String(repeating: "a", count: number))
            try catalog.insert(DriveItem(name: String(number), kind: .file, versions: [history, current]))
        }
        let result = try await DriveUsage.measure(catalog)
        #expect(result.largest.map(\.name) == ["20", "19", "18", "17", "16", "15"])
        #expect(result.sharedBytes == 0)
        #expect(result.total == 420)
        let empty = try await DriveUsage.measure(DriveCatalog())
        #expect(empty.total == 0)
        #expect(empty.largest.isEmpty)
    }

    @MainActor @Test func reportIsReadyWhenPresentedAndPinsTheOpenSnapshot() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let original = try await DriveFiles.text("First", named: "Notes", parent: nil, catalog: DriveCatalog(), storage: disk)
        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await model.load()
        model.showUsage()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while model.busy != nil && clock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard case .usage(let report) = model.dialog else {
            Issue.record("Expected a ready storage report")
            return
        }
        #expect(report.currentBytes == 5)
        let updated = try await DriveFiles.text("Second", named: "Another", parent: nil, catalog: original.catalog, storage: disk)
        library.changed()
        await model.refreshIfNeeded()
        #expect(model.catalog == original.catalog)
        model.dialog = nil
        await model.refreshIfNeeded()
        #expect(model.catalog == updated.catalog)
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
}
