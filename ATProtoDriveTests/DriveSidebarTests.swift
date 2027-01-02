import DriveCore
import Foundation
import Testing
import SwiftUI
@testable import ATProtoDrive

@Suite("Drive sidebar")
struct DriveSidebarTests {
    @Test("default sidebar shows On My Mac library rows and Finder & Sync utility without placeholder rows")
    func noAccountUtilities() {
        let defaultRows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [])
        #expect(defaultRows.count == 7)
        let libraryRows = defaultRows.filter { $0.section == .library }
        let utilityRows = defaultRows.filter { $0.section == .utilities }
        #expect(libraryRows.count == 6)
        #expect(utilityRows.count == 1)
        #expect(utilityRows.first?.source == .global(.finderSync))
        #expect(utilityRows.first?.title == "Finder & Sync")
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
        #expect(rows.filter { $0.section == .utilities }.map(\.source) == [.global(.finderSync)])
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

    @Test("disconnected account with offline replica exposes My Drive sections and hides cloud-only destinations")
    func disconnectedAccountWithOfflineReplicaShowsDriveSectionsOnly() {
        let did = "did:plc:offlineaccount"
        let account = SidebarAccountSummary(
            did: did,
            handle: "alice.test",
            isDisconnected: true,
            hasOfflineReplica: true
        )

        for showDeveloperTools in [false, true] {
            let rows = DriveSidebarProjection.rows(
                accounts: [account],
                openedRepositories: [],
                showDeveloperTools: showDeveloperTools
            )
            let accountRows = rows.filter { $0.accountDID == did }
            #expect(accountRows.compactMap(\.accountDestination) == [
                .drive, .driveRecent, .driveStarred, .driveTrash, .serverAndAccount
            ])

            let driveRow = accountRows.first { $0.accountDestination == .drive }
            #expect(driveRow?.title == "Files")
            #expect(driveRow?.symbolName == "icloud.slash")
            #expect(driveRow?.subtitle == "Offline Copy (Read Only)")

            let serverRow = accountRows.first { $0.accountDestination == .serverAndAccount }
            #expect(serverRow?.subtitle == "Disconnected · Reconnect required")

            #expect(!accountRows.contains { $0.accountDestination == .sharedDrive })
            #expect(!accountRows.contains { $0.accountDestination == .teamDrives })
            #expect(!accountRows.contains { $0.accountDestination == .overview })
            #expect(!accountRows.contains { $0.accountDestination == .spaces })
            #expect(!accountRows.contains { $0.accountDestination == .privateAppState })

            let offlineMatches = DriveSidebarProjection.matching(rows, query: "offline")
            #expect(offlineMatches.contains { $0.source == .account(did: did, destination: .drive) })
        }
    }

    @Test("disconnected account without offline replica only shows Server & Account")
    func disconnectedAccountWithoutOfflineReplicaShowsServerAndAccountOnly() {
        let did = "did:plc:noreplicaaccount"
        let account = SidebarAccountSummary(
            did: did,
            handle: "bob.test",
            isDisconnected: true,
            hasOfflineReplica: false
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [account],
            openedRepositories: [],
            showDeveloperTools: true
        )
        let accountRows = rows.filter { $0.accountDID == did }
        #expect(accountRows.compactMap(\.accountDestination) == [.serverAndAccount])
        #expect(accountRows.first?.subtitle == "Disconnected · Reconnect required")
    }
}
