import Foundation
import Observation
import SwiftUI

public struct SpaceRecordInspection {
    public let record: RecordRow
    public let commit: (rev: String, hash: String)?
    public let space: SpaceItem
    public let repo: RepoEntry
    public let account: AccountStore.Account?
    public let model: RecordListModel

    public init(
        record: RecordRow,
        commit: (rev: String, hash: String)? = nil,
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account? = nil,
        model: RecordListModel
    ) {
        self.record = record
        self.commit = commit
        self.space = space
        self.repo = repo
        self.account = account
        self.model = model
    }
}

@MainActor
struct DriveSidebarDropTarget {
    let windowID: UUID
    let source: BrowserSource
    let readOnly: Bool
    let inTrash: Bool
    let isBusy: Bool
    let isLoaded: Bool
    let accountDID: String?
    let handleDragDrop: @MainActor (BrowserSource, DriveDrag) -> Bool
    let handleFileDrop: @MainActor (BrowserSource, [URL]) -> Bool

    init(
        windowID: UUID,
        source: BrowserSource,
        readOnly: Bool,
        inTrash: Bool,
        isBusy: Bool = false,
        isLoaded: Bool = true,
        accountDID: String?,
        handleDragDrop: @escaping @MainActor (BrowserSource, DriveDrag) -> Bool,
        handleFileDrop: @escaping @MainActor (BrowserSource, [URL]) -> Bool
    ) {
        self.windowID = windowID
        self.source = source
        self.readOnly = readOnly
        self.inTrash = inTrash
        self.isBusy = isBusy
        self.isLoaded = isLoaded
        self.accountDID = accountDID
        self.handleDragDrop = handleDragDrop
        self.handleFileDrop = handleFileDrop
    }

    init(
        windowID: UUID,
        source: BrowserSource,
        readOnly: Bool,
        inTrash: Bool,
        isBusy: Bool = false,
        isLoaded: Bool = true,
        accountDID: String?,
        handleInternalDrop: @escaping @MainActor (BrowserSource, Set<UUID>) -> Bool,
        handleFileDrop: @escaping @MainActor (BrowserSource, [URL]) -> Bool
    ) {
        self.init(
            windowID: windowID,
            source: source,
            readOnly: readOnly,
            inTrash: inTrash,
            isBusy: isBusy,
            isLoaded: isLoaded,
            accountDID: accountDID,
            handleDragDrop: { destination, payload in
                guard payload.windowID == windowID else { return false }
                return handleInternalDrop(destination, payload.ids)
            },
            handleFileDrop: handleFileDrop
        )
    }

    var canMutate: Bool {
        !readOnly && !inTrash && isLoaded && !isBusy
    }

    func acceptsInternalDrop(on target: BrowserSource) -> Bool {
        guard canMutate else { return false }
        if let accountDID {
            if source == .account(did: accountDID, destination: .teamDrives) {
                return target == .account(did: accountDID, destination: .teamDrives)
            }
            return target == .account(did: accountDID, destination: .drive)
                || target == .account(did: accountDID, destination: .driveStarred)
                || target == .account(did: accountDID, destination: .driveTrash)
        }
        return target == .global(.localDrive) || target == .global(.localStarred) || target == .global(.localTrash)
    }

    func acceptsFileDrop(on target: BrowserSource) -> Bool {
        guard canMutate else { return false }
        if let accountDID {
            if source == .account(did: accountDID, destination: .teamDrives) {
                return target == .account(did: accountDID, destination: .teamDrives)
            }
            return target == .account(did: accountDID, destination: .drive)
                || target == .account(did: accountDID, destination: .driveStarred)
        }
        return target == .global(.localDrive) || target == .global(.localStarred)
    }
}

@MainActor
@Observable
public final class BrowserSession {
    public let windowID = UUID()
    public var selectedSource: BrowserSource?
    public var path: BrowserPath?
    public var recoverySection: BrowserRecoverySection
    public var recoveryAccountDID: String?
    public var activityAccountFilter: BrowserActivityAccountFilter
    public var selectedItemIDs: Set<String>
    public private(set) var selectedReferences: [String: ResourceReference]
    public var inspectedSpaceRecord: SpaceRecordInspection?
    public var pendingStudioRecord: RecordLocator?

    @MainActor
    public struct DirtyEditorDescriptor {
        public enum Kind: Equatable, Sendable {
            case driveDocument
            case recordDocument
        }

        public let kind: Kind
        public let displayName: String
        public let canSave: Bool
        public let save: @MainActor () async -> Bool
        public let discard: @MainActor () -> Void
    }

    @MainActor
    private struct RecordStudioHandle {
        weak var studio: RecordStudioSession?
        let onClose: @MainActor () -> Void
    }

    @MainActor
    private struct DriveEditorHandle {
        let ownerID: UUID
        weak var browser: DriveBrowser?
    }

    private var recordStudioHandle: RecordStudioHandle?
    private var driveEditorHandle: DriveEditorHandle?

    public var activeStudioSession: RecordStudioSession? {
        recordStudioHandle?.studio
    }

    /// Unified observable dirty-editor state across both `DriveDocumentStudio` and
    /// `RecordDocumentStudio` for window-level lifecycle chrome and close/quit guards.
    public var activeDirtyEditor: DirtyEditorDescriptor? {
        if let browser = driveEditorHandle?.browser,
           browser.stage?.isDirty == true,
           let draft = browser.stage?.draft {
            return DirtyEditorDescriptor(
                kind: .driveDocument,
                displayName: draft.filename,
                canSave: draft.canSave && !browser.readOnly && !browser.hasModalOperation && !browser.isSavingDocument,
                save: { [weak browser] in
                    guard let browser else { return false }
                    return await browser.saveActiveDocumentDraft()
                },
                discard: { [weak browser] in
                    browser?.discardActiveDocumentDraft()
                }
            )
        }
        if let studio = recordStudioHandle?.studio, studio.isDirty {
            return DirtyEditorDescriptor(
                kind: .recordDocument,
                displayName: studio.displayTitle,
                canSave: studio.canSave && studio.saveHandler != nil,
                save: { [weak studio] in
                    guard let studio, let saveHandler = studio.saveHandler else { return false }
                    return await saveHandler()
                },
                discard: { [weak self, weak studio] in
                    studio?.revertDraft()
                    self?.closeActiveStudio()
                }
            )
        }
        return nil
    }

