import AppKit
import FileProvider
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

enum DriveOfflineAvailability: Equatable, Sendable {
    case pinned
    case cached
    case cloudOnly

    var label: String {
        switch self {
        case .pinned: "Pinned Offline"
        case .cached: "Cached Locally"
        case .cloudOnly: "Cloud Only"
        }
    }
}

struct DriveOfflineSelectionState: Equatable, Sendable {
    let totalCount: Int
    let pinnedCount: Int
    let cachedCount: Int
    let cloudOnlyCount: Int
    let pendingCount: Int
    let hasEvictableItem: Bool

    var canKeepOffline: Bool {
        totalCount > 0 && pinnedCount < totalCount
    }

    var canFreeUpSpace: Bool {
        hasEvictableItem
    }

    var summaryText: String {
        var parts: [String] = []
        if pinnedCount > 0 {
            parts.append("\(pinnedCount.formatted()) pinned")
        }
        if cachedCount > 0 {
            parts.append("\(cachedCount.formatted()) cached")
        }
        if cloudOnlyCount > 0 {
            parts.append("\(cloudOnlyCount.formatted()) cloud only")
        }
        return parts.isEmpty ? "Cloud Only" : parts.joined(separator: " · ")
    }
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

enum DriveSearchScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case thisFolder = "This folder"
    case thisWorkspace = "This workspace"
    case allWorkspaces = "All workspaces"
    var id: Self { self }
}

enum DriveDateRange: String, CaseIterable, Identifiable, Hashable, Sendable {
    case anyTime = "Any time"
    case today = "Today"
    case last7Days = "Last 7 days"
    case last30Days = "Last 30 days"
    case thisYear = "This year"
    var id: Self { self }

    var chipTitle: String { "Modified: \(rawValue)" }

