import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Measure the detail pane, since the sidebar can be resized or hidden independently.
struct DriveInspectorLayout {
    static let fileMinimum: CGFloat = 380
    static let inspectorWidth: CGFloat = 264
    static let minInspectorWidth: CGFloat = 240
    static let maxInspectorWidth: CGFloat = 360
    let stacked: Bool
    let height: CGFloat?
    let width: CGFloat

    init(available: CGSize) {
        stacked = available.width < Self.fileMinimum + 1 + Self.inspectorWidth
        height = stacked ? min(320, available.height * 0.45) : nil
        width = Self.inspectorWidth
    }

    init(available: CGSize, preferredWidth: CGFloat) {
        stacked = available.width < Self.fileMinimum + 1 + Self.minInspectorWidth
        height = stacked ? min(320, available.height * 0.45) : nil
        let maxAllowed = available.width - 1 - Self.fileMinimum
        width = Self.clampWidth(preferredWidth, maxAllowed: maxAllowed)
    }

    static func clampWidth(_ proposed: CGFloat, maxAllowed: CGFloat = maxInspectorWidth) -> CGFloat {
        let upper = max(minInspectorWidth, min(maxInspectorWidth, maxAllowed))
        return min(max(proposed, minInspectorWidth), upper)
    }
}

enum DriveBannerRecovery: Equatable {
    case resolveConflicts
    case syncNow
    case openEncryption
    case refresh
    case saveToFinder
    case showStorageLens

    var title: String {
        switch self {
        case .resolveConflicts: "Resolve Conflicts…"
        case .syncNow: "Sync Now"
        case .openEncryption: "Encryption…"
        case .refresh: "Refresh"
        case .saveToFinder: "Save to Finder…"
        case .showStorageLens: "Storage"
        }
    }

    static func resolve(
        message: String,
        failed: Bool,
        hasOfflineConflict: Bool,
        hasOfflineStatus: Bool,
        hasAccount: Bool,
        hasSelection: Bool
    ) -> DriveBannerRecovery? {
        let lower = message.lowercased()
        if hasOfflineConflict || lower.contains("conflict") {
            return .resolveConflicts
        }
        if failed && hasOfflineStatus && (lower.contains("sync paused") || lower.contains("offline")) {
            return .syncNow
        }
        if failed && hasAccount && (lower.contains("encrypted") || lower.contains("recovery code") || lower.contains("unlock")) {
            return .openEncryption
        }
        if failed && lower.contains("storage is full") {
            return .showStorageLens
        }
        if failed && lower.contains("quick look") && hasSelection {
            return .saveToFinder
        }
        if failed {
            return .refresh
        }
        return nil
    }
}

struct DriveUnavailableView: View {
    let title: String
    let error: String
    let account: AccountStore.Account?
    let session: BrowserSession
    let onRetry: () -> Void

    @State private var statusModel = AccountStatusModel()

    private var missingCapabilitiesNote: String? {
        guard let account, let snapshot = statusModel.snapshot(for: account.id) else { return nil }
        let missing = snapshot.missingSpacesCapabilities
        guard !missing.isEmpty else { return nil }
        return "This account’s DID document is missing \(missing.joined(separator: " and ")), which My Drive requires for AT Protocol Spaces."
    }

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: "icloud.slash")
        } description: {
            VStack(spacing: 8) {
                if let missingCapabilitiesNote {
                    Text(missingCapabilitiesNote)
                        .foregroundStyle(.primary)
                }
                Text(error)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460)
        } actions: {
            HStack(spacing: 10) {
                if let account {
                    Button("Open Server & Account") {
                        session.goToLocation(.account(did: account.id, destination: .serverAndAccount))
                    }
                    .buttonStyle(.borderedProminent)
                }
                if session.selectedSource != .global(.localDrive) {
                    Button("Use On My Mac") {
                        session.goToLocation(.global(.localDrive))
                    }
                }
                Button("Try Again", action: onRetry)
            }
        }
        .task(id: account?.id) {
            guard let account else { return }
            await statusModel.load(account: account)
        }
    }
}

struct DriveWorkspace: View {
    @Bindable var session: BrowserSession
    let refreshToken: Int
    let onCatalogLoaded: (@MainActor (DriveCatalog) -> Void)?
    @State var model: DriveBrowser
    @Environment(AccountStore.self) var accounts
    @Environment(DriveFinderController.self) var finderController: DriveFinderController?
    @Environment(\.undoManager) private var undoManager
    @AppStorage("ATProtoDrive.showGrid") var grid = false
    @AppStorage("ATProtoDrive.inspectorWidth") private var inspectorWidth: Double = Double(DriveInspectorLayout.inspectorWidth)
    @AppStorage("ATProtoDrive.showRepresentedURL") private var showRepresentedURL = true
    @FocusState var searching: Bool
    @FocusState var filesFocused: Bool
    @State var dropTarget = false
    @State var compactControls = false
    @State var lastSelection: UUID?
    @State var selectionAnchor: UUID?
    @State var pasteboardChangeCount = NSPasteboard.general.changeCount
    @State var showTransfersPopover = false
    @State private var representedFinderURL: URL?
    @State private var setupRecoveryCode: LabyrinthRecoveryCode?
    @State private var setupChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var setupFirstAnswer = ""
    @State private var setupSecondAnswer = ""
    @State private var setupHasRecordedCard = false
    @State private var mountInFinderAfterSetup = true
    @State private var pendingOnboardingFinderMount = false
    @State var dismissedFinderApprovalStrip = false
    @State var onboardingFinderMountAttempted = false
    @State private var unlockCode = LabyrinthRecoveryCode()
    @State private var unlockValidationMessage: String?
    @State private var confirmsStartOver = false
    @State private var startOverProblem: String?
    @State private var stageRailWidth: CGFloat = 256
    @State private var stageExpanded = false

    init(session: BrowserSession, refreshToken: Int, storage: any DriveStorage,
         library: DriveLibrary, queue: TransferQueue, account: AccountStore.Account? = nil,
         readOnly: Bool = false, teamDrive: TeamDriveMetadata? = nil,
         onCatalogLoaded: (@MainActor (DriveCatalog) -> Void)? = nil) {
        self.init(session: session, refreshToken: refreshToken,
                  model: DriveBrowser(storage: storage, library: library, account: account, queue: queue, readOnly: readOnly, teamDrive: teamDrive),
                  onCatalogLoaded: onCatalogLoaded)
    }

    init(session: BrowserSession, refreshToken: Int, model: DriveBrowser,
         onCatalogLoaded: (@MainActor (DriveCatalog) -> Void)? = nil) {
        self.session = session
        self.refreshToken = refreshToken
        self.onCatalogLoaded = onCatalogLoaded
        _model = State(initialValue: model)
    }

    var location: String {
        if let team = model.teamDrive { return team.displayTitle }
        if model.readOnly { return "Shared with Me" }
        if model.account != nil { return "My Drive" }
        return model.library.isSample ? "On My Mac · Sample" : "On My Mac"
    }

    private var baseWindowSubtitle: String {
        model.teamDrive.map { $0.groupHandle ?? $0.groupDID }
            ?? model.account?.handle
            ?? (model.library.isSample ? "Temporary library" : "Local files")
    }

    private var windowChromeTitle: DriveWindowChromeTitle {
        if case .account(_, .syncAndVault) = session.selectedSource {
            return DriveWindowChromeTitle.resolve(
                location: "Sync & Vault",
                baseSubtitle: baseWindowSubtitle,
                sectionTitle: nil,
                folderName: nil,
                ancestorNames: []
            )
        }
        let folder = model.query.section == .files ? model.query.folder.flatMap { model.catalog.items[$0] } : nil
        let ancestors = folder.map { model.catalogIndex.ancestors(of: $0).map(\.name) } ?? []
        let sectionTitle = model.query.section == .files ? nil : model.query.section.rawValue
        return DriveWindowChromeTitle.resolve(
            location: location,
            baseSubtitle: baseWindowSubtitle,
            sectionTitle: sectionTitle,
            folderName: folder?.name,
            ancestorNames: ancestors
        )
    }

