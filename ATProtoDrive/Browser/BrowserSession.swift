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
    var navigationGuard: NavigationGuard?
    var activeArchiveSession: ActiveArchiveSession?
    var activeDriveLens: DriveWorkspaceLens?
    var requestedDriveLens: DriveWorkspaceLens?
    private(set) var requestedDriveLensToken = 0
    var pendingDriveAction: DrivePendingAction?
    private(set) var pendingDriveActionToken = 0

    func openArchiveSession(_ archiveSession: ActiveArchiveSession) {
        if let navigationGuard, !navigationGuard.shouldAllow(.selectSource(selectedSource)) {
            return
        }
        requestStudioNavigation { [weak self] in
            guard let self else { return }
            self.activeArchiveSession = archiveSession
            self.isInspectorPresented = true
        }
    }

    func closeArchiveSession() {
        activeArchiveSession = nil
    }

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
        if activeArchiveSession != nil { return true }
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
            if path == target {
                guard activeArchiveSession != nil else { return }
                if let navigationGuard, !navigationGuard.shouldAllow(.goToLocation(source)) {
                    return
                }
                activeArchiveSession = nil
                return
            }
            if shouldGuardNavigation(to: target),
               let navigationGuard, !navigationGuard.shouldAllow(.goToLocation(source)) {
                return
            }
            requestStudioNavigation { [weak self] in
                self?.performNavigate(to: target)
            }
        } else {
            if selectedSource == source {
                guard activeArchiveSession != nil else { return }
                if let navigationGuard, !navigationGuard.shouldAllow(.goToLocation(source)) {
                    return
                }
                activeArchiveSession = nil
                return
            }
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
            if activeArchiveSession != nil {
                if let navigationGuard, !navigationGuard.shouldAllow(.selectSource(source)) {
                    return
                }
                activeArchiveSession = nil
            }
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
        activeArchiveSession = nil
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
        activeArchiveSession = nil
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