    func matches(_ item: DriveItem, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        let date = item.trashedAt ?? item.modified
        switch self {
        case .anyTime:
            return true
        case .today:
            return calendar.isDate(date, inSameDayAs: now)
        case .last7Days:
            guard let cutoff = calendar.date(byAdding: .day, value: -7, to: now) else { return true }
            return date >= cutoff
        case .last30Days:
            guard let cutoff = calendar.date(byAdding: .day, value: -30, to: now) else { return true }
            return date >= cutoff
        case .thisYear:
            return calendar.component(.year, from: date) == calendar.component(.year, from: now)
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
    var dateRange: DriveDateRange = .anyTime
    var searchScope: DriveSearchScope = .thisWorkspace
    var sort: DriveSort = .name
    var ascending = true

    init(
        folder: UUID? = nil,
        section: DriveSection = .files,
        search: String = "",
        filter: DriveFilter = .all,
        criterion: DriveCriterion = .any,
        dateRange: DriveDateRange = .anyTime,
        searchScope: DriveSearchScope = .thisWorkspace,
        sort: DriveSort = .name,
        ascending: Bool = true
    ) {
        self.folder = folder
        self.section = section
        self.search = search
        self.filter = filter
        self.criterion = criterion
        self.dateRange = dateRange
        self.searchScope = searchScope
        self.sort = sort
        self.ascending = ascending
    }

    init(
        folder: UUID? = nil,
        section: DriveSection = .files,
        search: String = "",
        filter: DriveFilter = .all,
        criterion: DriveCriterion = .any,
        dateRange: DriveDateRange = .anyTime,
        searchInFolder: Bool,
        sort: DriveSort = .name,
        ascending: Bool = true
    ) {
        self.init(
            folder: folder,
            section: section,
            search: search,
            filter: filter,
            criterion: criterion,
            dateRange: dateRange,
            searchScope: searchInFolder ? .thisFolder : .thisWorkspace,
            sort: sort,
            ascending: ascending
        )
    }

    var searchInFolder: Bool {
        get { searchScope == .thisFolder }
        set { searchScope = newValue ? .thisFolder : .thisWorkspace }
    }

    var term: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var hasFilters: Bool { filter != .all || criterion != .any || dateRange != .anyTime }
    var showsLocation: Bool { section != .files || !term.isEmpty }
    var scopedFolder: UUID? { section == .files && searchScope == .thisFolder && !term.isEmpty ? folder : nil }
    var isCrossWorkspaceSearch: Bool { section == .files && searchScope == .allWorkspaces && !term.isEmpty }

    mutating func clearFilters() {
        filter = .all
        criterion = .any
        dateRange = .anyTime
    }

    var sortOrder: [DriveOrder] {
        get { [DriveOrder(field: sort, order: ascending ? .forward : .reverse)] }
        set {
            guard let first = newValue.first else { return }
            sort = first.field
            ascending = first.order == .forward
        }
    }

    func results(
        in catalog: DriveCatalog,
        now: Date = Date(),
        calendar: Calendar = .current,
        contentMatchIDs: Set<UUID> = []
    ) -> [DriveItem] {
        results(
            in: catalog,
            index: DriveCatalogIndex(catalog: catalog),
            now: now,
            calendar: calendar,
            contentMatchIDs: contentMatchIDs
        )
    }

    func results(
        in catalog: DriveCatalog,
        index: DriveCatalogIndex,
        now: Date = Date(),
        calendar: Calendar = .current,
        contentMatchIDs: Set<UUID> = []
    ) -> [DriveItem] {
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
            if !text.isEmpty && !item.name.localizedStandardContains(text) && !contentMatchIDs.contains(item.id) {
                return false
            }
            return criterion.matches(item)
                && dateRange.matches(item, now: now, calendar: calendar)
                && index.matches(filter, item: item)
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

enum DriveErrorScope: Equatable, Sendable {
    case workspace
    case studio(saveFailure: Bool = false)
    case quickPreview
    case sheet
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

struct DriveActiveTransfer: Identifiable, Equatable {
    let id: UUID
    let jobID: UUID?
    let title: String
    let bytesCompleted: Int64
    let totalBytes: Int64?

    var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(max(Double(bytesCompleted) / Double(totalBytes), 0), 1)
    }
}

struct DriveClipboardPayload: Codable, Equatable, Sendable {
    static let typeIdentifier = "blue.catbird.atprotodrive.clipboard"
    static let pasteboardType = NSPasteboard.PasteboardType(typeIdentifier)

    let windowID: UUID
    let libraryKey: String?
    let driveIdentity: String?
    let ids: Set<UUID>
    let token: UUID?

    init(
        windowID: UUID,
        libraryKey: String?,
        driveIdentity: String? = nil,
        ids: Set<UUID>,
        token: UUID? = nil
    ) {
        self.windowID = windowID
        self.libraryKey = libraryKey
        self.driveIdentity = driveIdentity
        self.ids = ids
        self.token = token
    }
}

struct DriveClipboardSession: @unchecked Sendable {
    let windowID: UUID
    let libraryKey: String?
    let driveIdentity: String
    let ids: Set<UUID>
    let snapshot: DriveCatalog
    let storage: any DriveReadable
    let sourceAccounts: Set<String>
    let createdAt: Date
    let expiresAt: Date
}

final class DriveClipboardCoordinator: @unchecked Sendable {
    static let shared = DriveClipboardCoordinator()
    static let defaultSessionTTL: TimeInterval = 900
    static let defaultMaxSessionCount = 4

    private let lock = NSLock()
    private var sessions: [UUID: DriveClipboardSession] = [:]
    private let maxSessionCount: Int
    private let sessionTTL: TimeInterval
    private let makeSleepTask: @Sendable (Duration, UInt64, DriveClipboardCoordinator) -> Task<Void, Never>
    private let now: @Sendable () -> Date
    private var expirationTask: Task<Void, Never>?
    private var scheduledExpirationDate: Date?
    private var expirationGeneration: UInt64 = 0

    init<C: Clock>(
        maxSessionCount: Int = DriveClipboardCoordinator.defaultMaxSessionCount,
        sessionTTL: TimeInterval = DriveClipboardCoordinator.defaultSessionTTL,
        clock: C,
        now: @escaping @Sendable () -> Date = { Date() }
    ) where C.Duration == Duration {
        self.maxSessionCount = maxSessionCount
        self.sessionTTL = sessionTTL
        self.makeSleepTask = { delay, generation, coordinator in
            let deadline = clock.now.advanced(by: delay)
            return Task.detached(priority: .utility) { [weak coordinator] in
                do {
                    try await clock.sleep(until: deadline, tolerance: nil)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                coordinator?.expireSessions(generation: generation)
            }
        }
        self.now = now
    }

    convenience init(
        maxSessionCount: Int = DriveClipboardCoordinator.defaultMaxSessionCount,
        sessionTTL: TimeInterval = DriveClipboardCoordinator.defaultSessionTTL,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            maxSessionCount: maxSessionCount,
            sessionTTL: sessionTTL,
            clock: ContinuousClock(),
            now: now
        )
    }

    deinit {
        expirationTask?.cancel()
    }

    var activeSessionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return sessions.count
    }

    func register(
        windowID: UUID,
        libraryKey: String?,
        driveIdentity: String,
        ids: Set<UUID>,
        snapshot: DriveCatalog,
        storage: any DriveReadable,
        sourceAccounts: Set<String> = [],
        now: Date? = nil
    ) -> DriveClipboardPayload {
        let currentTime = now ?? self.now()
        let token = UUID()
        let session = DriveClipboardSession(
            windowID: windowID,
            libraryKey: libraryKey,
            driveIdentity: driveIdentity,
            ids: ids,
            snapshot: snapshot,
            storage: storage,
            sourceAccounts: sourceAccounts,
            createdAt: currentTime,
            expiresAt: currentTime.addingTimeInterval(sessionTTL)
        )
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            pruneExpiredLocked(now: currentTime)
            enforceCapacityLocked(reserving: 1)
            if session.expiresAt > currentTime {
                sessions[token] = session
            }
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
        return DriveClipboardPayload(
            windowID: windowID,
            libraryKey: libraryKey,
            driveIdentity: driveIdentity,
            ids: ids,
            token: token
        )
    }

    func session(for token: UUID) -> DriveClipboardSession? {
        let result: (session: DriveClipboardSession?, taskToCancel: Task<Void, Never>?) = {
            lock.lock()
            defer { lock.unlock() }
            let currentTime = now()
            pruneExpiredLocked(now: currentTime)
            let taskToCancel = rescheduleExpirationLocked(now: currentTime)
            return (sessions[token], taskToCancel)
        }()
        result.taskToCancel?.cancel()
        return result.session
    }

    func removeSession(for token: UUID) {
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            let currentTime = now()
            let removed = sessions.removeValue(forKey: token) != nil
            let countBeforePrune = sessions.count
            pruneExpiredLocked(now: currentTime)
            guard removed || sessions.count != countBeforePrune else { return nil }
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
    }

    private func pruneExpiredLocked(now: Date) {
        sessions = sessions.filter { $0.value.expiresAt > now }
    }

    private func enforceCapacityLocked(reserving slots: Int) {
        let limit = max(0, maxSessionCount - slots)
        guard sessions.count > limit else { return }
        let overflow = sessions.count - limit
        let oldestKeys = sessions
            .sorted { $0.value.createdAt < $1.value.createdAt }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            sessions.removeValue(forKey: key)
        }
    }

    private func rescheduleExpirationLocked(now: Date) -> Task<Void, Never>? {
        guard let nextExpiry = sessions.values.map(\.expiresAt).min() else {
            let previous = expirationTask
            expirationTask = nil
            scheduledExpirationDate = nil
            expirationGeneration &+= 1
            return previous
        }
        if expirationTask != nil, scheduledExpirationDate == nextExpiry {
            return nil
        }
        let previous = expirationTask
        expirationGeneration &+= 1
        let generation = expirationGeneration
        scheduledExpirationDate = nextExpiry
        let delay = max(0, nextExpiry.timeIntervalSince(now))
        expirationTask = makeSleepTask(.seconds(delay), generation, self)
        return previous
    }

    private func expireSessions(generation: UInt64) {
        let taskToCancel: Task<Void, Never>? = {
            lock.lock()
            defer { lock.unlock() }
            guard generation == expirationGeneration else { return nil }
            let currentTime = now()
            expirationTask = nil
            scheduledExpirationDate = nil
            pruneExpiredLocked(now: currentTime)
            return rescheduleExpirationLocked(now: currentTime)
        }()
        taskToCancel?.cancel()
    }
}

enum PendingStageTransition: Equatable {
    case close
    case revertDraft
    case edit(DriveItem)
    case quickLook(DriveItem)
    case openInlinePreview(DriveItem)
    case newTextDocument
    case railSelect(DriveItem)
    case railOpen(DriveItem)
    case railSpace(DriveItem)
    case navigate(folder: UUID?, section: DriveSection, selecting: UUID?)
    case lockVault
    case sessionNavigation(BrowserSession.NavigationTransition)
}

@MainActor @Observable
final class DriveBrowser {
    let windowID = UUID()
    let thumbnails = DriveThumbnails()
    /// Remote folders do not download full file payloads for thumbnails until
    /// the user explicitly chooses to fetch previews.
    var fetchRemoteThumbnails = false {
        didSet {
            if !fetchRemoteThumbnails && oldValue {
                Task { await thumbnails.clear() }
            }
        }
    }
    private let source: any DriveStorage
    private let replica: DriveReplica?
    private(set) var offlineStatus: DriveReplica.Status?
    private(set) var offlineConflicts: [DriveConflictItem] = []
    private(set) var catalogLevelOfflineConflict = false
    var offlineConflict: Bool { !offlineConflicts.isEmpty || catalogLevelOfflineConflict }
    var hasOfflineConflicts: Bool { offlineConflict }
    var comparison: DriveComparisonMode? {
        didSet {
            sheetProblem = nil
        }
    }
    var remoteStorage: any DriveStorage { source }
    @ObservationIgnored private var syncAfterWrite = false
    var storage: any DriveStorage {
        if let replica, offlineStatus != nil { return replica }
        return source
    }
    var hasLocalContent: Bool {
        storage is DiskDriveStorage || offlineStatus != nil
    }
    var isRemoteOnlyStorage: Bool {
        !hasLocalContent
    }
    var allowsAutomaticThumbnails: Bool {
        !vaultLocked && (!isRemoteOnlyStorage || fetchRemoteThumbnails)
    }

    func thumbnailImage(for item: DriveItem) async throws -> CGImage? {
        guard allowsAutomaticThumbnails, DriveThumbnails.supports(item) else { return nil }
        return try await thumbnails.image(item, from: storage)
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
    private let vaultKeyStore: any DriveVaultKeyStore
    private let ownerAuthenticator: any DeviceOwnerAuthenticating
    /// The open drive, for checking that an imported recovery card belongs to it.
    var recoveryCardDestination: LabyrinthRecoveryCard.Destination {
        .drive(handle: teamDrive?.groupHandle ?? account?.handle, spaceURI: teamDrive?.spaceURI ?? cloud?.spaceURI)
    }
    var spaceStorage: SpaceDriveStorage? { source as? SpaceDriveStorage }
    var teamStorage: TeamDriveStorage? { source as? TeamDriveStorage }
    var libraryKey: String? { teamDrive.map { TeamDriveMetadata.replicaKey(for: $0.spaceURI) } ?? account?.id }
    /// Origin-trust classification for exports, drag promises, and Quick Look previews in this browser.
    var trustOrigin: DriveTrustOrigin {
        if teamDrive != nil { return .teamSharedDrive }
        if readOnly { return .sharedCopy }
        if account != nil || cloud != nil { return .personalCloud }
        return .localPersonal
    }

    /// Trust classification for a conflict version preview or export.
    func conflictTrustOrigin(isLocal: Bool) -> DriveTrustOrigin {
        if teamDrive != nil { return .teamSharedDrive }
        if readOnly { return .sharedCopy }
        return isLocal ? .localPersonal : .remoteConflict
    }

    /// Canonical identity for distinguishing same-drive moves from cross-drive copies across windows.
    var driveIdentity: String {
        if readOnly {
            return "readonly:\(windowID.uuidString)"
        }
        if let libraryKey {
            return libraryKey
        }
        return "local:\(library.disk.root.standardizedFileURL.path)"
    }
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
    var isFinderMounted: (@MainActor () -> Bool)?
    var onUnmountFromFinder: (@MainActor () async throws -> Void)?
    var onEvictFinderItems: (@MainActor (_ itemIDs: Set<UUID>) async -> Void)?
    var onOpenFolder: (@MainActor (_ folder: DriveItem) -> Void)?
    @ObservationIgnored var conflictPersistenceLockTimeout: Duration = .seconds(5)

    var isMountedInFinder: Bool {
        if let isFinderMounted {
            return isFinderMounted()
        }
        let config = DriveSharedConfigStore(root: syncStateRoot).loadConfig()
        if let teamURI = teamDrive?.spaceURI {
            return config.enabledTeamDrives.contains { $0.spaceURI == teamURI }
        }
        if let accountID = account?.id {
            return config.enabledAccountDIDs.contains(accountID)
        }
        return false
    }
    var onSessionNavigation: (@MainActor (_ transition: BrowserSession.NavigationTransition) -> Void)?
    private(set) var visible: [DriveItem] = []
    private(set) var crossWorkspaceResults: [DriveWorkspaceSearchResult] = []
    private(set) var omittedLockedWorkspaceCount = 0
    private(set) var localContentMatchIDs: Set<UUID> = []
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
    @ObservationIgnored private var contentSearchTask: Task<Void, Never>?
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
    /// Exclusive lifecycle/modal operation label (vault lock/unlock, setup, encryption upgrade, repair, share).
    private(set) var modalBusy: String?
    var hasModalOperation: Bool { modalBusy != nil }
    /// Aggregate activity label for compatibility with lifecycle sheets and tests.
    /// Setting `busy` controls `modalBusy` without blocking decoupled tracks during transfers.
    var busy: String? {
        get {
            modalBusy
                ?? activeMutationLabel
                ?? activeReadLabel
                ?? activeTransferEntries.first?.title
        }
        set {
            modalBusy = newValue
        }
    }
    var workspaceProblem: String?
    var studioProblem: String?
    private(set) var studioSaveFailed = false
    var previewProblem: String?
    var sheetProblem: String?
    var problem: String? {
        get {
            if dialog != nil || comparison != nil {
                return sheetProblem ?? studioProblem ?? previewProblem ?? workspaceProblem
            }
            return workspaceProblem ?? studioProblem ?? previewProblem ?? sheetProblem
        }
        set {
            if let newValue {
                if dialog != nil || comparison != nil {
                    sheetProblem = newValue
                } else if stage?.draft != nil {
                    studioProblem = newValue
                } else if stage?.isQuickPreview == true {
                    previewProblem = newValue
                } else {
                    workspaceProblem = newValue
                }
            } else {
                workspaceProblem = nil
                studioProblem = nil
                studioSaveFailed = false
                previewProblem = nil
                sheetProblem = nil
            }
        }
    }
    var notice: String?
    var dialog: DriveDialog? {
        didSet {
            sheetProblem = nil
        }
    }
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
    private(set) var cachedOfflineItemIDs: Set<UUID> = []
    private(set) var pendingOfflineItemIDs: Set<UUID> = []
    private(set) var togglingOfflineItemIDs: Set<UUID> = []
    @ObservationIgnored private var offlineAvailabilityTask: Task<Void, Never>?
    private(set) var usage: DriveUsage?
    private(set) var isMeasuringUsage = false
    @ObservationIgnored private var usageTask: Task<Void, Never>?
    var stage: DriveWorkspaceStage? {
        didSet {
            guard oldValue != stage else { return }
            switch stage {
            case .document:
                studioProblem = nil
                studioSaveFailed = false
                if case .quickPreview = oldValue {
                    previewProblem = nil
                }
            case .quickPreview:
                previewProblem = nil
                if case .document = oldValue {
                    studioProblem = nil
                    studioSaveFailed = false
                }
            case nil:
                studioProblem = nil
                studioSaveFailed = false
                previewProblem = nil
            }
        }
    }
    var pendingStageTransition: PendingStageTransition?
    @ObservationIgnored private var pendingLockDiscardingPendingEdits = false
    @ObservationIgnored var onConfirmNavigate: (@MainActor (UUID?, DriveSection, UUID?) -> Void)?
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
    private(set) var blockedPreviewNotice: DrivePreviewTrustPolicy.PreviewBlockedNotice?
    @ObservationIgnored var quarantineApplier: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:)
    private struct CachedPreview {
        let versionID: UUID
        let file: URL
        let directory: URL
    }
    private static let maxCachedPreviews = 24
    private static let maxLocalPopOutPrewarmItems = 20
    private static let maxLocalPopOutItemBytes: Int64 = 16 * 1024 * 1024

    // Track A: Non-blocking read tasks (previews, Document Studio reads, backup selection prep)
    private(set) var isReadingDocument = false
    private(set) var isPreparingBackup = false
    private var activeReadLabel: String? {
        if isReadingDocument { return "Reading document" }
        if isPreparingBackup { return "Preparing selected files" }
        return nil
    }
    @ObservationIgnored private var pendingPreview: (item: DriveItem, request: UUID)?
    @ObservationIgnored private var previewRequestID: UUID?
    @ObservationIgnored private var previewRead: Task<URL, Error>?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var cachedPreviews: [UUID: CachedPreview] = [:]
    @ObservationIgnored private var cachedPreviewOrder: [UUID] = []
    @ObservationIgnored private var documentReadTask: Task<Void, Never>?
    @ObservationIgnored private var documentReadGeneration: UInt64 = 0
    @ObservationIgnored private var backupPrepTask: Task<Void, Never>?
    @ObservationIgnored private var backupPrepGeneration: UInt64 = 0

    // Track B: Serialized catalog mutation queue
    private struct PendingCatalogMutation {
        let label: String
        let affectedIDs: Set<UUID>
        let catalogWide: Bool
        let afterSuccess: (@MainActor () -> Void)?
        let afterCompletion: (@MainActor (Bool) -> Void)?
        let operation: @MainActor () async -> Bool
    }
    private(set) var activeMutationLabel: String?
    private(set) var mutatingItemIDs: Set<UUID> = []
    private(set) var hasCatalogWideMutation = false
    private(set) var isSavingDocument = false
    @ObservationIgnored private var activeMutation: PendingCatalogMutation?
    @ObservationIgnored private var pendingMutations: [PendingCatalogMutation] = []
    @ObservationIgnored private var mutationRunner: Task<Void, Never>?

    // Track C: Concurrent TransferQueue jobs
    private struct ActiveTransferEntry {
        let id: UUID
        let title: String
        var jobID: UUID?
        var task: Task<Void, Never>?
    }
    private var activeTransferEntries: [ActiveTransferEntry] = []
    private(set) var isSyncing = false

    // UndoManager integration with catalog revision tracking
    @ObservationIgnored weak var undoManager: UndoManager?
    @ObservationIgnored private var expectedUndoRevision: Int?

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
        guard !readOnly || teamDrive != nil else { return nil }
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
        (!readOnly || teamDrive != nil) && (account != nil || teamDrive != nil || cloud != nil)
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

    var searchWorkspace: DriveSearchWorkspace {
        if let teamDrive, let account {
            return .teamDrive(
                accountDID: account.id,
                spaceURI: teamDrive.spaceURI,
                title: teamDrive.displayTitle,
                handle: account.handle
            )
        }
        if readOnly, let account {
            let shareURI = spaceStorage?.spaceURI ?? driveIdentity
            return .sharedDrive(
                accountDID: account.id,
                shareURI: shareURI,
                title: "Shared with Me",
                handle: account.handle
            )
        }
        if let account {
            return .personalDrive(
                accountDID: account.id,
                handle: account.handle,
                isEncrypted: isEncrypted
            )
        }
        return .local(
            rootPath: library.disk.root.standardizedFileURL.path,
            isSample: library.isSample
        )
    }

    var localSearchReader: (any DriveBlockStorage)? {
        if let disk = source as? DiskDriveStorage {
            return disk
        }
        if let replica, offlineStatus != nil {
            return replica
        }
        return nil
    }

    private func cancelPendingQuery() {
        queryTask?.cancel()
        queryTask = nil
        contentSearchTask?.cancel()
        contentSearchTask = nil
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
        if targetQuery.isCrossWorkspaceSearch {
            refreshCrossWorkspaceResults()
        } else {
            crossWorkspaceResults = []
            omittedLockedWorkspaceCount = 0
            localContentMatchIDs = []
            applyVisible(results)
            scheduleLocalContentSearch(for: targetQuery, excludingIDs: Set(results.map(\.id)))
        }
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
        if !vaultLocked {
            library.searchIndex.register(
                workspace: searchWorkspace,
                catalog: latest,
                index: catalogIndex,
                localReader: localSearchReader
            )
        }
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
        if loaded && offlineStatus != nil {
            refreshOfflineAvailability()
        }
    }

    private func refreshVisible() {
        contentSearchTask?.cancel()
        contentSearchTask = nil
        if query.isCrossWorkspaceSearch {
            refreshCrossWorkspaceResults()
            return
        }
        crossWorkspaceResults = []
        omittedLockedWorkspaceCount = 0
        localContentMatchIDs = []
        let results = query.results(in: catalog, index: catalogIndex)
        applyVisible(results)
        if !query.term.isEmpty {
            scheduleLocalContentSearch(for: query, excludingIDs: Set(results.map(\.id)))
        }
    }

    private func refreshCrossWorkspaceResults() {
        let currentQuery = query
        let response = library.searchIndex.searchNames(
            query: currentQuery.term,
            filter: currentQuery.filter,
            criterion: currentQuery.criterion,
            dateRange: currentQuery.dateRange,
            sort: currentQuery.sort,
            ascending: currentQuery.ascending
        )
        crossWorkspaceResults = response.results
        omittedLockedWorkspaceCount = response.omittedLockedCount
        let existingIDs = Set(response.results.map(\.id))
        let debounce = searchDebounce
        let searchIndex = library.searchIndex
        contentSearchTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let contentMatches = await searchIndex.searchLocalContentResults(
                query: currentQuery.term,
                filter: currentQuery.filter,
                criterion: currentQuery.criterion,
                dateRange: currentQuery.dateRange,
                excludingIDs: existingIDs,
                limit: 25
            )
            guard !Task.isCancelled, let self, self.query == currentQuery else { return }
            guard !contentMatches.isEmpty else { return }
            let seen = Set(self.crossWorkspaceResults.map(\.id))
            let additions = contentMatches.filter { !seen.contains($0.id) }
            if !additions.isEmpty {
                self.crossWorkspaceResults.append(contentsOf: additions)
            }
        }
    }

    private func scheduleLocalContentSearch(for targetQuery: DriveQuery, excludingIDs: Set<UUID>) {
        guard !targetQuery.term.isEmpty,
              !targetQuery.isCrossWorkspaceSearch,
              let reader = localSearchReader else {
            return
        }
        let snapshot = catalog
        let index = catalogIndex
        let expectedVersion = catalogVersion
        let debounce = searchDebounce
        contentSearchTask = Task { [weak self] in
            if debounce > .zero {
                try? await Task.sleep(for: debounce)
            }
            guard !Task.isCancelled else { return }
            let matched = await Task.detached(priority: .utility) {
                await DriveLocalTextContentMatcher.matchingItemIDs(
                    in: snapshot,
                    index: index,
                    query: targetQuery,
                    reader: reader,
                    excludingIDs: excludingIDs
                )
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.query == targetQuery,
                  self.catalogVersion == expectedVersion,
                  !matched.isEmpty else {
                return
            }
            self.localContentMatchIDs = matched
            let combined = targetQuery.results(in: snapshot, index: index, contentMatchIDs: matched)
            self.applyVisible(combined)
        }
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
    var canAdd: Bool { !readOnly && query.section == .files && query.term.isEmpty && loaded && !hasModalOperation }
    var canMutateActiveItems: Bool { !readOnly && query.section != .trash && loaded && !hasModalOperation }
    var dropState: DriveDropState {
        DriveDropState(
            readOnly: readOnly,
            section: query.section,
            searchTerm: query.term,
            loaded: loaded,
            isBusy: hasModalOperation
        )
    }
    var progress: TransferJobRecord? { (job ?? activeTransferEntries.first?.jobID).flatMap { queue.job(id: $0) } }
    var waitingLabel: String? { library.waits(account?.id).map { "Waiting for your server until \(DriveError.time($0))" } }
    var busyLabel: String? { busy.map { waitingLabel ?? $0 } }

    var activeTransfers: [DriveActiveTransfer] {
        activeTransferEntries.map { entry in
            let record = entry.jobID.flatMap { queue.job(id: $0) }
            return DriveActiveTransfer(
                id: entry.id,
                jobID: entry.jobID,
                title: record?.title ?? entry.title,
                bytesCompleted: record?.bytesCompleted ?? 0,
                totalBytes: record?.totalBytes
            )
        }
    }

    var hasActiveTransfers: Bool { !activeTransferEntries.isEmpty }

    var aggregateTransferProgress: Double? {
        var completed: Int64 = 0
        var total: Int64 = 0
        for transfer in activeTransfers {
            if let itemTotal = transfer.totalBytes, itemTotal > 0 {
                completed += min(transfer.bytesCompleted, itemTotal)
                total += itemTotal
            }
        }
        guard total > 0 else { return nil }
        return min(max(Double(completed) / Double(total), 0), 1)
    }

    func isMutating(_ itemID: UUID) -> Bool {
        hasModalOperation || hasCatalogWideMutation || mutatingItemIDs.contains(itemID)
    }

    func isMutatingAny(_ ids: Set<UUID>) -> Bool {
        hasModalOperation || hasCatalogWideMutation || !mutatingItemIDs.isDisjoint(with: ids)
    }

    func isMutatingDocument(_ itemID: UUID?) -> Bool {
        hasModalOperation || isSavingDocument || (itemID.map { isMutating($0) } ?? false)
    }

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

    func recordError(_ message: String, in scope: DriveErrorScope) {
        switch scope {
        case .workspace:
            workspaceProblem = message
        case .studio(let saveFailure):
            studioProblem = message
            studioSaveFailed = saveFailure
        case .quickPreview:
            previewProblem = message
        case .sheet:
            sheetProblem = message
        }
    }

    func clearError(for scope: DriveErrorScope) {
        switch scope {
        case .workspace:
            workspaceProblem = nil
        case .studio:
            studioProblem = nil
            studioSaveFailed = false
        case .quickPreview:
            previewProblem = nil
        case .sheet:
            sheetProblem = nil
        }
    }

    private func hasError(in scope: DriveErrorScope) -> Bool {
        switch scope {
        case .workspace: workspaceProblem != nil
        case .studio: studioProblem != nil
        case .quickPreview: previewProblem != nil
        case .sheet: sheetProblem != nil
        }
    }

    func dismissDropped() async {
        do {
            try await replica?.acknowledgeDropped()
            dropped = []
        } catch { recordError(Self.describe(error), in: .workspace) }
    }

    var selectedAreStarred: Bool { selection.allSatisfy { catalog.items[$0]?.starred == true } }

    func canInlineRename(_ item: DriveItem) -> Bool {
        canMutateActiveItems && !isMutating(item.id) && dialog == nil && catalog.items[item.id] != nil
    }

    func beginInlineRename(_ item: DriveItem, surface: DriveInlineRenameSurface) {
        guard canInlineRename(item) else { return }
        clearError(for: .workspace)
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
            recordError("An item named “\(proposedName)” already exists in this folder. Try “\(suggestion)”.", in: .workspace)
            return false
        case .invalid(let reason):
            recordError(reason, in: .workspace)
            return false
        }
    }

    init(storage: any DriveStorage, library: DriveLibrary, account: AccountStore.Account? = nil,
         queue: TransferQueue, readOnly: Bool = false, teamDrive: TeamDriveMetadata? = nil,
         locksRoot: URL = DriveSharedContainer.locksRootURL(),
         syncStateRoot: URL = DriveSharedContainer.syncStateRootURL(),
         vaultKeyStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
         ownerAuthenticator: any DeviceOwnerAuthenticating = LocalDeviceOwnerAuthenticator()) {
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
        self.vaultKeyStore = vaultKeyStore
        self.ownerAuthenticator = ownerAuthenticator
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
        guard loaded, !hasModalOperation, dialog == nil, comparison == nil, preview == nil, query.section != .trash else { return nil }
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
        if stage?.isDirty == true {
            pendingStageTransition = .navigate(folder: folder, section: section, selecting: id)
            return
        }
        performNavigate(to: folder, section: section, selecting: id)
    }

    private func performNavigate(to folder: UUID?, section: DriveSection, selecting id: UUID? = nil) {
        if query.folder != folder || query.section != section {
            closeStage()
        }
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
        guard !hasModalOperation, activeMutationLabel == nil, dialog == nil, comparison == nil, !hasActiveEditorStage else {
            pendingReload = true
            return
        }
        pendingReload = false
        let generation = library.token(libraryKey)
        let token = UUID()
        loadingID = token
        clearError(for: .workspace)
        do {
            if let space = spaceStorage, !readOnly {
                try space.requireLocallyUnlocked()
            } else if let teamDrive {
                try vaultKeyStore.requireNotLocked(for: teamDrive.spaceURI)
            } else if let account, !readOnly {
                let spaceURI = try SpaceDriveStorage.personalSpaceURI(forAccountDID: account.id)
                try vaultKeyStore.requireNotLocked(for: spaceURI)
            }
            let snapshot = try await replica?.snapshot()
            let latest: DriveCatalog
            if let snapshot {
                latest = snapshot.catalog
                if let cloud, !readOnly || teamDrive != nil { isEncrypted = (try? await cloud.isEncrypted()) ?? isEncrypted }
            } else {
                latest = try await source.load()
                if let cloud, !readOnly || teamDrive != nil { isEncrypted = (try? await cloud.isEncrypted()) ?? (teamDrive != nil) }
                await countNewerItems()
            }
            let builtIndex = await Self.buildIndex(for: latest)
            guard loadingID == token, !Task.isCancelled else { return }
            guard dialog == nil, comparison == nil, !hasActiveEditorStage else { pendingReload = true; return }
            lastToken = generation
            offlineStatus = snapshot?.status
            dropped = snapshot?.dropped ?? []
            offlineConflicts = snapshot?.status.conflicts ?? []
            catalogLevelOfflineConflict = snapshot?.status.catalogLevelConflict ?? false
            if expectedUndoRevision != nil && latest.revision != expectedUndoRevision {
                expectedUndoRevision = nil
            }
            install(latest, index: builtIndex)
            loaded = true
            vaultLocked = false
            refreshOfflineAvailability()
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
                recordError(Self.describe(error), in: .workspace)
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
        let scope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        run("Checking the server’s copy", scope: scope) {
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
                recordError(Self.describe(error), in: .sheet)
                return
            }
        } else {
            plan = basePlan
        }
        let replica = replica, title = "Repairing My Drive"
        run(title, scope: .sheet) {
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
            // Finder may still show a drive that was locked before starting over.
            self.onVaultUnlocked?(account.id)
        }
    }

    var canStartOver: Bool { vaultLocked && teamDrive == nil && !readOnly && account != nil && cloud != nil }

    /// Permanently deletes the account's locked My Drive, so that setup can make an empty one.
    func startOver(_ operation: DriveStartOver? = nil) async -> Bool {
        guard canStartOver, !hasModalOperation, let account, let cloud else { return false }
        cancelAllTransfers()
        modalBusy = "Deleting My Drive"
        clearError(for: .workspace)
        defer { modalBusy = nil }
        let owner = account.id, replica = replica, syncStateRoot = syncStateRoot
        do {
            let operation = try operation ?? .live(account: account)
            let lock = DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
            try await DriveCrossProcessLock.withLock(at: lock, timeout: .seconds(15)) {
                let delete: @Sendable () async throws -> Void = {
                    try await operation.run()
                    try await cloud.lockLocally()
                }
                if let replica {
                    try await replica.purgePermanently(discardingPendingEdits: true, waitForLock: .seconds(10), beforeRemove: delete)
                } else {
                    try await delete()
                }
                let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: owner)
                try? await DriveDomainStateStore(domainID: domainID, root: syncStateRoot).clear()
            }
            handleVaultLocked()
            await onVaultLocked?(owner)
            library.startedOver(owner)
            return true
        } catch {
            recordError(Self.describe(error), in: .workspace)
            return false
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
        guard let cloud, !readOnly || teamDrive != nil else { return }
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
        let scope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        run("Encrypting My Drive", scope: scope) {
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

    func rotateRecoveryCode(to recoveryCode: String) {
        guard let space = spaceStorage, let owner = account?.id, !readOnly, loaded, isEncrypted else { return }
        let scope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        let remoteLockURL = DriveCrossProcessLock.remoteLockURL(forAccountDID: owner, locksRoot: locksRoot)
        run("Rotating Recovery Code", scope: scope) {
            let updated = try await self.queue.driveOperation(
                "Rotating recovery code",
                accounts: [owner],
                onStart: { self.job = $0 },
                perform: { report in
                    try await DriveCrossProcessLock.withLock(at: remoteLockURL, timeout: .seconds(30)) {
                        try await space.rotateRecoveryCode(to: recoveryCode, progress: report)
                    }
                }
            )
            let builtIndex = await Self.buildIndex(for: updated)
            self.isEncrypted = true
            self.vaultLocked = false
            self.install(updated, index: builtIndex)
            self.library.changed(owner)
            self.lastToken = self.library.token(owner)
            self.onVaultUnlocked?(owner)
            self.notice = "Recovery code rotated. Your old recovery code is no longer valid — other Macs will need the new code to unlock."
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
        guard cloud != nil, !readOnly || teamDrive != nil, !hasModalOperation else { return false }
        if stage?.isDirty == true {
            pendingLockDiscardingPendingEdits = discardingPendingEdits
            pendingStageTransition = .lockVault
            if dialog != nil { dialog = nil }
            return false
        }
        return await performLockVaultLocally(discardingPendingEdits: discardingPendingEdits)
    }

    @discardableResult
    private func performLockVaultLocally(discardingPendingEdits: Bool = false) async -> Bool {
        guard let cloud, !readOnly || teamDrive != nil, !hasModalOperation else { return false }
        let errorScope: DriveErrorScope = dialog != nil ? .sheet : .workspace
        if !discardingPendingEdits, await hasPendingOfflineEdits() {
            recordError(DriveError.pendingChanges.localizedDescription, in: errorScope)
            return false
        }

        cancelAllTransfers()
        cancelPreview()
        documentReadTask?.cancel()
        backupPrepTask?.cancel()
        resetUndoState()

        loadingID = UUID()
        modalBusy = teamDrive != nil ? "Locking Team Drive" : "Locking My Drive"
        clearError(for: errorScope)
        notice = nil
        defer { modalBusy = nil }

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
            recordError(Self.describe(error), in: errorScope)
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
        mutationRunner?.cancel()
        mutationRunner = nil
        let droppedMutations = (activeMutation.map { [$0] } ?? []) + pendingMutations
        pendingMutations.removeAll()
        activeMutation = nil
        activeMutationLabel = nil
        for dropped in droppedMutations {
            dropped.afterCompletion?(false)
        }
        mutatingItemIDs = []
        hasCatalogWideMutation = false
        isSavingDocument = false
        isReadingDocument = false
        isPreparingBackup = false
        documentReadTask = nil
        backupPrepTask = nil
        activeTransferEntries.removeAll()
        expectedUndoRevision = nil
        undoManager?.removeAllActions(withTarget: self)

        Task { await thumbnails.clear() }
        offlineStatus = nil
        offlineConflicts = []
        catalogLevelOfflineConflict = false
        pinnedOfflineItemIDs = []
        cachedOfflineItemIDs = []
        pendingOfflineItemIDs = []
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
        pendingStageTransition = nil
        pendingLockDiscardingPendingEdits = false
        clearError(for: .workspace)
        clearError(for: .studio(saveFailure: false))
        clearError(for: .quickPreview)
        clearError(for: .sheet)
        notice = nil
        closeLens()
        closeStage()
        clearPreview()
        loaded = false
        vaultLocked = true
        isEncrypted = true
        library.searchIndex.markLocked(workspaceID: searchWorkspace.id, title: searchWorkspace.title)
        setCatalog(DriveCatalog(), index: .empty)
        selection = []
    }

    /// Non-secret presence check for whether this Mac's Keychain holds a recovery code for the active drive.
    func hasStoredRecoveryCode() async throws -> Bool {
        guard let stored = try await cloud?.storedRecoveryCode() else { return false }
        return !stored.isEmpty
    }

    /// Single non-bypassable owner-authentication boundary for revealing a stored recovery code in UI.
    func revealStoredRecoveryCode(
        reason: String = "reveal your Labyrinth recovery code",
        authenticator: (any DeviceOwnerAuthenticating)? = nil
    ) async throws -> DriveRecoveryAuthGate.RevealOutcome {
        let gateAuthenticator = authenticator ?? ownerAuthenticator
        return try await DriveRecoveryAuthGate.revealSecret(
            using: gateAuthenticator,
            reason: reason,
            fetchSecret: { try await self.cloud?.storedRecoveryCode() }
        )
    }

    /// Single non-bypassable owner-authentication boundary for starting a recovery code rotation in UI.
    func authorizeRecoveryCodeRotation(
        reason: String = "rotate your Labyrinth recovery code",
        authenticator: (any DeviceOwnerAuthenticating)? = nil
    ) async -> DriveRecoveryAuthGate.ActionOutcome {
        let gateAuthenticator = authenticator ?? ownerAuthenticator
        return await DriveRecoveryAuthGate.authorizeAction(
            using: gateAuthenticator,
            reason: reason
        )
    }

    /// Exclusive lifecycle/modal track (vault unlock/lock, setup, repair, encryption upgrade, share).
    func run(
        _ label: String,
        scope: DriveErrorScope = .workspace,
        retainingResult: Bool = false,
        afterSuccess: (@MainActor () -> Void)? = nil,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        guard !hasModalOperation else { return }
        loadingID = UUID()
        modalBusy = label
        if !retainingResult { dismissResult() }
        clearError(for: scope)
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
                    if error as? DriveError == .rolledBack, canRepair { rolledBack = true } else { recordError(Self.describe(error), in: scope) }
                    await showWhatWasSaved()
                }
            }
            job = nil
            task = nil
            modalBusy = nil
            if succeeded, !vaultLocked, let afterSuccess {
                afterSuccess()
            }
            if !hasModalOperation {
                if !loaded && !setupRequired && !vaultLocked && !rolledBack && !hasError(in: scope) { await load() }
                else if syncAfterWrite {
                    syncAfterWrite = false
                    if !catalogLevelOfflineConflict && !Task.isCancelled && !vaultLocked { sync() }
                } else if pendingReload && dialog == nil && comparison == nil && !hasActiveEditorStage && !vaultLocked { await load(synchronize: false) }
            }
        }
    }

    // MARK: Track B — Serialized Catalog Mutation Queue

    private func enqueueMutation(
        _ label: String,
        scope: DriveErrorScope = .workspace,
        affectedIDs: Set<UUID> = [],
        catalogWide: Bool = false,
        retainingResult: Bool = false,
        afterSuccess: (@MainActor () -> Void)? = nil,
        afterCompletion: (@MainActor (Bool) -> Void)? = nil,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard !hasModalOperation else {
            afterCompletion?(false)
            return
        }
        if !retainingResult { dismissResult() }
        clearError(for: scope)
        notice = nil
        let work = PendingCatalogMutation(
            label: label,
            affectedIDs: affectedIDs,
            catalogWide: catalogWide,
            afterSuccess: afterSuccess,
            afterCompletion: afterCompletion
        ) { [weak self] in
            guard let self else { return false }
            do {
                try await operation()
                return true
            } catch is CancellationError {
                if !self.vaultLocked {
                    self.notice = "Cancelled"
                    await self.showWhatWasSaved()
                }
                return false
            } catch {
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else {
                    if error as? DriveError == .rolledBack, self.canRepair {
                        self.rolledBack = true
                    } else {
                        self.recordError(Self.describe(error), in: scope)
                    }
                    await self.showWhatWasSaved()
                }
                return false
            }
        }
        pendingMutations.append(work)
        if activeMutationLabel == nil {
            activeMutationLabel = label
        }
        refreshMutationState()
        guard mutationRunner == nil else { return }
        mutationRunner = Task { [weak self] in
            guard let self else { return }
            while !self.pendingMutations.isEmpty, !self.vaultLocked, !Task.isCancelled {
                let next = self.pendingMutations.removeFirst()
                self.activeMutation = next
                self.activeMutationLabel = next.label
                self.refreshMutationState()
                let succeeded = await next.operation()
                self.activeMutation = nil
                self.refreshMutationState()
                let completedCleanly = succeeded && !self.vaultLocked
                if completedCleanly, let afterSuccess = next.afterSuccess {
                    afterSuccess()
                }
                next.afterCompletion?(completedCleanly)
                if self.syncAfterWrite && !self.isSyncing {
                    self.syncAfterWrite = false
                    if !self.catalogLevelOfflineConflict && !Task.isCancelled && !self.vaultLocked {
                        self.sync()
                    }
                }
            }
            if !self.pendingMutations.isEmpty {
                let remaining = self.pendingMutations
                self.pendingMutations.removeAll()
                for pending in remaining {
                    pending.afterCompletion?(false)
                }
            }
            self.activeMutation = nil
            self.activeMutationLabel = nil
            self.refreshMutationState()
            self.mutationRunner = nil
            if self.pendingReload && self.dialog == nil && self.comparison == nil && !self.hasActiveEditorStage && !self.vaultLocked {
                await self.load(synchronize: false)
            }
        }
    }

    private func refreshMutationState() {
        var ids = activeMutation?.affectedIDs ?? []
        var wide = activeMutation?.catalogWide ?? false
        for queued in pendingMutations {
            ids.formUnion(queued.affectedIDs)
            if queued.catalogWide { wide = true }
        }
        mutatingItemIDs = ids
        hasCatalogWideMutation = wide
    }

    // MARK: Track C — Concurrent Transfers

    func runTransfer(
        _ label: String,
        scope: DriveErrorScope = .workspace,
        retainingResult: Bool = false,
        _ operation: @escaping @MainActor (_ trackJob: @escaping @MainActor (UUID) -> Void) async throws -> Void
    ) {
        guard !hasModalOperation else { return }
        if !retainingResult { dismissResult() }
        clearError(for: scope)
        notice = nil
        let transferID = UUID()
        activeTransferEntries.append(ActiveTransferEntry(id: transferID, title: label, jobID: nil, task: nil))
        let transferTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await operation { [weak self] jobID in
                    guard let self else { return }
                    if let index = self.activeTransferEntries.firstIndex(where: { $0.id == transferID }) {
                        self.activeTransferEntries[index].jobID = jobID
                    }
                }
            } catch is CancellationError {
                if !self.vaultLocked {
                    self.notice = "Cancelled"
                    await self.showWhatWasSaved()
                }
            } catch {
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else {
                    if error as? DriveError == .rolledBack, self.canRepair {
                        self.rolledBack = true
                    } else {
                        self.recordError(Self.describe(error), in: scope)
                    }
                    await self.showWhatWasSaved()
                }
            }
            self.activeTransferEntries.removeAll { $0.id == transferID }
            if self.syncAfterWrite && !self.isSyncing {
                self.syncAfterWrite = false
                if !self.catalogLevelOfflineConflict && !Task.isCancelled && !self.vaultLocked {
                    self.sync()
                }
            } else if self.pendingReload && self.activeMutationLabel == nil && self.dialog == nil && self.comparison == nil && !self.hasActiveEditorStage && !self.vaultLocked {
                await self.load(synchronize: false)
            }
        }
        if let index = activeTransferEntries.firstIndex(where: { $0.id == transferID }) {
            activeTransferEntries[index].task = transferTask
        }
    }

