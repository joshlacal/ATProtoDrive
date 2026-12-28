import AppKit
import SwiftUI
import Petrel
import SwanSpaces

public enum LegacySpaceCompatibilityCapability: Hashable, Sendable {
    case readOnly
}

public enum LegacySpaceMutationAction: Hashable, Sendable {
    case createSpace, updateSpace, deleteSpace, addMember, removeMember
    case createRecord, updateRecord, deleteRecord, uploadBlob
}

public struct LegacySpacesCompatibilityProjection: Hashable, Sendable {
    public let accountDID: String?
    public let capabilities: LegacySpaceCompatibilityCapability = .readOnly
    public let availableActions: [LegacySpaceMutationAction] = []

    public init(selectedAccountDID: String, accounts: [SidebarAccountSummary]) {
        accountDID = accounts.contains(where: { $0.did == selectedAccountDID })
            ? selectedAccountDID
            : nil
    }
}

public struct LegacySpacesCompatibilityView: View {
    public let accountDID: String
    @Environment(AccountStore.self) private var accountStore
    @State private var expandedSpaceIDs: Set<String> = []

    public init(accountDID: String) {
        self.accountDID = accountDID
    }

    public var body: some View {
        if let account = accountStore.account(for: accountDID) {
            let model = accountStore.spaceModel(for: accountDID)
            List {
                Section(header: Text("Spaces — Experimental (Read Only)")) {
                    if model.isLoading && model.spaces.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading spaces…")
                                .foregroundStyle(.secondary)
                        }
                    } else if let error = model.error, model.spaces.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Button("Retry") {
                                Task { await model.load(account: account) }
                            }
                            .buttonStyle(.bordered)
                        }
                    } else if model.spaces.isEmpty {
                        Text("No spaces found for this account.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.spaces) { space in
                            DisclosureGroup(
                                isExpanded: Binding(
                                    get: { expandedSpaceIDs.contains(space.id) },
                                    set: { isExpanded in
                                        if isExpanded {
                                            expandedSpaceIDs.insert(space.id)
                                        } else {
                                            expandedSpaceIDs.remove(space.id)
                                        }
                                    }
                                )
                            ) {
                                VStack(alignment: .leading, spacing: 8) {
                                    LabeledContent("URI", value: space.ref.uriString())
                                    LabeledContent("Authority", value: space.authorityDID)
                                    LabeledContent("Space Type", value: space.spaceType)
                                    LabeledContent("Mode", value: "Read Only")
                                }
                                .font(.caption)
                                .padding(.vertical, 4)
                            } label: {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(space.skey)
                                            .font(.headline)
                                        Text(space.ref.uriString())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: space.isOwnAuthority ? "externaldrive" : "externaldrive.badge.person.crop")
                                        .foregroundStyle(space.isOwnAuthority ? .blue : .purple)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Spaces — Experimental (Read Only)")
            .task(id: account.id) {
                await model.load(account: account)
            }
            .refreshable {
                await model.load(account: account)
            }
        } else {
            ContentUnavailableView(
                "Account Disconnected",
                systemImage: "person.crop.circle.badge.exclamationmark",
                description: Text("The requested account is not available.")
            )
            .navigationTitle("Spaces — Experimental (Read Only)")
        }
    }
}

public struct ContentBrowserView: View {
    @Bindable var session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @Environment(TransferQueue.self) private var environmentTransferQueue: TransferQueue?
    @Environment(\.publicBlobPayloadService) private var payloadService
    @Environment(BackupStore.self) private var environmentBackupStore: BackupStore?
    @State private var fallbackTransferQueue = TransferQueue.inMemory()
    @State private var fallbackBackupStore = BackupStore(
        rootDirectory: FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive-PreviewBackups", isDirectory: true)
    )
    @Environment(DriveLibrary.self) private var driveLibrary
    @State private var spacesRefreshToken: Int = 0
    @State private var overviewRefreshToken: Int = 0
    @State private var privateStateRefreshToken: Int = 0
    @State private var backupsRefreshToken: Int = 0
    @State private var serverAccountRefreshToken: Int = 0

    private var activeTransferQueue: TransferQueue {
        environmentTransferQueue ?? fallbackTransferQueue
    }

    private var activeBackupStore: BackupStore {
        environmentBackupStore ?? fallbackBackupStore
    }

