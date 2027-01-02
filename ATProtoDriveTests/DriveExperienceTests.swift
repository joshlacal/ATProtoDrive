import AppKit
import CoreGraphics
import FileProvider
import Foundation
import Petrel
import Testing
import UniformTypeIdentifiers
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Drive navigation, search and transfers")
struct DriveExperienceTests {
    @Test func namingOffersTheSameChoicesAsTheCatalogWithoutMakingAnEdit() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Design", parent: nil)
        _ = try catalog.createFolder(named: "Design (2)", parent: nil)
        let former = try catalog.createFolder(named: "Design (3)", parent: nil)
        try catalog.trash([former])
        let original = catalog
        let names = DriveNameReview(catalog: catalog, folder: nil)
        #expect(names.check("design") == .occupied("design (3)"))
        #expect(names.check("design (3)") == .available)
        #expect(DriveNameReview(catalog: catalog, folder: parent).check("design") == .available)
        #expect(catalog == original)
        let newFolder = try catalog.createFolder(named: "design (3)", parent: nil)
        #expect(catalog.items[newFolder]?.name == "design (3)")
    }

    @Test func renamingSearchResultsChecksTheActualParentAndPreservesExtensions() throws {
        var catalog = DriveCatalog()
        let nested = try catalog.createFolder(named: "Notes", parent: nil)
        let file = DriveItem(name: "Café.txt", kind: .file)
        try catalog.insert(file)
        try catalog.insert(DriveItem(name: "Archive.tar.gz", kind: .file))
        _ = try catalog.createFolder(named: "Other", parent: nested)
        let review = DriveNameReview(catalog: catalog, folder: nested, item: file)
        #expect(review.check(file.name) == .unchanged)
        #expect(review.check("CAFÉ.txt") == .available)
        #expect(review.check("Cafe\u{301}.txt") == .available)
        #expect(review.check("Other") == .available)
        #expect(review.check("Archive.tar.gz") == .occupied("Archive.tar (2).gz"))
        let root = DriveNameReview(catalog: catalog, folder: nil)
        #expect(root.check("Cafe\u{301}.txt") == .occupied("Café (2).txt"))
    }

    @Test func renameSuggestionsSkipTheCurrentNumberedCopy() throws {
        var catalog = DriveCatalog()
        let file = DriveItem(name: "Project brief (2).txt", kind: .file)
        try catalog.insert(file)
        try catalog.insert(DriveItem(name: "Project brief.txt", kind: .file))
        let review = DriveNameReview(catalog: catalog, folder: nil, item: file)
        #expect(review.check(file.name) == .unchanged)
        #expect(review.check("PROJECT BRIEF (2).txt") == .available)
        #expect(review.check("Project brief.txt") == .occupied("Project brief (3).txt"))
        #expect(review.check("Project brief (3).txt") == .available)
        try catalog.rename(file.id, to: "Project brief (3).txt")
        #expect(catalog.items.count == 2)
        #expect(catalog.items[file.id]?.name == "Project brief (3).txt")
    }

    @Test func nameFeedbackUsesUtf8AndRejectsInvalidInputBeforeSubmitting() throws {
        var catalog = DriveCatalog()
        let limit = String(repeating: "樹", count: 85)
        _ = try catalog.createFolder(named: limit, parent: nil)
        let review = DriveNameReview(catalog: catalog, folder: nil)
        #expect(review.check("") == .empty)
        for invalid in [" ", ".", "..", "one/two", "a:b", "a\nb", limit + "a"] {
            guard case .invalid(let reason) = review.check(invalid) else {
                Issue.record("Expected invalid name feedback")
                continue
            }
            #expect(!reason.isEmpty)
        }
        guard case .occupied(let candidate) = review.check(limit) else {
            Issue.record("Expected a shorter numbered name")
            return
        }
        #expect(candidate.utf8.count <= 255)
        #expect(try catalog.uniqueName(limit, in: nil) == candidate)
        #expect(review.check(candidate) == .available)
    }

    @MainActor @Test func documentSuggestionsUseTheFinalNameWithTheAddedExtension() throws {
        var catalog = DriveCatalog()
        try catalog.insert(DriveItem(name: "Checklist.txt", kind: .file))
        let review = DriveNameReview(catalog: catalog, folder: nil)
        let draft = DriveTextDraft(item: nil, value: "")
        draft.name = "Checklist"
        #expect(review.check(draft.filename) == .occupied("Checklist (2).txt"))
        #expect(draft.canSave)
        #expect(draft.name == "Checklist")
    }

    @MainActor @Test func aPendingNameCannotBeSavedUsingAnEarlierSuggestion() async throws {
        var catalog = DriveCatalog()
        try catalog.insert(DriveItem(name: "Untitled.txt", kind: .file))
        let lookup = DriveNameLookup()
        #expect(lookup.result(for: "Untitled.txt") == nil)
        await lookup.update(.init(name: "Untitled.txt"), catalog: catalog, folder: nil)
        #expect(lookup.result(for: "Untitled.txt") == .occupied("Untitled (2).txt"))
        #expect(lookup.result(for: "Café.txt") == nil)
        await lookup.update(.init(name: "Café.txt"), catalog: catalog, folder: nil)
        #expect(lookup.result(for: "Café.txt") == .available)
        #expect(lookup.result(for: "Cafe\u{301}.txt") == nil)
        #expect(lookup.result(for: "Untitled.txt") == nil)
    }

    @Test func folderPathsResolveWithinTheCurrentCatalog() throws {
        var catalog = DriveCatalog()
        let travel = try catalog.createFolder(named: "Travel", parent: nil)
        let notes = try catalog.createFolder(named: "Café notes", parent: travel)
        let other = try catalog.createFolder(named: "Café notes", parent: nil)
        #expect(try catalog.resolveFolder("/travel/Cafe\u{301} notes/", from: other) == notes)
        #expect(try catalog.resolveFolder("./CAFÉ NOTES", from: travel) == notes)
        #expect(try catalog.resolveFolder("../Café notes", from: travel) == other)
        #expect(try catalog.resolveFolder("..", from: notes) == travel)
        #expect(try catalog.resolveFolder("/", from: notes) == nil)
    }

    @Test func folderPathsExcludeFilesTrashAndOtherRoots() throws {
        var catalog = DriveCatalog()
        let trash = try catalog.createFolder(named: "Archive", parent: nil)
        let hidden = try catalog.createFolder(named: "Drafts", parent: trash)
        try catalog.trash([trash])
        try catalog.insert(DriveItem(name: "Readme", kind: .file))
        for path in ["", "..", "/../", "/Archive/Drafts", "Readme", "Readme/..", "file:///Archive",
                     String(repeating: "./", count: DriveFormat.maximumDepth + 1)] {
            #expect(throws: DriveError.invalidLocation) { try catalog.resolveFolder(path, from: nil) }
        }
        #expect(throws: DriveError.invalidLocation) { try catalog.resolveFolder(".", from: hidden) }
        let restoredName = try catalog.createFolder(named: "Archive", parent: nil)
        #expect(try catalog.resolveFolder("/archive", from: nil) == restoredName)
    }

    @Test func moveRejectsConflictingRootNamesEvenWhenDestinationIsEmpty() throws {
        for (first, second) in [("Notes.txt", "Notes.txt"), ("Notes.txt", "NOTES.TXT"), ("Café.txt", "Cafe\u{301}.txt")] {
            var catalog = DriveCatalog()
            let left = try catalog.createFolder(named: "Left", parent: nil)
            let right = try catalog.createFolder(named: "Right", parent: nil)
            let empty = try catalog.createFolder(named: "Empty", parent: nil)
            let version = DriveVersion(size: 0, blocks: [])
            let a = DriveItem(parent: left, name: first, kind: .file, versions: [version])
            let b = DriveItem(parent: right, name: second, kind: .file, versions: [version])
            try catalog.insert(a)
            try catalog.insert(b)
            let choices = DriveMoveTarget.choices(in: catalog, selection: [a.id, b.id], root: "My Drive")
            #expect(choices.targets.isEmpty)
            #expect(choices.conflictingName.map(DriveFormat.nameKey) == DriveFormat.nameKey(first))
            #expect(throws: DriveError.duplicateName) { try catalog.move([a.id, b.id], into: empty) }

            // Moving the parent and its selected child together only moves one root.
            let allowed = DriveMoveTarget.choices(in: catalog, selection: [left, a.id, b.id], root: "My Drive")
            #expect(allowed.conflictingName == nil)
            #expect(allowed.targets.contains { $0.folder == empty })
            try catalog.move([left, a.id, b.id], into: empty)
            #expect(catalog.items[a.id]?.parent == left)
        }
    }

    @Test func movingRequiresAnotherVisibleDestination() throws {
        var catalog = DriveCatalog()
        let design = try catalog.createFolder(named: "Design", parent: nil)
        let nested = try catalog.createFolder(named: "Sketches", parent: design)
        let child = try catalog.createFolder(named: "Old", parent: nested)
        let archive = try catalog.createFolder(named: "Archive", parent: nil)
        let trash = try catalog.createFolder(named: "Trash", parent: nil)
        _ = try catalog.createFolder(named: "Hidden", parent: trash)
        try catalog.trash([trash])
        let targets = DriveMoveTarget.choices(in: catalog, selection: [nested, child], root: "On My Mac").targets
        #expect(targets.map(\.folder) == [nil, archive])
        #expect(DriveMoveTarget.filtered(targets, by: "missing").isEmpty)
        #expect(DriveMoveTarget.filtered(targets, by: "archive").map(\.folder) == [archive])
        #expect(DriveMoveTarget.filtered(targets, by: "On My Mac").map(\.folder) == [nil])
        #expect(DriveMoveTarget.choices(in: catalog, selection: [design, archive], root: "My Drive").targets.isEmpty)
        #expect(DriveMoveTarget.choices(in: catalog, selection: [UUID()], root: "My Drive").targets.isEmpty)
        let mixed = DriveMoveTarget.choices(in: catalog, selection: [archive, child], root: "My Drive").targets
        #expect(mixed.map(\.folder) == [nil, design, nested])
        #expect(DriveMoveTarget.filtered(mixed, by: "/").map(\.folder) == [nil])
        #expect(DriveMoveTarget.filtered(mixed, by: "/Design/").map(\.folder) == [design, nested])
        #expect(DriveMoveTarget.filtered(mixed, by: "/ske").isEmpty)
        #expect(DriveMoveTarget.filtered(mixed, by: " /design/ske ").map(\.folder) == [nested])
    }

    @Test func searchSpansFoldersButNeverReturnsTrash() throws {
        var catalog = DriveCatalog()
        let active = try catalog.createFolder(named: "Travel", parent: nil)
        let archived = try catalog.createFolder(named: "Archive", parent: nil)
        let empty = DriveVersion(size: 0, blocks: [])
        let first = DriveItem(parent: active, name: "Trip 1.txt", kind: .file, date: Date(timeIntervalSince1970: 100), versions: [empty])
        let last = DriveItem(name: "Trip 11.txt", kind: .file, date: Date(timeIntervalSince1970: 200), versions: [empty])
        let photo = DriveItem(parent: active, name: "Trip 2.jpg", kind: .file, date: Date(timeIntervalSince1970: 300), versions: [empty])
        let hidden = DriveItem(parent: archived, name: "Trip 3.txt", kind: .file, versions: [empty])
        for item in [first, last, photo, hidden] { try catalog.insert(item) }
        try catalog.star([first.id, hidden.id], value: true)
        try catalog.trash([archived])
        #expect(DriveQuery().results(in: catalog).map(\.id) == [active, last.id])
        #expect(DriveQuery(section: .starred).results(in: catalog).map(\.id) == [first.id])
        #expect(DriveQuery(section: .trash).results(in: catalog).map(\.id) == [archived])
        #expect(DriveQuery(section: .recent, sort: .date, ascending: false).results(in: catalog).map(\.id) == [photo.id, last.id, first.id])
        #expect(DriveQuery(search: "TRIP").results(in: catalog).map(\.id) == [first.id, photo.id, last.id])
        #expect(DriveQuery(search: "trip", filter: .images).results(in: catalog).map(\.id) == [photo.id])
        #expect(DriveQuery(folder: active, filter: .documents).results(in: catalog).map(\.id) == [first.id])
        let share = try catalog.projection(of: [active, first.id])
        #expect(share.items.count == 3)
        #expect(share.items[first.id]?.parent == active)
        #expect(share.items[hidden.id] == nil)
    }

    @Test func folderSearchIncludesDescendantsAndKeepsOtherSectionsIndependent() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Trip", parent: nil)
        let child = try catalog.createFolder(named: "Notes", parent: parent)
        let deleted = try catalog.createFolder(named: "Removed", parent: child)
        let direct = DriveItem(parent: parent, name: "Trip.txt", kind: .file)
        let nested = DriveItem(parent: child, name: "Trip.md", kind: .file)
        let other = DriveItem(name: "Trip.csv", kind: .file)
        let hidden = DriveItem(parent: deleted, name: "Trip.jpg", kind: .file)
        for item in [direct, nested, other, hidden] { try catalog.insert(item) }
        try catalog.trash([deleted])
        try catalog.star([other.id], value: true)
        var query = DriveQuery(folder: parent, search: " trip ")
        #expect(query.results(in: catalog).count == 4)
        query.searchInFolder = true
        #expect(Set(query.results(in: catalog).map(\.id)) == [direct.id, nested.id])
        query.search = " "
        #expect(query.results(in: catalog).map(\.id) == [child, direct.id])
        query.search = "trip"
        query.section = .starred
        #expect(query.results(in: catalog).map(\.id) == [other.id])
    }

    @Test func foldersWithExtensionsOnlyAppearInFolderAndAllFilters() {
        for name in ["Trip.csv", "Notes.MD", "Project.pages", "Photos.atdlock", "Sunset.jpg", "Film.mp4"] {
            let item = DriveItem(name: name, kind: .folder)
            let filters = DriveFilter.allCases.filter { $0.matches(item) }
            #expect(filters == [.all, .folders])
            #expect(item.compactKindLabel == "Folder")
        }
        #expect(DriveFilter.documents.matches(DriveItem(name: "Trip.csv", kind: .file)))
        #expect(DriveFilter.archives.matches(DriveItem(name: "Copy.ATDLOCK", kind: .file)))
    }

    @Test func narrowKindFallbackKeepsRecognizableExtensions() {
        let examples = ["Trip.Csv": "CSV", "Read.me.md": "MD", "Track.mp3": "MP3", "Untitled": "File",
                        "Mail.longunknownextension": "File", "Draft.???": "File", "Plan.📋": "File"]
        for (name, short) in examples {
            let item = DriveItem(name: name, kind: .file)
            #expect(item.compactKindLabel == short)
        }
    }

    @Test func narrowSizeFallbackUsesLocalizedByteUnitsAndKeepsLargerUnits() {
        func file(_ size: Int64) -> DriveItem {
            DriveItem(name: "Brief.txt", kind: .file, versions: [DriveVersion(size: size, blocks: [])])
        }
        for size: Int64 in [0, 1, 122, 999] {
            let item = file(size)
            #expect(item.compactSizeLabel(locale: Locale(identifier: "en_US")) == "\(size)B")
            #expect(item.compactSizeLabel(locale: Locale(identifier: "fr_FR")) == "\(size)o")
            #expect(item.displaySize == ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        for item in [file(1_000), file(1_222), file(9_999), file(8_000_000), DriveItem(name: "Folder", kind: .folder)] {
            #expect(item.compactSizeLabel() == item.displaySize)
        }
    }

    @Test func detailFiltersCombineWithTypeAndResetWithoutChangingOrderOrScope() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Reports", parent: nil)
        let large = DriveVersion(size: 10_000_000, blocks: [])
        let small = DriveVersion(size: 9_999_999, blocks: [])
        let report = DriveItem(parent: parent, name: "Annual.txt", kind: .file, versions: [large, small])
        let image = DriveItem(parent: parent, name: "Annual.jpg", kind: .file, versions: [large])
        for item in [report, image] { try catalog.insert(item) }
        try catalog.star([image.id], value: true)
        var query = DriveQuery(folder: parent, search: "Annual", filter: .documents, criterion: .versions,
                               searchInFolder: true, sort: .size, ascending: false)
        #expect(query.results(in: catalog).map(\.id) == [report.id])
        query.criterion = .large
        #expect(query.results(in: catalog).isEmpty)
        query.filter = .all
        #expect(query.results(in: catalog).map(\.id) == [image.id])
        query.criterion = .starred
        #expect(query.results(in: catalog).map(\.id) == [image.id])
        query.clearFilters()
        #expect(!query.hasFilters)
        #expect(query.scopedFolder == parent)
        #expect(query.term == "Annual")
        #expect(query.results(in: catalog).map(\.id) == [image.id, report.id])
    }

    @Test func gridRangeFollowsVisibleOrderInEitherDirection() {
        let items = (1...5).map { DriveItem(name: "\($0).txt", kind: .file) }
        let anchor = items[2].id
        let remaining: Set<UUID> = [items[1].id, items[3].id]
        #expect(DriveGridRange.anchor(anchor, selected: remaining, in: items) == items[1].id)
        #expect(DriveGridRange.anchor(items[3].id, selected: remaining, in: items) == items[3].id)
        #expect(DriveGridRange.anchor(anchor, selected: [], in: items) == nil)
        #expect(DriveGridRange.ids(from: anchor, through: items[4].id, in: items) == Set(items[2...].map(\.id)))
        #expect(DriveGridRange.ids(from: anchor, through: items[1].id, in: items) == Set(items[1...2].map(\.id)))
        #expect(DriveGridRange.ids(from: anchor, through: anchor, in: items) == [anchor])
        #expect(DriveGridRange.ids(from: UUID(), through: anchor, in: items) == nil)
    }

    @MainActor @Test func groupSelectionSavesOncePreservesHistoryAndRejectsConflicts() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let original = browser.catalog
        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let reading = try #require(browser.visible.first { $0.name == "Reading list.md" })
        let ids: Set<UUID> = [brief.id, reading.id]
        browser.query.filter = .documents
        browser.prepareGroup(ids)
        @MainActor func finish() async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while browser.busy != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(browser.busy == nil)
        }
        browser.group(ids, in: nil, named: "Design")
        try await finish()
        #expect(browser.problem != nil)
        #expect(try await library.disk.load() == original)
        #expect(browser.dialog != nil)
        browser.group(ids, in: nil, named: "Reference")
        try await finish()
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        #expect(browser.query.filter == .all)
        let group = try #require(browser.selected)
        #expect(group.name == "Reference")
        let saved = try await library.disk.load()
        #expect(saved.revision == original.revision + 1)
        #expect(saved.items[brief.id]?.parent == group.id)
        #expect(saved.items[brief.id]?.versions == brief.versions)
        #expect(saved.items[reading.id]?.parent == group.id)
        #expect(saved.items[reading.id]?.starred == true)
        browser.query.search = "Project"
        browser.prepareGroup(ids)
        #expect(browser.dialog == nil)
    }

    @MainActor private func finishChange(_ browser: DriveBrowser) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(browser.busy == nil)
        try #require(browser.problem == nil)
    }

    @MainActor private func finishPreview(_ browser: DriveBrowser) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.isPreparingPreview, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!browser.isPreparingPreview)
        try #require(browser.busy == nil)
    }

    @MainActor @Test func quickLookLatestSpaceWinsAndRepeatedSpaceCloses() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()
        let first = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let second = try #require(browser.visible.first { $0.name == "Reading list.md" })
        browser.selection = [first.id]
        browser.quickLook(first)
        browser.quickLook(first)
        try await finishPreview(browser)
        #expect(browser.preview == nil && browser.previewDirectory == nil)

        browser.quickLook(first)
        browser.selection = [second.id]
        browser.selection = [first.id]
        try await finishPreview(browser)
        #expect(browser.preview == nil && browser.previewDirectory == nil)

        browser.quickLook(first)
        browser.selection = [second.id]
        browser.quickLook(second)
        try await finishPreview(browser)
        let file = try #require(browser.preview)
        let directory = try #require(browser.previewDirectory)
        #expect(file.lastPathComponent == second.name)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("The Peregrine"))
        browser.quickLook(second)
        #expect(browser.preview == nil && browser.previewDirectory == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        var unrelatedFinished = false
        browser.run("Importing files") {
            try Task.checkCancellation()
            unrelatedFinished = true
        }
        browser.selection = [first.id]
        #expect(!browser.quickLook(first))
        try await finishChange(browser)
        #expect(unrelatedFinished && browser.preview == nil)
    }

    @MainActor @Test func quickLookLatestSelectionRejectsALateReadAfterReturningToTheSameItem() async throws {
        actor PausedRead: DriveStorage {
            let disk: DiskDriveStorage
            private var gate: CheckedContinuation<Void, Never>?
            var waiting: Bool { gate != nil }
            init(_ disk: DiskDriveStorage) { self.disk = disk }
            func load() async throws -> DriveCatalog { try await disk.load() }
            func get(_ block: DriveBlock) async throws -> Data {
                await withCheckedContinuation { gate = $0 }
                // Simulate a storage provider returning an error after cancellation.
                throw DriveError.invalidBlock
            }
            func resume() { gate?.resume(); gate = nil }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog { throw DriveError.cannotWrite }
        }
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let source = PausedRead(library.disk)
        let browser = DriveBrowser(storage: source, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()
        let first = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let second = try #require(browser.visible.first { $0.name == "Reading list.md" })
        browser.selection = [first.id]
        browser.quickLook(first)
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await source.waiting), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let waiting = await source.waiting
        try #require(waiting)
        browser.selection = [second.id]
        browser.selection = [first.id]
        await source.resume()
        try await finishPreview(browser)
        #expect(browser.preview == nil && browser.previewDirectory == nil)
        #expect(browser.selection == [first.id])
    }

    @MainActor @Test func replacingSelectionNeverDisplaysAnOldPreviewOrMutatesSelectionOnLateThumbnail() async throws {
        actor ControlledPreviewStorage: DriveStorage {
            let disk: DiskDriveStorage
            private var gatedDigests: Set<String> = []
            private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
            private var completedReads: [String: Int] = [:]

            init(_ disk: DiskDriveStorage) { self.disk = disk }

            func gate(_ digest: String) {
                gatedDigests.insert(digest)
            }

            func isWaiting(for digest: String) -> Bool {
                !(waiters[digest]?.isEmpty ?? true)
            }

            func completedCount(for digest: String) -> Int {
                completedReads[digest, default: 0]
            }

            func release(_ digest: String) {
                gatedDigests.remove(digest)
                let continuations = waiters.removeValue(forKey: digest) ?? []
                for continuation in continuations {
                    continuation.resume()
                }
            }

            func load() async throws -> DriveCatalog { try await disk.load() }

            func get(_ block: DriveBlock) async throws -> Data {
                if gatedDigests.contains(block.key) {
                    await withCheckedContinuation { continuation in
                        waiters[block.key, default: []].append(continuation)
                    }
                }
                // Deliberately ignore Task cancellation to simulate a late-completing read.
                let data = try await disk.get(block)
                completedReads[block.key, default: 0] += 1
                return data
            }

            func commit(
                _ catalog: DriveCatalog,
                replacing before: DriveCatalog,
                from source: any DriveReadable,
                progress: @escaping DriveProgress
            ) async throws -> DriveCatalog {
                throw DriveError.cannotWrite
            }
        }

        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)

        // Add a small PNG image so we can also exercise a late-finishing thumbnail read.
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 64,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pixels = try #require(bitmap.bitmapData)
        pixels.update(repeating: 180, count: bitmap.bytesPerPlane)
        let pngBytes = try #require(bitmap.representation(using: .png, properties: [:]))
        let photoURL = try folder.file("Cover.png", bytes: pngBytes)
        let seededCatalog = try await library.disk.load()
        _ = try await DriveFiles.importItems([photoURL], into: nil, catalog: seededCatalog, storage: library.disk)

        let source = ControlledPreviewStorage(library.disk)
        let browser = DriveBrowser(storage: source, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()

        let first = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let second = try #require(browser.visible.first { $0.name == "Reading list.md" })
        let photo = try #require(browser.visible.first { $0.name == "Cover.png" })
        let firstDigest = try #require(first.current?.blocks?.first)
        let photoDigest = try #require(photo.current?.blocks?.first)

        func waitUntilWaiting(for digest: String) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await source.isWaiting(for: digest)), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let waiting = await source.isWaiting(for: digest)
            try #require(waiting)
        }

        func waitUntilCompleted(for digest: String, count target: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while (await source.completedCount(for: digest)) < target, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let completed = await source.completedCount(for: digest)
            try #require(completed >= target)
        }

        // 1. Replacing selection while a preview read is in-flight must never display the old preview
        //    even when the old read ignores cancellation and returns valid bytes late.
        await source.gate(firstDigest)
        browser.selection = [first.id]
        #expect(browser.quickLook(first))
        try await waitUntilWaiting(for: firstDigest)

        browser.selection = [second.id]
        await source.release(firstDigest)
        try await waitUntilCompleted(for: firstDigest, count: 1)
        await Task.yield()
        try await finishPreview(browser)
        #expect(browser.selection == [second.id])
        #expect(browser.preview == nil)
        #expect(browser.previewDirectory == nil)
        #expect(browser.previewState == .idle)

        // 2. Navigating to a new preview while an earlier preview read is in-flight must keep the
        //    new preview active after the older read completes late.
        await source.gate(firstDigest)
        browser.selection = [first.id]
        #expect(browser.quickLook(first))
        try await waitUntilWaiting(for: firstDigest)

        browser.requestRailSelect(second)
        try await finishPreview(browser)
        let secondPreview = try #require(browser.preview)
        #expect(secondPreview.lastPathComponent == second.name)
        #expect(browser.selection == [second.id])
        #expect(browser.stage == .quickPreview(second))

        await source.release(firstDigest)
        try await waitUntilCompleted(for: firstDigest, count: 2)
        await Task.yield()
        try await finishPreview(browser)
        #expect(browser.selection == [second.id])
        #expect(browser.stage == .quickPreview(second))
        #expect(browser.preview == secondPreview)
        #expect(browser.preview?.lastPathComponent == second.name)
        #expect(browser.previewState == .ready(secondPreview))

        // 3. A thumbnail fetch for an earlier file finishing late must preserve the selected file
        //    and its active preview.
        await source.gate(photoDigest)
        let lateThumbnail = Task {
            try? await browser.thumbnails.image(photo, from: source)
        }
        try await waitUntilWaiting(for: photoDigest)
        #expect(browser.selection == [second.id])
        await source.release(photoDigest)
        let rendered = await lateThumbnail.value
        #expect(rendered != nil)
        #expect(browser.selection == [second.id])
        #expect(browser.selected?.id == second.id)
        #expect(browser.preview == secondPreview)
    }

    @MainActor @Test func quickLookRefusesOversizedFilesWithoutCreatingPreviewDirectory() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        let blockCount = Int(DriveFormat.maximumQuickLookBytes / Int64(DriveFormat.blockSize)) + 1
        let blocks = (0..<blockCount).map { index -> String in
            let hex = String(index, radix: 16)
            return String(repeating: "0", count: 64 - hex.count) + hex
        }
        let oversized = DriveItem(
            name: "Huge.bin",
            kind: .file,
            versions: [DriveVersion(size: Int64(blockCount) * Int64(DriveFormat.blockSize), blocks: blocks)]
        )
        let smallData = Data("Small previewable note".utf8)
        let smallKey = try await library.disk.store(smallData)
        let smallItem = DriveItem(
            name: "Small.txt",
            kind: .file,
            versions: [DriveVersion(size: Int64(smallData.count), blocks: [smallKey])]
        )
        var catalog = DriveCatalog()
        try catalog.insert(smallItem)
        try catalog.insert(oversized)
        try await library.disk.commit(catalog.nextRevision(), replacing: 0)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()
        let loadedSmall = try #require(browser.visible.first { $0.id == smallItem.id })
        let loaded = try #require(browser.visible.first { $0.id == oversized.id })

        // 1. When no preview stage is open, oversized Quick Look reports in workspaceProblem so the banner renders.
        browser.selection = [loaded.id]
        #expect(!browser.quickLook(loaded))
        #expect(browser.stage == nil)
        #expect(browser.preview == nil && browser.previewDirectory == nil)
        #expect(browser.workspaceProblem == DriveError.previewTooLarge.localizedDescription)
        #expect(browser.previewProblem == nil)
        #expect(browser.problem == DriveError.previewTooLarge.localizedDescription)
        browser.clearError(for: .workspace)

        // 2. When switching inside an active Quick Preview stage to an oversized file, stage updates to the
        //    oversized item and records the failure in .quickPreview without polluting workspaceProblem.
        browser.selection = [loadedSmall.id]
        #expect(browser.quickLook(loadedSmall))
        try await finishPreview(browser)
        #expect(browser.stage == .quickPreview(loadedSmall))
        #expect(browser.preview != nil)

        browser.selection = [loaded.id]
        #expect(!browser.quickLook(loaded))
        #expect(browser.stage == .quickPreview(loaded))
        #expect(browser.preview == nil && browser.previewDirectory == nil)
        #expect(browser.previewState == .failed(DriveError.previewTooLarge.localizedDescription))
        #expect(browser.previewProblem == DriveError.previewTooLarge.localizedDescription)
        #expect(browser.workspaceProblem == nil)
    }

    @MainActor @Test func canQuickLookExcludesFoldersTrashedItemsAndEncryptedArchives() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        var catalog = DriveCatalog()
        let dirID = try catalog.createFolder(named: "Docs", parent: nil)
        let file = DriveItem(name: "Notes.txt", kind: .file, versions: [DriveVersion(size: 5, blocks: [DriveFormat.digest(Data("hello".utf8))])])
        let archive = DriveItem(name: "Vault.\(DriveArchive.fileExtension)", kind: .file, versions: [DriveVersion(size: 10, blocks: [DriveFormat.digest(Data(repeating: 1, count: 10))])])
        let trashed = DriveItem(name: "Deleted.txt", kind: .file, versions: [DriveVersion(size: 5, blocks: [DriveFormat.digest(Data("hello".utf8))])])
        try catalog.insert(file)
        try catalog.insert(archive)
        try catalog.insert(trashed)
        try catalog.trash([trashed.id])
        try await library.disk.commit(catalog.nextRevision(), replacing: 0)

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()

        let loadedDir = try #require(browser.catalog.items[dirID])
        let loadedFile = try #require(browser.catalog.items[file.id])
        let loadedArchive = try #require(browser.catalog.items[archive.id])
        let loadedTrashed = try #require(browser.catalog.items[trashed.id])

        #expect(browser.canQuickLook(loadedFile))
        #expect(!browser.canQuickLook(loadedDir))
        #expect(!browser.canQuickLook(loadedArchive))
        #expect(!browser.canQuickLook(loadedTrashed))

        browser.selection = [loadedArchive.id]
        #expect(!browser.quickLook(loadedArchive))
        #expect(browser.preview == nil && browser.previewDirectory == nil)

        browser.openInlinePreview(for: loadedArchive)
        #expect(browser.stage == .quickPreview(loadedArchive))
        #expect(!browser.isPreparingPreview)
        #expect(browser.preview == nil && browser.previewDirectory == nil)
    }

    @MainActor @Test func nonBlockingPreviewReportsProgressKeepsDriveInteractiveAndCancelsCleanly() async throws {
        actor GatedCloudStorage: DriveStorage {
            let disk: DiskDriveStorage
            private var gate: CheckedContinuation<Void, Never>?
            var waiting: Bool { gate != nil }
            init(_ disk: DiskDriveStorage) { self.disk = disk }
            func load() async throws -> DriveCatalog { try await disk.load() }
            func get(_ block: DriveBlock) async throws -> Data {
                await withCheckedContinuation { gate = $0 }
                try Task.checkCancellation()
                return try await disk.get(block)
            }
            func resume() { gate?.resume(); gate = nil }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog { throw DriveError.cannotWrite }
        }

        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let source = GatedCloudStorage(library.disk)
        let browser = DriveBrowser(storage: source, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        browser.selection = [brief.id]
        #expect(browser.quickLook(brief))

        // Preview loading must not acquire the single-slot busy lock or disable canAdd.
        #expect(browser.busy == nil)
        #expect(browser.canAdd)
        #expect(browser.isPreparingPreview)
        if case .loading(let loadingID, let completed, let total) = browser.previewState {
            #expect(loadingID == brief.id)
            #expect(completed == 0)
            #expect(total == brief.current?.size)
        } else {
            Issue.record("Expected loading previewState")
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while !(await source.waiting), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await source.waiting)

        // Cancel preview cleanly without leaving stale errors or directories.
        browser.cancelPreview()
        await source.resume()
        try await finishPreview(browser)
        #expect(browser.previewState == .idle)
        #expect(browser.preview == nil && browser.previewDirectory == nil)
        #expect(browser.problem == nil)
    }

    @MainActor @Test func popOutPreviewItemsOrdersReadyFolderItemsAndExcludesArchives() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let archiveBytes = Data(repeating: 0xAA, count: 64)
        let archiveURL = try folder.file("Backup.\(DriveArchive.fileExtension)", bytes: archiveBytes)
        let current = try await library.disk.load()
        _ = try await DriveFiles.importItems([archiveURL], into: nil, catalog: current, storage: library.disk)

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        browser.selection = [brief.id]
        #expect(browser.quickLook(brief))
        try await finishPreview(browser)

        await browser.preparePopOutPreview()
        let active = try #require(browser.popOutPreview)
        #expect(browser.popOutPreviewItems.contains(active))
        #expect(browser.popOutPreviewItems.count > 1)
        #expect(!browser.popOutPreviewItems.contains { $0.pathExtension.lowercased() == DriveArchive.fileExtension })
        let expectedNames = browser.visible.filter { browser.canQuickLook($0) }.map(\.name)
        let actualNames = browser.popOutPreviewItems.map(\.lastPathComponent)
        #expect(actualNames == expectedNames)
    }

    @MainActor @Test func trashReceiptRevealsTheSavedNameAndFolderAfterACollision() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        var catalog = try await library.disk.load()
        let sketches = try #require(catalog.items.values.first { $0.name == "Sketches" })
        try catalog.trash([sketches.id])
        let replacement = try catalog.createFolder(named: sketches.name, parent: sketches.parent)
        _ = try await library.disk.save(catalog)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: nil, section: .trash)
        browser.query.search = "Sketch"
        browser.selection = [sketches.id]
        browser.trashOrRestore()
        try await finishChange(browser)
        let result = try #require(browser.hiddenResult)
        #expect(result.kind == .restored && result.target.id == sketches.id)
        #expect(result.target.name == "Sketches (2)")
        #expect(result.target.parent == sketches.parent)
        #expect(result.title(in: browser.catalog, root: "Files") == "Restored to Design")
        #expect(browser.query.search == "Sketch" && browser.selection.isEmpty)
        browser.navigate(to: result.target.parent, section: .files, selecting: result.target.id)
        #expect(browser.selection == [sketches.id] && browser.hiddenResult == nil)
        #expect(browser.catalog.items[replacement]?.name == "Sketches")
    }

    @MainActor @Test func delayedRestoreProtectsNewerSelectionsAndReportsOnlyHiddenItems() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        var catalog = try await library.disk.load()
        let sketches = try #require(catalog.items.values.first { $0.name == "Sketches" })
        let old = try #require(catalog.items.values.first { $0.name == "Old drafts" })
        let design = try #require(sketches.parent)
        try catalog.trash([sketches.id])
        _ = try await library.disk.save(catalog)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: nil, section: .trash)
        browser.selection = [old.id, sketches.id]
        browser.trashOrRestore()
        browser.navigate(to: nil, section: .files, selecting: design)
        try await finishChange(browser)
        #expect(browser.selection == [design])
        #expect(browser.hiddenResult?.ids == [sketches.id])
        #expect(browser.visible.contains { $0.id == old.id })
        var updated = try await library.disk.load()
        try updated.move([sketches.id], into: nil)
        _ = try await library.disk.save(updated)
        await browser.load()
        #expect(browser.hiddenResult == nil && browser.selection == [design])
    }

    @MainActor @Test func failedRestoreDoesNotClaimSuccess() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: nil, section: .trash)
        let old = try #require(browser.visible.first)
        browser.selection = [old.id]
        var changed = browser.catalog
        _ = try changed.createFolder(named: "Another window", parent: nil)
        _ = try await library.disk.save(changed)
        browser.trashOrRestore()
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.problem == DriveError.conflict.localizedDescription)
        #expect(browser.hiddenResult == nil && browser.selection == [old.id])
    }

    @MainActor @Test func renameKeepsSearchAndOffersTheSameItemWhenItStopsMatching() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.query.search = "design"
        let design = try #require(browser.visible.first { $0.name == "Design" })
        browser.selection = [design.id]
        browser.rename(design.id, to: "Design notes")
        try await finishChange(browser)
        #expect(browser.selected?.id == design.id)
        #expect(browser.hiddenResult == nil)

        browser.rename(design.id, to: "Plans")
        try await finishChange(browser)
        #expect(browser.query.search == "design")
        #expect(browser.selection.isEmpty)
        #expect(browser.hiddenResult?.kind == .renamed)
        #expect(browser.hiddenResult?.target.name == "Plans")
        browser.query.filter = .folders
        let result = try #require(browser.hiddenResult)
        #expect(result.kind == .renamed)
        #expect(result.target.id == design.id)
        browser.navigate(to: result.target.parent, section: .files, selecting: result.target.id)
        #expect(browser.selected?.name == "Plans")
        #expect(browser.hiddenResult == nil)
    }

    @MainActor @Test func renameRespectsTypeFiltersAndNewerSelections() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.query.filter = .documents
        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let other = try #require(browser.visible.first { $0.name == "Reading list.md" })
        browser.selection = [brief.id]
        browser.rename(brief.id, to: "Project brief.png")
        browser.selection = [other.id]
        try await finishChange(browser)
        #expect(browser.query.filter == .documents)
        #expect(browser.selected?.id == other.id)
        #expect(browser.hiddenResult?.target.id == brief.id)
        browser.query.clearFilters()
        #expect(browser.hiddenResult == nil)
        #expect(browser.selected?.id == other.id)
    }

    @MainActor @Test func hiddenAdditionsRespectFiltersAndRefreshTheirTargets() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.query.filter = .documents
        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        browser.selection = [brief.id]
        browser.update("Creating folder", reveal: .added) { try [$0.createFolder(named: "Plans", parent: nil)] }
        try await finishChange(browser)
        let added = try #require(browser.hiddenResult?.target)
        #expect(added.name == "Plans")
        #expect(browser.selection == [brief.id])
        #expect(browser.query.filter == .documents)
        browser.query.clearFilters()
        #expect(browser.hiddenResult == nil)
        browser.query.filter = .folders
        browser.saveText("draft", name: "Report.txt", id: nil)
        try await finishChange(browser)
        #expect(browser.hiddenResult?.target.name == "Report.txt")
        browser.dismissResult()
        #expect(browser.hiddenResult == nil)
        browser.saveTextCopy("copy", name: "Report.txt")
        try await finishChange(browser)
        let copy = try #require(browser.hiddenResult?.target)
        #expect(copy.name == "Report (2).txt")
        #expect(browser.notice == nil)
        var latest = try await library.disk.load()
        try latest.move([copy.id], into: added.id)
        _ = try await library.disk.save(latest)
        await browser.load(synchronize: false)
        #expect(browser.hiddenResult?.target.parent == added.id)
        latest = try await library.disk.load()
        try latest.trash([added.id])
        _ = try await library.disk.save(latest)
        await browser.load(synchronize: false)
        #expect(browser.hiddenResult == nil)
    }

    @MainActor @Test func duplicateAndImportsReportOnlyHiddenRoots() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root.appendingPathComponent("Drive"), isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let design = try #require(browser.visible.first { $0.name == "Design" })
        browser.query.search = "brief.txt"
        let brief = try #require(browser.visible.first)
        browser.selection = [brief.id]
        browser.duplicate()
        try await finishChange(browser)
        #expect(browser.selection == [brief.id])
        #expect(browser.hiddenResult?.target.name == "Project brief (2).txt")
        browser.query.search = ""
        #expect(browser.hiddenResult == nil)
        let a = try directory.file("Alpha.png", bytes: Data([1]))
        let z = try directory.file("Zebra.png", bytes: Data([2]))
        let note = try directory.file("Notes.txt", bytes: Data([3]))
        browser.query.filter = .documents
        browser.importFiles([z, note, a])
        try await finishChange(browser)
        #expect(browser.selected?.name == "Notes.txt")
        #expect(browser.hiddenResult?.ids.count == 2)
        #expect(browser.hiddenResult?.target.name == "Alpha.png")
        #expect(browser.notice == nil)
        browser.query.clearFilters()
        browser.selection = [design.id]
        browser.importFiles([note], into: design.id)
        try await finishChange(browser)
        #expect(browser.selection == [design.id])
        #expect(browser.hiddenResult?.target.parent == design.id)
        #expect(browser.notice == nil)
        browser.navigate(to: design.id, section: .files, selecting: browser.hiddenResult?.target.id)
        #expect(browser.selected?.name == "Notes.txt")
        #expect(browser.hiddenResult == nil)
    }

    @MainActor @Test func asyncAdditionsNeverOverrideNewerSelectionOrSearch() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let design = try #require(browser.visible.first { $0.name == "Design" })
        // Change UI state before the queued main-actor task can start.
        browser.saveText("hello", name: "Hello.txt", id: nil)
        browser.selection = [design.id]
        try await finishChange(browser)
        #expect(browser.selection == [design.id])
        #expect(browser.hiddenResult == nil)
        browser.saveText("hi", name: "Hello again.txt", id: nil)
        browser.query.search = "Hello"
        try await finishChange(browser)
        #expect(browser.query.search == "Hello")
        #expect(browser.visible.count == 2)
        #expect(browser.selection.isEmpty)
        #expect(browser.hiddenResult == nil)
        browser.query.search = ""
        browser.saveText("latest", name: "Select me.txt", id: nil)
        try await finishChange(browser)
        #expect(browser.selected?.name == "Select me.txt")
    }

    @MainActor @Test func trashingOpenFolderOrAncestorRecoversWithoutResettingSearch() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let original = browser.catalog
        let design = try #require(browser.visible.first { $0.name == "Design" })
        let sketches = try #require(original.items.values.first { $0.name == "Sketches" })
        let other = try #require(browser.visible.first { $0.id != design.id })
        for target in [other, sketches, design] {
            browser.navigate(to: sketches.id, section: .files)
            browser.query.search = target.name
            browser.query.sort = .size
            browser.query.ascending = false
            browser.query.filter = .folders
            var expected = browser.query
            if target != other { expected.folder = nil }
            var draft = original
            try draft.trash([target.id])
            browser.apply(DriveChange(draft, []))
            #expect(browser.query == expected)
            browser.query.search = ""
            browser.query.clearFilters()
            #expect(browser.canAdd)
            if target != other {
                #expect(browser.visible.contains { $0.id == other.id })
                _ = try draft.createFolder(named: "Recovered", parent: browser.query.folder)
            }
            await browser.load()
        }
    }

    @MainActor @Test func refreshPrunesOnlyUnavailableFoldersAndPreservesForwardNavigation() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let source = BrowserSource.global(.localDrive)
        let session = BrowserSession(selectedSource: source)
        func path(_ name: String) throws -> BrowserPath {
            var result = BrowserPath(source: source)
            result.driveFolder = try #require(browser.catalog.items.values.first { $0.name == name }?.id)
            result.driveSection = DriveSection.files.rawValue
            return result
        }
        let root = BrowserPath(source: source)
        let design = try path("Design")
        var sketches = try path("Sketches")
        sketches.driveSelection = UUID()
        let receipts = try path("Receipts")
        var otherShare = design
        otherShare.driveShareURI = "other"
        for entry in [otherShare, root, design, sketches, receipts] { session.navigate(to: entry) }
        session.goBack()
        browser.navigate(to: sketches.driveFolder, section: .files)
        browser.query.search = "Design"
        var draft = browser.catalog
        let ancestor = try #require(design.driveFolder)
        try draft.trash([ancestor])
        _ = try await library.disk.save(draft)
        library.changed(nil)
        await browser.refreshIfNeeded()
        session.reconcileDriveFolders(in: browser.catalog)
        #expect(browser.query.folder == nil)
        #expect(browser.query.search == "Design")
        #expect(session.path == root)
        #expect(session.history == [root, otherShare, root, receipts])
        session.goBack()
        #expect(session.path == otherShare)
        session.goForward()
        #expect(session.path == root)
        session.goForward()
        #expect(session.path == receipts)
        #expect(!session.canGoForward)
    }

    @MainActor @Test func syncRecoversAfterRemoteAncestorRemoval() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: true)
        let client = await ATProtoClient(baseURL: try #require(URL(string: "https://example.invalid")))
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: "did:plc:abcdefghijklmnopqrstuvwx", handle: "demo.example",
                                           client: client, credentials: credentials, authMode: .publicOAuth)
        let remote = DriveTestSpace().drive()
        var draft = DriveCatalog()
        let parent = try draft.createFolder(named: "Parent", parent: nil)
        let child = try draft.createFolder(named: "Child", parent: parent)
        var saved = try await remote.save(draft)
        _ = try await library.replica(for: account.id).sync(with: remote, owner: account.id, enable: true)
        let browser = DriveBrowser(storage: remote, library: library, account: account, queue: .inMemory())
        await browser.load(synchronize: false)
        browser.navigate(to: child, section: .files)
        #expect(browser.query.folder == child)
        try saved.trash([parent])
        _ = try await remote.save(saved)
        browser.sync()
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem == nil)
        #expect(browser.query.folder == nil)
        #expect(browser.canAdd)
    }

    @MainActor @Test func enclosingFolderTargetsTheCurrentFolderOrOneVisibleResult() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        let design = try #require(browser.visible.first { $0.name == "Design" })
        let sketches = try #require(browser.catalog.items.values.first { $0.name == "Sketches" })
        let site = try #require(browser.catalog.items.values.first { $0.name == "Site outline.md" })
        browser.selection = [design.id]
        #expect(browser.enclosingFolderChild == nil)
        browser.navigate(to: sketches.id, section: .files)
        #expect(browser.enclosingFolderChild?.id == sketches.id)
        #expect(browser.breadcrumbChild(of: nil) == design.id)
        #expect(browser.breadcrumbChild(of: design.id) == sketches.id)
        #expect(browser.breadcrumbChild(of: sketches.id) == nil)
        browser.query.search = "."
        #expect(browser.enclosingFolderChild == nil)
        browser.selection = [site.id]
        #expect(browser.enclosingFolderChild?.parent == design.id)
        #expect(browser.breadcrumbChild(of: nil) == nil)
        browser.dialog = .goToFolder
        #expect(browser.enclosingFolderChild == nil)
        browser.dialog = nil
        browser.preview = folder.root
        #expect(browser.enclosingFolderChild == nil)
        browser.preview = nil
        browser.selection = Set(browser.visible.map(\.id))
        #expect(browser.enclosingFolderChild == nil)
        browser.navigate(to: nil, section: .trash)
        browser.selection = Set(browser.visible.map(\.id))
        #expect(browser.enclosingFolderChild == nil)
    }

    @MainActor @Test func driveKeyboardSearchSelectsTheFirstVisibleMatchWithoutOpeningIt() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        #expect(browser.selectFirstSearchResult() == nil)
        browser.query.search = ".txt"
        browser.query.filter = .documents
        browser.query.ascending = false
        let query = browser.query
        let first = try #require(browser.visible.first)
        #expect(first.name == "Project brief.txt")
        browser.selection = Set(browser.visible.map(\.id))
        #expect(browser.selectFirstSearchResult() == first.id)
        #expect(browser.selection == [first.id])
        #expect(browser.query == query)
        #expect(browser.dialog == nil && browser.preview == nil)
        browser.query.search = "missing sample"
        #expect(browser.selectFirstSearchResult() == nil)
        #expect(browser.selection.isEmpty)
    }

    @MainActor @Test func driveKeyboardOpenUsesOneCurrentVisibleItemAndRejectsStaleCommands() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root, isSample: true)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let session = BrowserSession(selectedSource: .global(.localDrive))
        var opened: [String] = []
        func action() -> DriveOpenAction? {
            DriveOpenAction(model: browser, session: session) { opened.append($0.name) }
        }
        await browser.load()
        let design = try #require(browser.visible.first { $0.name == "Design" })
        let file = try #require(browser.visible.first { $0.name == "Reading list.md" })
        #expect(action() == nil)
        browser.selection = [design.id]
        let folderAction = try #require(action())
        folderAction.perform()
        browser.selection = [design.id, file.id]
        #expect(action() == nil)
        browser.selection = [file.id]
        folderAction.perform()
        let fileAction = try #require(action())
        fileAction.perform()
        session.isLocationPickerPresented = true
        fileAction.perform()
        #expect(action() == nil)
        session.isLocationPickerPresented = false
        browser.busy = "Importing"
        #expect(action() == nil)
        browser.busy = nil
        browser.preview = folder.root
        #expect(action() == nil)
        browser.preview = nil
        browser.dialog = .goToFolder
        #expect(action() == nil)
        browser.dialog = nil
        session.selectSource(.global(.localStarred))
        fileAction.perform()
        browser.query.search = "Design"
        browser.selection = [file.id]
        #expect(action() == nil)
        browser.navigate(to: nil, section: .trash)
        browser.selection = [try #require(browser.visible.first).id]
        #expect(action() == nil)
        #expect(opened == ["Design", "Reading list.md"])
    }

    @MainActor @Test func driveCommandsReachOnlyTheWindowThatProvidesThem() async {
        let first = BrowserSession(selectedSource: .global(.localDrive))
        let other = BrowserSession(selectedSource: .global(.localDrive))
        let find = first.driveFindAction
        let refresh = first.driveRefreshAction
        first.selectSource(.global(.localTrash))
        find.perform()
        await refresh.perform()
        #expect(first.driveFindToken == 1)
        #expect(first.driveRefreshToken == 1)
        #expect(other.driveFindToken == 0)
        #expect(other.driveRefreshToken == 0)
    }

    @MainActor @Test func driveRootsAreReadyAtSelectionWithoutASecondNavigation() {
        let drive = BrowserSource.global(.localDrive)
        let session = BrowserSession(selectedSource: drive)
        #expect(session.path == BrowserPath(source: drive))
        #expect(session.history == [BrowserPath(source: drive)])
        var inside = BrowserPath(source: drive)
        inside.driveFolder = UUID()
        session.navigate(to: inside)
        #expect(session.canGoBack)
        session.goBack()
        #expect(session.path == BrowserPath(source: drive))
        for source in [BrowserSource.global(.localTrash), .global(.localRecent), .global(.localStarred),
                       .account(did: "did:plc:abcdefghijklmnopqrstuvwx", destination: .sharedDrive)] {
            session.selectSource(source)
            #expect(session.path == BrowserPath(source: source))
            #expect(session.history == [BrowserPath(source: source)])
            #expect(!session.canGoBack && !session.canGoForward)
            session.selectSource(nil)
            session.selectSource(source)
            #expect(session.history.count == 1)
        }
        session.selectSource(.global(.recovery))
        #expect(session.path == nil && session.history.isEmpty)
    }

    @MainActor @Test func navigationAndSelectionAreWindowLocal() throws {
        let a = BrowserSession()
        let b = BrowserSession()
        let root = BrowserPath(source: .global(.localDrive))
        var folder = root
        folder.driveFolder = UUID()
        a.navigate(to: root)
        a.navigate(to: folder)
        b.navigate(to: root)
        #expect(a.canGoBack)
        #expect(!b.canGoBack)
        a.goBack()
        #expect(a.path == root)
        a.goForward()
        #expect(a.path == folder)
        #expect(b.path?.driveFolder == nil)
        let restored = try JSONDecoder().decode(BrowserPath.self, from: JSONEncoder().encode(folder))
        #expect(restored == folder)
    }

    @MainActor @Test func oneShotJobsHaveNoRetryClosuresOrPlaintextMetadata() async throws {
        let queue = TransferQueue.inMemory()
        let secret = try LabyrinthFrames.generateCode()
        let title = "Verify offline backup"
        do {
            let _: Int = try await queue.driveOperation(title, kind: .backupExport) { _ in
                guard !secret.isEmpty else { return 1 }
                throw DriveError.invalidArchive
            }
            Issue.record("Expected verification failure")
        } catch DriveError.invalidArchive {}
        let job = try #require(queue.jobs.first)
        #expect(job.state == .failed)
        #expect(!queue.canRetry(jobID: job.id))
        let data = try JSONEncoder().encode(job)
        #expect(data.range(of: Data(secret.utf8)) == nil)
        #expect(job.destinationPath == nil)
    }

    @MainActor @Test func activityListsOnlyPersistentRecoveryDestinations() async throws {
        let queue = TransferQueue.inMemory()
        let url = URL(fileURLWithPath: "/tmp/Drive/Private document.atdlock")
        let opened = try await queue.driveOperation("Opening encrypted backup") { _ in url }
        #expect(opened == url)
        let temporary = try #require(queue.jobs.first)
        #expect(temporary.destinationPath == nil)
        #expect(try JSONEncoder().encode(temporary).range(of: Data("Private document".utf8)) == nil)
        _ = try await queue.driveOperation("Saving backup", recordDestination: true) { _ in url }
        let saved = try #require(queue.jobs.first(where: { $0.id != temporary.id }))
        #expect(saved.destinationPath == url.path)
    }

    @MainActor @Test func cancellationParksExactAccountAndDoesNotPublish() async throws {
        let queue = TransferQueue.inMemory()
        let did = "did:plc:abcdefghijklmnopqrstuvwx"
        let (events, signal) = AsyncStream<UUID>.makeStream()
        let operation = Task {
            try await queue.driveOperation("Uploading files", accounts: [did], onStart: { signal.yield($0) }) { _ in
                try await Task.sleep(for: .seconds(30))
                return 42
            }
        }
        var iterator = events.makeAsyncIterator()
        let first = await iterator.next()
        let jobID = try #require(first)
        let unrelated = await queue.markAccountsUnavailable(["did:plc:other"])
        #expect(unrelated.parkedJobIDs.isEmpty)
        let receipt = await queue.markAccountsUnavailable([did])
        #expect(receipt.parkedJobIDs == [jobID])
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(queue.job(id: jobID)?.state == .interrupted)
        #expect(!queue.canRetry(jobID: jobID))
    }

    @MainActor @Test func newTextDocumentClearsOnlyAnEarlierProblem() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.problem = "Earlier failure"
        browser.newTextDocument()
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        guard case .document(let draft) = browser.stage, draft.item == nil, draft.text.isEmpty else {
            Issue.record("Expected a new blank document in the inline studio stage")
            return
        }
        browser.problem = "Current failure"
        browser.newTextDocument()
        #expect(browser.problem == "Current failure")
    }

    @MainActor @Test func newDocumentsProtectNameChangesAndValidateTheFinalFilename() {
        let draft = DriveTextDraft(item: nil, value: "")
        #expect(!draft.changed && draft.canSave)
        draft.name = "Trip notes"
        #expect(draft.changed && draft.canSave)
        #expect(draft.filename == "Trip notes.txt")
        draft.name = "Trip.md"
        #expect(draft.filename == "Trip.md")
        for invalid in ["", " ", ".", "..", "Bad/name", "A:B", "Name\n", String(repeating: "x", count: 252)] {
            draft.name = invalid
            #expect(!draft.canSave && draft.changed)
        }
        draft.name = "Untitled.txt"
        #expect(!draft.changed)
        draft.text = "é"
        #expect(draft.changed && draft.canSave)
        draft.text = String(repeating: "é", count: 2 * 1024 * 1024)
        #expect(draft.canSave)
        draft.text.append("x")
        #expect(!draft.canSave && draft.changed)
    }

    @MainActor @Test func draftChangesRespectSavedBytesAndUndo() {
        let item = DriveItem(name: "Essay", kind: .file)
        let draft = DriveTextDraft(item: item, value: "Café")
        #expect(draft.filename == "Essay")
        #expect(!draft.changed && !draft.canSave)
        draft.text = "Cafe\u{301}"
        #expect(draft.changed && draft.canSave)
        draft.text = "Café"
        #expect(!draft.changed && !draft.canSave)
        draft.text = ""
        #expect(draft.changed && draft.canSave)
    }

    @MainActor @Test func documentFindWrapsAndResetsAfterEditing() async throws {
        let draft = DriveTextDraft(item: nil, value: "😀 first, FIRST")
        draft.query = "first"
        let first = try #require(await draft.find())
        draft.query = "first" // TextField commits the same value on Return.
        let second = try #require(await draft.find())
        #expect(draft.text[first] == "first" && draft.text[second] == "FIRST")
        #expect(await draft.find() == first)
        #expect(await draft.find(backwards: true) == second)
        #expect(!draft.changed)
        draft.text = "x"
        #expect(await draft.find() == nil && draft.noMatch)
        draft.query = "X"
        #expect(!draft.noMatch)
        #expect(await draft.find() == draft.text.startIndex..<draft.text.endIndex)
        draft.query = ""
        #expect(await draft.find() == nil && !draft.noMatch)
    }

    @MainActor @Test func documentFindCountsBeforeSelectingAndFollowsTheKeyboard() async throws {
        let draft = DriveTextDraft(item: nil, value: "📖 Field notes, FIELD guide, field")
        draft.query = "field"
        await draft.countMatches()
        #expect(draft.findStatus == "3 matches")
        #expect(draft.matchNumber == nil)
        let last = try #require(await draft.find(backwards: true))
        #expect(draft.text[last] == "field")
        #expect(draft.findStatus == "3 of 3")
        await draft.countMatches()
        draft.query = "field"
        let first = try #require(await draft.find())
        #expect(draft.text[first] == "Field")
        #expect(draft.findStatus == "1 of 3")
        #expect(await draft.find(backwards: true) == last)
        #expect(!draft.changed)
    }

    @MainActor @Test func documentFindInvalidatesRangesForByteChangesAndQueries() async throws {
        let draft = DriveTextDraft(item: nil, value: "Café Café")
        draft.query = "CAFÉ"
        #expect(await draft.find() != nil)
        draft.text = "Cafe\u{301} Cafe\u{301}"
        #expect(draft.findStatus == nil && draft.matchNumber == nil)
        let last = try #require(await draft.find(backwards: true))
        #expect(draft.text[last].utf8.elementsEqual("Cafe\u{301}".utf8))
        #expect(draft.findStatus == "2 of 2")
        draft.query = "missing"
        await draft.countMatches()
        #expect(draft.findStatus == "No matches")
        #expect(await draft.find() == nil)
        draft.text += " missing"
        await draft.countMatches()
        #expect(draft.findStatus == "1 match")
        draft.query = ""
        await draft.countMatches()
        #expect(draft.findStatus == nil && !draft.noMatch)
    }

    @MainActor @Test func documentFindOnlySelectsWholeCharacters() async throws {
        let draft = DriveTextDraft(item: nil, value: "👩‍💻 👩 🇺🇸\r\n")
        draft.query = "👩"
        let standalone = try #require(await draft.find())
        #expect(draft.text[standalone] == "👩")
        #expect(draft.findStatus == "1 of 1")
        for fragment in ["💻", "🇺", "\r", "\n"] {
            draft.query = fragment
            #expect(await draft.find() == nil)
            #expect(draft.noMatch && draft.matchNumber == nil)
        }
        draft.query = "\r\n"
        let newline = try #require(await draft.find())
        #expect(draft.text[newline] == "\r\n")
    }

    @MainActor @Test func findKeepsEveryShortcutInOneDisplayPassAndDropsStaleSteps() {
        let draft = DriveTextDraft(item: nil, value: "one two one")
        draft.requestFind()
        draft.query = "one"
        draft.requestFind(.next)
        draft.requestFind(.next)
        draft.requestFind(.previous)
        #expect(draft.takeFindActions() == [.show, .next, .next, .previous])
        #expect(draft.takeFindActions().isEmpty)
        draft.requestFind(.next)
        draft.query = "two"
        #expect(draft.takeFindActions().isEmpty)
        draft.requestFind(.previous)
        draft.text += " two"
        #expect(draft.takeFindActions().isEmpty)
        draft.requestFind(.next)
        draft.endFind()
        #expect(draft.takeFindActions().isEmpty)
    }

    @MainActor @Test func closingFindInvalidatesQueuedReturnsBeforeShowingTheSameQueryAgain() async throws {
        let draft = DriveTextDraft(item: nil, value: "Field FIELD field")
        draft.query = "field"
        var visible = [String]()
        let a = draft.navigateFind { visible.append(String(draft.text[$0])) }
        let b = draft.navigateFind { visible.append(String(draft.text[$0])) }
        draft.endFind()
        let c = draft.navigateFind { visible.append(String(draft.text[$0])) }
        let d = draft.navigateFind { visible.append(String(draft.text[$0])) }
        for task in [a, b, c, d] { await task.value }
        #expect(visible == ["Field", "FIELD"])
        #expect(draft.findStatus == "2 of 3")
        draft.endFind()
        let next = try #require(await draft.find())
        #expect(draft.text[next] == "field")
        #expect(!draft.changed)
    }

    @MainActor @Test func documentFindCountLimitNeverTruncatesNavigation() async throws {
        let draft = DriveTextDraft(item: nil, value: String(repeating: "a", count: 1_001) + "A")
        draft.query = "a"
        let last = try #require(await draft.find(backwards: true))
        #expect(draft.text[last] == "A")
        #expect(draft.findStatus?.contains("+") == true)
        #expect(await draft.find()?.lowerBound == draft.text.startIndex)
        draft.text = String(repeating: "a", count: 1_000)
        #expect(await draft.find(backwards: true)?.upperBound == draft.text.endIndex)
        #expect(draft.matchNumber == 1_000)
    }

    @MainActor @Test func secondWindowCannotReplaceAnOpenDraft() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("original", named: "Essay.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let item = try #require(first.catalog.items.values.first)
        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.dialog = .document(item, "original")
        let other = try await DriveFiles.text("other window", named: item.name, parent: nil, catalog: first.catalog,
                                              storage: disk, replacing: item.id)
        library.changed()
        await browser.refreshIfNeeded()
        #expect(browser.catalog == first.catalog)
        browser.saveText("my draft", name: item.name, id: item.id)
        let clock = ContinuousClock()
        let timeout = clock.now.advanced(by: .seconds(10))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem == DriveError.conflict.localizedDescription)
        #expect(browser.dialog != nil)
        #expect(try await disk.load() == other.catalog)
        browser.saveTextCopy("my draft", name: item.name)
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        let recovered = try await disk.load()
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        #expect(recovered.items[item.id] == other.catalog.items[item.id])
        let copy = try #require(recovered.items.values.first(where: { $0.name == "Essay (2).md" })?.current)
        #expect(try await DriveFiles.read(copy, from: disk, maximum: 20) == Data("my draft".utf8))
        #expect(browser.visible.count == 2)
    }

    @Test func tableHeaderOrderingMatchesMenuAndGrid() {
        var query = DriveQuery()
        query.sortOrder = [DriveOrder(field: .size, order: .reverse)]
        #expect(query.sort == .size)
        #expect(!query.ascending)
        query.sort = .date
        query.ascending = true
        #expect(query.sortOrder == [DriveOrder(field: .date)])
    }

    @MainActor @Test func savingAnOldVersionToFinderLeavesHistoryAndCurrentBytesUntouched() async throws {
        let folder = try DriveTestDirectory(), target = try DriveTestDirectory()
        defer { folder.cleanUp(); target.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let first = try await DriveFiles.text("draft", named: "Story.md", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let id = try #require(first.selection.first)
        let latest = try await DriveFiles.text("published", named: "Story.md", parent: nil, catalog: first.catalog, storage: library.disk, replacing: id)
        let item = try #require(latest.catalog.items[id])
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.dialog = .versions(item)
        browser.exportVersion(item.versions[0], of: item, to: target.root)
        let clock = ContinuousClock()
        let timeout = clock.now.advanced(by: .seconds(10))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        #expect(try Data(contentsOf: target.root.appendingPathComponent("Story.md")) == Data("draft".utf8))
        #expect(try await library.disk.load() == latest.catalog)
        #expect(try await DriveFiles.read(item.versions[1], from: library.disk, maximum: 20) == Data("published".utf8))
    }

    // MARK: Storage v3

    @MainActor private func finish(_ browser: DriveBrowser) async throws {
        let clock = ContinuousClock(), timeout = clock.now.advanced(by: .seconds(30))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.busy == nil)
    }

    @MainActor @Test func aFailedImportShowsWhatArrived() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        _ = try await storage.create(recoveryCode: code)
        let browser = DriveBrowser(storage: storage, library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        let urls = try (0..<300).map { try folder.file("File \($0).txt", bytes: Data("file \($0)".utf8)) }

        let applies = DriveV3Count(), lost = URLError(.notConnectedToInternet)
        await host.beforeEachApply { if await applies.next() > 2 { throw lost } }
        browser.importFiles(urls)
        try await finish(browser)
        let arrived = await host.stored(.item).count
        #expect(arrived > 0 && arrived < 300)
        #expect(browser.problem == "Saved \(arrived) of 300 items. \(lost.localizedDescription)")
        #expect(browser.visible.count == arrived)

        // The rest can follow without starting over.
        await host.beforeEachApply(nil)
        let shown = Set(browser.visible.map(\.name))
        browser.importFiles(urls.filter { !shown.contains($0.lastPathComponent) })
        try await finish(browser)
        #expect(browser.problem == nil)
        #expect(browser.visible.count == 300)
    }

    @MainActor @Test func itemsFromANewerAppAreMentioned() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        _ = try await storage.create(recoveryCode: code)
        let browser = DriveBrowser(storage: storage, library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        #expect(browser.newerItemsNote == nil)

        let author = try await DriveV3Author(host, code: code)
        func link() -> DriveV3Entry {
            let id = UUID()
            return .unknown(id: id, plain: Data(#"{"id":"\#(id.uuidString)","kind":"link"}"#.utf8))
        }
        try await author.put([link()])
        await browser.load()
        #expect(browser.newerItemsNote == "1 item was made with a newer version of ATProtoDrive. Update the app to see it.")
        try await author.put([link()])
        await browser.load()
        #expect(browser.newerItemsNote == "2 items were made with a newer version of ATProtoDrive. Update the app to see them.")
    }

    @MainActor @Test func aWaitSaysWhenItEnds() throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        #expect(browser.busyLabel == nil)
        browser.busy = "Uploading files"
        #expect(browser.busyLabel == "Uploading files")
        let until = Date.now.addingTimeInterval(600)
        library.setWaiting(until, for: nil)
        #expect(browser.busyLabel == "Waiting for your server until \(DriveError.time(until))")
        library.setWaiting(nil, for: nil)
        #expect(browser.busyLabel == "Uploading files")
    }

    @MainActor @Test func syncGoesOnByItselfAfterALimit() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let owner = "did:plc:alice", host = DriveV3FakeHost(), desk = try DriveV3Desk(host, in: folder.root)
        let storage = try DriveV3Storage(store: desk.mac.store(DriveV3PacedHost(host, policy: .wait { _ in })), vaultStore: desk.mac.vaults,
                                         journal: DriveV3Journal(file: desk.journalFile), known: nil)
        _ = try await storage.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        let library = DriveLibrary(root: folder.root.appending(path: "Library")), replica = library.replica(for: owner)
        let before = try await replica.sync(with: storage, owner: owner, enable: true).catalog
        _ = try await DriveFiles.text("mine", named: "Mine.txt", parent: nil, catalog: before, storage: replica)

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: owner, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory())
        await host.limit("apply", headers: ["retry-after": "2"])
        await browser.load()
        for _ in 0..<400 where browser.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem?.contains("Drive will continue") == true && browser.offlineStatus?.pending == true)
        for _ in 0..<1_000 where browser.offlineStatus?.pending != false { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.offlineStatus?.pending == false && browser.problem == nil)
        #expect(await host.stored(.item).count == 1)
    }

    @MainActor @Test func droppedEditsAreNamedUntilDismissed() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let owner = "did:plc:alice"
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        let empty = try await storage.create(recoveryCode: code)
        let made = try await DriveFiles.text("one", named: "One.txt", parent: nil, catalog: empty, storage: storage)
        let id = try #require(made.selection.first)

        let library = DriveLibrary(root: folder.root.appending(path: "Library")), replica = library.replica(for: owner)
        let before = try await replica.sync(with: storage, owner: owner, enable: true, downloadAllBlocks: false).catalog
        var draft = before
        try draft.rename(id, to: "Mine.txt")
        _ = try await replica.save(draft, replacing: before)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [id])

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: owner, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory())
        await browser.load()
        try await finish(browser)
        #expect(browser.droppedNote == "The latest version of Mine.txt is no longer on the server or on this Mac, so it could not be kept.")
        await browser.dismissDropped()
        #expect(browser.droppedNote == nil)
        #expect(try await replica.snapshot()?.dropped.isEmpty == true)
    }
}

