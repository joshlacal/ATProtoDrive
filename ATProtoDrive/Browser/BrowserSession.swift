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
    let accountDID: String?
    let handleInternalDrop: @MainActor (BrowserSource, Set<UUID>) -> Bool
    let handleFileDrop: @MainActor (BrowserSource, [URL]) -> Bool

    func acceptsInternalDrop(on target: BrowserSource) -> Bool {
        guard !readOnly, !inTrash else { return false }
        if let accountDID {
            if source == .account(did: accountDID, destination: .teamDrives) {
                return target == .account(did: accountDID, destination: .teamDrives)
            }
            return target == .account(did: accountDID, destination: .drive)
        }
        return target == .global(.localDrive) || target == .global(.localStarred) || target == .global(.localTrash)
    }

    func acceptsFileDrop(on target: BrowserSource) -> Bool {
        guard !readOnly, !inTrash else { return false }
        if let accountDID {
            if source == .account(did: accountDID, destination: .teamDrives) {
                return target == .account(did: accountDID, destination: .teamDrives)
            }
            return target == .account(did: accountDID, destination: .drive)
        }
        return target == .global(.localDrive) || target == .global(.localStarred)
    }
}

@MainActor
@Observable
public final class BrowserSession {
    public var selectedSource: BrowserSource?
    public var path: BrowserPath?
    public var selectedItemIDs: Set<String>
    public private(set) var selectedReferences: [String: ResourceReference]
    public var inspectedSpaceRecord: SpaceRecordInspection?
    public var pendingStudioRecord: RecordLocator?
    @ObservationIgnored public private(set) weak var activeStudioSession: RecordStudioSession?
    @ObservationIgnored private var onCloseActiveStudio: (@MainActor () -> Void)?
    public var history: [BrowserPath]
    public private(set) var historyIndex: Int?
    public var openedPublicRepositories: [OpenedRepositorySummary]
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
            case .account(let did, .drive):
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
    var activeDriveDropTarget: DriveSidebarDropTarget?
    var navigationGuard: NavigationGuard?
    var activeDriveLens: DriveWorkspaceLens?
    var requestedDriveLens: DriveWorkspaceLens?
    private(set) var requestedDriveLensToken = 0
    var pendingDriveAction: DrivePendingAction?
    private(set) var pendingDriveActionToken = 0

    struct PendingDriveRecovery: Equatable, Sendable {
        let accountDID: String
        let teamSpaceURI: String?
        let action: DriveRecoveryRequest.Action
    }

    var pendingDriveRecovery: PendingDriveRecovery?
    private(set) var pendingDriveRecoveryToken = 0

    func requestDriveLens(_ lens: DriveWorkspaceLens, for accountDID: String) {
        let driveSource = BrowserSource.account(did: accountDID, destination: .drive)
        if selectedSource != driveSource {
            goToLocation(driveSource)
        }
        guard selectedSource == driveSource else { return }
        requestedDriveLens = lens
        requestedDriveLensToken &+= 1
    }

    func requestDriveRecovery(_ request: DriveRecoveryRequest) {
        switch request.target {
        case .personalDrive(let did):
            let driveSource = BrowserSource.account(did: did, destination: .drive)
            if selectedSource != driveSource {
                goToLocation(driveSource)
            }
            guard selectedSource == driveSource else { return }
        case .teamDrive(let did, let spaceURI):
            let teamSource = BrowserSource.account(did: did, destination: .teamDrives)
            var targetPath = BrowserPath(source: teamSource)
            targetPath.driveTeamSpaceURI = spaceURI
            if selectedSource != teamSource || path?.driveTeamSpaceURI != spaceURI {
                navigate(to: targetPath)
            }
            guard selectedSource == teamSource, path?.driveTeamSpaceURI == spaceURI else { return }
        }
        if request.action == .resolveConflict {
            pendingDriveRecovery = PendingDriveRecovery(
                accountDID: request.accountDID,
                teamSpaceURI: request.teamSpaceURI,
                action: .resolveConflict
            )
            pendingDriveRecoveryToken &+= 1
        }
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
        isInspectorPresented: Bool = false,
        columnVisibility: NavigationSplitViewVisibility = .all,
        sort: BrowserSort = BrowserSort(),
        searchQuery: SearchQuery = SearchQuery()
    ) {
        // Drive destinations have a root immediately. Creating it during
        // view layout would publish a second navigation in the same frame.
        let root = path == nil && history.isEmpty ? Self.driveRoot(selectedSource) : nil
        self.selectedSource = selectedSource
        self.path = path ?? root
        self.selectedItemIDs = selectedItemIDs
        self.selectedReferences = selectedReferences
        self.history = root.map { [$0] } ?? history
        self.historyIndex = root == nil ? historyIndex : 0
        self.openedPublicRepositories = openedPublicRepositories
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
        if let current = selectedSource, current.isDrive, source.isDrive,
           (current == source || (current.isLocalDrive && source.isLocalDrive)) {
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

    private func effectiveDriveSection(for browserPath: BrowserPath) -> String? {
        if let section = browserPath.driveSection {
            return section
        }
        switch browserPath.source {
        case .global(.localDrive): return DriveSection.files.rawValue
        case .global(.localRecent): return DriveSection.recent.rawValue
        case .global(.localStarred): return DriveSection.starred.rawValue
        case .global(.localTrash): return DriveSection.trash.rawValue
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

    public func registerActiveStudio(
        _ studioSession: RecordStudioSession,
        onClose: @escaping @MainActor () -> Void
    ) {
        activeStudioSession = studioSession
        onCloseActiveStudio = onClose
    }

    public func unregisterActiveStudio(_ studioSession: RecordStudioSession) {
        guard activeStudioSession === studioSession else { return }
        activeStudioSession = nil
        onCloseActiveStudio = nil
    }

    public func closeActiveStudio() {
        let close = onCloseActiveStudio
        activeStudioSession = nil
        onCloseActiveStudio = nil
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
        guard selectedSource != source else { return }
        if let navigationGuard, !navigationGuard.shouldAllow(.selectSource(source)) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performSelectSource(source)
        }
    }

    private func performSelectSource(_ source: BrowserSource?) {
        guard selectedSource != source else { return }
        selectSourceUnchecked(source)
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
        guard path != newPath else { return }
        if shouldGuardNavigation(to: newPath),
           let navigationGuard, !navigationGuard.shouldAllow(.navigate(newPath)) {
            return
        }
        requestStudioNavigation { [weak self] in
            self?.performNavigate(to: newPath)
        }
    }

    private func performNavigate(to newPath: BrowserPath) {
        guard path != newPath else { return }
        navigateUnchecked(to: newPath)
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
