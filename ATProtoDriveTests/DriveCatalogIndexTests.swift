import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Drive catalog index and off-main query")
struct DriveCatalogIndexTests {
    private func version(_ text: String, date: Date = Date()) -> DriveVersion {
        let data = Data(text.utf8)
        return DriveVersion(date: date, size: Int64(data.count), blocks: data.isEmpty ? [] : [DriveFormat.digest(data)])
    }

    private func referenceResults(for query: DriveQuery, in catalog: DriveCatalog) -> [DriveItem] {
        let text = query.term
        let scope = query.scopedFolder
        let items = catalog.items.values.filter { item in
            if !text.isEmpty && !item.name.localizedStandardContains(text) { return false }
            switch query.section {
            case .trash:
                guard item.trashedAt != nil,
                      !catalog.ancestors(of: item).contains(where: { $0.trashedAt != nil }) else { return false }
            case .files, .recent, .starred:
                if query.section == .files && text.isEmpty && item.parent != query.folder { return false }
                if query.section == .starred && !item.starred { return false }
                if query.section == .recent && item.isFolder { return false }
                if item.trashedAt != nil { return false }
                let ancestors = catalog.ancestors(of: item)
                if let scope, !ancestors.contains(where: { $0.id == scope }) { return false }
                if ancestors.contains(where: { $0.trashedAt != nil }) { return false }
            }
            return query.criterion.matches(item) && query.filter.matches(item)
        }
        let comparator = DriveOrder(field: query.sort, order: query.ascending ? .forward : .reverse)
        return items.sorted { a, b in
            if query.section == .files && a.isFolder != b.isFolder { return a.isFolder }
            let order = comparator.compare(a, b)
            if order != .orderedSame { return order == .orderedAscending }
            let names = a.name.localizedStandardCompare(b.name)
            return names == .orderedSame ? a.id.uuidString < b.id.uuidString : names == .orderedAscending
        }
    }

    private func makeFixtureCatalog() throws -> (
        catalog: DriveCatalog,
        projects: UUID,
        specs: UUID,
        nested: UUID,
        media: UUID,
        trashedFolder: UUID,
        trashedSubfolder: UUID
    ) {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        var catalog = DriveCatalog()
        let projects = try catalog.createFolder(named: "Projects", parent: nil)
        let specs = try catalog.createFolder(named: "Specs", parent: projects)
        let nested = try catalog.createFolder(named: "Nested", parent: specs)
        let media = try catalog.createFolder(named: "Media", parent: nil)
        let trashedFolder = try catalog.createFolder(named: "Retired", parent: nil)
        let trashedSubfolder = try catalog.createFolder(named: "OldSpecs", parent: trashedFolder)

        var rootDoc = DriveItem(parent: nil, name: "Roadmap.md", kind: .file, date: baseDate, versions: [version("v1", date: baseDate), version("v2", date: baseDate.addingTimeInterval(60))])
        rootDoc.starred = true

        let specDoc = DriveItem(parent: specs, name: "Spec.txt", kind: .file, date: baseDate.addingTimeInterval(120), versions: [version("spec", date: baseDate.addingTimeInterval(120))])
        var nestedPhoto = DriveItem(parent: nested, name: "Diagram.png", kind: .file, date: baseDate.addingTimeInterval(180), versions: [version("pngdata", date: baseDate.addingTimeInterval(180))])
        nestedPhoto.starred = true

        let clip = DriveItem(parent: media, name: "Demo.mp4", kind: .file, date: baseDate.addingTimeInterval(240), versions: [version("video", date: baseDate.addingTimeInterval(240))])
        let archive = DriveItem(parent: projects, name: "Snapshot.atdlock", kind: .file, date: baseDate.addingTimeInterval(300), versions: [version("backup", date: baseDate.addingTimeInterval(300))])
        let unknown = DriveItem(parent: nil, name: "Blob.customext", kind: .file, date: baseDate.addingTimeInterval(360), versions: [version("raw", date: baseDate.addingTimeInterval(360))])
        let noExt = DriveItem(parent: projects, name: "README", kind: .file, date: baseDate.addingTimeInterval(420), versions: [version("readme", date: baseDate.addingTimeInterval(420))])

        let trashedDirect = DriveItem(parent: projects, name: "Spec-old.txt", kind: .file, date: baseDate.addingTimeInterval(480), versions: [version("old", date: baseDate.addingTimeInterval(480))])
        let trashedInherited = DriveItem(parent: trashedSubfolder, name: "Spec-archived.txt", kind: .file, date: baseDate.addingTimeInterval(540), versions: [version("archived", date: baseDate.addingTimeInterval(540))])
        let trashedDouble = DriveItem(parent: trashedFolder, name: "Double.png", kind: .file, date: baseDate.addingTimeInterval(600), versions: [version("double", date: baseDate.addingTimeInterval(600))])

        for item in [rootDoc, specDoc, nestedPhoto, clip, archive, unknown, noExt, trashedDirect, trashedInherited, trashedDouble] {
            try catalog.insert(item)
        }
        try catalog.star([specs], value: true)
        try catalog.trash([trashedDirect.id, trashedDouble.id])
        try catalog.trash([trashedFolder])
        try catalog.validate()

        return (catalog, projects, specs, nested, media, trashedFolder, trashedSubfolder)
    }