    @discardableResult
    func trackExternalTransfer(id: UUID = UUID(), title: String, jobID: UUID? = nil, task: Task<Void, Never>? = nil) -> UUID {
        activeTransferEntries.append(ActiveTransferEntry(id: id, title: title, jobID: jobID, task: task))
        return id
    }

    func updateExternalTransfer(_ id: UUID, jobID: UUID) {
        if let index = activeTransferEntries.firstIndex(where: { $0.id == id }) {
            activeTransferEntries[index].jobID = jobID
        }
    }

    func finishExternalTransfer(_ id: UUID) {
        activeTransferEntries.removeAll { $0.id == id }
    }

    func cancelTransfer(id: UUID) {
        guard let entry = activeTransferEntries.first(where: { $0.id == id || $0.jobID == id }) else { return }
        entry.task?.cancel()
        if let jobID = entry.jobID {
            queue.cancel(jobID: jobID)
        }
    }

    func cancelAllTransfers() {
        let entries = activeTransferEntries
        for entry in entries {
            entry.task?.cancel()
            if let jobID = entry.jobID {
                queue.cancel(jobID: jobID)
            }
        }
    }

    func cancelPreview() {
        previewGeneration &+= 1
        pendingPreview = nil
        previewRequestID = nil
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil
        if previewState.isLoading {
            previewState = .idle
        }
        blockedPreviewNotice = nil
    }