    public var hasUnsavedChanges: Bool {
        activeDirtyEditor != nil
    }

    public var history: [BrowserPath]
    public private(set) var historyIndex: Int?
    public var openedPublicRepositories: [OpenedRepositorySummary]
    public let forceDeveloperTools: Bool
    public var pendingOpenSpaceURI: String?
    public var omniPaletteIntent: OmniPaletteIntent = .general

    enum NavigationTransition: Equatable {
        case selectSource(BrowserSource?)
        case goToLocation(BrowserSource)
        case navigate(BrowserPath)
        case goBack
        case goForward
    }

    @MainActor
    struct NavigationGuard {
        let ownerID: UUID
        let shouldAllow: @MainActor (NavigationTransition) -> Bool
    }

    struct DrivePendingAction: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case revealItem(UUID, preferredSection: DriveSection)
            case openConflicts(itemID: UUID?)
            case focusUnlock
        }

        let targetSource: BrowserSource
        let teamSpaceURI: String?
        let kind: Kind

        init(targetSource: BrowserSource, teamSpaceURI: String? = nil, kind: Kind) {
            self.targetSource = targetSource
            self.teamSpaceURI = teamSpaceURI
            self.kind = kind
        }

        /// Matches against a `DriveWorkspace`'s own immutable identity rather than
        /// `session.selectedSource` so an outgoing workspace cannot hijack a deep-link
        /// action intended for the incoming workspace during a cross-drive transition.
        func matchesWorkspace(accountDID: String?, readOnly: Bool, teamSpaceURI currentTeamURI: String?) -> Bool {
            guard !readOnly else { return false }
            switch targetSource {
            case .global(let dest) where BrowserSource.global(dest).isLocalDrive:
                return accountDID == nil && teamSpaceURI == nil && currentTeamURI == nil
            case .account(let did, .drive), .account(let did, .driveRecent),
                 .account(let did, .driveStarred), .account(let did, .driveTrash),
                 .account(let did, .syncAndVault):
                return accountDID == did && teamSpaceURI == nil && currentTeamURI == nil
            case .account(let did, .teamDrives):
                guard let teamSpaceURI else { return false }
                return accountDID == did && currentTeamURI == teamSpaceURI
            default:
                return false
            }
        }
    }

    var isLocationPickerPresented = false
    public var isAddAccountSheetPresented = false
    var isOpenPublicRepositorySheetPresented = false
    var isOpenSpaceSheetPresented = false
    var activeDriveDropTarget: DriveSidebarDropTarget?
    var sidebarTransferRouter: DriveSidebarTransferRouter?
    var transferNotice: BrowserTransferNotice?
    var navigationGuard: NavigationGuard?
    var activeDriveLens: DriveWorkspaceLens?
    var requestedDriveLens: DriveWorkspaceLens?
    private(set) var requestedDriveLensToken = 0
    var pendingDriveAction: DrivePendingAction?
    private(set) var pendingDriveActionToken = 0

    func requestDriveLens(_ lens: DriveWorkspaceLens, for accountDID: String) {
        if lens == .storage {
            if selectedSource?.accountDriveDID != accountDID {
                goToLocation(.account(did: accountDID, destination: .drive))
            }
            guard selectedSource?.accountDriveDID == accountDID else { return }
            requestedDriveLens = lens
            requestedDriveLensToken &+= 1
            return
        }

        let targetSource = BrowserSource.account(did: accountDID, destination: .syncAndVault)
        var targetPath = BrowserPath(source: targetSource)
        if lens == .vault {
            targetPath.driveLens = DriveWorkspaceLens.vault.rawValue
        }

        if selectedSource?.accountDriveDID == accountDID {
            navigate(to: targetPath)
        } else {
            goToLocation(targetSource)
            guard selectedSource == targetSource else { return }
            if lens == .vault {
                path = targetPath
                history = [targetPath]
                historyIndex = 0
            }
        }
        guard selectedSource == targetSource else { return }
        requestedDriveLens = lens
        requestedDriveLensToken &+= 1
    }

    func requestDriveAction(_ action: DrivePendingAction) {
        pendingDriveAction = action
        pendingDriveActionToken &+= 1
    }

    func dismissTransferNotice() {
        transferNotice = nil
    }

    func performTransferNoticeAction(_ action: BrowserTransferNotice.Action) {
        transferNotice = nil
        switch action {
        case .open(let source):
            goToLocation(source)
        case .unlockVault(let accountDID):
            let target = BrowserSource.account(did: accountDID, destination: .drive)
            goToLocation(target)
            requestDriveAction(DrivePendingAction(targetSource: target, kind: .focusUnlock))
        case .reconnectAccount(let accountDID):
            goToLocation(.account(did: accountDID, destination: .serverAndAccount))
        case .openActivity:
            goToLocation(.global(.localActivity))
        }
    }

    func consumePendingDriveAction(
        matchingAccountDID accountDID: String?,
        readOnly: Bool,
        teamSpaceURI: String?
    ) -> DrivePendingAction? {
        guard let pending = pendingDriveAction,
              pending.matchesWorkspace(accountDID: accountDID, readOnly: readOnly, teamSpaceURI: teamSpaceURI)
        else { return nil }
        pendingDriveAction = nil
        return pending
    }
    public var isInspectorPresented: Bool {
        didSet {
            if !isInspectorPresented {
                publicFilePreview.dismissInspector()
                clearInspectorChecks()
            }
        }
    }
    public var columnVisibility: NavigationSplitViewVisibility
    public var sort: BrowserSort
    public var searchQuery: SearchQuery

    // Keep the original spelling of filters, including quoted values, on each
    // Files visit. A new visit to the same path must still start empty.
    private struct FileVisit {
        let path: BrowserPath
        let search: String
        let selectedIDs: Set<String>
    }

    @ObservationIgnored private var fileVisits: [Int: FileVisit] = [:]
    private(set) var publicFileSearch = ""
    // The table and inspector share a single Quick Look panel in this window.
    let publicFilePreview = PublicFileQuickLook()

    // An inline preview can finish before or after the table observes its new
    // hash status. Keep the result in the inspector, never in the row selection.
    @ObservationIgnored private var inspectorChecks = Set<UUID>()
    private(set) var filteredInspectorFile: BlobLocator?

    var inspectedFile: BlobLocator? {
        if selectedReferences.count == 1, case .blob(let locator) = primarySelection { return locator }
        return selectedReferences.isEmpty ? filteredInspectorFile : nil
    }

    func beginInspectorCheck(for locator: BlobLocator) -> UUID? {
        guard isInspectorPresented, path?.repositoryDestination == .files,
              selectedReferences.count == 1, primarySelection == .blob(locator),
              !searchQuery.verificationValues.isEmpty else { return nil }
        let id = UUID()
        inspectorChecks.insert(id)
        return id
    }

    func finishInspectorCheck(_ id: UUID?, in store: BlobInventoryStore?) {
        guard let id, inspectorChecks.contains(id) else { return }
        if let store { retainFilteredInspectorFile(in: store) }
        inspectorChecks.remove(id)
    }

    private func clearInspectorChecks() {
        inspectorChecks.removeAll()
        filteredInspectorFile = nil
    }

    @discardableResult
    func retainFilteredInspectorFile(in store: BlobInventoryStore) -> Bool {
        guard !inspectorChecks.isEmpty, case .blob(let locator) = primarySelection,
              let blob = store.blob(for: locator), !searchQuery.matches(blob: blob),
              matchesWithoutVerification(blob) else { return false }
        replaceSelection(with: [])
        filteredInspectorFile = locator
        return true
    }

    func reconcileFilteredInspectorFile(in store: BlobInventoryStore) {
        guard let locator = filteredInspectorFile else { return }
        if let blob = store.blob(for: locator), matchesWithoutVerification(blob) { return }
        clearInspectorChecks()
    }

    private func matchesWithoutVerification(_ blob: BlobDescriptor) -> Bool {
        let raw = SearchQueryParser.settingVerification(nil, in: publicFileSearch)
        return SearchQueryParser.parse(raw).matches(blob: blob)
    }

    func revealInspectorFile(_ blob: BlobDescriptor) {
        guard filteredInspectorFile == blob.locator, currentRepositoryScope == blob.locator.scope,
              matchesWithoutVerification(blob) else { return }
        if !searchQuery.matches(blob: blob) {
            searchPublicFiles(SearchQueryParser.settingVerification(nil, in: publicFileSearch))
        }
        replaceSelection(with: [.blob(blob.locator)])
    }

    // Keep scene commands stable while focus moves between the sidebar
    // and search. A newly captured closure on every redraw can republish
    // focused values repeatedly in the same SwiftUI update.
    private(set) var enclosingFolderToken = 0
    func requestEnclosingFolder() {
        guard !isLocationPickerPresented else { return }
        enclosingFolderToken &+= 1
    }

    private(set) var driveRefreshToken = 0
    private(set) var driveFindToken = 0
    @ObservationIgnored lazy var driveRefreshAction = BrowserRefreshAction { [weak self] in
        self?.driveRefreshToken &+= 1
    }
    @ObservationIgnored lazy var driveFindAction = BrowserFocusSearchAction { [weak self] in
        self?.driveFindToken &+= 1
    }

    public init(
        selectedSource: BrowserSource? = nil,
        path: BrowserPath? = nil,
        selectedItemIDs: Set<String> = [],
        selectedReferences: [String: ResourceReference] = [:],
        history: [BrowserPath] = [],
        historyIndex: Int? = nil,
        openedPublicRepositories: [OpenedRepositorySummary] = [],
        forceDeveloperTools: Bool = false,
        isInspectorPresented: Bool = false,
        columnVisibility: NavigationSplitViewVisibility = .all,
        sort: BrowserSort = BrowserSort(),
        searchQuery: SearchQuery = SearchQuery(),
        recoverySection: BrowserRecoverySection = .encryptedArchives,
        recoveryAccountDID: String? = nil,
        activityAccountFilter: BrowserActivityAccountFilter = .allAccounts
    ) {
        let migration = selectedSource?.legacyMigration ?? path?.source.legacyMigration
        let resolvedSource = selectedSource?.canonicalized
        let resolvedPath = path?.canonicalized
        let resolvedHistory = history.map(\.canonicalized)

        // Drive destinations have a root immediately. Creating it during
        // view layout would publish a second navigation in the same frame.
        let root = resolvedPath == nil && resolvedHistory.isEmpty ? Self.driveRoot(resolvedSource) : nil
        self.selectedSource = resolvedSource
        self.path = resolvedPath ?? root
        if let migration {
            if let section = migration.recoverySection {
                self.recoverySection = section
                self.recoveryAccountDID = migration.accountDID
                self.activityAccountFilter = activityAccountFilter
            } else if let did = migration.accountDID {
                self.recoverySection = recoverySection
                self.recoveryAccountDID = recoveryAccountDID
                self.activityAccountFilter = .account(did)
            } else {
                self.recoverySection = recoverySection
                self.recoveryAccountDID = recoveryAccountDID
                self.activityAccountFilter = activityAccountFilter
            }
        } else {
            self.recoverySection = recoverySection
            self.recoveryAccountDID = recoveryAccountDID
            self.activityAccountFilter = activityAccountFilter
        }
        self.selectedItemIDs = selectedItemIDs
        self.selectedReferences = selectedReferences
        self.history = root.map { [$0] } ?? resolvedHistory
        self.historyIndex = root == nil ? historyIndex : 0
        self.openedPublicRepositories = openedPublicRepositories
        self.forceDeveloperTools = forceDeveloperTools
        self.isInspectorPresented = isInspectorPresented
        self.columnVisibility = columnVisibility
        self.sort = sort
        self.searchQuery = searchQuery
    }

    public var primarySelectionID: String? {
        selectedItemIDs.min()
    }

    public var primarySelection: ResourceReference? {
        guard let primarySelectionID else { return nil }
        return selectedReferences[primarySelectionID]
    }

    public var currentRepositoryScope: RepositoryScope? {
        guard let path else { return nil }
        for component in path.components {
            return component.scope
        }
        return nil
    }

    var supportsInspector: Bool {
        switch selectedSource {
        case .openedPublicRepository, .account(_, .publicRecords), .account(_, .publicBlobs), .account(_, .spaces): true
        default: selectedSource?.isDrive == true
        }
    }

    /// Present the unified Omni-Palette with an optional intent hint.
    public func presentOmniPalette(intent: OmniPaletteIntent = .general) {
        omniPaletteIntent = intent
        isLocationPickerPresented = true
    }

    /// Dismiss the unified Omni-Palette and reset the intent hint.
    public func dismissOmniPalette() {
        isLocationPickerPresented = false
        omniPaletteIntent = .general
    }

    /// Keep local folder history across jumps, but never revive an account
    /// or a public repository from another source's navigation stack.
    func goToLocation(_ source: BrowserSource) {
        if source == .global(.addAccount) {
            isAddAccountSheetPresented = true
            return
        }
        if source.legacyMigration != nil {
            selectSource(source)
            return
        }
        if let current = selectedSource, current.isDrive, source.isDrive,
           (current == source
            || (current.isLocalDrive && source.isLocalDrive)
            || (current.accountDriveDID != nil && current.accountDriveDID == source.accountDriveDID)) {
            let target = BrowserPath(source: source)
            guard path != target else { return }
            if shouldGuardNavigation(to: target),
               let navigationGuard, !navigationGuard.shouldAllow(.goToLocation(source)) {
                return
            }
            requestStudioNavigation { [weak self] in
                self?.performNavigate(to: target)
            }
        } else {
            guard selectedSource != source else { return }
            if let navigationGuard, !navigationGuard.shouldAllow(.goToLocation(source)) {
                return
            }
            requestStudioNavigation { [weak self] in
                self?.performSelectSource(source)
            }
        }
    }

    func performNavigation(_ transition: NavigationTransition) {
        switch transition {
        case .selectSource(let source):
            selectSource(source)
        case .goToLocation(let source):
            goToLocation(source)
        case .navigate(let newPath):
            navigate(to: newPath)
        case .goBack:
            goBack()
        case .goForward:
            goForward()
        }
    }

    private func shouldGuardNavigation(to newPath: BrowserPath) -> Bool {
        if newPath.source != selectedSource {
            return true
        }
        guard let currentPath = path else {
            return false
        }
        if newPath.driveFolder != currentPath.driveFolder || newPath.driveLens != currentPath.driveLens {
            return true
        }
        return effectiveDriveSection(for: newPath) != effectiveDriveSection(for: currentPath)
    }

    var effectiveDriveSection: DriveSection? {
        guard let currentPath = path,
              let raw = effectiveDriveSection(for: currentPath) else { return nil }
        return DriveSection(rawValue: raw)
    }

    private func effectiveDriveSection(for browserPath: BrowserPath) -> String? {
        if let section = browserPath.driveSection {
            return section
        }
        switch browserPath.source {
        case .global(.localDrive), .account(_, .drive): return DriveSection.files.rawValue
        case .global(.localRecent), .account(_, .driveRecent): return DriveSection.recent.rawValue
        case .global(.localStarred), .account(_, .driveStarred): return DriveSection.starred.rawValue
        case .global(.localTrash), .account(_, .driveTrash): return DriveSection.trash.rawValue
        default: return browserPath.source.isDrive ? DriveSection.files.rawValue : nil
        }
    }

    public var canGoBack: Bool {
        if let historyIndex {
            return historyIndex > 0
        }
        return false
    }

    public var canGoForward: Bool {
        if let historyIndex {
            return historyIndex < history.count - 1
        }
        return false
    }

    @discardableResult
    public func replaceSelection(with references: Set<ResourceReference>) -> Bool {
        if let scope = currentRepositoryScope {
            for ref in references {
                if ref.scope != scope {
                    return false
                }
            }
        }
        if references != Set(selectedReferences.values) {
            // An automatic verification filter may clear the selection while
            // the just-verified result stays visible. A different row cannot.
            if !references.isEmpty { publicFilePreview.dismiss() }
            clearInspectorChecks()
        }
        selectedItemIDs = Set(references.map(\.stableID))
        selectedReferences = Dictionary(uniqueKeysWithValues: references.map { ($0.stableID, $0) })
        return true
    }

    private static func driveRoot(_ source: BrowserSource?) -> BrowserPath? {
        guard let source, source.isDrive else { return nil }
        return BrowserPath(source: source)
    }

    private func applyLegacyMigration(for source: BrowserSource?) -> BrowserSource? {
        guard let source else { return nil }
        guard let migration = source.legacyMigration else { return source }
        if let section = migration.recoverySection {
            recoverySection = section
            recoveryAccountDID = migration.accountDID
        } else if let did = migration.accountDID {
            activityAccountFilter = .account(did)
        }
        return migration.source
    }

    func registerDriveBrowser(_ browser: DriveBrowser) {
        driveEditorHandle = DriveEditorHandle(ownerID: browser.windowID, browser: browser)
    }

    func unregisterDriveBrowser(ownerID: UUID) {
        guard driveEditorHandle?.ownerID == ownerID else { return }
        driveEditorHandle = nil
    }

    public func registerActiveStudio(
        _ studioSession: RecordStudioSession,
        onClose: @escaping @MainActor () -> Void
    ) {
        recordStudioHandle = RecordStudioHandle(studio: studioSession, onClose: onClose)
    }

    public func unregisterActiveStudio(_ studioSession: RecordStudioSession) {
        guard recordStudioHandle?.studio === studioSession else { return }
        recordStudioHandle = nil
    }

    public func closeActiveStudio() {
        let close = recordStudioHandle?.onClose
        recordStudioHandle = nil
        close?()
    }

    /// Routes navigation out of an active inline RecordDocumentStudio through its
    /// unsaved-changes decision. Returns `true` if `action` ran immediately, or `false`
    /// if it was deferred awaiting user confirmation on a dirty draft.
    @discardableResult
    public func requestStudioNavigation(
        prompt: String = "You have unsaved changes in this record draft. Discard your edits and navigate away?",
        confirmTitle: String = "Discard & Leave",
        perform action: @escaping @MainActor () -> Void
    ) -> Bool {
        guard let activeStudioSession else {
            action()
            return true
        }
        return activeStudioSession.requestTransition(
            prompt: prompt,
            confirmTitle: confirmTitle
        ) { [weak self] in
            self?.closeActiveStudio()
            action()
        }
    }

    public func selectSource(_ source: BrowserSource?) {
        let canonical = source?.canonicalized
        if selectedSource == canonical {
            _ = applyLegacyMigration(for: source)
            return
        }
        if let navigationGuard, !navigationGuard.shouldAllow(.selectSource(source)) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performSelectSource(source)
        }
    }

    private func performSelectSource(_ source: BrowserSource?) {
        let canonical = applyLegacyMigration(for: source)
        guard selectedSource != canonical else { return }
        selectSourceUnchecked(canonical)
    }

    private func selectSourceUnchecked(_ source: BrowserSource?) {
        publicFilePreview.dismiss()
        clearInspectorChecks()
        inspectedSpaceRecord = nil
        guard let source else {
            selectedSource = nil
            return
        }
        if path?.source == source {
            selectedSource = source
            return
        }
        let root = Self.driveRoot(source)
        selectedSource = source
        fileVisits.removeAll()
        publicFileSearch = ""
        path = root
        history = root.map { [$0] } ?? []
        historyIndex = root == nil ? nil : 0
        if root != nil { searchQuery = SearchQuery() }
        selectedItemIDs = []
        selectedReferences = [:]
    }

    public func navigate(to newPath: BrowserPath) {
        let canonicalPath = newPath.canonicalized
        if path == canonicalPath {
            _ = applyLegacyMigration(for: newPath.source)
            return
        }
        if shouldGuardNavigation(to: canonicalPath),
           let navigationGuard, !navigationGuard.shouldAllow(.navigate(newPath)) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performNavigate(to: newPath)
        }
    }

    private func performNavigate(to newPath: BrowserPath) {
        _ = applyLegacyMigration(for: newPath.source)
        let canonicalPath = newPath.canonicalized
        guard path != canonicalPath else { return }
        navigateUnchecked(to: canonicalPath)
    }

    private func navigateUnchecked(to newPath: BrowserPath) {
        rememberPublicFiles()
        if let index = historyIndex, index < history.count - 1 {
            history = Array(history.prefix(upTo: index + 1))
            fileVisits = fileVisits.filter { $0.key <= index }
        }
        history.append(newPath)
        historyIndex = history.count - 1
        applyNavigation(newPath)
    }

    /// Repair only this drive's entries. Other shares can use the same source
    /// and have their own folder IDs. Keep both directions of history intact.
    func reconcileDriveFolders(in catalog: DriveCatalog) {
        guard let current = path, current.source.isDrive, current.source == selectedSource else { return }
        func invalid(_ entry: BrowserPath) -> Bool {
            guard entry.source == current.source,
                  entry.driveShareURI == current.driveShareURI,
                  entry.driveTeamSpaceURI == current.driveTeamSpaceURI,
                  let folder = entry.driveFolder else { return false }
            return (try? catalog.folder(folder)) == nil
        }
        let destination = invalid(current) ? current.driveRootAfterRemoval : current
        if let index = historyIndex, history.indices.contains(index), history[index] == current {
            var before = history.prefix(index).filter { !invalid($0) }
            var after = history.dropFirst(index + 1).filter { !invalid($0) }
            if before.last == destination { before.removeLast() }
            if after.first == destination { after.removeFirst() }
            let repaired = before + [destination] + after
            if history != repaired { history = repaired }
            if historyIndex != before.count { historyIndex = before.count }
        }
        if destination != current { path = destination }
    }

    public func goBack() {
        guard canGoBack, let index = historyIndex else { return }
        let target = history[index - 1]
        if shouldGuardNavigation(to: target),
           let navigationGuard, !navigationGuard.shouldAllow(.goBack) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performGoBack()
        }
    }

    private func performGoBack() {
        guard canGoBack, let index = historyIndex else { return }
        let target = history[index - 1]
        rememberPublicFiles()
        let newIndex = index - 1
        historyIndex = newIndex
        applyNavigation(target)
    }

    public func goForward() {
        guard canGoForward, let index = historyIndex else { return }
        let target = history[index + 1]
        if shouldGuardNavigation(to: target),
           let navigationGuard, !navigationGuard.shouldAllow(.goForward) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performGoForward()
        }
    }

    private func performGoForward() {
        guard canGoForward, let index = historyIndex else { return }
        let target = history[index + 1]
        rememberPublicFiles()
        let newIndex = index + 1
        historyIndex = newIndex
        applyNavigation(target)
    }

    private func applyNavigation(_ newPath: BrowserPath) {
        publicFilePreview.dismiss()
        clearInspectorChecks()
        inspectedSpaceRecord = nil
        path = newPath
        if selectedSource != newPath.source { selectedSource = newPath.source }
        selectedItemIDs = []
        selectedReferences = [:]
        publicFileSearch = currentFileVisit?.search ?? ""
        searchQuery = SearchQueryParser.parse(publicFileSearch)
    }

    private var currentFileVisit: FileVisit? {
        guard let historyIndex, let visit = fileVisits[historyIndex], visit.path == path else { return nil }
        return visit
    }

    private func rememberPublicFiles() {
        guard let historyIndex, let path, path.repositoryDestination == .files else { return }
        fileVisits[historyIndex] = FileVisit(
            path: path, search: publicFileSearch, selectedIDs: selectedItemIDs
        )
    }

    func searchPublicFiles(_ text: String) {
        guard path?.repositoryDestination == .files else { return }
        if text != publicFileSearch {
            publicFilePreview.dismiss()
            clearInspectorChecks()
        }
        publicFileSearch = text
        searchQuery = SearchQueryParser.parse(text)
    }

    /// Consume a visit once. A later page or scan must never reselect a file
    /// after the user changes the selection or dismisses the inspector.
    func restorePublicFileSelection(from store: BlobInventoryStore) -> String? {
        guard let historyIndex, let visit = currentFileVisit,
              currentRepositoryScope == store.repository.scope else { return nil }
        fileVisits[historyIndex] = nil
        guard selectedItemIDs.isEmpty, publicFileSearch == visit.search, !visit.selectedIDs.isEmpty,
              case .rows(let visible) = BlobBrowserPresentation.surface(
                blobs: store.snapshot.blobs, query: searchQuery
              ) else { return nil }
        let references = BlobBrowserPresentation.updatedSelection(
            currentSelectedReferences: [:], repositoryScope: store.repository.scope,
            visibleItems: visible, newSelectedIDs: visit.selectedIDs
        )
        replaceSelection(with: references)
        return primarySelectionID
    }

    public func rememberOpenedRepository(_ summary: OpenedRepositorySummary) {
        openedPublicRepositories.removeAll { $0.id == summary.id }
        openedPublicRepositories.insert(summary, at: 0)
        if openedPublicRepositories.count > 10 {
            openedPublicRepositories = Array(openedPublicRepositories.prefix(10))
        }
    }

    public func reconcileDeveloperToolsVisibility(showDeveloperTools: Bool) {
        guard !showDeveloperTools, !forceDeveloperTools else { return }
        isOpenPublicRepositorySheetPresented = false
        isOpenSpaceSheetPresented = false

        if let current = selectedSource, current.isDeveloperToolDestination {
            let fallback: BrowserSource
            if case .account(let did, _) = current {
                fallback = .account(did: did, destination: .drive)
            } else {
                fallback = .global(.localDrive)
            }
            selectSource(fallback)
        } else {
            let filteredHistory = history.filter { !$0.source.isDeveloperToolDestination }
            if filteredHistory.count != history.count {
                fileVisits.removeAll()
                if let current = path, let newIndex = filteredHistory.lastIndex(of: current) {
                    history = filteredHistory
                    historyIndex = newIndex
                } else if let root = Self.driveRoot(selectedSource) {
                    path = root
                    history = [root]
                    historyIndex = 0
                } else {
                    history = []
                    historyIndex = nil
                }
            }
        }
    }

    /// Computes a deterministic fallback source after an account is removed:
    /// prefer another connected account's Drive, else a remaining disconnected
    /// account's Server & Account view, else On My Mac (`.global(.localDrive)`).
    public static func fallbackSourceAfterAccountRemoval(
        removedDID: String,
        remainingAccountDIDs: [String],
        remainingDisconnectedDIDs: [String]
    ) -> BrowserSource {
        if let nextConnected = remainingAccountDIDs.first(where: { $0 != removedDID }) {
            return .account(did: nextConnected, destination: .drive)
        }
        if let nextDisconnected = remainingDisconnectedDIDs.first(where: { $0 != removedDID }) {
            return .account(did: nextDisconnected, destination: .serverAndAccount)
        }
        return .global(.localDrive)
    }

    /// Reconciles `selectedSource` after an account removal so the detail pane
    /// never remains stranded on a deleted DID or `nil`.
    @discardableResult
    public func reconcileSelectedSourceAfterAccountRemoval(
        removedDID: String? = nil,
        remainingAccountDIDs: [String],
        remainingDisconnectedDIDs: [String]
    ) -> Bool {
        guard case .account(let selectedDID, _) = selectedSource else {
            return false
        }
        let shouldFallback: Bool
        if let removedDID {
            shouldFallback = selectedDID == removedDID
        } else {
            shouldFallback = !remainingAccountDIDs.contains(selectedDID)
                && !remainingDisconnectedDIDs.contains(selectedDID)
        }
        guard shouldFallback else {
            return false
        }
        let fallback = Self.fallbackSourceAfterAccountRemoval(
            removedDID: selectedDID,
            remainingAccountDIDs: remainingAccountDIDs,
            remainingDisconnectedDIDs: remainingDisconnectedDIDs
        )
        if activeStudioSession != nil {
            closeActiveStudio()
        }
        selectSourceUnchecked(fallback)
        return true
    }
}

