import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Unified Drive Search, Date Filters, and Space URI Router")
struct DriveSearchAndSpaceRouterTests {
    private let fixedCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        return calendar
    }()

    private func makeDate(year: Int, month: Int, day: Int, hour: Int = 12) -> Date {
        let components = DateComponents(
            calendar: fixedCalendar,
            timeZone: fixedCalendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour
        )
        return fixedCalendar.date(from: components) ?? Date(timeIntervalSince1970: 0)
    }

    private func makeVersion(_ text: String, date: Date) -> (version: DriveVersion, data: Data, key: String) {
        let data = Data(text.utf8)
        let key = DriveFormat.digest(data)
        let version = DriveVersion(date: date, size: Int64(data.count), blocks: data.isEmpty ? [] : [key])
        return (version, data, key)
    }

    // MARK: - Search Scope & Date Range

    @Test("DriveSearchScope maintains backward compatibility with searchInFolder")
    func searchScopeCompatibility() {
        var query = DriveQuery()
        #expect(query.searchScope == .thisWorkspace)
        #expect(query.searchInFolder == false)

        query.searchInFolder = true
        #expect(query.searchScope == .thisFolder)
        #expect(query.searchInFolder == true)

        query.searchScope = .allWorkspaces
        #expect(query.searchInFolder == false)

        let legacyInit = DriveQuery(search: "spec", searchInFolder: true)
        #expect(legacyInit.searchScope == .thisFolder)
        #expect(legacyInit.searchInFolder == true)
    }

    @Test("DriveDateRange filters items by Today, Last 7 days, Last 30 days, and This year")
    func dateRangeFiltering() throws {
        let now = makeDate(year: 2026, month: 6, day: 15, hour: 15)
        let todayDate = makeDate(year: 2026, month: 6, day: 15, hour: 9)
        let fiveDaysAgo = makeDate(year: 2026, month: 6, day: 10)
        let twentyDaysAgo = makeDate(year: 2026, month: 5, day: 26)
        let earlierThisYear = makeDate(year: 2026, month: 1, day: 10)
        let lastYear = makeDate(year: 2025, month: 11, day: 20)

        var catalog = DriveCatalog()
        let fToday = DriveItem(parent: nil, name: "Today.md", kind: .file, date: todayDate, versions: [makeVersion("a", date: todayDate).version])
        let f5d = DriveItem(parent: nil, name: "FiveDays.md", kind: .file, date: fiveDaysAgo, versions: [makeVersion("b", date: fiveDaysAgo).version])
        let f20d = DriveItem(parent: nil, name: "TwentyDays.md", kind: .file, date: twentyDaysAgo, versions: [makeVersion("c", date: twentyDaysAgo).version])
        let fJan = DriveItem(parent: nil, name: "January.md", kind: .file, date: earlierThisYear, versions: [makeVersion("d", date: earlierThisYear).version])
        let fLastYear = DriveItem(parent: nil, name: "Archive.md", kind: .file, date: lastYear, versions: [makeVersion("e", date: lastYear).version])

        for item in [fToday, f5d, f20d, fJan, fLastYear] {
            try catalog.insert(item)
        }
        let index = DriveCatalogIndex(catalog: catalog)

        func names(for range: DriveDateRange) -> Set<String> {
            let query = DriveQuery(dateRange: range)
            return Set(query.results(in: catalog, index: index, now: now, calendar: fixedCalendar).map(\.name))
        }

        #expect(names(for: .anyTime) == ["Today.md", "FiveDays.md", "TwentyDays.md", "January.md", "Archive.md"])
        #expect(names(for: .today) == ["Today.md"])
        #expect(names(for: .last7Days) == ["Today.md", "FiveDays.md"])
        #expect(names(for: .last30Days) == ["Today.md", "FiveDays.md", "TwentyDays.md"])
        #expect(names(for: .thisYear) == ["Today.md", "FiveDays.md", "TwentyDays.md", "January.md"])

        var query = DriveQuery()
        #expect(query.hasFilters == false)
        query.dateRange = .last7Days
        #expect(query.hasFilters == true)
    }

    // MARK: - Cross-Workspace Index & Locked Vault Exclusion

    @Test("DriveWorkspaceSearchIndex aggregates unlocked workspaces with provenance and excludes locked vaults")
    @MainActor
    func crossWorkspaceIndexAndVaultLocking() throws {
        let now = makeDate(year: 2026, month: 6, day: 15)
        let index = DriveWorkspaceSearchIndex()

        // Workspace 1: On My Mac
        var localCatalog = DriveCatalog()
        let reportsFolder = try localCatalog.createFolder(named: "Reports", parent: nil)
        let localDoc = DriveItem(
            parent: reportsFolder,
            name: "Q3 Budget Forecast.md",
            kind: .file,
            date: now,
            versions: [makeVersion("forecast", date: now).version]
        )
        try localCatalog.insert(localDoc)
        let localWorkspace = DriveSearchWorkspace.local(rootPath: "/tmp/local")
        index.register(
            workspace: localWorkspace,
            catalog: localCatalog,
            index: DriveCatalogIndex(catalog: localCatalog),
            localReader: nil
        )

        // Workspace 2: Unlocked Team Drive
        var teamCatalog = DriveCatalog()
        let teamDoc = DriveItem(
            parent: nil,
            name: "Budget Review Notes.txt",
            kind: .file,
            date: now.addingTimeInterval(-60),
            versions: [makeVersion("team notes", date: now).version]
        )
        try teamCatalog.insert(teamDoc)
        let teamSpaceURI = "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/blue.catbird.drive.team/design-ops"
        let teamWorkspace = DriveSearchWorkspace.teamDrive(
            accountDID: "did:plc:4hqjfn7m6n5hno3doamuhgef",
            spaceURI: teamSpaceURI,
            title: "Design Ops",
            handle: "alice.bsky.social"
        )
        index.register(
            workspace: teamWorkspace,
            catalog: teamCatalog,
            index: DriveCatalogIndex(catalog: teamCatalog),
            localReader: nil
        )

        // Initial search matches both workspaces
        let initial = index.searchNames(query: "Budget", limit: 10)
        #expect(initial.omittedLockedCount == 0)
        #expect(initial.results.count == 2)

        let localMatch = try #require(initial.results.first(where: { $0.workspace.id == localWorkspace.id }))
        #expect(localMatch.provenanceSubtitle == "On My Mac · Reports")
        #expect(localMatch.targetPath.driveFolder == reportsFolder)
        #expect(localMatch.targetPath.driveSelection == localDoc.id)

        let teamMatch = try #require(initial.results.first(where: { $0.workspace.id == teamWorkspace.id }))
        #expect(teamMatch.provenanceSubtitle == "Team Drive · Design Ops")
        #expect(teamMatch.targetPath.driveTeamSpaceURI == teamSpaceURI)
        #expect(teamMatch.targetPath.driveSelection == teamDoc.id)

        // Locking the Team Drive vault immediately evicts its entries and increments omittedLockedCount
        index.markLocked(workspaceID: teamWorkspace.id, title: teamWorkspace.title)
        let afterLock = index.searchNames(query: "Budget", limit: 10)
        #expect(afterLock.omittedLockedCount == 1)
        #expect(afterLock.results.count == 1)
        #expect(afterLock.results.first?.workspace.id == localWorkspace.id)

        // Re-registering after unlock restores entries and clears the locked counter
        index.register(
            workspace: teamWorkspace,
            catalog: teamCatalog,
            index: DriveCatalogIndex(catalog: teamCatalog),
            localReader: nil
        )
        let afterUnlock = index.searchNames(query: "Budget", limit: 10)
        #expect(afterUnlock.omittedLockedCount == 0)
        #expect(afterUnlock.results.count == 2)
    }

    @Test("DriveWorkspaceSearchIndex matches bounded local plain-text content without reading oversized or binary files")
    @MainActor
    func boundedLocalTextContentSearch() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveSearchContentTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let disk = DiskDriveStorage(root: tempRoot)
        let now = makeDate(year: 2026, month: 6, day: 15)

        let notePayload = makeVersion("Quarterly launch checklist for Aurora protocol.", date: now)
        try disk.put(notePayload.data, key: notePayload.key)

        let oversizedText = String(repeating: "Aurora ", count: 90_000) // > 512 KB
        let oversizedPayload = makeVersion(oversizedText, date: now)
        try disk.put(oversizedPayload.data, key: oversizedPayload.key)

        let binaryPayload = makeVersion("Aurora inside png bytes", date: now)
        try disk.put(binaryPayload.data, key: binaryPayload.key)

        var catalog = DriveCatalog()
        let noteItem = DriveItem(parent: nil, name: "Launch.md", kind: .file, date: now, versions: [notePayload.version])
        let bigItem = DriveItem(parent: nil, name: "Huge.txt", kind: .file, date: now, versions: [oversizedPayload.version])
        let imageItem = DriveItem(parent: nil, name: "Banner.png", kind: .file, date: now, versions: [binaryPayload.version])
        try catalog.insert(noteItem)
        try catalog.insert(bigItem)
        try catalog.insert(imageItem)

        let searchIndex = DriveWorkspaceSearchIndex()
        searchIndex.register(
            workspace: .local(rootPath: tempRoot.path),
            catalog: catalog,
            index: DriveCatalogIndex(catalog: catalog),
            localReader: disk
        )

        #expect(DriveLocalTextContentMatcher.isEligible(noteItem) == true)
        #expect(DriveLocalTextContentMatcher.isEligible(bigItem) == false)
        #expect(DriveLocalTextContentMatcher.isEligible(imageItem) == false)

        let nameMatches = searchIndex.searchNames(query: "Aurora", limit: 10)
        #expect(nameMatches.results.isEmpty)

        let contentMatches = await searchIndex.searchLocalContentResults(query: "Aurora", limit: 10)
        #expect(contentMatches.count == 1)
        #expect(contentMatches.first?.item.id == noteItem.id)
        #expect(contentMatches.first?.matchedByContent == true)
    }

    // MARK: - OmniPalette Integration

    @Test("OmniPaletteModel surfaces Drive file matches synchronously and navigates rows with keyboard")
    @MainActor
    func omniPaletteDriveFileSearchAndNavigation() throws {
        let now = makeDate(year: 2026, month: 6, day: 15)
        var catalog = DriveCatalog()
        let doc = DriveItem(
            parent: nil,
            name: "Roadmap-2026.md",
            kind: .file,
            date: now,
            versions: [makeVersion("roadmap", date: now).version]
        )
        try catalog.insert(doc)

        let searchIndex = DriveWorkspaceSearchIndex()
        searchIndex.register(
            workspace: .local(rootPath: "/tmp/local"),
            catalog: catalog,
            index: DriveCatalogIndex(catalog: catalog),
            localReader: nil
        )
        searchIndex.markLocked(workspaceID: "account:did:plc:locked", title: "My Drive")

        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [], showDeveloperTools: false)
        let model = OmniPaletteModel(rows: rows, driveSearcher: searchIndex, debounceDuration: .zero)

        model.handleQueryChange("Roadmap")
        #expect(model.matchingDriveFiles.count == 1)
        #expect(model.matchingDriveFiles.first?.name == "Roadmap-2026.md")
        #expect(model.omittedLockedWorkspaceCount == 1)
        #expect(model.effectiveHighlightedRowID == .driveFile(model.matchingDriveFiles[0].id))

        model.handleQueryChange("")
        #expect(model.matchingDriveFiles.isEmpty)
        #expect(model.omittedLockedWorkspaceCount == 0)
    }

    // MARK: - Space URI Router

    @Test("DriveSpaceURIRouter dispatches all Drive Space types to Drive workspaces and preserves diagnostics override")
    @MainActor
    func spaceURIRouterDispatch() throws {
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let accountDID = "did:plc:vieweraccount1234567890ab"

        let cases: [(spaceType: String, skey: String, expected: AccountDestination, isDrive: Bool)] = [
            (DriveV3GroupHost.teamDriveSpaceType, "design-ops", .teamDrives, true),
            (SpaceDriveStorage.shareType, "share-01", .sharedDrive, true),
            (DriveSharedFolder.spaceType, "folder-01", .sharedDrive, true),
            (SpaceDriveStorage.personalType, "self", .drive, true),
            (DriveSpaceURIRouter.legacySwanDriveSpaceType, "self", .drive, true),
            ("app.example.notes", "notebook", .spaces, false),
        ]

        for testCase in cases {
            let uri = "at:space/\(did)/\(testCase.spaceType)/\(testCase.skey)"
            guard case .spaceURI(let ref) = ATProtoIdentifierClassification.classify(uri) else {
                Issue.record("Expected \(uri) to classify as .spaceURI")
                continue
            }

            let route = DriveSpaceURIRouter.resolve(ref)
            #expect(route.destination.accountDestination == testCase.expected)
            #expect(route.destination.isDriveDestination == testCase.isDrive)

            let session = BrowserSession()
            DriveSpaceURIRouter.apply(route, accountDID: accountDID, to: session)
            #expect(session.selectedSource == .account(did: accountDID, destination: testCase.expected))

            switch route.destination {
            case .teamDrives(let spaceURI):
                #expect(session.path?.driveTeamSpaceURI == spaceURI)
                #expect(session.pendingOpenSpaceURI == nil)
            case .sharedDrive(let shareURI):
                #expect(session.path?.driveShareURI == shareURI)
                #expect(session.pendingOpenSpaceURI == nil)
            case .myDrive:
                #expect(session.pendingOpenSpaceURI == nil)
            case .spacesDiagnostics(let spaceURI):
                #expect(session.pendingOpenSpaceURI == spaceURI)
            }

            // Explicit diagnostics override always routes to .spaces with pendingOpenSpaceURI
            let diagnosticsSession = BrowserSession()
            DriveSpaceURIRouter.apply(route, accountDID: accountDID, to: diagnosticsSession, forceDiagnostics: true)
            #expect(diagnosticsSession.selectedSource == .account(did: accountDID, destination: .spaces))
            #expect(diagnosticsSession.pendingOpenSpaceURI == uri)
        }
    }
}