    /// A storage v3 drive saves in steps, so work that failed or was cancelled may be partly done.
    private func showWhatWasSaved() async {
        guard loaded, !readOnly, offlineStatus == nil, let drive = source as? DriveV3Storage,
              let saved = await drive.lastSeen(), saved.revision != catalog.revision else { return }
        // An open draft keeps the revision it was started from.
        guard dialog == nil else { pendingReload = true; return }
        let builtIndex = await Self.buildIndex(for: saved)
        guard dialog == nil else { pendingReload = true; return }
        expectedUndoRevision = nil
        setCatalog(saved, index: builtIndex)
        library.changed(account?.id)
        lastToken = library.token(account?.id)
        onLocalChange?(account?.id)
    }

    func cancel() {
        cancelPreview()
        documentReadGeneration &+= 1
        documentReadTask?.cancel()
        documentReadTask = nil
        isReadingDocument = false
        backupPrepGeneration &+= 1
        backupPrepTask?.cancel()
        backupPrepTask = nil
        isPreparingBackup = false
        task?.cancel()
        if let job { queue.cancel(jobID: job) }
        cancelAllTransfers()
    }

    nonisolated static let genericFallbackDescription = "The operation could not be completed. Try again or check your local settings and connection."

    nonisolated static func describe(_ error: any Error) -> String {
        if let error = error as? DriveImportError { return "\(error.progress) \(describe(error.reason))" }
        if let error = error as? DriveError { return error.localizedDescription }
        if let error = error as? DriveKeychainError { return error.localizedDescription }
        if let error = error as? DriveSyncAuthError { return error.localizedDescription }
        if let error = error as? NSFileProviderError { return error.localizedDescription }
        if let error = error as? CocoaError { return error.localizedDescription }
        if let error = error as? URLError { return error.localizedDescription }
        if let error = error as? POSIXError { return error.localizedDescription }
        if let error = error as? BackupError { return error.localizedDescription }
        if let error = error as? SpaceAdminError { return error.localizedDescription }

        if let localized = error as? any LocalizedError,
           let rawDescription = localized.errorDescription {
            let detail = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty {
                let lower = detail.lowercased()
                if lower.contains("atproto_kem") || lower.contains("kem key") {
                    return "My Drive requires an #atproto_kem key in your account’s DID document. (\(detail))"
                }
                if lower.contains("atproto_space_host") || lower.contains("space_host") || lower.contains("space host") {
                    return "My Drive requires an #atproto_space_host service in your account’s DID document. (\(detail))"
                }
                if lower.contains("com.atproto.space.") || (lower.contains("xrpcnotsupported") && lower.contains("space")) {
                    return "\(DriveError.unsupportedServer.localizedDescription) (\(detail))"
                }
                return detail
            }
        }
        return genericFallbackDescription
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
            offlineStatus = .init(
                lastSync: status.lastSync,
                pending: true,
                conflicts: status.conflicts,
                catalogLevelConflict: status.catalogLevelConflict
            )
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

    /// True whenever the inline Labyrinth Vault lens is available, including read-only Team Shared Drives
    /// so members can inspect vault metadata, verify their recovery code, and lock locally.
    var supportsVaultLens: Bool {
        supportsSyncAndVaultLenses || (teamDrive != nil && (isEncrypted || cloud != nil))
    }

    func openLens(_ lens: DriveWorkspaceLens) {
        guard loaded else { return }
        switch lens {
        case .storage:
            break
        case .offlineSync:
            guard supportsSyncAndVaultLenses else { return }
        case .vault:
            guard supportsVaultLens else { return }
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
            if isPreparingPreview {
                cancelPreview()
            }
            clearPopOutPreview()
            refreshOfflineAvailability()
        case .vault:
            usageTask?.cancel()
            usageTask = nil
            isMeasuringUsage = false
            if isPreparingPreview {
                cancelPreview()
            }
            clearPopOutPreview()
        }
    }

    func closeLens() {
        usageTask?.cancel()
        usageTask = nil
        isMeasuringUsage = false
        if isPreparingPreview {
            cancelPreview()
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
            if isPreparingPreview {
                cancelPreview()
            }
            clearPopOutPreview()
        }
    }

    var supportsOfflinePinning: Bool {
        !readOnly && replica != nil && (account != nil || teamDrive != nil) && !vaultLocked
    }

    var finderDomainID: String? {
        if let teamDrive {
            return DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamDrive.spaceURI)
        }
        if let account, !readOnly {
            return DriveDomainDescriptor.domainRawID(forAccountDID: account.id)
        }
        return nil
    }

    func isItemPinnedOffline(_ item: DriveItem) -> Bool {
        DriveDomainStateStore.isPinned(item: item, pinnedIDs: pinnedOfflineItemIDs, in: catalog)
    }

    func isItemCachedOffline(_ item: DriveItem) -> Bool {
        cachedOfflineItemIDs.contains(item.id)
    }

    func isItemPendingUpload(_ item: DriveItem) -> Bool {
        guard !pendingOfflineItemIDs.isEmpty else { return false }
        if pendingOfflineItemIDs.contains(item.id) { return true }
        guard item.isFolder else { return false }
        let descendants = DriveDomainStateStore.descendantItemIDs(of: item, in: catalog, includeFolders: false)
        return !descendants.isDisjoint(with: pendingOfflineItemIDs)
    }

    func offlineAvailability(for item: DriveItem) -> DriveOfflineAvailability {
        if isItemPinnedOffline(item) {
            return .pinned
        }
        if isItemCachedOffline(item) {
            return .cached
        }
        return .cloudOnly
    }

    func offlineSelectionState(for ids: Set<UUID>) -> DriveOfflineSelectionState {
        let items = ids.compactMap { catalog.items[$0] }.filter { !catalog.isTrashed($0) }
        var pinnedCount = 0
        var cachedCount = 0
        var cloudOnlyCount = 0
        var pendingCount = 0
        var hasEvictableItem = false

        for item in items {
            let availability = offlineAvailability(for: item)
            let isPending = isItemPendingUpload(item)
            if isPending {
                pendingCount += 1
            }
            switch availability {
            case .pinned:
                pinnedCount += 1
                if offlineStatus != nil && !isPending {
                    hasEvictableItem = true
                }
            case .cached:
                cachedCount += 1
                if offlineStatus != nil && !isPending {
                    hasEvictableItem = true
                }
            case .cloudOnly:
                cloudOnlyCount += 1
            }
        }

        return DriveOfflineSelectionState(
            totalCount: items.count,
            pinnedCount: pinnedCount,
            cachedCount: cachedCount,
            cloudOnlyCount: cloudOnlyCount,
            pendingCount: pendingCount,
            hasEvictableItem: hasEvictableItem
        )
    }

    private func notifyFinderLocalChange() {
        if let teamDrive {
            onTeamLocalChange?(teamDrive.spaceURI)
        } else {
            onLocalChange?(account?.id)
        }
    }

    func refreshOfflineAvailability() {
        guard loaded, let replica, offlineStatus != nil, let domainID = finderDomainID else {
            pinnedOfflineItemIDs = []
            cachedOfflineItemIDs = []
            pendingOfflineItemIDs = []
            return
        }
        offlineAvailabilityTask?.cancel()
        let snapshot = catalog
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        offlineAvailabilityTask = Task {
            // Read only. This view can hold an older catalog than Finder, so pruning here
            // could erase a pin on a file that Finder just added.
            let pinned = await stateStore.pinnedItemIDs()
            let cached = await replica.offlineItemAvailability(for: snapshot)
            let pending = (try? await replica.pendingItemIDs()) ?? []
            guard !Task.isCancelled, !self.vaultLocked else { return }
            self.pinnedOfflineItemIDs = pinned
            self.cachedOfflineItemIDs = cached
            self.pendingOfflineItemIDs = pending
        }
    }

    func setOfflinePinned(_ pinned: Bool, for item: DriveItem) {
        setOfflinePinned(pinned, for: [item.id])
    }