extension BrowserPath {
    var resolvedSyncAndVaultLens: DriveWorkspaceLens? {
        guard case .account(_, .syncAndVault) = source else { return nil }
        if let raw = driveLens, let lens = DriveWorkspaceLens(rawValue: raw) {
            return lens
        }
        return .offlineSync
    }

    var driveRootAfterRemoval: BrowserPath {
        var root = self
        root.driveFolder = nil
        root.driveSelection = nil
        if root.driveSection == DriveSection.files.rawValue { root.driveSection = nil }
        return root
    }
}

struct BrowserTransferNotice: Identifiable, Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case inProgress
        case success
        case warning
        case error
    }

    enum Action: Equatable, Sendable {
        case open(BrowserSource)
        case unlockVault(accountDID: String)
        case reconnectAccount(accountDID: String)
        case openActivity
    }

    let id: UUID
    let tone: Tone
    let message: String
    let actionTitle: String?
    let action: Action?

    init(
        id: UUID = UUID(),
        tone: Tone,
        message: String,
        actionTitle: String? = nil,
        action: Action? = nil
    ) {
        self.id = id
        self.tone = tone
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }
}

enum DriveSidebarDropFeedback: Equatable, Sendable {
    case none
    case move
    case star
    case trash
    case copy
    case importFiles