    private struct RepresentedURLKey: Hashable {
        let domainID: String?
        let folderID: UUID?
        let enabled: Bool
        let inFiles: Bool
    }

    private var representedURLKey: RepresentedURLKey {
        RepresentedURLKey(
            domainID: activeFinderDomainID,
            folderID: model.query.folder,
            enabled: showRepresentedURL && isMountedInFinder && isFinderDomainUserEnabled,
            inFiles: model.loaded && model.query.section == .files
        )
    }

    private var rootSection: DriveSection {
        if let section = DriveSection.allCases.first(where: { $0.localSource == session.selectedSource }) {
            return section
        }
        if case .account(_, let destination) = session.selectedSource,
           let section = DriveSection.allCases.first(where: { $0.accountDestination == destination }) {
            return section
        }
        return .files
    }

    private var currentSection: DriveSection {
        if let raw = session.path?.driveSection, let section = DriveSection(rawValue: raw) { return section }
        return rootSection
    }

    private var pendingTransitionAlertPresented: Binding<Bool> {
        Binding(
            get: { model.pendingStageTransition != nil },
            set: { if !$0 { model.cancelPendingStageTransition() } }
        )
    }

    private var sheetDialog: Binding<DriveDialog?> {
        Binding(
            get: {
                guard let dialog = model.dialog else { return nil }
                switch dialog {
                case .backup, .backupSelection, .openBackup, .recover:
                    return nil
                default:
                    return dialog
                }
            },
            set: { newValue in
                model.dialog = newValue
            }
        )
    }

    var body: some View {
        @Bindable var model = model
        workspaceWithStageHandlers
            .task(id: refreshToken) {
                await runInitialLoadTask()
            }
            .onChange(of: model.loaded ? model.catalog : nil, initial: true) { _, catalog in
                if let catalog {
                    session.reconcileDriveFolders(in: catalog)
                    onCatalogLoaded?(catalog)
                }
            }
            .onChange(of: session.path, initial: true) { previous, path in
                handleSessionPathChange(previous: previous, path: path)
            }
            .onChange(of: model.library.token(model.libraryKey)) {
                Task { await model.refreshIfNeeded() }
            }
            .onChange(of: model.dialog?.id) { _, dialog in
                if dialog == nil {
                    Task { await model.refreshIfNeeded() }
                    return
                }
                routeArchiveDialogIfNeeded()
            }
            .onChange(of: model.comparison?.id) { _, comparison in
                if comparison == nil { Task { await model.refreshIfNeeded() } }
            }
            .onChange(of: model.loaded) { _, loaded in
                if loaded {
                    clearTransientVaultBuffers()
                    syncLensWithSessionPath()
                    applyRequestedDriveLens()
                    applyPendingDriveAction()
                }
                syncSidebarDropTarget()
            }
            .onChange(of: model.vaultLocked) { _, _ in
                applyPendingDriveAction()
            }
            .onChange(of: session.requestedDriveLensToken) {
                applyRequestedDriveLens()
            }
            .onChange(of: session.pendingDriveActionToken) {
                applyPendingDriveAction()
            }
            .onChange(of: model.activeLens, initial: true) { _, lens in
                session.activeDriveLens = lens
            }
            .onChange(of: model.query.section) { _, _ in
                syncSidebarDropTarget()
            }
            .onChange(of: model.busy) { _, _ in
                syncSidebarDropTarget()
            }
            .onChange(of: model.canMutateActiveItems) { _, _ in
                syncSidebarDropTarget()
            }
            .onChange(of: session.selectedSource) { _, _ in
                syncSidebarDropTarget()
            }
            .onAppear {
                model.undoManager = undoManager
                syncSidebarDropTarget()
                registerStageHooks()
                syncLensWithSessionPath()
                applyRequestedDriveLens()
                applyPendingDriveAction()
            }
            .onChange(of: undoManager) { _, manager in
                model.undoManager = manager
            }
            .onDisappear {
                if session.activeDriveDropTarget?.windowID == model.windowID {
                    session.activeDriveDropTarget = nil
                }
                if session.navigationGuard?.ownerID == model.windowID {
                    session.navigationGuard = nil
                }
                session.unregisterDriveBrowser(ownerID: model.windowID)
                model.onOpenFolder = nil
                model.onConfirmNavigate = nil
                model.onSessionNavigation = nil
                if session.activeDriveLens != nil {
                    session.activeDriveLens = nil
                }
                clearTransientVaultBuffers()
                model.clearPreview()
                model.cancelPreview()
            }
            .confirmsDeletion(model, active: model.dialog == nil && !model.isShowingStorageLens)
            .sheet(item: sheetDialog) { dialog in
                if case .goToFolder = dialog {
                    DriveFolderPrompt(model: model, location: location) { folder in
                        model.dialog = nil
                        navigate(folder)
                    }
                } else {
                    DriveDialogView(dialog: dialog, model: model)
                }
            }
    }

    private func routeArchiveDialogIfNeeded() {
        guard let activeDialog = model.dialog else { return }
        switch activeDialog {
        case .backup:
            model.dialog = nil
            session.openArchiveSession(
                ActiveArchiveSession(
                    source: .drive(model.catalog, model.storage),
                    accounts: model.accounts,
                    originLabel: location
                )
            )
        case .backupSelection(let subset):
            model.dialog = nil
            session.openArchiveSession(
                ActiveArchiveSession(
                    source: .drive(subset, model.storage),
                    accounts: model.accounts,
                    isSelection: true,
                    originLabel: location
                )
            )
        case .openBackup(let item):
            model.dialog = nil
            if let version = item.current {
                session.openArchiveSession(
                    ActiveArchiveSession(
                        source: nil,
                        accounts: model.accounts,
                        attachment: .init(name: item.name, version: version, storage: model.storage),
                        originLabel: location
                    )
                )
            }
        case .recover:
            model.dialog = nil
            session.openArchiveSession(
                ActiveArchiveSession(
                    source: nil,
                    originLabel: location,
                    onRestoredFiles: { destination in
                        session.closeArchiveSession()
                        session.selectSource(destination)
                    }
                )
            )
        default:
            break
        }
    }

