import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum DriveSection: String, CaseIterable, Identifiable, Sendable {
    case files = "Files", recent = "Recent", starred = "Starred", trash = "Trash"
    var id: Self { self }
    var icon: String {
        switch self {
        case .files: "folder"
        case .recent: "clock"
        case .starred: "star"
        case .trash: "trash"
        }
    }

    var localSource: BrowserSource {
        switch self {
        case .files: .global(.localDrive)
        case .recent: .global(.localRecent)
        case .starred: .global(.localStarred)
        case .trash: .global(.localTrash)
        }
    }
}

enum DriveSort: String, CaseIterable, Identifiable, Sendable {
    case name = "Name", date = "Date modified", size = "Size", kind = "Kind"
    var id: Self { self }
}

enum DriveFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All types", folders = "Folders", images = "Images", documents = "Documents", media = "Audio & video", archives = "Archives"
    var id: Self { self }

    func matches(_ item: DriveItem) -> Bool {
        // Folders can have names like Reports.csv or Photos.atdlock.
        if item.isFolder { return self == .all || self == .folders }
        switch self {
        case .all: return true
        case .folders: return false
        case .images: return item.contentType.conforms(to: .image)
        case .documents: return item.contentType.conforms(to: .text) || item.contentType.conforms(to: .pdf)
            || ["md", "csv", "docx", "xlsx", "pptx", "pages", "numbers", "key", "odt"].contains(item.fileExtension)
        case .media: return item.contentType.conforms(to: .audiovisualContent)
        case .archives: return item.contentType.conforms(to: .archive) || item.fileExtension == DriveArchive.fileExtension
        }
    }
}

enum DriveCriterion: String, CaseIterable, Identifiable, Sendable {
    case any = "Any item", starred = "Starred", versions = "With earlier versions", large = "10 MB or larger"
    var id: Self { self }

    func matches(_ item: DriveItem) -> Bool {
        switch self {
        case .any: true
        case .starred: item.starred
        case .versions: item.versions.count > 1
        case .large: (item.current?.size ?? 0) >= 10_000_000
        }
    }
}

struct DriveOrder: SortComparator, Sendable {
    let field: DriveSort
    var order: SortOrder = .forward