    func setOfflinePinned(_ pinned: Bool, for ids: Set<UUID>) {
        guard loaded, supportsOfflinePinning, let replica, let domainID = finderDomainID, busy == nil else { return }
        let snapshot = catalog
        let targets = ids
            .compactMap { snapshot.items[$0] }
            .filter { !snapshot.isTrashed($0) && !togglingOfflineItemIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        guard offlineStatus != nil else {
            if pinned {
                sync(enable: true)
            }
            return
        }
        let targetIDs = Set(targets.map(\.id))
        let remote = source
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        togglingOfflineItemIDs.formUnion(targetIDs)
        clearError(for: .workspace)
        Task {
            defer { self.togglingOfflineItemIDs.subtract(targetIDs) }
            do {
                if pinned {
                    for item in targets {
                        try Task.checkCancellation()
                        try await replica.pinItem(item, in: snapshot, from: remote)
                    }
                    let changed = try await stateStore.setPinned(targetIDs, pinned: true)
                    if !changed {
                        try? await stateStore.bumpStateVersion()
                    }
                    guard !self.vaultLocked else { return }
                    self.notifyFinderLocalChange()
                    if targets.count == 1, let only = targets.first {
                        self.notice = "Pinned “\(only.name)” for offline use."
                    } else {
                        self.notice = "Pinned \(targets.count.formatted()) items for offline use."
                    }
                } else {
                    let pendingIDs = (try? await replica.pendingItemIDs()) ?? []
                    var evictedItems: [DriveItem] = []
                    var skippedPendingCount = 0
                    for item in targets {
                        try Task.checkCancellation()
                        let isPending: Bool
                        if pendingIDs.contains(item.id) {
                            isPending = true
                        } else if item.isFolder {
                            let descendants = DriveDomainStateStore.descendantItemIDs(
                                of: item,
                                in: snapshot,
                                includeFolders: false
                            )
                            isPending = !descendants.isDisjoint(with: pendingIDs)
                        } else {
                            isPending = false
                        }
                        if isPending {
                            skippedPendingCount += 1
                            continue
                        }
                        _ = try await replica.evictItem(item, in: snapshot)
                        evictedItems.append(item)
                    }
                    guard !self.vaultLocked else { return }
                    if evictedItems.isEmpty && skippedPendingCount > 0 {
                        throw DriveError.pendingChanges
                    }
                    if !evictedItems.isEmpty {
                        var idsToUnpin = Set(evictedItems.map(\.id))
                        var finderEvictIDs = Set<UUID>()
                        for item in evictedItems {
                            if item.isFolder {
                                idsToUnpin.formUnion(
                                    DriveDomainStateStore.descendantItemIDs(of: item, in: snapshot, includeFolders: true)
                                )
                                finderEvictIDs.formUnion(
                                    DriveDomainStateStore.descendantItemIDs(of: item, in: snapshot, includeFolders: false)
                                )
                            } else {
                                finderEvictIDs.insert(item.id)
                            }
                        }
                        let changed = try await stateStore.setPinned(idsToUnpin, pinned: false)
                        if !changed {
                            try? await stateStore.bumpStateVersion()
                        }
                        if !finderEvictIDs.isEmpty {
                            await self.onEvictFinderItems?(finderEvictIDs)
                        }
                        self.notifyFinderLocalChange()
                        if evictedItems.count == 1, let only = evictedItems.first, skippedPendingCount == 0 {
                            self.notice = "Freed local space for “\(only.name)”."
                        } else if skippedPendingCount > 0 {
                            let itemWord = evictedItems.count == 1 ? "item" : "items"
                            let pendingWord = skippedPendingCount == 1 ? "pending item" : "pending items"
                            self.notice = "Freed local space for \(evictedItems.count.formatted()) \(itemWord) · Kept \(skippedPendingCount.formatted()) \(pendingWord)."
                        } else {
                            self.notice = "Freed local space for \(evictedItems.count.formatted()) items."
                        }
                    }
                }
                let latestCatalog = self.catalog
                let updatedPinned = await stateStore.pinnedItemIDs()
                let updatedCached = await replica.offlineItemAvailability(for: latestCatalog)
                let updatedPending = (try? await replica.pendingItemIDs()) ?? []
                guard !self.vaultLocked else { return }
                self.pinnedOfflineItemIDs = updatedPinned
                self.cachedOfflineItemIDs = updatedCached
                self.pendingOfflineItemIDs = updatedPending
            } catch {
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if !self.vaultLocked {
                    self.recordError(Self.describe(error), in: .workspace)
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
                self.recordError(Self.describe(error), in: .workspace)
            }
        }
    }

    func emptyTrash() {
        if canDelete {
            deletePermanently(trashed)
            return
        }
        guard !readOnly, loaded else { return }
        let target = storage
        enqueueMutation("Emptying Trash", catalogWide: true) {
            let before = self.catalog
            var draft = before
            let removed = try draft.emptyTrash()
            guard removed > 0 else { return }
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            self.expectedUndoRevision = nil
            self.apply(DriveChange(after, []), index: builtIndex)
            self.notice = removed == 1 ? "Emptied 1 item from Trash." : "Emptied \(removed.formatted()) items from Trash."
        }
    }

    func prunePreviousVersions() {
        guard !readOnly, loaded else { return }
        let target = storage
        enqueueMutation("Pruning previous versions", catalogWide: true) {
            let before = self.catalog
            var draft = before
            let pruned = try draft.prunePreviousVersions()
            guard pruned > 0 else { return }
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            self.expectedUndoRevision = nil
            self.apply(DriveChange(after, []), index: builtIndex)
            self.notice = pruned == 1 ? "Pruned 1 previous version." : "Pruned \(pruned.formatted()) previous versions."
        }
    }

    func verifyOfflineFiles() {
        guard let replica, offlineStatus != nil, !hasModalOperation else { return }
        let remote = source
        let owner = replica.ownerKey
        let involved = accounts
        dialog = nil
        runTransfer("Checking offline files") { trackJob in
            let count = try await self.queue.driveOperation("Checking offline files", accounts: involved, onStart: trackJob) { report in
                try await replica.verifyOfflineFiles(with: remote, owner: owner, progress: report)
            }
            self.notice = count == 0 ? "All offline files verified." : "Verified all offline files and replaced \(count) damaged or missing parts."
        }
    }

    private func syncFinderConflictState(owner: String, snapshot: DriveReplica.Snapshot) async {
        let domainID = DriveConflictStateReconciler.domainID(
            owner: owner,
            teamSpaceURI: teamDrive?.spaceURI
        )
        _ = await DriveConflictStateReconciler.syncFinderState(
            domainID: domainID,
            syncStateRoot: syncStateRoot,
            snapshot: snapshot
        )
    }

    func sync(enable: Bool = false, preserve: Bool = false) {
        guard let replica, loaded, !hasModalOperation, !isSyncing else { return }
        guard enable || offlineStatus != nil else { return }
        let remote = source, local = library.disk
        let owner = replica.ownerKey
        let involved = accounts
        let driveLabel = teamDrive?.displayTitle ?? "My Drive"
        let title = enable ? "Downloading \(driveLabel)" : preserve ? "Preserving offline edits" : "Syncing \(driveLabel)"
        dialog = nil
        isSyncing = true
        runTransfer(title, retainingResult: !enable && !preserve) { trackJob in
            defer {
                self.isSyncing = false
                if preserve { self.library.changed() }
            }
            do {
                let result = try await self.queue.driveOperation(title, accounts: involved, onStart: trackJob) { report in
                    if preserve {
                        return try await replica.preserveAndRefresh(with: remote, owner: owner, library: local, progress: report)
                    }
                    return try await replica.sync(with: remote, owner: owner, enable: enable, progress: report)
                }
                let builtIndex = await Self.buildIndex(for: result.catalog)
                let changed = self.catalog.revision != result.catalog.revision
                    || self.offlineStatus != result.status
                    || preserve
                if self.catalog.revision != result.catalog.revision {
                    self.expectedUndoRevision = nil
                }
                self.install(result.catalog, index: builtIndex)
                self.offlineStatus = result.status
                self.dropped = result.dropped
                (self.rolledBack, self.repairPlan) = (false, nil)
                await self.countNewerItems()
                self.offlineConflicts = result.status.conflicts
                self.catalogLevelOfflineConflict = result.status.catalogLevelConflict
                if preserve { self.comparison = nil }
                await self.syncFinderConflictState(owner: owner, snapshot: result)
                self.refreshOfflineAvailability()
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
                let domainID = DriveConflictStateReconciler.domainID(
                    owner: owner,
                    teamSpaceURI: self.teamDrive?.spaceURI
                )
                let outcome = await DriveConflictStateReconciler.recordOfflineConflict(
                    replica: replica,
                    domainID: domainID,
                    syncStateRoot: self.syncStateRoot,
                    waitForLock: self.conflictPersistenceLockTimeout,
                    onRetryComplete: { [weak self] retried in
                        guard let retried else { return }
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.offlineStatus = retried.status
                            self.offlineConflicts = retried.status.conflicts
                            self.catalogLevelOfflineConflict = retried.status.catalogLevelConflict
                        }
                    }
                )
                await self.showOfflineCopy()
                self.catalogLevelOfflineConflict = true
                if let teamDrive = self.teamDrive {
                    self.onTeamLocalChange?(teamDrive.spaceURI)
                } else {
                    self.onLocalChange?(self.account?.id)
                }
                if !outcome.replicaPersisted, let detail = outcome.persistenceErrorDescription {
                    self.recordError(
                        "\(Self.describe(DriveError.offlineConflict)) Could not save offline conflict state yet (\(detail)); retrying automatically when the lock is released.",
                        in: .workspace
                    )
                } else {
                    throw DriveError.offlineConflict
                }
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
                    self.recordError("Sync paused. The offline copy is still available. " + Self.describe(error), in: .workspace)
                } else { throw error }
            }
        }
    }