    @Test func catalogIndexMatchesCatalogAncestorsTrashedCountsAndExtensions() throws {
        let fixture = try makeFixtureCatalog()
        let catalog = fixture.catalog
        let index = DriveCatalogIndex(catalog: catalog)

        #expect(index.revision == catalog.revision)

        for item in catalog.items.values {
            #expect(index.ancestors(of: item) == catalog.ancestors(of: item))
            #expect(index.isTrashed(item) == catalog.isTrashed(item))
            #expect(index.contentType(for: item) == item.contentType)
            #expect(index.typeLabel(for: item) == item.typeLabel)

            let expectedParentPath = catalog.ancestors(of: item).map(\.name).joined(separator: "  ›  ")
            #expect(index.parentLocationPath(for: item) == expectedParentPath)
            #expect(index.locationPath(for: item, root: "My Drive") == (expectedParentPath.isEmpty ? "My Drive" : expectedParentPath))

            let expectedCompact = catalog.ancestors(of: item).map(\.name).joined(separator: " › ")
            #expect(index.parentLocationPath(for: item, compact: true) == expectedCompact)

            for filter in DriveFilter.allCases {
                #expect(index.matches(filter, item: item) == filter.matches(item))
            }

            if item.isFolder {
                let directChildren = catalog.items.values.filter { $0.parent == item.id && $0.trashedAt == nil }
                let expectedFiles = directChildren.filter { !$0.isFolder }.count
                let expectedFolders = directChildren.filter(\.isFolder).count
                let counts = index.counts(in: item.id)
                #expect(counts.files == expectedFiles)
                #expect(counts.folders == expectedFolders)
                #expect(counts.total == directChildren.count)
                #expect(Set(index.children(of: item.id).map(\.id)) == Set(directChildren.map(\.id)))
            }
        }
    }