    func compare(_ a: DriveItem, _ b: DriveItem) -> ComparisonResult {
        let result: ComparisonResult
        switch field {
        case .name: result = a.name.localizedStandardCompare(b.name)
        case .date: result = (a.trashedAt ?? a.modified).compare(b.trashedAt ?? b.modified)
        case .kind: result = a.typeLabel.localizedStandardCompare(b.typeLabel)
        case .size:
            let left = a.current?.size ?? 0, right = b.current?.size ?? 0
            result = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        }
        if result == .orderedSame || order == .forward { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }

    func compare(_ a: DriveItem, _ b: DriveItem, index: DriveCatalogIndex) -> ComparisonResult {
        let result: ComparisonResult
        switch field {
        case .name: result = a.name.localizedStandardCompare(b.name)
        case .date: result = (a.trashedAt ?? a.modified).compare(b.trashedAt ?? b.modified)
        case .kind: result = index.typeLabel(for: a).localizedStandardCompare(index.typeLabel(for: b))
        case .size:
            let left = a.current?.size ?? 0, right = b.current?.size ?? 0
            result = left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
        }
        if result == .orderedSame || order == .forward { return result }
        return result == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}

struct DriveQuery: Equatable, Sendable {
    var folder: UUID?
    var section: DriveSection = .files
    var search = ""
    var filter: DriveFilter = .all
    var criterion: DriveCriterion = .any
    var searchInFolder = false
    var sort: DriveSort = .name
    var ascending = true

    var term: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var hasFilters: Bool { filter != .all || criterion != .any }
    var showsLocation: Bool { section != .files || !term.isEmpty }
    var scopedFolder: UUID? { section == .files && searchInFolder && !term.isEmpty ? folder : nil }

    mutating func clearFilters() {
        filter = .all
        criterion = .any
    }

    var sortOrder: [DriveOrder] {
        get { [DriveOrder(field: sort, order: ascending ? .forward : .reverse)] }
        set {
            guard let first = newValue.first else { return }
            sort = first.field
            ascending = first.order == .forward
        }
    }

    func results(in catalog: DriveCatalog) -> [DriveItem] {
        results(in: catalog, index: DriveCatalogIndex(catalog: catalog))
    }

    func results(in catalog: DriveCatalog, index: DriveCatalogIndex) -> [DriveItem] {
        let text = term, scope = scopedFolder
        let candidates: [DriveItem]
        switch section {
        case .trash:
            candidates = index.topLevelTrashed
        case .files:
            if text.isEmpty {
                if let folder, index.isTrashed(id: folder) {
                    candidates = []
                } else {
                    candidates = index.children(of: folder)
                }
            } else if let scope {
                candidates = index.activeDescendants(of: scope)
            } else {
                candidates = index.activeItems
            }
        case .recent:
            candidates = index.activeFiles
        case .starred:
            candidates = index.activeStarred
        }
        let items = candidates.filter { item in
            if !text.isEmpty && !item.name.localizedStandardContains(text) { return false }
            return criterion.matches(item) && index.matches(filter, item: item)
        }
        let comparator = DriveOrder(field: sort, order: ascending ? .forward : .reverse)
        return items.sorted { a, b in
            if section == .files && a.isFolder != b.isFolder { return a.isFolder }
            let order = comparator.compare(a, b, index: index)
            if order != .orderedSame { return order == .orderedAscending }
            let names = a.name.localizedStandardCompare(b.name)
            return names == .orderedSame ? a.id.uuidString < b.id.uuidString : names == .orderedAscending
        }
    }
}

enum DriveDialog: Identifiable {
    case newFolder, rename(DriveItem), move, document(DriveItem?, String), versions(DriveItem)
    case group(Set<UUID>, parent: UUID?)
    case goToFolder
    case compare(DriveItem)
    case share, shareFolder(DriveItem), manageSharedFolder(DriveItem), sharingIdentitySetup
    case safetyNumber(did: String, handle: String?, localKey: DriveSharingPublicKey, remoteKey: DriveSharingPublicKey)
    case backup, backupSelection(DriveCatalog), recover, openBackup(DriveItem), offline, encryption
    case finderUpdate(DriveFinderUpdate), repair
    var id: String {
        switch self {
        case .newFolder: "newFolder"
        case .group: "group"
        case .rename: "rename"
        case .move: "move"
        case .document: "document"
        case .versions: "versions"
        case .goToFolder: "goToFolder"
        case .compare: "compare"
        case .share: "share"
        case .shareFolder(let item): "shareFolder-\(item.id.uuidString)"
        case .manageSharedFolder(let item): "manageSharedFolder-\(item.id.uuidString)"
        case .sharingIdentitySetup: "sharingIdentitySetup"
        case .safetyNumber(let did, _, _, _): "safetyNumber-\(did)"
        case .offline: "offline"
        case .encryption: "encryption"
        case .backup: "backup"
        case .backupSelection: "backupSelection"
        case .finderUpdate: "finderUpdate"
        case .recover: "recover"
        case .repair: "repair"
        case .openBackup: "openBackup"
        }
    }
}

enum DriveWorkspaceLens: String, CaseIterable, Identifiable, Hashable, Sendable {
    case offlineSync = "Offline Sync"
    case vault = "Labyrinth Vault"
    case storage = "Storage"

    var id: Self { self }

    var symbolName: String {
        switch self {
        case .offlineSync: "icloud.and.arrow.down"
        case .vault: "lock.shield.fill"
        case .storage: "internaldrive"
        }
    }
}

enum DriveComparisonMode: Identifiable {
    case versionHistory(DriveItem)
    case finderUpdate(DriveFinderUpdate)
    case offlineConflicts([DriveConflictItem])
    case serverRollback(DriveRepair)

    var id: String {
        switch self {
        case .versionHistory(let item): "versionHistory-\(item.id.uuidString)"
        case .finderUpdate: "finderUpdate"
        case .offlineConflicts(let conflicts):
            "offlineConflicts-" + conflicts.map(\.id.uuidString).joined(separator: ",")
        case .serverRollback(let plan):
            "serverRollback-\(plan.localRevision ?? -1)-\(plan.missing.count)-\(plan.outdated.count)-\(plan.lost.count)"
        }
    }
}

enum DriveInlineRenameSurface: Equatable {
    case canvas
    case inspector
}

struct DriveInlineRename: Equatable {
    let itemID: UUID
    let surface: DriveInlineRenameSurface
}

enum DrivePreviewState: Equatable, Sendable {
    case idle
    case loading(itemID: UUID?, bytesCompleted: Int64, totalBytes: Int64?)
    case ready(URL)
    case failed(String)

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var readyURL: URL? {
        if case .ready(let url) = self { return url }
        return nil
    }
}

enum PendingStageTransition: Equatable {
    case close
    case edit(DriveItem)
    case quickLook(DriveItem)
    case newTextDocument
    case railSelect(DriveItem)
    case railOpen(DriveItem)
    case railSpace(DriveItem)
    case sessionNavigation(BrowserSession.NavigationTransition)
}

@MainActor @Observable
final class DriveBrowser {
    let windowID = UUID()
    let thumbnails = DriveThumbnails()
    private let source: any DriveStorage
    private let replica: DriveReplica?
    private(set) var offlineStatus: DriveReplica.Status?
    private(set) var offlineConflicts: [DriveConflictItem] = []
    private(set) var catalogLevelOfflineConflict = false
    var offlineConflict: Bool { !offlineConflicts.isEmpty || catalogLevelOfflineConflict }
    var hasOfflineConflicts: Bool { offlineConflict }
    var comparison: DriveComparisonMode?
    var remoteStorage: any DriveStorage { source }
    @ObservationIgnored private var syncAfterWrite = false
    var storage: any DriveStorage {
        if let replica, offlineStatus != nil { return replica }
        return source
    }
    var hasLocalContent: Bool {
        storage is DiskDriveStorage || offlineStatus != nil
    }
    let library: DriveLibrary
    let account: AccountStore.Account?
    let teamDrive: TeamDriveMetadata?
    let queue: TransferQueue
    let readOnly: Bool
    var cloud: (any DriveCloudStorage)? { source as? any DriveCloudStorage }
    /// A drive in the format before storage v3, which can still be encrypted in place.
    private let locksRoot: URL
    private let syncStateRoot: URL
    var spaceStorage: SpaceDriveStorage? { source as? SpaceDriveStorage }
    var teamStorage: TeamDriveStorage? { source as? TeamDriveStorage }
    var libraryKey: String? { teamDrive.map { TeamDriveMetadata.replicaKey(for: $0.spaceURI) } ?? account?.id }
    private var newerItems = 0
    /// The server has an older copy than this Mac has seen.
    private(set) var rolledBack = false
    private(set) var repairPlan: DriveRepair?
    private var dropped: [String] = []
    var onLocalChange: (@MainActor (_ accountID: String?) -> Void)?
    var onVaultUnlocked: (@MainActor (_ accountID: String?) -> Void)?
    var onVaultLocked: (@MainActor (_ accountID: String?) async -> Void)?
    var onTeamLocalChange: (@MainActor (_ spaceURI: String) -> Void)?
    var onTeamVaultUnlocked: (@MainActor (_ spaceURI: String) -> Void)?
    var onTeamVaultLocked: (@MainActor (_ spaceURI: String) async -> Void)?
    var onOpenFolder: (@MainActor (_ folder: DriveItem) -> Void)?
    var onSessionNavigation: (@MainActor (_ transition: BrowserSession.NavigationTransition) -> Void)?
    private(set) var visible: [DriveItem] = []
    private(set) var catalogIndex = DriveCatalogIndex.empty
    private(set) var catalog = DriveCatalog() {
        didSet {
            refreshVisible()
            if let selected, oldValue.items[selected.id]?.current != selected.current {
                invalidateQuickLook()
            }
        }
    }
    var searchText = "" {
        didSet {
            guard !suppressingSearchDebounce, oldValue != searchText else { return }
            scheduleSearch(for: searchText)
        }
    }
    @ObservationIgnored var searchDebounce: Duration = .milliseconds(120)
    private(set) var isSearching = false
    @ObservationIgnored private var suppressingSearchDebounce = false
    @ObservationIgnored private var suppressingQueryRefresh = false
    @ObservationIgnored private var catalogVersion: UInt64 = 0
    @ObservationIgnored private var queryGeneration: UInt64 = 0
    @ObservationIgnored private var queryTask: Task<Void, Never>?
    var query = DriveQuery() {
        didSet {
            guard !suppressingQueryRefresh else { return }
            if oldValue != query {
                let pendingSearch = searchText != query.search ? searchText : nil
                cancelPendingQuery()
                interaction &+= 1
                inlineRename = nil
                if oldValue.search != query.search
                    || oldValue.section != query.section
                    || oldValue.folder != query.folder {
                    syncSearchText(to: query.search)
                    refreshVisible()
                } else {
                    refreshVisible()
                    if let pendingSearch {
                        scheduleSearch(for: pendingSearch)
                    }
                }
            }
        }
    }
    var selection = Set<UUID>() {
        didSet {
            if oldValue != selection {
                interaction &+= 1
                if let active = inlineRename, selection != [active.itemID] {
                    inlineRename = nil
                }
                invalidateQuickLook()
            }
        }
    }
    var inlineRename: DriveInlineRename?
    @ObservationIgnored private var interaction: UInt = 0

    enum ResultKind { case added, renamed, restored }

    struct HiddenResult {
        let ids: Set<UUID>
        let target: DriveItem
        let kind: ResultKind

        func title(in catalog: DriveCatalog, root: String) -> String {
            title(in: DriveCatalogIndex(catalog: catalog), root: root)
        }

        func title(in index: DriveCatalogIndex, root: String) -> String {
            switch kind {
            case .restored:
                let folder = index.locationPath(for: target, root: root, compact: true)
                return ids.count == 1 ? "Restored to \(folder)" : "\(ids.count) restored · First in \(folder)"
            case .renamed: return "Renamed · No longer matches this view"
            case .added: return ids.count == 1 ? "Added outside this view" : "\(ids.count) added outside this view"
            }
        }
    }

    private(set) var hiddenResult: HiddenResult?
    func dismissResult() { hiddenResult = nil }

    var loaded = false
    var setupRequired = false
    var vaultLocked = false
    var isEncrypted = false
    var busy: String?
    var problem: String?
    var notice: String?
    var dialog: DriveDialog?
    var deletion: DriveDeletion?
    var activeLens: DriveWorkspaceLens?
    var isShowingStorageLens: Bool {
        get { activeLens == .storage }
        set {
            if newValue {
                activeLens = .storage
            } else if activeLens == .storage {
                activeLens = nil
            }
        }
    }
    private(set) var pinnedOfflineItemIDs: Set<UUID> = []
    private(set) var togglingOfflineItemIDs: Set<UUID> = []
    @ObservationIgnored private var offlineAvailabilityTask: Task<Void, Never>?
    private(set) var usage: DriveUsage?
    private(set) var isMeasuringUsage = false
    @ObservationIgnored private var usageTask: Task<Void, Never>?
    var stage: DriveWorkspaceStage?
    var pendingStageTransition: PendingStageTransition?
    var popOutPreview: URL? {
        didSet {
            if popOutPreview == nil, let popOutPreviewDirectory {
                try? FileManager.default.removeItem(at: popOutPreviewDirectory)
                self.popOutPreviewDirectory = nil
            }
        }
    }
    var popOutPreviewItems: [URL] = []
    private(set) var popOutPreviewDirectory: URL?
    var movePopoverPresented = false
    var previewState: DrivePreviewState = .idle
    var isPreparingPreview: Bool { previewState.isLoading }
    var preview: URL?
    private(set) var previewDirectory: URL?
    private struct CachedPreview {
        let versionID: UUID
        let file: URL
        let directory: URL
    }
    private static let maxCachedPreviews = 24
    private static let maxLocalPopOutPrewarmItems = 20
    private static let maxLocalPopOutItemBytes: Int64 = 16 * 1024 * 1024
    @ObservationIgnored private var pendingPreview: (item: DriveItem, request: UUID)?
    @ObservationIgnored private var previewRequestID: UUID?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewRead: Task<URL, Error>?
    @ObservationIgnored private var cachedPreviews: [UUID: CachedPreview] = [:]
    @ObservationIgnored private var cachedPreviewOrder: [UUID] = []
    var hasActiveEditorStage: Bool { stage?.draft != nil }
    var job: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadingID = UUID()
    @ObservationIgnored private var resume: Task<Void, Never>?
    @ObservationIgnored private var lastToken = 0
    @ObservationIgnored private var pendingReload = false
    @ObservationIgnored private var pendingSelection: UUID?
    @ObservationIgnored private nonisolated(unsafe) var vaultLockObserver: (any NSObjectProtocol)?

    private var vaultSpaceURI: String? {
        guard !readOnly else { return nil }
        if let uri = cloud?.spaceURI, !uri.isEmpty {
            return uri
        }
        if let teamDrive, !teamDrive.spaceURI.isEmpty {
            return teamDrive.spaceURI
        }
        if let account {
            return try? SpaceDriveStorage.personalSpaceURI(forAccountDID: account.id)
        }
        return nil
    }

    private var isCloudVault: Bool {
        !readOnly && (account != nil || teamDrive != nil || cloud != nil)
    }

    private static func buildIndex(for catalog: DriveCatalog) async -> DriveCatalogIndex {
        if catalog.items.isEmpty { return .empty }
        return await Task.detached(priority: .userInitiated) {
            DriveCatalogIndex(catalog: catalog)
        }.value
    }

    private func syncSearchText(to value: String) {
        suppressingSearchDebounce = true
        searchText = value
        suppressingSearchDebounce = false
    }

    private func cancelPendingQuery() {
        queryTask?.cancel()
        queryTask = nil
        queryGeneration &+= 1
        isSearching = false
    }

    func clearSearch() {
        cancelPendingQuery()
        syncSearchText(to: "")
        if !query.search.isEmpty {
            query.search = ""
        }
    }

    private func scheduleSearch(for text: String) {
        cancelPendingQuery()
        interaction &+= 1
        inlineRename = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if query.search != text {
                query.search = text
            }
            return
        }
        let generation = queryGeneration
        let snapshot = catalog
        let index = catalogIndex
        let snapshotVersion = catalogVersion
        var nextQuery = query
        nextQuery.search = text
        let targetQuery = nextQuery
        let debounce = searchDebounce
        isSearching = true
        queryTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let computed = await Task.detached(priority: .userInitiated) { [targetQuery, snapshot, index] in
                targetQuery.results(in: snapshot, index: index)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.commitAsyncQueryResult(
                computed,
                for: targetQuery,
                generation: generation,
                catalogVersion: snapshotVersion,
                catalogRevision: snapshot.revision
            )
        }
    }

    private func commitAsyncQueryResult(
        _ results: [DriveItem],
        for targetQuery: DriveQuery,
        generation: UInt64,
        catalogVersion expectedVersion: UInt64,
        catalogRevision: Int
    ) {
        guard queryGeneration == generation,
              catalogVersion == expectedVersion,
              catalog.revision == catalogRevision else { return }
        isSearching = false
        queryTask = nil
        suppressingQueryRefresh = true
        query = targetQuery
        suppressingQueryRefresh = false
        applyVisible(results)
    }

    private func setCatalog(_ latest: DriveCatalog, index: DriveCatalogIndex? = nil) {
        cancelPendingQuery()
        catalogIndex = index ?? (latest.items.isEmpty ? .empty : DriveCatalogIndex(catalog: latest))
        catalogVersion &+= 1
        catalog = latest
    }

    // Only successful reads and writes describe valid destinations. A temporary
    // empty catalog during a vault lock or failed load must not reset navigation.
    private func install(_ latest: DriveCatalog, index: DriveCatalogIndex? = nil) {
        let pendingSearch = searchText != query.search ? searchText : nil
        setCatalog(latest, index: index)
        if let folder = query.folder, (try? latest.folder(folder)) == nil {
            query.folder = nil
        }
        if let pendingSearch {
            syncSearchText(to: pendingSearch)
            scheduleSearch(for: pendingSearch)
        }
        if isShowingStorageLens {
            refreshUsage()
        }
        if activeLens == .offlineSync {
            refreshOfflineAvailability()
        }
    }

    private func refreshVisible() {
        applyVisible(query.results(in: catalog, index: catalogIndex))
    }

    private func applyVisible(_ results: [DriveItem]) {
        visible = results
        if !selection.isEmpty {
            let valid = isShowingStorageLens ? Set(catalog.items.keys) : Set(visible.map(\.id))
            selection.formIntersection(valid)
        }
        if let hiddenResult { reportHidden(hiddenResult.ids, kind: hiddenResult.kind) }
    }

    /// Recheck visibility and parentage on filter changes, reloads and offline sync.
    private func reportHidden(_ ids: Set<UUID>, kind: ResultKind) {
        let hidden = ids.subtracting(visible.lazy.map(\.id)).compactMap { catalog.items[$0] }
            .filter { !catalogIndex.isTrashed($0) }
        guard let target = hidden.min(by: { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }) else {
            hiddenResult = nil
            return
        }
        hiddenResult = HiddenResult(ids: Set(hidden.map(\.id)), target: target, kind: kind)
    }

    /// Keep the revision and selection that a dialog was opened against. A
    /// concurrent edit must fail the storage comparison, never replace a draft.
    func refreshIfNeeded() async {
        guard pendingReload || (!readOnly && lastToken != library.token(libraryKey)) else { return }
        await load(synchronize: false)
    }

    var accounts: Set<String> { account.map { [$0.id] } ?? [] }
    var selected: DriveItem? { selection.count == 1 ? selection.first.flatMap { catalog.items[$0] } : nil }
    var canAdd: Bool { !readOnly && query.section == .files && query.term.isEmpty && loaded && busy == nil }
    var canMutateActiveItems: Bool { !readOnly && query.section != .trash && loaded && busy == nil }
    var progress: TransferJobRecord? { job.flatMap { queue.job(id: $0) } }
    var waitingLabel: String? { library.waits(account?.id).map { "Waiting for your server until \(DriveError.time($0))" } }
    var busyLabel: String? { busy.map { waitingLabel ?? $0 } }

    var newerItemsNote: String? {
        switch newerItems {
        case 0: nil
        case 1: "1 item was made with a newer version of ATProtoDrive. Update the app to see it."
        default: "\(newerItems) items were made with a newer version of ATProtoDrive. Update the app to see them."
        }
    }

    var droppedNote: String? {
        guard !dropped.isEmpty else { return nil }
        let shown = dropped.count > 4 ? dropped.prefix(3) + ["\(dropped.count - 3) other files"] : dropped[...]
        let names = Array(shown).formatted(.list(type: .and))
        return dropped.count == 1
            ? "The latest version of \(names) is no longer on the server or on this Mac, so it could not be kept."
            : "The latest versions of \(names) are no longer on the server or on this Mac, so they could not be kept."
    }

    func dismissDropped() async {
        do {
            try await replica?.acknowledgeDropped()
            dropped = []
        } catch { problem = Self.describe(error) }
    }

    var selectedAreStarred: Bool { selection.allSatisfy { catalog.items[$0]?.starred == true } }

    func canInlineRename(_ item: DriveItem) -> Bool {
        canMutateActiveItems && dialog == nil && catalog.items[item.id] != nil
    }

    func beginInlineRename(_ item: DriveItem, surface: DriveInlineRenameSurface) {
        guard canInlineRename(item) else { return }
        problem = nil
        if selection != [item.id] {
            selection = [item.id]
        }
        inlineRename = DriveInlineRename(itemID: item.id, surface: surface)
    }

    func cancelInlineRename() {
        inlineRename = nil
    }

    @discardableResult
    func commitInlineRename(for item: DriveItem, proposedName: String) -> Bool {
        guard canInlineRename(item) else {
            inlineRename = nil
            return false
        }
        let review = DriveNameReview(catalog: catalog, folder: item.parent, item: item).check(proposedName)
        switch review {
        case .empty, .unchanged:
            inlineRename = nil
            return true
        case .available:
            inlineRename = nil
            rename(item.id, to: proposedName)
            return true
        case .occupied(let suggestion):
            problem = "An item named “\(proposedName)” already exists in this folder. Try “\(suggestion)”."
            return false
        case .invalid(let reason):
            problem = reason
            return false
        }
    }

    init(storage: any DriveStorage, library: DriveLibrary, account: AccountStore.Account? = nil,
         queue: TransferQueue, readOnly: Bool = false, teamDrive: TeamDriveMetadata? = nil,
         locksRoot: URL = DriveSharedContainer.locksRootURL(),
         syncStateRoot: URL = DriveSharedContainer.syncStateRootURL()) {
        self.source = storage
        self.teamDrive = teamDrive
        if readOnly {
            self.replica = nil
        } else if let teamDrive {
            self.replica = library.replica(forTeamSpaceURI: teamDrive.spaceURI)
        } else {
            self.replica = account.map { library.replica(for: $0.id) }
        }
        self.library = library
        self.account = account
        self.queue = queue
        self.readOnly = readOnly
        self.isEncrypted = teamDrive != nil
        self.locksRoot = locksRoot
        self.syncStateRoot = syncStateRoot
        if let targetSpaceURI = self.vaultSpaceURI {
            self.vaultLockObserver = NotificationCenter.default.addObserver(
                forName: SpaceVaultLockRegistry.vaultDidLockNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let lockedURI = notification.userInfo?[SpaceVaultLockRegistry.spaceURIUserInfoKey] as? String,
                      lockedURI == targetSpaceURI else {
                    return
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleVaultLocked()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleVaultLocked()
                    }
                }
            }
        }
    }