    var isHighlighted: Bool {
        self != .none
    }

    var showsCopyBadge: Bool {
        self == .copy || self == .importFiles
    }
}

/// Window-level router that accepts internal cross-drive drops and external Finder drops
/// on any writable sidebar drive regardless of which view is currently open.
@MainActor
final class DriveSidebarTransferRouter {
    private let activeDropTarget: @MainActor () -> DriveSidebarDropTarget?
    private let isConnectedAccount: @MainActor (String) -> Bool
    private let accountDisplayName: @MainActor (String) -> String
    private let resolveStorage: @Sendable (BrowserSource) async throws -> any DriveStorage
    private let library: DriveLibrary
    private let queue: TransferQueue
    private let coordinator: DriveDragCoordinator
    private let onNotice: @MainActor (BrowserTransferNotice) -> Void
    private var activeBackgroundTasks: [UUID: Task<Void, Never>] = [:]

    init(
        activeDropTarget: @escaping @MainActor () -> DriveSidebarDropTarget?,
        isConnectedAccount: @escaping @MainActor (String) -> Bool,
        accountDisplayName: @escaping @MainActor (String) -> String,
        resolveStorage: @escaping @Sendable (BrowserSource) async throws -> any DriveStorage,
        library: DriveLibrary,
        queue: TransferQueue,
        coordinator: DriveDragCoordinator = .shared,
        onNotice: @escaping @MainActor (BrowserTransferNotice) -> Void
    ) {
        self.activeDropTarget = activeDropTarget
        self.isConnectedAccount = isConnectedAccount
        self.accountDisplayName = accountDisplayName
        self.resolveStorage = resolveStorage
        self.library = library
        self.queue = queue
        self.coordinator = coordinator
        self.onNotice = onNotice
    }