extension DriveExperienceTests {
    @Test func documentIdentityKeepsHistoryOpenWhenStarChangesAndResetsForNewContents() {
        let empty = DriveVersion(size: 0, blocks: [])
        var item = DriveItem(name: "Notes.md", kind: .file, versions: [empty, DriveVersion(size: 0, blocks: [])])
        let original = DriveInspectorDocumentID(item)
        item.starred.toggle()
        item.modified = .distantFuture
        #expect(DriveInspectorDocumentID(item) == original)
        item.name = "Notes.dat"
        #expect(DriveInspectorDocumentID(item) != original)
        item.name = "Notes.md"
        item.versions.append(DriveVersion(size: 0, blocks: []))
        #expect(DriveInspectorDocumentID(item) != original)
    }

    @Test func inspectorCountsCurrentListedBytesAndHistorySeparately() {
        let folder = DriveItem(name: "Folder", kind: .folder)
        let text = DriveItem(name: "Notes.txt", kind: .file,
                             versions: [DriveVersion(size: 10, blocks: []), DriveVersion(size: 125, blocks: [])])
        let summary = DriveInspectorSummary([folder, text])
        #expect(summary.files == 1)
        #expect(summary.folders == 1)
        #expect(summary.bytes == 125)
        #expect(summary.earlierVersions == 1)
        #expect(DriveInspectorSummary([folder]).displaySize == "0 bytes")
    }