    /// A sync that stopped may already have merged what other Macs did.
    func showOfflineCopy() async {
        guard let snapshot = try? await replica?.snapshot() else { return }
        let builtIndex = await Self.buildIndex(for: snapshot.catalog)
        if snapshot.catalog.revision != catalog.revision {
            expectedUndoRevision = nil
        }
        (offlineStatus, dropped) = (snapshot.status, snapshot.dropped)
        offlineConflicts = snapshot.status.conflicts
        catalogLevelOfflineConflict = snapshot.status.catalogLevelConflict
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
            if !self.hasModalOperation && !self.isSyncing { self.sync() } else { self.syncAfterWrite = true }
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
        guard let replica, loaded, !hasModalOperation, !resolutions.isEmpty else { return }
        let owner = replica.ownerKey
        let involved = accounts
        let remote = source
        let errorScope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        runTransfer(title, scope: errorScope, retainingResult: true) { trackJob in
            let result = try await self.queue.driveOperation(title, accounts: involved, onStart: trackJob) { report in
                try await replica.resolveConflicts(resolutions, with: remote, owner: owner, progress: report)
            }
            let builtIndex = await Self.buildIndex(for: result.catalog)
            self.expectedUndoRevision = nil
            self.install(result.catalog, index: builtIndex)
            self.offlineStatus = result.status
            self.offlineConflicts = result.status.conflicts
            self.catalogLevelOfflineConflict = result.status.catalogLevelConflict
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
        let origin = conflictTrustOrigin(isLocal: isLocal)
        let quarantine = quarantineApplier
        try DrivePreviewTrustPolicy.validatePreview(
            fileName: item.name,
            contentType: item.contentType,
            origin: origin
        )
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
                trustOrigin: origin,
                applyQuarantine: quarantine,
                maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
            )
            try DrivePreviewTrustPolicy.validatePreview(
                fileName: item.name,
                contentType: item.contentType,
                origin: origin,
                fileURL: file
            )
            return (file, directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
    func exportConflictItem(_ item: DriveItem, isLocal: Bool, to directory: URL) {
        guard !item.isFolder, let version = item.current else { return }
        let origin = conflictTrustOrigin(isLocal: isLocal)
        let quarantine = quarantineApplier
        let remoteSource = source
        let localReplica = replica
        let title = "Exporting \(item.name)"
        runTransfer(title) { trackJob in
            let url = try await self.queue.driveOperation(title, accounts: self.accounts,
                                                          kind: .blobDownload, recordDestination: true, onStart: trackJob) { report in
                var single = DriveCatalog()
                try single.insert(DriveItem(parent: nil, name: item.name, kind: .file, date: version.date, versions: [version]))
                let readable: any DriveReadable
                if isLocal, let localReplica {
                    readable = await localReplica.hybridReadable(remote: remoteSource)
                } else {
                    readable = remoteSource
                }
                return try await DriveFiles.export(
                    single,
                    from: readable,
                    to: directory,
                    trustOrigin: origin,
                    applyQuarantine: quarantine,
                    progress: report
                )
            }
            self.notice = "Saved \(url.lastPathComponent) to \(directory.lastPathComponent)"
        }
    }

    private enum FinderMountGuardError: LocalizedError {
        case stillMounted(driveLabel: String)

        var errorDescription: String? {
            switch self {
            case .stillMounted(let driveLabel):
                "\(driveLabel) is currently shown in Finder. Unmount it from Finder before removing the offline copy."
            }
        }
    }

    func stopKeepingOffline(unmountFromFinder: Bool = false) {
        guard let replica, offlineStatus?.pending == false, offlineConflicts.isEmpty, !catalogLevelOfflineConflict, !hasModalOperation else { return }
        let driveLabel = teamDrive?.displayTitle ?? "My Drive"
        if isMountedInFinder && !unmountFromFinder {
            problem = FinderMountGuardError.stillMounted(driveLabel: driveLabel).localizedDescription
            return
        }
        let key = libraryKey
        dialog = nil
        run("Removing offline copy") {
            if self.isMountedInFinder {
                guard unmountFromFinder, let unmount = self.onUnmountFromFinder else {
                    throw FinderMountGuardError.stillMounted(driveLabel: driveLabel)
                }
                try await unmount()
                if self.isMountedInFinder {
                    throw FinderMountGuardError.stillMounted(driveLabel: driveLabel)
                }
            }
            try await replica.moveToTrash()
            self.offlineStatus = nil
            self.offlineConflicts = []
            self.catalogLevelOfflineConflict = false
            self.pinnedOfflineItemIDs = []
            self.cachedOfflineItemIDs = []
            self.pendingOfflineItemIDs = []
            self.comparison = nil
            self.expectedUndoRevision = nil
            self.library.changed(key)
            self.pendingReload = true
            self.notice = "The offline copy is in Finder Trash. \(driveLabel) remains on your server."
        }
    }

    func resetUndoState() {
        expectedUndoRevision = nil
        undoManager?.removeAllActions(withTarget: self)
    }

    private func canStartUndoReplay(delta: DriveCatalogDelta, reversing: Bool) -> Bool {
        guard !readOnly, loaded, !hasModalOperation else {
            expectedUndoRevision = nil
            return false
        }
        if activeMutation == nil && pendingMutations.isEmpty {
            guard expectedUndoRevision == catalog.revision,
                  delta.canApply(reversing: reversing, onto: catalog) else {
                expectedUndoRevision = nil
                recordError(DriveError.conflict.localizedDescription, in: .workspace)
                return false
            }
        }
        return true
    }

    private func registerUndo(
        actionName: String,
        delta: DriveCatalogDelta,
        reversing: Bool = true,
        restoreSelection: Set<UUID>,
        redoSelection: Set<UUID>
    ) {
        guard let undoManager, !delta.isEmpty else { return }
        undoManager.registerUndo(withTarget: self) { target in
            guard target.canStartUndoReplay(delta: delta, reversing: reversing) else {
                return
            }
            // Register the inverse synchronously while UndoManager.isUndoing / isRedoing is active
            // so AppKit places it on the opposite stack before the async catalog save completes.
            // If the queued replay is later refused or fails to save, `resetUndoState()` clears it.
            target.registerUndo(
                actionName: actionName,
                delta: delta,
                reversing: !reversing,
                restoreSelection: restoreSelection,
                redoSelection: redoSelection
            )
            target.enqueueUndoReplay(
                actionName: actionName,
                delta: delta,
                reversing: reversing,
                targetSelection: reversing ? restoreSelection : redoSelection
            )
        }
        undoManager.setActionName(actionName)
    }

    private func enqueueUndoReplay(
        actionName: String,
        delta: DriveCatalogDelta,
        reversing: Bool,
        targetSelection: Set<UUID>
    ) {
        guard !readOnly, loaded, !hasModalOperation else {
            resetUndoState()
            return
        }
        let target = storage
        let verb = reversing ? "Undoing \(actionName)" : "Redoing \(actionName)"
        enqueueMutation(verb, affectedIDs: delta.affectedIDs) {
            let current = self.catalog
            guard self.expectedUndoRevision == current.revision,
                  delta.canApply(reversing: reversing, onto: current) else {
                self.resetUndoState()
                self.recordError(DriveError.conflict.localizedDescription, in: .workspace)
                return
            }
            do {
                var draft = current
                try draft.apply(delta, reversing: reversing)
                let saved = try await target.save(draft, replacing: current)
                let builtIndex = await Self.buildIndex(for: saved)
                self.expectedUndoRevision = saved.revision
                self.apply(DriveChange(saved, targetSelection), index: builtIndex)
                self.notice = reversing ? "Undid \(actionName)" : "Redid \(actionName)"
            } catch {
                self.resetUndoState()
                throw error
            }
        }
    }

    func update(
        _ label: String,
        affectedIDs: Set<UUID> = [],
        catalogWide: Bool = false,
        undoActionName: String? = nil,
        reveal: ResultKind? = nil,
        change: @escaping @Sendable (inout DriveCatalog) throws -> Set<UUID>
    ) {
        guard !readOnly, loaded else { return }
        let target = storage, pending = reveal.map { ($0, interaction) }
        let previousSelection = selection
        let errorScope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        enqueueMutation(label, scope: errorScope, affectedIDs: affectedIDs, catalogWide: catalogWide) {
            let before = self.catalog
            var draft = before
            let selected = try change(&draft)
            let after = try await target.save(draft, replacing: before)
            let builtIndex = await Self.buildIndex(for: after)
            if case .group = self.dialog { self.query.clearFilters() }
            if let undoActionName {
                let delta = DriveCatalogDelta(from: before, to: after)
                self.expectedUndoRevision = after.revision
                self.registerUndo(
                    actionName: undoActionName,
                    delta: delta,
                    reversing: true,
                    restoreSelection: previousSelection,
                    redoSelection: selected
                )
            } else {
                self.expectedUndoRevision = nil
            }
            self.apply(DriveChange(after, selected), index: builtIndex, reveal: pending)
            self.dialog = nil
            if case .versionHistory = self.comparison { self.comparison = nil }
        }
    }

    func createFolder(named name: String, in parent: UUID? = nil) {
        let folder = parent ?? query.folder
        update("Creating folder", undoActionName: "New Folder", reveal: .added) { catalog in
            try [catalog.createFolder(named: name, parent: folder)]
        }
    }

    func rename(_ id: UUID, to name: String) {
        update("Renaming", affectedIDs: [id], undoActionName: "Rename", reveal: .renamed) { catalog in
            try catalog.rename(id, to: name)
            return [id]
        }
    }

    func toggleStars() {
        let ids = selection, value = !selectedAreStarred
        update("Updating stars", affectedIDs: ids, undoActionName: value ? "Star" : "Unstar") { catalog in
            try catalog.star(ids, value: value)
            return ids
        }
    }

    func toggleStar(for item: DriveItem) {
        guard canMutateActiveItems else { return }
        let targetID = item.id
        let newValue = !item.starred
        let preservedSelection = selection
        update("Updating star", affectedIDs: [targetID], undoActionName: newValue ? "Star" : "Unstar") { catalog in
            try catalog.star([targetID], value: newValue)
            return preservedSelection
        }
    }

    func setStarred(_ ids: Set<UUID>, value: Bool) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        let preservedSelection = selection
        update(
            value ? "Adding to Starred" : "Removing from Starred",
            affectedIDs: ids,
            undoActionName: value ? "Star" : "Unstar"
        ) { catalog in
            try catalog.star(ids, value: value)
            return preservedSelection
        }
    }

    func moveItems(_ ids: Set<UUID>, into destination: UUID?) {
        guard canMutateActiveItems, DriveDropPolicy.canMoveItems(ids, into: destination, in: catalog) else { return }
        update("Moving files", affectedIDs: ids, undoActionName: "Move") { catalog in
            try catalog.move(ids, into: destination)
            return []
        }
    }

    func trashItems(_ ids: Set<UUID>) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        update("Moving to Trash", affectedIDs: ids, undoActionName: "Move to Trash") { catalog in
            try catalog.trash(ids)
            return []
        }
    }

