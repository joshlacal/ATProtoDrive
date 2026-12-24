import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

enum DriveSection: String, CaseIterable, Identifiable {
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

enum DriveSort: String, CaseIterable, Identifiable {
    case name = "Name", date = "Date modified", size = "Size", kind = "Kind"
    var id: Self { self }
}

enum DriveFilter: String, CaseIterable, Identifiable {
    case all = "All types", folders = "Folders", images = "Images", documents = "Documents", media = "Audio & video", archives = "Archives"
    var id: Self { self }

    func matches(_ item: DriveItem) -> Bool {
        switch self {
        case .all: return true
        case .folders: return item.isFolder
        case .images: return item.contentType.conforms(to: .image)
        case .documents: return item.contentType.conforms(to: .text) || item.contentType.conforms(to: .pdf)
            || ["docx", "xlsx", "pptx", "pages", "numbers", "key", "odt"].contains(item.fileExtension)
        case .media: return item.contentType.conforms(to: .audiovisualContent)
        case .archives: return item.contentType.conforms(to: .archive) || item.fileExtension == DriveArchive.fileExtension
        }
    }
}

struct DriveOrder: SortComparator {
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
}

struct DriveQuery: Equatable {
    var folder: UUID?
    var section: DriveSection = .files
    var search = ""
    var filter: DriveFilter = .all
    var sort: DriveSort = .name
    var ascending = true

    var term: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var sortOrder: [DriveOrder] {
        get { [DriveOrder(field: sort, order: ascending ? .forward : .reverse)] }
        set {
            guard let first = newValue.first else { return }
            sort = first.field
            ascending = first.order == .forward
        }
    }