    @MainActor @Test func inspectorOnlyReadsLocalTextOutsideTrash() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        let disk = library.disk
        let model = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        let version = DriveVersion(size: 0, blocks: [])
        var item = DriveItem(name: "Notes.MD", kind: .file, versions: [version])
        #expect(DriveTextPreview.localSource(for: item, in: model) === disk)
        let other = DriveBrowser(storage: directory.disk, library: library, queue: .inMemory())
        #expect(DriveTextPreview.localSource(for: item, in: other) == nil)
        let remote = DriveBrowser(storage: DriveTestSpace().drive(), library: library, queue: .inMemory())
        #expect(DriveTextPreview.localSource(for: item, in: remote) == nil)
        let shared = DriveBrowser(storage: disk, library: library, queue: .inMemory(), readOnly: true)
        #expect(DriveTextPreview.localSource(for: item, in: shared) == nil)
        model.query.section = .trash
        #expect(DriveTextPreview.localSource(for: item, in: model) == nil)
        model.query.section = .files
        item.trashedAt = Date()
        #expect(DriveTextPreview.localSource(for: item, in: model) == nil)
        item.trashedAt = nil
        item.name = "Backup.atdlock"
        #expect(DriveTextPreview.localSource(for: item, in: model) == nil)
        #expect(await disk.inspectorPreview(version)?.text == "")
    }

    @Test func localPreviewChecksActualBytesAndDigestWithoutFollowingLinks() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let disk = directory.disk
        let data = Data("# Current\n[link](https://example.invalid/)".utf8)
        let key = try await disk.store(data)
        let version = DriveVersion(size: Int64(data.count), blocks: [key])
        #expect(await disk.inspectorPreview(version)?.text == String(decoding: data, as: UTF8.self))
        let earlier = Data("Earlier".utf8)
        let prior = DriveVersion(size: Int64(earlier.count), blocks: [try await disk.store(earlier)])
        #expect(await disk.inspectorPreview(prior)?.text == "Earlier")
        let missing = DriveVersion(size: 1, blocks: [DriveFormat.digest(Data([0]))])
        #expect(await disk.inspectorPreview(missing) == nil)
        let manager = FileManager.default
        let diskRoot = disk.root
        let symlink = directory.root.appendingPathComponent("Alias")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: diskRoot)
        #expect(await DiskDriveStorage(root: symlink).inspectorPreview(version) == nil)
        let object = diskRoot.appendingPathComponent("Objects").appendingPathComponent(key)
        try Data(repeating: 65, count: DriveTextPreview.maximumBytes + 1).write(to: object)
        #expect(await disk.inspectorPreview(version) == nil)
        try Data(repeating: 65, count: data.count).write(to: object)
        #expect(await disk.inspectorPreview(version) == nil)
        let target = try directory.file("target", bytes: data)
        try manager.moveItem(at: object, to: directory.root.appendingPathComponent("bad-object"))
        try manager.createSymbolicLink(at: object, withDestinationURL: target)
        #expect(await disk.inspectorPreview(version) == nil)
    }

    @Test func localPreviewRejectsBinaryAndOversizedTextAndBoundsLayout() {
        #expect(DriveTextPreview(data: Data([255])) == nil)
        #expect(DriveTextPreview(data: Data([65, 0, 66])) == nil)
        #expect(DriveTextPreview(data: Data(repeating: 65, count: DriveTextPreview.maximumBytes + 1)) == nil)
        let long = DriveTextPreview(data: Data(repeating: 65, count: DriveTextPreview.maximumBytes))
        #expect(long?.text == String(repeating: "A", count: 512) + "…")
    }

    @Test func inspectorLayoutClampsResizableWidthBetween240And360() {
        let tooNarrow = DriveInspectorLayout(available: CGSize(width: 1000, height: 700), preferredWidth: 180)
        #expect(!tooNarrow.stacked)
        #expect(tooNarrow.width == 240)

        let mid = DriveInspectorLayout(available: CGSize(width: 1000, height: 700), preferredWidth: 310)
        #expect(!mid.stacked)
        #expect(mid.width == 310)

        let tooWide = DriveInspectorLayout(available: CGSize(width: 1000, height: 700), preferredWidth: 480)
        #expect(!tooWide.stacked)
        #expect(tooWide.width == 360)

        let constrained = DriveInspectorLayout(available: CGSize(width: 681, height: 700), preferredWidth: 360)
        #expect(!constrained.stacked)
        #expect(constrained.width == 300)

        let stacked = DriveInspectorLayout(available: CGSize(width: 620, height: 700), preferredWidth: 264)
        #expect(stacked.stacked)
        #expect(stacked.height == 315)
    }

    @MainActor
    @Test func fileDragProviderKeepsItsPromiseDelegateAndInternalPayload() throws {
        let payload = Data("internal drag".utf8)
        weak var releasedDelegate: BackupExportFilePromiseDelegate?
        let provider: DriveFilePromiseProvider
        do {
            let delegate = BackupExportFilePromiseDelegate(records: [], suggestedName: nil)
            releasedDelegate = delegate
            provider = DriveFilePromiseProvider(
                fileType: UTType.plainText.identifier,
                delegate: delegate,
                dragPayloadData: payload
            )
        }
        #expect(provider.fileType == UTType.plainText.identifier)
        #expect(releasedDelegate != nil)
        #expect(provider.delegate === releasedDelegate)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let types = provider.writableTypes(for: pasteboard)
        #expect(types.contains(DriveDrag.pasteboardType))
        #expect(types.count > 1)
        #expect(provider.pasteboardPropertyList(forType: DriveDrag.pasteboardType) as? Data == payload)

        let external = DriveFilePromiseProvider(
            fileType: UTType.folder.identifier,
            delegate: BackupExportFilePromiseDelegate(records: [], suggestedName: nil),
            dragPayloadData: nil
        )
        #expect(!external.writableTypes(for: pasteboard).contains(DriveDrag.pasteboardType))
        #expect(external.delegate != nil)
    }

    @Test func marqueeSelectionNormalizesRectAndSupportsCommandAndShiftModifiers() {
        let normalized = DriveMarqueeSelection.rect(from: CGPoint(x: 120, y: 90), to: CGPoint(x: 40, y: 20))
        #expect(normalized == CGRect(x: 40, y: 20, width: 80, height: 70))

        let a = UUID()
        let b = UUID()
        let c = UUID()
        #expect(DriveMarqueeSelection.updatedSelection(initial: [a], intersecting: [b, c], command: false, shift: false) == [b, c])
        #expect(DriveMarqueeSelection.updatedSelection(initial: [a], intersecting: [b, c], command: false, shift: true) == [a, b, c])
        #expect(DriveMarqueeSelection.updatedSelection(initial: [a, b], intersecting: [b, c], command: true, shift: false) == [a, c])
    }

    @MainActor @Test func gridTileFrameStorePrunesStaleTilesAndHitTestsOnlyRealizedFrames() {
        let store = DriveGridTileFrameStore()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let deleted = UUID()

        #expect(store.isEmpty)
        store.setFrame(CGRect(x: 0, y: 0, width: 100, height: 100), for: first)
        store.setFrame(CGRect(x: 120, y: 0, width: 100, height: 100), for: second)
        store.setFrame(CGRect(x: 240, y: 0, width: 100, height: 100), for: third)
        store.setFrame(CGRect(x: 40, y: 40, width: 100, height: 100), for: deleted)
        #expect(!store.isEmpty)

        // Hit-testing with an explicit validIDs filter excludes deleted IDs even before pruning.
        let marquee = CGRect(x: 10, y: 10, width: 150, height: 80)
        #expect(store.intersectingIDs(in: marquee, validIDs: [first, second, third]) == [first, second])

        // Pruning removes IDs that are no longer in the visible item set.
        store.prune(keeping: [first, second, third])
        #expect(store.frames[deleted] == nil)
        #expect(store.intersectingIDs(in: marquee) == [first, second])

        // Simulating .onDisappear removes recycled offscreen tiles from hit-testing.
        store.removeFrame(for: second)
        #expect(store.frames[second] == nil)
        #expect(store.intersectingIDs(in: marquee) == [first])

        // Updating a realized tile frame reflects its new geometry without affecting others.
        store.setFrame(CGRect(x: 500, y: 500, width: 100, height: 100), for: first)
        #expect(store.intersectingIDs(in: marquee).isEmpty)

        // Clearing on query change empties all cached frames.
        store.removeAll()
        #expect(store.isEmpty)
        #expect(store.frames.isEmpty)
    }

    @MainActor @Test func gridMarqueeStateTracksOverlayRectAndResetsBookkeeping() {
        let state = DriveGridMarqueeState()
        let initial: Set<UUID> = [UUID()]

        #expect(state.rect == nil)
        #expect(state.startPoint == nil)
        #expect(state.initialSelection.isEmpty)
        #expect(!state.didChangeSelection)

        #expect(state.beginIfNeeded(at: CGPoint(x: 100, y: 80), initialSelection: initial))
        #expect(!state.beginIfNeeded(at: CGPoint(x: 10, y: 10), initialSelection: []))
        #expect(state.startPoint == CGPoint(x: 100, y: 80))
        #expect(state.initialSelection == initial)

        let rect = state.update(to: CGPoint(x: 40, y: 20))
        #expect(rect == CGRect(x: 40, y: 20, width: 60, height: 60))
        #expect(state.rect == rect)

        state.didChangeSelection = true
        state.reset()
        #expect(state.rect == nil)
        #expect(state.startPoint == nil)
        #expect(state.initialSelection.isEmpty)
        #expect(!state.didChangeSelection)
    }

    @Test func bannerRecoveryResolvesContextualActions() {
        #expect(DriveBannerRecovery.resolve(
            message: "Synced unaffected files. 2 conflicts need your review.",
            failed: false,
            hasOfflineConflict: true,
            hasOfflineStatus: true,
            hasAccount: true,
            hasSelection: false
        ) == .resolveConflicts)

        #expect(DriveBannerRecovery.resolve(
            message: "Sync paused. The offline copy is still available.",
            failed: true,
            hasOfflineConflict: false,
            hasOfflineStatus: true,
            hasAccount: true,
            hasSelection: false
        ) == .syncNow)

        #expect(DriveBannerRecovery.resolve(
            message: DriveError.storageFull.localizedDescription,
            failed: true,
            hasOfflineConflict: false,
            hasOfflineStatus: false,
            hasAccount: true,
            hasSelection: false
        ) == .showStorageLens)

        #expect(DriveBannerRecovery.resolve(
            message: DriveError.previewTooLarge.localizedDescription,
            failed: true,
            hasOfflineConflict: false,
            hasOfflineStatus: false,
            hasAccount: false,
            hasSelection: true
        ) == .saveToFinder)

        #expect(DriveBannerRecovery.resolve(
            message: DriveError.conflict.localizedDescription,
            failed: true,
            hasOfflineConflict: false,
            hasOfflineStatus: false,
            hasAccount: false,
            hasSelection: false
        ) == .refresh)

        #expect(DriveBannerRecovery.resolve(
            message: "Added 2 items",
            failed: false,
            hasOfflineConflict: false,
            hasOfflineStatus: false,
            hasAccount: false,
            hasSelection: false
        ) == nil)
    }

    @MainActor @Test func sidebarDropTargetEnforcesAccountBoundariesAndReadOnlyGuards() {
        let localTarget = DriveSidebarDropTarget(
            windowID: UUID(),
            source: .global(.localDrive),
            readOnly: false,
            inTrash: false,
            accountDID: nil,
            handleInternalDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(localTarget.acceptsInternalDrop(on: .global(.localDrive)))
        #expect(localTarget.acceptsInternalDrop(on: .global(.localStarred)))
        #expect(localTarget.acceptsInternalDrop(on: .global(.localTrash)))
        #expect(!localTarget.acceptsInternalDrop(on: .account(did: "did:plc:alice", destination: .drive)))
        #expect(localTarget.acceptsFileDrop(on: .global(.localDrive)))
        #expect(localTarget.acceptsFileDrop(on: .global(.localStarred)))
        #expect(!localTarget.acceptsFileDrop(on: .global(.localTrash)))

        let accountTarget = DriveSidebarDropTarget(
            windowID: UUID(),
            source: .account(did: "did:plc:alice", destination: .drive),
            readOnly: false,
            inTrash: false,
            accountDID: "did:plc:alice",
            handleInternalDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(accountTarget.acceptsInternalDrop(on: .account(did: "did:plc:alice", destination: .drive)))
        #expect(!accountTarget.acceptsInternalDrop(on: .account(did: "did:plc:bob", destination: .drive)))
        #expect(!accountTarget.acceptsInternalDrop(on: .global(.localDrive)))

        let readOnlyTarget = DriveSidebarDropTarget(
            windowID: UUID(),
            source: .global(.localDrive),
            readOnly: true,
            inTrash: false,
            accountDID: nil,
            handleInternalDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(!readOnlyTarget.acceptsInternalDrop(on: .global(.localDrive)))
        #expect(!readOnlyTarget.acceptsFileDrop(on: .global(.localDrive)))

        let trashTarget = DriveSidebarDropTarget(
            windowID: UUID(),
            source: .global(.localTrash),
            readOnly: false,
            inTrash: true,
            accountDID: nil,
            handleInternalDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(!trashTarget.acceptsInternalDrop(on: .global(.localDrive)))
        #expect(!trashTarget.acceptsFileDrop(on: .global(.localStarred)))
    }

    @MainActor @Test func inlineRenameAndSingleStarToggleRespectWritableAndTrashGuards() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load(synchronize: false)

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let design = try #require(browser.visible.first { $0.name == "Design" })

        browser.beginInlineRename(brief, surface: .canvas)
        #expect(browser.inlineRename == DriveInlineRename(itemID: brief.id, surface: .canvas))
        #expect(!browser.commitInlineRename(for: brief, proposedName: "Design"))
        #expect(browser.problem != nil)
        #expect(browser.inlineRename == DriveInlineRename(itemID: brief.id, surface: .canvas))

        #expect(browser.commitInlineRename(for: brief, proposedName: "Project brief.txt"))
        #expect(browser.inlineRename == nil)

        browser.selection = [design.id]
        let originalStar = brief.starred
        browser.toggleStar(for: brief)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.catalog.items[brief.id]?.starred == !originalStar)
        #expect(browser.selection == [design.id])

        browser.query.section = .trash
        #expect(!browser.canInlineRename(brief))
        browser.beginInlineRename(brief, surface: .inspector)
        #expect(browser.inlineRename == nil)

        let readOnlyBrowser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory(), readOnly: true)
        await readOnlyBrowser.load(synchronize: false)
        #expect(!readOnlyBrowser.canInlineRename(brief))
    }

    @Test func dropPolicyCoversSectionsSearchReadOnlyLoadedAndBusyStates() throws {
        let folderID = UUID()
        let childFolderID = UUID()
        let fileID = UUID()
        var catalog = DriveCatalog()
        try catalog.insert(DriveItem(id: folderID, parent: nil, name: "Projects", kind: .folder))
        try catalog.insert(DriveItem(id: childFolderID, parent: folderID, name: "Q4", kind: .folder))
        try catalog.insert(DriveItem(id: fileID, parent: nil, name: "Notes.txt", kind: .file))

        let filesReady = DriveDropState(readOnly: false, section: .files, searchTerm: "", loaded: true, isBusy: false)
        #expect(DriveDropPolicy.canDragOut(filesReady))
        #expect(DriveDropPolicy.canAcceptInternalDrop(filesReady, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptInternalDrop(filesReady, isFolder: false))
        #expect(DriveDropPolicy.canHighlightFolderURLDrop(filesReady, isFolder: true))
        #expect(!DriveDropPolicy.canHighlightFolderURLDrop(filesReady, isFolder: false))
        #expect(DriveDropPolicy.canAcceptRowURLDrop(filesReady, isFolder: true))
        #expect(DriveDropPolicy.canAcceptRowURLDrop(filesReady, isFolder: false))
        #expect(DriveDropPolicy.canAcceptCanvasURLDrop(filesReady))
        #expect(!DriveDropPolicy.canDropOnBreadcrumb(filesReady, targetFolder: nil, currentFolder: nil))
        #expect(DriveDropPolicy.canDropOnBreadcrumb(filesReady, targetFolder: nil, currentFolder: folderID))
        #expect(DriveDropPolicy.canDropOnBreadcrumb(filesReady, targetFolder: folderID, currentFolder: childFolderID))

        for state in [
            DriveDropState(readOnly: false, section: .starred, searchTerm: "", loaded: true, isBusy: false),
            DriveDropState(readOnly: false, section: .recent, searchTerm: "", loaded: true, isBusy: false),
            DriveDropState(readOnly: false, section: .files, searchTerm: "project", loaded: true, isBusy: false),
            DriveDropState(readOnly: false, section: .starred, searchTerm: "project", loaded: true, isBusy: false),
        ] {
            #expect(DriveDropPolicy.canDragOut(state))
            #expect(DriveDropPolicy.canAcceptInternalDrop(state, isFolder: true))
            #expect(DriveDropPolicy.canHighlightFolderURLDrop(state, isFolder: true))
            #expect(DriveDropPolicy.canAcceptFolderURLDrop(state, isFolder: true))
            #expect(DriveDropPolicy.canAcceptRowURLDrop(state, isFolder: true))
            #expect(!DriveDropPolicy.canAcceptRowURLDrop(state, isFolder: false))
            #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(state))
        }

        let filesSearch = DriveDropState(readOnly: false, section: .files, searchTerm: "project", loaded: true, isBusy: false)
        #expect(DriveDropPolicy.canDropOnBreadcrumb(filesSearch, targetFolder: nil, currentFolder: nil))

        let trash = DriveDropState(readOnly: false, section: .trash, searchTerm: "", loaded: true, isBusy: false)
        #expect(!DriveDropPolicy.canDragOut(trash))
        #expect(!DriveDropPolicy.canAcceptInternalDrop(trash, isFolder: true))
        #expect(!DriveDropPolicy.canHighlightFolderURLDrop(trash, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(trash))
        #expect(!DriveDropPolicy.canDropOnBreadcrumb(trash, targetFolder: nil, currentFolder: folderID))

        let readOnly = DriveDropState(readOnly: true, section: .files, searchTerm: "", loaded: true, isBusy: false)
        #expect(DriveDropPolicy.canDragOut(readOnly))
        #expect(!DriveDropPolicy.canAcceptInternalDrop(readOnly, isFolder: true))
        #expect(!DriveDropPolicy.canHighlightFolderURLDrop(readOnly, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(readOnly))
        #expect(!DriveDropPolicy.canDropOnBreadcrumb(readOnly, targetFolder: nil, currentFolder: folderID))

        let unloaded = DriveDropState(readOnly: false, section: .files, searchTerm: "", loaded: false, isBusy: false)
        #expect(!DriveDropPolicy.canDragOut(unloaded))
        #expect(!DriveDropPolicy.canAcceptInternalDrop(unloaded, isFolder: true))
        #expect(!DriveDropPolicy.canHighlightFolderURLDrop(unloaded, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(unloaded))
        #expect(!DriveDropPolicy.canDropOnBreadcrumb(unloaded, targetFolder: folderID, currentFolder: childFolderID))

        let busy = DriveDropState(readOnly: false, section: .files, searchTerm: "", loaded: true, isBusy: true)
        #expect(DriveDropPolicy.canDragOut(busy))
        #expect(!DriveDropPolicy.canAcceptInternalDrop(busy, isFolder: true))
        #expect(!DriveDropPolicy.canHighlightFolderURLDrop(busy, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptFolderURLDrop(busy, isFolder: true))
        #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(busy))
        #expect(!DriveDropPolicy.canDropOnBreadcrumb(busy, targetFolder: folderID, currentFolder: childFolderID))

        // Descendant and self-move validation
        #expect(!DriveDropPolicy.canMoveItems([], into: folderID, in: catalog))
        #expect(!DriveDropPolicy.canMoveItems([folderID], into: folderID, in: catalog))
        #expect(!DriveDropPolicy.canMoveItems([folderID], into: childFolderID, in: catalog))
        #expect(!DriveDropPolicy.canMoveItems([fileID], into: fileID, in: catalog))
        #expect(DriveDropPolicy.canMoveItems([fileID], into: folderID, in: catalog))
        #expect(DriveDropPolicy.canMoveItems([fileID], into: childFolderID, in: catalog))
        #expect(DriveDropPolicy.canMoveItems([childFolderID], into: nil, in: catalog))
    }

    @MainActor @Test func crossWindowSameDriveDragMovesItemsAndRejectsBusyOrCycle() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)

        let windowA = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let windowB = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await windowA.load(synchronize: false)
        await windowB.load(synchronize: false)

        let brief = try #require(windowA.visible.first { $0.name == "Project brief.txt" })
        let design = try #require(windowB.visible.first { $0.name == "Design" })

        let coordinator = DriveDragCoordinator()
        let initialToken = library.token(nil)

        // Busy destination rejects drop without mutating
        windowB.busy = "Syncing"
        let busyDrag = coordinator.makeDrag(from: windowA, itemID: brief.id)
        #expect(!coordinator.resolveInternalDrop(busyDrag, into: design.id, on: windowB))
        windowB.busy = nil

        // Valid cross-window same-drive move succeeds
        let moveDrag = coordinator.makeDrag(from: windowA, itemID: brief.id)
        #expect(moveDrag.windowID != windowB.windowID)
        #expect(moveDrag.driveIdentity == windowB.driveIdentity)
        #expect(coordinator.resolveInternalDrop(moveDrag, into: design.id, on: windowB))

        let deadline = ContinuousClock.now + .seconds(5)
        while windowB.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(windowB.catalog.items[brief.id]?.parent == design.id)
        #expect(library.token(nil) > initialToken)

        await windowA.refreshIfNeeded()
        #expect(windowA.catalog.items[brief.id]?.parent == design.id)

        // Cycle check: create subfolder under Design, then reject moving Design into its descendant
        var updated = windowB.catalog
        let nestedID = try updated.createFolder(named: "Nested", parent: design.id)
        _ = try await library.disk.save(updated, replacing: windowB.catalog)
        await windowA.load(synchronize: false)
        await windowB.load(synchronize: false)

        let cycleDrag = coordinator.makeDrag(from: windowA, itemID: design.id)
        #expect(!coordinator.resolveInternalDrop(cycleDrag, into: nestedID, on: windowB))
        #expect(!coordinator.resolveInternalDrop(cycleDrag, into: design.id, on: windowB))
    }

    @MainActor @Test func crossWindowDifferentDriveDragCopiesWithVersionHistoryAndTransferJob() async throws {
        let sourceDir = try DriveTestDirectory()
        let destDir = try DriveTestDirectory()
        defer {
            sourceDir.cleanUp()
            destDir.cleanUp()
        }

        let sourceLibrary = DriveLibrary(root: sourceDir.root)
        let destLibrary = DriveLibrary(root: destDir.root)
        try await DriveSample.seed(sourceLibrary.disk)
        try await DriveSample.seed(destLibrary.disk)

        // Add a new version to "Project brief.txt" in source drive
        let sourceInitial = try await sourceLibrary.disk.load()
        let brief = try #require(sourceInitial.items.values.first { $0.name == "Project brief.txt" })
        let expectedVersionCount = brief.versions.count + 1
        let v2Text = "Updated version two content"
        _ = try await DriveFiles.text(v2Text, named: brief.name, parent: brief.parent, catalog: sourceInitial, storage: sourceLibrary.disk, replacing: brief.id)

        let sourceWindow = DriveBrowser(storage: sourceLibrary.disk, library: sourceLibrary, queue: .inMemory())
        let readOnlySourceWindow = DriveBrowser(storage: sourceLibrary.disk, library: sourceLibrary, queue: .inMemory(), readOnly: true)
        let destQueue = TransferQueue.inMemory()
        let destWindow = DriveBrowser(storage: destLibrary.disk, library: destLibrary, queue: destQueue)
        await sourceWindow.load(synchronize: false)
        await readOnlySourceWindow.load(synchronize: false)
        await destWindow.load(synchronize: false)

        let destDesign = try #require(destWindow.visible.first { $0.name == "Design" })
        let coordinator = DriveDragCoordinator()
        let destTokenBefore = destLibrary.token(nil)

        let drag = coordinator.makeDrag(from: sourceWindow, itemID: brief.id)
        #expect(drag.driveIdentity != destWindow.driveIdentity)
        #expect(coordinator.resolveInternalDrop(drag, into: destDesign.id, on: destWindow))

        let deadline = ContinuousClock.now + .seconds(5)
        while destWindow.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let copied = try #require(destWindow.catalog.items.values.first {
            $0.parent == destDesign.id && $0.name == "Project brief.txt"
        })
        #expect(copied.versions.count == expectedVersionCount)
        let copiedData = try await DriveFiles.read(try #require(copied.current), from: destLibrary.disk, maximum: 1024 * 1024)
        #expect(String(data: copiedData, encoding: .utf8) == v2Text)
        #expect(destLibrary.token(nil) > destTokenBefore)
        #expect(!destQueue.jobs.isEmpty)

        // Also verify dragging from a read-only shared drive copies into a writable drive
        #expect(DriveDropPolicy.canDragOut(readOnlySourceWindow.dropState))
        let readOnlyDrag = coordinator.makeDrag(from: readOnlySourceWindow, itemID: brief.id)
        #expect(readOnlyDrag.driveIdentity != destWindow.driveIdentity)
        #expect(coordinator.resolveInternalDrop(readOnlyDrag, into: destDesign.id, on: destWindow))
        let deadline2 = ContinuousClock.now + .seconds(5)
        while destWindow.busy != nil && ContinuousClock.now < deadline2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let copiedCount = destWindow.catalog.items.values.filter {
            $0.parent == destDesign.id && $0.name.hasPrefix("Project brief")
        }.count
        #expect(copiedCount == 2)
    }

    @MainActor @Test func finderFolderDropImportsInStarredRecentAndSearchViews() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)

        // Star the "Design" folder so it appears in Starred view
        var seeded = try await library.disk.load()
        let design = try #require(seeded.items.values.first { $0.name == "Design" })
        try seeded.star([design.id], value: true)
        _ = try await library.disk.save(seeded, replacing: try await library.disk.load())

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load(synchronize: false)

        let stagedDir = directory.root.appendingPathComponent("FinderDrops", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

        let scenarios: [(section: DriveSection, search: String, filename: String)] = [
            (.starred, "", "from-starred.txt"),
            (.recent, "", "from-recent.txt"),
            (.files, "Design", "from-search.txt"),
        ]

        for scenario in scenarios {
            browser.query.section = scenario.section
            browser.query.search = scenario.search
            let state = browser.dropState
            #expect(DriveDropPolicy.canHighlightFolderURLDrop(state, isFolder: true))
            #expect(DriveDropPolicy.canAcceptFolderURLDrop(state, isFolder: true))
            #expect(!DriveDropPolicy.canAcceptRowURLDrop(state, isFolder: false))
            #expect(!DriveDropPolicy.canAcceptCanvasURLDrop(state))

            let fileURL = stagedDir.appendingPathComponent(scenario.filename)
            try Data("hello-\(scenario.filename)".utf8).write(to: fileURL)

            browser.importFiles([fileURL], intoFolder: design.id, allowFromAnySection: true)
            let deadline = ContinuousClock.now + .seconds(5)
            while browser.busy != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(browser.catalog.items.values.contains { $0.parent == design.id && $0.name == scenario.filename })
        }
    }

    @MainActor @Test func dragExporterMaterializesFilesFoldersMultiSelectionAndCleansUp() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory(), readOnly: true)
        await browser.load(synchronize: false)

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let design = try #require(browser.visible.first { $0.name == "Design" })

        let exportRoot = directory.root.appendingPathComponent("DragExports", isDirectory: true)
        let coordinator = DriveDragCoordinator()

        // 1. Single file export (from read-only drive) with 0o700 permissions
        let singleDrag = coordinator.makeDrag(from: browser, itemID: brief.id)
        let singleURL = try await DriveDragExporter.export(
            drag: singleDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil
        )
        #expect(singleURL.lastPathComponent == "Project brief.txt")
        let exportedData = try Data(contentsOf: singleURL)
        let expectedData = try await DriveFiles.read(try #require(brief.current), from: library.disk, maximum: 1024 * 1024)
        #expect(exportedData == expectedData)
        let exportDirAttributes = try FileManager.default.attributesOfItem(atPath: singleURL.deletingLastPathComponent().path)
        let permissions = (exportDirAttributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o700)

        // 2. Folder export
        let folderDrag = coordinator.makeDrag(from: browser, itemID: design.id)
        let folderURL = try await DriveDragExporter.export(
            drag: folderDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil
        )
        #expect(folderURL.lastPathComponent == "Design")
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir) && isDir.boolValue)

        // 3. Multi-item export ("Drive files" container)
        browser.selection = [brief.id, design.id]
        let multiDrag = coordinator.makeDrag(from: browser, itemID: brief.id)
        let multiURL = try await DriveDragExporter.export(
            drag: multiDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil
        )
        #expect(multiURL.lastPathComponent == "Drive files")
        #expect(FileManager.default.fileExists(atPath: multiURL.appendingPathComponent("Project brief.txt").path))
        #expect(FileManager.default.fileExists(atPath: multiURL.appendingPathComponent("Design").path))

        // 4. Expansion budget enforcement cleans up temp directory on failure
        let beforeEntries = try FileManager.default.contentsOfDirectory(atPath: exportRoot.path).count
        await #expect(throws: DriveError.expansionLimitExceeded) {
            _ = try await DriveDragExporter.exportItems(
                [brief.id],
                from: browser.catalog,
                storage: browser.storage,
                rootDirectory: exportRoot,
                maximumExpandedBytes: 1
            )
        }
        let afterEntries = try FileManager.default.contentsOfDirectory(atPath: exportRoot.path).count
        #expect(afterEntries == beforeEntries)

        // 5. Launch-time stale cleanup removes all export directories
        DriveDragExporter.cleanupStaleExports(in: exportRoot)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: exportRoot.path)
        #expect(remaining.isEmpty)

        // 6. Post-export scheduled cleanup removes export directory after delay
        let autoCleanDrag = coordinator.makeDrag(from: browser, itemID: brief.id)
        let autoCleanURL = try await DriveDragExporter.export(
            drag: autoCleanDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: .milliseconds(300)
        )
        let autoCleanDir = autoCleanURL.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: autoCleanDir.path))
        let cleanupDeadline = ContinuousClock.now + .seconds(2)
        while FileManager.default.fileExists(atPath: autoCleanDir.path) && ContinuousClock.now < cleanupDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!FileManager.default.fileExists(atPath: autoCleanDir.path))
    }

    @MainActor @Test func dragCoordinatorExpiresSessionsWithControlledClockIncludingFinalDrag() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let catalog = try await library.disk.load()
        let brief = try #require(catalog.items.values.first { $0.name == "Project brief.txt" })

        let clock = ControlledDragClock()
        let coordinator = DriveDragCoordinator(clock: clock, now: { clock.date })

        func waitUntilCount(_ expected: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while coordinator.activeSessionCount != expected && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        weak var weakFirstStorage: ProbeReadableStorage?
        let firstDrag: DriveDrag = {
            let storage = ProbeReadableStorage(library.disk)
            weakFirstStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: nil,
                driveIdentity: "test:first",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()

        clock.advance(by: .seconds(450))

        weak var weakFinalStorage: ProbeReadableStorage?
        let finalDrag: DriveDrag = {
            let storage = ProbeReadableStorage(library.disk)
            weakFinalStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: nil,
                driveIdentity: "test:final",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()

        #expect(coordinator.activeSessionCount == 2)
        clock.advance(by: .seconds(449))
        #expect(coordinator.session(for: firstDrag.token) != nil)
        #expect(coordinator.session(for: finalDrag.token) != nil)

        // Reaching 900s expires the first drag independently of registering another drag.
        clock.advance(by: .seconds(1))
        try await waitUntilCount(1)
        #expect(coordinator.activeSessionCount == 1)
        #expect(weakFirstStorage == nil)
        #expect(coordinator.session(for: firstDrag.token) == nil)
        #expect(coordinator.session(for: finalDrag.token) != nil)
        #expect(weakFinalStorage != nil)

        // The final drag is never followed by another drag and still expires after 900s.
        clock.advance(by: .seconds(450))
        try await waitUntilCount(0)
        #expect(coordinator.activeSessionCount == 0)
        #expect(weakFinalStorage == nil)
        #expect(coordinator.session(for: finalDrag.token) == nil)

        // session(for:) and export also reject an expired entry immediately upon clock advance.
        let directDrag = coordinator.register(
            windowID: UUID(),
            libraryKey: nil,
            driveIdentity: "test:direct",
            ids: [brief.id],
            snapshot: catalog,
            storage: library.disk
        )
        clock.advance(by: .seconds(DriveDragCoordinator.defaultSessionTTL))
        #expect(coordinator.session(for: directDrag.token) == nil)
        #expect(coordinator.activeSessionCount == 0)
        await #expect(throws: DriveError.missing) {
            _ = try await DriveDragExporter.export(
                drag: directDrag,
                coordinator: coordinator,
                rootDirectory: directory.root.appendingPathComponent("ExpiredExport", isDirectory: true),
                cleanupDelay: nil
            )
        }
    }

    @MainActor @Test func dragCoordinatorReleasesExportedAndCanceledSessionsWhenNoLongerNeeded() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let catalog = try await library.disk.load()
        let brief = try #require(catalog.items.values.first { $0.name == "Project brief.txt" })
        let exportRoot = directory.root.appendingPathComponent("ReleaseExports", isDirectory: true)

        let clock = ControlledDragClock()
        let coordinator = DriveDragCoordinator(clock: clock, now: { clock.date })

        // 1. Successful Finder export releases the coordinator session and its storage object.
        weak var weakExportStorage: ProbeReadableStorage?
        let exportDrag: DriveDrag = {
            let storage = ProbeReadableStorage(library.disk)
            weakExportStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: nil,
                driveIdentity: "test:export",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()
        let exportedURL = try await DriveDragExporter.export(
            drag: exportDrag,
            coordinator: coordinator,
            rootDirectory: exportRoot,
            cleanupDelay: nil
        )
        #expect(FileManager.default.fileExists(atPath: exportedURL.path))
        #expect(coordinator.activeSessionCount == 0)
        #expect(coordinator.session(for: exportDrag.token) == nil)
        #expect(weakExportStorage == nil)

        // 2. Failed export also releases the coordinator session.
        weak var weakFailedStorage: ProbeReadableStorage?
        let failedDrag: DriveDrag = {
            let storage = ProbeReadableStorage(library.disk)
            weakFailedStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: nil,
                driveIdentity: "test:failed-export",
                ids: [],
                snapshot: catalog,
                storage: storage
            )
        }()
        await #expect(throws: DriveError.noSelection) {
            _ = try await DriveDragExporter.export(
                drag: failedDrag,
                coordinator: coordinator,
                rootDirectory: exportRoot,
                cleanupDelay: nil
            )
        }
        #expect(coordinator.activeSessionCount == 0)
        #expect(coordinator.session(for: failedDrag.token) == nil)
        #expect(weakFailedStorage == nil)

        // 3. Canceled drag releases its entry immediately and cancels any pending expiry sleep.
        weak var weakCanceledStorage: ProbeReadableStorage?
        let canceledDrag: DriveDrag = {
            let storage = ProbeReadableStorage(library.disk)
            weakCanceledStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: nil,
                driveIdentity: "test:canceled",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()
        #expect(coordinator.activeSessionCount == 1)
        #expect(weakCanceledStorage != nil)
        coordinator.removeSession(for: canceledDrag.token)
        #expect(coordinator.activeSessionCount == 0)
        #expect(coordinator.session(for: canceledDrag.token) == nil)
        #expect(weakCanceledStorage == nil)
    }

    @MainActor @Test func activeTransferDoesNotBlockReadsOrMutationsAndCancelsIndividually() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load(synchronize: false)

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })

        var firstCancelled = false
        var secondCancelled = false
        let firstTask = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { firstCancelled = true }
        }
        let secondTask = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { secondCancelled = true }
        }
        let firstID = browser.trackExternalTransfer(title: "Uploading Video.mov", task: firstTask)
        let secondID = browser.trackExternalTransfer(title: "Exporting Archive.zip", task: secondTask)
        defer {
            firstTask.cancel()
            secondTask.cancel()
            browser.finishExternalTransfer(firstID)
            browser.finishExternalTransfer(secondID)
        }

        #expect(browser.activeTransfers.count == 2)
        #expect(browser.hasActiveTransfers)
        #expect(!browser.hasModalOperation)
        #expect(browser.canAdd)
        #expect(browser.canMutateActiveItems)
        #expect(!browser.isMutating(brief.id))

        // Read track (Document Studio edit) and mutation track (star toggle) remain unblocked during active transfers.
        let originalStar = brief.starred
        browser.toggleStar(for: brief)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.activeMutationLabel != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.catalog.items[brief.id]?.starred == !originalStar)

        browser.edit(brief)
        let editDeadline = ContinuousClock.now + .seconds(5)
        while browser.isReadingDocument && ContinuousClock.now < editDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.stage?.itemID == brief.id)

        // Cancelling one transfer cancels only that transfer.
        browser.cancelTransfer(id: firstID)
        await firstTask.value
        #expect(firstCancelled)
        #expect(!secondCancelled)
    }

    @MainActor @Test func undoManagerReplaysAndRedoesCatalogMutations() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        browser.undoManager = undoManager
        await browser.load(synchronize: false)

        func waitForMutations() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while (browser.activeMutationLabel != nil || browser.hasModalOperation) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        // 1. Create folder -> Undo -> Redo
        undoManager.beginUndoGrouping()
        browser.createFolder(named: "Wave3Folder", in: nil)
        try await waitForMutations()
        undoManager.endUndoGrouping()
        let createdFolder = try #require(browser.catalog.items.values.first { $0.name == "Wave3Folder" })
        #expect(undoManager.canUndo)

        undoManager.undo()
        try await waitForMutations()
        #expect(browser.catalog.items[createdFolder.id] == nil)
        #expect(undoManager.canRedo)

        undoManager.redo()
        try await waitForMutations()
        #expect(browser.catalog.items[createdFolder.id]?.name == "Wave3Folder")

        // 2. Rename -> Undo -> Redo
        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        undoManager.beginUndoGrouping()
        browser.rename(brief.id, to: "Project brief v2.txt")
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.name == "Project brief v2.txt")

        undoManager.undo()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.name == "Project brief.txt")

        undoManager.redo()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.name == "Project brief v2.txt")

        // 3. Move -> Undo -> Redo
        undoManager.beginUndoGrouping()
        browser.moveItems([brief.id], into: createdFolder.id)
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.parent == createdFolder.id)

        undoManager.undo()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.parent == nil)

        // 4. Trash -> Undo
        undoManager.beginUndoGrouping()
        browser.trashItems([brief.id])
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.trashedAt != nil)

        undoManager.undo()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.trashedAt == nil)
    }

    @MainActor @Test func undoRejectsStaleRevisionAfterExternalCatalogChange() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        browser.undoManager = undoManager
        await browser.load(synchronize: false)

        func waitForMutations() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while (browser.activeMutationLabel != nil || browser.hasModalOperation) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        undoManager.beginUndoGrouping()
        browser.rename(brief.id, to: "Renamed.txt")
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.name == "Renamed.txt")

        // Simulate a concurrent external save advancing the catalog revision.
        var external = browser.catalog
        try external.rename(brief.id, to: "External.txt")
        _ = try await library.disk.save(external)
        library.changed(nil)
        await browser.refreshIfNeeded()
        #expect(browser.catalog.items[brief.id]?.name == "External.txt")

        // Undo must not clobber the newer external state or leave a phantom Redo entry.
        if undoManager.canUndo {
            undoManager.undo()
            try await waitForMutations()
        }
        #expect(browser.catalog.items[brief.id]?.name == "External.txt")
        #expect(browser.problem == DriveError.conflict.localizedDescription)
        #expect(!undoManager.canRedo)
    }

    @MainActor @Test func queuedMutationPreservesActiveMutationStateWhileFirstAwaitsStorage() async throws {
        actor PausedSave: DriveStorage {
            let disk: DiskDriveStorage
            private var shouldPause = true
            private var gate: CheckedContinuation<Void, Never>?
            var waiting: Bool { gate != nil }

            init(_ disk: DiskDriveStorage) { self.disk = disk }

            func pauseNextCommit() { shouldPause = true }
            func resume() { gate?.resume(); gate = nil }

            func load() async throws -> DriveCatalog { try await disk.load() }
            func get(_ block: DriveBlock) async throws -> Data { try await disk.get(block) }
            func commit(
                _ catalog: DriveCatalog,
                replacing before: DriveCatalog,
                from source: any DriveReadable,
                progress: @escaping DriveProgress
            ) async throws -> DriveCatalog {
                if shouldPause {
                    shouldPause = false
                    await withCheckedContinuation { gate = $0 }
                }
                return try await disk.commit(catalog, replacing: before, from: source, progress: progress)
            }
        }

        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let storage = PausedSave(library.disk)
        let browser = DriveBrowser(storage: storage, library: library, queue: .inMemory())
        await browser.load(synchronize: false)

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let readingList = try #require(browser.visible.first { $0.name == "Reading list.md" })
        let originalReadingStar = readingList.starred

        func waitUntilPaused() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await storage.waiting) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            let paused = await storage.waiting
            try #require(paused)
        }

        func waitForMutations() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while browser.activeMutationLabel != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        // 1. Active item-scoped mutation paused while a second item-scoped mutation is enqueued.
        browser.rename(brief.id, to: "Project brief paused.txt")
        try await waitUntilPaused()
        #expect(browser.mutatingItemIDs == [brief.id])
        #expect(browser.isMutating(brief.id))
        #expect(!browser.isMutating(readingList.id))

        browser.toggleStar(for: readingList)
        #expect(browser.mutatingItemIDs == [brief.id, readingList.id])
        #expect(browser.isMutating(brief.id))
        #expect(browser.isMutating(readingList.id))

        await storage.resume()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.name == "Project brief paused.txt")
        #expect(browser.catalog.items[readingList.id]?.starred == !originalReadingStar)
        #expect(browser.mutatingItemIDs.isEmpty)
        #expect(!browser.hasCatalogWideMutation)

        // 2. Active catalog-wide mutation paused while a non-catalog-wide mutation is enqueued.
        await storage.pauseNextCommit()
        let updatedBrief = try #require(browser.catalog.items[brief.id])
        let updatedReadingList = try #require(browser.catalog.items[readingList.id])
        browser.update("Catalog-wide pass", affectedIDs: [updatedBrief.id], catalogWide: true) { catalog in
            try catalog.star([updatedBrief.id], value: !updatedBrief.starred)
            return [updatedBrief.id]
        }
        try await waitUntilPaused()
        #expect(browser.hasCatalogWideMutation)
        #expect(browser.mutatingItemIDs == [updatedBrief.id])

        browser.toggleStar(for: updatedReadingList)
        #expect(browser.hasCatalogWideMutation)
        #expect(browser.mutatingItemIDs == [updatedBrief.id, updatedReadingList.id])
        #expect(browser.isMutating(updatedBrief.id))
        #expect(browser.isMutating(updatedReadingList.id))

        await storage.resume()
        try await waitForMutations()
        #expect(browser.catalog.items[updatedBrief.id]?.starred == !updatedBrief.starred)
        #expect(browser.catalog.items[updatedReadingList.id]?.starred == !updatedReadingList.starred)
        #expect(browser.mutatingItemIDs.isEmpty)
        #expect(!browser.hasCatalogWideMutation)
    }

    @MainActor @Test func undoReplayRefusalAndSaveFailureDoNotLeaveRedoEntry() async throws {
        actor FailingSaveStorage: DriveStorage {
            let disk: DiskDriveStorage
            private var nextCommitError: (any Error)?

            init(_ disk: DiskDriveStorage) { self.disk = disk }

            func failNextCommit(with error: any Error) { nextCommitError = error }

            func load() async throws -> DriveCatalog { try await disk.load() }
            func get(_ block: DriveBlock) async throws -> Data { try await disk.get(block) }
            func commit(
                _ catalog: DriveCatalog,
                replacing before: DriveCatalog,
                from source: any DriveReadable,
                progress: @escaping DriveProgress
            ) async throws -> DriveCatalog {
                if let error = nextCommitError {
                    nextCommitError = nil
                    throw error
                }
                return try await disk.commit(catalog, replacing: before, from: source, progress: progress)
            }
        }

        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let storage = FailingSaveStorage(library.disk)
        let browser = DriveBrowser(storage: storage, library: library, queue: .inMemory())
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        browser.undoManager = undoManager
        await browser.load(synchronize: false)

        func waitForMutations() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while browser.activeMutationLabel != nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })

        // 1. Replay refused synchronously while a modal operation is active must not leave a Redo entry.
        undoManager.beginUndoGrouping()
        browser.rename(brief.id, to: "Renamed.txt")
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.name == "Renamed.txt")
        #expect(undoManager.canUndo)
        #expect(!undoManager.canRedo)

        browser.busy = "Unlocking"
        undoManager.undo()
        #expect(!undoManager.canRedo)
        #expect(browser.catalog.items[brief.id]?.name == "Renamed.txt")
        browser.busy = nil

        // 2. Replay whose async storage save throws must clear the Redo entry.
        undoManager.beginUndoGrouping()
        browser.rename(brief.id, to: "Renamed Again.txt")
        try await waitForMutations()
        undoManager.endUndoGrouping()
        #expect(browser.catalog.items[brief.id]?.name == "Renamed Again.txt")
        #expect(undoManager.canUndo)
        #expect(!undoManager.canRedo)

        await storage.failNextCommit(with: DriveError.cannotWrite)
        undoManager.undo()
        try await waitForMutations()
        #expect(browser.catalog.items[brief.id]?.name == "Renamed Again.txt")
        #expect(browser.problem == DriveError.cannotWrite.localizedDescription)
        #expect(!undoManager.canRedo)
        #expect(!undoManager.canUndo)
    }

    @MainActor @Test func pasteCopiesIntoTargetFolderAndClipboardRoundTrip() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        browser.undoManager = undoManager
        await browser.load(synchronize: false)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ATProtoDriveClipboardTest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        let brief = try #require(browser.visible.first { $0.name == "Project brief.txt" })
        let design = try #require(browser.visible.first { $0.name == "Design" })

        browser.selection = [brief.id]
        #expect(browser.copySelectionToPasteboard(pasteboard: pasteboard))
        #expect(browser.canPasteFromPasteboard(pasteboard: pasteboard))

        browser.navigate(to: design.id, section: .files)
        undoManager.beginUndoGrouping()
        browser.pasteFromPasteboard(pasteboard: pasteboard)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.activeMutationLabel != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        undoManager.endUndoGrouping()

        let copied = try #require(browser.catalog.items.values.first { $0.parent == design.id && $0.name == "Project brief.txt" })
        #expect(copied.id != brief.id)
        #expect(copied.current?.blocks == brief.current?.blocks)

        undoManager.undo()
        let undoDeadline = ContinuousClock.now + .seconds(5)
        while browser.activeMutationLabel != nil && ContinuousClock.now < undoDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.catalog.items[copied.id] == nil)
    }

    @MainActor @Test func crossLibraryClipboardPasteCopiesViaTransferQueueAndHandlesExpiredSessions() async throws {
        let sourceDir = try DriveTestDirectory()
        let destDir = try DriveTestDirectory()
        defer {
            sourceDir.cleanUp()
            destDir.cleanUp()
        }

        let sourceLibrary = DriveLibrary(root: sourceDir.root)
        let destLibrary = DriveLibrary(root: destDir.root)
        try await DriveSample.seed(sourceLibrary.disk)
        try await DriveSample.seed(destLibrary.disk)

        let sourceInitial = try await sourceLibrary.disk.load()
        let brief = try #require(sourceInitial.items.values.first { $0.name == "Project brief.txt" })
        let expectedVersionCount = brief.versions.count + 1
        let updatedText = "Cross-drive clipboard version two"
        _ = try await DriveFiles.text(
            updatedText,
            named: brief.name,
            parent: brief.parent,
            catalog: sourceInitial,
            storage: sourceLibrary.disk,
            replacing: brief.id
        )

        let sourceBrowser = DriveBrowser(storage: sourceLibrary.disk, library: sourceLibrary, queue: .inMemory())
        let destQueue = TransferQueue.inMemory()
        let destBrowser = DriveBrowser(storage: destLibrary.disk, library: destLibrary, queue: destQueue)
        await sourceBrowser.load(synchronize: false)
        await destBrowser.load(synchronize: false)

        let destDesign = try #require(destBrowser.visible.first { $0.name == "Design" })
        destBrowser.navigate(to: destDesign.id, section: .files)

        let clock = ControlledDragClock()
        let coordinator = DriveClipboardCoordinator(maxSessionCount: 2, clock: clock, now: { clock.date })
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("ATProtoDriveCrossClipboardTest-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }

        sourceBrowser.selection = [brief.id]
        #expect(sourceBrowser.copySelectionToPasteboard(pasteboard: pasteboard, coordinator: coordinator))
        #expect(sourceBrowser.driveIdentity != destBrowser.driveIdentity)
        #expect(destBrowser.canPasteFromPasteboard(pasteboard: pasteboard, coordinator: coordinator))

        #expect(destBrowser.pasteFromPasteboard(pasteboard: pasteboard, coordinator: coordinator))
        let deadline = ContinuousClock.now + .seconds(5)
        while destBrowser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let copied = try #require(destBrowser.catalog.items.values.first {
            $0.parent == destDesign.id && $0.name == "Project brief.txt"
        })
        #expect(copied.versions.count == expectedVersionCount)
        let copiedData = try await DriveFiles.read(try #require(copied.current), from: destLibrary.disk, maximum: 1024 * 1024)
        #expect(String(data: copiedData, encoding: .utf8) == updatedText)
        #expect(!destQueue.jobs.isEmpty)
        #expect(destBrowser.notice == "Copied 1 item")

        // Clipboard session remains reusable for repeated pastes until it expires.
        #expect(destBrowser.canPasteFromPasteboard(pasteboard: pasteboard, coordinator: coordinator))

        // Expiring the clipboard session disables paste and surfaces a clear notice on paste attempt.
        clock.advance(by: .seconds(DriveClipboardCoordinator.defaultSessionTTL))
        #expect(!destBrowser.canPasteFromPasteboard(pasteboard: pasteboard, coordinator: coordinator))
        destBrowser.notice = nil
        #expect(!destBrowser.pasteFromPasteboard(pasteboard: pasteboard, coordinator: coordinator))
        #expect(destBrowser.notice?.contains("no longer available") == true)
    }

    @MainActor @Test func clipboardCoordinatorBoundsCapacityAndReleasesExpiredStorage() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let catalog = try await library.disk.load()
        let brief = try #require(catalog.items.values.first { $0.name == "Project brief.txt" })

        let clock = ControlledDragClock()
        let coordinator = DriveClipboardCoordinator(maxSessionCount: 2, clock: clock, now: { clock.date })

        weak var weakFirstStorage: ProbeReadableStorage?
        let firstPayload: DriveClipboardPayload = {
            let storage = ProbeReadableStorage(library.disk)
            weakFirstStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: "did:plc:first",
                driveIdentity: "did:plc:first",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()
        clock.advance(by: .seconds(10))

        let secondPayload = coordinator.register(
            windowID: UUID(),
            libraryKey: "did:plc:second",
            driveIdentity: "did:plc:second",
            ids: [brief.id],
            snapshot: catalog,
            storage: library.disk
        )
        clock.advance(by: .seconds(10))

        weak var weakThirdStorage: ProbeReadableStorage?
        let thirdPayload: DriveClipboardPayload = {
            let storage = ProbeReadableStorage(library.disk)
            weakThirdStorage = storage
            return coordinator.register(
                windowID: UUID(),
                libraryKey: "did:plc:third",
                driveIdentity: "did:plc:third",
                ids: [brief.id],
                snapshot: catalog,
                storage: storage
            )
        }()

        #expect(coordinator.activeSessionCount == 2)
        #expect(coordinator.session(for: try #require(firstPayload.token)) == nil)
        #expect(weakFirstStorage == nil)
        #expect(coordinator.session(for: try #require(secondPayload.token)) != nil)
        #expect(coordinator.session(for: try #require(thirdPayload.token)) != nil)

        clock.advance(by: .seconds(DriveClipboardCoordinator.defaultSessionTTL))
        let deadline = ContinuousClock.now + .seconds(2)
        while coordinator.activeSessionCount > 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(coordinator.activeSessionCount == 0)
        #expect(weakThirdStorage == nil)
    }

    @MainActor @Test func exportPromiseStreamsVerifiedFileAndFolderToDestination() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        try await DriveSample.seed(library.disk)
        let catalog = try await library.disk.load()

        let brief = try #require(catalog.items.values.first { $0.name == "Project brief.txt" })
        let design = try #require(catalog.items.values.first { $0.name == "Design" })

        let outDir = directory.root.appendingPathComponent("PromiseOut", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let fileSubset = try catalog.projection(of: [brief.id])
        let fileDest = outDir.appendingPathComponent("Project brief.txt")
        try await DriveFiles.exportPromise(fileSubset, from: library.disk, to: fileDest)
        #expect(FileManager.default.fileExists(atPath: fileDest.path))
        let exportedData = try Data(contentsOf: fileDest)
        #expect(!exportedData.isEmpty)

        let folderSubset = try catalog.projection(of: [design.id])
        let folderDest = outDir.appendingPathComponent("Design", isDirectory: true)
        try await DriveFiles.exportPromise(folderSubset, from: library.disk, to: folderDest)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: folderDest.path, isDirectory: &isDir) && isDir.boolValue)

        // Ensure no temporary staging directories were left behind.
        let contents = try FileManager.default.contentsOfDirectory(atPath: outDir.path)
        #expect(!contents.contains { $0.hasPrefix(".ATProtoDrive-promise-") })
    }

    @Test func deepLinkRouteParsesAndRoundTripsBothSchemesWhileIgnoringOAuthAndShare() throws {
        let folderID = UUID()
        let itemID = UUID()
        let accountDID = "did:plc:alice1234567890"
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)

        let revealRoute = DriveDeepLinkRoute.reveal(
            target: DriveDeepLinkTarget(domainID: domainID, accountDID: accountDID),
            folderID: folderID,
            itemID: itemID,
            section: "files"
        )
        let revealURL = try #require(revealRoute.url())
        #expect(revealURL.scheme == "atprotodrive")
        #expect(DriveDeepLinkRoute.parse(revealURL) == revealRoute)

        let bundleRevealURL = try #require(revealRoute.url(scheme: DriveDeepLinkRoute.bundleScheme))
        #expect(DriveDeepLinkRoute.parse(bundleRevealURL) == revealRoute)

        // Path-based reveal fallback (`atprotodrive://reveal/<domain>/<itemUUID>`)
        let pathRevealURL = try #require(URL(string: "atprotodrive://reveal/local-drive/\(itemID.uuidString.lowercased())"))
        #expect(DriveDeepLinkRoute.parse(pathRevealURL) == .reveal(
            target: DriveDeepLinkTarget(domainID: "local-drive"),
            folderID: nil,
            itemID: itemID,
            section: nil
        ))

        // Conflicts with optional item parameter (from Finder custom action)
        let conflictsRoute = DriveDeepLinkRoute.conflicts(
            target: DriveDeepLinkTarget(domainID: domainID, accountDID: accountDID),
            itemID: itemID
        )
        let conflictsURL = try #require(conflictsRoute.url())
        #expect(DriveDeepLinkRoute.parse(conflictsURL) == conflictsRoute)

        // Unlock, sync, reconnect, backups, activity, finder, settings
        let unlockURL = try #require(URL(string: "atprotodrive://unlock?account=\(accountDID)"))
        #expect(DriveDeepLinkRoute.parse(unlockURL) == .unlock(target: DriveDeepLinkTarget(accountDID: accountDID)))

        let syncURL = try #require(URL(string: "atprotodrive://sync?domain=\(domainID)"))
        #expect(DriveDeepLinkRoute.parse(syncURL) == .sync(target: DriveDeepLinkTarget(domainID: domainID)))

        let reconnectURL = try #require(URL(string: "atprotodrive://reconnect?account=\(accountDID)"))
        #expect(DriveDeepLinkRoute.parse(reconnectURL) == .reconnect(accountDID: accountDID))

        let finderURL = try #require(URL(string: "atprotodrive://finder"))
        #expect(DriveDeepLinkRoute.parse(finderURL) == .settings(tab: .finder, accountDID: nil))

        let settingsAccountsURL = try #require(URL(string: "atprotodrive://settings/accounts?account=\(accountDID)"))
        #expect(DriveDeepLinkRoute.parse(settingsAccountsURL) == .settings(tab: .accounts, accountDID: accountDID))

        let backupsURL = try #require(URL(string: "atprotodrive://backups?account=\(accountDID)"))
        #expect(DriveDeepLinkRoute.parse(backupsURL) == .backups(accountDID: accountDID))

        let activityURL = try #require(URL(string: "atprotodrive://activity"))
        #expect(DriveDeepLinkRoute.parse(activityURL) == .activity(accountDID: nil))

        // OAuth callback and PR #111 share URLs must NOT be intercepted.
        let oauthCallback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?code=abc&state=xyz&iss=https://bsky.social"))
        #expect(DriveDeepLinkRoute.parse(oauthCallback) == nil)
        let shareURL = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=at:space/did:plc:abc/type/key"))
        #expect(DriveDeepLinkRoute.parse(shareURL) == nil)
        let unknownURL = try #require(URL(string: "atprotodrive://nonexistent"))
        #expect(DriveDeepLinkRoute.parse(unknownURL) == nil)
        let foreignURL = try #require(URL(string: "https://example.com/reveal"))
        #expect(DriveDeepLinkRoute.parse(foreignURL) == nil)
    }

    @Test func deepLinkResolverMapsDomainHashesAccountsAndTeams() {
        let aliceDID = "did:plc:alice000000000000000001"
        let bobDID = "did:plc:bob00000000000000000002"
        let teamURI = "at:space/did:plc:group1/blue.catbird.drive.team/main"
        let aliceDomain = DriveDomainDescriptor.domainRawID(forAccountDID: aliceDID)
        let bobDomain = DriveDomainDescriptor.domainRawID(forAccountDID: bobDID)
        let teamDomain = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamURI)
        let teamRecord = DrivePersistedTeamDriveRecord(
            spaceURI: teamURI,
            groupDID: "did:plc:group1",
            accountDID: aliceDID,
            displayName: "Design Team"
        )

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(domainID: DriveDomainDescriptor.localDomainRawID),
            accountDIDs: [aliceDID]
        ) == .local)

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(domainID: aliceDomain),
            accountDIDs: [aliceDID]
        ) == .account(did: aliceDID))

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(domainID: bobDomain),
            accountDIDs: [aliceDID],
            reconnectAccountDIDs: [bobDID]
        ) == .account(did: bobDID))

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(domainID: teamDomain),
            accountDIDs: [aliceDID],
            enabledTeamDrives: [teamRecord]
        ) == .team(accountDID: aliceDID, spaceURI: teamURI))

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(domainID: "account-unknown"),
            accountDIDs: [aliceDID]
        ) == .unresolved)

        #expect(DriveDeepLinkResolver.resolve(
            DriveDeepLinkTarget(),
            accountDIDs: [aliceDID],
            fallbackConflictDID: aliceDID,
            defaultToLocalWhenEmpty: false
        ) == .account(did: aliceDID))
    }

    @Test func commandEligibilityEnforcesFinderIdiomsAndGuards() {
        let mountedFile = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: false, canAdd: true, canDelete: true,
            hasModalOperation: false, selectionCount: 1, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: true, isMountedInFinder: true,
            canPasteFromPasteboard: true
        )
        #expect(mountedFile.canNewFolder)
        #expect(mountedFile.canNewFolderWithSelection)
        #expect(mountedFile.canNewTextDocument)
        #expect(mountedFile.canOpenWithDefaultApp)
        #expect(mountedFile.canQuickLook)
        #expect(mountedFile.canRevealInFinder)
        #expect(mountedFile.revealInFinderTitle == "Reveal in Finder")
        #expect(mountedFile.canGetInfo)
        #expect(mountedFile.canRename)
        #expect(mountedFile.canDuplicate)
        #expect(mountedFile.canCopyPath)
        #expect(mountedFile.canCopyLink)
        #expect(mountedFile.canMoveToTrash)
        #expect(mountedFile.moveToTrashTitle == "Move to Trash")
        #expect(mountedFile.canPaste)

        let unmountedEmpty = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: false, canAdd: true, canDelete: true,
            hasModalOperation: false, selectionCount: 0, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false
        )
        #expect(unmountedEmpty.canGetInfo)
        #expect(unmountedEmpty.canCopyPath)
        #expect(!unmountedEmpty.canRevealInFinder)
        #expect(unmountedEmpty.revealInFinderTitle == "Save to Finder…")
        #expect(!unmountedEmpty.canOpenWithDefaultApp)
        #expect(!unmountedEmpty.canMoveToTrash)

        let trashSelected = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: true, canAdd: false, canDelete: true,
            hasModalOperation: false, selectionCount: 1, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: true,
            canPasteFromPasteboard: false
        )
        #expect(!trashSelected.canNewFolder)
        #expect(!trashSelected.canDuplicate)
        #expect(!trashSelected.canCopyLink)
        #expect(trashSelected.canMoveToTrash)
        #expect(trashSelected.moveToTrashTitle == "Delete Permanently…")

        let readOnlyArchive = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: true, inTrash: false, canAdd: false, canDelete: false,
            hasModalOperation: false, selectionCount: 1, singleItemIsFolder: false,
            singleItemIsArchive: true, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false
        )
        #expect(!readOnlyArchive.canOpenWithDefaultApp)
        #expect(!readOnlyArchive.canMoveToTrash)
        #expect(!readOnlyArchive.canDuplicate)
        #expect(readOnlyArchive.canRevealInFinder)
    }

    @Test func commandEligibilityCanSelectAllTracksLoadedVisibleAndModalState() {
        let populated = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: false, canAdd: true, canDelete: true,
            hasModalOperation: false, selectionCount: 0, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false, visibleCount: 3
        )
        #expect(populated.canSelectAll)
        #expect(!populated.canCopy)
        #expect(!populated.canPaste)

        let emptyFolder = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: false, canAdd: true, canDelete: true,
            hasModalOperation: false, selectionCount: 0, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false, visibleCount: 0
        )
        #expect(!emptyFolder.canSelectAll)

        let unloaded = DriveCommandEligibility.evaluate(
            loaded: false, readOnly: false, inTrash: false, canAdd: false, canDelete: false,
            hasModalOperation: false, selectionCount: 0, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false, visibleCount: 3
        )
        #expect(!unloaded.canSelectAll)

        let modalBusy = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: false, inTrash: false, canAdd: false, canDelete: false,
            hasModalOperation: true, selectionCount: 1, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false, visibleCount: 3
        )
        #expect(!modalBusy.canSelectAll)

        let readOnlyVisible = DriveCommandEligibility.evaluate(
            loaded: true, readOnly: true, inTrash: false, canAdd: false, canDelete: false,
            hasModalOperation: false, selectionCount: 0, singleItemIsFolder: false,
            singleItemIsArchive: false, canInlineRenameSingle: false, isMountedInFinder: false,
            canPasteFromPasteboard: false, visibleCount: 2
        )
        #expect(readOnlyVisible.canSelectAll)
    }

    @Test func sidebarProjectionAccountSummariesAndSectionGroupingMatchLiveDestinations() throws {
        let summaries = DriveSidebarProjection.accountSummaries(
            connected: [
                (id: "did:plc:alice", handle: "alice.bsky.social")
            ],
            disconnected: [
                AccountStore.DisconnectedAccount(
                    id: "did:plc:alice",
                    handle: "alice.bsky.social",
                    authMode: .cab,
                    reason: .missingSession
                ),
                AccountStore.DisconnectedAccount(
                    id: "did:plc:bob",
                    handle: "bob.bsky.social",
                    authMode: .publicOAuth,
                    reason: .missingSession
                )
            ]
        )

        #expect(summaries.count == 2)
        #expect(summaries[0] == SidebarAccountSummary(did: "did:plc:alice", handle: "alice.bsky.social"))
        #expect(summaries[1].did == "did:plc:bob")
        #expect(summaries[1].isDisconnected)
        #expect(summaries[1].needsReconnect)
        #expect(summaries[1].disconnectSummary == AccountStore.RestoreFailureReason.missingSession.summaryTitle)

        let pdsURL = try #require(URL(string: "https://pds.example"))
        let opened = [
            OpenedRepositorySummary(did: "did:plc:public", handle: "public.example", pdsURL: pdsURL)
        ]
        let rows = DriveSidebarProjection.rows(
            accounts: summaries,
            openedRepositories: opened,
            showDeveloperTools: true
        )
        let groups = DriveSidebarProjection.groupedRows(from: rows)

        #expect(groups.map(\.section) == [
            .library,
            .account("did:plc:alice"),
            .account("did:plc:bob"),
            .openedAndRecent
        ])
        #expect(groups.map(\.title) == [
            "On My Mac",
            "alice.bsky.social",
            "bob.bsky.social",
            "Public Repository"
        ])
        #expect(groups[1].rows.contains { $0.source == .account(did: "did:plc:alice", destination: .drive) })
        #expect(groups[1].rows.contains { $0.source == .account(did: "did:plc:alice", destination: .teamDrives) })
        #expect(groups[2].rows.map(\.source) == [.account(did: "did:plc:bob", destination: .serverAndAccount)])
        #expect(groups[3].rows.map(\.source) == [.openedPublicRepository(did: "did:plc:public")])
    }

    @Test func dropValidationRejectsSelfDescendantCyclesTrashedAndNoOpMoves() throws {
        var catalog = DriveCatalog()
        let parent = try catalog.createFolder(named: "Design", parent: nil)
        let child = try catalog.createFolder(named: "Sketches", parent: parent)
        let sibling = try catalog.createFolder(named: "Receipts", parent: nil)
        let trashed = try catalog.createFolder(named: "Old", parent: nil)
        try catalog.trash([trashed])
        let file = DriveItem(parent: parent, name: "brief.txt", kind: .file, date: Date())
        try catalog.insert(file)

        // Reject self-drop and dropping a folder into its own descendant
        #expect(!DriveDropValidation.canMove([parent], into: parent, in: catalog))
        #expect(!DriveDropValidation.canMove([parent], into: child, in: catalog))
        // Reject dropping into a trashed folder or dropping a trashed item
        #expect(!DriveDropValidation.canMove([file.id], into: trashed, in: catalog))
        #expect(!DriveDropValidation.canMove([trashed], into: sibling, in: catalog))
        // Reject no-op drop onto current parent
        #expect(!DriveDropValidation.canMove([file.id], into: parent, in: catalog))
        #expect(!DriveDropValidation.canMove([parent], into: nil, in: catalog))
        // Accept valid moves (to sibling folder, subfolder, and drive root)
        #expect(DriveDropValidation.canMove([file.id], into: child, in: catalog))
        #expect(DriveDropValidation.canMove([file.id], into: sibling, in: catalog))
        #expect(DriveDropValidation.canMove([file.id], into: nil, in: catalog))
        #expect(DriveDropValidation.canMove([child], into: sibling, in: catalog))
    }

    @Test func windowChromeTitleAndInspectorPrivacyResolveAccurately() {
        let rootChrome = DriveWindowChromeTitle.resolve(
            location: "On My Mac · Sample",
            baseSubtitle: "Temporary library",
            sectionTitle: nil,
            folderName: nil,
            ancestorNames: []
        )
        #expect(rootChrome.title == "On My Mac · Sample")
        #expect(rootChrome.subtitle == "Temporary library")

        let nestedChrome = DriveWindowChromeTitle.resolve(
            location: "My Drive",
            baseSubtitle: "alice.bsky.social",
            sectionTitle: nil,
            folderName: "Sketches",
            ancestorNames: ["Design"]
        )
        #expect(nestedChrome.title == "Sketches")
        #expect(nestedChrome.subtitle == "My Drive › Design")

        let starredChrome = DriveWindowChromeTitle.resolve(
            location: "On My Mac",
            baseSubtitle: "Local files",
            sectionTitle: "Starred",
            folderName: nil,
            ancestorNames: []
        )
        #expect(starredChrome.title == "On My Mac")
        #expect(starredChrome.subtitle == "Local files · Starred")

        // Local On My Mac files must never show orange "Server-readable (unencrypted)"
        #expect(DriveInspectorPrivacyStatus.resolve(
            isLocalLibrary: true,
            isReadOnlyLegacyShare: false,
            sharedMountEncrypted: nil,
            driveIsEncrypted: false
        ) == .localOnly)

        #expect(DriveInspectorPrivacyStatus.resolve(
            isLocalLibrary: false,
            isReadOnlyLegacyShare: false,
            sharedMountEncrypted: nil,
            driveIsEncrypted: true
        ) == .encrypted)

        #expect(DriveInspectorPrivacyStatus.resolve(
            isLocalLibrary: false,
            isReadOnlyLegacyShare: true,
            sharedMountEncrypted: nil,
            driveIsEncrypted: true
        ) == .serverReadable)
    }

    @MainActor @Test func scopedPendingDriveActionRejectsCrossDriveHijackAndPreservesWindowReuseRules() {
        let aliceDID = "did:plc:alice000000000000000001"
        let bobDID = "did:plc:bob00000000000000000002"
        let teamURI = "at:space/did:plc:group1/blue.catbird.drive.team/main"
        let itemID = UUID()

        let session = BrowserSession(selectedSource: .global(.localDrive))
        let aliceAction = BrowserSession.DrivePendingAction(
            targetSource: .account(did: aliceDID, destination: .drive),
            kind: .openConflicts(itemID: itemID)
        )
        session.requestDriveAction(aliceAction)

        // Outgoing On My Mac or another account / read-only workspace must NOT hijack Alice's action.
        #expect(session.consumePendingDriveAction(matchingAccountDID: nil, readOnly: false, teamSpaceURI: nil) == nil)
        #expect(session.consumePendingDriveAction(matchingAccountDID: bobDID, readOnly: false, teamSpaceURI: nil) == nil)
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: true, teamSpaceURI: nil) == nil)
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: false, teamSpaceURI: teamURI) == nil)
        #expect(session.pendingDriveAction == aliceAction)

        // Matching Alice My Drive workspace consumes it once.
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: false, teamSpaceURI: nil) == aliceAction)
        #expect(session.pendingDriveAction == nil)

        // Team Drive actions only match exact teamSpaceURI.
        let teamAction = BrowserSession.DrivePendingAction(
            targetSource: .account(did: aliceDID, destination: .teamDrives),
            teamSpaceURI: teamURI,
            kind: .focusUnlock
        )
        session.requestDriveAction(teamAction)
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: false, teamSpaceURI: nil) == nil)
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: false, teamSpaceURI: "at:space/other") == nil)
        #expect(session.consumePendingDriveAction(matchingAccountDID: aliceDID, readOnly: false, teamSpaceURI: teamURI) == teamAction)

        // Local reveal actions match local workspace and preserve requested section.
        let localStarredReveal = BrowserSession.DrivePendingAction(
            targetSource: .global(.localStarred),
            kind: .revealItem(itemID, preferredSection: .starred)
        )
        #expect(localStarredReveal.matchesWorkspace(accountDID: nil, readOnly: false, teamSpaceURI: nil))
        #expect(!localStarredReveal.matchesWorkspace(accountDID: aliceDID, readOnly: false, teamSpaceURI: nil))

        // Main window reuse matches visible OR minimized windows, while excluding Settings windows.
        #expect(DriveAppCoordinator.shouldReuseMainWindow(canBecomeMain: true, isVisible: true, isMiniaturized: false, identifier: "main"))
        #expect(DriveAppCoordinator.shouldReuseMainWindow(canBecomeMain: true, isVisible: false, isMiniaturized: true, identifier: "main"))
        #expect(!DriveAppCoordinator.shouldReuseMainWindow(canBecomeMain: true, isVisible: false, isMiniaturized: false, identifier: "main"))
        #expect(!DriveAppCoordinator.shouldReuseMainWindow(canBecomeMain: true, isVisible: true, isMiniaturized: false, identifier: "com_apple_SwiftUI_Settings_window"))
        #expect(!DriveAppCoordinator.shouldReuseMainWindow(canBecomeMain: false, isVisible: true, isMiniaturized: false, identifier: nil))
    }

    @MainActor @Test func windowRepresentedURLAnchorClearsOnDetachWithoutClobberingNextDrive() {
        ensureAppKitInitialized()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let firstURL = URL(fileURLWithPath: "/tmp/ATD-Drive-A", isDirectory: true)
        let secondURL = URL(fileURLWithPath: "/tmp/ATD-Drive-B", isDirectory: true)

        let firstAnchor = DriveWindowAnchorNSView()
        firstAnchor.desiredURL = firstURL
        window.contentView?.addSubview(firstAnchor)
        #expect(window.representedURL == firstURL)

        // Detaching from window clears representedURL before SwiftUI dismantle runs.
        firstAnchor.removeFromSuperview()
        #expect(window.representedURL == nil)

        // Switching directly to a second mounted drive must not be clobbered by firstAnchor's dismantle.
        let secondAnchor = DriveWindowAnchorNSView()
        secondAnchor.desiredURL = firstURL
        window.contentView?.addSubview(secondAnchor)
        #expect(window.representedURL == firstURL)
        window.representedURL = secondURL
        secondAnchor.removeFromSuperview()
        secondAnchor.clearFromWindow()
        #expect(window.representedURL == secondURL)
    }

    @Test func sharedDriveDeepLinkBuildersRoundTripThroughAppRouter() throws {
        let accountDID = "did:plc:alice000000000000000001"
        let accountDomain = DriveDomainDescriptor.domainRawID(forAccountDID: accountDID)
        let teamURI = "at:space/did:plc:group1/blue.catbird.drive.team/main"
        let teamDomain = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamURI)
        let folderID = UUID()
        let itemID = UUID()

        #expect(DriveDeepLinkRoute.parse(DriveDeepLink.openURL()) == .open)

        let revealPersonal = DriveDeepLink.revealURL(
            domainID: accountDomain,
            accountDID: accountDID,
            folderID: folderID,
            itemID: itemID,
            section: "files"
        )
        #expect(DriveDeepLinkRoute.parse(revealPersonal) == .reveal(
            target: DriveDeepLinkTarget(domainID: accountDomain, accountDID: accountDID),
            folderID: folderID,
            itemID: itemID,
            section: "files"
        ))

        let revealTeam = DriveDeepLink.revealURL(
            domainID: teamDomain,
            accountDID: accountDID,
            teamSpaceURI: teamURI,
            folderID: nil,
            itemID: itemID,
            section: "trash"
        )
        #expect(DriveDeepLinkRoute.parse(revealTeam) == .reveal(
            target: DriveDeepLinkTarget(domainID: teamDomain, accountDID: accountDID, teamSpaceURI: teamURI),
            folderID: nil,
            itemID: itemID,
            section: "trash"
        ))

        let conflictsURL = DriveDeepLink.conflictsURL(
            domainID: accountDomain,
            accountDID: accountDID,
            itemID: itemID
        )
        #expect(DriveDeepLinkRoute.parse(conflictsURL) == .conflicts(
            target: DriveDeepLinkTarget(domainID: accountDomain, accountDID: accountDID),
            itemID: itemID
        ))

        let unlockURL = DriveDeepLink.unlockURL(
            domainID: teamDomain,
            accountDID: accountDID,
            teamSpaceURI: teamURI
        )
        #expect(DriveDeepLinkRoute.parse(unlockURL) == .unlock(
            target: DriveDeepLinkTarget(domainID: teamDomain, accountDID: accountDID, teamSpaceURI: teamURI)
        ))

        let syncURL = DriveDeepLink.syncURL(
            domainID: accountDomain,
            accountDID: accountDID
        )
        #expect(DriveDeepLinkRoute.parse(syncURL) == .sync(
            target: DriveDeepLinkTarget(domainID: accountDomain, accountDID: accountDID)
        ))

        let reconnectURL = DriveDeepLink.reconnectURL(accountDID: accountDID)
        #expect(DriveDeepLinkRoute.parse(reconnectURL) == .reconnect(accountDID: accountDID))

        #expect(DriveDeepLinkRoute.parse(DriveDeepLink.settingsURL()) == .settings(tab: .general, accountDID: nil))
        #expect(DriveDeepLinkRoute.parse(DriveDeepLink.settingsURL(tab: "general")) == .settings(tab: .general, accountDID: nil))
        #expect(DriveDeepLinkRoute.parse(DriveDeepLink.settingsURL(tab: "finder")) == .settings(tab: .finder, accountDID: nil))
        #expect(DriveDeepLinkRoute.parse(DriveDeepLink.settingsURL(tab: "accounts")) == .settings(tab: .accounts, accountDID: nil))

        // Verify DriveFinderController.deepLinkURL outputs also parse identically.
        let controllerSettings = try #require(DriveFinderController.deepLinkURL(action: "settings", path: "finder"))
        #expect(DriveDeepLinkRoute.parse(controllerSettings) == .settings(tab: .finder, accountDID: nil))

        let controllerConflicts = try #require(DriveFinderController.deepLinkURL(
            action: "conflicts",
            domainID: accountDomain,
            accountDID: accountDID,
            itemID: itemID
        ))
        #expect(DriveDeepLinkRoute.parse(controllerConflicts) == .conflicts(
            target: DriveDeepLinkTarget(domainID: accountDomain, accountDID: accountDID),
            itemID: itemID
        ))

        let controllerReconnect = try #require(DriveFinderController.deepLinkURL(
            action: "reconnect",
            accountDID: accountDID
        ))
        #expect(DriveDeepLinkRoute.parse(controllerReconnect) == .reconnect(accountDID: accountDID))
    }

    @MainActor @Test func describeMapsLocalErrorsAndUsesNeutralFallback() {
        struct CustomLocalizedError: LocalizedError {
            let errorDescription: String?
        }
        struct UnknownError: Error {}

        let serverMessage = DriveBrowser.describe(DriveError.unsupportedServer)
        #expect(serverMessage == DriveError.unsupportedServer.localizedDescription)
        #expect(serverMessage.contains("#atproto_space_host"))

        let accountNotFound = DriveBrowser.describe(DriveSyncAuthError.accountNotFound)
        #expect(accountNotFound == DriveSyncAuthError.accountNotFound.localizedDescription)
        #expect(!accountNotFound.contains("#atproto_space_host"))

        let authRequired = DriveBrowser.describe(DriveSyncAuthError.authenticationRequired)
        #expect(authRequired == DriveSyncAuthError.authenticationRequired.localizedDescription)
        #expect(!authRequired.contains("#atproto_space_host"))

        let finderError = NSFileProviderError(.notAuthenticated)
        let finderMessage = DriveBrowser.describe(finderError)
        #expect(finderMessage == finderError.localizedDescription)
        #expect(!finderMessage.contains("#atproto_space_host"))

        let posixError = POSIXError(.ENOSPC)
        let posixMessage = DriveBrowser.describe(posixError)
        #expect(posixMessage == posixError.localizedDescription)
        #expect(!posixMessage.contains("#atproto_space_host"))

        let importLocalMessage = DriveBrowser.describe(
            DriveImportError(saved: 2, total: 5, reason: POSIXError(.EACCES))
        )
        #expect(importLocalMessage == "Saved 2 of 5 items. \(POSIXError(.EACCES).localizedDescription)")
        #expect(!importLocalMessage.contains("#atproto_space_host"))

        let importUnknownMessage = DriveBrowser.describe(
            DriveImportError(saved: 1, total: 3, reason: UnknownError())
        )
        #expect(importUnknownMessage == "Saved 1 of 3 items. \(DriveBrowser.genericFallbackDescription)")
        #expect(!importUnknownMessage.contains("#atproto_space_host"))

        let customMessage = DriveBrowser.describe(
            CustomLocalizedError(errorDescription: "  Local vault index could not be opened.  ")
        )
        #expect(customMessage == "Local vault index could not be opened.")
        #expect(!customMessage.contains("#atproto_space_host"))

        let nilLocalizedMessage = DriveBrowser.describe(CustomLocalizedError(errorDescription: nil))
        #expect(nilLocalizedMessage == DriveBrowser.genericFallbackDescription)
        #expect(!nilLocalizedMessage.contains("#atproto_space_host"))

        let blankLocalizedMessage = DriveBrowser.describe(CustomLocalizedError(errorDescription: "   \n\t  "))
        #expect(blankLocalizedMessage == DriveBrowser.genericFallbackDescription)
        #expect(!blankLocalizedMessage.contains("#atproto_space_host"))

        let unknownMessage = DriveBrowser.describe(UnknownError())
        #expect(unknownMessage == DriveBrowser.genericFallbackDescription)
        #expect(!unknownMessage.contains("#atproto_space_host"))
        #expect(!unknownMessage.contains("Space request"))
    }

    @Test func uploadPickerAndFinderUpdateNoticesReflectEncryptionAndTeamDriveState() {
        let encryptedPicker = "Files are encrypted on this Mac before upload. Uploaded folders include hidden files."
        let plaintextPicker = "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading."

        #expect(DrivePanels.uploadPickerMessage(hasAccount: false, isEncrypted: false, isTeamDrive: false) == nil)
        #expect(DrivePanels.uploadPickerMessage(hasAccount: false, isEncrypted: true, isTeamDrive: true) == nil)
        #expect(DrivePanels.uploadPickerMessage(hasAccount: true, isEncrypted: false, isTeamDrive: false) == plaintextPicker)
        #expect(DrivePanels.uploadPickerMessage(hasAccount: true, isEncrypted: true, isTeamDrive: false) == encryptedPicker)
        #expect(DrivePanels.uploadPickerMessage(hasAccount: true, isEncrypted: false, isTeamDrive: true) == encryptedPicker)
        #expect(DrivePanels.uploadPickerMessage(hasAccount: true, isEncrypted: true, isTeamDrive: true) == encryptedPicker)

        #expect(DriveFinderUpdateNotice.resolve(hasAccount: false, isEncrypted: false, isTeamDrive: false) == nil)
        #expect(DriveFinderUpdateNotice.resolve(hasAccount: false, isEncrypted: true, isTeamDrive: true) == nil)
        #expect(DriveFinderUpdateNotice.resolve(hasAccount: true, isEncrypted: false, isTeamDrive: false) == .unencrypted)
        #expect(DriveFinderUpdateNotice.resolve(hasAccount: true, isEncrypted: true, isTeamDrive: false) == .encrypted)
        #expect(DriveFinderUpdateNotice.resolve(hasAccount: true, isEncrypted: false, isTeamDrive: true) == .encrypted)
        #expect(DriveFinderUpdateNotice.resolve(hasAccount: true, isEncrypted: true, isTeamDrive: true) == .encrypted)
        #expect(!DriveFinderUpdateNotice.encrypted.message.localizedCaseInsensitiveContains("server can read"))
    }

    @MainActor @Test func browsingRemoteFolderDoesNotDownloadPayloadsUntilUserOptsIntoPreviews() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root, isSample: false)

        let pdfData = NSMutableData()
        var mediaBox = CGRect(x: 0, y: 0, width: 320, height: 240)
        let consumer = try #require(CGDataConsumer(data: pdfData as CFMutableData))
        let pdfContext = try #require(CGContext(consumer: consumer, mediaBox: &mediaBox, nil))
        pdfContext.beginPDFPage(nil)
        pdfContext.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        pdfContext.fill(CGRect(x: 20, y: 20, width: 280, height: 200))
        pdfContext.endPDFPage()
        pdfContext.closePDF()
        let bytes = pdfData as Data

        let storage = OnlineOnlyThumbnailStorage()
        let pdfKey = DriveFormat.digest(bytes)
        await storage.seed(key: pdfKey, data: bytes)

        var catalog = DriveCatalog()
        let folderID = try catalog.createFolder(named: "Remote Photos", parent: nil)
        let version = DriveVersion(size: Int64(bytes.count), blocks: [pdfKey])
        let remoteFile = DriveItem(parent: folderID, name: "brochure.pdf", kind: .file, versions: [version])
        try catalog.insert(remoteFile)
        await storage.setCatalog(catalog)

        let browser = DriveBrowser(storage: storage, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: folderID, section: .files)

        // Browsing a remote folder defaults to not downloading file payloads for thumbnails.
        #expect(browser.isRemoteOnlyStorage)
        #expect(!browser.fetchRemoteThumbnails)
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(browser.visible.map(\.id) == [remoteFile.id])

        for item in browser.visible {
            let preview = try await browser.thumbnailImage(for: item)
            #expect(preview == nil)
        }
        #expect(await storage.readCount == 0)

        // Explicitly choosing to fetch previews allows bounded, cached thumbnail loading.
        browser.fetchRemoteThumbnails = true
        #expect(browser.allowsAutomaticThumbnails)
        let rendered = try await browser.thumbnailImage(for: remoteFile)
        #expect(rendered != nil)
        #expect(await storage.readCount == 1)

        // Subsequent thumbnail request hits the in-memory cache without re-downloading.
        let cached = try await browser.thumbnailImage(for: remoteFile)
        #expect(cached != nil)
        #expect(await storage.readCount == 1)

        // Locked vaults never fetch thumbnails even when remote previews are enabled.
        browser.vaultLocked = true
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(try await browser.thumbnailImage(for: remoteFile) == nil)
        #expect(await storage.readCount == 1)
        browser.vaultLocked = false

        // Opting back out stops remote thumbnail fetches again.
        browser.fetchRemoteThumbnails = false
        #expect(!browser.allowsAutomaticThumbnails)
        #expect(try await browser.thumbnailImage(for: remoteFile) == nil)
        #expect(await storage.readCount == 1)

        // Local disk storage continues to allow automatic thumbnails without remote opt-in.
        let localBrowser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        #expect(!localBrowser.isRemoteOnlyStorage)
        #expect(localBrowser.allowsAutomaticThumbnails)
    }

    @MainActor @Test func readOnlyTeamDriveBrowserSupportsVaultUnlockAndLocalLockWhilePreventingWrites() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let spaceURI = "at:space/did:plc:groupviewer00000000000001/blue.catbird.drive.team/main"
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        var seededCatalog = DriveCatalog()
        _ = try seededCatalog.createFolder(named: "Quarterly Reports", parent: nil)

        let vaultStore = InMemoryDriveVaultKeyStore()
        let cloudStorage = StubReadOnlyTeamCloudStorage(
            spaceURI: spaceURI,
            expectedRecoveryCode: recoveryCode,
            catalog: seededCatalog,
            vaultStore: vaultStore
        )
        let teamDrive = TeamDriveMetadata(
            spaceURI: spaceURI,
            groupDID: "did:plc:groupviewer00000000000001",
            groupHandle: "eng.groups.example",
            groupDisplayName: "Engineering",
            driveName: "Engineering Docs",
            roleGrants: [SpaceGroupRoleGrant(role: "viewer", read: true, write: false)],
            publicRead: false,
            unlisted: true
        )
        let browser = DriveBrowser(
            storage: cloudStorage,
            library: DriveLibrary(root: directory.root),
            queue: .inMemory(),
            readOnly: true,
            teamDrive: teamDrive,
            locksRoot: directory.root.appendingPathComponent("Locks"),
            syncStateRoot: directory.root.appendingPathComponent("SyncState"),
            vaultKeyStore: vaultStore
        )

        // Initial load detects the locked Labyrinth vault even though readOnly == true.
        await browser.load(synchronize: false)
        #expect(browser.readOnly)
        #expect(browser.vaultLocked)
        #expect(browser.isEncrypted)
        #expect(!browser.loaded)
        #expect(browser.problem == nil)

        // initializeTeamVault remains disabled for read-only members.
        browser.initializeTeamVault(recoveryCode: recoveryCode)
        #expect(browser.busy == nil)
        #expect(browser.vaultLocked)

        // unlockVault succeeds for read-only Team Drive members and loads decrypted items.
        browser.unlockVault(recoveryCode: recoveryCode)
        let deadline = ContinuousClock.now + .seconds(5)
        while (browser.busy != nil || !browser.loaded) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!browser.vaultLocked)
        #expect(browser.loaded)
        #expect(browser.problem == nil)
        #expect(browser.catalog.items.values.contains { $0.name == "Quarterly Reports" })
        #expect(!browser.canAdd)
        #expect(!browser.canMutateActiveItems)

        // Read-only Team Drive exposes the inline Labyrinth Vault lens (for metadata/verification/local lock)
        // while keeping write/sync lenses disabled.
        #expect(!browser.supportsSyncAndVaultLenses)
        #expect(browser.supportsVaultLens)
        browser.openLens(.offlineSync)
        #expect(browser.activeLens == nil)
        browser.openLens(.vault)
        #expect(browser.activeLens == .vault)
        browser.closeLens()
        #expect(browser.activeLens == nil)

        // Locking locally works for read-only Team Drive members and purges decrypted catalog state.
        let locked = await browser.lockVaultLocally()
        #expect(locked)
        #expect(browser.vaultLocked)
        #expect(!browser.loaded)
        #expect(browser.catalog.items.isEmpty)
    }

    @Test func finderApprovalStripStateCoversExtensionLoginItemsHelperAndErrors() {
        // Disabled controller never surfaces an approval banner.
        #expect(DriveFinderApprovalStripState.resolve(
            isControllerDisabled: true,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: false,
            hasAccount: true,
            needsLoginItemsApproval: true,
            needsHelperRegistration: true,
            onboardingMountAttempted: true,
            lastError: "Failure"
        ) == nil)

        // Healthy mounted domain without onboarding issues stays hidden.
        #expect(DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: true,
            hasAccount: true,
            needsLoginItemsApproval: false,
            needsHelperRegistration: true,
            onboardingMountAttempted: false,
            lastError: "Old error"
        ) == nil)

        // Both File Providers and Login Items approval needed -> combined message + both CTAs.
        let both = DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: false,
            hasAccount: true,
            needsLoginItemsApproval: true,
            needsHelperRegistration: true,
            onboardingMountAttempted: true,
            lastError: nil
        )
        #expect(both == DriveFinderApprovalStripState(
            message: "Approve ATProtoDrive in File Providers and Login Items in System Settings to finish Finder setup.",
            showExtensionsSettings: true,
            showLoginItemsSettings: true,
            showRegisterHelper: false
        ))

        // Extension approval only (e.g. local drive with no cloud account).
        let extOnly = DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: false,
            hasAccount: false,
            needsLoginItemsApproval: true,
            needsHelperRegistration: false,
            onboardingMountAttempted: false,
            lastError: nil
        )
        #expect(extOnly?.showExtensionsSettings == true)
        #expect(extOnly?.showLoginItemsSettings == false)
        #expect(extOnly?.showRegisterHelper == false)
        #expect(extOnly?.message.contains("File Providers") == true)

        // Login Items approval only.
        let loginOnly = DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: true,
            hasAccount: true,
            needsLoginItemsApproval: true,
            needsHelperRegistration: true,
            onboardingMountAttempted: true,
            lastError: nil
        )
        #expect(loginOnly?.showExtensionsSettings == false)
        #expect(loginOnly?.showLoginItemsSettings == true)
        #expect(loginOnly?.showRegisterHelper == false)
        #expect(loginOnly?.message.contains("Login Items") == true)

        // Onboarding mount error takes precedence when approvals are satisfied.
        let errorOnly = DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: false,
            isRegistered: false,
            isUserEnabled: false,
            hasAccount: true,
            needsLoginItemsApproval: false,
            needsHelperRegistration: true,
            onboardingMountAttempted: true,
            lastError: "  Could not mount domain.  "
        )
        #expect(errorOnly == DriveFinderApprovalStripState(
            message: "Could not mount domain.",
            showExtensionsSettings: false,
            showLoginItemsSettings: false,
            showRegisterHelper: true
        ))

        // Helper registration notice surfaces after onboarding attempt when helper is unregistered.
        let helperOnly = DriveFinderApprovalStripState.resolve(
            isControllerDisabled: false,
            isMounted: true,
            isRegistered: true,
            isUserEnabled: true,
            hasAccount: true,
            needsLoginItemsApproval: false,
            needsHelperRegistration: true,
            onboardingMountAttempted: true,
            lastError: "   "
        )
        #expect(helperOnly == DriveFinderApprovalStripState(
            message: "Background sync helper is not registered yet.",
            showExtensionsSettings: false,
            showLoginItemsSettings: false,
            showRegisterHelper: true
        ))
    }

    @Test("Icon-only Button and Menu controls declare VoiceOver labels across audited views")
    func iconOnlyControlsInOwnedViewsDeclareAccessibilityLabels() throws {
        // Verify detector catches unlabeled controls and accepts labeled controls.
        let unlabeledSample = """
        Button {
            action()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        """
        #expect(VoiceOverIconControlAudit.findUnlabeledIconControls(in: unlabeledSample, file: "Sample.swift").count == 1)

        let labeledSample = """
        Button {
            action()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Refresh")
        """
        #expect(VoiceOverIconControlAudit.findUnlabeledIconControls(in: labeledSample, file: "Sample.swift").isEmpty)

        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRootURL = testFileURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let appSourceRootURL = repoRootURL.appendingPathComponent("ATProtoDrive", isDirectory: true)
        let enumerator = try #require(
            FileManager.default.enumerator(
                at: appSourceRootURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
        )

        var auditedFiles: [String] = []
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            let prefix = repoRootURL.standardizedFileURL.path + "/"
            let fullPath = fileURL.standardizedFileURL.path
            if fullPath.hasPrefix(prefix) {
                auditedFiles.append(String(fullPath.dropFirst(prefix.count)))
            }
        }
        auditedFiles.sort()
        #expect(auditedFiles.count > 50, "Expected whole-app SwiftUI source scan across ATProtoDrive/**/*.swift")

        var violations: [String] = []
        for relativePath in auditedFiles {
            let fileURL = repoRootURL.appendingPathComponent(relativePath)
            try #require(
                FileManager.default.fileExists(atPath: fileURL.path),
                "Missing audited file: \(relativePath)"
            )
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            violations.append(contentsOf: VoiceOverIconControlAudit.findUnlabeledIconControls(in: content, file: relativePath))
        }

        #expect(
            violations.isEmpty,
            "Found unlabeled icon-only Button/Menu controls:\n\(violations.joined(separator: "\n"))"
        )
    }

    @MainActor
    @Test("disconnected offline DriveBrowser loads local replica read-only and blocks mutations and uncached reads")
    func disconnectedOfflineBrowserLoadsReplicaReadOnlyAndDistinguishesCachedFromCloudOnly() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let owner = "did:plc:disconnectedoffline001"
        let library = DriveLibrary(root: folder.root)
        let remote = DriveTestSpace().drive()

        var initialCatalog = DriveCatalog()
        let docsFolderID = try initialCatalog.createFolder(named: "Docs", parent: nil)
        let cachedResult = try await DriveFiles.text("cached content", named: "Cached.txt", parent: docsFolderID,
                                                     catalog: initialCatalog, storage: remote)
        let cachedID = try #require(cachedResult.selection.first)
        let cloudOnlyResult = try await DriveFiles.text("cloud content", named: "CloudOnly.txt", parent: docsFolderID,
                                                        catalog: cachedResult.catalog, storage: remote)
        let cloudOnlyID = try #require(cloudOnlyResult.selection.first)

        let replica = library.replica(for: owner)
        #expect(!library.hasOfflineReplica(for: owner))
        let synced = try await replica.sync(with: remote, owner: owner, enable: true)
        #expect(library.hasOfflineReplica(for: owner))
        #expect(!library.hasOfflineReplica(for: "did:plc:missingreplica"))

        let missingKey = try #require(synced.catalog.items[cloudOnlyID]?.current?.blocks?.first)
        let replicaHash = DriveFormat.digest(Data(owner.utf8))
        let missingBlockURL = folder.root
            .appendingPathComponent("Offline", isDirectory: true)
            .appendingPathComponent(replicaHash, isDirectory: true)
            .appendingPathComponent("Objects", isDirectory: true)
            .appendingPathComponent(missingKey)
        try FileManager.default.removeItem(at: missingBlockURL)

        let disconnected = AccountStore.DisconnectedAccount(
            id: owner,
            handle: "alice.test",
            authMode: .cab,
            reason: .missingSession
        )
        let browser = DriveBrowser(
            storage: replica,
            library: library,
            queue: .inMemory(),
            readOnly: true,
            disconnectedAccount: disconnected,
            locksRoot: folder.root.appendingPathComponent("locks"),
            syncStateRoot: folder.root.appendingPathComponent("sync-state")
        )
        await browser.load(synchronize: false)

        #expect(browser.isDisconnectedOfflineMode)
        #expect(browser.readOnly)
        #expect(browser.hasLocalContent)
        #expect(browser.catalog.items.count == 3)

        let cachedItem = try #require(browser.catalog.items[cachedID])
        let cloudOnlyItem = try #require(browser.catalog.items[cloudOnlyID])
        let docsFolder = try #require(browser.catalog.items[docsFolderID])

        #expect(browser.disconnectedOfflineAvailability(for: cachedItem) == .cached)
        #expect(browser.disconnectedOfflineAvailability(for: cloudOnlyItem) == .cloudOnly)
        #expect(browser.disconnectedOfflineAvailability(for: docsFolder) == .partiallyCached)
        #expect(browser.isItemLocallyAvailable(cachedItem))
        #expect(!browser.isItemLocallyAvailable(cloudOnlyItem))
        #expect(!browser.selectionContainsUncachedItems([cachedID]))
        #expect(browser.selectionContainsUncachedItems([cloudOnlyID]))
        #expect(browser.selectionContainsUncachedItems([docsFolderID]))

        // Mutations remain blocked while disconnected.
        browser.createFolder(named: "ShouldNotCreate")
        #expect(browser.catalog.items.count == 3)

        // Quick Look on an uncached file records a clear offline error rather than failing silently.
        let opened = browser.quickLookPopOut(cloudOnlyItem)
        #expect(!opened)
        #expect(browser.workspaceProblem != nil)

        // Workspace navigation preserves the disconnected account source and folder path.
        let session = BrowserSession(selectedSource: .account(did: owner, destination: .drive))
        DriveWorkspace.applyWorkspaceNavigate(docsFolderID, section: .files, selecting: cachedID, model: browser, session: session)
        #expect(session.selectedSource == .account(did: owner, destination: .drive))
        #expect(session.path?.driveFolder == docsFolderID)
        #expect(session.path?.driveSelection == cachedID)
    }
}

