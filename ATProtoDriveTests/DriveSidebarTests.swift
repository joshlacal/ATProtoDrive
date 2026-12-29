import Foundation
import Testing
import SwiftUI
@testable import ATProtoDrive

@Suite("Drive sidebar")
struct DriveSidebarTests {
    @Test("public repository utility remains available with no accounts and addAccount is promoted out of utilities")
    func noAccountUtilities() {
        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [])
        #expect(rows.contains { $0.source == .global(.openPublicRepository) })
        #expect(rows.contains { $0.source == .global(.openSpace) })
        #expect(!rows.contains { $0.source == .global(.addAccount) })
    }

    @Test("account destinations split into primary drive rows and Protocol & Diagnostics")
    func accountDestinationGrouping() {
        let primary = AccountDestination.allCases.filter { DriveSidebarProjection.accountGroup(for: $0) == .primary }
        let diagnostics = AccountDestination.allCases.filter { DriveSidebarProjection.accountGroup(for: $0) == .protocolAndDiagnostics }

        #expect(Set(primary) == [.drive, .sharedDrive, .teamDrives, .backups, .activity])
        #expect(Set(diagnostics) == [.overview, .publicRecords, .publicBlobs, .spaces, .privateAppState, .serverAndAccount])
        #expect(diagnostics.count == 6)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.serverAndAccount) == true)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.drive) == false)
    }

    @MainActor
    @Test("goToLocation(.global(.addAccount)) opens the sign-in sheet directly without replacing selectedSource")
    func addAccountOpensSheetDirectly() {
        let session = BrowserSession(selectedSource: .global(.localDrive))
        #expect(session.isAddAccountSheetPresented == false)
        session.goToLocation(.global(.addAccount))
        #expect(session.isAddAccountSheetPresented == true)
        #expect(session.selectedSource == .global(.localDrive))
    }

    @Test("each account has all eleven stable product destinations")
    func accountDestinations() {
        let did = ResolvedRepository.fixture.did
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: did, handle: "alice.test")],
            openedRepositories: []
        )
        let accountRows = rows.filter { $0.accountDID == did }
        #expect(Set(accountRows.compactMap(\.accountDestination)) == Set(AccountDestination.allCases))
        #expect(accountRows.count == 11)
        let teamRow = accountRows.first { $0.accountDestination == .teamDrives }
        #expect(teamRow?.title == "Team Drives")
        #expect(teamRow?.symbolName == "person.3")
    }

    @Test("reconnect-required accounts remain visible in sidebar with Reconnect Required annotation")
    func reconnectRequiredAccountRow() {
        let did = ResolvedRepository.fixture.did
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: did, handle: "alice.test", needsReconnect: true)],
            openedRepositories: []
        )
        let serverRow = rows.first { $0.source == .account(did: did, destination: .serverAndAccount) }
        #expect(serverRow?.title == "Server & Account")
        #expect(serverRow?.subtitle == "Reconnect Required")
    }

    @Test("opened repositories have a visible recent row")
    func openedRepositoryRow() {
        let recent = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: ResolvedRepository.fixture.handle,
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: .distantPast
        )
        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [recent])
        let row = rows.first { $0.source == .openedPublicRepository(did: recent.did) }
        #expect(row?.section == .openedAndRecent)
        #expect(row?.title == "alice.test")
        #expect(row?.subtitle == recent.did)
    }

    @Test("legacy Space route resolves only the source account and is read only")
    func legacySpaceRouteIsAccountBound() {
        let selectedDID = ResolvedRepository.fixture.did
        let projection = LegacySpacesCompatibilityProjection(
            selectedAccountDID: selectedDID,
            accounts: [.init(did: selectedDID, handle: "alice.test")]
        )
        #expect(projection.accountDID == selectedDID)
        #expect(projection.capabilities == .readOnly)
        #expect(projection.availableActions.isEmpty)
    }

    @MainActor
    @Test("two windows share service and durable recents while isolating session and store state")
    func twoWindowSceneIsolation() async throws {
        let sharedService = ScriptedPublicRepositoryService(pages: [:])
        let sharedPersistence = MemoryRecentRepositoryPersistence()
        let sharedRecentStore = RecentRepositoryStore(persistence: sharedPersistence, maximumCount: 10)

        // Window 1 session & store
        let session1 = BrowserSession()
        let store1 = PublicRepositoryStore(service: sharedService)

        // Window 2 session & store
        let session2 = BrowserSession()
        let store2 = PublicRepositoryStore(service: sharedService)

        let did1 = "did:plc:window1"
        let pdsURL1 = URL(string: "https://window1.example")!
        let scope1 = RepositoryScope.publicRepository(did: did1, pdsURL: pdsURL1)
        let source1 = BrowserSource.openedPublicRepository(did: did1)
        let path1 = BrowserPath(source: source1, components: [.repository(scope1)])
        let locator1 = RecordLocator(
            scope: scope1,
            uri: "at://\(did1)/app.test.item/rec1",
            collection: "app.test.item",
            rkey: "rec1",
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        )
        let ref1 = ResourceReference.record(locator1)

        // Mutate window 1
        session1.selectSource(source1)
        session1.navigate(to: path1)
        session1.replaceSelection(with: [ref1])
        session1.searchQuery = SearchQuery(text: "query-window-1")
        session1.sort = BrowserSort(field: "createdAt", ascending: false)
        session1.isInspectorPresented = true
        session1.rememberOpenedRepository(.init(
            did: did1,
            handle: "w1.test",
            pdsURL: pdsURL1,
            sourceAccountDID: nil,
            lastOpenedAt: Date()
        ))

        // Set target on store1
        await store1.open(target: .publicIdentifier(did1))
        _ = store1.recordStore(for: "app.test.item")

        // Assert window 2 is completely unmutated / isolated
        #expect(session2.selectedSource == nil)
        #expect(session2.path == nil)
        #expect(session2.selectedItemIDs.isEmpty)
        #expect(session2.primarySelection == nil)
        #expect(session2.searchQuery.text == "")
        #expect(session2.sort == BrowserSort())
        #expect(session2.history.isEmpty)
        #expect(session2.historyIndex == nil)
        #expect(session2.openedPublicRepositories.isEmpty)
        #expect(session2.isInspectorPresented == false)
        #expect(store2.target == nil)
        #expect(store2.cachedCollectionCount == 0)

        // Persist a recent in shared store; intentionally visible in both projections
        let persistedSummary = OpenedRepositorySummary(
            did: "did:plc:shared",
            handle: "shared.test",
            pdsURL: URL(string: "https://shared.example")!,
            sourceAccountDID: nil,
            lastOpenedAt: Date()
        )
        await sharedRecentStore.remember(persistedSummary)

        let rows1 = DriveSidebarProjection.rows(accounts: [], openedRepositories: sharedRecentStore.entries)
        let rows2 = DriveSidebarProjection.rows(accounts: [], openedRepositories: sharedRecentStore.entries)
        #expect(rows1.contains { $0.source == .openedPublicRepository(did: "did:plc:shared") })
        #expect(rows2.contains { $0.source == .openedPublicRepository(did: "did:plc:shared") })
    }
}