    deinit {
        if let vaultLockObserver {
            NotificationCenter.default.removeObserver(vaultLockObserver)
        }
    }

    /// In a folder, go up from the folder itself. In a flat list, reveal
    /// the selected result in its own folder, even after a drive-wide search.
    var enclosingFolderChild: DriveItem? {
        guard loaded, busy == nil, dialog == nil, comparison == nil, preview == nil, query.section != .trash else { return nil }
        if query.showsLocation {
            guard let selected, !catalogIndex.isTrashed(selected) else { return nil }
            return selected
        }
        guard let id = query.folder, let folder = catalog.items[id], folder.isFolder,
              !catalogIndex.isTrashed(folder) else { return nil }
        return folder
    }

    func breadcrumbChild(of ancestor: UUID?) -> UUID? {
        guard query.section == .files, query.term.isEmpty, let id = query.folder,
              let folder = catalog.items[id] else { return nil }
        return (catalogIndex.ancestors(of: folder) + [folder]).first { $0.parent == ancestor }?.id
    }

    func navigate(to folder: UUID?, section: DriveSection, selecting id: UUID? = nil) {
        cancelPendingQuery()
        syncSearchText(to: "")
        dismissResult()
        inlineRename = nil
        selection.removeAll()
        var destination = DriveQuery(folder: folder, section: section)
        if section == .recent || section == .trash {
            destination.sort = .date
            destination.ascending = false
        }
        if loaded, let folder, (try? catalog.folder(folder)) == nil { destination.folder = nil }
        query = destination
        pendingSelection = id
        if loaded { selectDestination() }
    }

    private func selectDestination() {
        guard let id = pendingSelection else { return }
        pendingSelection = nil
        if visible.contains(where: { $0.id == id }) { selection = [id] }
    }