private enum VoiceOverIconControlAudit {
    static func findUnlabeledIconControls(in source: String, file: String) -> [String] {
        var violations: [String] = []
        let nsSource = source as NSString
        let fullRange = NSRange(location: 0, length: nsSource.length)

        // 1. Check `} label: { ... }` blocks on Button / Menu
        if let labelRegex = try? NSRegularExpression(pattern: #"\}\s*label:\s*\{"#) {
            for match in labelRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let body = String(source[openBrace...closeBrace])
                guard body.contains("Image(systemName:"),
                      !containsTextOrLabel(body) else {
                    continue
                }
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !body.contains(".accessibilityLabel(") && !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): icon-only label block missing .accessibilityLabel")
                }
            }
        }

        // 2. Check single-closure `Button(action: ...) { ... }`
        if let actionButtonRegex = try? NSRegularExpression(pattern: #"\bButton\s*\([^)]*action\s*:[^)]*\)\s*\{"#) {
            for match in actionButtonRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let body = String(source[openBrace...closeBrace])
                guard body.contains("Image(systemName:"),
                      !containsTextOrLabel(body) else {
                    continue
                }
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !body.contains(".accessibilityLabel(") && !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): icon-only Button(action:) missing .accessibilityLabel")
                }
            }
        }

        // 3. Check `Menu("…") { ... }`
        if let ellipsisMenuRegex = try? NSRegularExpression(pattern: #"\bMenu\s*\(\s*"…"\s*\)\s*\{"#) {
            for match in ellipsisMenuRegex.matches(in: source, range: fullRange) {
                guard let matchRange = Range(match.range, in: source),
                      let openBrace = source[matchRange].lastIndex(of: "{") else {
                    continue
                }
                let closeBrace = matchingBraceIndex(in: source, from: openBrace)
                let modifiers = trailingModifierBlock(in: source, after: closeBrace)
                if !modifiers.contains(".accessibilityLabel(") {
                    let line = lineNumber(of: openBrace, in: source)
                    violations.append("\(file):\(line): Menu(\"…\") missing .accessibilityLabel")
                }
            }
        }

        return violations
    }

    private static func containsTextOrLabel(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"\b(Text|Label)\s*\("#) else {
            return false
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func matchingBraceIndex(in text: String, from openBrace: String.Index) -> String.Index {
        var depth = 0
        var inString = false
        var escaped = false
        var index = openBrace

        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "/" {
                    let next = text.index(after: index)
                    if next < text.endIndex && text[next] == "/" {
                        if let nl = text[next...].firstIndex(of: "\n") {
                            index = nl
                        } else {
                            return text.index(before: text.endIndex)
                        }
                    }
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return index
                    }
                }
            }
            index = text.index(after: index)
        }
        return text.index(before: text.endIndex)
    }

    private static func trailingModifierBlock(in text: String, after closeBrace: String.Index) -> String {
        let start = text.index(after: closeBrace)
        guard start < text.endIndex else { return "" }
        let rest = text[start...]
        let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
        var collected: [Substring] = []

        for line in lines.prefix(24) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") {
                continue
            }
            if trimmed.hasPrefix(".") {
                collected.append(line)
            } else if !collected.isEmpty
                && !trimmed.hasPrefix("}")
                && !trimmed.hasPrefix("Button")
                && !trimmed.hasPrefix("Menu")
                && !trimmed.hasPrefix("Text")
                && !trimmed.hasPrefix("HStack")
                && !trimmed.hasPrefix("VStack")
                && !trimmed.hasPrefix("if ")
                && !trimmed.hasPrefix("Spacer") {
                collected.append(line)
            } else if collected.isEmpty && trimmed.hasPrefix(").") {
                collected.append(line)
            } else {
                break
            }
        }
        return collected.joined(separator: "\n")
    }

    private static func lineNumber(of index: String.Index, in text: String) -> Int {
        text[..<index].reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
    }
}