    func trashOrRestore() {
        let ids = selection, restore = !isShowingStorageLens && query.section == .trash
        update(
            restore ? "Restoring" : "Moving to Trash",
            affectedIDs: ids,
            undoActionName: restore ? "Restore" : "Move to Trash",
            reveal: restore ? .restored : nil
        ) { catalog in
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
        guard loaded, !ids.isEmpty, !hasModalOperation, dialog == nil else { return }
        let snapshot = catalog
        selection = ids
        backupPrepTask?.cancel()
        backupPrepGeneration &+= 1
        let generation = backupPrepGeneration
        isPreparingBackup = true
        clearError(for: .workspace)
        backupPrepTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.backupPrepGeneration == generation {
                    self.isPreparingBackup = false
                    self.backupPrepTask = nil
                }
            }
            guard self.backupPrepGeneration == generation else { return }
            do {
                let subset = try await DriveArchive.selectedItems(ids, in: snapshot)
                try Task.checkCancellation()
                guard self.backupPrepGeneration == generation else { return }
                guard !self.vaultLocked else { return }
                self.dialog = .backupSelection(subset)
            } catch is CancellationError {
                return
            } catch {
                guard self.backupPrepGeneration == generation else { return }
                if !self.vaultLocked {
                    self.recordError(Self.describe(error), in: .workspace)
                }
            }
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
        update("Organizing selection", affectedIDs: ids, undoActionName: "New Folder with Selection") { catalog in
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
        guard !ids.isEmpty else { return }
        update("Duplicating", affectedIDs: ids, undoActionName: "Duplicate", reveal: .added) { catalog in
            try catalog.duplicateBesideOriginals(ids)
        }
    }

    func pasteItems(_ ids: Set<UUID>, into destination: UUID?) {
        guard canAdd, !ids.isEmpty else { return }
        update("Pasting", affectedIDs: ids, undoActionName: "Paste", reveal: .added) { catalog in
            try catalog.pasteCopies(of: ids, into: destination)
        }
    }

    private func isSameLibraryPayload(_ payload: DriveClipboardPayload) -> Bool {
        if let payloadIdentity = payload.driveIdentity {
            return payloadIdentity == driveIdentity && payload.libraryKey == libraryKey
        }
        return payload.libraryKey == libraryKey
    }

    @discardableResult
    func copySelectionToPasteboard(
        pasteboard: NSPasteboard = .general,
        coordinator: DriveClipboardCoordinator = .shared
    ) -> Bool {
        guard loaded, query.section != .trash, !selection.isEmpty else { return false }
        let payload = coordinator.register(
            windowID: windowID,
            libraryKey: libraryKey,
            driveIdentity: driveIdentity,
            ids: selection,
            snapshot: catalog,
            storage: storage,
            sourceAccounts: accounts
        )
        guard let data = try? JSONEncoder().encode(payload) else {
            if let token = payload.token {
                coordinator.removeSession(for: token)
            }
            return false
        }
        pasteboard.clearContents()
        pasteboard.setData(data, forType: DriveClipboardPayload.pasteboardType)
        let names = selection.compactMap { catalog.items[$0]?.name }.sorted()
        if !names.isEmpty {
            pasteboard.setString(names.joined(separator: "\n"), forType: .string)
        }
        return true
    }

    func canPasteFromPasteboard(
        pasteboard: NSPasteboard = .general,
        coordinator: DriveClipboardCoordinator = .shared
    ) -> Bool {
        guard canAdd else { return false }
        if let data = pasteboard.data(forType: DriveClipboardPayload.pasteboardType),
           let payload = try? JSONDecoder().decode(DriveClipboardPayload.self, from: data),
           !payload.ids.isEmpty {
            if isSameLibraryPayload(payload) {
                return true
            }
            if let token = payload.token,
               let session = coordinator.session(for: token),
               payload.driveIdentity == nil || session.driveIdentity == payload.driveIdentity {
                return true
            }
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return true
        }
        return false
    }

    @discardableResult
    func pasteFromPasteboard(
        pasteboard: NSPasteboard = .general,
        coordinator: DriveClipboardCoordinator = .shared
    ) -> Bool {
        guard canAdd else { return false }
        if let data = pasteboard.data(forType: DriveClipboardPayload.pasteboardType),
           let payload = try? JSONDecoder().decode(DriveClipboardPayload.self, from: data),
           !payload.ids.isEmpty {
            if isSameLibraryPayload(payload) {
                let validIDs = payload.ids.filter { id in
                    guard let item = catalog.items[id] else { return false }
                    return !catalog.isTrashed(item)
                }
                guard !validIDs.isEmpty else { return false }
                pasteItems(validIDs, into: query.folder)
                return true
            }
            guard let token = payload.token,
                  let session = coordinator.session(for: token),
                  payload.driveIdentity == nil || session.driveIdentity == payload.driveIdentity else {
                notice = "Copied items are no longer available. Copy them again to paste into this drive."
                return false
            }
            let validIDs = payload.ids.filter { id in
                guard let item = session.snapshot.items[id] else { return false }
                return !session.snapshot.isTrashed(item)
            }
            guard !validIDs.isEmpty else {
                notice = "Copied items are no longer available. Copy them again to paste into this drive."
                return false
            }
            copyItems(
                validIDs,
                from: session.snapshot,
                source: session.storage,
                sourceAccounts: session.sourceAccounts,
                into: query.folder
            )
            return true
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            importFiles(urls)
            return true
        }
        return false
    }

    func importFiles(_ urls: [URL], replacing id: UUID? = nil, into destination: UUID? = nil) {
        let folder = destination ?? query.folder
        importFiles(urls, replacing: id, intoFolder: folder, starImported: false)
    }

    func importFiles(_ urls: [URL], replacing id: UUID? = nil, intoFolder folder: UUID?, starImported: Bool = false, allowFromAnySection: Bool = false) {
        let canImportToExplicitDestination = !readOnly && loaded && !hasModalOperation && (query.section != .trash)
        guard canAdd || (id != nil && !readOnly && loaded && !hasModalOperation) || (canImportToExplicitDestination && (starImported || allowFromAnySection || folder != query.folder)) else { return }
        let snapshot = catalog, target = storage
        let pending = id == nil ? (ResultKind.added, interaction) : nil
        let label = id != nil ? "Uploading new version" : (account == nil ? "Importing files" : "Uploading files")
        runTransfer(label) { trackJob in
            var result = try await self.queue.driveOperation(label, accounts: self.accounts, onStart: trackJob) { report in
                try await DriveFiles.importItems(urls, into: folder, catalog: snapshot, storage: target, replacing: id, progress: report)
            }
            if starImported && !result.selection.isEmpty {
                var starredCatalog = result.catalog
                try starredCatalog.star(result.selection, value: true)
                let saved = try await target.save(starredCatalog, replacing: result.catalog)
                result = DriveChange(saved, result.selection)
            }
            let builtIndex = await Self.buildIndex(for: result.catalog)
            self.expectedUndoRevision = nil
            self.apply(result, index: builtIndex, reveal: pending)
            guard self.hiddenResult == nil else { return }
            self.notice = id == nil ? "Added \(result.selection.count) \(result.selection.count == 1 ? "item" : "items")" : "Version saved"
        }
    }

    func compareFinderFiles(_ urls: [URL]) {
        guard canAdd, dialog == nil else { return }
        let folder = query.folder, snapshot = catalog, source = storage
        runTransfer("Comparing Finder files") { trackJob in
            let plan = try await self.queue.driveOperation("Comparing Finder files", accounts: self.accounts,
                                                           onStart: trackJob) { report in
                try await DriveFinderUpdate.compare(urls, into: folder, catalog: snapshot, storage: source, progress: report)
            }
            guard self.query.folder == folder, self.query.section == .files, self.dialog == nil, self.comparison == nil else { throw CancellationError() }
            self.comparison = .finderUpdate(plan)
        }
    }

    func applyFinderUpdate(_ plan: DriveFinderUpdate, selected: Set<UUID>) {
        guard canAdd, !selected.isEmpty else { return }
        let target = storage
        let errorScope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        runTransfer("Applying Finder changes", scope: errorScope) { trackJob in
            do {
                let result = try await self.queue.driveOperation("Applying Finder changes", accounts: self.accounts,
                                                                 onStart: trackJob) { report in
                    try await plan.apply(selected, to: target, progress: report)
                }
                let builtIndex = await Self.buildIndex(for: result.catalog)
                self.expectedUndoRevision = nil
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
        clearError(for: .workspace)
        clearError(for: .studio(saveFailure: false))
        invalidateQuickLook()
        stage = .document(DriveTextDraft(item: nil, value: "", targetFolder: query.folder))
    }

    func saveTextCopy(_ text: String, name: String) {
        guard !readOnly, !hasModalOperation else { return }
        let folder: UUID?
        if let draft = stage?.draft {
            folder = draft.targetFolder
        } else {
            folder = query.folder
        }
        let target = storage
        let pending = (ResultKind.added, interaction)
        isSavingDocument = true
        enqueueMutation("Saving a separate copy", scope: .studio(saveFailure: true)) {
            defer { self.isSavingDocument = false }
            let latest = try await target.load()
            let parent = (try? latest.folder(folder))?.id
            let change = try await DriveFiles.text(text, named: name, parent: parent, catalog: latest, storage: target)
            let builtIndex = await Self.buildIndex(for: change.catalog)
            self.expectedUndoRevision = nil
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

    func saveText(
        _ text: String,
        name: String,
        id: UUID?,
        afterSuccess: (@MainActor () -> Void)? = nil,
        afterCompletion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !readOnly, !hasModalOperation else {
            afterCompletion?(false)
            return
        }
        let folder: UUID?
        if let draft = stage?.draft {
            folder = draft.targetFolder
        } else {
            folder = query.folder
        }
        let target = storage
        let pending = id == nil ? (ResultKind.added, interaction) : nil
        isSavingDocument = true
        enqueueMutation(
            "Saving document",
            scope: .studio(saveFailure: id != nil),
            affectedIDs: id.map { [$0] } ?? [],
            afterSuccess: afterSuccess,
            afterCompletion: afterCompletion
        ) {
            defer { self.isSavingDocument = false }
            let snapshot = self.catalog
            let change = try await DriveFiles.text(text, named: name, parent: folder, catalog: snapshot, storage: target, replacing: id)
            let builtIndex = await Self.buildIndex(for: change.catalog)
            self.expectedUndoRevision = nil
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

    func saveActiveDocumentDraft() async -> Bool {
        guard !readOnly,
              !hasModalOperation,
              case .document(let draft) = stage,
              draft.canSave else {
            return false
        }
        return await withCheckedContinuation { continuation in
            var resumed = false
            let finish: @MainActor (Bool) -> Void = { succeeded in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: succeeded)
            }
            saveText(draft.text, name: draft.filename, id: draft.item?.id, afterCompletion: finish)
        }
    }

    func discardActiveDocumentDraft() {
        pendingStageTransition = nil
        pendingLockDiscardingPendingEdits = false
        if case .document(let draft) = stage {
            draft.revert()
        }
        closeStage()
    }

    func edit(_ item: DriveItem) {
        if stage?.isDirty == true {
            pendingStageTransition = .edit(item)
            return
        }
        performEdit(item)
    }

    func performEdit(_ item: DriveItem) {
        guard let version = item.current, !hasModalOperation else { return }
        invalidateQuickLook()
        documentReadTask?.cancel()
        documentReadGeneration &+= 1
        let generation = documentReadGeneration
        isReadingDocument = true
        clearError(for: .workspace)
        let source = storage
        documentReadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.documentReadGeneration == generation {
                    self.isReadingDocument = false
                    self.documentReadTask = nil
                }
            }
            guard self.documentReadGeneration == generation else { return }
            do {
                let data = try await DriveFiles.read(version, from: source, maximum: 4 * 1024 * 1024)
                try Task.checkCancellation()
                guard self.documentReadGeneration == generation else { return }
                guard !self.vaultLocked else { throw DriveError.vaultLocked }
                guard let content = String(data: data, encoding: .utf8) else {
                    self.performOpenInlinePreview(for: item)
                    return
                }
                self.stage = .document(DriveTextDraft(item: item, value: content, targetFolder: item.parent))
            } catch is CancellationError {
                return
            } catch {
                guard self.documentReadGeneration == generation else { return }
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if !self.vaultLocked {
                    self.recordError(Self.describe(error), in: .workspace)
                }
            }
        }
    }

    func export(to directory: URL) {
        export(ids: selection, to: directory)
    }

    func export(ids: Set<UUID>, to directory: URL) {
        let snapshot = catalog, source = storage, origin = trustOrigin, quarantine = quarantineApplier
        guard !ids.isEmpty else { return }
        let title: String
        if ids.count == 1, let single = ids.first.flatMap({ snapshot.items[$0] }) {
            title = "Exporting \(single.name)"
        } else {
            title = "Saving \(ids.count) items to Finder"
        }
        runTransfer(title) { trackJob in
            let url = try await self.queue.driveOperation(title, accounts: self.accounts,
                                                          kind: .blobDownload, recordDestination: true, onStart: trackJob) { report in
                try await DriveFiles.export(
                    snapshot.projection(of: ids),
                    from: source,
                    to: directory,
                    trustOrigin: origin,
                    applyQuarantine: quarantine,
                    progress: report
                )
            }
            self.notice = "Saved \(url.lastPathComponent) to \(directory.lastPathComponent)"
        }
    }

    func exportVersion(_ version: DriveVersion, of item: DriveItem, to directory: URL) {
        guard !readOnly, item.versions.contains(version), catalog.items[item.id] == item else { return }
        let source = storage, origin = trustOrigin, quarantine = quarantineApplier
        let errorScope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .workspace
        runTransfer("Saving version", scope: errorScope) { trackJob in
            let url = try await self.queue.driveOperation("Save version to Finder", accounts: self.accounts,
                                                          kind: .blobDownload, recordDestination: true, onStart: trackJob) { report in
                var snapshot = DriveCatalog()
                try snapshot.insert(DriveItem(parent: nil, name: item.name, kind: .file, date: version.date, versions: [version]))
                return try await DriveFiles.export(
                    snapshot,
                    from: source,
                    to: directory,
                    trustOrigin: origin,
                    applyQuarantine: quarantine,
                    progress: report
                )
            }
            self.dialog = nil
            self.notice = "Saved \(url.lastPathComponent) to \(directory.lastPathComponent). The current version is unchanged."
        }
    }

    func copy(to destination: AccountStore.Account?) {
        let ids = selection, snapshot = catalog, source = storage, library = library, disk = library.disk
        guard !ids.isEmpty else { return }
        let involved = accounts.union(destination.map { [$0.id] } ?? [])
        let title = destination == nil ? "Copying to this Mac" : "Copying to My Drive"
        runTransfer(title) { trackJob in
            _ = try await self.queue.driveOperation(title, accounts: involved, onStart: trackJob) { report in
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

    func copyItems(
        _ ids: Set<UUID>,
        from sourceSnapshot: DriveCatalog,
        source: any DriveReadable,
        sourceAccounts: Set<String> = [],
        into folder: UUID?,
        starCopied: Bool = false
    ) {
        guard canMutateActiveItems, !ids.isEmpty else { return }
        let destinationSnapshot = catalog
        let target = storage
        let involved = accounts.union(sourceAccounts)
        let pending = (ResultKind.added, interaction)
        let title: String
        if let teamDrive {
            title = "Copying to \(teamDrive.displayTitle)"
        } else if account != nil {
            title = "Copying to My Drive"
        } else {
            title = "Copying to On My Mac"
        }
        runTransfer(title) { trackJob in
            let subset = try sourceSnapshot.projection(of: ids, currentOnly: false)
            var result = try await self.queue.driveOperation(title, accounts: involved, onStart: trackJob) { report in
                try await DriveCopy.transfer(subset, from: source, to: target,
                                             catalog: destinationSnapshot, parent: folder, progress: report)
            }
            if starCopied && !result.selection.isEmpty {
                var starredCatalog = result.catalog
                try starredCatalog.star(result.selection, value: true)
                let saved = try await target.save(starredCatalog, replacing: result.catalog)
                result = DriveChange(saved, result.selection)
            }
            let builtIndex = await Self.buildIndex(for: result.catalog)
            self.expectedUndoRevision = nil
            self.apply(result, index: builtIndex, reveal: pending)
            guard self.hiddenResult == nil else { return }
            self.notice = "Copied \(result.selection.count) \(result.selection.count == 1 ? "item" : "items")"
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

    func requestRevertDraft() {
        guard case .document = stage else { return }
        if stage?.isDirty == true {
            pendingStageTransition = .revertDraft
        } else {
            clearError(for: .studio(saveFailure: false))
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
        performEdit(item)
    }

    @discardableResult
    func requestQuickLook(_ item: DriveItem) -> Bool {
        if isShowingStorageLens {
            return quickLookPopOut(item)
        }
        guard canQuickLook(item), dialog == nil, !hasModalOperation else { return false }
        if stage?.isDirty == true {
            pendingStageTransition = .quickLook(item)
            return true
        }
        if selection != [item.id] {
            selection = [item.id]
        }
        return performQuickLook(item)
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
        guard query.section != .trash, !hasModalOperation else { return }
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
        guard query.section != .trash, dialog == nil, !hasModalOperation else { return }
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
        _ = performQuickLook(item)
    }

    func requestSessionNavigation(_ transition: BrowserSession.NavigationTransition) -> Bool {
        guard stage?.isDirty == true else { return true }
        pendingStageTransition = .sessionNavigation(transition)
        return false
    }

    func cancelPendingStageTransition() {
        pendingStageTransition = nil
        pendingLockDiscardingPendingEdits = false
    }

    func discardAndContinuePendingStageTransition() {
        guard let transition = pendingStageTransition else { return }
        pendingStageTransition = nil
        let discardLockEdits = pendingLockDiscardingPendingEdits
        pendingLockDiscardingPendingEdits = false
        performStageTransition(transition, discardingLockEdits: discardLockEdits)
    }

    func saveAndContinuePendingStageTransition() {
        guard !readOnly,
              case .document(let draft) = stage,
              draft.canSave,
              let transition = pendingStageTransition,
              transition != .revertDraft else { return }
        pendingStageTransition = nil
        let discardLockEdits = pendingLockDiscardingPendingEdits
        pendingLockDiscardingPendingEdits = false
        saveText(draft.text, name: draft.filename, id: draft.item?.id) { [weak self] in
            self?.performStageTransition(transition, discardingLockEdits: discardLockEdits)
        }
    }

    private func performStageTransition(_ transition: PendingStageTransition, discardingLockEdits: Bool = false) {
        switch transition {
        case .close:
            closeStage()
        case .revertDraft:
            if case .document(let draft) = stage {
                draft.revert()
            }
            clearError(for: .studio(saveFailure: false))
        case .edit(let item):
            selection = [item.id]
            performEdit(item)
        case .quickLook(let item):
            selection = [item.id]
            _ = performQuickLook(item)
        case .openInlinePreview(let item):
            performOpenInlinePreview(for: item)
        case .newTextDocument:
            openNewTextDocument()
        case .railSelect(let item):
            applyRailSelect(item)
        case .railOpen(let item):
            applyRailOpen(item)
        case .railSpace(let item):
            selection = [item.id]
            _ = performQuickLook(item)
        case .navigate(let folder, let section, let selecting):
            closeStage()
            if let onConfirmNavigate {
                onConfirmNavigate(folder, section, selecting)
            } else {
                performNavigate(to: folder, section: section, selecting: selecting)
            }
        case .lockVault:
            closeStage()
            Task { _ = await self.performLockVaultLocally(discardingPendingEdits: discardingLockEdits) }
        case .sessionNavigation(let transition):
            closeStage()
            onSessionNavigation?(transition)
        }
    }

    private func applyRailSelect(_ item: DriveItem) {
        selection = [item.id]
        if case .quickPreview = stage {
            performOpenInlinePreview(for: item)
        } else if case .document = stage {
            guard !item.isFolder else { return }
            if item.fileExtension == DriveArchive.fileExtension { return }
            if item.canEditText {
                if stage?.itemID != item.id {
                    performEdit(item)
                }
            } else if canQuickLook(item) {
                performOpenInlinePreview(for: item)
            }
        }
    }

    private func applyRailOpen(_ item: DriveItem) {
        guard query.section != .trash, !hasModalOperation else { return }
        if item.isFolder {
            closeStage()
            if let onOpenFolder {
                onOpenFolder(item)
            } else {
                performNavigate(to: item.id, section: .files, selecting: nil)
            }
        } else {
            selection = [item.id]
            if item.fileExtension == DriveArchive.fileExtension {
                closeStage()
                dialog = .openBackup(item)
            } else if item.canEditText {
                performEdit(item)
            } else {
                performOpenInlinePreview(for: item)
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
        guard canQuickLook(item), selected == item, dialog == nil, !hasModalOperation else { return false }
        if stage?.isDirty == true {
            pendingStageTransition = .quickLook(item)
            return true
        }
        return performQuickLook(item)
    }

    @discardableResult
    private func performQuickLook(_ item: DriveItem) -> Bool {
        if isShowingStorageLens {
            return quickLookPopOut(item)
        }
        guard canQuickLook(item), selected == item, dialog == nil, !hasModalOperation else { return false }
        if preview != nil || pendingPreview != nil || previewState.isLoading || blockedPreviewNotice != nil {
            invalidateQuickLook()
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
        guard canQuickLook(item), dialog == nil, !hasModalOperation else { return false }
        if let version = item.current, version.size > DriveFormat.maximumQuickLookBytes {
            let message = DriveError.previewTooLarge.localizedDescription
            previewState = .failed(message)
            recordError(message, in: .workspace)
            return false
        }
        let origin = trustOrigin
        let quarantine = quarantineApplier
        do {
            try DrivePreviewTrustPolicy.validatePreview(
                fileName: item.name,
                contentType: item.contentType,
                origin: origin
            )
        } catch {
            clearPopOutPreview()
            cancelPreview()
            let message = Self.describe(error)
            previewState = .failed(message)
            recordError(message, in: .workspace)
            return false
        }
        clearPopOutPreview()
        cancelPreview()
        previewGeneration &+= 1
        let generation = previewGeneration
        let request = UUID()
        previewRequestID = request
        previewState = .loading(itemID: item.id, bytesCompleted: 0, totalBytes: item.current?.size)
        clearError(for: .workspace)
        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.previewGeneration == generation {
                    if self.previewRequestID == request {
                        self.previewRequestID = nil
                    }
                    self.previewTask = nil
                    if self.previewState.isLoading {
                        self.previewState = .idle
                    }
                }
            }
            guard self.previewGeneration == generation else { return }
            do {
                let directory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ATD-popout-preview-\(UUID().uuidString)")
                let snapshot = self.catalog, source = self.storage
                let onProgress: DriveProgress = { [weak self] completed, total in
                    Task { @MainActor in
                        guard let self,
                              self.previewGeneration == generation,
                              self.previewRequestID == request else { return }
                        self.previewState = .loading(
                            itemID: item.id,
                            bytesCompleted: completed,
                            totalBytes: total
                        )
                    }
                }
                let read = Task<URL, Error> {
                    try Task.checkCancellation()
                    let subset = try snapshot.projection(of: [item.id])
                    if subset.byteCount > DriveFormat.maximumQuickLookBytes {
                        throw DriveError.previewTooLarge
                    }
                    _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                    try DiskDriveStorage.makePrivateDirectory(directory)
                    let exported = try await DriveFiles.export(
                        subset,
                        from: source,
                        to: directory,
                        trustOrigin: origin,
                        applyQuarantine: quarantine,
                        maximumExpandedBytes: DriveFormat.maximumQuickLookBytes,
                        progress: onProgress
                    )
                    try DrivePreviewTrustPolicy.validatePreview(
                        fileName: item.name,
                        contentType: item.contentType,
                        origin: origin,
                        fileURL: exported
                    )
                    return exported
                }
                self.previewRead = read
                let result = await read.result
                if self.previewGeneration == generation {
                    self.previewRead = nil
                }
                defer {
                    if self.popOutPreviewDirectory != directory { try? FileManager.default.removeItem(at: directory) }
                }
                try Task.checkCancellation()
                guard self.previewGeneration == generation, self.previewRequestID == request else { return }
                guard !self.vaultLocked else { throw DriveError.vaultLocked }
                guard self.isShowingStorageLens, self.dialog == nil else { return }
                let file = try result.get()
                self.popOutPreviewDirectory = directory
                self.popOutPreviewItems = [file]
                self.popOutPreview = file
                self.previewState = .ready(file)
            } catch is CancellationError {
                return
            } catch {
                guard self.previewGeneration == generation else { return }
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if !self.vaultLocked {
                    let message = Self.describe(error)
                    self.previewState = .failed(message)
                    self.recordError(message, in: .workspace)
                }
            }
        }
        return true
    }

    /// Opens or updates the inline Quick-Preview Stage for the given item without toggling it off.
    func openInlinePreview(for item: DriveItem) {
        let allowed = isShowingStorageLens ? !catalogIndex.isTrashed(item) : query.section != .trash
        guard allowed, dialog == nil else { return }
        if stage?.isDirty == true {
            pendingStageTransition = .openInlinePreview(item)
            return
        }
        performOpenInlinePreview(for: item)
    }

    func performOpenInlinePreview(for item: DriveItem) {
        let allowed = isShowingStorageLens ? !catalogIndex.isTrashed(item) : query.section != .trash
        guard allowed, dialog == nil else { return }
        if selection != [item.id] {
            selection = [item.id]
        }
        clearError(for: .quickPreview)
        if item.isFolder || item.fileExtension == DriveArchive.fileExtension {
            invalidateQuickLook()
            stage = .quickPreview(item)
            return
        }
        guard canQuickLook(item), !hasModalOperation else { return }
        _ = startInlinePreview(for: item)
    }

    @discardableResult
    private func startInlinePreview(for item: DriveItem) -> Bool {
        guard canQuickLook(item), !hasModalOperation else { return false }
        clearError(for: .quickPreview)
        if let version = item.current, version.size > DriveFormat.maximumQuickLookBytes {
            cancelPreview()
            if let dir = previewDirectory, !isCachedPreviewDirectory(dir) {
                try? FileManager.default.removeItem(at: dir)
            }
            preview = nil
            previewDirectory = nil
            let message = DriveError.previewTooLarge.localizedDescription
            if stage?.isQuickPreview == true {
                stage = .quickPreview(item)
                previewState = .failed(message)
                recordError(message, in: .quickPreview)
            } else {
                previewState = .failed(message)
                recordError(message, in: .workspace)
            }
            return false
        }
        let origin = trustOrigin
        let quarantine = quarantineApplier
        let isInAppTextPreview: Bool
        if case .text = DriveQuickPreviewKind.classify(item: item),
           DrivePreviewTrustPolicy.isSafeInAppTextPreviewFileName(item.name, contentType: item.contentType) {
            isInAppTextPreview = true
        } else {
            isInAppTextPreview = false
        }
        if origin.enforcesPassivePreviewAllowlist,
           !isInAppTextPreview,
           !DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType) {
            cancelPreview()
            clearPreview()
            stage = .quickPreview(item)
            clearError(for: .quickPreview)
            blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                for: item.name,
                contentType: item.contentType,
                origin: origin
            )
            return false
        }

        blockedPreviewNotice = nil
        stage = .quickPreview(item)
        previewGeneration &+= 1
        let generation = previewGeneration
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
            defer {
                if self.previewGeneration == generation {
                    if self.previewRequestID == request {
                        self.pendingPreview = nil
                        self.previewRequestID = nil
                    }
                    self.previewTask = nil
                }
            }
            guard self.previewGeneration == generation, self.previewRequestID == request else { return }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATD-preview-\(UUID().uuidString)")
            let onProgress: DriveProgress = { [weak self] completed, total in
                Task { @MainActor in
                    guard let self,
                          self.previewGeneration == generation,
                          self.previewRequestID == request,
                          self.selected?.id == item.id else { return }
                    self.previewState = .loading(
                        itemID: item.id,
                        bytesCompleted: completed,
                        totalBytes: total
                    )
                }
            }
            let read = Task<URL, Error> {
                try Task.checkCancellation()
                let subset = try snapshot.projection(of: [item.id])
                if subset.byteCount > DriveFormat.maximumQuickLookBytes {
                    throw DriveError.previewTooLarge
                }
                _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                try DiskDriveStorage.makePrivateDirectory(directory)
                let exported = try await DriveFiles.export(
                    subset,
                    from: source,
                    to: directory,
                    trustOrigin: origin,
                    applyQuarantine: quarantine,
                    maximumExpandedBytes: DriveFormat.maximumQuickLookBytes,
                    progress: onProgress
                )
                if isInAppTextPreview {
                    try DrivePreviewTrustPolicy.validateInAppTextPreview(
                        fileName: item.name,
                        contentType: item.contentType,
                        origin: origin,
                        fileURL: exported
                    )
                } else {
                    try DrivePreviewTrustPolicy.validatePreview(
                        fileName: item.name,
                        contentType: item.contentType,
                        origin: origin,
                        fileURL: exported
                    )
                }
                return exported
            }
            self.previewRead = read
            let result = await read.result
            if self.previewGeneration == generation {
                self.previewRead = nil
            }
            // Until published, the temporary directory belongs only to this read.
            defer {
                if self.previewDirectory != directory && !self.isCachedPreviewDirectory(directory) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            // Even A -> B -> A must discard the first A, including its errors.
            guard self.previewGeneration == generation,
                  self.previewRequestID == request,
                  !Task.isCancelled,
                  !self.vaultLocked else { return }
            guard self.selected == item,
                  self.dialog == nil,
                  self.stage == .quickPreview(item) else {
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
                self.blockedPreviewNotice = nil
                self.previewDirectory = directory
                self.preview = file
                self.previewState = .ready(file)
                self.popOutPreviewItems = self.orderedPopOutPreviewItems(including: file)
            case .failure(let error):
                if error as? DriveError == .vaultLocked, self.isCloudVault {
                    self.handleVaultLocked()
                } else if error is CancellationError || self.vaultLocked {
                    self.previewState = .idle
                } else if case DriveError.previewFormatNotAllowed = error {
                    self.blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                        for: item.name,
                        contentType: item.contentType,
                        origin: origin
                    )
                    self.previewState = .idle
                    self.clearError(for: .quickPreview)
                } else {
                    let message = Self.describe(error)
                    self.previewState = .failed(message)
                    self.recordError(message, in: .quickPreview)
                }
            }
        }
        return true
    }

    func orderedPopOutPreviewItems(including currentURL: URL? = nil) -> [URL] {
        var urls: [URL] = []
        var seen = Set<URL>()
        let enforceQuickLookAllowlist = trustOrigin.enforcesPassivePreviewAllowlist
        for item in visible where canQuickLook(item) {
            if enforceQuickLookAllowlist,
               !DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType) {
                continue
            }
            guard let versionID = item.current?.id,
                  let cached = cachedPreviews[item.id],
                  cached.versionID == versionID,
                  FileManager.default.fileExists(atPath: cached.file.path) else { continue }
            if seen.insert(cached.file).inserted {
                urls.append(cached.file)
            }
        }
        if let currentURL {
            let allowCurrent: Bool
            if enforceQuickLookAllowlist {
                if case .quickPreview(let stageItem) = stage {
                    allowCurrent = DrivePreviewTrustPolicy.isSafePreviewFileName(
                        stageItem.name,
                        contentType: stageItem.contentType
                    )
                } else {
                    allowCurrent = DrivePreviewTrustPolicy.isSafePreviewFileName(currentURL.lastPathComponent)
                }
            } else {
                allowCurrent = true
            }
            if allowCurrent, seen.insert(currentURL).inserted {
                urls.append(currentURL)
            }
        }
        return urls
    }

    /// Populates `popOutPreviewItems` with ordered ready local and cached preview URLs
    /// from `visible` and presents system Quick Look on the active preview.
    func preparePopOutPreview() async {
        guard let currentURL = preview else { return }
        let origin = trustOrigin
        if origin.enforcesPassivePreviewAllowlist {
            let currentName: String
            let currentContentType: UTType?
            if case .quickPreview(let stageItem) = stage {
                currentName = stageItem.name
                currentContentType = stageItem.contentType
            } else {
                currentName = currentURL.lastPathComponent
                currentContentType = nil
            }
            do {
                try DrivePreviewTrustPolicy.validatePreview(
                    fileName: currentName,
                    contentType: currentContentType,
                    origin: origin,
                    fileURL: currentURL
                )
            } catch {
                recordError(Self.describe(error), in: .quickPreview)
                return
            }
        }
        if hasLocalContent {
            let snapshot = catalog
            let source = storage
            let quarantine = quarantineApplier
            let candidates = visible.filter { item in
                guard canQuickLook(item),
                      let version = item.current,
                      version.size <= Self.maxLocalPopOutItemBytes else { return false }
                if origin.enforcesPassivePreviewAllowlist,
                   !DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType) {
                    return false
                }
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
                        trustOrigin: origin,
                        applyQuarantine: quarantine,
                        maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
                    )
                    try DrivePreviewTrustPolicy.validatePreview(
                        fileName: item.name,
                        contentType: item.contentType,
                        origin: origin,
                        fileURL: file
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
        pendingLockDiscardingPendingEdits = false
        stage = nil
        clearError(for: .studio(saveFailure: false))
        clearError(for: .quickPreview)
        clearPreview()
    }

    private func invalidateQuickLook() {
        if isShowingStorageLens {
            if isPreparingPreview {
                cancelPreview()
            }
            clearPopOutPreview()
            return
        }
        previewGeneration &+= 1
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
        blockedPreviewNotice = nil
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

    func quickLookVersion(
        _ version: DriveVersion,
        named name: String,
        from readable: any DriveReadable,
        trustOrigin overrideOrigin: DriveTrustOrigin? = nil
    ) {
        guard !hasModalOperation,
              (name as NSString).pathExtension.lowercased() != DriveArchive.fileExtension else { return }
        let errorScope: DriveErrorScope = (dialog != nil || comparison != nil) ? .sheet : .quickPreview
        if version.size > DriveFormat.maximumQuickLookBytes {
            let message = DriveError.previewTooLarge.localizedDescription
            previewState = .failed(message)
            recordError(message, in: errorScope)
            return
        }
        let origin = overrideOrigin ?? self.trustOrigin
        let quarantine = quarantineApplier
        do {
            try DrivePreviewTrustPolicy.validatePreview(
                fileName: name,
                origin: origin
            )
        } catch {
            cancelPreview()
            if let previousDirectory = previewDirectory, !isCachedPreviewDirectory(previousDirectory) {
                try? FileManager.default.removeItem(at: previousDirectory)
            }
            preview = nil
            previewDirectory = nil
            popOutPreview = nil
            let message = Self.describe(error)
            previewState = .failed(message)
            recordError(message, in: errorScope)
            return
        }
        cancelPreview()
        if let previousDirectory = previewDirectory, !isCachedPreviewDirectory(previousDirectory) {
            try? FileManager.default.removeItem(at: previousDirectory)
        }
        preview = nil
        previewDirectory = nil
        popOutPreview = nil
        clearError(for: errorScope)

        previewGeneration &+= 1
        let generation = previewGeneration
        let request = UUID()
        previewRequestID = request
        previewState = .loading(itemID: nil, bytesCompleted: 0, totalBytes: version.size)

        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.previewGeneration == generation {
                    if self.previewRequestID == request {
                        self.previewRequestID = nil
                    }
                    self.previewTask = nil
                }
            }
            guard self.previewGeneration == generation, self.previewRequestID == request else { return }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATD-preview-\(UUID().uuidString)")
            let onProgress: DriveProgress = { [weak self] completed, total in
                Task { @MainActor in
                    guard let self,
                          self.previewGeneration == generation,
                          self.previewRequestID == request else { return }
                    self.previewState = .loading(
                        itemID: nil,
                        bytesCompleted: completed,
                        totalBytes: total
                    )
                }
            }
            let read = Task<URL, Error> {
                try Task.checkCancellation()
                var snapshot = DriveCatalog()
                try snapshot.insert(DriveItem(parent: nil, name: name, kind: .file, date: version.date, versions: [version]))
                if snapshot.byteCount > DriveFormat.maximumQuickLookBytes {
                    throw DriveError.previewTooLarge
                }
                _ = try snapshot.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                try DiskDriveStorage.makePrivateDirectory(directory)
                let exported = try await DriveFiles.export(
                    snapshot,
                    from: readable,
                    to: directory,
                    trustOrigin: origin,
                    applyQuarantine: quarantine,
                    maximumExpandedBytes: DriveFormat.maximumQuickLookBytes,
                    progress: onProgress
                )
                try DrivePreviewTrustPolicy.validatePreview(
                    fileName: name,
                    origin: origin,
                    fileURL: exported
                )
                return exported
            }
            self.previewRead = read
            let result = await read.result
            if self.previewGeneration == generation {
                self.previewRead = nil
            }
            defer {
                if self.previewDirectory != directory && !self.isCachedPreviewDirectory(directory) {
                    try? FileManager.default.removeItem(at: directory)
                }
            }
            guard self.previewGeneration == generation,
                  self.previewRequestID == request,
                  !Task.isCancelled,
                  !self.vaultLocked else { return }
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
                    self.recordError(message, in: errorScope)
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
        previewGeneration &+= 1
        pendingPreview = nil
        previewRequestID = nil
        previewRead?.cancel()
        previewRead = nil
        previewTask?.cancel()
        previewTask = nil
        preview = nil
        blockedPreviewNotice = nil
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