    func results(in catalog: DriveCatalog) -> [DriveItem] {
        let text = term
        let items = catalog.items.values.filter { item in
            switch section {
            case .trash:
                guard item.trashedAt != nil, !catalog.ancestors(of: item).contains(where: { $0.trashedAt != nil }) else { return false }
            case .files, .recent, .starred:
                if section == .files && text.isEmpty && item.parent != folder { return false }
                if section == .starred && !item.starred { return false }
                if section == .recent && item.isFolder { return false }
                guard !catalog.isTrashed(item) else { return false }
            }
            return (text.isEmpty || item.name.localizedStandardContains(text)) && filter.matches(item)
        }
        let comparator = DriveOrder(field: sort, order: ascending ? .forward : .reverse)
        return items.sorted { a, b in
            if section == .files && a.isFolder != b.isFolder { return a.isFolder }
            let order = comparator.compare(a, b)
            if order != .orderedSame { return order == .orderedAscending }
            let names = a.name.localizedStandardCompare(b.name)
            return names == .orderedSame ? a.id.uuidString < b.id.uuidString : names == .orderedAscending
        }
    }
}

enum DriveDialog: Identifiable {
    case newFolder, rename(DriveItem), move, document(DriveItem?, String), versions(DriveItem)
    case usage(DriveUsage)
    case share, backup, backupSelection(DriveCatalog), recover, openBackup(DriveItem), offline, finderSync, encryption
    case finderUpdate(DriveFinderUpdate), repair
    var id: String {
        switch self {
        case .newFolder: "newFolder"
        case .rename: "rename"
        case .move: "move"
        case .document: "document"
        case .versions: "versions"
        case .usage: "usage"
        case .share: "share"
        case .offline: "offline"
        case .finderSync: "finderSync"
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

@MainActor @Observable
final class DriveBrowser {
    let windowID = UUID()
    let thumbnails = DriveThumbnails()
    private let source: any DriveStorage
    private let replica: DriveReplica?
    private(set) var offlineStatus: DriveReplica.Status?
    private(set) var offlineConflict = false
    @ObservationIgnored private var syncAfterWrite = false
    var storage: any DriveStorage {
        if let replica, offlineStatus != nil { return replica }
        return source
    }
    let library: DriveLibrary
    let account: AccountStore.Account?
    let queue: TransferQueue
    let readOnly: Bool
    var cloud: (any DriveCloudStorage)? { source as? any DriveCloudStorage }
    /// A drive in the format before storage v3, which can still be encrypted in place.
    var spaceStorage: SpaceDriveStorage? { source as? SpaceDriveStorage }
    private var newerItems = 0
    /// The server has an older copy than this Mac has seen.
    private(set) var rolledBack = false
    private(set) var repairPlan: DriveRepair?
    private var dropped: [String] = []
    var onLocalChange: (@MainActor (_ accountID: String?) -> Void)?
    var onVaultUnlocked: (@MainActor (_ accountID: String?) -> Void)?
    private(set) var visible: [DriveItem] = []
    private(set) var catalog = DriveCatalog() {
        didSet { refreshVisible() }
    }
    var query = DriveQuery() {
        didSet { if oldValue != query { refreshVisible() } }
    }
    var selection = Set<UUID>()
    var loaded = false
    var setupRequired = false
    var vaultLocked = false
    var isEncrypted = false
    var busy: String?
    var problem: String?
    var notice: String?
    var dialog: DriveDialog?
    var deletion: DriveDeletion?
    var preview: URL?
    var previewDirectory: URL?
    var job: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var loadingID = UUID()
    @ObservationIgnored private var resume: Task<Void, Never>?
    @ObservationIgnored private var lastToken = 0
    @ObservationIgnored private var pendingReload = false
    @ObservationIgnored private var pendingSelection: UUID?

    private func refreshVisible() {
        visible = query.results(in: catalog)
        if !selection.isEmpty { selection.formIntersection(Set(visible.map(\.id))) }
    }

    /// Keep the revision and selection that a dialog was opened against. A
    /// concurrent edit must fail the storage comparison, never replace a draft.
    func refreshIfNeeded() async {
        guard pendingReload || (!readOnly && lastToken != library.token(account?.id)) else { return }
        await load(synchronize: false)
    }

    var accounts: Set<String> { account.map { [$0.id] } ?? [] }
    var selected: DriveItem? { selection.count == 1 ? selection.first.flatMap { catalog.items[$0] } : nil }
    var canAdd: Bool { !readOnly && query.section == .files && query.term.isEmpty && loaded && busy == nil }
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

    init(storage: any DriveStorage, library: DriveLibrary, account: AccountStore.Account? = nil,
         queue: TransferQueue, readOnly: Bool = false) {
        self.source = storage
        self.replica = readOnly ? nil : account.map { library.replica(for: $0.id) }
        self.library = library
        self.account = account
        self.queue = queue
        self.readOnly = readOnly
    }

    func navigate(to folder: UUID?, section: DriveSection, selecting id: UUID? = nil) {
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
        guard busy == nil, dialog == nil else { pendingReload = true; return }
        pendingReload = false
        let generation = library.token(account?.id)
        let token = UUID()
        loadingID = token
        problem = nil
        do {
            let snapshot = try await replica?.snapshot()
            let latest: DriveCatalog
            if let snapshot {
                latest = snapshot.catalog
                if let cloud, !readOnly { isEncrypted = (try? await cloud.isEncrypted()) ?? isEncrypted }
            } else {
                latest = try await source.load()
                if let cloud, !readOnly { isEncrypted = (try? await cloud.isEncrypted()) ?? false }
                await countNewerItems()
            }
            guard loadingID == token, !Task.isCancelled else { return }
            guard dialog == nil else { pendingReload = true; return }
            lastToken = generation
            offlineStatus = snapshot?.status
            dropped = snapshot?.dropped ?? []
            if offlineStatus?.pending != true { offlineConflict = false }
            catalog = latest
            if let id = query.folder, (try? catalog.folder(id)) == nil { query.folder = nil }
            loaded = true
            vaultLocked = false
            if snapshot == nil { (rolledBack, repairPlan) = (false, nil) }
            selectDestination()
            setupRequired = false
            if snapshot != nil && synchronize && !offlineConflict { sync() }
        } catch {
            guard loadingID == token, !Task.isCancelled else { return }
            guard dialog == nil else { pendingReload = true; return }
            if error as? DriveError == .vaultLocked, account != nil, !readOnly {
                vaultLocked = true
                isEncrypted = true
                setupRequired = false
                problem = nil
            } else if error as? DriveError == .notConfigured, source is DriveV3Storage, account != nil, !readOnly {
                setupRequired = true
                vaultLocked = false
            } else if error as? DriveError == .rolledBack, canRepair {
                rolledBack = true
            } else {
                problem = Self.describe(error)
            }
            if account != nil {
                catalog = DriveCatalog()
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

    func planRepair() {
        guard canRepair, rolledBack, let drive = source as? DriveV3Storage else { return }
        let replica = replica
        run("Checking the server’s copy") {
            do { self.repairPlan = try await drive.planRepair(from: replica) } catch DriveError.conflict {
                // Another Mac has repaired it.
                self.finishRepair()
            }
        }
    }

    func repair() {
        guard canRepair, let plan = repairPlan, let drive = source as? DriveV3Storage else { return }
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

    func unlockVault(recoveryCode: String) {
        guard let cloud, !readOnly else { return }
        run("Unlocking My Drive") {
            try await cloud.unlock(with: recoveryCode)
            self.vaultLocked = false
            self.isEncrypted = true
            self.onVaultUnlocked?(self.account?.id)
        }
    }

    func upgradeToEncrypted(recoveryCode: String) {
        guard let space = spaceStorage, let owner = account?.id, !readOnly, loaded else { return }
        run("Encrypting My Drive") {
            let updated = try await self.queue.driveOperation("Encrypting My Drive", accounts: [owner], onStart: { self.job = $0 }) { report in
                try await space.upgradeToEncrypted(recoveryCode: recoveryCode, progress: report)
            }
            self.isEncrypted = true
            self.vaultLocked = false
            self.catalog = updated
            self.library.changed(owner)
            self.lastToken = self.library.token(owner)
            self.onVaultUnlocked?(owner)
            self.notice = "My Drive is now end-to-end encrypted with Labyrinth."
            self.dialog = nil
        }
    }

    func lockVaultLocally() async {
        guard let cloud, !readOnly else { return }
        do {
            try await cloud.lockLocally()
            dialog = nil
            loaded = false
            vaultLocked = true
            catalog = DriveCatalog()
            selection = []
            notice = nil
        } catch {
            problem = Self.describe(error)
        }
    }

    func storedRecoveryCode() async -> String? {
        await cloud?.storedRecoveryCode()
    }

    func run(_ label: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard busy == nil else { return }
        loadingID = UUID()
        busy = label
        problem = nil
        notice = nil
        task = Task {
            do {
                try await operation()
            } catch is CancellationError {
                notice = "Cancelled"
                await showWhatWasSaved()
            } catch {
                if error as? DriveError == .rolledBack, canRepair { rolledBack = true } else { problem = Self.describe(error) }
                await showWhatWasSaved()
            }
            job = nil
            task = nil
            busy = nil
            if !loaded && !setupRequired && !rolledBack && problem == nil { await load() }
            else if syncAfterWrite {
                syncAfterWrite = false
                if !offlineConflict && !Task.isCancelled { sync() }
            } else if pendingReload && dialog == nil { await load(synchronize: false) }
        }
    }

    /// A storage v3 drive saves in steps, so work that failed or was cancelled may be partly done.
    private func showWhatWasSaved() async {
        guard loaded, !readOnly, offlineStatus == nil, let drive = source as? DriveV3Storage,
              let saved = await drive.lastSeen(), saved.revision != catalog.revision else { return }
        // An open draft keeps the revision it was started from.
        guard dialog == nil else { pendingReload = true; return }
        catalog = saved
        library.changed(account?.id)
        lastToken = library.token(account?.id)
        onLocalChange?(account?.id)
    }

    func cancel() {
        task?.cancel()
        if let job { queue.cancel(jobID: job) }
    }

    static func describe(_ error: any Error) -> String {
        if let error = error as? DriveImportError { return "\(error.progress) \(describe(error.reason))" }
        if let error = error as? DriveError { return error.localizedDescription }
        if let error = error as? CocoaError { return error.localizedDescription }
        if let error = error as? URLError { return error.localizedDescription }
        if let error = error as? BackupError { return error.localizedDescription }
        if let error = error as? SpaceAdminError { return error.localizedDescription }
        return DriveError.unsupportedServer.localizedDescription
    }

    func apply(_ change: DriveChange) {
        catalog = change.catalog
        selection = change.selection.intersection(Set(visible.map(\.id)))
        library.changed(account?.id)
        lastToken = library.token(account?.id)
        pendingReload = false
        if let status = offlineStatus {
            offlineStatus = .init(lastSync: status.lastSync, pending: true)
            syncAfterWrite = true
        }
        onLocalChange?(account?.id)
    }

    func showUsage() {
        guard loaded, dialog == nil else { return }
        // Prepare the report outside the main actor and present its final
        // dimensions once. Replacing a spinner while AppKit sizes a sheet
        // can trigger recursive layout on large libraries.
        let snapshot = catalog
        run("Calculating file sizes") {
            let usage = try await DriveUsage.measure(snapshot)
            try Task.checkCancellation()
            guard self.dialog == nil else { return }
            self.dialog = .usage(usage)
        }
    }

    func verifyOfflineFiles() {
        guard let replica, let owner = account?.id, offlineStatus != nil, busy == nil else { return }
        let remote = source
        dialog = nil
        run("Checking offline files") {
            let count = try await self.queue.driveOperation("Checking offline files", accounts: [owner], onStart: { self.job = $0 }) { report in
                try await replica.verifyOfflineFiles(with: remote, owner: owner, progress: report)
            }
            self.notice = count == 0 ? "All offline files verified." : "Verified all offline files and replaced \(count) damaged or missing parts."
        }
    }

    func sync(enable: Bool = false, preserve: Bool = false) {
        guard let replica, let owner = account?.id, loaded, busy == nil else { return }
        guard enable || offlineStatus != nil else { return }
        let remote = source, local = library.disk
        let title = enable ? "Downloading My Drive" : preserve ? "Preserving offline edits" : "Syncing My Drive"
        dialog = nil
        run(title) {
            defer { if preserve { self.library.changed() } }
            do {
                let result = try await self.queue.driveOperation(title, accounts: [owner], onStart: { self.job = $0 }) { report in
                    if preserve {
                        return try await replica.preserveAndRefresh(with: remote, owner: owner, library: local, progress: report)
                    }
                    return try await replica.sync(with: remote, owner: owner, enable: enable, progress: report)
                }
                let changed = self.catalog.revision != result.catalog.revision || self.offlineStatus != result.status
                self.catalog = result.catalog
                self.offlineStatus = result.status
                self.dropped = result.dropped
                (self.rolledBack, self.repairPlan) = (false, nil)
                await self.countNewerItems()
                self.offlineConflict = false
                if let id = self.query.folder, (try? self.catalog.folder(id)) == nil { self.query.folder = nil }
                if changed {
                    self.library.changed(owner)
                    self.lastToken = self.library.token(owner)
                    self.onLocalChange?(owner)
                }
                if preserve { self.notice = "An offline copy was saved in On My Mac. My Drive now shows the server’s files." }
                if enable { self.notice = "You can now edit My Drive on this Mac without a connection." }
            } catch DriveError.offlineConflict {
                await self.showOfflineCopy()
                self.offlineConflict = true
                throw DriveError.offlineConflict
            } catch DriveError.rolledBack where self.canRepair {
                self.rolledBack = true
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
        (catalog, offlineStatus, dropped) = (snapshot.catalog, snapshot.status, snapshot.dropped)
        if let id = query.folder, (try? catalog.folder(id)) == nil { query.folder = nil }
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

    func stopKeepingOffline() {
        guard let replica, let owner = account?.id, offlineStatus?.pending == false, busy == nil else { return }
        dialog = nil
        run("Removing offline copy") {
            try await replica.moveToTrash()
            self.offlineStatus = nil
            self.offlineConflict = false
            self.library.changed(owner)
            self.pendingReload = true
            self.notice = "The offline copy is in Finder Trash. My Drive remains on your server."
        }
    }

    func update(_ label: String, change: @escaping @Sendable (inout DriveCatalog) throws -> Set<UUID>) {
        guard !readOnly, loaded else { return }
        let before = catalog, target = storage
        run(label) {
            var draft = before
            let selected = try change(&draft)
            let after = try await target.save(draft, replacing: before)
            self.apply(DriveChange(after, selected))
            self.dialog = nil
        }
    }

    func toggleStars() {
        let ids = selection, value = !selectedAreStarred
        update("Updating stars") { catalog in
            try catalog.star(ids, value: value)
            return ids
        }
    }

    func trashOrRestore() {
        let ids = selection, restore = query.section == .trash
        update(restore ? "Restoring" : "Moving to Trash") { catalog in
            if restore { try catalog.restore(ids) } else { try catalog.trash(ids) }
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

    func duplicate() {
        let ids = selection, parent = query.folder
        update("Duplicating") { catalog in
            let subset = try catalog.projection(of: ids, currentOnly: false)
            return try catalog.append(subset, into: parent)
        }
    }

    func importFiles(_ urls: [URL], replacing id: UUID? = nil, into destination: UUID? = nil) {
        guard canAdd || (id != nil && !readOnly && loaded) else { return }
        let folder = destination ?? query.folder, snapshot = catalog, target = storage
        let label = id != nil ? "Uploading new version" : (account == nil ? "Importing files" : "Uploading files")
        run(label) {
            let result = try await self.queue.driveOperation(label, accounts: self.accounts, onStart: { self.job = $0 }) { report in
                try await DriveFiles.importItems(urls, into: folder, catalog: snapshot, storage: target, replacing: id, progress: report)
            }
            self.apply(result)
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
            guard self.query.folder == folder, self.query.section == .files, self.dialog == nil else { throw CancellationError() }
            self.dialog = .finderUpdate(plan)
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
                self.apply(result)
                self.dialog = nil
                self.notice = "Applied \(selected.count) \(selected.count == 1 ? "change" : "changes") from Finder"
            } catch DriveError.conflict {
                self.pendingReload = true
                throw DriveError.conflict
            }
        }
    }

    func saveTextCopy(_ text: String, name: String) {
        guard !readOnly else { return }
        let folder = query.folder, target = storage
        run("Saving a separate copy") {
            let latest = try await target.load()
            let parent = (try? latest.folder(folder))?.id
            let change = try await DriveFiles.text(text, named: name, parent: parent, catalog: latest, storage: target)
            self.apply(change)
            self.notice = "Saved as a separate document"
            self.dialog = nil
        }
    }

    func saveText(_ text: String, name: String, id: UUID?) {
        guard !readOnly else { return }
        let folder = query.folder, snapshot = catalog, target = storage
        run("Saving document") {
            let change = try await DriveFiles.text(text, named: name, parent: folder, catalog: snapshot, storage: target, replacing: id)
            self.apply(change)
            self.dialog = nil
        }
    }

    func edit(_ item: DriveItem) {
        guard let version = item.current else { return }
        run("Reading document") {
            let data = try await DriveFiles.read(version, from: self.storage, maximum: 4 * 1024 * 1024)
            guard let content = String(data: data, encoding: .utf8) else { throw DriveError.unsupportedFile }
            self.dialog = .document(item, content)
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

    func quickLook(_ item: DriveItem) {
        guard !item.isFolder else { return }
        let snapshot = catalog, source = storage
        run("Preparing preview") {
            self.clearPreview()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-preview-\(UUID().uuidString)")
            try DiskDriveStorage.makePrivateDirectory(directory)
            self.previewDirectory = directory
            do {
                let file = try await DriveFiles.export(snapshot.projection(of: [item.id]), from: source, to: directory)
                try Task.checkCancellation()
                self.preview = file
            } catch {
                self.clearPreview()
                throw error
            }
        }
    }

    func clearPreview() {
        preview = nil
        if let previewDirectory { try? FileManager.default.removeItem(at: previewDirectory) }
        previewDirectory = nil
    }
}