private final class ProbeReadableStorage: DriveReadable, @unchecked Sendable {
    private let underlying: any DriveReadable

    init(_ underlying: any DriveReadable) {
        self.underlying = underlying
    }

    func blocks(of version: DriveVersion) async throws -> [String] {
        try await underlying.blocks(of: version)
    }

    func get(_ block: DriveBlock) async throws -> Data {
        try await underlying.get(block)
    }
}

private actor OnlineOnlyThumbnailStorage: DriveStorage {
    private var blocksByKey: [String: Data] = [:]
    private var storedCatalog = DriveCatalog()
    private(set) var readCount = 0

    func seed(key: String, data: Data) {
        blocksByKey[key] = data
    }

    func setCatalog(_ catalog: DriveCatalog) {
        storedCatalog = catalog
    }

    func get(_ block: DriveBlock) async throws -> Data {
        try Task.checkCancellation()
        readCount += 1
        guard let data = blocksByKey[block.key] else { throw DriveError.invalidBlock }
        return data
    }

    func load() async throws -> DriveCatalog { storedCatalog }

    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        catalog
    }
}

private actor StubReadOnlyTeamCloudStorage: DriveCloudStorage {
    nonisolated let spaceURI: String
    private let expectedRecoveryCode: String
    private let seededCatalog: DriveCatalog
    private let vaultStore: any DriveVaultKeyStore
    private var unlocked = false

    init(spaceURI: String, expectedRecoveryCode: String, catalog: DriveCatalog, vaultStore: any DriveVaultKeyStore) {
        self.spaceURI = spaceURI
        self.expectedRecoveryCode = expectedRecoveryCode
        self.seededCatalog = catalog
        self.vaultStore = vaultStore
        try? vaultStore.setVaultState(.encrypted, for: spaceURI)
    }

    func isEncrypted() async throws -> Bool { true }

    func unlock(with recoveryCode: String) async throws {
        guard recoveryCode == expectedRecoveryCode else { throw DriveError.invalidCode }
        try vaultStore.setRecoveryCode(recoveryCode, for: spaceURI)
        try vaultStore.setVaultState(.encrypted, for: spaceURI)
        unlocked = true
    }

    func lockLocally() async throws {
        unlocked = false
        try vaultStore.removeRecoveryCode(for: spaceURI)
        try vaultStore.setVaultState(.encrypted, for: spaceURI)
    }

    nonisolated func invalidateUnlockedCache() {}

    func storedRecoveryCode() async throws -> String? {
        try vaultStore.recoveryCode(for: spaceURI)
    }

    func latestRevision() async throws -> Int { seededCatalog.revision }

    func load() async throws -> DriveCatalog {
        try vaultStore.requireNotLocked(for: spaceURI)
        guard unlocked else { throw DriveError.vaultLocked }
        return seededCatalog
    }

    func get(_ block: DriveBlock) async throws -> Data {
        throw DriveError.invalidBlock
    }

    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        throw DriveError.readOnly
    }
}

