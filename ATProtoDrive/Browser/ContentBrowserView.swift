import AppKit
import DriveCore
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
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var spacesRefreshToken: Int = 0
    @State private var overviewRefreshToken: Int = 0
    @State private var privateStateRefreshToken: Int = 0
    @State private var backupsRefreshToken = 0

    private var recoveryHubTabBinding: Binding<RecoveryHubTab> {
        Binding(
            get: {
                switch session.recoverySection {
                case .encryptedArchives: .encryptedArchives
                case .repositorySnapshots: .repositorySnapshots
                }
            },
            set: { newTab in
                switch newTab {
                case .encryptedArchives: session.recoverySection = .encryptedArchives
                case .repositorySnapshots: session.recoverySection = .repositorySnapshots
                }
            }
        )
    }

    private var activityAccountScopeBinding: Binding<ActivityAccountScope> {
        Binding(
            get: {
                switch session.activityAccountFilter {
                case .allAccounts: .allAccounts
                case .localOnly: .localOnly
                case .account(let did): .account(did)
                }
            },
            set: { newScope in
                switch newScope {
                case .allAccounts: session.activityAccountFilter = .allAccounts
                case .localOnly: session.activityAccountFilter = .localOnly
                case .account(let did): session.activityAccountFilter = .account(did)
                }
            }
        )
    }

    private func registerBackupTransfer(
        title: String,
        subtitle: String?,
        accountDIDs: Set<String>,
        work: @escaping @Sendable (@escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL?
    ) {
        let queue = activeTransferQueue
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

    private var currentRefreshAction: BrowserRefreshAction? {
        if session.selectedSource?.isDrive == true { return session.driveRefreshAction }
        if session.selectedSource == .global(.finderSync), let finderController {
            return BrowserRefreshAction {
                await finderController.refresh()
            }
        }
        if session.selectedSource == .global(.recovery) {
            return BrowserRefreshAction {
                driveLibrary.backupsChanged()
                backupsRefreshToken += 1
                await activeBackupStore.reload()
            }
        }
        if case .account(let did, let destination) = session.selectedSource {
            switch destination {
            case .drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault, .teamDrives:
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
                    case .drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault:
                        if let account = accountStore.account(for: did) {
                            DriveAccountView(account: account, shared: destination == .sharedDrive, session: session,
                                             refreshToken: session.driveRefreshToken, library: driveLibrary, queue: activeTransferQueue)
                                .id(ObjectIdentifier(account.client))
                                .id(destination == .sharedDrive ? "shared|\(did)" : "drive|\(did)")
                        } else if let disconnected = accountStore.disconnectedAccount(for: did) {
                            if destination != .sharedDrive, destination != .syncAndVault, driveLibrary.hasOfflineReplica(for: disconnected.id) {
                                DisconnectedDriveWorkspaceView(
                                    disconnected: disconnected,
                                    session: session,
                                    refreshToken: session.driveRefreshToken,
                                    library: driveLibrary,
                                    queue: activeTransferQueue,
                                    onRetryRestore: { targetDID in
                                        await accountStore.retryRestore(did: targetDID)
                                    },
                                    onReconnect: { targetDID in
                                        try await accountStore.reconnect(did: targetDID)
                                    },
                                    onOpenAccountDetails: {
                                        session.goToLocation(.account(did: disconnected.id, destination: .serverAndAccount))
                                    }
                                )
                                .id("disconnected-drive|\(did)")
                            } else {
                                disconnectedAccountView(for: disconnected)
                                    .navigationTitle(
                                        destination == .sharedDrive ? "Shared with Me"
                                            : destination == .syncAndVault ? "Sync & Vault"
                                            : "My Drive"
                                    )
                            }
                        } else {
                            ContentUnavailableView("Account Disconnected", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                    case .teamDrives:
                        if let account = accountStore.account(for: did) {
                            TeamDrivesAccountView(account: account, session: session,
                                                  refreshToken: session.driveRefreshToken, library: driveLibrary, queue: activeTransferQueue)
                                .id(ObjectIdentifier(account.client))
                                .id(selectedSource)
                        } else if let disconnected = accountStore.disconnectedAccount(for: did) {
                            disconnectedAccountView(for: disconnected)
                                .navigationTitle("Team Drives")
                        } else {
                            ContentUnavailableView("Account Disconnected", systemImage: "person.crop.circle.badge.exclamationmark")
                        }
                    case .overview:
                        if accountStore.account(for: did) == nil,
                           let disconnected = accountStore.disconnectedAccount(for: did) {
                            disconnectedAccountView(for: disconnected)
                                .navigationTitle("Overview")
                        } else {
                            AccountOverviewView(
                                accountDID: did,
                                refreshToken: overviewRefreshToken,
                                onNavigate: { dest in
                                    session.selectSource(.account(did: did, destination: dest))
                                }
                            )
                        }
                    case .spaces:
                        if accountStore.account(for: did) == nil,
                           let disconnected = accountStore.disconnectedAccount(for: did) {
                            disconnectedAccountView(for: disconnected)
                                .navigationTitle("Spaces")
                        } else {
                            SpacesBrowserView(
                                accountDID: did,
                                pendingOpenSpaceURI: $session.pendingOpenSpaceURI,
                                refreshToken: spacesRefreshToken,
                                session: session
                            )
                        }
                    case .publicRecords, .publicBlobs:
                        repositoryContentView(
                            for: .connectedAccount(did: did),
                            selectedSource: .account(did: did, destination: destination),
                            owningAccount: accountStore.account(for: did)
                        )
                    case .privateAppState:
                        if accountStore.account(for: did) == nil,
                           let disconnected = accountStore.disconnectedAccount(for: did) {
                            disconnectedAccountView(for: disconnected)
                                .navigationTitle("Private App State")
                        } else {
                            PrivateAppStateView(
                                accountDID: did,
                                refreshToken: privateStateRefreshToken
                            )
                        }
                    case .backups:
                        DriveRecoveryView(
                            library: driveLibrary,
                            store: activeBackupStore,
                            queue: activeTransferQueue,
                            session: session,
                            onRegisterTransfer: registerBackupTransfer,
                            refreshToken: backupsRefreshToken,
                            tab: recoveryHubTabBinding,
                            accountDID: $session.recoveryAccountDID
                        )
                        .onAppear {
                            session.selectSource(.account(did: did, destination: .backups))
                        }
                    case .activity:
                        ActivityView(
                            transferQueue: activeTransferQueue,
                            accountScope: activityAccountScopeBinding
                        )
                        .onAppear {
                            session.selectSource(.account(did: did, destination: .activity))
                        }
                    case .serverAndAccount:
                        if accountStore.account(for: did) == nil,
                           let disconnected = accountStore.disconnectedAccount(for: did) {
                            disconnectedAccountView(for: disconnected)
                                .navigationTitle("Server & Account")
                        } else {
                            ServerAndAccountView(
                                accountDID: did,
                                refreshToken: serverAccountRefreshToken,
                                onReconnect: { targetDID in
                                    try await accountStore.reconnect(did: targetDID)
                                },
                                onRemoveAccount: { targetDID in
                                    await removeAccount(did: targetDID)
                                }
                            )
                        }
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
                            refreshToken: backupsRefreshToken,
                            tab: recoveryHubTabBinding,
                            accountDID: $session.recoveryAccountDID
                        )
                    case .localActivity:
                        ActivityView(
                            transferQueue: activeTransferQueue,
                            accountScope: activityAccountScopeBinding
                        )
                    case .finderSync:
                        DriveFinderSyncUtilityView(session: session)
                    case .openPublicRepository:
                        Color.clear
                            .onAppear {
                                session.isOpenPublicRepositorySheetPresented = true
                                session.selectSource(.global(.localDrive))
                            }
                    case .openSpace:
                        Color.clear
                            .onAppear {
                                session.isOpenSpaceSheetPresented = true
                                session.selectSource(.global(.localDrive))
                            }
                    case .addAccount:
                        Color.clear
                            .onAppear {
                                session.isAddAccountSheetPresented = true
                                session.selectSource(.global(.localDrive))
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
                .help("Toggle Inspector (⌘I / ⌥⌘I)")
                .disabled(!session.supportsInspector)
            }
        }
        .sheet(isPresented: $session.isAddAccountSheetPresented) {
            AddAccountView { did, destination in
                session.goToLocation(.account(did: did, destination: destination))
            }
            .environment(accountStore)
        }
        .sheet(isPresented: $session.isOpenPublicRepositorySheetPresented) {
            OpenPublicRepositorySheet(
                session: session,
                store: publicRepositoryStore,
                recentRepositoryStore: recentRepositoryStore
            )
        }
        .sheet(isPresented: $session.isOpenSpaceSheetPresented) {
            OpenSpaceByURISheet(
                onOpened: { accountDID, openedSpace in
                    session.isOpenSpaceSheetPresented = false
                    session.pendingOpenSpaceURI = openedSpace.ref.uriString()
                    session.selectSource(.account(did: accountDID, destination: .spaces))
                },
                onAddAccount: {
                    session.isOpenSpaceSheetPresented = false
                    session.isAddAccountSheetPresented = true
                }
            )
            .environment(accountStore)
        }
        .onChange(of: accountStore.accounts.map(\.id)) { oldIDs, newIDs in
            reconcileAfterAccountListChange(oldIDs: oldIDs, newIDs: newIDs)
        }
        .onChange(of: accountStore.disconnectedAccounts.map(\.id)) { oldIDs, newIDs in
            reconcileAfterAccountListChange(oldIDs: oldIDs, newIDs: newIDs)
        }
    }

    private func removeAccount(did targetDID: String) async {
        let queue = activeTransferQueue
        await accountStore.removeAccountSafely(did: targetDID) { accountDIDs in
            _ = await queue.markAccountsUnavailable(accountDIDs)
        }
        session.reconcileSelectedSourceAfterAccountRemoval(
            removedDID: targetDID,
            remainingAccountDIDs: accountStore.accounts.map(\.id),
            remainingDisconnectedDIDs: accountStore.disconnectedAccounts.map(\.id)
        )
    }

    private func reconcileAfterAccountListChange(oldIDs: [String], newIDs: [String]) {
        guard !Set(oldIDs).subtracting(newIDs).isEmpty else { return }
        session.reconcileSelectedSourceAfterAccountRemoval(
            remainingAccountDIDs: accountStore.accounts.map(\.id),
            remainingDisconnectedDIDs: accountStore.disconnectedAccounts.map(\.id)
        )
    }

    @ViewBuilder
    private func disconnectedAccountView(for disconnected: AccountStore.DisconnectedAccount) -> some View {
        DisconnectedAccountView(
            account: disconnected,
            onBrowseOfflineFiles: driveLibrary.hasOfflineReplica(for: disconnected.id) ? {
                session.goToLocation(.account(did: disconnected.id, destination: .drive))
            } : nil,
            onRetryRestore: { targetDID in
                await accountStore.retryRestore(did: targetDID)
            },
            onReconnect: { targetDID in
                try await accountStore.reconnect(did: targetDID)
            },
            onRemoveAccount: { targetDID in
                await removeAccount(did: targetDID)
            }
        )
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
}

private struct OpenSpaceByURISheet: View {
    @Environment(\.dismiss) private var dismiss
    let onOpened: (_ accountDID: String, _ space: SpaceItem) -> Void
    let onAddAccount: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Open Space by URI")
                    .font(.headline)
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            OpenSpaceDestinationView(
                onOpened: onOpened,
                onAddAccount: onAddAccount
            )
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 400)
    }
}

struct DisconnectedAccountView: View {
    let account: AccountStore.DisconnectedAccount
    var onBrowseOfflineFiles: (() -> Void)?
    let onRetryRestore: @MainActor (String) async -> Bool
    let onReconnect: @MainActor (String) async throws -> Void
    let onRemoveAccount: @MainActor (String) async throws -> Void

    @State private var isRetryingRestore = false
    @State private var isReconnecting = false
    @State private var isRemoving = false
    @State private var showingRemoveConfirmation = false
    @State private var actionFeedbackMessage: String?
    @State private var actionErrorMessage: String?
    @State private var copiedDID = false

    private var isBusy: Bool {
        isRetryingRestore || isReconnecting || isRemoving
    }

    private var displayHandle: String {
        let raw = account.handle.isEmpty ? account.id : account.handle
        if raw.hasPrefix("did:") || raw.hasPrefix("@") {
            return raw
        }
        return "@\(raw)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                statusBannerSection
                identitySection
                recoveryActionsSection
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .background(DriveTheme.workspaceCanvas)
        .confirmationDialog(
            "Remove from ATProtoDrive",
            isPresented: $showingRemoveConfirmation
        ) {
            Button("Remove from ATProtoDrive", role: .destructive) {
                performRemove()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(ServerAndAccountView.removeConfirmationMessage(
                for: account.handle.isEmpty ? account.id : account.handle
            ))
        }
    }

    private var statusBannerSection: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "person.crop.circle.badge.exclamationmark")
                .font(.title2)
                .foregroundStyle(DriveTheme.conflictAmber)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(displayHandle)
                        .font(.headline)
                    Text("Disconnected")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
                Text(account.reason.summaryTitle)
                    .font(.subheadline.weight(.medium))
                Text(account.reason.userDescription)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(DriveTheme.conflictAmber.opacity(0.08), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.25), lineWidth: 1)
        )
    }

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Saved Account Details")
                .font(.headline)
                .padding(.bottom, 8)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            keyValueRow(label: "Status") {
                Text("Disconnected — \(account.reason.summaryTitle)")
                    .font(.body.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
            }

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            keyValueRow(label: "Exact Account DID") {
                HStack(spacing: 6) {
                    Text(account.id)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Button {
                        PasteboardHelper.copyString(account.id)
                        copiedDID = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedDID = false
                        }
                    } label: {
                        Image(systemName: copiedDID ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(copiedDID ? DriveTheme.encryptedGreen : .secondary)
                    .help(copiedDID ? "Copied DID" : "Copy DID")
                    .accessibilityLabel(copiedDID ? "Copied DID" : "Copy DID")
                }
            }

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            keyValueRow(label: "Handle") {
                Text(account.handle.isEmpty ? "Unavailable" : account.handle)
                    .textSelection(.enabled)
            }

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            keyValueRow(label: "OAuth Mode") {
                Text(account.authMode == .cab ? "CAB Confidential" : "Public OAuth")
            }

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }

    private var recoveryActionsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Recovery Actions")
                .font(.headline)
                .padding(.bottom, 8)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            if let onBrowseOfflineFiles {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Browse Offline Files")
                            .font(.body.weight(.medium))
                        Text("Open the read-only local copy of My Drive on this Mac without signing in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        onBrowseOfflineFiles()
                    } label: {
                        Label("Browse Offline Files", systemImage: "icloud.slash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
                .frame(minHeight: 38)
                .padding(.vertical, 8)

                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Retry Restore")
                        .font(.body.weight(.medium))
                    Text("Reload the existing Keychain session without signing in through the browser.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if account.reason.isPotentiallyTransient {
                    Button {
                        performRetryRestore()
                    } label: {
                        retryRestoreButtonLabel
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                } else {
                    Button {
                        performRetryRestore()
                    } label: {
                        retryRestoreButtonLabel
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reconnect")
                        .font(.body.weight(.medium))
                    Text("Sign in again for this exact DID and resume Finder and Team Drive sync.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if account.reason.isPotentiallyTransient {
                    Button {
                        performReconnect()
                    } label: {
                        reconnectButtonLabel
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                } else {
                    Button {
                        performReconnect()
                    } label: {
                        reconnectButtonLabel
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Remove Account")
                        .font(.body.weight(.medium))
                    Text("Remove this account from ATProtoDrive and unmount its Finder drives.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button(role: .destructive) {
                    showingRemoveConfirmation = true
                } label: {
                    if isRemoving {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Removing…")
                        }
                    } else {
                        Label("Remove Account", systemImage: "minus.circle")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isBusy)
            }
            .frame(minHeight: 38)
            .padding(.vertical, 8)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            if let actionFeedbackMessage {
                Label(actionFeedbackMessage, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.encryptedGreen)
                    .padding(.top, 8)
            }

            if let actionErrorMessage {
                Label(actionErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .padding(.top, 8)
            }

            Text("Your mounted Finder domains and local offline files are preserved while this account is disconnected.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private var retryRestoreButtonLabel: some View {
        if isRetryingRestore {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Retrying…")
            }
        } else {
            Label("Retry Restore", systemImage: "arrow.clockwise")
        }
    }

    @ViewBuilder
    private var reconnectButtonLabel: some View {
        if isReconnecting {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Reconnecting…")
            }
        } else {
            Label("Reconnect", systemImage: "arrow.triangle.2.circlepath")
        }
    }

    private func performRetryRestore() {
        isRetryingRestore = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isRetryingRestore = false }
            let restored = await onRetryRestore(account.id)
            if restored {
                actionFeedbackMessage = "Restored \(displayHandle)."
            } else {
                actionErrorMessage = "Couldn’t restore the saved session. Try Reconnect to sign in again."
            }
        }
    }

    private func performReconnect() {
        isReconnecting = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isReconnecting = false }
            do {
                try await onReconnect(account.id)
                actionFeedbackMessage = "Reconnected \(displayHandle)."
            } catch DriveOAuthError.userCancelled {
                actionErrorMessage = "Reconnect was canceled."
            } catch {
                actionErrorMessage = "Reconnect failed: \(error.localizedDescription)"
            }
        }
    }

    private func performRemove() {
        isRemoving = true
        actionErrorMessage = nil
        actionFeedbackMessage = nil

        Task {
            defer { isRemoving = false }
            do {
                try await onRemoveAccount(account.id)
            } catch {
                actionErrorMessage = "Couldn’t remove account locally: \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder
    private func keyValueRow<Value: View>(
        label: String,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 170, alignment: .leading)

            value()

            Spacer(minLength: 0)
        }
        .frame(minHeight: 38)
        .padding(.vertical, 4)
    }
}
