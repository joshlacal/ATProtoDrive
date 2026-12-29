import AVFoundation
import CoreGraphics
import Darwin
import FileProvider
import Foundation
import ImageIO
import PDFKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

private struct ProgressBox: @unchecked Sendable {
    let value: Progress
}

/// Pure-Swift replicated File Provider engine backed by either the local
/// `DiskDriveStorage` library or a cloud account's `DriveReplica` and drive.
/// Unit-testable directly without launching an app extension process.
actor DriveFileProviderEngine {
    static let maxConcurrentBlockDownloads = 6
    static let maxConcurrentThumbnails = 3
    enum Backend: Sendable {
        case local(disk: DiskDriveStorage)
        case cloud(
            accountDID: String,
            replica: DriveReplica,
            remoteProvider: @Sendable () async throws -> any DriveStorage,
            remoteLockURL: URL
        )
    }

    struct ItemTemplate: Sendable {
        let clientID: String
        let parentItemIdentifier: NSFileProviderItemIdentifier
        let filename: String
        let contentType: UTType?
        let creationDate: Date?
        let contentModificationDate: Date?
        let symlinkTargetPath: String?

        var isFolder: Bool {
            guard let contentType else { return false }
            if contentType.conforms(to: .symbolicLink) || contentType.conforms(to: .aliasFile) {
                return false
            }
            return contentType == .folder || contentType.conforms(to: .directory)
        }

        init(_ item: NSFileProviderItem) {
            self.clientID = item.itemIdentifier.rawValue
            self.parentItemIdentifier = item.parentItemIdentifier
            self.filename = item.filename
            self.contentType = item.contentType
            self.creationDate = (item.creationDate ?? nil)
            self.contentModificationDate = (item.contentModificationDate ?? nil)
            self.symlinkTargetPath = (item.symlinkTargetPath ?? nil)
        }
    }

    struct EnumerationPage: @unchecked Sendable {
        let items: [NSFileProviderItem]
        let nextOffset: Int?
        let syncAnchor: DriveSyncAnchor
    }

    struct ChangeSet: @unchecked Sendable {
        let updated: [NSFileProviderItem]
        let deleted: [NSFileProviderItemIdentifier]
        let nextAnchor: DriveSyncAnchor
    }

    struct FetchedFile: Sendable {
        let url: URL
        let item: DriveFileProviderItem
    }

    struct ItemBox: @unchecked Sendable {
        let value: NSFileProviderItem
    }

    let domainID: String
    let displayName: String
    let backend: Backend
    let stateStore: DriveDomainStateStore
    let configStore: DriveSharedConfigStore
    let vaultStore: any DriveVaultKeyStore
    let onNotifyChange: @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void

    private var lastRemoteCheckAt: Date?
    private let minRemoteCheckInterval: TimeInterval = 15
    private var cachedRemoteStorage: (any DriveStorage)?
    private var remoteStorageGeneration: UInt64 = 0
    private var remoteStorageLoadTask: Task<any DriveStorage, Error>?
    private var backgroundSyncTask: Task<Void, Never>?
    private var backgroundSyncNeedsAnotherPass = false
    private var backgroundSyncForcePending = false
    private let thumbnailCache = NSCache<NSString, NSData>()
    private static let rasterThumbnailTypes: Set<String> = {
        var types: Set<String> = [
            UTType.png.identifier,
            UTType.jpeg.identifier,
            UTType.heic.identifier,
            UTType.heif.identifier,
            UTType.webP.identifier,
            UTType.gif.identifier,
            UTType.tiff.identifier,
            UTType.bmp.identifier,
        ]
        if let avif = UTType(filenameExtension: "avif")?.identifier {
            types.insert(avif)
        }
        return types
    }()
    private static let videoThumbnailTypes: Set<String> = {
        var types: Set<String> = [
            UTType.mpeg4Movie.identifier,
            UTType.quickTimeMovie.identifier,
            UTType.movie.identifier,
            UTType.mpeg.identifier,
            UTType.mpeg2Video.identifier,
        ]
        if let m4v = UTType(filenameExtension: "m4v")?.identifier {
            types.insert(m4v)
        }
        return types
    }()
    private static let officeThumbnailExtensions: Set<String> = [
        "doc", "docx", "key", "numbers", "pages", "ppt", "pptx", "xls", "xlsx"
    ]
    private static let officeThumbnailTypes: Set<String> = Set(
        officeThumbnailExtensions.compactMap { UTType(filenameExtension: $0)?.identifier }
    )
    static let supportedThumbnailTypes: Set<String> = rasterThumbnailTypes
        .union([UTType.pdf.identifier])
        .union(videoThumbnailTypes)
        .union(officeThumbnailTypes)
    private static let maxThumbnailInputBytes = 16 * 1024 * 1024

    init(
        domainID: String,
        displayName: String,
        backend: Backend,
        stateStore: DriveDomainStateStore,
        configStore: DriveSharedConfigStore,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        onNotifyChange: @escaping @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void = { _, _ in }
    ) {
        self.domainID = domainID
        self.displayName = displayName
        self.backend = backend
        self.stateStore = stateStore
        self.configStore = configStore
        self.vaultStore = vaultStore
        self.onNotifyChange = onNotifyChange
        thumbnailCache.countLimit = 160
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024
    }

    var accountDID: String? {
        if case .cloud(let did, _, _, _) = backend { return did }
        return nil
    }

    // MARK: - Initialization & Storage Access

    private func vaultSpaceURI(for accountDID: String) -> String? {
        if case .cloud(_, let replica, _, _) = backend,
           replica.ownerKey.hasPrefix("team|") {
            return String(replica.ownerKey.dropFirst("team|".count))
        }
        return try? SpaceDriveStorage.personalSpaceURI(forAccountDID: accountDID)
    }

    private func requireVaultUnlocked(for accountDID: String) async throws {
        guard let spaceURI = vaultSpaceURI(for: accountDID) else {
            return
        }
        do {
            try vaultStore.requireNotLocked(for: spaceURI)
        } catch {
            SpaceVaultLockRegistry.shared.lockSpace(spaceURI)
            await invalidateRemoteStorage()
            throw error
        }
    }

    private func resolveRemoteStorage() async throws -> (storage: any DriveStorage, generation: UInt64) {
        guard case .cloud(_, _, let remoteProvider, let remoteLockURL) = backend else {
            throw DriveError.offline
        }
        if let cached = cachedRemoteStorage {
            return (cached, remoteStorageGeneration)
        }
        if let task = remoteStorageLoadTask {
            let storage = try await task.value
            return (storage, remoteStorageGeneration)
        }
        let startGeneration = remoteStorageGeneration
        let task = Task<any DriveStorage, Error> {
            try await DriveCrossProcessLock.withAuthLock(at: remoteLockURL, timeout: .seconds(15)) {
                try await remoteProvider()
            }
        }
        remoteStorageLoadTask = task
        do {
            let storage = try await task.value
            if remoteStorageLoadTask == task {
                remoteStorageLoadTask = nil
            }
            if remoteStorageGeneration == startGeneration {
                cachedRemoteStorage = storage
            }
            return (storage, remoteStorageGeneration)
        } catch {
            if remoteStorageLoadTask == task {
                remoteStorageLoadTask = nil
            }
            throw error
        }
    }

    private func refreshRemoteStorageAfterAuthError(failedGeneration: UInt64) async throws -> any DriveStorage {
        guard case .cloud(_, _, _, let remoteLockURL) = backend else {
            throw DriveError.offline
        }
        if remoteStorageGeneration != failedGeneration, let existing = cachedRemoteStorage {
            return existing
        }
        return try await DriveCrossProcessLock.withAuthLock(at: remoteLockURL, timeout: .seconds(15)) {
            try await self.rebuildRemoteStorageLocked(failedGeneration: failedGeneration)
        }
    }

    private func rebuildRemoteStorageLocked(failedGeneration: UInt64) async throws -> any DriveStorage {
        guard case .cloud(let did, _, let remoteProvider, _) = backend else {
            throw DriveError.offline
        }
        if remoteStorageGeneration != failedGeneration, let existing = cachedRemoteStorage {
            return existing
        }
        (cachedRemoteStorage as? any DriveCloudStorage)?.invalidateUnlockedCache()
        cachedRemoteStorage = nil
        remoteStorageLoadTask = nil
        remoteStorageGeneration &+= 1
        let nextGeneration = remoteStorageGeneration
        await DriveSharedAuthClient.invalidateCachedStorage(for: did)
        let rebuilt = try await remoteProvider()
        if remoteStorageGeneration == nextGeneration {
            cachedRemoteStorage = rebuilt
        } else {
            (rebuilt as? any DriveCloudStorage)?.invalidateUnlockedCache()
        }
        return rebuilt
    }

    func invalidateRemoteStorage() async {
        (cachedRemoteStorage as? any DriveCloudStorage)?.invalidateUnlockedCache()
        cachedRemoteStorage = nil
        remoteStorageLoadTask = nil
        remoteStorageGeneration &+= 1
        thumbnailCache.removeAllObjects()
        if case .cloud(let did, _, _, _) = backend {
            await DriveSharedAuthClient.invalidateCachedStorage(for: did)
        }
    }

    func ensureInitialized() async throws {
        guard case .cloud(let did, let replica, _, _) = backend else {
            return
        }
        try await requireVaultUnlocked(for: did)
        if try await replica.snapshot() != nil {
            return
        }
        if let until = limitEnds() { throw DriveError.paused(until: until) }
        let (remote, generation) = try await resolveRemoteStorage()
        try await requireVaultUnlocked(for: did)
        do {
            _ = try await replica.sync(
                with: remote,
                owner: replica.ownerKey,
                enable: true,
                downloadAllBlocks: false,
                waitForLock: .seconds(10)
            )
        } catch {
            if DriveSharedAuthClient.isAuthError(error) {
                do {
                    let refreshed = try await refreshRemoteStorageAfterAuthError(failedGeneration: generation)
                    _ = try await replica.sync(
                        with: refreshed,
                        owner: did,
                        enable: true,
                        downloadAllBlocks: false,
                        waitForLock: .seconds(10)
                    )
                } catch {
                    await noteLimit(error, replica)
                    throw error
                }
            } else {
                await noteLimit(error, replica)
                throw error
            }
        }
        lastRemoteCheckAt = Date()
        let postInitState = try? await replica.readState()
        try? recordStatus(
            state: .upToDate,
            lastSyncedAt: Date(),
            pendingCount: 0,
            remoteRevision: postInitState?.baseRevision,
            localGeneration: postInitState?.snapshot.catalog.revision,
            lastError: nil
        )
    }

    private func localStorage() -> any DriveBlockStorage {
        switch backend {
        case .local(let disk): return disk
        case .cloud(_, let replica, _, _): return replica
        }
    }

    func loadLocalSnapshot() async throws -> (catalog: DriveCatalog, pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>) {
        switch backend {
        case .local(let disk):
            let catalog = try await disk.load()
            let conflicts = await stateStore.conflictItemIDs()
            return (catalog, [], conflicts)
        case .cloud(let did, let replica, _, _):
            try await requireVaultUnlocked(for: did)
            if let local = try await replica.readState() {
                let conflicts = await stateStore.conflictItemIDs()
                return (local.snapshot.catalog, local.pendingItemIDs, conflicts)
            }
            try await ensureInitialized()
            guard let local = try await replica.readState() else { throw DriveError.offline }
            let conflicts = await stateStore.conflictItemIDs()
            return (local.snapshot.catalog, local.pendingItemIDs, conflicts)
        }
    }

    private func saveLocalCatalog(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        switch backend {
        case .local(let disk):
            try await disk.commit(catalog, replacing: revision, waitForLock: .seconds(10))
        case .cloud(_, let replica, _, _):
            try await replica.commit(catalog, replacing: revision, waitForLock: .seconds(10))
        }
    }

    static func makeTransferItems(
        from catalog: DriveCatalog?,
        pendingIDs: Set<UUID>,
        state: DriveTransferItemState,
        errorMessage: String? = nil,
        limit: Int = DriveDomainSyncStatus.maxSerializedTransferItems
    ) -> [DriveDomainTransferItem] {
        guard let catalog, !pendingIDs.isEmpty, limit > 0 else { return [] }
        let pendingItems = pendingIDs.compactMap { catalog.items[$0] }
            .sorted { lhs, rhs in
                if lhs.modified != rhs.modified { return lhs.modified > rhs.modified }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        return pendingItems.prefix(limit).map { item in
            let ancestors = catalog.ancestors(of: item).map(\.name)
            let relativePath = (ancestors + [item.name]).joined(separator: "/")
            return DriveDomainTransferItem(
                itemID: item.id,
                filename: item.name,
                relativePath: relativePath,
                direction: .upload,
                byteSize: item.current?.size ?? 0,
                state: state,
                errorMessage: errorMessage,
                updatedAt: item.modified
            )
        }
    }

    private func recordStatus(
        state: DriveSyncHealthState,
        lastCheckedAt: Date? = Date(),
        lastSyncedAt: Date? = nil,
        pendingCount: Int = 0,
        remoteRevision: Int? = nil,
        localGeneration: Int? = nil,
        lastError: String? = nil,
        resumesAt: Date? = nil,
        transferItems: [DriveDomainTransferItem]? = nil
    ) throws {
        let existing = configStore.loadStatus(for: domainID)
        let status = DriveDomainSyncStatus(
            domainID: domainID,
            accountDID: accountDID,
            displayName: displayName,
            state: state,
            lastCheckedAt: lastCheckedAt ?? existing?.lastCheckedAt,
            lastSyncedAt: lastSyncedAt ?? existing?.lastSyncedAt,
            pendingChangesCount: pendingCount,
            remoteRevision: remoteRevision ?? existing?.remoteRevision,
            localGeneration: localGeneration ?? existing?.localGeneration,
            lastError: lastError,
            resumesAt: resumesAt,
            updatedAt: Date(),
            transferItems: transferItems ?? existing?.transferItems ?? []
        )
        try configStore.saveStatus(status)
    }

    /// When the server takes requests again. Every process that syncs this drive reads the same status.
    private func limitEnds() -> Date? {
        guard let status = configStore.loadStatus(for: domainID), status.state == .limited,
              let until = status.resumesAt, until > Date() else { return nil }
        return until
    }

    private func noteLimit(_ error: Error, _ replica: DriveReplica) async {
        guard case DriveError.paused = error else { return }
        await invalidateRemoteStorage()
        handleSyncError(error, pendingCount: (try? await replica.pendingItemIDs().count) ?? 0)
    }

    // MARK: - Item Lookup

    func item(for identifier: NSFileProviderItemIdentifier) async throws -> ItemBox {
        if identifier == .rootContainer { return ItemBox(value: DriveRootFileProviderItem()) }
        if identifier == .trashContainer { return ItemBox(value: DriveTrashFileProviderItem()) }
        guard let uuid = UUID(uuidString: identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let snapshot = try await loadLocalSnapshot()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        guard let item = snapshot.catalog.items[uuid],
              !stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: snapshot.catalog)
        else {
            throw NSFileProviderError(.noSuchItem)
        }
        return ItemBox(value: DriveFileProviderItem(
            item: item,
            catalog: snapshot.catalog,
            isPendingUpload: snapshot.pendingIDs.contains(item.id),
            conflictItemIDs: snapshot.conflictItemIDs,
            hiddenIDs: hiddenIDs
        ))
    }

    // MARK: - Enumeration & Incremental Changes

    private func buildStamps(
        catalog: DriveCatalog,
        pendingIDs: Set<UUID>,
        conflictItemIDs: Set<UUID>,
        badgedConflictIDs: Set<UUID>? = nil,
        hiddenIDs: Set<UUID>
    ) -> [UUID: DriveItemStamp] {
        let resolvedBadgedIDs = badgedConflictIDs ?? DriveFileProviderItem.conflictBadgedIDs(in: catalog, conflictItemIDs: conflictItemIDs)
        var stamps: [UUID: DriveItemStamp] = [:]
        stamps.reserveCapacity(catalog.items.count)
        for item in catalog.items.values {
            if stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: catalog) { continue }
            stamps[item.id] = DriveFileProviderItem.makeStamp(
                item: item,
                catalog: catalog,
                isPendingUpload: pendingIDs.contains(item.id),
                badgedConflictIDs: resolvedBadgedIDs
            )
        }
        return stamps
    }

    private func matchesContainer(_ stamp: DriveItemStamp, container: NSFileProviderItemIdentifier) -> Bool {
        switch container {
        case .workingSet:
            return !stamp.isHidden
        case .rootContainer:
            return !stamp.isHidden && !stamp.isTrashed && stamp.parentRawID == NSFileProviderItemIdentifier.rootContainer.rawValue
        case .trashContainer:
            return !stamp.isHidden && stamp.parentRawID == NSFileProviderItemIdentifier.trashContainer.rawValue
        default:
            return !stamp.isHidden && stamp.parentRawID == container.rawValue
        }
    }

    private func matchesContainer(
        item: DriveItem,
        catalog: DriveCatalog,
        hiddenIDs: Set<UUID>,
        container: NSFileProviderItemIdentifier
    ) -> Bool {
        if stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: catalog) {
            return false
        }
        let parentRawID = DriveFileProviderItem.parentItemIdentifier(for: item).rawValue
        switch container {
        case .workingSet:
            return true
        case .rootContainer:
            let isTrashed = item.trashedAt != nil || catalog.ancestors(of: item).contains { $0.trashedAt != nil }
            return !isTrashed && parentRawID == NSFileProviderItemIdentifier.rootContainer.rawValue
        case .trashContainer:
            return parentRawID == NSFileProviderItemIdentifier.trashContainer.rawValue
        default:
            return parentRawID == container.rawValue
        }
    }

    private func scheduleBackgroundRefreshIfStale() {
        guard case .cloud = backend else { return }
        if let last = lastRemoteCheckAt, Date().timeIntervalSince(last) < minRemoteCheckInterval {
            return
        }
        let config = configStore.loadConfig()
        if config.isPaused(accountDID: accountDID) { return }
        scheduleBackgroundSync(force: false)
    }

    func enumerateItems(
        container: NSFileProviderItemIdentifier,
        pageOffset: Int = 0,
        pageSize: Int = 500
    ) async throws -> EnumerationPage {
        let snapshot = try await loadLocalSnapshot()
        scheduleBackgroundRefreshIfStale()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)

        if container != .rootContainer && container != .trashContainer && container != .workingSet {
            guard let folderUUID = UUID(uuidString: container.rawValue),
                  let folder = snapshot.catalog.items[folderUUID],
                  folder.isFolder,
                  !stateStore.isHidden(item: folder, hiddenIDs: hiddenIDs, in: snapshot.catalog)
            else {
                throw NSFileProviderError(.noSuchItem)
            }
        }

        let badgedConflictIDs = DriveFileProviderItem.conflictBadgedIDs(in: snapshot.catalog, conflictItemIDs: snapshot.conflictItemIDs)
        let anchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)
        let shouldRecordSnapshot: Bool
        if pageOffset <= 0 {
            shouldRecordSnapshot = true
        } else {
            let hasExistingSnapshot = await stateStore.hasSnapshot(
                forGeneration: snapshot.catalog.revision,
                stateVersion: anchor.stateVersion
            )
            shouldRecordSnapshot = !hasExistingSnapshot
        }
        let stamps: [UUID: DriveItemStamp]?
        if shouldRecordSnapshot {
            let built = buildStamps(
                catalog: snapshot.catalog,
                pendingIDs: snapshot.pendingIDs,
                conflictItemIDs: snapshot.conflictItemIDs,
                badgedConflictIDs: badgedConflictIDs,
                hiddenIDs: hiddenIDs
            )
            try await stateStore.recordSnapshot(generation: snapshot.catalog.revision, stateVersion: anchor.stateVersion, items: built)
            stamps = built
        } else {
            stamps = nil
        }

        var entries: [(depth: Int, item: DriveItem)] = []
        for item in snapshot.catalog.items.values {
            let matches: Bool
            if let stamps {
                matches = stamps[item.id].map { matchesContainer($0, container: container) } ?? false
            } else {
                matches = matchesContainer(item: item, catalog: snapshot.catalog, hiddenIDs: hiddenIDs, container: container)
            }
            guard matches else { continue }
            let depth = item.trashedAt != nil ? 0 : snapshot.catalog.ancestors(of: item).count
            entries.append((depth, item))
        }
        entries.sort { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            return lhs.item.id.uuidString < rhs.item.id.uuidString
        }

        let safeOffset = max(0, pageOffset)
        let safePageSize = max(1, pageSize)
        let slice = safeOffset < entries.count
            ? Array(entries[safeOffset..<min(safeOffset + safePageSize, entries.count)])
            : []
        let nextOffset: Int? = (safeOffset + slice.count) < entries.count ? (safeOffset + slice.count) : nil

        let childCounts: [UUID: Int] = slice.contains(where: { $0.item.isFolder })
            ? DriveFileProviderItem.directChildCounts(in: snapshot.catalog, hiddenIDs: hiddenIDs)
            : [:]
        let items: [NSFileProviderItem] = slice.map { pair in
            DriveFileProviderItem(
                item: pair.item,
                catalog: snapshot.catalog,
                isPendingUpload: snapshot.pendingIDs.contains(pair.item.id),
                badgedConflictIDs: badgedConflictIDs,
                hiddenIDs: hiddenIDs,
                childItemCount: pair.item.isFolder ? (childCounts[pair.item.id] ?? 0) : nil
            )
        }
        return EnumerationPage(items: items, nextOffset: nextOffset, syncAnchor: anchor)
    }

    func currentSyncAnchor() async throws -> DriveSyncAnchor {
        let snapshot = try await loadLocalSnapshot()
        _ = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        let hiddenIDs = await stateStore.hiddenTrashIDs()
        let stamps = buildStamps(
            catalog: snapshot.catalog,
            pendingIDs: snapshot.pendingIDs,
            conflictItemIDs: snapshot.conflictItemIDs,
            hiddenIDs: hiddenIDs
        )
        let anchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)
        try await stateStore.recordSnapshot(generation: snapshot.catalog.revision, stateVersion: anchor.stateVersion, items: stamps)
        return anchor
    }

    func enumerateChanges(
        container: NSFileProviderItemIdentifier,
        from anchor: DriveSyncAnchor
    ) async throws -> ChangeSet {
        let snapshot = try await loadLocalSnapshot()
        scheduleBackgroundRefreshIfStale()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        let nextAnchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)

        if anchor == nextAnchor {
            return ChangeSet(updated: [], deleted: [], nextAnchor: nextAnchor)
        }

        guard let previousStamps = await stateStore.snapshot(forGeneration: anchor.generation, stateVersion: anchor.stateVersion) else {
            throw NSFileProviderError(.syncAnchorExpired)
        }

        let badgedConflictIDs = DriveFileProviderItem.conflictBadgedIDs(in: snapshot.catalog, conflictItemIDs: snapshot.conflictItemIDs)
        let currentStamps = buildStamps(
            catalog: snapshot.catalog,
            pendingIDs: snapshot.pendingIDs,
            conflictItemIDs: snapshot.conflictItemIDs,
            badgedConflictIDs: badgedConflictIDs,
            hiddenIDs: hiddenIDs
        )
        try await stateStore.recordSnapshot(generation: snapshot.catalog.revision, stateVersion: nextAnchor.stateVersion, items: currentStamps)

        var updatedEntries: [(depth: Int, item: DriveItem)] = []
        for (id, currentStamp) in currentStamps {
            guard matchesContainer(currentStamp, container: container) else { continue }
            let previousStamp = previousStamps[id]
            let wasInContainer = previousStamp.map { matchesContainer($0, container: container) } ?? false
            if !wasInContainer || previousStamp != currentStamp {
                if let item = snapshot.catalog.items[id] {
                    let depth = item.trashedAt != nil ? 0 : snapshot.catalog.ancestors(of: item).count
                    updatedEntries.append((depth, item))
                }
            }
        }
        updatedEntries.sort { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            return lhs.item.id.uuidString < rhs.item.id.uuidString
        }

        var deleted: [NSFileProviderItemIdentifier] = []
        for (id, previousStamp) in previousStamps {
            guard matchesContainer(previousStamp, container: container) else { continue }
            let currentStamp = currentStamps[id]
            let stillInContainer = currentStamp.map { matchesContainer($0, container: container) } ?? false
            if !stillInContainer {
                deleted.append(NSFileProviderItemIdentifier(id.uuidString.lowercased()))
            }
        }
        deleted.sort { $0.rawValue < $1.rawValue }

        let childCounts: [UUID: Int] = updatedEntries.contains(where: { $0.item.isFolder })
            ? DriveFileProviderItem.directChildCounts(in: snapshot.catalog, hiddenIDs: hiddenIDs)
            : [:]
        let updatedItems: [NSFileProviderItem] = updatedEntries.map { pair in
            DriveFileProviderItem(
                item: pair.item,
                catalog: snapshot.catalog,
                isPendingUpload: snapshot.pendingIDs.contains(pair.item.id),
                badgedConflictIDs: badgedConflictIDs,
                hiddenIDs: hiddenIDs,
                childItemCount: pair.item.isFolder ? (childCounts[pair.item.id] ?? 0) : nil
            )
        }
        return ChangeSet(updated: updatedItems, deleted: deleted, nextAnchor: nextAnchor)
    }

    // MARK: - Fetch Contents (On-Demand Streaming)

    func fetchContents(
        for identifier: NSFileProviderItemIdentifier,
        requestedVersion: NSFileProviderItemVersion? = nil,
        destinationDirectory: URL,
        progress: Progress = Progress()
    ) async throws -> FetchedFile {
        guard let uuid = UUID(uuidString: identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let snapshot = try await loadLocalSnapshot()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        guard let item = snapshot.catalog.items[uuid],
              !item.isFolder,
              let version = item.current,
              !stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: snapshot.catalog)
        else {
            throw NSFileProviderError(.noSuchItem)
        }

        try DiskDriveStorage.makePrivateDirectory(destinationDirectory)
        let tempURL = destinationDirectory.appendingPathComponent("atd-fetch-\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? FileManager.default.removeItem(at: tempURL) }
        }

        progress.totalUnitCount = max(version.size, 1)
        progress.completedUnitCount = 0

        let progressBox = ProgressBox(value: progress)
        let backendCopy = backend
        let parts: [DriveBlock]
        if case .cloud(let did, let replica, _, _) = backend {
            try await requireVaultUnlocked(for: did)
            if let here = try? await replica.parts(of: version) {
                parts = here
            } else {
                do {
                    let (remote, generation) = try await resolveRemoteStorage()
                    do {
                        parts = try await remote.parts(of: version)
                    } catch {
                        if error is CancellationError { throw error }
                        if DriveSharedAuthClient.isAuthError(error) {
                            let refreshed = try await refreshRemoteStorageAfterAuthError(failedGeneration: generation)
                            parts = try await refreshed.parts(of: version)
                        } else {
                            throw error
                        }
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await noteLimit(error, replica)
                    throw mapToFileProviderError(error)
                }
            }
        } else {
            parts = try await localStorage().parts(of: version)
        }

        if !parts.isEmpty {
            let maxConcurrency = min(Self.maxConcurrentBlockDownloads, parts.count)
            var written: Int64 = 0
            do {
                try await withThrowingTaskGroup(of: (index: Int, data: Data).self) { group in
                    var nextIndex = 0
                    while nextIndex < maxConcurrency {
                        try Task.checkCancellation()
                        if progressBox.value.isCancelled { throw CancellationError() }
                        let idx = nextIndex
                        let block = parts[idx]
                        group.addTask {
                            try await self.fetchSingleBlock(
                                index: idx,
                                block: block,
                                backend: backendCopy,
                                progressBox: progressBox
                            )
                        }
                        nextIndex += 1
                    }

                    for try await (index, data) in group {
                        try Task.checkCancellation()
                        if progressBox.value.isCancelled { throw CancellationError() }
                        let offset = UInt64(index) * UInt64(DriveFormat.blockSize)
                        try handle.seek(toFileOffset: offset)
                        try handle.write(contentsOf: data)
                        written += Int64(data.count)
                        progressBox.value.completedUnitCount = min(written, progressBox.value.totalUnitCount)

                        if nextIndex < parts.count {
                            let idx = nextIndex
                            let block = parts[idx]
                            group.addTask {
                                try await self.fetchSingleBlock(
                                    index: idx,
                                    block: block,
                                    backend: backendCopy,
                                    progressBox: progressBox
                                )
                            }
                            nextIndex += 1
                        }
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if case .cloud(_, let replica, _, _) = backend {
                    await noteLimit(error, replica)
                }
                throw mapToFileProviderError(error)
            }
        }
        // Without the list the file still opens, but needs the server next time.
        if case .cloud(_, let replica, _, _) = backend, version.blocks == nil {
            try? await replica.remember(parts.map(\.key), of: version)
        }

        try handle.close()
        try? FileManager.default.setAttributes([.modificationDate: version.date], ofItemAtPath: tempURL.path)
        progress.completedUnitCount = progress.totalUnitCount
        succeeded = true

        let fpItem = DriveFileProviderItem(
            item: item,
            catalog: snapshot.catalog,
            isPendingUpload: snapshot.pendingIDs.contains(item.id),
            conflictItemIDs: snapshot.conflictItemIDs,
            hiddenIDs: hiddenIDs
        )
        return FetchedFile(url: tempURL, item: fpItem)
    }

    private nonisolated func fetchSingleBlock(
        index: Int,
        block: DriveBlock,
        backend: Backend,
        progressBox: ProgressBox
    ) async throws -> (index: Int, data: Data) {
        try Task.checkCancellation()
        if progressBox.value.isCancelled { throw CancellationError() }
        switch backend {
        case .local(let disk):
            let data = try await disk.verified(block)
            return (index, data)
        case .cloud(let did, let replica, _, _):
            try await self.requireVaultUnlocked(for: did)
            if let cached = try? await replica.localDisk().verified(block) {
                return (index, cached)
            }
            let (remote, generation) = try await self.resolveRemoteStorage()
            let data: Data
            do {
                data = try await remote.verified(block)
            } catch {
                if error is CancellationError { throw error }
                if DriveSharedAuthClient.isAuthError(error) {
                    let refreshed = try await self.refreshRemoteStorageAfterAuthError(failedGeneration: generation)
                    data = try await refreshed.verified(block)
                } else {
                    throw error
                }
            }
            try Task.checkCancellation()
            if progressBox.value.isCancelled { throw CancellationError() }
            try await self.requireVaultUnlocked(for: did)
            try? await replica.cacheBlock(data, key: block.key)
            return (index, data)
        }
    }
    // MARK: - Create / Modify / Delete

    private struct StagedChunk: Sendable {
        let key: String
        let data: Data
    }

    private func stageFileContent(from url: URL, progress: Progress) async throws -> (size: Int64, blocks: [String], modified: Date) {
        let progressBox = ProgressBox(value: progress)
        let staged = try await Self.stageFileContent(
            from: url,
            into: localStorage(),
            progress: { completed, total in
                if let total {
                    progressBox.value.totalUnitCount = max(total, 1)
                }
                progressBox.value.completedUnitCount = min(completed, progressBox.value.totalUnitCount)
            }
        )
        progress.completedUnitCount = progress.totalUnitCount
        return staged
    }

    static func stageFileContent(
        from url: URL,
        into storage: any DriveBlockStorage,
        maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
        progress: DriveProgress = { _, _ in }
    ) async throws -> (size: Int64, blocks: [String], modified: Date) {
        let handle = try DiskDriveStorage.openRegularFile(url)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw DriveError.unsupportedFile
        }
        let totalSize = info.st_size
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        progress(0, totalSize)

        var blocks: [String] = []
        var seen = Set<String>()
        var readBytes: Int64 = 0
        var completedBytes: Int64 = 0
        try await DriveBlockRunner.runStreaming(
            maxConcurrency: maxConcurrency,
            nextItem: { () throws -> StagedChunk? in
                while readBytes < totalSize {
                    try Task.checkCancellation()
                    let chunkCount = min(Int(totalSize - readBytes), DriveFormat.blockSize)
                    guard let chunk = try handle.read(upToCount: chunkCount), !chunk.isEmpty else {
                        throw DriveError.fileChanged
                    }
                    let key = DriveFormat.digest(chunk)
                    blocks.append(key)
                    readBytes += Int64(chunk.count)
                    if seen.insert(key).inserted {
                        return StagedChunk(key: key, data: chunk)
                    }
                    completedBytes += Int64(chunk.count)
                    progress(completedBytes, totalSize)
                }
                return nil
            },
            operation: { item in
                try await storage.put(item.data, key: item.key)
                return Int64(item.data.count)
            },
            onComplete: { size in
                completedBytes += size
                progress(completedBytes, totalSize)
            }
        )
        progress(totalSize, totalSize)
        return (readBytes, blocks, modified)
    }

    private func parseParentID(_ identifier: NSFileProviderItemIdentifier) throws -> UUID? {
        if identifier == .rootContainer { return nil }
        guard let uuid = UUID(uuidString: identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        return uuid
    }

    private func isUnsupportedTemplate(_ template: ItemTemplate) -> Bool {
        if let type = template.contentType {
            if type.conforms(to: .symbolicLink) || type.conforms(to: .aliasFile) {
                return true
            }
        }
        return template.symlinkTargetPath != nil
    }

    func createItem(
        basedOn template: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        progress: Progress = Progress()
    ) async throws -> DriveFileProviderItem {
        try await createItem(
            template: ItemTemplate(template),
            fields: fields,
            contents: url,
            options: options,
            progress: progress
        )
    }

    func createItem(
        template: ItemTemplate,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        progress: Progress = Progress()
    ) async throws -> DriveFileProviderItem {
        if isUnsupportedTemplate(template) {
            throw NSFileProviderError(.excludedFromSync)
        }
        if case .cloud(let did, _, _, _) = backend {
            try await requireVaultUnlocked(for: did)
        }
        do {
            try DriveFormat.validate(name: template.filename)
        } catch {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let isFolder = template.isFolder
        let parentID = try parseParentID(template.parentItemIdentifier)

        // Crash-replay idempotency: reuse previously committed UUID for this client ID.
        if let existingID = await stateStore.mappedUUID(forClientID: template.clientID) {
            let snapshot = try await loadLocalSnapshot()
            if let existing = snapshot.catalog.items[existingID] {
                return DriveFileProviderItem(
                    item: existing,
                    catalog: snapshot.catalog,
                    isPendingUpload: snapshot.pendingIDs.contains(existing.id),
                    conflictItemIDs: snapshot.conflictItemIDs
                )
            }
        }

        var staged: (size: Int64, blocks: [String], modified: Date)?
        if !isFolder {
            if fields.contains(.contents), let url {
                staged = try await stageFileContent(from: url, progress: progress)
            } else {
                staged = (0, [], template.contentModificationDate ?? Date())
            }
        }

        for attempt in 0..<5 {
            try Task.checkCancellation()
            let snapshot = try await loadLocalSnapshot()
            var draft = snapshot.catalog
            if let parentID {
                guard let parent = draft.items[parentID], parent.isFolder, !draft.isTrashed(parent) else {
                    throw NSFileProviderError(.noSuchItem)
                }
            }
            let nameKey = DriveFormat.nameKey(template.filename)
            if let colliding = draft.items.values.first(where: {
                $0.parent == parentID && $0.trashedAt == nil && DriveFormat.nameKey($0.name) == nameKey
            }) {
                if options.contains(.mayAlreadyExist) && colliding.isFolder == isFolder {
                    try await stateStore.rememberClientID(template.clientID, itemID: colliding.id)
                    return DriveFileProviderItem(
                        item: colliding,
                        catalog: draft,
                        isPendingUpload: snapshot.pendingIDs.contains(colliding.id),
                        conflictItemIDs: snapshot.conflictItemIDs
                    )
                }
                let collidingItem = DriveFileProviderItem(
                    item: colliding,
                    catalog: draft,
                    isPendingUpload: snapshot.pendingIDs.contains(colliding.id),
                    conflictItemIDs: snapshot.conflictItemIDs
                )
                throw NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.filenameCollision.rawValue,
                    userInfo: [NSFileProviderErrorItemKey: collidingItem]
                )
            }

            let newID = UUID()
            let createdDate = template.creationDate ?? template.contentModificationDate ?? Date()
            let modifiedDate = staged?.modified ?? template.contentModificationDate ?? createdDate
            let versions: [DriveVersion] = isFolder ? [] : [
                DriveVersion(date: modifiedDate, size: staged?.size ?? 0, blocks: staged?.blocks ?? [])
            ]
            var newItem = DriveItem(
                id: newID,
                parent: parentID,
                name: template.filename,
                kind: isFolder ? .folder : .file,
                date: createdDate,
                versions: versions
            )
            newItem.modified = modifiedDate
            try draft.insert(newItem)
            let next = try draft.nextRevision()
            do {
                try await saveLocalCatalog(next, replacing: snapshot.catalog.revision)
                try await stateStore.rememberClientID(template.clientID, itemID: newID)
                let postState = await scheduleBackgroundPushIfCloud()
                onNotifyChange(domainID, false)
                return DriveFileProviderItem(
                    item: newItem,
                    catalog: next,
                    isPendingUpload: postState.pendingIDs.contains(newID),
                    conflictItemIDs: postState.conflictItemIDs
                )
            } catch DriveError.conflict where attempt < 4 {
                try await Task.sleep(for: .milliseconds(30 * (attempt + 1)))
                continue
            }
        }
        throw NSFileProviderError(.cannotSynchronize)
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        progress: Progress = Progress()
    ) async throws -> DriveFileProviderItem {
        try await modifyItem(
            template: ItemTemplate(item),
            changedFields: changedFields,
            contents: newContents,
            options: options,
            progress: progress
        )
    }

    func modifyItem(
        template item: ItemTemplate,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        progress: Progress = Progress()
    ) async throws -> DriveFileProviderItem {
        guard let uuid = UUID(uuidString: item.clientID) else {
            throw NSFileProviderError(.noSuchItem)
        }
        if case .cloud(let did, _, _, _) = backend {
            try await requireVaultUnlocked(for: did)
        }

        if changedFields.contains(.filename) {
            do {
                try DriveFormat.validate(name: item.filename)
            } catch {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        }

        var staged: (size: Int64, blocks: [String], modified: Date)?
        if changedFields.contains(.contents), let newContents {
            staged = try await stageFileContent(from: newContents, progress: progress)
        }

        for attempt in 0..<5 {
            try Task.checkCancellation()
            let snapshot = try await loadLocalSnapshot()
            var draft = snapshot.catalog
            guard let existing = draft.items[uuid] else {
                throw NSFileProviderError(.noSuchItem)
            }

            let targetParentIdentifier = changedFields.contains(.parentItemIdentifier)
                ? item.parentItemIdentifier
                : (existing.trashedAt != nil ? .trashContainer : (existing.parent.map { NSFileProviderItemIdentifier($0.uuidString.lowercased()) } ?? .rootContainer))
            let targetName = changedFields.contains(.filename) ? item.filename : existing.name
            let itemModified = item.contentModificationDate
            let targetModified = staged?.modified ?? (changedFields.contains(.contentModificationDate) ? (itemModified ?? Date()) : existing.modified)

            var didTrash = false
            var didRestore = false

            if changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer {
                if existing.trashedAt == nil {
                    try draft.trash([uuid])
                    didTrash = true
                }
            } else if existing.trashedAt != nil && changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier != .trashContainer {
                let destination = try parseParentID(targetParentIdentifier)
                do {
                    try draft.restoreFromTrash(uuid, to: destination, named: targetName, modified: targetModified)
                    didRestore = true
                } catch DriveError.duplicateName {
                    throw collisionError(for: targetName, in: destination, excluding: uuid, snapshot: snapshot)
                } catch DriveError.invalidLocation {
                    throw NSFileProviderError(.noSuchItem)
                }
            } else if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                if existing.trashedAt != nil {
                    try draft.renameTrashed(uuid, to: targetName, modified: targetModified)
                } else {
                    let destination = try parseParentID(targetParentIdentifier)
                    do {
                        try draft.relocate(uuid, to: destination, named: targetName, modified: targetModified)
                    } catch DriveError.duplicateName {
                        throw collisionError(for: targetName, in: destination, excluding: uuid, snapshot: snapshot)
                    } catch DriveError.invalidLocation {
                        throw NSFileProviderError(.noSuchItem)
                    }
                }
            }

            if let staged, !existing.isFolder, let currentItem = draft.items[uuid], !draft.isTrashed(currentItem) {
                // A list that isn't on this Mac counts as a change, so this never asks the server.
                if let currentVer = currentItem.current, currentVer.size == staged.size,
                   let blocks = try? await localStorage().blocks(of: currentVer), blocks == staged.blocks {
                    // Identical content bytes: avoid appending a redundant version entry.
                    try draft.updateModified(uuid, to: staged.modified)
                } else {
                    try draft.addVersion(
                        DriveVersion(date: staged.modified, size: staged.size, blocks: staged.blocks),
                        to: uuid
                    )
                }
            } else if changedFields.contains(.contentModificationDate), draft.items[uuid] != nil, let date = itemModified {
                try draft.updateModified(uuid, to: date)
            }

            guard let updatedItem = draft.items[uuid] else {
                throw NSFileProviderError(.noSuchItem)
            }

            if draft.items == snapshot.catalog.items {
                return DriveFileProviderItem(
                    item: updatedItem,
                    catalog: snapshot.catalog,
                    isPendingUpload: snapshot.pendingIDs.contains(uuid),
                    conflictItemIDs: snapshot.conflictItemIDs
                )
            }

            let next = try draft.nextRevision()
            do {
                try await saveLocalCatalog(next, replacing: snapshot.catalog.revision)
                if didTrash || didRestore {
                    try await stateStore.clearHiddenTrash(id: uuid)
                }
                let postState = await scheduleBackgroundPushIfCloud()
                onNotifyChange(domainID, didTrash || didRestore)
                return DriveFileProviderItem(
                    item: updatedItem,
                    catalog: next,
                    isPendingUpload: postState.pendingIDs.contains(uuid),
                    conflictItemIDs: postState.conflictItemIDs
                )
            } catch DriveError.conflict where attempt < 4 {
                try await Task.sleep(for: .milliseconds(30 * (attempt + 1)))
                continue
            }
        }
        throw NSFileProviderError(.cannotSynchronize)
    }

    private func collisionError(
        for name: String,
        in parent: UUID?,
        excluding id: UUID,
        snapshot: (catalog: DriveCatalog, pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>)
    ) -> Error {
        let key = DriveFormat.nameKey(name)
        if let colliding = snapshot.catalog.items.values.first(where: {
            $0.parent == parent && $0.trashedAt == nil && $0.id != id && DriveFormat.nameKey($0.name) == key
        }) {
            let fpItem = DriveFileProviderItem(
                item: colliding,
                catalog: snapshot.catalog,
                isPendingUpload: snapshot.pendingIDs.contains(colliding.id),
                conflictItemIDs: snapshot.conflictItemIDs
            )
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.filenameCollision.rawValue,
                userInfo: [NSFileProviderErrorItemKey: fpItem]
            )
        }
        return NSFileProviderError(.filenameCollision)
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion: NSFileProviderItemVersion? = nil,
        options: NSFileProviderDeleteItemOptions = []
    ) async throws {
        guard let uuid = UUID(uuidString: identifier.rawValue) else { return }

        for attempt in 0..<5 {
            try Task.checkCancellation()
            let snapshot = try await loadLocalSnapshot()
            var draft = snapshot.catalog
            guard let existing = draft.items[uuid] else {
                // Unknown item: report success per Apple File Provider contract.
                return
            }

            if let trashedAt = existing.trashedAt {
                // Non-destructive Trash invariant: hide from Finder Trash while keeping
                // the item recoverable inside ATProtoDrive.
                try await stateStore.hideInFinderTrash(id: uuid, trashedAt: trashedAt)
                onNotifyChange(domainID, true)
                return
            }

            if existing.isFolder && !options.contains(.recursive) {
                let hasActiveChildren = draft.items.values.contains { $0.parent == uuid && $0.trashedAt == nil }
                if hasActiveChildren {
                    throw NSFileProviderError(.directoryNotEmpty)
                }
            }

            try draft.trash([uuid])
            guard let trashedAt = draft.items[uuid]?.trashedAt else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            let next = try draft.nextRevision()
            do {
                try await saveLocalCatalog(next, replacing: snapshot.catalog.revision)
                try await stateStore.hideInFinderTrash(id: uuid, trashedAt: trashedAt)
                _ = await scheduleBackgroundPushIfCloud()
                onNotifyChange(domainID, true)
                return
            } catch DriveError.conflict where attempt < 4 {
                try await Task.sleep(for: .milliseconds(30 * (attempt + 1)))
                continue
            }
        }
        throw NSFileProviderError(.cannotSynchronize)
    }

    // MARK: - Thumbnails

    nonisolated static func supportsThumbnail(for contentType: UTType, fileExtension: String) -> Bool {
        let ext = fileExtension.lowercased()
        if supportedThumbnailTypes.contains(contentType.identifier) {
            return true
        }
        if contentType.conforms(to: .pdf) || contentType.conforms(to: .movie) || contentType.conforms(to: .video) {
            return true
        }
        return officeThumbnailExtensions.contains(ext)
    }

    nonisolated private static func thumbnailCacheKey(
        for version: DriveVersion,
        fileExtension: String,
        maxPixel: Int
    ) -> NSString {
        let contentKey: String
        if let blocks = version.blocks, !blocks.isEmpty {
            contentKey = blocks.joined(separator: ",")
        } else {
            contentKey = version.id.uuidString
        }
        return "\(fileExtension.lowercased()):\(maxPixel):\(contentKey)" as NSString
    }

    func fetchThumbnail(for identifier: NSFileProviderItemIdentifier, requestedSize: CGSize) async throws -> Data? {
        guard let uuid = UUID(uuidString: identifier.rawValue) else { return nil }
        let snapshot = try await loadLocalSnapshot()
        guard let item = snapshot.catalog.items[uuid],
              !item.isFolder,
              let version = item.current,
              version.size > 0,
              version.size <= Self.maxThumbnailInputBytes,
              Self.supportsThumbnail(for: item.contentType, fileExtension: item.fileExtension)
        else { return nil }

        let maxPixel = max(64, min(512, Int(max(requestedSize.width, requestedSize.height).rounded())))
        let cacheKey = Self.thumbnailCacheKey(for: version, fileExtension: item.fileExtension, maxPixel: maxPixel)
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            return Data(referencing: cached)
        }

        let rendered: Data?
        switch backend {
        case .local(let disk):
            if await disk.contains(version) {
                let data = try await DriveFiles.read(version, from: disk, maximum: Self.maxThumbnailInputBytes)
                try Task.checkCancellation()
                rendered = try await Self.renderThumbnail(
                    data: data,
                    contentType: item.contentType,
                    fileExtension: item.fileExtension,
                    requestedSize: requestedSize
                )
            } else {
                rendered = nil
            }
        case .cloud(_, let replica, _, _):
            if await replica.contains(version) {
                let data = try await DriveFiles.read(version, from: replica, maximum: Self.maxThumbnailInputBytes)
                try Task.checkCancellation()
                rendered = try await Self.renderThumbnail(
                    data: data,
                    contentType: item.contentType,
                    fileExtension: item.fileExtension,
                    requestedSize: requestedSize
                )
            } else {
                // Finder asks for many of these at once, so they wait for the server's limit to end.
                if limitEnds() != nil {
                    throw NSFileProviderError(.serverUnreachable)
                }
                let tempDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ATD-thumb-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tempDir) }
                let fetched = try await fetchContents(for: identifier, destinationDirectory: tempDir)
                try Task.checkCancellation()
                let renderURL: URL
                let ext = item.fileExtension.lowercased()
                if !ext.isEmpty && fetched.url.pathExtension.lowercased() != ext {
                    let typedURL = tempDir.appendingPathComponent("source.\(ext)")
                    try FileManager.default.moveItem(at: fetched.url, to: typedURL)
                    renderURL = typedURL
                } else {
                    renderURL = fetched.url
                }
                rendered = try await Self.renderThumbnail(
                    from: renderURL,
                    contentType: item.contentType,
                    fileExtension: ext,
                    requestedSize: requestedSize
                )
            }
        }

        if let rendered {
            thumbnailCache.setObject(rendered as NSData, forKey: cacheKey, cost: rendered.count)
        }
        return rendered
    }

    nonisolated private static func renderThumbnail(
        data: Data,
        contentType: UTType,
        fileExtension: String,
        requestedSize: CGSize
    ) async throws -> Data? {
        try Task.checkCancellation()
        let maxPixel = max(64, min(512, Int(max(requestedSize.width, requestedSize.height).rounded())))
        let ext = fileExtension.lowercased()
        let image: CGImage?
        if rasterThumbnailTypes.contains(contentType.identifier) {
            image = renderRasterThumbnail(data: data, maxPixel: maxPixel)
        } else if contentType.conforms(to: .pdf) || ext == "pdf" {
            image = renderPDFThumbnail(data: data, maxPixel: maxPixel)
        } else if contentType.conforms(to: .movie) || contentType.conforms(to: .video) || videoThumbnailTypes.contains(contentType.identifier) {
            image = try await withTemporaryFile(data: data, fileExtension: ext.isEmpty ? "mp4" : ext) { url in
                try await renderVideoThumbnail(from: url, maxPixel: maxPixel)
            }
        } else if officeThumbnailTypes.contains(contentType.identifier) || officeThumbnailExtensions.contains(ext) {
            image = try await withTemporaryFile(data: data, fileExtension: ext.isEmpty ? "dat" : ext) { url in
                try await renderQuickLookThumbnail(from: url, maxPixel: maxPixel)
            }
        } else {
            image = nil
        }
        guard let image else { return nil }
        return encodePNG(image)
    }

    nonisolated private static func renderThumbnail(
        from url: URL,
        contentType: UTType,
        fileExtension: String,
        requestedSize: CGSize
    ) async throws -> Data? {
        try Task.checkCancellation()
        let maxPixel = max(64, min(512, Int(max(requestedSize.width, requestedSize.height).rounded())))
        let ext = fileExtension.lowercased()
        let image: CGImage?
        if rasterThumbnailTypes.contains(contentType.identifier) {
            image = renderRasterThumbnail(from: url, maxPixel: maxPixel)
        } else if contentType.conforms(to: .pdf) || ext == "pdf" {
            image = renderPDFThumbnail(from: url, maxPixel: maxPixel)
        } else if contentType.conforms(to: .movie) || contentType.conforms(to: .video) || videoThumbnailTypes.contains(contentType.identifier) {
            image = try await renderVideoThumbnail(from: url, maxPixel: maxPixel)
        } else if officeThumbnailTypes.contains(contentType.identifier) || officeThumbnailExtensions.contains(ext) {
            image = try await renderQuickLookThumbnail(from: url, maxPixel: maxPixel)
        } else {
            image = nil
        }
        guard let image else { return nil }
        return encodePNG(image)
    }

    nonisolated private static func encodePNG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return output as Data
    }

    nonisolated private static func renderRasterThumbnail(data: Data, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return rasterThumbnail(from: source, maxPixel: maxPixel)
    }

    nonisolated private static func renderRasterThumbnail(from url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return rasterThumbnail(from: source, maxPixel: maxPixel)
    }

    nonisolated private static func rasterThumbnail(from source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated private static func renderPDFThumbnail(data: Data, maxPixel: Int) -> CGImage? {
        guard let document = PDFDocument(data: data) else { return nil }
        return renderPDFThumbnail(document: document, maxPixel: maxPixel)
    }

    nonisolated private static func renderPDFThumbnail(from url: URL, maxPixel: Int) -> CGImage? {
        guard let document = PDFDocument(url: url) else { return nil }
        return renderPDFThumbnail(document: document, maxPixel: maxPixel)
    }

    nonisolated private static func renderPDFThumbnail(document: PDFDocument, maxPixel: Int) -> CGImage? {
        guard !document.isLocked, let page = document.page(at: 0) else { return nil }
        let pageRect = page.bounds(for: .mediaBox)
        guard pageRect.width > 0, pageRect.height > 0 else { return nil }
        let scale = min(CGFloat(maxPixel) / pageRect.width, CGFloat(maxPixel) / pageRect.height)
        let width = max(1, Int((pageRect.width * scale).rounded()))
        let height = max(1, Int((pageRect.height * scale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / pageRect.width, y: CGFloat(height) / pageRect.height)
        context.translateBy(x: -pageRect.origin.x, y: -pageRect.origin.y)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }

    nonisolated private static func withTemporaryFile<T>(
        data: Data,
        fileExtension: String,
        body: (URL) async throws -> T
    ) async throws -> T {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATD-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("source.\(fileExtension)")
        try data.write(to: fileURL, options: .atomic)
        return try await body(fileURL)
    }

    nonisolated private static func renderVideoThumbnail(from url: URL, maxPixel: Int) async throws -> CGImage? {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard !videoTracks.isEmpty else { return nil }
        try Task.checkCancellation()
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let duration = (try? await asset.load(.duration)) ?? .zero
        let targetSeconds: Double = if duration.isNumeric && duration.seconds.isFinite && duration.seconds > 0 {
            min(1.0, duration.seconds * 0.1)
        } else {
            0
        }
        let targetTime = CMTime(seconds: targetSeconds, preferredTimescale: 600)
        do {
            let (image, _) = try await generator.image(at: targetTime)
            return image
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            guard targetSeconds > 0 else { return nil }
            do {
                let (image, _) = try await generator.image(at: .zero)
                return image
            } catch {
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                return nil
            }
        }
    }

    nonisolated private static func renderQuickLookThumbnail(from url: URL, maxPixel: Int) async throws -> CGImage? {
        try Task.checkCancellation()
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixel, height: maxPixel),
            scale: 1.0,
            representationTypes: .thumbnail
        )
        do {
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return representation.cgImage
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            return nil
        }
    }

    /// Fetches thumbnails for `itemIdentifiers` with bounded concurrency, invoking
    /// `onThumbnail` on each completion and honoring `Task` cancellation cleanly.
    nonisolated func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        maxConcurrency: Int = DriveFileProviderEngine.maxConcurrentThumbnails,
        onThumbnail: @escaping @Sendable (NSFileProviderItemIdentifier, Data?, (any Error)?) -> Void
    ) async {
        guard !itemIdentifiers.isEmpty else { return }
        let limit = max(1, min(maxConcurrency, itemIdentifiers.count))
        await withTaskGroup(of: (NSFileProviderItemIdentifier, Result<Data?, Error>).self) { group in
            var nextIndex = 0
            while nextIndex < limit && !Task.isCancelled {
                let id = itemIdentifiers[nextIndex]
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let data = try await self.fetchThumbnail(for: id, requestedSize: size)
                        return (id, .success(data))
                    } catch {
                        return (id, .failure(error))
                    }
                }
                nextIndex += 1
            }

            loop: for await (id, result) in group {
                if Task.isCancelled {
                    group.cancelAll()
                    break loop
                }
                switch result {
                case .success(let data):
                    onThumbnail(id, data, nil)
                case .failure(let error):
                    if error is CancellationError {
                        group.cancelAll()
                        break loop
                    }
                    let mapped = await self.mapToFileProviderError(error)
                    onThumbnail(id, nil, mapped)
                }

                if !Task.isCancelled && nextIndex < itemIdentifiers.count {
                    let nextID = itemIdentifiers[nextIndex]
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            let data = try await self.fetchThumbnail(for: nextID, requestedSize: size)
                            return (nextID, .success(data))
                        } catch {
                            return (nextID, .failure(error))
                        }
                    }
                    nextIndex += 1
                }
            }
        }
    }

    // MARK: - Custom Actions

    func performAction(identifier: NSFileProviderExtensionActionIdentifier, itemIDs: [NSFileProviderItemIdentifier]) async throws {
        if identifier == DriveCustomActionID.syncNow {
            _ = try await syncWithRemote(force: true)
            onNotifyChange(domainID, true)
            return
        }
        guard identifier == DriveCustomActionID.star || identifier == DriveCustomActionID.unstar else {
            return
        }
        let starValue = (identifier == DriveCustomActionID.star)
        let uuids = Set(itemIDs.compactMap { UUID(uuidString: $0.rawValue) })
        guard !uuids.isEmpty else { return }

        for attempt in 0..<5 {
            let snapshot = try await loadLocalSnapshot()
            var draft = snapshot.catalog
            let activeIDs = uuids.filter { id in
                guard let item = draft.items[id] else { return false }
                return !draft.isTrashed(item)
            }
            guard !activeIDs.isEmpty else { return }
            try draft.star(activeIDs, value: starValue)
            let next = try draft.nextRevision()
            do {
                try await saveLocalCatalog(next, replacing: snapshot.catalog.revision)
                _ = await scheduleBackgroundPushIfCloud()
                onNotifyChange(domainID, true)
                return
            } catch DriveError.conflict where attempt < 4 {
                try await Task.sleep(for: .milliseconds(30 * (attempt + 1)))
                continue
            }
        }
    }

    // MARK: - Remote Cloud Synchronization

    func scheduleBackgroundSync(force: Bool = false) {
        guard case .cloud = backend else { return }
        if force {
            backgroundSyncForcePending = true
        }
        if backgroundSyncTask != nil {
            backgroundSyncNeedsAnotherPass = true
            return
        }
        backgroundSyncNeedsAnotherPass = false
        backgroundSyncTask = Task { [weak self] in
            await self?.runCoalescedBackgroundSync()
        }
    }

    func cancelBackgroundSync() {
        backgroundSyncTask?.cancel()
        backgroundSyncTask = nil
        backgroundSyncNeedsAnotherPass = false
        backgroundSyncForcePending = false
    }

    func waitForBackgroundSync() async {
        while let task = backgroundSyncTask {
            await task.value
        }
    }

    private func runCoalescedBackgroundSync() async {
        defer {
            backgroundSyncTask = nil
            backgroundSyncNeedsAnotherPass = false
            backgroundSyncForcePending = false
        }
        while !Task.isCancelled {
            let force = backgroundSyncForcePending
            backgroundSyncNeedsAnotherPass = false
            backgroundSyncForcePending = false
            _ = try? await syncWithRemote(force: force)
            if !backgroundSyncNeedsAnotherPass {
                break
            }
        }
    }

    private func scheduleBackgroundPushIfCloud() async -> (pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>) {
        guard case .cloud(_, let replica, _, _) = backend else {
            return ([], [])
        }
        let local = try? await replica.readState()
        let pending = local?.pendingItemIDs ?? []
        let conflictIDs = await stateStore.conflictItemIDs()
        let config = configStore.loadConfig()
        if config.isPaused(accountDID: accountDID) {
            let items = Self.makeTransferItems(from: local?.snapshot.catalog, pendingIDs: pending, state: .pending)
            try? recordStatus(
                state: .paused,
                pendingCount: pending.count,
                remoteRevision: local?.baseRevision,
                localGeneration: local?.snapshot.catalog.revision,
                transferItems: items
            )
        } else {
            if !pending.isEmpty {
                let items = Self.makeTransferItems(from: local?.snapshot.catalog, pendingIDs: pending, state: .pending)
                try? recordStatus(
                    state: .pendingUpload,
                    pendingCount: pending.count,
                    remoteRevision: local?.baseRevision,
                    localGeneration: local?.snapshot.catalog.revision,
                    transferItems: items
                )
            }
            scheduleBackgroundSync(force: false)
        }
        return (pending, conflictIDs)
    }

    /// Synchronizes a cloud domain with its personal Space.
    /// Returns `true` when the local catalog changed, conflict state flipped,
    /// or pending upload flags cleared.
    @discardableResult
    func syncWithRemote(force: Bool = false) async throws -> Bool {
        guard case .cloud(let did, let replica, _, _) = backend else {
            return false
        }
        do {
            try await requireVaultUnlocked(for: did)
        } catch {
            lastRemoteCheckAt = Date()
            handleSyncError(error, pendingCount: 0)
            throw error
        }
        let config = configStore.loadConfig()
        if config.isPaused(accountDID: did) && !force {
            let local = try? await replica.readState()
            let pending = local?.pendingItemIDs ?? []
            let items = Self.makeTransferItems(from: local?.snapshot.catalog, pendingIDs: pending, state: .pending)
            try? recordStatus(
                state: .paused,
                pendingCount: pending.count,
                remoteRevision: local?.baseRevision,
                localGeneration: local?.snapshot.catalog.revision,
                transferItems: items
            )
            return false
        }
        if !force, let until = limitEnds() {
            let pending = (try? await replica.pendingItemIDs().count) ?? 0
            if configStore.loadStatus(for: domainID)?.pendingChangesCount != pending {
                handleSyncError(DriveError.paused(until: until), pendingCount: pending)
            }
            return false
        }

        let beforeState = try await replica.readState()
        let beforeSnap = beforeState?.snapshot
        let pendingBefore = beforeState?.pendingItemIDs ?? []
        let pendingItemsBefore = Self.makeTransferItems(from: beforeSnap?.catalog, pendingIDs: pendingBefore, state: .pending)
        let remote: any DriveStorage
        let generation: UInt64
        do {
            (remote, generation) = try await resolveRemoteStorage()
        } catch {
            lastRemoteCheckAt = Date()
            handleSyncError(error, pendingCount: pendingBefore.count, pendingItems: pendingItemsBefore)
            if Self.canWait(error) {
                return false
            }
            throw mapToFileProviderError(error)
        }

        do {
            return try await executeSyncPass(
                did: did,
                replica: replica,
                remote: remote,
                force: force,
                beforeState: beforeState,
                pendingItemsBefore: pendingItemsBefore
            )
        } catch DriveError.offlineConflict {
            throw DriveError.offlineConflict
        } catch {
            if DriveSharedAuthClient.isAuthError(error) {
                let refreshed: any DriveStorage
                do {
                    refreshed = try await refreshRemoteStorageAfterAuthError(failedGeneration: generation)
                } catch {
                    lastRemoteCheckAt = Date()
                    handleSyncError(error, pendingCount: pendingBefore.count, pendingItems: pendingItemsBefore)
                    if Self.canWait(error) {
                        return false
                    }
                    throw error
                }
                do {
                    return try await executeSyncPass(
                        did: did,
                        replica: replica,
                        remote: refreshed,
                        force: force,
                        beforeState: beforeState,
                        pendingItemsBefore: pendingItemsBefore
                    )
                } catch DriveError.offlineConflict {
                    throw DriveError.offlineConflict
                } catch {
                    if DriveSharedAuthClient.isAuthError(error) || (error as? DriveError) == .vaultLocked || { if case DriveError.paused = error { return true }; return false }() {
                        await invalidateRemoteStorage()
                    }
                    lastRemoteCheckAt = Date()
                    handleSyncError(error, pendingCount: pendingBefore.count, pendingItems: pendingItemsBefore)
                    if Self.canWait(error) {
                        return false
                    }
                    throw error
                }
            }
            if (error as? DriveError) == .vaultLocked || { if case DriveError.paused = error { return true }; return false }() {
                await invalidateRemoteStorage()
            }
            lastRemoteCheckAt = Date()
            handleSyncError(error, pendingCount: pendingBefore.count, pendingItems: pendingItemsBefore)
            if Self.canWait(error) {
                return false
            }
            throw error
        }
    }

    private func executeSyncPass(
        did: String,
        replica: DriveReplica,
        remote: any DriveStorage,
        force: Bool,
        beforeState: DriveReplica.ReadState?,
        pendingItemsBefore: [DriveDomainTransferItem]
    ) async throws -> Bool {
        let beforeSnap = beforeState?.snapshot
        let pendingBefore = beforeState?.pendingItemIDs ?? []
        let beforeBaseRev = beforeState?.baseRevision
        let savedCheckpoint: DriveRemoteCommitCheckpoint?
        if !force,
           let beforeBaseRev,
           let stored = beforeState?.remoteCheckpoint,
           stored.revision == beforeBaseRev {
            savedCheckpoint = stored
        } else {
            savedCheckpoint = nil
        }

        func runSync() async throws -> Bool {
            // Cheap head check: skip catalog block download when remote revision is unchanged and nothing is pending.
            if !force, let beforeSnap, !beforeSnap.status.pending, let cloud = remote as? any DriveCloudStorage {
                let remoteRev = try await cloud.latestRevision()
                let baseRev = try await replica.baseRevision()
                lastRemoteCheckAt = Date()
                if let baseRev, remoteRev == baseRev {
                    if let space = cloud as? SpaceDriveStorage,
                       let updatedCheckpoint = await space.activeSyncPassCheckpoint(),
                       updatedCheckpoint.revision == baseRev,
                       updatedCheckpoint != savedCheckpoint {
                        try? await replica.recordRemoteCheckpoint(updatedCheckpoint, waitForLock: .seconds(5))
                    }
                    let conflictIDs = beforeSnap.status.catalogConflictIDs(in: beforeSnap.catalog)
                    let conflictsChanged = (try? await stateStore.setConflictItemIDs(conflictIDs)) ?? false
                    if beforeSnap.status.hasConflicts {
                        let conflictItems = Self.makeTransferItems(
                            from: beforeSnap.catalog,
                            pendingIDs: conflictIDs,
                            state: .conflict,
                            errorMessage: DriveError.offlineConflict.localizedDescription
                        )
                        try? recordStatus(
                            state: .conflict,
                            lastCheckedAt: Date(),
                            pendingCount: beforeSnap.status.conflicts.count,
                            remoteRevision: remoteRev,
                            localGeneration: beforeSnap.catalog.revision,
                            lastError: DriveError.offlineConflict.localizedDescription,
                            transferItems: conflictItems
                        )
                    } else {
                        let recentSynced = configStore.loadStatus(for: domainID)?.transferItems.filter { $0.state == .synced } ?? []
                        try? recordStatus(
                            state: .upToDate,
                            lastCheckedAt: Date(),
                            pendingCount: 0,
                            remoteRevision: remoteRev,
                            localGeneration: beforeSnap.catalog.revision,
                            lastError: nil,
                            transferItems: recentSynced
                        )
                    }
                    if conflictsChanged { onNotifyChange(domainID, true) }
                    return conflictsChanged
                }
            }

            let activeItems = Self.makeTransferItems(from: beforeSnap?.catalog, pendingIDs: pendingBefore, state: .transferring)
            try? recordStatus(
                state: .syncing,
                lastCheckedAt: Date(),
                pendingCount: pendingBefore.count,
                remoteRevision: beforeBaseRev,
                localGeneration: beforeSnap?.catalog.revision,
                transferItems: activeItems
            )

            let existingMode = beforeState?.syncMode ?? .onDemand
            do {
                let result = try await replica.sync(
                    with: remote,
                    owner: replica.ownerKey,
                    enable: beforeSnap == nil,
                    downloadAllBlocks: existingMode == .fullOffline,
                    waitForLock: .seconds(10)
                )
                lastRemoteCheckAt = Date()
                let conflictIDs = result.status.catalogConflictIDs(in: result.catalog)
                let conflictsChanged = (try? await stateStore.setConflictItemIDs(conflictIDs)) ?? false
                let catalogChanged = beforeSnap?.catalog.revision != result.catalog.revision
                    || beforeSnap?.catalog.items != result.catalog.items
                let afterState = try? await replica.readState()
                let pendingAfter = afterState?.pendingItemIDs ?? []
                let pendingCleared = !pendingBefore.isEmpty && pendingAfter.isEmpty
                if pendingCleared && !catalogChanged && !conflictsChanged {
                    try? await stateStore.bumpStateVersion()
                }
                if result.status.hasConflicts {
                    let conflictItems = Self.makeTransferItems(
                        from: result.catalog,
                        pendingIDs: conflictIDs,
                        state: .conflict,
                        errorMessage: DriveError.offlineConflict.localizedDescription
                    )
                    try? recordStatus(
                        state: .conflict,
                        lastCheckedAt: Date(),
                        lastSyncedAt: result.status.lastSync,
                        pendingCount: result.status.conflicts.count,
                        remoteRevision: afterState?.baseRevision,
                        localGeneration: result.catalog.revision,
                        lastError: DriveError.offlineConflict.localizedDescription,
                        transferItems: conflictItems
                    )
                } else {
                    let syncedItems = Self.makeTransferItems(
                        from: result.catalog,
                        pendingIDs: pendingBefore,
                        state: .synced,
                        limit: min(5, DriveDomainSyncStatus.maxSerializedTransferItems)
                    )
                    try? recordStatus(
                        state: .upToDate,
                        lastCheckedAt: Date(),
                        lastSyncedAt: result.status.lastSync,
                        pendingCount: pendingAfter.count,
                        remoteRevision: afterState?.baseRevision,
                        localGeneration: result.catalog.revision,
                        lastError: nil,
                        transferItems: syncedItems
                    )
                }
                let shouldNotify = catalogChanged || conflictsChanged || pendingCleared
                if shouldNotify {
                    onNotifyChange(domainID, true)
                }
                return shouldNotify
            } catch DriveError.offlineConflict {
                lastRemoteCheckAt = Date()
                let conflictItems = Self.makeTransferItems(
                    from: beforeSnap?.catalog,
                    pendingIDs: pendingBefore,
                    state: .conflict,
                    errorMessage: DriveError.offlineConflict.localizedDescription
                )
                try? recordStatus(
                    state: .conflict,
                    lastCheckedAt: Date(),
                    pendingCount: pendingBefore.count,
                    remoteRevision: beforeBaseRev,
                    localGeneration: beforeSnap?.catalog.revision,
                    lastError: DriveError.offlineConflict.localizedDescription,
                    transferItems: conflictItems
                )
                throw DriveError.offlineConflict
            }
        }

        if let space = remote as? SpaceDriveStorage {
            return try await space.withSyncPass(checkpoint: savedCheckpoint) {
                try await runSync()
            }.value
        }
        return try await runSync()
    }

    /// The status says enough, and the next sync tries again.
    private static func canWait(_ error: Error) -> Bool {
        if case DriveError.paused = error { return true }
        return DriveSharedAuthClient.isNetworkUnreachableError(error)
    }

    private func handleSyncError(_ error: Error, pendingCount: Int, pendingItems: [DriveDomainTransferItem] = []) {
        let failedItems = pendingItems.map { item in
            var copy = item
            copy.state = Self.canWait(error) ? .pending : .failed
            copy.errorMessage = Self.canWait(error) ? nil : error.localizedDescription
            return copy
        }
        if let driveError = error as? DriveError, driveError == .vaultLocked {
            try? recordStatus(state: .vaultLocked, lastCheckedAt: Date(), pendingCount: pendingCount, lastError: error.localizedDescription, transferItems: failedItems)
        } else if case DriveError.paused(let until) = error {
            try? recordStatus(state: .limited, lastCheckedAt: Date(), pendingCount: pendingCount, lastError: error.localizedDescription, resumesAt: until, transferItems: failedItems)
        } else if DriveSharedAuthClient.isAuthError(error) {
            try? recordStatus(state: .authRequired, lastCheckedAt: Date(), pendingCount: pendingCount, lastError: error.localizedDescription, transferItems: failedItems)
        } else if DriveSharedAuthClient.isNetworkUnreachableError(error) {
            try? recordStatus(state: pendingCount > 0 ? .pendingUpload : .offline, lastCheckedAt: Date(), pendingCount: pendingCount, lastError: nil, transferItems: failedItems)
        } else if let driveError = error as? DriveError, driveError == .syncInProgress {
            return
        } else {
            try? recordStatus(state: .error, lastCheckedAt: Date(), pendingCount: pendingCount, lastError: error.localizedDescription, transferItems: failedItems)
        }
    }

    func mapToFileProviderError(_ error: Error) -> Error {
        if let fp = error as? NSFileProviderError { return fp }
        if (error as NSError).domain == NSFileProviderErrorDomain { return error }
        if DriveSharedAuthClient.isAuthError(error) {
            return NSFileProviderError(.notAuthenticated)
        }
        if DriveSharedAuthClient.isNetworkUnreachableError(error) {
            return NSFileProviderError(.serverUnreachable)
        }
        if let driveError = error as? DriveError {
            switch driveError {
            case .missing: return NSFileProviderError(.noSuchItem)
            case .duplicateName: return NSFileProviderError(.filenameCollision)
            case .invalidName: return CocoaError(.fileWriteInvalidFileName)
            case .offline, .paused: return NSFileProviderError(.serverUnreachable)
            case .offlineConflict, .conflict: return NSFileProviderError(.cannotSynchronize)
            case .unsupportedFile: return NSFileProviderError(.excludedFromSync)
            case .disconnected, .accountChanged, .vaultLocked: return NSFileProviderError(.notAuthenticated)
            default: return NSFileProviderError(.cannotSynchronize)
            }
        }
        if let keychainError = error as? DriveKeychainError {
            switch keychainError {
            case .locked, .authenticationFailed:
                return NSFileProviderError(.notAuthenticated)
            case .entitlementMissing, .invalidPayload, .unexpectedStatus:
                return NSFileProviderError(.cannotSynchronize)
            }
        }
        return error
    }
}