    @ViewBuilder
    private var workspaceWithStageHandlers: some View {
        @Bindable var model = model
        let chrome = windowChromeTitle
        splitContent
            .navigationTitle(chrome.title)
            .navigationSubtitle(chrome.subtitle)
            .background {
                DriveWindowRepresentedURLBridge(url: representedFinderURL)
            }
            .task(id: representedURLKey) {
                guard representedURLKey.enabled,
                      representedURLKey.inFiles,
                      let domainID = representedURLKey.domainID
                else {
                    representedFinderURL = nil
                    return
                }
                let resolved = await DriveFinderURLBridge.userVisibleURL(
                    using: finderController,
                    domainID: domainID,
                    itemID: representedURLKey.folderID
                )
                guard !Task.isCancelled else { return }
                representedFinderURL = resolved
            }
            .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
            .focusedSceneValue(\.folderBrowser, model.loaded && !model.hasModalOperation && model.dialog == nil && model.comparison == nil && model.activeLens == nil && model.preview == nil ? model : nil)
            .onChange(of: session.driveFindToken) { searching = true }
            .focusedSceneValue(\.enclosingFolderSession, canGoUp && model.activeLens == nil ? session : nil)
            .onChange(of: session.enclosingFolderToken) {
                guard canGoUp, let child = model.enclosingFolderChild else { return }
                navigate(child.parent, selecting: child.id)
            }
            .quickLookPreview($model.popOutPreview, in: model.popOutPreviewItems)
            .onChange(of: model.selection) { _, _ in
                guard model.activeLens == nil,
                      case .quickPreview(let current) = model.stage,
                      let selected = model.selected,
                      selected.id != current.id else { return }
                if selected.isFolder || selected.fileExtension == DriveArchive.fileExtension || model.canQuickLook(selected) {
                    model.openInlinePreview(for: selected)
                }
            }
            .onChange(of: model.hasActiveEditorStage) { _, active in
                if !active { Task { await model.refreshIfNeeded() } }
            }
            .onChange(of: model.setupRequired) { wasRequired, isRequired in
                guard wasRequired, !isRequired, pendingOnboardingFinderMount else { return }
                pendingOnboardingFinderMount = false
                guard !model.vaultLocked,
                      let account = model.account,
                      let controller = finderController,
                      !controller.isDisabled else { return }
                dismissedFinderApprovalStrip = false
                onboardingFinderMountAttempted = true
                Task { @MainActor in
                    await controller.setAccountFinderEnabled(true, account: account)
                }
            }
            .onChange(of: model.busy) { _, busy in
                if busy == nil, model.setupRequired {
                    pendingOnboardingFinderMount = false
                }
            }
            .alert(
                model.pendingStageTransition == .revertDraft ? "Revert unsaved changes?" : "Discard unsaved changes?",
                isPresented: pendingTransitionAlertPresented
            ) {
                if model.pendingStageTransition != .revertDraft,
                   let draft = model.stage?.draft, draft.canSave, !model.readOnly {
                    Button("Save & Continue") {
                        model.saveAndContinuePendingStageTransition()
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Button("Keep Editing", role: .cancel) {
                    model.cancelPendingStageTransition()
                }
                Button(
                    model.pendingStageTransition == .revertDraft ? "Revert Changes" : "Discard Changes",
                    role: .destructive
                ) {
                    model.discardAndContinuePendingStageTransition()
                }
            } message: {
                if model.pendingStageTransition == .revertDraft {
                    Text("Your unsaved edits will be replaced with the last saved version.")
                } else if let draft = model.stage?.draft {
                    Text(draft.item == nil
                         ? "This new document hasn’t been saved."
                         : "You have unsaved edits in \(draft.filename).")
                } else {
                    Text("The last saved version will stay unchanged.")
                }
            }
    }

    @ViewBuilder
    private var splitContent: some View {
        GeometryReader { proxy in
            let layout = DriveInspectorLayout(available: proxy.size, preferredWidth: CGFloat(inspectorWidth))
            let maxInspector = min(
                DriveInspectorLayout.maxInspectorWidth,
                max(DriveInspectorLayout.minInspectorWidth, proxy.size.width - 1 - DriveInspectorLayout.fileMinimum)
            )
            // Keep the same table, focus and inspector state as the split changes direction.
            let split = layout.stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            split {
                primaryPane
                    .frame(minWidth: DriveInspectorLayout.fileMinimum, maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChange(for: Bool.self) { $0.size.width < 640 } action: { compactControls = $0 }
                if session.isInspectorPresented, model.loaded, model.comparison == nil,
                   model.activeLens != .offlineSync, model.activeLens != .vault {
                    if layout.stacked {
                        Rectangle()
                            .fill(.separator)
                            .frame(height: 1)
                            .accessibilityHidden(true)
                    } else {
                        DriveInspectorDivider(
                            inspectorWidth: Binding(
                                get: { CGFloat(inspectorWidth) },
                                set: { inspectorWidth = Double($0) }
                            ),
                            minWidth: DriveInspectorLayout.minInspectorWidth,
                            maxWidth: maxInspector
                        )
                    }
                    DriveInspector(
                        model: model,
                        title: location,
                        layout: layout,
                        openFolder: open,
                        reveal: { item in
                            navigate(item.parent, selecting: item.id)
                        },
                        openAncestor: { folder in
                            navigate(folder)
                        },
                        saveToFinder: saveToFinder,
                        isMountedInFinder: isMountedInFinder,
                        finderSyncState: currentFinderIsPaused ? .paused : currentFinderSyncStatus?.state,
                        finderPendingCount: currentFinderSyncStatus?.pendingChangesCount ?? 0,
                        revealInFinder: { item in
                            revealInFinderOrSave([item.id])
                        },
                        openWithDefaultApp: openWithDefaultApp,
                        copyPath: { item in
                            copyPath(for: [item.id])
                        }
                    )
                    .frame(width: layout.stacked ? nil : layout.width, height: layout.height)
                }
            }
        }
    }

    @ViewBuilder
    private var primaryPane: some View {
        VStack(spacing: 0) {
            if model.loaded {
                if let comparison = model.comparison {
                    DriveComparisonCanvas(mode: comparison, location: location, model: model) {
                        model.closeComparison()
                        filesFocused = true
                    }
                } else if let activeLens = model.activeLens {
                    if let problem = model.workspaceProblem { banner(problem, failed: true) { model.clearError(for: .workspace) } }
                    if let notice = model.notice { banner(notice, failed: false) { model.notice = nil } }
                    switch activeLens {
                    case .offlineSync:
                        DriveOfflineSyncLensView(
                            model: model,
                            location: location,
                            selectLens: openWorkspaceLens,
                            close: {
                                closeWorkspaceLens()
                            },
                            reveal: { item in
                                model.closeLens()
                                navigate(item.parent, selecting: item.id)
                                filesFocused = true
                            }
                        )
                    case .vault:
                        DriveLabyrinthVaultLensView(
                            model: model,
                            location: location,
                            selectLens: openWorkspaceLens,
                            close: {
                                closeWorkspaceLens()
                            }
                        )
                    case .storage:
                        DriveStorageLensView(
                            model: model,
                            location: (model.readOnly && model.teamDrive == nil) ? "Shared copy" : location,
                            showLensSwitcher: model.supportsSyncAndVaultLenses || model.supportsVaultLens,
                            selectLens: openWorkspaceLens,
                            close: {
                                closeWorkspaceLens()
                            },
                            reveal: { item in
                                model.closeLens()
                                navigate(item.parent, selecting: item.id)
                                filesFocused = true
                            }
                        )
                    }
                    Divider()
                    statusBar
                } else {
                    fileToolbar
                    Divider()
                    if let problem = model.workspaceProblem { banner(problem, failed: true) { model.clearError(for: .workspace) } }
                    if model.rolledBack { repairBanner }
                    if let result = model.hiddenResult {
                        banner(result.title(in: model.catalogIndex, root: location), failed: false, result: result.target) {
                            model.dismissResult()
                        }
                    } else if let notice = model.notice {
                        banner(notice, failed: false) { model.notice = nil }
                    }
                    if let note = model.droppedNote { banner(note, failed: true) { Task { await model.dismissDropped() } } }
                    if let note = model.newerItemsNote { banner(note, failed: true, dismiss: nil) }
                    finderApprovalStrip
                    workspaceContent
                    Divider()
                    statusBar
                }
            } else if model.vaultLocked {
                unlockView
            } else if model.setupRequired {
                setup
            } else if model.rolledBack {
                unloadedRollbackRepairView
            } else if let error = model.workspaceProblem {
                DriveUnavailableView(
                    title: "Drive unavailable",
                    error: error,
                    account: model.account,
                    session: session,
                    onRetry: { Task { await model.load() } }
                )
            } else {
                ProgressView(model.waitingLabel ?? "Opening \(location)…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private var unloadedRollbackRepairView: some View {
        Group {
            if let plan = model.repairPlan {
                DriveComparisonCanvas(mode: .serverRollback(plan), location: location, model: model) {
                    Task { await model.load() }
                }
            } else if let error = model.workspaceProblem {
                ContentUnavailableView {
                    Label("Server Rollback Detected", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { model.planRepair(openComparison: false) }
                        .disabled(model.busy != nil)
                }
            } else {
                ProgressView(model.waitingLabel ?? "Comparing local history with server…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.rolledBack) {
            if model.repairPlan == nil && model.busy == nil {
                model.planRepair(openComparison: false)
            }
        }
    }

    private func openResolvedLens(_ lens: DriveWorkspaceLens) {
        guard model.loaded else { return }
        if lens == .storage
            || (lens == .offlineSync && model.supportsSyncAndVaultLenses)
            || (lens == .vault && model.supportsVaultLens) {
            if model.activeLens != lens {
                model.openLens(lens)
            }
        }
    }

    private func syncLensWithSessionPath() {
        guard model.loaded, let path = session.path, path.source == session.selectedSource else { return }
        if let lens = path.resolvedSyncAndVaultLens {
            openResolvedLens(lens)
        }
    }

    func openWorkspaceLens(_ lens: DriveWorkspaceLens) {
        if lens == .storage {
            model.openLens(.storage)
            return
        }
        if !model.readOnly, model.teamDrive == nil, let did = model.account?.id,
           (lens == .offlineSync && model.supportsSyncAndVaultLenses) || (lens == .vault && model.supportsVaultLens) {
            var target = BrowserPath(source: .account(did: did, destination: .syncAndVault))
            if lens == .vault {
                target.driveLens = DriveWorkspaceLens.vault.rawValue
            }
            if session.path == target {
                openResolvedLens(lens)
            } else {
                session.navigate(to: target)
            }
            return
        }
        model.openLens(lens)
    }

    func closeWorkspaceLens() {
        if case .account(let did, .syncAndVault) = session.selectedSource {
            session.goToLocation(.account(did: did, destination: .drive))
        } else {
            model.closeLens()
        }
        filesFocused = true
    }

    private func applyRequestedDriveLens() {
        guard model.loaded, let lens = session.requestedDriveLens else { return }
        session.requestedDriveLens = nil
        openResolvedLens(lens)
    }

    private func applyPendingDriveAction() {
        guard let pending = session.pendingDriveAction,
              pending.matchesWorkspace(
                  accountDID: model.account?.id,
                  readOnly: model.readOnly,
                  teamSpaceURI: model.teamDrive?.spaceURI
              )
        else { return }
        switch pending.kind {
        case .revealItem(let itemID, let preferredSection):
            guard model.loaded else { return }
            _ = session.consumePendingDriveAction(
                matchingAccountDID: model.account?.id,
                readOnly: model.readOnly,
                teamSpaceURI: model.teamDrive?.spaceURI
            )
            if let item = model.catalog.items[itemID] {
                if preferredSection != .files {
                    navigate(nil, section: preferredSection, selecting: item.id)
                } else if model.catalog.isTrashed(item) {
                    navigate(nil, section: .trash, selecting: item.id)
                } else {
                    navigate(item.parent, section: .files, selecting: item.id)
                }
            }
        case .openConflicts:
            guard model.loaded else { return }
            _ = session.consumePendingDriveAction(
                matchingAccountDID: model.account?.id,
                readOnly: model.readOnly,
                teamSpaceURI: model.teamDrive?.spaceURI
            )
            model.openOfflineConflicts()
        case .focusUnlock:
            if model.vaultLocked {
                _ = session.consumePendingDriveAction(
                    matchingAccountDID: model.account?.id,
                    readOnly: model.readOnly,
                    teamSpaceURI: model.teamDrive?.spaceURI
                )
            } else if model.loaded {
                _ = session.consumePendingDriveAction(
                    matchingAccountDID: model.account?.id,
                    readOnly: model.readOnly,
                    teamSpaceURI: model.teamDrive?.spaceURI
                )
                if model.supportsVaultLens {
                    openWorkspaceLens(.vault)
                }
            }
        }
    }

    private func runInitialLoadTask() async {
        if let finderController {
            let account = model.account
            let teamDrive = model.teamDrive
            model.isFinderMounted = { [weak finderController] in
                guard let finderController, !finderController.isDisabled else { return false }
                if let teamDrive {
                    return finderController.isTeamDriveMountedInFinder(teamDrive.spaceURI)
                }
                if let account {
                    return finderController.isAccountMountedInFinder(account.id)
                }
                return false
            }
            model.onUnmountFromFinder = { [weak finderController] in
                guard let finderController, !finderController.isDisabled else { return }
                if let teamDrive {
                    try await finderController.unmountTeamDriveForOfflineRemoval(drive: teamDrive)
                } else if let account {
                    try await finderController.unmountAccountForOfflineRemoval(account: account)
                }
            }
            model.onEvictFinderItems = { [weak finderController] itemIDs in
                guard let finderController, !finderController.isDisabled else { return }
                let domainID: String
                if let teamDrive {
                    domainID = finderController.domainID(forTeamSpaceURI: teamDrive.spaceURI)
                } else if let account {
                    domainID = finderController.domainID(for: account.id)
                } else {
                    return
                }
                await finderController.evictItemsInFinder(domainID: domainID, itemIDs: itemIDs)
            }
            model.onLocalChange = { [weak finderController] accountID in
                finderController?.notifyLocalChange(accountID: accountID)
            }
            model.onVaultUnlocked = { [weak finderController] accountID in
                guard let accountID else { return }
                Task { await finderController?.handleVaultUnlocked(did: accountID) }
            }
            model.onVaultLocked = { [weak finderController] accountID in
                guard let accountID else { return }
                await finderController?.handleVaultLocked(did: accountID)
            }
            model.onTeamLocalChange = { [weak finderController] spaceURI in
                finderController?.notifyLocalChange(teamSpaceURI: spaceURI)
            }
            model.onTeamVaultUnlocked = { [weak finderController] spaceURI in
                Task { await finderController?.handleVaultUnlocked(teamSpaceURI: spaceURI) }
            }
            model.onTeamVaultLocked = { [weak finderController] spaceURI in
                await finderController?.handleVaultLocked(teamSpaceURI: spaceURI)
            }
        }
        await model.load()
        #if DEBUG
        if !Task.isCancelled, model.loaded, model.library.isSample, model.account == nil,
           let destination = model.library.sampleDocument,
           let brief = model.visible.first(where: { $0.name == "Project brief.txt" }) {
            model.library.sampleDocument = nil
            model.selection = [brief.id]
            switch destination {
            case .editor:
                model.edit(brief)
            case .move:
                model.movePopoverPresented = true
            case .inspector, .comparison:
                session.isInspectorPresented = true
                if destination == .comparison { model.dialog = .compare(brief) }
            }
        }
        #endif
    }

    private func handleSessionPathChange(previous: BrowserPath?, path: BrowserPath?) {
        guard let path, path.source.isDrive, path.source == session.selectedSource else { return }
        if let targetLens = path.resolvedSyncAndVaultLens {
            if model.loaded {
                openResolvedLens(targetLens)
            }
            return
        }
        if previous != nil && previous != path && model.activeLens != nil {
            model.closeLens()
        }
        // A catalog repair already updated the query. Navigating again would
        // discard the search, filters and sort that led to the deletion.
        if model.loaded, let previous, let folder = previous.driveFolder,
           previous.driveRootAfterRemoval == path, (try? model.catalog.folder(folder)) == nil,
           model.query.folder == nil { return }
        model.navigate(to: path.driveFolder, section: currentSection, selecting: path.driveSelection)
        if model.loaded, path.driveFolder != model.query.folder {
            session.reconcileDriveFolders(in: model.catalog)
        }
    }

    private func clearTransientVaultBuffers() {
        unlockCode.clear()
        unlockValidationMessage = nil
        setupRecoveryCode = nil
        setupChallenge = nil
        setupFirstAnswer = ""
        setupSecondAnswer = ""
        setupHasRecordedCard = false
    }

    private func prepareSetupRecoveryCode() {
        guard setupRecoveryCode == nil else { return }
        do {
            let raw = try DriveSpaceCipher.generateRecoveryCode()
            guard let parsed = LabyrinthRecoveryCode.parse(raw),
                  let challenge = LabyrinthRecoveryVerificationChallenge(code: parsed)
            else {
                model.recordError(DriveBrowser.describe(DriveError.invalidCode), in: .workspace)
                return
            }
            setupRecoveryCode = parsed
            setupChallenge = challenge
            setupFirstAnswer = ""
            setupSecondAnswer = ""
            setupHasRecordedCard = false
        } catch {
            model.recordError(DriveBrowser.describe(error), in: .workspace)
        }
    }

    private var canCreateEncryptedSetup: Bool {
        guard let challenge = setupChallenge, setupRecoveryCode != nil else { return false }
        return setupHasRecordedCard && challenge.isSatisfied(first: setupFirstAnswer, second: setupSecondAnswer)
    }

    private func submitUnlock() {
        guard unlockCode.isValid, model.busy == nil else { return }
        unlockValidationMessage = nil
        let canonical = unlockCode.canonicalV2Code
        model.unlockVault(recoveryCode: canonical)
    }

    private func importRecoveryFileForUnlock() {
        guard let result = LabyrinthRecoveryFileImporter.importRecoveryCard() else { return }
        switch result {
        case .success(let card):
            unlockCode = card.code
            unlockValidationMessage = card.mismatch(with: model.recoveryCardDestination)
            model.clearError(for: .workspace)
        case .failure(let error):
            unlockValidationMessage = error.message
        }
    }

    private func submitEncryptedSetup() {
        guard let code = setupRecoveryCode, canCreateEncryptedSetup, model.busy == nil else { return }
        let canonical = code.canonicalV2Code
        if model.teamDrive != nil {
            pendingOnboardingFinderMount = false
            model.initializeTeamVault(recoveryCode: canonical)
        } else {
            pendingOnboardingFinderMount = mountInFinderAfterSetup
                && model.account != nil
                && finderController?.isDisabled == false
            model.createPersonal(recoveryCode: canonical)
        }
    }

    private var unlockView: some View {
        let isTeam = model.teamDrive != nil
        return GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 14) {
                        LabyrinthVaultEmblem()
                        VStack(spacing: 6) {
                            Text(isTeam ? "Unlock \(location)" : "Unlock My Drive")
                                .font(.title2.bold())
                            Text(isTeam
                                 ? "This Team Shared Drive is end-to-end encrypted on this Mac with Labyrinth."
                                 : "This personal Space is end-to-end encrypted on this Mac with Labyrinth.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 380)
                        }
                    }

                    LabyrinthRecoveryCodeField(
                        code: $unlockCode,
                        validationMessage: $unlockValidationMessage,
                        disabled: model.busy != nil,
                        onSubmitComplete: submitUnlock
                    )

                    if let error = model.workspaceProblem {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 14) {
                        if let label = model.busy {
                            ProgressView(label).controlSize(.small)
                        } else {
                            HStack(spacing: 12) {
                                Button("Import Recovery File") {
                                    importRecoveryFileForUnlock()
                                }
                                Spacer(minLength: 0)
                                Button(isTeam ? "Unlock Team Drive" : "Unlock My Drive") {
                                    submitUnlock()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!unlockCode.isValid)
                            }
                            Button("Refresh") {
                                Task { await model.load() }
                            }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            if model.canStartOver {
                                Button("Lost your recovery code? Start Over…") {
                                    startOverProblem = nil
                                    confirmsStartOver = true
                                }
                                    .buttonStyle(.link)
                                    .font(.callout)
                            }
                        }
                    }
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 24)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $confirmsStartOver) {
            DriveStartOverSheet(
                handle: model.account.map { $0.handle.isEmpty ? $0.id : $0.handle } ?? "",
                busy: model.hasModalOperation,
                problem: startOverProblem,
                cancel: { confirmsStartOver = false },
                confirm: {
                    startOverProblem = nil
                    Task {
                        if await model.startOver() { confirmsStartOver = false } else { startOverProblem = model.workspaceProblem }
                    }
                }
            )
        }
        .onDisappear { clearTransientVaultBuffers() }
    }

    @ViewBuilder
    private var setup: some View {
        let team = model.teamDrive
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 14) {
                        LabyrinthVaultEmblem(
                            systemImage: "lock.shield.fill",
                            accent: .indigo
                        )
                        VStack(spacing: 6) {
                            Text(team != nil ? "Initialize Labyrinth Vault" : "Set up My Drive")
                                .font(.title2.bold())
                            Text(
                                team.map {
                                    "“\($0.displayTitle)” is governed by Atmosphere Group \($0.groupDisplayName) (\($0.groupDID)). Initialize its Labyrinth encryption vault to start storing files."
                                } ?? "Create a personal Space for \(model.account?.handle ?? "your account"). Only this account can open it through Drive."
                            )
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 400)
                        }
                    }

                    Text(
                        team != nil
                            ? "Every file, folder name, version, and index revision is encrypted on this Mac before upload. Share the 40-character recovery code with authorized team members via a separate secure channel."
                            : "Files, folder names and versions are encrypted on this Mac before they are uploaded. You need a recovery code to open your drive on another device. If you lose the code and this Mac, nobody can recover your files."
                    )
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if let code = setupRecoveryCode, let challenge = setupChallenge {
                        LabyrinthRecoveryCardView(
                            code: code,
                            challenge: challenge,
                            accountHandle: team?.groupHandle ?? model.account?.handle,
                            spaceURI: team?.spaceURI,
                            firstAnswer: $setupFirstAnswer,
                            secondAnswer: $setupSecondAnswer,
                            hasRecordedCard: $setupHasRecordedCard,
                            disabled: model.busy != nil
                        )
                    }

                    if team == nil {
                        if let finderController, !finderController.isDisabled, model.account != nil {
                            DriveHairline(.horizontal)
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Mount in Finder after setup")
                                        .font(.callout.weight(.semibold))
                                    Text("Add My Drive to Finder’s sidebar and enable background sync.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Toggle("Mount in Finder after setup", isOn: $mountInFinderAfterSetup)
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.small)
                                    .disabled(model.busy != nil)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Text("Local files stay on this Mac until you choose to copy them.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let error = model.workspaceProblem {
                        Text(error)
                            .font(.callout)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(spacing: 12) {
                        if let label = model.busyLabel {
                            ProgressView(label).controlSize(.small)
                        } else {
                            if setupRecoveryCode != nil {
                                Button(team != nil ? "Initialize Encrypted Vault" : "Create My Drive") {
                                    submitEncryptedSetup()
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(!canCreateEncryptedSetup)
                            } else {
                                Button("Generate Recovery Code") {
                                    prepareSetupRecoveryCode()
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            Button("Refresh") {
                                Task { await model.load() }
                            }
                            .buttonStyle(.plain)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            prepareSetupRecoveryCode()
        }
        .onDisappear { clearTransientVaultBuffers() }
    }

    private func banner(_ message: String, failed: Bool, result: DriveItem? = nil, dismiss: (() -> Void)?) -> some View {
        let recovery = result == nil ? DriveBannerRecovery.resolve(
            message: message,
            failed: failed,
            hasOfflineConflict: model.offlineConflict,
            hasOfflineStatus: model.offlineStatus != nil,
            hasAccount: model.account != nil,
            hasSelection: !model.selection.isEmpty
        ) : nil
        return HStack(spacing: 10) {
            Image(systemName: failed ? "exclamationmark.circle" : "checkmark.circle.fill")
                .foregroundStyle(failed ? Color.orange : Color.green)
            if let result {
                VStack(alignment: .leading, spacing: 2) {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).truncationMode(.middle).help(message)
                    Text(result.name).lineLimit(1).truncationMode(.middle).help(result.name)
                }
                Spacer(minLength: 0)
                Button("Show in Folder") {
                    guard let item = model.hiddenResult?.target, item.id == result.id else { return }
                    searching = false
                    model.dismissResult()
                    navigate(item.parent, selecting: item.id)
                }
                .fixedSize()
                .help("Show \(result.name) in its folder")
            } else {
                Text(message).textSelection(.enabled).lineLimit(3)
                Spacer(minLength: 0)
                if let recovery {
                    Button(recovery.title) {
                        performBannerRecovery(recovery)
                    }
                    .fixedSize()
                }
            }
            if let dismiss {
                Button("Dismiss", systemImage: "xmark", action: dismiss)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private var repairBanner: some View {
        HStack {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
            Text("Your server has an older copy of this drive. "
                + (model.offlineStatus == nil ? "Changes can't be saved until it is repaired." : "Syncing is paused. Your offline copy hasn't changed."))
                .lineLimit(3)
            Spacer()
            Button("Repair…") { model.openServerRollbackRepair() }.disabled(model.busy != nil)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private func performBannerRecovery(_ recovery: DriveBannerRecovery) {
        switch recovery {
        case .resolveConflicts:
            model.openOfflineConflicts()
        case .syncNow:
            model.sync()
        case .openEncryption:
            openWorkspaceLens(.vault)
        case .refresh:
            Task { await model.load() }
        case .saveToFinder:
            saveToFinder()
        case .showStorageLens:
            model.showUsage()
        }
    }

    private func syncSidebarDropTarget() {
        guard model.loaded, let source = session.selectedSource, source.isDrive else {
            if session.activeDriveDropTarget?.windowID == model.windowID {
                session.activeDriveDropTarget = nil
            }
            return
        }
        let target = DriveSidebarDropTarget(
            windowID: model.windowID,
            source: source,
            readOnly: model.readOnly,
            inTrash: model.query.section == .trash,
            isBusy: model.hasModalOperation,
            isLoaded: model.loaded,
            accountDID: model.account?.id,
            handleDragDrop: { destination, payload in
                guard model.canMutateActiveItems, !payload.ids.isEmpty else { return false }
                switch destination {
                case .global(.localDrive):
                    guard model.account == nil && model.teamDrive == nil else { return false }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: nil, on: model)
                case .global(.localStarred):
                    guard model.account == nil && model.teamDrive == nil else { return false }
                    if payload.driveIdentity == model.driveIdentity {
                        model.setStarred(payload.ids, value: true)
                        DriveDragCoordinator.shared.removeSession(for: payload.token)
                        return true
                    }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: nil, on: model, starCopied: true)
                case .global(.localTrash):
                    guard model.account == nil && model.teamDrive == nil,
                          payload.driveIdentity == model.driveIdentity else { return false }
                    model.trashItems(payload.ids)
                    DriveDragCoordinator.shared.removeSession(for: payload.token)
                    return true
                case .account(let did, .drive):
                    guard model.account?.id == did && model.teamDrive == nil else { return false }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: nil, on: model)
                case .account(let did, .driveStarred):
                    guard model.account?.id == did && model.teamDrive == nil else { return false }
                    if payload.driveIdentity == model.driveIdentity {
                        model.setStarred(payload.ids, value: true)
                        DriveDragCoordinator.shared.removeSession(for: payload.token)
                        return true
                    }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: nil, on: model, starCopied: true)
                case .account(let did, .driveTrash):
                    guard model.account?.id == did && model.teamDrive == nil,
                          payload.driveIdentity == model.driveIdentity else { return false }
                    model.trashItems(payload.ids)
                    DriveDragCoordinator.shared.removeSession(for: payload.token)
                    return true
                case .account(let did, .teamDrives):
                    guard model.account?.id == did && model.teamDrive != nil else { return false }
                    return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: nil, on: model)
                default:
                    return false
                }
            },
            handleFileDrop: { destination, urls in
                guard model.canMutateActiveItems, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                switch destination {
                case .global(.localDrive):
                    guard model.account == nil && model.teamDrive == nil else { return false }
                    model.importFiles(urls, intoFolder: nil, allowFromAnySection: true)
                    return true
                case .global(.localStarred):
                    guard model.account == nil && model.teamDrive == nil else { return false }
                    model.importFiles(urls, intoFolder: nil, starImported: true, allowFromAnySection: true)
                    return true
                case .account(let did, .drive):
                    guard model.account?.id == did && model.teamDrive == nil else { return false }
                    model.importFiles(urls, intoFolder: nil, allowFromAnySection: true)
                    return true
                case .account(let did, .driveStarred):
                    guard model.account?.id == did && model.teamDrive == nil else { return false }
                    model.importFiles(urls, intoFolder: nil, starImported: true, allowFromAnySection: true)
                    return true
                case .account(let did, .teamDrives):
                    guard model.account?.id == did && model.teamDrive != nil else { return false }
                    model.importFiles(urls, intoFolder: nil, allowFromAnySection: true)
                    return true
                default:
                    return false
                }
            }
        )
        session.activeDriveDropTarget = target
    }

    private var fileToolbar: some View {
        @Bindable var model = model
        return VStack(spacing: 12) {
            HStack(spacing: compactControls ? 6 : 10) {
                if !model.readOnly {
                    Menu {
                        Button("New Folder…", systemImage: "folder.badge.plus") { model.dialog = .newFolder }
                        if !model.selection.isEmpty {
                            Button("New Folder with Selection…", systemImage: "folder.badge.plus") {
                                model.prepareGroup(model.selection)
                            }
                        }
                        Button("Text Document…", systemImage: "doc.badge.plus") { model.requestNewTextDocument() }
                    } label: {
                        toolbarLabel("New", symbol: "plus")
                    }
                    .menuStyle(.button).buttonStyle(.borderedProminent).help("Create a folder or text document")
                    .fixedSize().disabled(!model.canAdd)
                    Menu {
                        Button(model.account == nil ? "Import Copies…" : "Upload Copies…", systemImage: "arrow.up.doc") { chooseFiles() }
                            .keyboardShortcut("u", modifiers: .command)
                        Button("Update from Finder…", systemImage: "arrow.triangle.2.circlepath") { chooseFiles(compare: true) }
                            .keyboardShortcut("u", modifiers: [.command, .option])
                    } label: {
                        toolbarLabel(model.account == nil ? "Import" : "Upload", symbol: "arrow.up.doc")
                    } primaryAction: {
                        chooseFiles()
                    }
                    // AppKit caches the split button's initial icon-only width during window restoration.
                    .menuStyle(.button)
                    .id(compactControls)
                    .frame(width: compactControls ? 50 : 114)
                    .disabled(!model.canAdd)
                    .help("Choose files or folders (⌘U). Use the arrow to compare changes with Finder (⌥⌘U).")
                }
                Menu {
                    Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(model.selection) }
                        .disabled(model.selection.isEmpty || model.query.section == .trash)
                    Button("Create Encrypted Backup…", systemImage: "lock.shield") { model.dialog = .backup }
                    Button("Verify or Restore…", systemImage: "arrow.counterclockwise") { model.dialog = .recover }
                } label: {
                    toolbarLabel("Encrypted Archive", symbol: "lock.shield")
                }
                .menuStyle(.button).fixedSize().help("Create, verify or restore an encrypted .atdlock archive")
                .disabled(model.hasModalOperation || model.isPreparingBackup)
                if model.supportsSyncAndVaultLenses {
                    Button {
                        openWorkspaceLens(.offlineSync)
                    } label: {
                        toolbarLabel("Sync & Vault", symbol: model.isEncrypted ? "lock.icloud" : "icloud")
                    }
                    .fixedSize()
                    .disabled(model.hasModalOperation)
                    .help("Open inline Offline Sync and Labyrinth Vault workspace")
                } else if model.supportsVaultLens {
                    Button {
                        openWorkspaceLens(.vault)
                    } label: {
                        toolbarLabel("Vault", symbol: "lock.shield.fill")
                    }
                    .fixedSize()
                    .disabled(model.hasModalOperation)
                    .help("Open Labyrinth Vault status and local lock controls")
                }
                Spacer(minLength: 0)
                if model.teamDrive != nil, !model.readOnly {
                    Picker("Show", selection: Binding(get: { model.query.section }, set: { navigate(nil, section: $0) })) {
                        ForEach(DriveSection.allCases) { section in
                            Label(section.rawValue, systemImage: section.icon).tag(section)
                        }
                    }
                    .labelsHidden().frame(width: compactControls ? 82 : 108)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(searchPrompt, text: $model.searchText)
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityHint("Press Down Arrow to select the first result.")
                        .onKeyPress(.downArrow, phases: .down) { press in
                            guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                                  !session.isLocationPickerPresented,
                                  (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                                  let id = model.selectFirstSearchResult() else { return .ignored }
                            lastSelection = id
                            selectionAnchor = id
                            searching = false
                            filesFocused = true
                            return .handled
                        }
                        .onExitCommand { model.clearSearch(); searching = false }
                    if !model.searchText.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { model.clearSearch() }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6).padding(.horizontal, 9)
                .frame(minWidth: 100, idealWidth: 212, maxWidth: 260)
                .background(.quaternary.opacity(0.65), in: .capsule)
                .overlay(Capsule().strokeBorder(searching ? Color.accentColor : .clear, lineWidth: 2))
            }
            .controlSize(compactControls ? .small : .regular)
            HStack(spacing: 8) {
                if !model.query.term.isEmpty, model.query.section == .files,
                   let id = model.query.folder, let folder = model.catalog.items[id] {
                    Picker("Search scope", selection: $model.query.searchInFolder) {
                        Text("All files").tag(false)
                        Text(compactControls ? "This folder" : folder.name).lineLimit(1).truncationMode(.middle).tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 240)
                    .help("Search all files or just “\(folder.name)” and its subfolders")
                } else {
                    breadcrumbs
                }
                Spacer(minLength: 4)
                if !model.selection.isEmpty {
                    if !compactControls && model.query.section != .trash {
                        if !model.readOnly {
                            Button("Move to…", systemImage: "folder") { model.movePopoverPresented = true }
                                .labelStyle(.iconOnly)
                                .help("Move selected items to another folder")
                        }
                        Button("Save to Finder", systemImage: "square.and.arrow.down") { saveToFinder() }
                            .labelStyle(.iconOnly)
                            .help("Save selected items to Finder")
                    }
                    Menu { actions(model.selection) } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .accessibilityLabel("Selection actions")
                        .popover(isPresented: $model.movePopoverPresented, arrowEdge: .bottom) {
                            DriveMoveTreePopover(model: model, selection: model.selection) {
                                model.movePopoverPresented = false
                            }
                        }
                }
                if model.query.section == .trash, model.canDelete {
                    Button("Empty Trash…", systemImage: "trash") { model.deletion = model.trashDeletion }
                        .disabled(model.trashCount == 0 || model.hasModalOperation)
                }
                Menu {
                    Picker("Type", selection: $model.query.filter) {
                        ForEach(DriveFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Filter", selection: $model.query.criterion) {
                        ForEach(DriveCriterion.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if model.query.hasFilters {
                        Button("Clear Filters", systemImage: "xmark.circle") { model.query.clearFilters() }
                    }
                    Divider()
                    Picker("Sort by", selection: $model.query.sort) {
                        ForEach(DriveSort.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Button(model.query.ascending ? "Sort Descending" : "Sort Ascending",
                           systemImage: model.query.ascending ? "arrow.down" : "arrow.up") {
                        model.query.ascending.toggle()
                    }
                } label: {
                    toolbarLabel("Sort & Filter", symbol: model.query.hasFilters
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Sort and filter files")
                if model.isRemoteOnlyStorage && !model.vaultLocked {
                    Button {
                        model.fetchRemoteThumbnails.toggle()
                    } label: {
                        toolbarLabel(
                            model.fetchRemoteThumbnails ? "Previews On" : "Load Previews",
                            symbol: model.fetchRemoteThumbnails ? "photo.fill" : "photo"
                        )
                    }
                    .help(
                        model.fetchRemoteThumbnails
                            ? "Stop fetching cloud thumbnails automatically"
                            : "Fetch thumbnails for files in this remote drive"
                    )
                }
                Picker("Layout", selection: $grid) {
                    Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
                    Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Grid")
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 68)
            }
            .buttonStyle(.borderless)
            if model.query.hasFilters {
                HStack(spacing: 8) {
                    Text("Filters").font(.callout).foregroundStyle(.secondary)
                    if model.query.filter != .all {
                        filterChip(model.query.filter.rawValue) { model.query.filter = .all }
                    }
                    if model.query.criterion != .any {
                        filterChip(model.query.criterion.rawValue) { model.query.criterion = .any }
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
    }

    @ViewBuilder
    private func toolbarLabel(_ title: String, symbol: String) -> some View {
        if compactControls {
            Label(title, systemImage: symbol).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: symbol)
        }
    }

    private var searchPrompt: String {
        if model.query.section != .files { return "Search \(model.query.section.rawValue)" }
        return model.query.searchInFolder && model.query.folder != nil ? "Search this folder" : "Search all files"
    }

    private func filterChip(_ title: String, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 5) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.callout).padding(.horizontal, 8).padding(.vertical, 3)
            .background(.tint.opacity(0.12), in: .capsule)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Remove \(title) filter")
        .help("Remove \(title) filter")
    }

    private var canGoUp: Bool {
        !searching && model.inlineRename == nil && !session.isLocationPickerPresented && model.enclosingFolderChild != nil
    }

    private func followBreadcrumb(_ folder: UUID?) {
        navigate(folder, selecting: model.breadcrumbChild(of: folder))
    }

    private var breadcrumbs: some View {
        let dropState = model.dropState
        return HStack(spacing: 6) {
            DriveBreadcrumbDropSegment(
                title: (model.readOnly && model.teamDrive == nil) ? "Shared copy" : location,
                targetFolder: nil,
                font: .headline,
                isDropEnabled: DriveDropPolicy.canDropOnBreadcrumb(
                    dropState,
                    targetFolder: nil,
                    currentFolder: model.query.folder
                ),
                model: model
            ) {
                followBreadcrumb(nil)
            }
            if !model.query.term.isEmpty {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(model.query.section == .files ? "Search results" : "Search in \(model.query.section.rawValue)").lineLimit(1)
            } else if model.query.section != .files {
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(model.query.section.rawValue).fontWeight(.medium)
            } else if let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) {
                let chain = model.catalogIndex.ancestors(of: folder)
                if chain.count > 2 {
                    Menu("…") {
                        ForEach(chain.dropLast(2)) { parent in Button(parent.name) { followBreadcrumb(parent.id) } }
                    }
                    .fixedSize()
                    .accessibilityLabel("Parent folders")
                }
                ForEach(chain.suffix(2)) { parent in
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    DriveBreadcrumbDropSegment(
                        title: parent.name,
                        targetFolder: parent.id,
                        font: .body,
                        isDropEnabled: DriveDropPolicy.canDropOnBreadcrumb(
                            dropState,
                            targetFolder: parent.id,
                            currentFolder: model.query.folder
                        ),
                        model: model
                    ) {
                        followBreadcrumb(parent.id)
                    }
                }
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                Text(folder.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private var workspaceContent: some View {
        if let stage = model.stage {
            GeometryReader { geo in
                let minRail: CGFloat = 240
                let minStage: CGFloat = 420
                let canSplit = geo.size.width >= minRail + 1 + minStage
                let showRail = canSplit && !stageExpanded
                let maxRail = max(minRail, geo.size.width - 1 - minStage)
                let clampedRail = min(max(stageRailWidth, minRail), maxRail)

                HStack(spacing: 0) {
                    if showRail {
                        DriveCompactFileRail(
                            model: model,
                            items: model.visible,
                            onSelect: model.requestRailSelect,
                            onOpen: model.requestRailOpen,
                            onSpace: model.requestRailSpace,
                            contextActions: actions
                        )
                        .frame(width: clampedRail)
                        .frame(maxHeight: .infinity)

                        DriveSplitDivider(
                            railWidth: $stageRailWidth,
                            minRailWidth: minRail,
                            maxRailWidth: maxRail
                        )
                    }

                    stageView(stage)
                        .frame(minWidth: showRail ? minStage : 0, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            itemsArea
        }
    }

    @ViewBuilder
    private func stageView(_ stage: DriveWorkspaceStage) -> some View {
        switch stage {
        case .document(let draft):
            DriveDocumentStudio(
                model: model,
                draft: draft,
                isExpanded: $stageExpanded,
                onClose: model.requestCloseStage
            )
            .id(ObjectIdentifier(draft))
        case .quickPreview(let item):
            DriveQuickPreviewStage(
                model: model,
                item: item,
                isExpanded: $stageExpanded,
                onOpenFolder: { folder in
                    model.closeStage()
                    navigate(folder.id)
                },
                onClose: {
                    model.closeStage()
                }
            )
        }
    }

    private func registerStageHooks() {
        let session = self.session
        let model = self.model
        model.onOpenFolder = { folder in
            navigate(folder.id)
        }
        model.onConfirmNavigate = { [weak model, weak session] folder, section, id in
            guard let model, let session else { return }
            Self.applyWorkspaceNavigate(folder, section: section, selecting: id, model: model, session: session)
        }
        model.onSessionNavigation = { [weak session] transition in
            session?.performNavigation(transition)
        }
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: model.windowID) { [weak model] transition in
            guard let model else { return true }
            return model.requestSessionNavigation(transition)
        }
        session.registerDriveBrowser(model)
    }

    func navigate(_ folder: UUID?, section: DriveSection = .files, selecting id: UUID? = nil) {
        if model.stage?.isDirty == true {
            model.navigate(to: folder, section: section, selecting: id)
            return
        }
        // Both Enclosing Folder and Show in Folder replace the search table.
        // Release focus so the new row can receive subsequent arrow keys.
        if id != nil && section == .files && !grid && model.query.showsLocation { filesFocused = false }
        Self.applyWorkspaceNavigate(folder, section: section, selecting: id, model: model, session: session)
    }

    static func applyWorkspaceNavigate(
        _ folder: UUID?,
        section: DriveSection = .files,
        selecting id: UUID? = nil,
        model: DriveBrowser,
        session: BrowserSession
    ) {
        guard var source = session.selectedSource else { return }
        if model.account == nil {
            source = section.localSource
        } else if !model.readOnly, model.teamDrive == nil, let did = model.account?.id {
            source = section.accountSource(for: did)
        }
        var path = BrowserPath(source: source)
        if model.readOnly { path.driveShareURI = session.path?.driveShareURI }
        if let team = model.teamDrive { path.driveTeamSpaceURI = team.spaceURI }
        path.driveFolder = folder
        path.driveSelection = id
        path.driveSection = section.rawValue
        if session.path == path {
            // An existing destination can still have a search or filter to clear.
            model.navigate(to: folder, section: section, selecting: id)
        } else {
            session.navigate(to: path)
        }
    }
}

private struct DriveBreadcrumbDropSegment: View {
    let title: String
    let targetFolder: UUID?
    let font: Font
    let isDropEnabled: Bool
    let model: DriveBrowser
    let action: () -> Void
    @State private var isInternalTargeted = false
    @State private var isURLTargeted = false

    private var isHighlighted: Bool {
        isDropEnabled && (isInternalTargeted || isURLTargeted)
    }

    var body: some View {
        Button(title, action: action)
            .lineLimit(1)
            .font(font)
            .padding(.horizontal, isHighlighted ? 6 : 2)
            .padding(.vertical, 2)
            .background(
                isHighlighted ? DriveTheme.selectionFill : Color.clear,
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                    .strokeBorder(isHighlighted ? DriveTheme.systemAccent : Color.clear, lineWidth: 1.5)
            )
            .dropDestination(for: DriveDrag.self) { payloads, _ in
                guard isDropEnabled, let payload = payloads.first else { return false }
                return DriveDragCoordinator.shared.resolveInternalDrop(payload, into: targetFolder, on: model)
            } isTargeted: { targeted in
                isInternalTargeted = targeted && isDropEnabled && model.canMutateActiveItems
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard isDropEnabled, model.canMutateActiveItems, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
                model.importFiles(urls, intoFolder: targetFolder, allowFromAnySection: true)
                return true
            } isTargeted: { targeted in
                isURLTargeted = targeted && isDropEnabled && model.canMutateActiveItems
            }
    }
}

/// Crisp 1px vertical hairline divider with a 7pt drag target for resizing the right inspector pane.
private struct DriveInspectorDivider: View {
    @Binding var inspectorWidth: CGFloat
    let minWidth: CGFloat
    let maxWidth: CGFloat
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.separator)
                .frame(width: 1)
                .accessibilityHidden(true)
            Color.clear
                .frame(width: 7)
                .contentShape(.rect)
                .onHover { hovering in
                    if hovering {
                        NSCursor.resizeLeftRight.push()
                    } else {
                        NSCursor.pop()
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if dragStartWidth == nil { dragStartWidth = inspectorWidth }
                            let base = dragStartWidth ?? inspectorWidth
                            let proposed = base - value.translation.width
                            inspectorWidth = DriveInspectorLayout.clampWidth(proposed, maxAllowed: maxWidth)
                        }
                        .onEnded { _ in
                            dragStartWidth = nil
                        }
                )
        }
        .frame(width: 1)
    }
}

/// Updates `NSWindow.representedURL` for mounted Finder domains without interfering
/// with SwiftUI toolbar or titlebar management, and always clears on teardown.
private struct DriveWindowRepresentedURLBridge: NSViewRepresentable {
    let url: URL?

    func makeNSView(context: Context) -> DriveWindowAnchorNSView {
        let view = DriveWindowAnchorNSView()
        view.desiredURL = url
        return view
    }

    func updateNSView(_ nsView: DriveWindowAnchorNSView, context: Context) {
        nsView.desiredURL = url
        nsView.applyToWindow()
    }

    static func dismantleNSView(_ nsView: DriveWindowAnchorNSView, coordinator: ()) {
        nsView.clearFromWindow()
    }
}

final class DriveWindowAnchorNSView: NSView {
    var desiredURL: URL?
    private weak var lastWindow: NSWindow?
    private var lastAppliedURL: URL?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        // AppKit detaches the view before SwiftUI's dismantleNSView runs; clear our
        // previously applied representedURL before detachment without clobbering a new drive's URL.
        if newWindow == nil, let currentWindow = window, let applied = lastAppliedURL,
           currentWindow.representedURL == applied {
            currentWindow.representedURL = nil
            lastAppliedURL = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            lastWindow = window
            applyToWindow()
        }
    }

    func applyToWindow() {
        guard let window else { return }
        lastWindow = window
        if let desiredURL {
            if window.representedURL != desiredURL {
                window.representedURL = desiredURL
            }
            lastAppliedURL = desiredURL
        } else if let applied = lastAppliedURL {
            if window.representedURL == applied {
                window.representedURL = nil
            }
            lastAppliedURL = nil
        }
    }

    func clearFromWindow() {
        let targetWindow = window ?? lastWindow
        if let targetWindow, let applied = lastAppliedURL, targetWindow.representedURL == applied {
            targetWindow.representedURL = nil
        }
        lastAppliedURL = nil
        lastWindow = nil
    }
}

struct DriveFolderPrompt: View {
    let model: DriveBrowser
    let location: String
    let open: (UUID?) -> Void
    @State private var path = ""
    @State private var missing = false
    @State private var submitted: String?
    @FocusState private var editing: Bool

    private var currentPath: String {
        guard let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) else { return "/" }
        return "/" + (model.catalogIndex.ancestors(of: folder) + [folder]).map(\.name).joined(separator: "/")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill").font(.title).foregroundStyle(.cyan.gradient)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Go to Folder").font(.headline)
                    Text("\(location)  \(currentPath)")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(currentPath)
                }
            }
            TextField("Folder path", text: $path, prompt: Text("Folder/Subfolder"))
                .labelsHidden().focused($editing).controlSize(.large)
                .accessibilityLabel("Folder path")
                .disabled(submitted != nil)
                .onChange(of: path) { missing = false }
            if missing {
                Label("Folder not found. Check the path in this drive.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else {
                Text("Start with / for the drive root, or use .. to go up one folder.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                Button("Go") { submitted = path }
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.isEmpty || submitted != nil)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear { editing = true }
        .task(id: submitted) {
            guard let submitted else { return }
            // A large catalog can contain 100,000 items. Resolve its snapshot
            // off the main actor, and ignore results after the sheet closes.
            let catalog = model.catalog
            let current = model.query.folder
            let result = await Task.detached(priority: .userInitiated) {
                Result { try catalog.resolveFolder(submitted, from: current) }
            }.value
            guard !Task.isCancelled, case .goToFolder = model.dialog else { return }
            if case .success(let folder) = result {
                open(folder)
            } else {
                self.submitted = nil
                missing = true
                editing = true
            }
        }
    }
}
