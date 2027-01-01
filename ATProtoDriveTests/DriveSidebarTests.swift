import Foundation
import Testing
import SwiftUI
@testable import ATProtoDrive

@Suite("Drive sidebar")
struct DriveSidebarTests {
    @Test("default sidebar omits utility placeholder rows and shows On My Mac library rows")
    func noAccountUtilities() {
        let defaultRows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [])
        #expect(defaultRows.count == 6)
        #expect(defaultRows.allSatisfy { $0.section == .library })
        #expect(!defaultRows.contains { $0.section == .utilities })
        #expect(!defaultRows.contains { $0.source == .global(.openPublicRepository) })
        #expect(!defaultRows.contains { $0.source == .global(.openSpace) })
        #expect(!defaultRows.contains { $0.source == .global(.addAccount) })
        #expect(defaultRows.contains { $0.source == .global(.recovery) && $0.title == "Backups & Recovery" })
        #expect(defaultRows.contains { $0.source == .global(.localActivity) })
    }

    @Test("account destinations split into primary drive rows and Protocol & Diagnostics")
    func accountDestinationGrouping() {
        let primary = AccountDestination.allCases.filter { DriveSidebarProjection.accountGroup(for: $0) == .primary }
        let diagnostics = AccountDestination.allCases.filter { DriveSidebarProjection.accountGroup(for: $0) == .protocolAndDiagnostics }

        #expect(Set(primary) == [.drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault, .teamDrives, .backups, .activity])
        #expect(Set(diagnostics) == [.overview, .publicRecords, .publicBlobs, .spaces, .privateAppState, .serverAndAccount])
        #expect(diagnostics.count == 6)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.serverAndAccount) == true)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.drive) == false)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.driveRecent) == false)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.driveStarred) == false)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.driveTrash) == false)
        #expect(DriveSidebarProjection.isDiagnosticDestination(.syncAndVault) == false)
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

    @Test("default sidebar shows unified My Drive sections and Team Drives while hiding developer tools")
    func defaultAccountDestinations() {
        let did = ResolvedRepository.fixture.did
        let recent = OpenedRepositorySummary(
            did: "did:plc:public123",
            handle: "public.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: .distantPast
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: did, handle: "alice.test")],
            openedRepositories: [recent],
            showDeveloperTools: false
        )

        let accountRows = rows.filter { $0.accountDID == did }
        #expect(accountRows.compactMap(\.accountDestination) == [
            .drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault, .teamDrives, .serverAndAccount
        ])
        #expect(accountRows.first { $0.accountDestination == .drive }?.title == "Files")
        #expect(accountRows.first { $0.accountDestination == .driveRecent }?.title == "Recent")
        #expect(accountRows.first { $0.accountDestination == .driveStarred }?.title == "Starred")
        #expect(accountRows.first { $0.accountDestination == .driveTrash }?.title == "Trash")
        #expect(accountRows.first { $0.accountDestination == .syncAndVault }?.title == "Sync & Vault")
        #expect(accountRows.first { $0.accountDestination == .syncAndVault }?.symbolName == "lock.shield.fill")
        #expect(accountRows.first { $0.accountDestination == .teamDrives }?.title == "Team Drives")
        #expect(accountRows.first { $0.accountDestination == .teamDrives }?.symbolName == "person.3")
        #expect(!rows.contains { $0.accountDestination == .publicRecords })
        #expect(!rows.contains { $0.accountDestination == .publicBlobs })
        #expect(!rows.contains { $0.accountDestination == .spaces })
        #expect(!rows.contains { $0.accountDestination == .privateAppState })
        #expect(!rows.contains { $0.accountDestination == .overview })
        #expect(!rows.contains { $0.accountDestination == .backups })
        #expect(!rows.contains { $0.accountDestination == .activity })
        #expect(!rows.contains { $0.section == .openedAndRecent })
        #expect(!rows.contains { $0.section == .utilities })
    }

    @Test("developer tools mode reveals protocol destinations while consolidating Backups and Activity to global hubs")
    func accountDestinations() {
        let did = ResolvedRepository.fixture.did
        let secondDID = "did:plc:secondaccount"
        let rows = DriveSidebarProjection.rows(
            accounts: [
                .init(did: did, handle: "alice.test"),
                .init(did: secondDID, handle: "bob.test")
            ],
            openedRepositories: [],
            showDeveloperTools: true
        )
        let accountRows = rows.filter { $0.accountDID == did }
        #expect(Set(accountRows.compactMap(\.accountDestination)) == Set(AccountDestination.sidebarCases))
        #expect(accountRows.count == 13)
        #expect(!accountRows.contains { $0.accountDestination == .backups || $0.accountDestination == .activity })
        let syncRow = accountRows.first { $0.accountDestination == .syncAndVault }
        #expect(syncRow?.title == "Sync & Vault")
        #expect(syncRow?.symbolName == "lock.shield.fill")
        let teamRow = accountRows.first { $0.accountDestination == .teamDrives }
        #expect(teamRow?.title == "Team Drives")
        #expect(teamRow?.symbolName == "person.3")

        let recoveryRows = rows.filter { $0.source == .global(.recovery) }
        #expect(recoveryRows.count == 1)
        #expect(recoveryRows.first?.title == "Backups & Recovery")

        let activityRows = rows.filter { $0.source == .global(.localActivity) }
        #expect(activityRows.count == 1)
        #expect(activityRows.first?.title == "Activity")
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

    @Test("opened repositories have a visible recent row only when developer tools are enabled")
    func openedRepositoryRow() {
        let recent = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: ResolvedRepository.fixture.handle,
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: .distantPast
        )
        let hiddenRows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [recent], showDeveloperTools: false)
        #expect(!hiddenRows.contains { $0.section == .openedAndRecent })

        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [recent], showDeveloperTools: true)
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

        let rows1 = DriveSidebarProjection.rows(accounts: [], openedRepositories: sharedRecentStore.entries, showDeveloperTools: true)
        let rows2 = DriveSidebarProjection.rows(accounts: [], openedRepositories: sharedRecentStore.entries, showDeveloperTools: true)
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
        let rows = DriveSidebarProjection.rows(accounts: [alice, bob], openedRepositories: [recent, recent], showDeveloperTools: true)
        func sources(_ query: String) -> [BrowserSource] {
            DriveSidebarProjection.matching(rows, query: query).map(\.source)
        }
        #expect(sources("  ") == rows.map(\.source))
        #expect(sources("files") == [
            .global(.localDrive),
            .account(did: alice.did, destination: .drive),
            .account(did: alice.did, destination: .publicBlobs),
            .account(did: bob.did, destination: .drive),
            .account(did: bob.did, destination: .publicBlobs)
        ])
        #expect(sources("backups") == [.global(.recovery)])
        #expect(sources("recovery") == [.global(.recovery)])
        #expect(sources("Mac backups") == [.global(.recovery)])
        #expect(sources("activity") == [.global(.localActivity)])
        #expect(sources("records did:plc:one") == [.account(did: alice.did, destination: .publicRecords)])
        #expect(sources("alicia three") == [.openedPublicRepository(did: recent.did)])
        #expect(sources("unknown") == [])
    }

    @MainActor
    @Test("Legacy per-account Backups and Activity routes remain Codable and migrate to global destinations")
    func legacyRouteMigration() throws {
        let aliceDID = "did:plc:alice"
        let bobDID = "did:plc:bob"
        let legacyBackupsSource = BrowserSource.account(did: aliceDID, destination: .backups)
        let legacyActivitySource = BrowserSource.account(did: bobDID, destination: .activity)
        let legacyBackupsPath = BrowserPath(source: legacyBackupsSource)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let decodedBackupsSource = try decoder.decode(BrowserSource.self, from: encoder.encode(legacyBackupsSource))
        let decodedActivitySource = try decoder.decode(BrowserSource.self, from: encoder.encode(legacyActivitySource))
        let decodedBackupsPath = try decoder.decode(BrowserPath.self, from: encoder.encode(legacyBackupsPath))

        #expect(decodedBackupsSource == legacyBackupsSource)
        #expect(decodedActivitySource == legacyActivitySource)
        #expect(decodedBackupsPath.source == legacyBackupsSource)

        let restoredBackupsSession = BrowserSession(selectedSource: decodedBackupsSource, path: decodedBackupsPath)
        #expect(restoredBackupsSession.selectedSource == .global(.recovery))
        #expect(restoredBackupsSession.path?.source == .global(.recovery))
        #expect(restoredBackupsSession.recoverySection == .repositorySnapshots)
        #expect(restoredBackupsSession.recoveryAccountDID == aliceDID)

        restoredBackupsSession.selectSource(decodedActivitySource)
        #expect(restoredBackupsSession.selectedSource == .global(.localActivity))
        #expect(restoredBackupsSession.activityAccountFilter == .account(bobDID))

        restoredBackupsSession.goToLocation(decodedBackupsSource)
        #expect(restoredBackupsSession.selectedSource == .global(.recovery))
        #expect(restoredBackupsSession.recoverySection == .repositorySnapshots)
        #expect(restoredBackupsSession.recoveryAccountDID == aliceDID)
    }

    @Test("Disconnected accounts render a single status row while connected accounts keep their destinations")
    func disconnectedAccountSidebarProjection() {
        let connected = SidebarAccountSummary(did: "did:plc:connected", handle: "alice.example")
        let disconnected = SidebarAccountSummary(
            did: "did:plc:disconnected",
            handle: "bob.example",
            isDisconnected: true,
            disconnectSummary: "Session expired"
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [connected, disconnected],
            openedRepositories: [],
            showDeveloperTools: true
        )

        let connectedRows = rows.filter { $0.accountDID == connected.did }
        #expect(connectedRows.count == 13)
        #expect(Set(connectedRows.compactMap(\.accountDestination)) == Set(AccountDestination.sidebarCases))
        #expect(connectedRows.contains { $0.accountDestination == .syncAndVault })

        let disconnectedRows = rows.filter { $0.accountDID == disconnected.did }
        #expect(disconnectedRows.count == 1)
        #expect(!disconnectedRows.contains { $0.accountDestination == .syncAndVault })
        #expect(disconnectedRows.first?.accountDestination == .serverAndAccount)
        #expect(disconnectedRows.first?.subtitle == "Session expired")
        #expect(disconnectedRows.first?.symbolName == "person.crop.circle.badge.exclamationmark")

        let matched = DriveSidebarProjection.matching(rows, query: "bob")
        #expect(matched.map(\.source) == [.account(did: disconnected.did, destination: .serverAndAccount)])
    }

    @MainActor
    @Test("Account My Drive sidebar section jumps preserve history within the same account and isolate across accounts")
    func accountDriveSectionJumpsPreserveHistory() {
        let didA = "did:plc:alice"
        let didB = "did:plc:bob"
        let session = BrowserSession(selectedSource: .account(did: didA, destination: .drive))
        var folder = BrowserPath(source: .account(did: didA, destination: .drive))
        folder.driveFolder = UUID()
        session.navigate(to: folder)

        session.goToLocation(.account(did: didA, destination: .driveStarred))
        #expect(session.effectiveDriveSection == .starred)
        #expect(session.canGoBack)
        session.goBack()
        #expect(session.path == folder)
        #expect(session.effectiveDriveSection == .files)

        session.goToLocation(.account(did: didA, destination: .driveTrash))
        #expect(session.effectiveDriveSection == .trash)

        session.goToLocation(.account(did: didA, destination: .syncAndVault))
        #expect(session.selectedSource == .account(did: didA, destination: .syncAndVault))
        #expect(session.path?.resolvedSyncAndVaultLens == .offlineSync)
        #expect(session.canGoBack)
        session.goToLocation(.account(did: didA, destination: .drive))
        #expect(session.selectedSource == .account(did: didA, destination: .drive))
        #expect(session.path?.resolvedSyncAndVaultLens == nil)
        session.goBack()
        #expect(session.selectedSource == .account(did: didA, destination: .syncAndVault))
        session.goForward()
        #expect(session.selectedSource == .account(did: didA, destination: .drive))

        session.goToLocation(.account(did: didB, destination: .drive))
        #expect(!session.canGoBack)
        #expect(session.selectedSource == .account(did: didB, destination: .drive))
    }

    @MainActor
    @Test("Sidebar drop targets enforce My Drive sections, Team Drives, busy/loaded guards, and cross-window payloads")
    func accountDriveSidebarDropTargets() {
        let did = "did:plc:alice"
        let winA = UUID()
        let winB = UUID()
        let itemID = UUID()
        var receivedPayload: DriveDrag?

        let target = DriveSidebarDropTarget(
            windowID: winA,
            source: .account(did: did, destination: .drive),
            readOnly: false,
            inTrash: false,
            isBusy: false,
            isLoaded: true,
            accountDID: did,
            handleDragDrop: { _, payload in
                receivedPayload = payload
                return true
            },
            handleFileDrop: { _, _ in true }
        )
        #expect(target.canMutate == true)
        #expect(target.acceptsInternalDrop(on: .account(did: did, destination: .drive)))
        #expect(target.acceptsInternalDrop(on: .account(did: did, destination: .driveStarred)))
        #expect(target.acceptsInternalDrop(on: .account(did: did, destination: .driveTrash)))
        #expect(!target.acceptsInternalDrop(on: .account(did: did, destination: .driveRecent)))
        #expect(!target.acceptsInternalDrop(on: .account(did: did, destination: .syncAndVault)))
        #expect(!target.acceptsInternalDrop(on: .account(did: did, destination: .teamDrives)))
        #expect(target.acceptsFileDrop(on: .account(did: did, destination: .drive)))
        #expect(target.acceptsFileDrop(on: .account(did: did, destination: .driveStarred)))
        #expect(!target.acceptsFileDrop(on: .account(did: did, destination: .driveTrash)))
        #expect(!target.acceptsFileDrop(on: .account(did: did, destination: .syncAndVault)))
        #expect(!target.acceptsFileDrop(on: .account(did: "did:plc:bob", destination: .drive)))

        let crossWindowDrag = DriveDrag(windowID: winB, driveIdentity: "local", ids: [itemID])
        #expect(target.handleDragDrop(.account(did: did, destination: .drive), crossWindowDrag) == true)
        #expect(receivedPayload?.windowID == winB)

        let legacyTarget = DriveSidebarDropTarget(
            windowID: winA,
            source: .account(did: did, destination: .drive),
            readOnly: false,
            inTrash: false,
            accountDID: did,
            handleInternalDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(legacyTarget.handleDragDrop(.account(did: did, destination: .drive), crossWindowDrag) == false)

        let busyTarget = DriveSidebarDropTarget(
            windowID: winA,
            source: .account(did: did, destination: .drive),
            readOnly: false,
            inTrash: false,
            isBusy: true,
            isLoaded: true,
            accountDID: did,
            handleDragDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(busyTarget.canMutate == false)
        #expect(!busyTarget.acceptsInternalDrop(on: .account(did: did, destination: .drive)))
        #expect(!busyTarget.acceptsFileDrop(on: .account(did: did, destination: .drive)))

        let unloadedTarget = DriveSidebarDropTarget(
            windowID: winA,
            source: .account(did: did, destination: .teamDrives),
            readOnly: false,
            inTrash: false,
            isBusy: false,
            isLoaded: false,
            accountDID: did,
            handleDragDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(unloadedTarget.canMutate == false)
        #expect(!unloadedTarget.acceptsInternalDrop(on: .account(did: did, destination: .teamDrives)))

        let teamTarget = DriveSidebarDropTarget(
            windowID: winA,
            source: .account(did: did, destination: .teamDrives),
            readOnly: false,
            inTrash: false,
            isBusy: false,
            isLoaded: true,
            accountDID: did,
            handleDragDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )
        #expect(teamTarget.acceptsInternalDrop(on: .account(did: did, destination: .teamDrives)))
        #expect(!teamTarget.acceptsInternalDrop(on: .account(did: did, destination: .drive)))
        #expect(teamTarget.acceptsFileDrop(on: .account(did: did, destination: .teamDrives)))
        #expect(!teamTarget.acceptsFileDrop(on: .account(did: did, destination: .drive)))
    }

    @MainActor
    @Test("Disabling developer tools falls back from developer destinations, keeps Team Drives, and clears stale history")
    func developerToolsDisableFallback() {
        let did = "did:plc:alice"
        let session = BrowserSession(selectedSource: .account(did: did, destination: .spaces))
        session.navigate(to: BrowserPath(source: .account(did: did, destination: .spaces)))
        session.isOpenPublicRepositorySheetPresented = true
        session.isOpenSpaceSheetPresented = true

        session.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(session.selectedSource == .account(did: did, destination: .drive))
        #expect(session.canGoBack == false)
        #expect(session.canGoForward == false)
        #expect(session.isOpenPublicRepositorySheetPresented == false)
        #expect(session.isOpenSpaceSheetPresented == false)

        session.selectSource(.account(did: did, destination: .privateAppState))
        session.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(session.selectedSource == .account(did: did, destination: .drive))

        // Sync & Vault and Team Drives stay visible in standard mode and must not fall back.
        session.selectSource(.account(did: did, destination: .syncAndVault))
        session.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(session.selectedSource == .account(did: did, destination: .syncAndVault))

        session.selectSource(.account(did: did, destination: .teamDrives))
        session.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(session.selectedSource == .account(did: did, destination: .teamDrives))

        session.selectSource(.openedPublicRepository(did: "did:plc:bob"))
        session.navigate(to: BrowserPath(source: .openedPublicRepository(did: "did:plc:bob")))
        session.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(session.selectedSource == .global(.localDrive))
        #expect(session.canGoBack == false)

        let forcedSession = BrowserSession(
            selectedSource: .account(did: did, destination: .spaces),
            forceDeveloperTools: true
        )
        forcedSession.reconcileDeveloperToolsVisibility(showDeveloperTools: false)
        #expect(forcedSession.selectedSource == .account(did: did, destination: .spaces))
    }

    @Test("Share URL parser accepts both schemes and query/path share links while rejecting OAuth callbacks and non-share spaces")
    func shareLinkURLParsing() throws {
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let canonical = "at:space/\(did)/\(SpaceDriveStorage.shareType)/shared-copy-1"

        let queryURL = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=\(canonical)"))
        let parsedQuery = DriveDeepLinkResolver.parseShareLinkURL(queryURL)
        #expect(parsedQuery?.uriString() == canonical)
        #expect(DriveDeepLinkRoute.parse(queryURL) == nil)

        let pathURL = try #require(URL(string: "atprotodrive://share/\(did)/shared-copy-1"))
        let parsedPath = DriveDeepLinkResolver.parseShareLinkURL(pathURL)
        #expect(parsedPath?.uriString() == canonical)
        #expect(DriveDeepLinkRoute.parse(pathURL) == nil)

        let oauthCallback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?code=abc&state=xyz"))
        #expect(DriveDeepLinkResolver.parseShareLinkURL(oauthCallback) == nil)

        let personalSpace = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=at:space/\(did)/\(SpaceDriveStorage.personalType)/self"))
        #expect(DriveDeepLinkResolver.parseShareLinkURL(personalSpace) == nil)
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

    @MainActor
    @Test("Window-level sidebar transfer router accepts cross-drive and non-drive-view drops while guarding read-only, disconnected, and unrelated trash rows")
    func sidebarTransferRouterEligibilityAndFeedback() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let library = DriveLibrary(root: directory.root)
        let localDisk = library.disk
        let queue = TransferQueue.inMemory()
        let aliceDID = "did:plc:alice"
        let workDID = "did:plc:work"
        let disconnectedDID = "did:plc:offline"
        let connectedDIDs: Set<String> = [aliceDID, workDID]

        let activeAliceTarget = DriveSidebarDropTarget(
            windowID: UUID(),
            source: .account(did: aliceDID, destination: .drive),
            readOnly: false,
            inTrash: false,
            isBusy: false,
            isLoaded: true,
            accountDID: aliceDID,
            handleDragDrop: { _, _ in true },
            handleFileDrop: { _, _ in true }
        )

        var activeTarget: DriveSidebarDropTarget? = activeAliceTarget
        let router = DriveSidebarTransferRouter(
            activeDropTarget: { activeTarget },
            isConnectedAccount: { connectedDIDs.contains($0) },
            accountDisplayName: { $0 == workDID ? "work.bsky.social" : "alice.bsky.social" },
            resolveStorage: { _ in localDisk },
            library: library,
            queue: queue,
            onNotice: { _ in }
        )

        // Active drive rows preserve same-drive move, star, and trash feedback.
        #expect(router.acceptsInternalDrop(on: .account(did: aliceDID, destination: .drive)))
        #expect(router.internalDropFeedback(for: .account(did: aliceDID, destination: .drive)) == .move)
        #expect(router.internalDropFeedback(for: .account(did: aliceDID, destination: .driveStarred)) == .star)
        #expect(router.internalDropFeedback(for: .account(did: aliceDID, destination: .driveTrash)) == .trash)

        // Non-active writable drives (local & other connected accounts) accept internal drops with copy feedback.
        #expect(router.acceptsInternalDrop(on: .global(.localDrive)))
        #expect(router.internalDropFeedback(for: .global(.localDrive)) == .copy)
        #expect(router.acceptsInternalDrop(on: .global(.localStarred)))
        #expect(router.internalDropFeedback(for: .global(.localStarred)) == .copy)
        #expect(router.acceptsInternalDrop(on: .account(did: workDID, destination: .drive)))
        #expect(router.internalDropFeedback(for: .account(did: workDID, destination: .drive)) == .copy)
        #expect(router.acceptsInternalDrop(on: .account(did: workDID, destination: .driveStarred)))

        // Unrelated Trash, read-only, non-drive, and disconnected rows are rejected.
        #expect(!router.acceptsInternalDrop(on: .global(.localTrash)))
        #expect(!router.acceptsInternalDrop(on: .account(did: workDID, destination: .driveTrash)))
        #expect(!router.acceptsInternalDrop(on: .account(did: workDID, destination: .sharedDrive)))
        #expect(!router.acceptsInternalDrop(on: .account(did: workDID, destination: .driveRecent)))
        #expect(!router.acceptsInternalDrop(on: .account(did: disconnectedDID, destination: .drive)))
        #expect(!router.acceptsInternalDrop(on: .global(.localActivity)))
        #expect(!router.acceptsInternalDrop(on: .global(.recovery)))
        #expect(!router.acceptsInternalDrop(on: .openedPublicRepository(did: "did:plc:pub")))
        #expect(router.internalDropFeedback(for: .account(did: disconnectedDID, destination: .drive)) == .none)

        // When active view is non-drive (Activity / Backups & Recovery), Finder file drops still work on all writable drives.
        activeTarget = nil
        #expect(router.acceptsFileDrop(on: .global(.localDrive)))
        #expect(router.acceptsFileDrop(on: .global(.localStarred)))
        #expect(router.acceptsFileDrop(on: .account(did: aliceDID, destination: .drive)))
        #expect(router.acceptsFileDrop(on: .account(did: workDID, destination: .driveStarred)))
        #expect(router.fileDropFeedback(for: .account(did: workDID, destination: .drive)) == .importFiles)
        #expect(!router.acceptsFileDrop(on: .account(did: disconnectedDID, destination: .drive)))
        #expect(!router.acceptsFileDrop(on: .account(did: workDID, destination: .sharedDrive)))
        #expect(!router.acceptsFileDrop(on: .global(.localTrash)))
        #expect(!router.acceptsFileDrop(on: .global(.localActivity)))
    }

    @MainActor
    @Test("Sidebar transfer router copies internal items across drives, imports Finder files while outside drive views, and surfaces actionable vault/reconnect notices")
    func sidebarTransferRouterExecutesBackgroundTransfersAndNotices() async throws {
        let sourceDir = try DriveTestDirectory()
        let destDir = try DriveTestDirectory()
        defer {
            sourceDir.cleanUp()
            destDir.cleanUp()
        }

        let sourceLibrary = DriveLibrary(root: sourceDir.root)
        let destLibrary = DriveLibrary(root: destDir.root)
        try await DriveSample.seed(sourceLibrary.disk)
        let sourceCatalog = try await sourceLibrary.disk.load()
        let brief = try #require(sourceCatalog.items.values.first { $0.name == "Project brief.txt" })

        let workDID = "did:plc:work"
        let sourceDisk = sourceLibrary.disk
        let workStorage = destLibrary.disk
        let coordinator = DriveDragCoordinator()
        let drag = coordinator.register(
            windowID: UUID(),
            libraryKey: nil,
            driveIdentity: "local:\(sourceDir.root.path)",
            ids: [brief.id],
            snapshot: sourceCatalog,
            storage: sourceLibrary.disk
        )

        let session = BrowserSession(selectedSource: .global(.localActivity))
        let queue = TransferQueue.inMemory()
        let router = DriveSidebarTransferRouter(
            activeDropTarget: { session.activeDriveDropTarget },
            isConnectedAccount: { $0 == workDID },
            accountDisplayName: { _ in "work.bsky.social" },
            resolveStorage: { destination in
                switch destination {
                case .account(let did, .drive) where did == workDID,
                     .account(let did, .driveStarred) where did == workDID:
                    return workStorage
                case .global(.localDrive), .global(.localStarred):
                    return sourceDisk
                default:
                    throw DriveError.invalidLocation
                }
            },
            library: destLibrary,
            queue: queue,
            coordinator: coordinator,
            onNotice: { notice in
                session.transferNotice = notice
            }
        )

        // 1. Cross-drive internal drop onto work.bsky.social Starred
        let beforeToken = destLibrary.token(workDID)
        #expect(router.handleDragDrop(destination: .account(did: workDID, destination: .driveStarred), payload: drag))
        await router.waitForBackgroundTransfers()

        let workCatalogAfterCopy = try await workStorage.load()
        let copiedItem = try #require(workCatalogAfterCopy.items.values.first { $0.name == "Project brief.txt" })
        #expect(copiedItem.starred)
        #expect(destLibrary.token(workDID) > beforeToken)
        #expect(session.transferNotice?.tone == .success)
        #expect(session.transferNotice?.action == .open(.account(did: workDID, destination: .driveStarred)))

        // 2. External Finder file drop while Activity is open (activeDropTarget == nil)
        let externalFile = sourceDir.root.appendingPathComponent("FinderDropNote.txt")
        try Data("hello from finder".utf8).write(to: externalFile)
        #expect(router.handleFileDrop(destination: .account(did: workDID, destination: .drive), urls: [externalFile]))
        await router.waitForBackgroundTransfers()

        let workCatalogAfterImport = try await workStorage.load()
        #expect(workCatalogAfterImport.items.values.contains { $0.name == "FinderDropNote.txt" })
        #expect(session.transferNotice?.tone == .success)

        // 3. Vault locked and reconnect notices are actionable
        let lockedNotice = router.failureNotice(
            for: DriveError.vaultLocked,
            destination: .account(did: workDID, destination: .drive)
        )
        #expect(lockedNotice.tone == .warning)
        #expect(lockedNotice.actionTitle == "Unlock Vault")
        #expect(lockedNotice.action == .unlockVault(accountDID: workDID))

        let reconnectNotice = router.failureNotice(
            for: DriveError.disconnected,
            destination: .account(did: workDID, destination: .drive)
        )
        #expect(reconnectNotice.tone == .warning)
        #expect(reconnectNotice.actionTitle == "Reconnect")
        #expect(reconnectNotice.action == .reconnectAccount(accountDID: workDID))

        if let action = lockedNotice.action {
            session.performTransferNoticeAction(action)
            #expect(session.selectedSource == .account(did: workDID, destination: .drive))
            #expect(session.pendingDriveAction?.kind == .focusUnlock)
        }
    }

    @Test("Copy to My Drive menu targets exclude only the active writable personal account")
    func copyToMyDriveMenuTargetFiltering() {
        let alice = "did:plc:alice"
        let work = "did:plc:work"
        let twoAccounts = [alice, work]

        // On My Mac shows all connected accounts.
        #expect(DriveCopyMenuTargets.accountIDs(
            from: twoAccounts, activeAccountID: nil, isReadOnly: false, isTeamDrive: false
        ) == [alice, work])

        // Writable personal My Drive excludes self and lists other connected accounts.
        #expect(DriveCopyMenuTargets.accountIDs(
            from: twoAccounts, activeAccountID: alice, isReadOnly: false, isTeamDrive: false
        ) == [work])

        // Single-account writable personal My Drive hides the menu.
        #expect(DriveCopyMenuTargets.accountIDs(
            from: [alice], activeAccountID: alice, isReadOnly: false, isTeamDrive: false
        ).isEmpty)

        // Read-only drive (Shared with Me) and Team Drives allow copying to all connected accounts including own.
        #expect(DriveCopyMenuTargets.accountIDs(
            from: twoAccounts, activeAccountID: alice, isReadOnly: true, isTeamDrive: false
        ) == [alice, work])
        #expect(DriveCopyMenuTargets.accountIDs(
            from: twoAccounts, activeAccountID: alice, isReadOnly: false, isTeamDrive: true
        ) == [alice, work])
    }
}