private final class ControlledDragClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration = .zero

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Waiter {
        let id: UUID
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let start: Date
    private let lock = NSLock()
    private var current = Instant()
    private var waiters: [Waiter] = []
    private var cancelledIDs: Set<UUID> = []

    init(start: Date = Date(timeIntervalSince1970: 1_798_000_000)) {
        self.start = start
    }

    var now: Instant {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    var minimumResolution: Duration { .zero }

    var date: Date {
        start.addingTimeInterval(now.offset / .seconds(1))
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                if cancelledIDs.remove(waiterID) != nil || Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if current >= deadline {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: waiterID, deadline: deadline, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, any Error>? = {
                lock.lock()
                defer { lock.unlock() }
                if let index = waiters.firstIndex(where: { $0.id == waiterID }) {
                    return waiters.remove(at: index).continuation
                }
                cancelledIDs.insert(waiterID)
                return nil
            }()
            cancelled?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let ready: [CheckedContinuation<Void, any Error>] = {
            lock.lock()
            defer { lock.unlock() }
            current = current.advanced(by: duration)
            var due: [CheckedContinuation<Void, any Error>] = []
            waiters.removeAll { waiter in
                if waiter.deadline <= current {
                    due.append(waiter.continuation)
                    return true
                }
                return false
            }
            return due
        }()
        for continuation in ready {
            continuation.resume()
        }
    }
}