    public init(
        session: BrowserSession,
        publicRepositoryStore: PublicRepositoryStore,
        recentRepositoryStore: RecentRepositoryStore
    ) {
        self.session = session
        self.publicRepositoryStore = publicRepositoryStore
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var registerBackupTransfer: BackupsView.RegisterTransferHandler {
        let queue = activeTransferQueue
        return { title, subtitle, accountDIDs, work in
            queue.enqueueAndRun(
                kind: .backupExport,
                title: title,
                subtitle: subtitle,
                requiredAccountDIDs: accountDIDs
            ) { report in
                report(.running, 0, nil)
                return try await work { completed, total in
                    report(.running, completed, total)
                }
            }
        }
    }

    private var currentRefreshAction: BrowserRefreshAction? {
        if session.selectedSource?.isDrive == true { return session.driveRefreshAction }
        if session.selectedSource == .global(.recovery) {
            return BrowserRefreshAction {
                driveLibrary.backupsChanged()
                backupsRefreshToken += 1
                await activeBackupStore.reload()
            }
        }
        if case .account(let did, let destination) = session.selectedSource {
            switch destination {
            case .drive, .sharedDrive, .teamDrives:
                return session.driveRefreshAction
            case .overview:
                if accountStore.account(for: did) != nil {
                    return BrowserRefreshAction { overviewRefreshToken += 1 }
                }
                return nil
            case .spaces:
                if accountStore.account(for: did) != nil {
                    return BrowserRefreshAction { spacesRefreshToken += 1 }
                }
                return nil
            case .privateAppState:
                if accountStore.account(for: did) != nil {
                    return BrowserRefreshAction { privateStateRefreshToken += 1 }
                }
                return nil
            case .backups:
                return BrowserRefreshAction { backupsRefreshToken += 1 }
            case .serverAndAccount:
                if accountStore.account(for: did) != nil {
                    return BrowserRefreshAction { serverAccountRefreshToken += 1 }
                }
                return nil
            case .activity:
                return nil
            case .publicRecords, .publicBlobs:
                break
            }
        }
        if session.path?.repositoryDestination == .files, let store = publicRepositoryStore.blobStore() {
            return BrowserRefreshAction { await store.reload() }
        }
        if let path = session.path, path.components.count >= 2,
           case .collection(_, let collection) = path.components[1],
           let recordStore = publicRepositoryStore.recordStore(for: collection) {
            return BrowserRefreshAction {
                await recordStore.refresh()
            }
        } else if session.path != nil {
            return BrowserRefreshAction {
                await publicRepositoryStore.refresh()
            }
        }
        return nil
    }

    public var body: some View {
        Group {
            if let selectedSource = session.selectedSource {
                switch selectedSource {
                case .account(let did, let destination):
                    switch destination {
                    case .drive, .sharedDrive:
                        if let account = accountStore.account(for: did) {
                            DriveAccountView(account: account, shared: destination == .sharedDrive, session: session,
                                             refreshToken: session.driveRefreshToken, library: driveLibrary, queue: activeTransferQueue)
                                .id(ObjectIdentifier(account.client))
                                .id(selectedSource)
                        } else if let reconnectAccount = accountStore.reconnectRequiredAccount(for: did) {
                            reconnectRequiredContentView(for: reconnectAccount)
                        } else {
                            ContentUnavailableView("Account Disconnected", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                    case .teamDrives:
                        if let account = accountStore.account(for: did) {
                            TeamDrivesAccountView(account: account, session: session,
                                                  refreshToken: session.driveRefreshToken, library: driveLibrary, queue: activeTransferQueue)
                                .id(ObjectIdentifier(account.client))
                                .id(selectedSource)
                        } else if let reconnectAccount = accountStore.reconnectRequiredAccount(for: did) {
                            reconnectRequiredContentView(for: reconnectAccount)
                        } else {
                            ContentUnavailableView("Account Disconnected", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                    case .overview:
                        AccountOverviewView(
                            accountDID: did,
                            refreshToken: overviewRefreshToken,
                            onNavigate: { dest in
                                session.selectSource(.account(did: did, destination: dest))
                            }
                        )
                    case .spaces:
                        SpacesBrowserView(
                            accountDID: did,
                            pendingOpenSpaceURI: $session.pendingOpenSpaceURI,
                            refreshToken: spacesRefreshToken,
                            session: session
                        )
                    case .publicRecords, .publicBlobs:
                        repositoryContentView(
                            for: .connectedAccount(did: did),
                            selectedSource: .account(did: did, destination: destination),
                            owningAccount: accountStore.account(for: did)
                        )
                    case .privateAppState:
                        PrivateAppStateView(
                            accountDID: did,
                            refreshToken: privateStateRefreshToken
                        )
                    case .backups:
                        DriveRecoveryView(
                            library: driveLibrary,
                            store: activeBackupStore,
                            queue: activeTransferQueue,
                            session: session,
                            onRegisterTransfer: registerBackupTransfer,
                            refreshToken: backupsRefreshToken
                        )
                        .onAppear {
                            session.selectSource(.account(did: did, destination: .backups))
                        }
                    case .activity:
                        ActivityView(
                            transferQueue: activeTransferQueue,
                            initialAccountScope: .account(did),
                            accountScope: $session.activityAccountScope
                        )
                        .onAppear {
                            session.selectSource(.account(did: did, destination: .activity))
                        }
                    case .serverAndAccount:
                        ServerAndAccountView(
                            accountDID: did,
                            refreshToken: serverAccountRefreshToken,
                            onReconnect: { targetDID in
                                try await accountStore.reconnect(did: targetDID)
                            },
                            onRemoveAccount: { targetDID in
                                let queue = activeTransferQueue
                                await accountStore.removeAccountSafely(did: targetDID) { accountDIDs in
                                    _ = await queue.markAccountsUnavailable(accountDIDs)
                                }
                                if case .account(let selectedDID, _) = session.selectedSource,
                                   selectedDID == targetDID {
                                    session.selectSource(nil)
                                }
                            }
                        )
                    }
                case .openedPublicRepository(let did):
                    repositoryContentView(
                        for: .publicIdentifier(did),
                        selectedSource: .openedPublicRepository(did: did),
                        owningAccount: nil
                    )
                case .global(let globalDestination):
                    switch globalDestination {
                    case .localDrive, .localRecent, .localStarred, .localTrash:
                        DriveWorkspace(session: session, refreshToken: session.driveRefreshToken, storage: driveLibrary.disk,
                                       library: driveLibrary, queue: activeTransferQueue)
                    case .recovery:
                        DriveRecoveryView(
                            library: driveLibrary,
                            store: activeBackupStore,
                            queue: activeTransferQueue,
                            session: session,
                            onRegisterTransfer: registerBackupTransfer,
                            refreshToken: backupsRefreshToken
                        )
                    case .localActivity:
                        ActivityView(
                            transferQueue: activeTransferQueue,
                            accountScope: $session.activityAccountScope
                        )
                    case .openPublicRepository:
                        ContentUnavailableView {
                            Label("Open Public Repository", systemImage: "globe")
                        } description: {
                            Text("Enter a handle or DID in the Omni-Palette to browse any public ATProto repository.")
                        } actions: {
                            Button("Open Repository…") {
                                session.presentOmniPalette(intent: .openPublicRepository)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    case .openSpace:
                        OpenSpaceDestinationView(
                            onOpened: { accountDID, openedSpace in
                                session.pendingOpenSpaceURI = openedSpace.ref.uriString()
                                session.selectSource(.account(did: accountDID, destination: .spaces))
                            },
                            onAddAccount: {
                                session.isAddAccountSheetPresented = true
                            }
                        )
                    case .addAccount:
                        ContentUnavailableView {
                            Label("Sign In to ATProto Account", systemImage: "person.badge.plus")
                        } description: {
                            Text("Sign in with your ATProto account to manage My Drive, Spaces, and records.")
                        } actions: {
                            Button("Sign In to ATProto Account…") {
                                session.isAddAccountSheetPresented = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .onAppear {
                            session.isAddAccountSheetPresented = true
                        }
                    }
                }
            } else {
                ContentUnavailableView(
                    "No Source Selected",
                    systemImage: "sidebar.left",
                    description: Text("Select an account, repository, or utility from the sidebar.")
                )
            }
        }
        .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)
        .focusedSceneValue(\.browserRefreshAction, currentRefreshAction)
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    session.goBack()
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .help("Back (⌘[)")
                .disabled(!session.canGoBack)

                Button {
                    session.goForward()
                } label: {
                    Label("Forward", systemImage: "chevron.forward")
                }
                .help("Forward (⌘])")
                .disabled(!session.canGoForward)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task {
                        await currentRefreshAction?.perform()
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .help("Refresh (⌘R)")
                .disabled(currentRefreshAction == nil)
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    session.isInspectorPresented.toggle()
                } label: {
                    Label("Toggle Inspector", systemImage: "sidebar.right")
                }
                .help("Toggle Inspector (⌥⌘I)")
                .disabled(!session.supportsInspector)
            }
        }
        .sheet(isPresented: $session.isAddAccountSheetPresented) {
            AddAccountView { did, destination in
                session.goToLocation(.account(did: did, destination: destination))
            }
            .environment(accountStore)
        }
    }

    @ViewBuilder
    private func repositoryContentView(
        for target: RepositoryTarget,
        selectedSource: BrowserSource,
        owningAccount: AccountStore.Account?
    ) -> some View {
        repositoryDetail(owningAccount: owningAccount)
            .task(id: selectedSource) {
            if publicRepositoryStore.state.snapshot == nil || session.path?.source != selectedSource {
                await PublicRepositoryOpenCoordinator.open(
                    target,
                    store: publicRepositoryStore,
                    session: session,
                    recents: recentRepositoryStore,
                    selectedSource: selectedSource
                )
                if case .account(_, .publicBlobs) = selectedSource,
                   let repository = publicRepositoryStore.state.snapshot?.repository,
                   session.selectedSource == selectedSource {
                    session.navigate(to: BrowserPath(
                        source: selectedSource,
                        components: [.repository(repository.scope)],
                        repositoryDestination: .files
                    ))
                }
            }
        }
    }

    @ViewBuilder
    private func repositoryDetail(owningAccount: AccountStore.Account?) -> some View {
        Group {
            if session.path?.repositoryDestination == .files,
               let store = publicRepositoryStore.blobStore() {
                BlobBrowserView(store: store, session: session, payloadService: payloadService)
                    .id(store.repository.scope)
                    .task(id: store.repository.scope) {
                        if case .idle = store.loadState { await store.reload() }
                    }
                    .onDisappear { store.cancelReferenceScan() }
            } else if let path = session.path, path.components.count >= 2,
               case .collection(_, let collection) = path.components[1] {
                if let recordStore = publicRepositoryStore.recordStore(for: collection) {
                    BrowserTableShell(state: recordStore.state, retry: {
                        Task { await recordStore.refresh() }
                    }) { _ in
                        PublicRecordTable(
                            store: recordStore,
                            session: session,
                            owningAccount: owningAccount
                        )
                    }
                    .task(id: "\(collection)|\(recordStore.repository.did)") {
                        if case .idle = recordStore.state {
                            _ = await publicRepositoryStore.loadCollection(collection)
                        }
                    }
                } else if case .failed(_, let failure) = publicRepositoryStore.state {
                    UnavailableStateView(failure: failure, retry: {
                        Task { await publicRepositoryStore.refresh() }
                    })
                } else {
                    ProgressView("Loading collection…")
                }
            } else {
                PublicRepositoryView(
                    session: session,
                    store: publicRepositoryStore,
                    owningAccount: owningAccount
                )
            }
        }
    }

    @ViewBuilder
    private func reconnectRequiredContentView(for account: AccountStore.ReconnectRequiredAccount) -> some View {
        let isBusy = accountStore.isAwaitingOAuth(for: account.id)
        let label = account.handle.isEmpty ? account.id : account.handle
        ContentUnavailableView {
            Label("Reconnect Required", systemImage: "exclamationmark.triangle.fill")
        } description: {
            Text("\(label): \(account.reason)")
        } actions: {
            HStack(spacing: 12) {
                Button {
                    Task {
                        do {
                            try await accountStore.reconnect(did: account.id)
                        } catch {
                            // Failure state is recorded in accountStore.oauthAttemptState.
                        }
                    }
                } label: {
                    if isBusy {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Reconnecting…")
                        }
                    } else {
                        Label("Reconnect Account", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy)

                Button("Server & Account") {
                    session.selectSource(.account(did: account.id, destination: .serverAndAccount))
                }
                .buttonStyle(.bordered)
            }
        }
    }
}