    convenience init(
        session: BrowserSession,
        library: DriveLibrary,
        accountStore: AccountStore,
        queue: TransferQueue,
        coordinator: DriveDragCoordinator = .shared
    ) {
        let disk = library.disk
        self.init(
            activeDropTarget: { [weak session] in session?.activeDriveDropTarget },
            isConnectedAccount: { [weak accountStore] did in
                accountStore?.account(for: did) != nil
            },
            accountDisplayName: { [weak accountStore] did in
                if let account = accountStore?.account(for: did), !account.handle.isEmpty {
                    return account.handle
                }
                if let disconnected = accountStore?.disconnectedAccounts.first(where: { $0.id == did }),
                   !disconnected.handle.isEmpty {
                    return disconnected.handle
                }
                return did
            },
            resolveStorage: { [weak accountStore] destination in
                switch destination {
                case .global(.localDrive), .global(.localStarred):
                    return disk
                case .account(let did, .drive), .account(let did, .driveStarred):
                    let account = await MainActor.run { accountStore?.account(for: did) }
                    guard let account else { throw DriveError.disconnected }
                    return try await library.cloudDrive(for: account)
                default:
                    throw DriveError.invalidLocation
                }
            },
            library: library,
            queue: queue,
            coordinator: coordinator,
            onNotice: { [weak session] notice in
                session?.transferNotice = notice
            }
        )
    }