    func load(synchronize: Bool = true) async {
        guard busy == nil, dialog == nil, comparison == nil, !hasActiveEditorStage else { pendingReload = true; return }
        pendingReload = false
        let generation = library.token(libraryKey)
        let token = UUID()
        loadingID = token
        problem = nil
        do {
            if let space = spaceStorage, !readOnly {
                try space.requireLocallyUnlocked()
            } else if let teamDrive, !readOnly {
                try KeychainDriveVaultKeyStore().requireNotLocked(for: teamDrive.spaceURI)
            } else if let account, !readOnly {
                let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: account.id)
                try KeychainDriveVaultKeyStore().requireNotLocked(for: spaceURI)
            }
            let snapshot = try await replica?.snapshot()
            let latest: DriveCatalog
            if let snapshot {
                latest = snapshot.catalog
                if let cloud, !readOnly { isEncrypted = (try? await cloud.isEncrypted()) ?? isEncrypted }
            } else {
                latest = try await source.load()
                if let cloud, !readOnly { isEncrypted = (try? await cloud.isEncrypted()) ?? (teamDrive != nil) }
                await countNewerItems()
            }
            let builtIndex = await Self.buildIndex(for: latest)
            guard loadingID == token, !Task.isCancelled else { return }
            guard dialog == nil, comparison == nil, !hasActiveEditorStage else { pendingReload = true; return }
            lastToken = generation
            offlineStatus = snapshot?.status
            dropped = snapshot?.dropped ?? []
            offlineConflicts = snapshot?.status.conflicts ?? []
            if offlineStatus?.pending != true && offlineConflicts.isEmpty { catalogLevelOfflineConflict = false }
            install(latest, index: builtIndex)
            loaded = true
            vaultLocked = false
            if snapshot == nil { (rolledBack, repairPlan) = (false, nil) }
            selectDestination()
            setupRequired = false
            if snapshot != nil && synchronize && !catalogLevelOfflineConflict && (offlineConflicts.isEmpty || snapshot?.status.pending == true) {
                sync()
            }
        } catch {
            guard loadingID == token, !Task.isCancelled else { return }
            if error as? DriveError == .vaultLocked, isCloudVault {
                handleVaultLocked()
                return
            }
            guard dialog == nil, comparison == nil, !hasActiveEditorStage else { pendingReload = true; return }
            let isCloud = account != nil || teamDrive != nil
            if error as? DriveError == .notConfigured,
                      (source is DriveV3Storage || source is TeamDriveStorage),
                      isCloud, !readOnly {
                setupRequired = true
                vaultLocked = false
            } else if error as? DriveError == .rolledBack, canRepair {
                rolledBack = true
            } else {
                problem = Self.describe(error)
            }
            if isCloud {
                setCatalog(DriveCatalog(), index: .empty)
                selection = []
                loaded = false
            }
        }
    }

    /// Uses what the drive has just read, without another request.
    private func countNewerItems() async {
        guard let drive = source as? DriveV3Storage else { return }
        newerItems = (try? await drive.newerItems()) ?? newerItems
    }

    // MARK: Repairing

    private var canRepair: Bool { source is DriveV3Storage && !readOnly }

    func planRepair(openComparison: Bool = false) {
        guard canRepair, rolledBack, let drive = source as? DriveV3Storage else { return }
        let replica = replica
        run("Checking the server’s copy") {
            do {
                let plan = try await drive.planRepair(from: replica)
                self.repairPlan = plan
                if openComparison {
                    self.closeLens()
                    self.dialog = nil
                    self.comparison = .serverRollback(plan)
                }
            } catch DriveError.conflict {
                // Another Mac has repaired it.
                self.finishRepair()
            }
        }
    }

    func openServerRollbackRepair() {
        guard canRepair, rolledBack else { return }
        closeLens()
        dialog = nil
        if let plan = repairPlan {
            comparison = .serverRollback(plan)
        } else {
            planRepair(openComparison: true)
        }
    }

    func repair(selectedIDs: Set<UUID>? = nil) {
        guard canRepair, let basePlan = repairPlan, let drive = source as? DriveV3Storage else { return }
        let plan: DriveRepair
        if let selectedIDs {
            do {
                plan = try basePlan.selecting(selectedIDs)
            } catch {
                problem = Self.describe(error)
                return
            }
        } else {
            plan = basePlan
        }
        let replica = replica, title = "Repairing My Drive"
        run(title) {
            // After a failure too, what is left is for a sync or a new check to find.
            defer { self.finishRepair() }
            _ = try await self.queue.driveOperation(title, accounts: self.account.map { [$0.id] } ?? [], onStart: { self.job = $0 }) { report in
                try await drive.repair(plan, from: replica, progress: report)
            }
        }
    }

    private func finishRepair() {
        (rolledBack, repairPlan, dialog) = (false, nil, nil)
        if case .serverRollback = comparison { comparison = nil }
        pendingReload = true
        library.changed(account?.id)
        lastToken = library.token(account?.id)
        onLocalChange?(account?.id)
    }

    func createPersonal(recoveryCode: String) {
        guard let account, let drive = source as? DriveV3Storage, !readOnly else { return }
        run("Creating My Drive") {
            try await DriveSpaces(account: account).createPersonal(drive, recoveryCode: recoveryCode)
            self.library.keep(drive, for: account)
            self.setupRequired = false
            self.vaultLocked = false
            self.isEncrypted = true
        }
    }

    func initializeTeamVault(recoveryCode: String) {
        guard let teamStorage, let teamDrive, !readOnly else { return }
        run("Initializing Team Drive vault") {
            let initial = try await teamStorage.initializeVault(recoveryCode: recoveryCode)
            let builtIndex = await Self.buildIndex(for: initial)
            self.setupRequired = false
            self.vaultLocked = false
            self.isEncrypted = true
            self.install(initial, index: builtIndex)
            self.loaded = true
            self.library.changed(self.libraryKey)
            self.lastToken = self.library.token(self.libraryKey)
            self.onTeamVaultUnlocked?(teamDrive.spaceURI)
            self.notice = "Team Drive is now initialized and end-to-end encrypted with Labyrinth."
        }
    }

    func unlockVault(recoveryCode: String) {
        guard let cloud, !readOnly else { return }
        let label = teamDrive != nil ? "Unlocking Team Drive" : "Unlocking My Drive"
        run(label) {
            try await cloud.unlock(with: recoveryCode)
            self.vaultLocked = false
            self.isEncrypted = true
            if let teamDrive = self.teamDrive {
                self.onTeamVaultUnlocked?(teamDrive.spaceURI)
            } else {
                self.onVaultUnlocked?(self.account?.id)
            }
        }
    }

    func upgradeToEncrypted(recoveryCode: String) {
        guard let space = spaceStorage, let owner = account?.id, !readOnly, loaded else { return }
        run("Encrypting My Drive") {
            let updated = try await self.queue.driveOperation("Encrypting My Drive", accounts: [owner], onStart: { self.job = $0 }) { report in
                try await space.upgradeToEncrypted(recoveryCode: recoveryCode, progress: report)
            }
            let builtIndex = await Self.buildIndex(for: updated)
            self.isEncrypted = true
            self.vaultLocked = false
            self.install(updated, index: builtIndex)
            self.library.changed(owner)
            self.lastToken = self.library.token(owner)
            self.onVaultUnlocked?(owner)
            self.notice = "My Drive is now end-to-end encrypted with Labyrinth."
            self.dialog = nil
        }
    }

    func hasPendingOfflineEdits() async -> Bool {
        if offlineStatus?.pending == true || !offlineConflicts.isEmpty { return true }
        guard let replica else { return false }
        if let pending = try? await replica.pendingItemIDs(), !pending.isEmpty {
            return true
        }
        if let status = try? await replica.snapshot()?.status, status.pending || status.hasConflicts {
            return true
        }
        return false
    }

    @discardableResult
    func lockVaultLocally(discardingPendingEdits: Bool = false) async -> Bool {
        guard let cloud, !readOnly, busy == nil else { return false }
        if !discardingPendingEdits, await hasPendingOfflineEdits() {
            problem = DriveError.pendingChanges.localizedDescription
            return false
        }

        loadingID = UUID()
        busy = teamDrive != nil ? "Locking Team Drive" : "Locking My Drive"
        problem = nil
        notice = nil
        defer { busy = nil }

        clearPreview()

        let owner = account?.id
        let teamSpaceURI = teamDrive?.spaceURI
        let replica = self.replica
        let locksRoot = self.locksRoot
        let syncStateRoot = self.syncStateRoot

        do {
            if let teamSpaceURI {
                let remoteLockURL = DriveCrossProcessLock.remoteLockURL(forTeamSpaceURI: teamSpaceURI, locksRoot: locksRoot)
                try await DriveCrossProcessLock.withLock(at: remoteLockURL, timeout: .seconds(15)) {
                    if let replica {
                        try await replica.purgePermanently(
                            discardingPendingEdits: discardingPendingEdits,
                            waitForLock: .seconds(10),
                            beforeRemove: { try await cloud.lockLocally() }
                        )
                    } else {
                        try await cloud.lockLocally()
                    }
                    let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)
                    let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
                    try? await stateStore.clear()
                }
            } else if let owner {
                let remoteLockURL = DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
                try await DriveCrossProcessLock.withLock(at: remoteLockURL, timeout: .seconds(15)) {
                    if let replica {
                        try await replica.purgePermanently(
                            discardingPendingEdits: discardingPendingEdits,
                            waitForLock: .seconds(10),
                            beforeRemove: { try await cloud.lockLocally() }
                        )
                    } else {
                        try await cloud.lockLocally()
                    }
                    let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
                    let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
                    try? await stateStore.clear()
                }
            } else {
                try await cloud.lockLocally()
            }

            handleVaultLocked()
            await thumbnails.clear()
            library.changed(libraryKey)
            if let teamSpaceURI {
                await onTeamVaultLocked?(teamSpaceURI)
            } else {
                await onVaultLocked?(owner)
            }
            return true
        } catch {
            problem = Self.describe(error)
            return false
        }
    }

    /// Unified, immediate vault-lock teardown. Never defers behind `hasActiveEditorStage`,
    /// `dialog != nil`, `comparison != nil`, or `busy != nil`, and cancels all in-flight operations.
    func handleVaultLocked() {
        loadingID = UUID()
        resume?.cancel()
        resume = nil
        cancel()
        task = nil
        job = nil
        cancelPreview()

        Task { await thumbnails.clear() }
        offlineStatus = nil
        offlineConflicts = []
        catalogLevelOfflineConflict = false
        pinnedOfflineItemIDs = []
        togglingOfflineItemIDs = []
        dropped = []
        syncAfterWrite = false
        pendingReload = false
        hiddenResult = nil
        dialog = nil
        deletion = nil
        comparison = nil
        inlineRename = nil
        movePopoverPresented = false
        setupRequired = false
        rolledBack = false
        repairPlan = nil
        problem = nil
        notice = nil
        closeLens()
        closeStage()
        clearPreview()
        loaded = false
        vaultLocked = true
        isEncrypted = true
        setCatalog(DriveCatalog(), index: .empty)
        selection = []
    }

    func storedRecoveryCode() async throws -> String? {
        try await cloud?.storedRecoveryCode()
    }

    func run(
        _ label: String,
        retainingResult: Bool = false,
        afterSuccess: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        guard busy == nil else { return }
        loadingID = UUID()
        busy = label
        if !retainingResult { dismissResult() }
        problem = nil
        notice = nil
        task = Task {
            var succeeded = false
            do {
                try await operation()
                succeeded = true
            } catch is CancellationError {
                if !vaultLocked {
                    notice = "Cancelled"
                    await showWhatWasSaved()
                }
            } catch {
                if error as? DriveError == .vaultLocked, isCloudVault {
                    handleVaultLocked()
                } else {
                    if error as? DriveError == .rolledBack, canRepair { rolledBack = true } else { problem = Self.describe(error) }
                    await showWhatWasSaved()
                }
            }
            job = nil
            task = nil
            busy = nil
            if succeeded, !vaultLocked, let afterSuccess {
                afterSuccess()
            }
            if busy == nil {
                if !loaded && !setupRequired && !vaultLocked && !rolledBack && problem == nil { await load() }
                else if syncAfterWrite {
                    syncAfterWrite = false
                    if !catalogLevelOfflineConflict && !Task.isCancelled && !vaultLocked { sync() }
                } else if pendingReload && dialog == nil && comparison == nil && !hasActiveEditorStage && !vaultLocked { await load(synchronize: false) }
            }
        }
    }

    /// A storage v3 drive saves in steps, so work that failed or was cancelled may be partly done.
    private func showWhatWasSaved() async {
        guard loaded, !readOnly, offlineStatus == nil, let drive = source as? DriveV3Storage,
              let saved = await drive.lastSeen(), saved.revision != catalog.revision else { return }
        // An open draft keeps the revision it was started from.
        guard dialog == nil else { pendingReload = true; return }
        let builtIndex = await Self.buildIndex(for: saved)
        guard dialog == nil else { pendingReload = true; return }
        setCatalog(saved, index: builtIndex)
        library.changed(account?.id)
        lastToken = library.token(account?.id)
        onLocalChange?(account?.id)
    }

    func cancel() {
        task?.cancel()
        if let job { queue.cancel(jobID: job) }
    }

    func cancelPreview() {
        pendingPreview = nil
        previewRequestID = nil
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil
        if previewState.isLoading {
            previewState = .idle
        }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? DriveImportError { return "\(error.progress) \(describe(error.reason))" }
        if let error = error as? DriveError { return error.localizedDescription }
        if let error = error as? DriveKeychainError { return error.localizedDescription }
        if let error = error as? CocoaError { return error.localizedDescription }
        if let error = error as? URLError { return error.localizedDescription }
        if let error = error as? BackupError { return error.localizedDescription }
        if let error = error as? SpaceAdminError { return error.localizedDescription }

        let detail = ((error as? any LocalizedError)?.errorDescription ?? error.localizedDescription)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = detail.lowercased()
        if lower.contains("atproto_kem") || lower.contains("kem key") || lower.contains("kem") {
            return detail.isEmpty
                ? "My Drive requires an #atproto_kem key in your account’s DID document."
                : "My Drive requires an #atproto_kem key in your account’s DID document. (\(detail))"
        }
        if lower.contains("atproto_space_host") || lower.contains("space_host") || lower.contains("space host") {
            return detail.isEmpty
                ? "My Drive requires an #atproto_space_host service in your account’s DID document."
                : "My Drive requires an #atproto_space_host service in your account’s DID document. (\(detail))"
        }
        if !detail.isEmpty {
            return "\(DriveError.unsupportedServer.localizedDescription) (\(detail))"
        }
        return DriveError.unsupportedServer.localizedDescription
    }

    func apply(_ change: DriveChange, index: DriveCatalogIndex? = nil, reveal: (kind: ResultKind, start: UInt)? = nil) {
        let unchanged = reveal?.start == interaction
        install(change.catalog, index: index)
        let shown = change.selection.intersection(Set(visible.map(\.id)))
        // Installing the catalog already preserved the still-visible selection.
        // A delayed result must not undo a newer click or search.
        if reveal == nil || (unchanged && !shown.isEmpty) { selection = shown }
        if let reveal, shown.count < change.selection.count {
            reportHidden(change.selection.subtracting(shown), kind: reveal.kind)
        }
        library.changed(libraryKey)
        lastToken = library.token(libraryKey)
        pendingReload = false
        if let status = offlineStatus {
            offlineStatus = .init(lastSync: status.lastSync, pending: true, conflicts: status.conflicts)
            syncAfterWrite = true
        }
        if let teamDrive {
            onTeamLocalChange?(teamDrive.spaceURI)
        } else {
            onLocalChange?(account?.id)
        }
    }

    var supportsSyncAndVaultLenses: Bool {
        (account != nil || teamDrive != nil) && !readOnly
    }

    func openLens(_ lens: DriveWorkspaceLens) {
        guard loaded else { return }
        if (lens == .offlineSync || lens == .vault) && !supportsSyncAndVaultLenses {
            return
        }
        dialog = nil
        comparison = nil
        activeLens = lens
        switch lens {
        case .storage:
            refreshUsage()
        case .offlineSync:
            usageTask?.cancel()
            usageTask = nil
            isMeasuringUsage = false
            if busy == "Preparing preview" {
                previewRead?.cancel()
            }
            clearPopOutPreview()
            refreshOfflineAvailability()
        case .vault:
            usageTask?.cancel()
            usageTask = nil
            isMeasuringUsage = false
            if busy == "Preparing preview" {
                previewRead?.cancel()
            }
            clearPopOutPreview()
        }
    }

    func closeLens() {
        usageTask?.cancel()
        usageTask = nil
        isMeasuringUsage = false
        if busy == "Preparing preview" {
            previewRead?.cancel()
        }
        clearPopOutPreview()
        offlineAvailabilityTask?.cancel()
        offlineAvailabilityTask = nil
        activeLens = nil
    }

    func showUsage() {
        openLens(.storage)
    }

    func closeStorageLens() {
        if activeLens == .storage {
            closeLens()
        } else {
            usageTask?.cancel()
            usageTask = nil
            isMeasuringUsage = false
            if busy == "Preparing preview" {
                previewRead?.cancel()
            }
            clearPopOutPreview()
        }
    }

    func refreshOfflineAvailability() {
        guard loaded, let replica, offlineStatus != nil else {
            pinnedOfflineItemIDs = []
            return
        }
        offlineAvailabilityTask?.cancel()
        let snapshot = catalog
        offlineAvailabilityTask = Task {
            let available = await replica.offlineItemAvailability(for: snapshot)
            guard !Task.isCancelled, !self.vaultLocked else { return }
            self.pinnedOfflineItemIDs = available
        }
    }

    func setOfflinePinned(_ pinned: Bool, for item: DriveItem) {
        guard loaded, let replica, !readOnly, busy == nil, !togglingOfflineItemIDs.contains(item.id) else { return }
        guard offlineStatus != nil else {
            if pinned {
                sync(enable: true)
            }
            return
        }
        let remote = source
        let snapshot = catalog
        togglingOfflineItemIDs.insert(item.id)
        problem = nil
        Task {
            defer { self.togglingOfflineItemIDs.remove(item.id) }
            do {
                if pinned {
                    try await replica.pinItem(item, in: snapshot, from: remote)
                    guard !self.vaultLocked else { return }
                    self.notice = "Pinned “\(item.name)” for offline use."
                } else {
                    _ = try await replica.evictItem(item, in: snapshot)
                    guard !self.vaultLocked else { return }
                    self.notice = "Evicted “\(item.name)” from local offline cache."
                }
                let updated = await replica.offlineItemAvailability(for: self.catalog)
                guard !self.vaultLocked else { return }
                self.pinnedOfflineItemIDs = updated
            } catch {
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if !self.vaultLocked {
                    self.problem = Self.describe(error)
                }
            }
        }
    }

    func refreshUsage() {
        guard loaded else { return }
        usageTask?.cancel()
        let snapshot = catalog
        let index = catalogIndex
        isMeasuringUsage = true
        usageTask = Task {
            do {
                let measured = try await Task.detached(priority: .userInitiated) {
                    try await DriveUsage.measure(snapshot, index: index)
                }.value
                guard !Task.isCancelled, self.isShowingStorageLens else { return }
                self.usage = measured
                self.isMeasuringUsage = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.isMeasuringUsage = false
                self.problem = Self.describe(error)
            }
        }
    }

    func emptyTrash() {
        if canDelete {
            deletePermanently(trashed)
            return
        }
        guard !readOnly, loaded else { return }
        let before = catalog, target = storage
        run("Emptying Trash") {
            var draft = before
            let removed = try draft.emptyTrash()
            guard removed > 0 else { return }
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            self.apply(DriveChange(after, []), index: builtIndex)
            self.notice = removed == 1 ? "Emptied 1 item from Trash." : "Emptied \(removed.formatted()) items from Trash."
        }
    }

    func prunePreviousVersions() {
        guard !readOnly, loaded else { return }
        let before = catalog, target = storage
        run("Pruning previous versions") {
            var draft = before
            let pruned = try draft.prunePreviousVersions()
            guard pruned > 0 else { return }
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            self.apply(DriveChange(after, []), index: builtIndex)
            self.notice = pruned == 1 ? "Pruned 1 previous version." : "Pruned \(pruned.formatted()) previous versions."
        }
    }

    func verifyOfflineFiles() {
        guard let replica, offlineStatus != nil, busy == nil else { return }
        let remote = source
        let owner = replica.ownerKey
        let involved = accounts
        dialog = nil
        run("Checking offline files") {
            let count = try await self.queue.driveOperation("Checking offline files", accounts: involved, onStart: { self.job = $0 }) { report in
                try await replica.verifyOfflineFiles(with: remote, owner: owner, progress: report)
            }
            self.notice = count == 0 ? "All offline files verified." : "Verified all offline files and replaced \(count) damaged or missing parts."
        }
    }

    private func syncFinderConflictState(owner: String, snapshot: DriveReplica.Snapshot) async {
        let domainID = teamDrive.map { DriveDomainDescriptor.domainRawID(forTeamSpaceURI: $0.spaceURI) }
            ?? DriveDomainDescriptor.domainRawID(forAccountDID: owner)
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        let conflictIDs = snapshot.status.catalogConflictIDs(in: snapshot.catalog)
        _ = try? await stateStore.setConflictItemIDs(conflictIDs)
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        if let existing = configStore.loadStatus(for: domainID) {
            let updated = DriveDomainSyncStatus(
                domainID: existing.domainID,
                accountDID: existing.accountDID,
                displayName: existing.displayName,
                state: snapshot.status.hasConflicts ? .conflict : .upToDate,
                lastCheckedAt: Date(),
                lastSyncedAt: snapshot.status.lastSync,
                pendingChangesCount: snapshot.status.conflicts.count,
                remoteRevision: existing.remoteRevision,
                localGeneration: snapshot.catalog.revision,
                lastError: snapshot.status.hasConflicts ? DriveError.offlineConflict.localizedDescription : nil,
                updatedAt: Date()
            )
            try? configStore.saveStatus(updated)
        }
    }

    func sync(enable: Bool = false, preserve: Bool = false) {
        guard let replica, loaded, busy == nil else { return }
        guard enable || offlineStatus != nil else { return }
        let remote = source, local = library.disk
        let owner = replica.ownerKey
        let involved = accounts
        let driveLabel = teamDrive?.displayTitle ?? "My Drive"
        let title = enable ? "Downloading \(driveLabel)" : preserve ? "Preserving offline edits" : "Syncing \(driveLabel)"
        dialog = nil
        run(title, retainingResult: !enable && !preserve) {
            defer { if preserve { self.library.changed() } }
            do {
                let result = try await self.queue.driveOperation(title, accounts: involved, onStart: { self.job = $0 }) { report in
                    if preserve {
                        return try await replica.preserveAndRefresh(with: remote, owner: owner, library: local, progress: report)
                    }
                    return try await replica.sync(with: remote, owner: owner, enable: enable, progress: report)
                }
                let builtIndex = await Self.buildIndex(for: result.catalog)
                let changed = self.catalog.revision != result.catalog.revision || self.offlineStatus != result.status
                self.install(result.catalog, index: builtIndex)
                self.offlineStatus = result.status
                self.dropped = result.dropped
                (self.rolledBack, self.repairPlan) = (false, nil)
                await self.countNewerItems()
                self.offlineConflicts = result.status.conflicts
                self.catalogLevelOfflineConflict = false
                if preserve { self.comparison = nil }
                await self.syncFinderConflictState(owner: owner, snapshot: result)
                if changed {
                    self.library.changed(self.libraryKey)
                    self.lastToken = self.library.token(self.libraryKey)
                    if let teamDrive = self.teamDrive {
                        self.onTeamLocalChange?(teamDrive.spaceURI)
                    } else {
                        self.onLocalChange?(self.account?.id)
                    }
                }
                if preserve { self.notice = "An offline copy was saved in On My Mac. \(driveLabel) now shows the server’s files." }
                else if enable { self.notice = "You can now edit \(driveLabel) on this Mac without a connection." }
                else if result.status.hasConflicts {
                    let count = result.status.conflicts.count
                    self.notice = count == 1
                        ? "Synced unaffected files. 1 conflict needs your review."
                        : "Synced unaffected files. \(count) conflicts need your review."
                }
            } catch DriveError.offlineConflict {
                await self.showOfflineCopy()
                self.catalogLevelOfflineConflict = true
                throw DriveError.offlineConflict
            } catch DriveError.rolledBack where self.canRepair {
                self.rolledBack = true
            } catch DriveError.vaultLocked {
                throw DriveError.vaultLocked
            } catch is CancellationError {
                await self.showOfflineCopy()
                throw CancellationError()
            } catch {
                await self.showOfflineCopy()
                if case DriveError.paused(let until) = error, !preserve { self.syncAgain(at: until) }
                if self.offlineStatus != nil {
                    self.problem = "Sync paused. The offline copy is still available. " + Self.describe(error)
                } else { throw error }
            }
        }
    }

    /// A sync that stopped may already have merged what other Macs did.
    private func showOfflineCopy() async {
        guard offlineStatus != nil, let snapshot = try? await replica?.snapshot() else { return }
        let builtIndex = await Self.buildIndex(for: snapshot.catalog)
        (offlineStatus, dropped) = (snapshot.status, snapshot.dropped)
        offlineConflicts = snapshot.status.conflicts
        let pendingSearch = searchText != query.search ? searchText : nil
        setCatalog(snapshot.catalog, index: builtIndex)
        if let id = query.folder, (try? catalog.folder(id)) == nil { query.folder = nil }
        if let pendingSearch {
            syncSearchText(to: pendingSearch)
            scheduleSearch(for: pendingSearch)
        }
    }

    /// The offline copy stays usable until the server takes requests again.
    private func syncAgain(at date: Date) {
        resume?.cancel()
        resume = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(1, date.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            if self.busy == nil { self.sync() } else { self.syncAfterWrite = true }
        }
    }

    func resolveOfflineConflicts(_ resolutions: [UUID: DriveConflictResolution]) {
        resolveConflicts(resolutions, title: "Resolving sync conflicts")
    }

    func openVersionHistory(_ item: DriveItem) {
        guard !item.isFolder else { return }
        closeLens()
        dialog = nil
        comparison = .versionHistory(item)
    }

    func openOfflineConflicts() {
        closeLens()
        dialog = nil
        if !offlineConflicts.isEmpty {
            comparison = .offlineConflicts(offlineConflicts)
        } else if catalogLevelOfflineConflict {
            comparison = .offlineConflicts([])
        } else {
            openLens(.offlineSync)
        }
    }

    func closeComparison() {
        comparison = nil
    }

    func resolveConflict(_ conflict: DriveConflictItem, resolution: DriveConflictResolution) {
        resolveConflicts([conflict.id: resolution], title: "Resolving \(conflict.displayName)")
    }

    func resolveAllConflicts(_ resolution: DriveConflictResolution) {
        let map = Dictionary(uniqueKeysWithValues: offlineConflicts.map { ($0.id, resolution) })
        guard !map.isEmpty else { return }
        resolveConflicts(map, title: "Resolving conflicts")
    }

    private func resolveConflicts(_ resolutions: [UUID: DriveConflictResolution], title: String) {
        guard let replica, loaded, busy == nil, !resolutions.isEmpty else { return }
        let owner = replica.ownerKey
        let involved = accounts
        let remote = source
        run(title, retainingResult: true) {
            let result = try await self.queue.driveOperation(title, accounts: involved, onStart: { self.job = $0 }) { report in
                try await replica.resolveConflicts(resolutions, with: remote, owner: owner, progress: report)
            }
            let builtIndex = await Self.buildIndex(for: result.catalog)
            self.install(result.catalog, index: builtIndex)
            self.offlineStatus = result.status
            self.offlineConflicts = result.status.conflicts
            self.catalogLevelOfflineConflict = false
            await self.syncFinderConflictState(owner: owner, snapshot: result)
            self.library.changed(self.libraryKey)
            self.lastToken = self.library.token(self.libraryKey)
            if let teamDrive = self.teamDrive {
                self.onTeamLocalChange?(teamDrive.spaceURI)
            } else {
                self.onLocalChange?(self.account?.id)
            }
            if result.status.conflicts.isEmpty {
                if case .offline = self.dialog { self.dialog = nil }
                if case .offlineConflicts = self.comparison { self.comparison = nil }
                self.notice = resolutions.count == 1 ? "Conflict resolved." : "Resolved \(resolutions.count) conflicts."
            } else if case .offlineConflicts = self.comparison {
                self.comparison = .offlineConflicts(result.status.conflicts)
            }
        }
    }

    func prepareConflictPreview(for item: DriveItem, isLocal: Bool) async throws -> (file: URL, directory: URL) {
        guard !item.isFolder, let version = item.current else { throw DriveError.missing }
        if version.size > DriveFormat.maximumQuickLookBytes {
            throw DriveError.previewTooLarge
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-conflict-preview-\(UUID().uuidString)")
        do {
            try DiskDriveStorage.makePrivateDirectory(directory)
            var single = DriveCatalog()
            try single.insert(DriveItem(parent: nil, name: item.name, kind: .file, date: version.date, versions: [version]))
            if single.byteCount > DriveFormat.maximumQuickLookBytes {
                throw DriveError.previewTooLarge
            }
            _ = try single.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
            let readable: any DriveReadable
            if isLocal, let replica {
                readable = await replica.hybridReadable(remote: source)
            } else {
                readable = source
            }
            let file = try await DriveFiles.export(
                single,
                from: readable,
                to: directory,
                maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
            )
            return (file, directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
    func stopKeepingOffline() {
        guard let replica, offlineStatus?.pending == false, offlineConflicts.isEmpty, busy == nil else { return }
        let key = libraryKey
        let driveLabel = teamDrive?.displayTitle ?? "My Drive"
        dialog = nil
        run("Removing offline copy") {
            try await replica.moveToTrash()
            self.offlineStatus = nil
            self.offlineConflicts = []
            self.catalogLevelOfflineConflict = false
            self.pinnedOfflineItemIDs = []
            self.comparison = nil
            self.library.changed(key)
            self.pendingReload = true
            self.notice = "The offline copy is in Finder Trash. \(driveLabel) remains on your server."
        }
    }

    func update(_ label: String, reveal: ResultKind? = nil, change: @escaping @Sendable (inout DriveCatalog) throws -> Set<UUID>) {
        guard !readOnly, loaded else { return }
        let before = catalog, target = storage, pending = reveal.map { ($0, interaction) }
        run(label) {
            var draft = before
            let selected = try change(&draft)
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            if case .group = self.dialog { self.query.clearFilters() }
            self.apply(DriveChange(after, selected), index: builtIndex, reveal: pending)
            self.dialog = nil
            if case .versionHistory = self.comparison { self.comparison = nil }
        }
    }

    func rename(_ id: UUID, to name: String) {
        update("Renaming", reveal: .renamed) { catalog in
            try catalog.rename(id, to: name)
            return [id]
        }
    }

    func toggleStars() {
        let ids = selection, value = !selectedAreStarred
        update("Updating stars") { catalog in
            try catalog.star(ids, value: value)
            return ids
        }
    }

    func toggleStar(for item: DriveItem) {
        guard canMutateActiveItems else { return }
        let targetID = item.id
        let newValue = !item.starred
        let preservedSelection = selection
        update("Updating star") { catalog in
            try catalog.star([targetID], value: newValue)
            return preservedSelection
        }
    }

    func setStarred(_ ids: Set<UUID>, value: Bool) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        let preservedSelection = selection
        update(value ? "Adding to Starred" : "Removing from Starred") { catalog in
            try catalog.star(ids, value: value)
            return preservedSelection
        }
    }

    func moveItems(_ ids: Set<UUID>, into destination: UUID?) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        if let destination, ids.contains(destination) { return }
        update("Moving files") { catalog in
            try catalog.move(ids, into: destination)
            return []
        }
    }

    func trashItems(_ ids: Set<UUID>) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        update("Moving to Trash") { catalog in
            try catalog.trash(ids)
            return []
        }
    }

    func trashOrRestore() {
        let ids = selection, restore = !isShowingStorageLens && query.section == .trash
        update(restore ? "Restoring" : "Moving to Trash", reveal: restore ? .restored : nil) { catalog in
            if restore {
                // Restoration can change the parent or choose a noncolliding
                // name. Resolve the receipt by ID in the saved catalog.
                try catalog.restore(ids)
                return ids
            }
            try catalog.trash(ids)
            return []
        }
    }

    func backUpSelection(_ ids: Set<UUID>) {
        guard loaded, !ids.isEmpty, busy == nil, dialog == nil else { return }
        let snapshot = catalog
        selection = ids
        run("Preparing selected files") {
            let subset = try await DriveArchive.selectedItems(ids, in: snapshot)
            try Task.checkCancellation()
            self.dialog = .backupSelection(subset)
        }
    }

    func prepareGroup(_ ids: Set<UUID>) {
        guard canAdd, !ids.isEmpty, dialog == nil else { return }
        selection = ids
        dialog = .group(ids, parent: query.folder)
    }

    /// The catalog draft is saved once. A collision or invalid move leaves the
    /// original folder and all of its children intact.
    func group(_ ids: Set<UUID>, in parent: UUID?, named name: String) {
        guard canAdd, !ids.isEmpty, query.folder == parent else { return }
        update("Organizing selection") { catalog in
            for id in ids {
                guard let item = catalog.items[id], item.parent == parent else { throw DriveError.invalidLocation }
            }
            let folder = try catalog.createFolder(named: name, parent: parent)
            try catalog.move(ids, into: folder)
            return [folder]
        }
    }

    func duplicate() {
        let ids = selection
        update("Duplicating", reveal: .added) { catalog in
            try catalog.duplicateBesideOriginals(ids)
        }
    }

    func importFiles(_ urls: [URL], replacing id: UUID? = nil, into destination: UUID? = nil) {
        let folder = destination ?? query.folder
        importFiles(urls, replacing: id, intoFolder: folder, starImported: false)
    }

    func importFiles(_ urls: [URL], replacing id: UUID? = nil, intoFolder folder: UUID?, starImported: Bool = false, allowFromAnySection: Bool = false) {
        let canImportToExplicitDestination = !readOnly && loaded && busy == nil && (query.section != .trash)
        guard canAdd || (id != nil && !readOnly && loaded) || (canImportToExplicitDestination && (starImported || allowFromAnySection || folder != query.folder)) else { return }
        let snapshot = catalog, target = storage
        let pending = id == nil ? (ResultKind.added, interaction) : nil
        let label = id != nil ? "Uploading new version" : (account == nil ? "Importing files" : "Uploading files")
        run(label) {
            var result = try await self.queue.driveOperation(label, accounts: self.accounts, onStart: { self.job = $0 }) { report in
                try await DriveFiles.importItems(urls, into: folder, catalog: snapshot, storage: target, replacing: id, progress: report)
            }
            if starImported && !result.selection.isEmpty {
                var starredCatalog = result.catalog
                try starredCatalog.star(result.selection, value: true)
                let saved = try await target.save(starredCatalog, replacing: result.catalog)
                result = DriveChange(saved, result.selection)
            }
            let builtIndex = await Self.buildIndex(for: result.catalog)
            self.apply(result, index: builtIndex, reveal: pending)
            guard self.hiddenResult == nil else { return }
            self.notice = id == nil ? "Added \(result.selection.count) \(result.selection.count == 1 ? "item" : "items")" : "Version saved"
        }
    }

    func compareFinderFiles(_ urls: [URL]) {
        guard canAdd, dialog == nil else { return }
        let folder = query.folder, snapshot = catalog, source = storage
        run("Comparing Finder files") {
            let plan = try await self.queue.driveOperation("Comparing Finder files", accounts: self.accounts,
                                                           onStart: { self.job = $0 }) { report in
                try await DriveFinderUpdate.compare(urls, into: folder, catalog: snapshot, storage: source, progress: report)
            }
            guard self.query.folder == folder, self.query.section == .files, self.dialog == nil, self.comparison == nil else { throw CancellationError() }
            self.comparison = .finderUpdate(plan)
        }
    }

    func applyFinderUpdate(_ plan: DriveFinderUpdate, selected: Set<UUID>) {
        guard canAdd, !selected.isEmpty else { return }
        let target = storage
        run("Applying Finder changes") {
            do {
                let result = try await self.queue.driveOperation("Applying Finder changes", accounts: self.accounts,
                                                                 onStart: { self.job = $0 }) { report in
                    try await plan.apply(selected, to: target, progress: report)
                }
                let builtIndex = await Self.buildIndex(for: result.catalog)
                self.apply(result, index: builtIndex)
                self.dialog = nil
                self.comparison = nil
                self.notice = "Applied \(selected.count) \(selected.count == 1 ? "change" : "changes") from Finder"
            } catch DriveError.conflict {
                self.pendingReload = true
                throw DriveError.conflict
            }
        }
    }

    func newTextDocument() {
        guard canAdd, dialog == nil, !hasActiveEditorStage else { return }
        openNewTextDocument()
    }

    private func openNewTextDocument() {
        guard canAdd, dialog == nil else { return }
        problem = nil
        invalidateQuickLook()
        stage = .document(DriveTextDraft(item: nil, value: ""))
    }

    func saveTextCopy(_ text: String, name: String) {
        guard !readOnly else { return }
        let folder = query.folder, target = storage
        let pending = (ResultKind.added, interaction)
        run("Saving a separate copy") {
            let latest = try await target.load()
            let parent = (try? latest.folder(folder))?.id
            let change = try await DriveFiles.text(text, named: name, parent: parent, catalog: latest, storage: target)
            let builtIndex = await Self.buildIndex(for: change.catalog)
            self.apply(change, index: builtIndex, reveal: pending)
            if self.hiddenResult == nil { self.notice = "Saved as a separate document" }
            if case .document(let draft) = self.stage,
               let savedID = change.selection.first,
               let savedItem = change.catalog.items[savedID] {
                draft.markSaved(item: savedItem, value: text)
            }
            self.dialog = nil
        }
    }

    func saveText(_ text: String, name: String, id: UUID?, afterSuccess: (@MainActor () -> Void)? = nil) {
        guard !readOnly else { return }
        let folder = query.folder, snapshot = catalog, target = storage
        let pending = id == nil ? (ResultKind.added, interaction) : nil
        run("Saving document", afterSuccess: afterSuccess) {
            let change = try await DriveFiles.text(text, named: name, parent: folder, catalog: snapshot, storage: target, replacing: id)
            let builtIndex = await Self.buildIndex(for: change.catalog)
            self.apply(change, index: builtIndex, reveal: pending)
            if case .document(let draft) = self.stage, draft.item?.id == id {
                let savedID = id ?? change.selection.first
                let savedItem = savedID.flatMap { change.catalog.items[$0] }
                draft.markSaved(item: savedItem, value: text)
                self.notice = id == nil ? "Document created" : "Version saved"
            }
            self.dialog = nil
        }
    }

    func edit(_ item: DriveItem) {
        guard let version = item.current else { return }
        invalidateQuickLook()
        run("Reading document") {
            let data = try await DriveFiles.read(version, from: self.storage, maximum: 4 * 1024 * 1024)
            guard let content = String(data: data, encoding: .utf8) else {
                Task { @MainActor in
                    self.openInlinePreview(for: item)
                }
                return
            }
            self.stage = .document(DriveTextDraft(item: item, value: content))
        }
    }

    func export(to directory: URL) {
        let ids = selection, snapshot = catalog, source = storage
        run("Saving to Finder") {
            let url = try await self.queue.driveOperation("Save to Finder", accounts: self.accounts,
                                                          kind: .blobDownload, recordDestination: true, onStart: { self.job = $0 }) { report in
                try await DriveFiles.export(snapshot.projection(of: ids), from: source, to: directory, progress: report)
            }
            self.notice = "Saved \(url.lastPathComponent) to \(directory.lastPathComponent)"
        }
    }

    func exportVersion(_ version: DriveVersion, of item: DriveItem, to directory: URL) {
        guard !readOnly, item.versions.contains(version), catalog.items[item.id] == item else { return }
        let source = storage
        run("Saving version") {
            let url = try await self.queue.driveOperation("Save version to Finder", accounts: self.accounts,
                                                          kind: .blobDownload, recordDestination: true, onStart: { self.job = $0 }) { report in
                var snapshot = DriveCatalog()
                try snapshot.insert(DriveItem(parent: nil, name: item.name, kind: .file, date: version.date, versions: [version]))
                return try await DriveFiles.export(snapshot, from: source, to: directory, progress: report)
            }
            self.dialog = nil
            self.notice = "Saved \(url.lastPathComponent) to \(directory.lastPathComponent). The current version is unchanged."
        }
    }

    func copy(to destination: AccountStore.Account?) {
        let ids = selection, snapshot = catalog, source = storage, library = library, disk = library.disk
        let involved = accounts.union(destination.map { [$0.id] } ?? [])
        let title = destination == nil ? "Copying to this Mac" : "Copying to My Drive"
        run(title) {
            _ = try await self.queue.driveOperation(title, accounts: involved, onStart: { self.job = $0 }) { report in
                let target: any DriveStorage
                if let destination { target = try await library.cloudDrive(for: destination) } else { target = disk }
                let base = try await target.load()
                return try await DriveCopy.transfer(snapshot.projection(of: ids, currentOnly: false), from: source, to: target,
                                                    catalog: base, parent: nil, progress: report)
            }
            self.library.changed(destination?.id)
            self.notice = destination.map { "Copied to My Drive · \($0.handle)" } ?? "Available in On My Mac"
        }
    }

    /// Centralized Quick Look eligibility guard excluding folders, trashed items,
    /// and encrypted `.atdlock` backup archives.
    func canQuickLook(_ item: DriveItem) -> Bool {
        let allowed = isShowingStorageLens ? !catalogIndex.isTrashed(item) : query.section != .trash
        return allowed
            && !item.isFolder
            && item.trashedAt == nil
            && !catalogIndex.isTrashed(item)
            && item.fileExtension != DriveArchive.fileExtension
    }

    // MARK: - Guarded Stage Transitions

    func requestCloseStage() {
        if stage?.isDirty == true {
            pendingStageTransition = .close
        } else {
            closeStage()
        }
    }

    func requestEdit(_ item: DriveItem) {
        guard !item.isFolder, !readOnly, query.section != .trash, dialog == nil, item.current != nil else { return }
        if case .document(let draft) = stage, draft.item?.id == item.id {
            selection = [item.id]
            return
        }
        if stage?.isDirty == true {
            pendingStageTransition = .edit(item)
            return
        }
        selection = [item.id]
        edit(item)
    }

    @discardableResult
    func requestQuickLook(_ item: DriveItem) -> Bool {
        if isShowingStorageLens {
            return quickLookPopOut(item)
        }
        guard canQuickLook(item), dialog == nil, busy == nil else { return false }
        if stage?.isDirty == true {
            pendingStageTransition = .quickLook(item)
            return true
        }
        if selection != [item.id] {
            selection = [item.id]
        }
        return quickLook(item)
    }

    func requestNewTextDocument() {
        guard canAdd, dialog == nil else { return }
        if stage?.isDirty == true {
            pendingStageTransition = .newTextDocument
            return
        }
        openNewTextDocument()
    }

    func requestRailSelect(_ item: DriveItem) {
        if case .document = stage {
            if item.isFolder || item.fileExtension == DriveArchive.fileExtension || stage?.itemID == item.id {
                selection = [item.id]
                return
            }
        }
        if stage?.isDirty == true {
            pendingStageTransition = .railSelect(item)
            return
        }
        applyRailSelect(item)
    }

    func requestRailOpen(_ item: DriveItem) {
        guard query.section != .trash, busy == nil else { return }
        if case .document(let draft) = stage, draft.item?.id == item.id {
            selection = [item.id]
            return
        }
        if stage?.isDirty == true {
            pendingStageTransition = .railOpen(item)
            return
        }
        applyRailOpen(item)
    }

    func requestRailSpace(_ item: DriveItem) {
        guard query.section != .trash, dialog == nil, busy == nil else { return }
        if !item.isFolder && item.fileExtension == DriveArchive.fileExtension {
            selection = [item.id]
            dialog = .openBackup(item)
            return
        }
        guard canQuickLook(item) else { return }
        if stage?.isDirty == true {
            pendingStageTransition = .railSpace(item)
            return
        }
        selection = [item.id]
        quickLook(item)
    }

    func requestSessionNavigation(_ transition: BrowserSession.NavigationTransition) -> Bool {
        guard stage?.isDirty == true else { return true }
        pendingStageTransition = .sessionNavigation(transition)
        return false
    }

    func cancelPendingStageTransition() {
        pendingStageTransition = nil
    }

    func discardAndContinuePendingStageTransition() {
        guard let transition = pendingStageTransition else { return }
        pendingStageTransition = nil
        performStageTransition(transition)
    }

    func saveAndContinuePendingStageTransition() {
        guard !readOnly,
              case .document(let draft) = stage,
              draft.canSave,
              let transition = pendingStageTransition else { return }
        pendingStageTransition = nil
        saveText(draft.text, name: draft.filename, id: draft.item?.id) { [weak self] in
            self?.performStageTransition(transition)
        }
    }

    private func performStageTransition(_ transition: PendingStageTransition) {
        switch transition {
        case .close:
            closeStage()
        case .edit(let item):
            selection = [item.id]
            edit(item)
        case .quickLook(let item):
            selection = [item.id]
            quickLook(item)
        case .newTextDocument:
            openNewTextDocument()
        case .railSelect(let item):
            applyRailSelect(item)
        case .railOpen(let item):
            applyRailOpen(item)
        case .railSpace(let item):
            selection = [item.id]
            quickLook(item)
        case .sessionNavigation(let transition):
            closeStage()
            onSessionNavigation?(transition)
        }
    }

    private func applyRailSelect(_ item: DriveItem) {
        selection = [item.id]
        if case .quickPreview = stage {
            openInlinePreview(for: item)
        } else if case .document = stage {
            guard !item.isFolder else { return }
            if item.fileExtension == DriveArchive.fileExtension { return }
            if item.canEditText {
                if stage?.itemID != item.id {
                    edit(item)
                }
            } else if canQuickLook(item) {
                openInlinePreview(for: item)
            }
        }
    }

    private func applyRailOpen(_ item: DriveItem) {
        guard query.section != .trash, busy == nil else { return }
        if item.isFolder {
            closeStage()
            if let onOpenFolder {
                onOpenFolder(item)
            } else {
                navigate(to: item.id, section: .files)
            }
        } else {
            selection = [item.id]
            if item.fileExtension == DriveArchive.fileExtension {
                dialog = .openBackup(item)
            } else if item.canEditText {
                edit(item)
            } else {
                openInlinePreview(for: item)
            }
        }
    }

    /// A second Space toggles the same preview off, even before the first read starts.
    /// Selection changes cancel only the preview read, never an import or another job.
    @discardableResult
    func quickLook(_ item: DriveItem) -> Bool {
        if isShowingStorageLens {
            return quickLookPopOut(item)
        }
        guard canQuickLook(item), selected == item, dialog == nil, busy == nil else { return false }
        if preview != nil || pendingPreview != nil || previewState.isLoading {
            if stage?.isQuickPreview == true { stage = nil }
            clearPreview()
            return true
        }
        return startInlinePreview(for: item)
    }

    /// Exports a file to a private temporary preview file and opens it in system Quick Look
    /// (`popOutPreview`) without mutating `stage` or the inline `preview`.
    @discardableResult
    func quickLookPopOut(_ item: DriveItem) -> Bool {
        guard canQuickLook(item), dialog == nil, busy == nil else { return false }
        if let version = item.current, version.size > DriveFormat.maximumQuickLookBytes {
            problem = DriveError.previewTooLarge.localizedDescription
            return false
        }
        clearPopOutPreview()
        run("Preparing preview") {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-popout-preview-\(UUID().uuidString)")
            let snapshot = self.catalog, source = self.storage
            let read = Task {
                try Task.checkCancellation()
                let subset = try snapshot.projection(of: [item.id])
                if subset.byteCount > DriveFormat.maximumQuickLookBytes {
                    throw DriveError.previewTooLarge
                }
                _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                try DiskDriveStorage.makePrivateDirectory(directory)
                return try await DriveFiles.export(
                    subset,
                    from: source,
                    to: directory,
                    maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
                )
            }
            self.previewRead = read
            let result = await read.result
            self.previewRead = nil
            defer {
                if self.popOutPreviewDirectory != directory { try? FileManager.default.removeItem(at: directory) }
            }
            try Task.checkCancellation()
            guard !self.vaultLocked else { throw DriveError.vaultLocked }
            guard self.isShowingStorageLens, self.dialog == nil else { return }
            let file = try result.get()
            self.popOutPreviewDirectory = directory
            self.popOutPreviewItems = [file]
            self.popOutPreview = file
        }
        return true
    }

    /// Opens or updates the inline Quick-Preview Stage for the given item without toggling it off.
    func openInlinePreview(for item: DriveItem) {
        let allowed = isShowingStorageLens ? !catalogIndex.isTrashed(item) : query.section != .trash
        guard allowed, dialog == nil else { return }
        if item.isFolder || item.fileExtension == DriveArchive.fileExtension {
            invalidateQuickLook()
            stage = .quickPreview(item)
            return
        }
        guard canQuickLook(item) else { return }
        _ = startInlinePreview(for: item)
    }

    @discardableResult
    private func startInlinePreview(for item: DriveItem) -> Bool {
        guard canQuickLook(item) else { return false }
        if let version = item.current, version.size > DriveFormat.maximumQuickLookBytes {
            cancelPreview()
            preview = nil
            previewDirectory = nil
            previewState = .failed(DriveError.previewTooLarge.localizedDescription)
            problem = DriveError.previewTooLarge.localizedDescription
            return false
        }

        stage = .quickPreview(item)
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil

        if let expectedVersionID = item.current?.id,
           let cached = cachedPreviews[item.id],
           cached.versionID == expectedVersionID,
           FileManager.default.fileExists(atPath: cached.file.path) {
            touchCachedPreview(item.id)
            pendingPreview = nil
            previewRequestID = nil
            previewDirectory = cached.directory
            preview = cached.file
            previewState = .ready(cached.file)
            popOutPreviewItems = orderedPopOutPreviewItems(including: cached.file)
            return true
        }

        preview = nil
        previewDirectory = nil
        popOutPreview = nil

        let request = UUID()
        pendingPreview = (item, request)
        previewRequestID = request
        previewState = .loading(itemID: item.id, bytesCompleted: 0, totalBytes: item.current?.size)

        let snapshot = catalog
        let source = storage
        let expectedVersionID = item.current?.id

        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATD-preview-\(UUID().uuidString)")
            let read = Task<URL, Error> {
                try Task.checkCancellation()
                let subset = try snapshot.projection(of: [item.id])
                if subset.byteCount > DriveFormat.maximumQuickLookBytes {
                    throw DriveError.previewTooLarge
                }
                _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                try DiskDriveStorage.makePrivateDirectory(directory)
                return try await DriveFiles.export(
                    subset,
                    from: source,
                    to: directory,
                    maximumExpandedBytes: DriveFormat.maximumQuickLookBytes,
                    progress: { completed, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.previewRequestID == request else { return }
                            self.previewState = .loading(
                                itemID: item.id,
                                bytesCompleted: completed,
                                totalBytes: total
                            )
                        }
                    }
                )
            }
            self.previewRead = read
            let result = await read.result
            if self.previewRequestID == request {
                self.previewRead = nil
            }
            // Until published, the temporary directory belongs only to this read.
            defer {
                if self.previewDirectory != directory && !self.isCachedPreviewDirectory(directory) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            // Even A -> B -> A must discard the first A, including its errors.
            guard self.previewRequestID == request, !Task.isCancelled, !self.vaultLocked else { return }
            self.pendingPreview = nil
            self.previewRequestID = nil
            self.previewTask = nil
            guard self.selected == item, self.dialog == nil else {
                self.previewState = .idle
                return
            }
            switch result {
            case .success(let file):
                if let expectedVersionID {
                    self.storeCachedPreview(
                        itemID: item.id,
                        versionID: expectedVersionID,
                        file: file,
                        directory: directory
                    )
                }
                self.previewDirectory = directory
                self.preview = file
                self.previewState = .ready(file)
                self.popOutPreviewItems = self.orderedPopOutPreviewItems(including: file)
            case .failure(let error):
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if error is CancellationError || self.vaultLocked {
                    self.previewState = .idle
                } else {
                    self.previewState = .failed(Self.describe(error))
                }
            }
        }
        return true
    }

    func orderedPopOutPreviewItems(including currentURL: URL? = nil) -> [URL] {
        var urls: [URL] = []
        var seen = Set<URL>()
        for item in visible where canQuickLook(item) {
            guard let versionID = item.current?.id,
                  let cached = cachedPreviews[item.id],
                  cached.versionID == versionID,
                  FileManager.default.fileExists(atPath: cached.file.path) else { continue }
            if seen.insert(cached.file).inserted {
                urls.append(cached.file)
            }
        }
        if let currentURL, seen.insert(currentURL).inserted {
            urls.append(currentURL)
        }
        return urls
    }

    /// Populates `popOutPreviewItems` with ordered ready local and cached preview URLs
    /// from `visible` and presents system Quick Look on the active preview.
    func preparePopOutPreview() async {
        guard let currentURL = preview else { return }
        if hasLocalContent {
            let snapshot = catalog
            let source = storage
            let candidates = visible.filter { item in
                guard canQuickLook(item),
                      let version = item.current,
                      version.size <= Self.maxLocalPopOutItemBytes else { return false }
                if let cached = cachedPreviews[item.id],
                   cached.versionID == version.id,
                   FileManager.default.fileExists(atPath: cached.file.path) {
                    return false
                }
                return true
            }.prefix(Self.maxLocalPopOutPrewarmItems)

            for item in candidates {
                guard !Task.isCancelled, !self.vaultLocked, self.preview == currentURL, let versionID = item.current?.id else { break }
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ATD-preview-\(UUID().uuidString)")
                do {
                    let subset = try snapshot.projection(of: [item.id])
                    guard subset.byteCount <= DriveFormat.maximumQuickLookBytes else { continue }
                    _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                    try DiskDriveStorage.makePrivateDirectory(directory)
                    let file = try await DriveFiles.export(
                        subset,
                        from: source,
                        to: directory,
                        maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
                    )
                    guard !Task.isCancelled, !self.vaultLocked, self.preview == currentURL else {
                        try? FileManager.default.removeItem(at: directory)
                        break
                    }
                    storeCachedPreview(itemID: item.id, versionID: versionID, file: file, directory: directory)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
        }
        guard !Task.isCancelled, !self.vaultLocked, self.preview == currentURL else { return }
        popOutPreviewItems = orderedPopOutPreviewItems(including: currentURL)
        popOutPreview = currentURL
    }

    func closeStage() {
        pendingStageTransition = nil
        stage = nil
        clearPreview()
    }

    private func invalidateQuickLook() {
        if isShowingStorageLens {
            if busy == "Preparing preview" {
                previewRead?.cancel()
            }
            clearPopOutPreview()
            return
        }
        pendingPreview = nil
        previewRequestID = nil
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil
        popOutPreview = nil
        let previousDirectory = previewDirectory
        preview = nil
        previewDirectory = nil
        previewState = .idle
        if stage?.isQuickPreview == true {
            pruneStaleCachedPreviews()
            if let previousDirectory, !isCachedPreviewDirectory(previousDirectory) {
                try? FileManager.default.removeItem(at: previousDirectory)
            }
        } else {
            removeAllCachedPreviews()
            if let previousDirectory {
                try? FileManager.default.removeItem(at: previousDirectory)
            }
            popOutPreviewItems = []
        }
    }

    func quickLookVersion(_ version: DriveVersion, named name: String, from readable: any DriveReadable) {
        guard (name as NSString).pathExtension.lowercased() != DriveArchive.fileExtension else { return }
        if version.size > DriveFormat.maximumQuickLookBytes {
            previewState = .failed(DriveError.previewTooLarge.localizedDescription)
            problem = DriveError.previewTooLarge.localizedDescription
            return
        }
        cancelPreview()
        if let previousDirectory = previewDirectory, !isCachedPreviewDirectory(previousDirectory) {
            try? FileManager.default.removeItem(at: previousDirectory)
        }
        preview = nil
        previewDirectory = nil
        popOutPreview = nil
        problem = nil

        let request = UUID()
        previewRequestID = request
        previewState = .loading(itemID: nil, bytesCompleted: 0, totalBytes: version.size)

        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATD-preview-\(UUID().uuidString)")
            let read = Task<URL, Error> {
                try Task.checkCancellation()
                var snapshot = DriveCatalog()
                try snapshot.insert(DriveItem(parent: nil, name: name, kind: .file, date: version.date, versions: [version]))
                if snapshot.byteCount > DriveFormat.maximumQuickLookBytes {
                    throw DriveError.previewTooLarge
                }
                _ = try snapshot.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                try DiskDriveStorage.makePrivateDirectory(directory)
                return try await DriveFiles.export(
                    snapshot,
                    from: readable,
                    to: directory,
                    maximumExpandedBytes: DriveFormat.maximumQuickLookBytes,
                    progress: { completed, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.previewRequestID == request else { return }
                            self.previewState = .loading(
                                itemID: nil,
                                bytesCompleted: completed,
                                totalBytes: total
                            )
                        }
                    }
                )
            }
            self.previewRead = read
            let result = await read.result
            if self.previewRequestID == request {
                self.previewRead = nil
            }
            defer {
                if self.previewDirectory != directory && !self.isCachedPreviewDirectory(directory) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            guard self.previewRequestID == request, !Task.isCancelled, !self.vaultLocked else { return }
            self.previewRequestID = nil
            self.previewTask = nil
            switch result {
            case .success(let file):
                self.previewDirectory = directory
                self.preview = file
                self.previewState = .ready(file)
                self.popOutPreviewItems = [file]
                self.popOutPreview = file
            case .failure(let error):
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if error is CancellationError || self.vaultLocked {
                    self.previewState = .idle
                } else {
                    let message = Self.describe(error)
                    self.previewState = .failed(message)
                    self.problem = message
                }
            }
        }
    }

    func clearPopOutPreview() {
        popOutPreview = nil
        popOutPreviewItems = []
        if let popOutPreviewDirectory {
            try? FileManager.default.removeItem(at: popOutPreviewDirectory)
        }
        popOutPreviewDirectory = nil
    }

    func clearPreview() {
        pendingPreview = nil
        previewRequestID = nil
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil
        preview = nil
        clearPopOutPreview()
        previewState = .idle
        let activeDir = previewDirectory
        previewDirectory = nil
        removeAllCachedPreviews()
        if let activeDir { try? FileManager.default.removeItem(at: activeDir) }
    }

    private func isCachedPreviewDirectory(_ directory: URL) -> Bool {
        cachedPreviews.values.contains { $0.directory == directory }
    }

    private func touchCachedPreview(_ itemID: UUID) {
        cachedPreviewOrder.removeAll { $0 == itemID }
        cachedPreviewOrder.append(itemID)
    }

    private func storeCachedPreview(itemID: UUID, versionID: UUID, file: URL, directory: URL) {
        if let existing = cachedPreviews[itemID], existing.directory != directory {
            try? FileManager.default.removeItem(at: existing.directory)
        }
        cachedPreviews[itemID] = CachedPreview(versionID: versionID, file: file, directory: directory)
        touchCachedPreview(itemID)
        while cachedPreviewOrder.count > Self.maxCachedPreviews {
            let evictedID = cachedPreviewOrder.removeFirst()
            guard let evicted = cachedPreviews[evictedID] else { continue }
            if evicted.directory == previewDirectory {
                cachedPreviewOrder.append(evictedID)
                break
            }
            cachedPreviews.removeValue(forKey: evictedID)
            try? FileManager.default.removeItem(at: evicted.directory)
        }
    }

    private func pruneStaleCachedPreviews() {
        var staleIDs: [UUID] = []
        for (id, entry) in cachedPreviews {
            guard let item = catalog.items[id],
                  canQuickLook(item),
                  item.current?.id == entry.versionID else {
                staleIDs.append(id)
                continue
            }
        }
        for id in staleIDs {
            if let removed = cachedPreviews.removeValue(forKey: id) {
                try? FileManager.default.removeItem(at: removed.directory)
            }
            cachedPreviewOrder.removeAll { $0 == id }
        }
    }

    private func removeAllCachedPreviews() {
        for entry in cachedPreviews.values {
            try? FileManager.default.removeItem(at: entry.directory)
        }
        cachedPreviews.removeAll()
        cachedPreviewOrder.removeAll()
    }
}