extension DriveSidebarTests {
    @Test("A location search disambiguates destinations by account, identifier and library")
    func locationSearch() {
        let alice = SidebarAccountSummary(did: "did:plc:one", handle: "alice.example")
        let bob = SidebarAccountSummary(did: "did:plc:two", handle: "bob.example")
        let recent = OpenedRepositorySummary(did: "did:plc:three", handle: "alicia.example",
                                             pdsURL: ResolvedRepository.fixture.pdsURL)
        let rows = DriveSidebarProjection.rows(accounts: [alice, bob], openedRepositories: [recent, recent])
        func sources(_ query: String) -> [BrowserSource] {
            DriveSidebarProjection.matching(rows, query: query).map(\.source)
        }
        #expect(sources("  ") == rows.map(\.source))
        #expect(sources("files") == [.global(.localDrive), .account(did: alice.did, destination: .publicBlobs),
                                      .account(did: bob.did, destination: .publicBlobs)])
        #expect(sources("  BOB   backups ") == [.account(did: bob.did, destination: .backups)])
        #expect(sources("Mac backups") == [.global(.recovery)])
        #expect(sources("records did:plc:one") == [.account(did: alice.did, destination: .publicRecords)])
        #expect(sources("alicia three") == [.openedPublicRepository(did: recent.did)])
        #expect(sources("unknown") == [])
    }

    @MainActor
    @Test("Location jumps preserve local navigation and isolate account history and inspector availability")
    func locationJump() {
        let session = BrowserSession(selectedSource: .global(.localDrive), isInspectorPresented: true)
        var folder = BrowserPath(source: .global(.localDrive))
        folder.driveFolder = UUID()
        session.navigate(to: folder)
        session.goToLocation(.global(.localStarred))
        #expect(session.supportsInspector)
        session.goBack()
        #expect(session.path == folder)
        session.goToLocation(.global(.localDrive))
        #expect(session.path?.driveFolder == nil)
        #expect(!session.canGoForward)
        session.goToLocation(.account(did: "did:plc:one", destination: .drive))
        #expect(!session.canGoBack)
        session.goToLocation(.global(.recovery))
        #expect(!session.supportsInspector)
        #expect(session.isInspectorPresented)
        session.goToLocation(.openedPublicRepository(did: "did:plc:two"))
        #expect(session.supportsInspector)
    }

    @Test("Disconnected accounts render a single status row while connected accounts keep all destinations")
    func disconnectedAccountSidebarProjection() {
        let connected = SidebarAccountSummary(did: "did:plc:connected", handle: "alice.example")
        let disconnected = SidebarAccountSummary(
            did: "did:plc:disconnected",
            handle: "bob.example",
            isDisconnected: true,
            disconnectSummary: "Session expired"
        )
        let rows = DriveSidebarProjection.rows(accounts: [connected, disconnected], openedRepositories: [])

        let connectedRows = rows.filter { $0.accountDID == connected.did }
        #expect(connectedRows.count == 11)
        #expect(Set(connectedRows.compactMap(\.accountDestination)) == Set(AccountDestination.allCases))

        let disconnectedRows = rows.filter { $0.accountDID == disconnected.did }
        #expect(disconnectedRows.count == 1)
        #expect(disconnectedRows.first?.accountDestination == .serverAndAccount)
        #expect(disconnectedRows.first?.subtitle == "Session expired")
        #expect(disconnectedRows.first?.symbolName == "person.crop.circle.badge.exclamationmark")

        let matched = DriveSidebarProjection.matching(rows, query: "bob")
        #expect(matched.map(\.source) == [.account(did: disconnected.did, destination: .serverAndAccount)])
    }

    @Test("Sidebar Finder badge maps mounted, approval, syncing, conflict, and error states cleanly")
    func sidebarFinderBadgeStates() {
        #expect(DriveSidebarFinderBadge.resolve(
            mounted: false, needsEnablement: false, paused: false, state: .upToDate, pendingCount: 0
        ) == nil)

        let approval = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: true, paused: false, state: .upToDate, pendingCount: 0
        )
        #expect(approval?.tone == .warning)

        let syncing = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: false, paused: false, state: .pendingUpload, pendingCount: 3
        )
        #expect(syncing?.tone == .active)
        #expect(syncing?.helpText.contains("3 pending") == true)

        let conflict = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: false, paused: false, state: .conflict, pendingCount: 0
        )
        #expect(conflict?.tone == .warning)

        let err = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: false, paused: false, state: .error, pendingCount: 0
        )
        #expect(err?.tone == .error)

        let paused = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: false, paused: true, state: .syncing, pendingCount: 2
        )
        #expect(paused?.tone == .subtle)

        let mounted = DriveSidebarFinderBadge.resolve(
            mounted: true, needsEnablement: false, paused: false, state: .upToDate, pendingCount: 0
        )
        #expect(mounted?.tone == .subtle)
    }
}