    func acceptsInternalDrop(on target: BrowserSource) -> Bool {
        if let active = activeDropTarget() {
            if active.acceptsInternalDrop(on: target) {
                return true
            }
            if active.isBusy && ownsTarget(active, target: target) {
                return false
            }
        }
        return supportsBackgroundDestination(target)
    }

    func acceptsFileDrop(on target: BrowserSource) -> Bool {
        if let active = activeDropTarget() {
            if active.acceptsFileDrop(on: target) {
                return true
            }
            if active.isBusy && ownsTarget(active, target: target) {
                return false
            }
        }
        return supportsBackgroundDestination(target)
    }

    func internalDropFeedback(for target: BrowserSource) -> DriveSidebarDropFeedback {
        if let active = activeDropTarget(), active.acceptsInternalDrop(on: target) {
            switch target {
            case .global(.localTrash), .account(_, .driveTrash):
                return .trash
            case .global(.localStarred), .account(_, .driveStarred):
                return .star
            default:
                return .move
            }
        }
        return acceptsInternalDrop(on: target) ? .copy : .none
    }

    func fileDropFeedback(for target: BrowserSource) -> DriveSidebarDropFeedback {
        acceptsFileDrop(on: target) ? .importFiles : .none
    }

    func handleDragDrop(destination: BrowserSource, payload: DriveDrag) -> Bool {
        guard !payload.ids.isEmpty else { return false }
        if let active = activeDropTarget(), active.acceptsInternalDrop(on: destination) {
            return active.handleDragDrop(destination, payload)
        }
        guard acceptsInternalDrop(on: destination),
              let dragSession = coordinator.session(for: payload.token) else {
            return false
        }
        coordinator.removeSession(for: payload.token)

        let starCopied = isStarredDestination(destination)
        let destinationAccountID = destinationAccountDID(for: destination)
        let label = destinationLabel(for: destination)
        let itemCount = payload.ids.count
        let itemNoun = itemCount == 1 ? "item" : "items"
        let title = destinationAccountID == nil ? "Copying to On My Mac" : "Copying to My Drive"
        let involvedAccounts = dragSession.sourceAccounts.union(destinationAccountID.map { [$0] } ?? [])
        let ids = payload.ids
        let sourceSnapshot = dragSession.snapshot
        let sourceStorage = dragSession.storage
        let resolveStorage = self.resolveStorage
        let queue = self.queue
        let library = self.library

        onNotice(BrowserTransferNotice(
            tone: .inProgress,
            message: "Copying \(itemCount) \(itemNoun) to \(label)…",
            actionTitle: "Activity",
            action: .openActivity
        ))

        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.activeBackgroundTasks.removeValue(forKey: taskID) }
            do {
                let subset = try sourceSnapshot.projection(of: ids, currentOnly: false)
                let change = try await queue.driveOperation(title, accounts: involvedAccounts) { report in
                    let target = try await resolveStorage(destination)
                    let base = try await target.load()
                    var result = try await DriveCopy.transfer(
                        subset,
                        from: sourceStorage,
                        to: target,
                        catalog: base,
                        parent: nil,
                        progress: report
                    )
                    if starCopied && !result.selection.isEmpty {
                        var starredCatalog = result.catalog
                        try starredCatalog.star(result.selection, value: true)
                        let saved = try await target.save(starredCatalog, replacing: result.catalog)
                        result = DriveChange(saved, result.selection)
                    }
                    return result
                }
                library.changed(destinationAccountID)
                let copiedCount = change.selection.count
                let copiedNoun = copiedCount == 1 ? "item" : "items"
                let destinationText = starCopied ? "\(label) · Starred" : label
                self?.onNotice(BrowserTransferNotice(
                    tone: .success,
                    message: "Copied \(copiedCount) \(copiedNoun) to \(destinationText)",
                    actionTitle: "Open",
                    action: .open(destination)
                ))
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.onNotice(self.failureNotice(for: error, destination: destination))
            }
        }
        activeBackgroundTasks[taskID] = task
        return true
    }

    func handleFileDrop(destination: BrowserSource, urls: [URL]) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        if let active = activeDropTarget(), active.acceptsFileDrop(on: destination) {
            return active.handleFileDrop(destination, urls)
        }
        guard acceptsFileDrop(on: destination) else { return false }

        let starImported = isStarredDestination(destination)
        let destinationAccountID = destinationAccountDID(for: destination)
        let label = destinationLabel(for: destination)
        let fileCount = urls.count
        let fileNoun = fileCount == 1 ? "item" : "items"
        let title = destinationAccountID == nil ? "Importing files" : "Uploading files"
        let involvedAccounts: Set<String> = destinationAccountID.map { [$0] } ?? []
        let resolveStorage = self.resolveStorage
        let queue = self.queue
        let library = self.library

        onNotice(BrowserTransferNotice(
            tone: .inProgress,
            message: "\(destinationAccountID == nil ? "Importing" : "Uploading") \(fileCount) \(fileNoun) to \(label)…",
            actionTitle: "Activity",
            action: .openActivity
        ))

        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer { self?.activeBackgroundTasks.removeValue(forKey: taskID) }
            do {
                let change = try await queue.driveOperation(title, accounts: involvedAccounts) { report in
                    let target = try await resolveStorage(destination)
                    let base = try await target.load()
                    var result = try await DriveFiles.importItems(
                        urls,
                        into: nil,
                        catalog: base,
                        storage: target,
                        progress: report
                    )
                    if starImported && !result.selection.isEmpty {
                        var starredCatalog = result.catalog
                        try starredCatalog.star(result.selection, value: true)
                        let saved = try await target.save(starredCatalog, replacing: result.catalog)
                        result = DriveChange(saved, result.selection)
                    }
                    return result
                }
                library.changed(destinationAccountID)
                let addedCount = change.selection.count
                let addedNoun = addedCount == 1 ? "item" : "items"
                let destinationText = starImported ? "\(label) · Starred" : label
                let verb = destinationAccountID == nil ? "Imported" : "Uploaded"
                self?.onNotice(BrowserTransferNotice(
                    tone: .success,
                    message: "\(verb) \(addedCount) \(addedNoun) to \(destinationText)",
                    actionTitle: "Open",
                    action: .open(destination)
                ))
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.onNotice(self.failureNotice(for: error, destination: destination))
            }
        }
        activeBackgroundTasks[taskID] = task
        return true
    }

    func waitForBackgroundTransfers() async {
        while !activeBackgroundTasks.isEmpty {
            let tasks = Array(activeBackgroundTasks.values)
            for task in tasks {
                await task.value
            }
        }
    }

    private func supportsBackgroundDestination(_ target: BrowserSource) -> Bool {
        switch target {
        case .global(.localDrive), .global(.localStarred):
            return true
        case .account(let did, .drive), .account(let did, .driveStarred):
            return isConnectedAccount(did)
        default:
            return false
        }
    }

    private func ownsTarget(_ active: DriveSidebarDropTarget, target: BrowserSource) -> Bool {
        if let accountDID = active.accountDID {
            if active.source == .account(did: accountDID, destination: .teamDrives) {
                return target == .account(did: accountDID, destination: .teamDrives)
            }
            return target == .account(did: accountDID, destination: .drive)
                || target == .account(did: accountDID, destination: .driveStarred)
                || target == .account(did: accountDID, destination: .driveTrash)
        }
        return target == .global(.localDrive)
            || target == .global(.localStarred)
            || target == .global(.localTrash)
    }

    private func isStarredDestination(_ destination: BrowserSource) -> Bool {
        switch destination {
        case .global(.localStarred), .account(_, .driveStarred):
            return true
        default:
            return false
        }
    }

    private func destinationAccountDID(for destination: BrowserSource) -> String? {
        if case .account(let did, _) = destination {
            return did
        }
        return nil
    }

    private func destinationLabel(for destination: BrowserSource) -> String {
        if case .account(let did, _) = destination {
            return "My Drive · \(accountDisplayName(did))"
        }
        return "On My Mac"
    }

    func failureNotice(for error: any Error, destination: BrowserSource) -> BrowserTransferNotice {
        if error as? DriveError == .vaultLocked, case .account(let did, _) = destination {
            return BrowserTransferNotice(
                tone: .warning,
                message: "\(destinationLabel(for: destination)) is locked. Unlock its vault to transfer files.",
                actionTitle: "Unlock Vault",
                action: .unlockVault(accountDID: did)
            )
        }
        if error as? DriveError == .disconnected
            || error as? DriveError == .uploadPermissionMissing
            || error is DriveSyncAuthError,
           case .account(let did, _) = destination {
            return BrowserTransferNotice(
                tone: .warning,
                message: "Reconnect \(accountDisplayName(did)) to transfer files to My Drive.",
                actionTitle: "Reconnect",
                action: .reconnectAccount(accountDID: did)
            )
        }
        return BrowserTransferNotice(
            tone: .error,
            message: DriveBrowser.describe(error)
        )
    }
}