    @Test func indexedQueryMatchesReferenceAcrossSectionsFiltersSortsAndScopedSearch() throws {
        let fixture = try makeFixtureCatalog()
        let catalog = fixture.catalog
        let index = DriveCatalogIndex(catalog: catalog)

        let queries: [DriveQuery] = [
            DriveQuery(folder: nil, section: .files),
            DriveQuery(folder: fixture.projects, section: .files),
            DriveQuery(folder: fixture.specs, section: .files),
            DriveQuery(folder: fixture.trashedFolder, section: .files),
            DriveQuery(folder: nil, section: .recent, sort: .date, ascending: false),
            DriveQuery(folder: nil, section: .starred, sort: .name, ascending: true),
            DriveQuery(folder: nil, section: .trash, sort: .date, ascending: false),
            DriveQuery(folder: nil, section: .files, search: "Spec"),
            DriveQuery(folder: fixture.projects, section: .files, search: "Spec", searchInFolder: true),
            DriveQuery(folder: fixture.specs, section: .files, search: "Diagram", searchInFolder: true),
            DriveQuery(folder: fixture.media, section: .files, search: "Spec", searchInFolder: true),
            DriveQuery(folder: fixture.trashedFolder, section: .files, search: "Spec", searchInFolder: true),
            DriveQuery(folder: nil, section: .trash, search: "Spec"),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .documents, sort: .kind, ascending: true),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .all, sort: .kind, ascending: false),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .images, sort: .size, ascending: false),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .media, sort: .name, ascending: true),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .archives, sort: .name, ascending: true),
            DriveQuery(folder: nil, section: .files, search: ".", filter: .folders, sort: .name, ascending: true),
            DriveQuery(folder: nil, section: .files, search: "a", criterion: .starred, sort: .kind, ascending: true),
            DriveQuery(folder: nil, section: .files, search: "a", criterion: .versions, sort: .date, ascending: false),
        ]

        for query in queries {
            let expected = referenceResults(for: query, in: catalog)
            let actual = query.results(in: catalog, index: index)
            #expect(actual == expected, "Mismatch for query \(query)")
        }
    }

    @Test func driveUsageMeasurePrecomputesParentPathsUsingCatalogIndex() async throws {
        let fixture = try makeFixtureCatalog()
        let catalog = fixture.catalog
        let index = DriveCatalogIndex(catalog: catalog)
        let usage = try await DriveUsage.measure(catalog, index: index)

        for category in DriveUsageCategory.allCases {
            for entry in usage.entries(for: category) {
                let expectedParents = catalog.ancestors(of: entry.item).map(\.name).joined(separator: "  ›  ")
                #expect(entry.parentPath == expectedParents)
                #expect(entry.displayFolderPath(root: "On My Mac") == (expectedParents.isEmpty ? "On My Mac" : expectedParents))
            }
        }
    }

    @Test func moveTreeBuildWithIndexMatchesUnindexedBuild() throws {
        let fixture = try makeFixtureCatalog()
        let catalog = fixture.catalog
        let index = DriveCatalogIndex(catalog: catalog)

        let unindexed = DriveMoveTreeBuild.build(in: catalog, selection: [fixture.specs], rootName: "On My Mac")
        let indexed = DriveMoveTreeBuild.build(in: catalog, index: index, selection: [fixture.specs], rootName: "On My Mac")

        #expect(indexed.conflictingName == unindexed.conflictingName)
        #expect(indexed.selectableCount == unindexed.selectableCount)
        #expect(indexed.root == unindexed.root)
    }

    @MainActor @Test func browserDebouncesAndCancelsRapidSearchWithoutDroppingApplySelection() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root.appendingPathComponent("Drive"), isSample: true)
        try await DriveSample.seed(library.disk)

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        browser.searchDebounce = .milliseconds(35)
        await browser.load()

        // Rapid typing cancels superseded queries; only the final query commits.
        browser.searchText = "Design"
        #expect(browser.isSearching)
        #expect(browser.query.search.isEmpty)
        #expect(browser.selectFirstSearchResult() == nil)

        browser.searchText = "Project brief"
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while browser.isSearching && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(browser.query.search == "Project brief")
        #expect(browser.visible.map(\.name) == ["Project brief.txt"])
        let firstID = try #require(browser.selectFirstSearchResult())
        #expect(browser.selection == [firstID])

        // Clearing search returns to single-folder browsing immediately.
        browser.clearSearch()
        #expect(!browser.isSearching)
        #expect(browser.searchText.isEmpty)
        #expect(browser.query.search.isEmpty)
        #expect(browser.visible.contains { $0.name == "Design" })

        // Starting a debounced search and installing a catalog update via apply(_:reveal:)
        // must not allow a stale pre-update search task to overwrite the newer catalog or selection.
        browser.searchText = "Nonexistent"
        #expect(browser.isSearching)
        var draft = browser.catalog
        let added = DriveItem(parent: nil, name: "Added.txt", kind: .file, versions: [version("ok")])
        try draft.insert(added)
        browser.apply(DriveChange(draft, [added.id]))
        #expect(browser.catalog.items[added.id] != nil)

        while browser.isSearching && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(browser.query.search == "Nonexistent")
        #expect(browser.visible.isEmpty)

        browser.clearSearch()
        browser.apply(DriveChange(draft, [added.id]))
        #expect(browser.selection == [added.id])
    }

    @MainActor @Test func browserPreservesPendingSearchAcrossSortFilterScopeAndClearsOnNavigate() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root.appendingPathComponent("Drive"), isSample: true)

        var catalog = DriveCatalog()
        let work = try catalog.createFolder(named: "Work", parent: nil)
        let alpha = DriveItem(parent: work, name: "Project brief alpha.txt", kind: .file, versions: [version("alpha")])
        let beta = DriveItem(parent: work, name: "Project brief beta.png", kind: .file, versions: [version("beta")])
        let gamma = DriveItem(parent: nil, name: "Project brief gamma.txt", kind: .file, versions: [version("gamma")])
        let notes = DriveItem(parent: nil, name: "Notes.txt", kind: .file, versions: [version("notes")])
        for item in [alpha, beta, gamma, notes] {
            try catalog.insert(item)
        }

        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        browser.searchDebounce = .milliseconds(40)
        await browser.load()
        browser.apply(DriveChange(catalog, []))

        let clock = ContinuousClock()
        @MainActor func waitForSearch() async throws {
            let deadline = clock.now.advanced(by: .seconds(5))
            while browser.isSearching && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!browser.isSearching)
        }

        // Changing sort direction during the debounce interval reschedules the pending search.
        browser.searchText = "Project brief"
        #expect(browser.isSearching)
        #expect(browser.query.search.isEmpty)
        browser.query.ascending.toggle()
        #expect(browser.isSearching)
        #expect(browser.searchText == "Project brief")
        try await waitForSearch()
        #expect(browser.query.search == "Project brief")
        #expect(!browser.query.ascending)
        #expect(browser.visible.map(\.name) == [
            "Project brief gamma.txt",
            "Project brief beta.png",
            "Project brief alpha.txt",
        ])

        // Changing type filter during the debounce interval reschedules the pending search.
        browser.clearSearch()
        browser.query.ascending = true
        browser.searchText = "Project brief"
        #expect(browser.isSearching)
        browser.query.filter = .documents
        #expect(browser.isSearching)
        #expect(browser.searchText == "Project brief")
        try await waitForSearch()
        #expect(browser.query.search == "Project brief")
        #expect(browser.query.filter == .documents)
        #expect(browser.visible.map(\.name) == [
            "Project brief alpha.txt",
            "Project brief gamma.txt",
        ])

        // Changing search scope during the debounce interval reschedules the pending search.
        browser.navigate(to: work, section: .files)
        browser.searchText = "Project brief"
        #expect(browser.isSearching)
        browser.query.searchInFolder = true
        #expect(browser.isSearching)
        #expect(browser.searchText == "Project brief")
        try await waitForSearch()
        #expect(browser.query.search == "Project brief")
        #expect(browser.query.searchInFolder)
        #expect(browser.visible.map(\.name) == [
            "Project brief alpha.txt",
            "Project brief beta.png",
        ])

        // Navigating away during the debounce interval cancels and explicitly clears pending search text.
        browser.clearSearch()
        browser.searchText = "Project brief"
        #expect(browser.isSearching)
        browser.navigate(to: nil, section: .files)
        #expect(!browser.isSearching)
        #expect(browser.searchText.isEmpty)
        #expect(browser.query.search.isEmpty)
        #expect(browser.visible.map(\.name) == ["Work", "Notes.txt", "Project brief gamma.txt"])
    }

    @Test func catalogIndexComputesSubtreeCountsTotalActiveBytesAndHandlesFolderCyclesSafely() throws {
        let fixture = try makeFixtureCatalog()
        let index = DriveCatalogIndex(catalog: fixture.catalog)

        #expect(!index.hasMalformedHierarchy)
        let projectsSubtree = index.subtreeCounts(of: fixture.projects)
        // Projects contains: Specs (folder) -> Nested (folder) -> Diagram.png, Spec.txt, Snapshot.atdlock, README
        #expect(projectsSubtree.folders == 2)
        #expect(projectsSubtree.files == 4)
        #expect(projectsSubtree.total == 6)

        let expectedActiveBytes = index.activeFiles.reduce(Int64(0)) { $0 + ($1.current?.size ?? 0) }
        #expect(index.totalActiveBytes == expectedActiveBytes)
        #expect(index.totalActiveBytes > 0)

        // Malformed cyclic catalog: A <-> B where A is trashed and B contains a child file.
        let idA = UUID()
        let idB = UUID()
        var folderA = DriveItem(id: idA, parent: idB, name: "CycleA", kind: .folder)
        folderA.trashedAt = Date()
        let folderB = DriveItem(id: idB, parent: idA, name: "CycleB", kind: .folder)
        let childInB = DriveItem(parent: idB, name: "Leaked.txt", kind: .file, versions: [version("secret")])

        let malformed = DriveCatalog(
            revision: 1,
            items: [
                idA: folderA,
                idB: folderB,
                childInB.id: childInB,
            ]
        )

        let cyclicIndex = DriveCatalogIndex(catalog: malformed)
        #expect(cyclicIndex.hasMalformedHierarchy)
        #expect(cyclicIndex.isTrashed(folderA))
        #expect(cyclicIndex.isTrashed(folderB))
        #expect(cyclicIndex.isTrashed(childInB))
        #expect(cyclicIndex.activeItems.isEmpty)
        #expect(cyclicIndex.activeFiles.isEmpty)
        #expect(cyclicIndex.topLevelTrashed.contains { $0.id == idA })
    }
}
