import AppKit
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
    public var selectedSource: BrowserSource?
    public var path: BrowserPath?
    public var recoverySection: BrowserRecoverySection
    public var recoveryAccountDID: String?
    public var activityAccountFilter: BrowserActivityAccountFilter
    public var selectedItemIDs: Set<String>
    public private(set) var selectedReferences: [String: ResourceReference]
    public var inspectedSpaceRecord: SpaceRecordInspection?
    public var pendingStudioRecord: RecordLocator?
    @ObservationIgnored public private(set) weak var activeStudioSession: RecordStudioSession?
    @ObservationIgnored private var onCloseActiveStudio: (@MainActor () -> Void)?
    @ObservationIgnored private var onSaveActiveStudio: (@MainActor () async -> Bool)?
    private var activeStudioRegistrationToken = 0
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

    public enum UnsavedEditsCloseReason: Equatable, Sendable {
        case closeWindow
        case terminateApplication
    }

    public enum UnsavedEditsPromptChoice: Equatable, Sendable {
        case save
        case discard
        case cancel
    }

    public enum UnsavedEditsDecisionOutcome: Equatable, Sendable {
        case proceed
        case cancelled
    }

    public struct UnsavedStudioDraftDescriptor: Equatable, Sendable {
        public let title: String
        public let isNewDocument: Bool
        public let canSave: Bool
        public let isRecordStudio: Bool

        public init(
            title: String,
            isNewDocument: Bool,
            canSave: Bool,
            isRecordStudio: Bool
        ) {
            self.title = title
            self.isNewDocument = isNewDocument
            self.canSave = canSave
            self.isRecordStudio = isRecordStudio
        }
    }

    public typealias UnsavedEditsPromptHandler = @MainActor (
        UnsavedStudioDraftDescriptor,
        UnsavedEditsCloseReason,
        NSWindow?
    ) async -> UnsavedEditsPromptChoice

    @MainActor
    struct DocumentStudioHook {
        let ownerID: UUID
        let isDirty: @MainActor () -> Bool
        let canSave: @MainActor () -> Bool
        let displayTitle: @MainActor () -> String
        let isNewDocument: @MainActor () -> Bool
        let save: @MainActor () async -> Bool
        let discard: @MainActor () -> Void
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
                 .account(let did, .driveStarred), .account(let did, .driveTrash):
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
    var documentStudioHook: DocumentStudioHook?
    var activeDriveLens: DriveWorkspaceLens?
    var requestedDriveLens: DriveWorkspaceLens?
    private(set) var requestedDriveLensToken = 0
    var pendingDriveAction: DrivePendingAction?
    private(set) var pendingDriveActionToken = 0

    func requestDriveLens(_ lens: DriveWorkspaceLens, for accountDID: String) {
        if selectedSource?.accountDriveDID != accountDID {
            goToLocation(.account(did: accountDID, destination: .drive))
        }
        guard selectedSource?.accountDriveDID == accountDID else { return }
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
        if newPath.driveFolder != currentPath.driveFolder {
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

    public func registerActiveStudio(
        _ studioSession: RecordStudioSession,
        onSave: (@MainActor () async -> Bool)? = nil,
        onClose: @escaping @MainActor () -> Void
    ) {
        activeStudioSession = studioSession
        onSaveActiveStudio = onSave
        onCloseActiveStudio = onClose
        activeStudioRegistrationToken &+= 1
    }

    public func unregisterActiveStudio(_ studioSession: RecordStudioSession) {
        guard activeStudioSession === studioSession else { return }
        activeStudioSession = nil
        onSaveActiveStudio = nil
        onCloseActiveStudio = nil
        activeStudioRegistrationToken &+= 1
    }

    public func closeActiveStudio() {
        let close = onCloseActiveStudio
        activeStudioSession = nil
        onSaveActiveStudio = nil
        onCloseActiveStudio = nil
        activeStudioRegistrationToken &+= 1
        close?()
    }

    /// Unified dirty-state signal across both Record Studio and Document Studio
    /// for synchronizing `NSWindow.isDocumentEdited` and close/quit guards.
    public var hasUnsavedStudioEdits: Bool {
        _ = activeStudioRegistrationToken
        if let studio = activeStudioSession, studio.isDirty {
            return true
        }
        if let hook = documentStudioHook, hook.isDirty() {
            return true
        }
        return false
    }

    /// Resolves any pending debounced Record Studio diff and returns a descriptor
    /// for the currently dirty studio draft, or `nil` if the window is clean.
    public func unsavedStudioDraftDescriptor() -> UnsavedStudioDraftDescriptor? {
        _ = activeStudioRegistrationToken
        if let studio = activeStudioSession {
            studio.flushPendingDiffIfNeeded()
            if studio.isDirty {
                let hasSavePath = onSaveActiveStudio != nil || studio.saveHandler != nil
                return UnsavedStudioDraftDescriptor(
                    title: studio.displayTitle,
                    isNewDocument: !studio.isEditing,
                    canSave: studio.canSave && hasSavePath,
                    isRecordStudio: true
                )
            }
        }
        if let hook = documentStudioHook, hook.isDirty() {
            return UnsavedStudioDraftDescriptor(
                title: hook.displayTitle(),
                isNewDocument: hook.isNewDocument(),
                canSave: hook.canSave(),
                isRecordStudio: false
            )
        }
        return nil
    }

    /// Coordinates an unsaved-changes Save / Cancel / Discard decision for window close
    /// or application termination across both Record Studio and Document Studio.
    public func requestUnsavedEditsDecision(
        reason: UnsavedEditsCloseReason,
        window: NSWindow? = nil,
        prompt: UnsavedEditsPromptHandler? = nil,
        onProceed: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void = {}
    ) {
        Task { @MainActor in
            let outcome = await requestUnsavedEditsDecision(
                reason: reason,
                window: window,
                prompt: prompt
            )
            switch outcome {
            case .proceed:
                onProceed()
            case .cancelled:
                onCancel()
            }
        }
    }

    public func requestUnsavedEditsDecision(
        reason: UnsavedEditsCloseReason,
        window: NSWindow? = nil,
        prompt: UnsavedEditsPromptHandler? = nil
    ) async -> UnsavedEditsDecisionOutcome {
        guard let descriptor = unsavedStudioDraftDescriptor() else {
            return .proceed
        }

        let promptHandler = prompt ?? Self.presentUnsavedEditsAlert
        let choice = await promptHandler(descriptor, reason, window)

        switch choice {
        case .cancel:
            return .cancelled

        case .discard:
            if descriptor.isRecordStudio {
                activeStudioSession?.revertDraft()
                closeActiveStudio()
            } else {
                documentStudioHook?.discard()
            }
            return .proceed

        case .save:
            guard descriptor.canSave else {
                return .cancelled
            }
            let saved: Bool
            if descriptor.isRecordStudio {
                if let handler = onSaveActiveStudio ?? activeStudioSession?.saveHandler {
                    saved = await handler()
                } else {
                    saved = false
                }
            } else if let hook = documentStudioHook {
                saved = await hook.save()
            } else {
                saved = false
            }
            guard saved, unsavedStudioDraftDescriptor() == nil else {
                return .cancelled
            }
            return .proceed
        }
    }

    private static func presentUnsavedEditsAlert(
        _ descriptor: UnsavedStudioDraftDescriptor,
        reason: UnsavedEditsCloseReason,
        window: NSWindow?
    ) async -> UnsavedEditsPromptChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Do you want to save the changes made to “\(descriptor.title)”?"
        switch reason {
        case .closeWindow:
            alert.informativeText = descriptor.canSave
                ? "Your changes will be lost if you close this window without saving."
                : "This draft cannot be saved right now. Keep editing to fix any validation issues, or discard your unsaved changes."
        case .terminateApplication:
            alert.informativeText = descriptor.canSave
                ? "Your changes will be lost if you quit ATProtoDrive without saving."
                : "This draft cannot be saved right now. Cancel quitting to keep editing, or discard your unsaved changes."
        }

        if descriptor.canSave {
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            let discardButton = alert.addButton(withTitle: "Discard Changes")
            discardButton.hasDestructiveAction = true
        } else {
            alert.addButton(withTitle: "Keep Editing")
            let discardButton = alert.addButton(withTitle: "Discard Changes")
            discardButton.hasDestructiveAction = true
        }

        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { modalResponse in
                    continuation.resume(returning: modalResponse)
                }
            }
        } else {
            response = alert.runModal()
        }

        if descriptor.canSave {
            switch response {
            case .alertFirstButtonReturn:
                return .save
            case .alertThirdButtonReturn:
                return .discard
            default:
                return .cancel
            }
        } else {
            switch response {
            case .alertSecondButtonReturn:
                return .discard
            default:
                return .cancel
            }
        }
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
}

extension BrowserPath {
    var driveRootAfterRemoval: BrowserPath {
        var root = self
        root.driveFolder = nil
        root.driveSelection = nil
        if root.driveSection == DriveSection.files.rawValue { root.driveSection = nil }
        return root
    }
}
