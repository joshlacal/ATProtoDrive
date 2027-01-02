import CoreGraphics
import Darwin
import FileProvider
import Foundation
import ImageIO
#if canImport(QuickLookThumbnailing)
import QuickLookThumbnailing
#endif
import UniformTypeIdentifiers
import DriveCore

private struct ProgressBox: @unchecked Sendable {
    let value: Progress
}

private struct SendableRefBox<Value>: @unchecked Sendable {
    let value: Value
}

private final class DriveThumbnailCache: @unchecked Sendable {
    private let cache: NSCache<NSString, NSData>

    init(countLimit: Int = 128, totalCostLimit: Int = 16 * 1024 * 1024) {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        self.cache = cache
    }

    func data(forKey key: String) -> Data? {
        cache.object(forKey: key as NSString).map { Data(referencing: $0) }
    }

    func setData(_ data: Data, forKey key: String) {
        cache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
    }

    func clear() {
        cache.removeAllObjects()
    }
}

#if canImport(QuickLookThumbnailing)
private final class QuickLookCancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var continuation: CheckedContinuation<Data?, Never>?
    private var timeoutTask: Task<Void, Never>?

    func install(
        continuation: CheckedContinuation<Data?, Never>,
        timeoutTask: Task<Void, Never>
    ) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            timeoutTask.cancel()
            continuation.resume(returning: nil)
            return false
        }
        self.continuation = continuation
        self.timeoutTask = timeoutTask
        lock.unlock()
        return true
    }

    func finish(returning value: Data?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let timer = timeoutTask
        timeoutTask = nil
        lock.unlock()
        timer?.cancel()
        cont?.resume(returning: value)
    }

    func cancel(request: QLThumbnailGenerator.Request) {
        lock.lock()
        cancelled = true
        let cont = continuation
        continuation = nil
        let timer = timeoutTask
        timeoutTask = nil
        lock.unlock()
        timer?.cancel()
        QLThumbnailGenerator.shared.cancel(request)
        cont?.resume(returning: nil)
    }
}
#endif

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
    let applyQuarantine: DriveQuarantine.Applier
    let onNotifyChange: @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void
    let onOpenURL: @Sendable (URL) async -> Bool
    let onCopyString: @Sendable (String) async -> Bool

    private var lastRemoteCheckAt: Date?
    private let minRemoteCheckInterval: TimeInterval = 15
    private var cachedRemoteStorage: (any DriveStorage)?
    private var remoteStorageGeneration: UInt64 = 0
    private var remoteStorageLoadTask: Task<any DriveStorage, Error>?
    private var backgroundSyncTask: Task<Void, Never>?
    private var backgroundSyncNeedsAnotherPass = false
    private var backgroundSyncForcePending = false
    private(set) var activeUploadingItemIDs: Set<UUID> = []
    private var coalescedWorkingSetSignalTask: Task<Void, Never>?
    private let workingSetSignalCoalesceDelay: Duration
    private let thumbnailCache = DriveThumbnailCache()
    private static let supportedImageTypes: Set<String> = [
        UTType.png.identifier,
        UTType.jpeg.identifier,
        UTType.heic.identifier,
        UTType.heif.identifier,
        UTType.webP.identifier,
        UTType.gif.identifier,
        UTType.tiff.identifier,
        UTType.bmp.identifier,
    ]
    private static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tif", "tiff",
        "bmp", "avif", "ico", "icns", "jp2", "psd", "dng", "cr2", "nef", "arw",
    ]
    private static let supportedQuickLookExtensions: Set<String> = [
        "svg", "mp4", "mov", "m4v", "mkv", "webm", "avi",
        "docx", "doc", "xlsx", "xls", "pptx", "ppt",
        "pages", "numbers", "key", "odt", "ods", "odp",
        "epub", "md", "markdown", "rtf", "html", "htm", "txt",
    ]
    private static let maxThumbnailInputBytes = 16 * 1024 * 1024
    private static let maxQuickLookThumbnailInputBytes = 64 * 1024 * 1024

    init(
        domainID: String,
        displayName: String,
        backend: Backend,
        stateStore: DriveDomainStateStore,
        configStore: DriveSharedConfigStore,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        applyQuarantine: @escaping DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
        workingSetSignalCoalesceDelay: Duration = .milliseconds(150),
        onNotifyChange: @escaping @Sendable (_ domainID: String, _ signalWorkingSet: Bool) -> Void = { _, _ in },
        onOpenURL: @escaping @Sendable (URL) async -> Bool = { _ in false },
        onCopyString: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) {
        self.domainID = domainID
        self.displayName = displayName
        self.backend = backend
        self.stateStore = stateStore
        self.configStore = configStore
        self.vaultStore = vaultStore
        self.applyQuarantine = applyQuarantine
        self.workingSetSignalCoalesceDelay = workingSetSignalCoalesceDelay
        self.onNotifyChange = onNotifyChange
        self.onOpenURL = onOpenURL
        self.onCopyString = onCopyString
    }

    var accountDID: String? {
        if case .cloud(let did, _, _, _) = backend { return did }
        return nil
    }

    nonisolated var trustOrigin: DriveTrustOrigin {
        switch backend {
        case .local:
            return .localPersonal
        case .cloud(_, let replica, _, _):
            return replica.ownerKey.hasPrefix("team|") ? .teamSharedDrive : .cloudFileProvider
        }
    }

    var isCloudDomain: Bool {
        if case .cloud = backend { return true }
        return false
    }

    var teamSpaceURI: String? {
        if case .cloud(_, let replica, _, _) = backend,
           replica.ownerKey.hasPrefix("team|") {
            return String(replica.ownerKey.dropFirst("team|".count))
        }
        return nil
    }

    func clearThumbnailCache() {
        thumbnailCache.clear()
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
        #if os(iOS)
        guard !accountDID.isEmpty, DriveSharedContainer.mobileRoot != nil,
              configStore.personalAccount(for: domainID) == accountDID
        else {
            thumbnailCache.clear()
            await invalidateRemoteStorage()
            throw NSFileProviderError(.notAuthenticated)
        }
        let spaceURI: String
        do {
            spaceURI = try DriveDomainDescriptor.unlockedSpace(for: accountDID, vault: vaultStore)
        } catch {
            thumbnailCache.clear()
            await invalidateRemoteStorage()
            throw error
        }
        #else
        guard let spaceURI = vaultSpaceURI(for: accountDID) else {
            return
        }
        #endif
        do {
            try vaultStore.requireNotLocked(for: spaceURI)
        } catch {
            SpaceVaultLockRegistry.shared.lockSpace(spaceURI)
            thumbnailCache.clear()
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
                        owner: replica.ownerKey,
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
        case .cloud(let did, let replica, _, _):
            #if os(iOS)
            try await requireVaultUnlocked(for: did)
            #endif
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
        try configStore.updateStatus(for: domainID) { existing in
            DriveDomainSyncStatus(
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
        }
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

    // MARK: - Item Construction Context

    private struct ItemBuildContext {
        let hiddenIDs: Set<UUID>
        let pinnedIDs: Set<UUID>
        let badgedConflictIDs: Set<UUID>
        let downloadedIDs: Set<UUID>?
        let hierarchy: DriveCatalogHierarchy?
        let canEvictInDomain: Bool
        let domainPendingUploadError: (any Error)?
        let domainDownloadError: (any Error)?
    }

    private func domainStatusErrors() -> (uploading: (any Error)?, downloading: (any Error)?) {
        guard isCloudDomain, let status = configStore.loadStatus(for: domainID) else {
            return (nil, nil)
        }
        switch status.state {
        case .vaultLocked:
            let err = NSFileProviderError(
                .notAuthenticated,
                userInfo: [
                    NSLocalizedDescriptionKey: DriveError.vaultLocked.localizedDescription,
                ]
            )
            return (err, err)
        case .authRequired:
            let err = NSFileProviderError(
                .notAuthenticated,
                userInfo: [
                    NSLocalizedDescriptionKey: status.lastError ?? DriveSyncAuthError.authenticationRequired.localizedDescription,
                ]
            )
            return (err, err)
        case .limited:
            let err = NSFileProviderError(
                .serverUnreachable,
                userInfo: [
                    NSLocalizedDescriptionKey: status.lastError ?? "Account server rate limit reached. Sync will resume automatically.",
                ]
            )
            return (err, nil)
        case .error:
            if let message = status.lastError, !message.isEmpty {
                let err = NSFileProviderError(
                    .cannotSynchronize,
                    userInfo: [NSLocalizedDescriptionKey: message]
                )
                return (err, nil)
            }
            return (nil, nil)
        default:
            return (nil, nil)
        }
    }

    private func makeItemBuildContext(
        snapshot: (catalog: DriveCatalog, pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>),
        includeAvailabilityMap: Bool,
        precomputedHiddenIDs: Set<UUID>? = nil,
        precomputedPinnedIDs: Set<UUID>? = nil
    ) async throws -> ItemBuildContext {
        let hiddenIDs: Set<UUID>
        if let precomputedHiddenIDs {
            hiddenIDs = precomputedHiddenIDs
        } else {
            hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        }
        let pinnedIDs: Set<UUID>
        if let precomputedPinnedIDs {
            pinnedIDs = precomputedPinnedIDs
        } else {
            pinnedIDs = try await stateStore.prunePinned(against: snapshot.catalog)
        }
        let badgedConflictIDs = DriveFileProviderItem.conflictBadgedIDs(
            in: snapshot.catalog,
            conflictItemIDs: snapshot.conflictItemIDs
        )
        let hierarchy: DriveCatalogHierarchy? = includeAvailabilityMap ? DriveCatalogHierarchy(catalog: snapshot.catalog) : nil
        let downloadedIDs: Set<UUID>?
        let canEvictInDomain: Bool
        if case .cloud(_, let replica, _, _) = backend {
            if let hierarchy {
                downloadedIDs = await replica.offlineItemAvailability(for: snapshot.catalog, hierarchy: hierarchy)
            } else {
                downloadedIDs = nil
            }
            let isLegacy = (try? await replica.copiesCurrentDrive()) ?? true
            canEvictInDomain = !isLegacy
        } else {
            downloadedIDs = nil
            canEvictInDomain = false
        }
        let errors = domainStatusErrors()
        return ItemBuildContext(
            hiddenIDs: hiddenIDs,
            pinnedIDs: pinnedIDs,
            badgedConflictIDs: badgedConflictIDs,
            downloadedIDs: downloadedIDs,
            hierarchy: hierarchy,
            canEvictInDomain: canEvictInDomain,
            domainPendingUploadError: errors.uploading,
            domainDownloadError: errors.downloading
        )
    }

    private func isLocallyDownloaded(item: DriveItem, in catalog: DriveCatalog, context: ItemBuildContext) async -> Bool {
        guard case .cloud(_, let replica, _, _) = backend else {
            return true
        }
        if let map = context.downloadedIDs {
            return map.contains(item.id)
        }
        if item.isFolder {
            let hierarchy = context.hierarchy ?? DriveCatalogHierarchy(catalog: catalog)
            let descendantFiles = hierarchy.activeDescendantFiles(of: item.id)
            return await replica.areAllAvailableOffline(descendantFiles)
        }
        guard let current = item.current, current.size > 0 else { return true }
        return await replica.contains(current)
    }

    private func uploadingError(
        for itemID: UUID,
        isPendingUpload: Bool,
        conflictItemIDs: Set<UUID>,
        context: ItemBuildContext
    ) -> (any Error)? {
        if conflictItemIDs.contains(itemID) {
            return nil // DriveFileProviderItem attaches the standard conflict error automatically.
        }
        if isPendingUpload {
            return context.domainPendingUploadError
        }
        return nil
    }

    private func makeFileProviderItem(
        item: DriveItem,
        snapshot: (catalog: DriveCatalog, pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>),
        context: ItemBuildContext,
        childItemCount: Int? = nil,
        downloadedOverride: Bool? = nil
    ) async -> DriveFileProviderItem {
        let isPending = snapshot.pendingIDs.contains(item.id)
        let isDownloaded: Bool
        if let downloadedOverride {
            isDownloaded = downloadedOverride
        } else {
            isDownloaded = await isLocallyDownloaded(item: item, in: snapshot.catalog, context: context)
        }
        let uploadErr = uploadingError(
            for: item.id,
            isPendingUpload: isPending,
            conflictItemIDs: snapshot.conflictItemIDs,
            context: context
        )
        let downloadErr = (!isDownloaded && isCloudDomain) ? context.domainDownloadError : nil
        return DriveFileProviderItem(
            item: item,
            catalog: snapshot.catalog,
            isPendingUpload: isPending,
            conflictItemIDs: snapshot.conflictItemIDs,
            badgedConflictIDs: context.badgedConflictIDs,
            hiddenIDs: context.hiddenIDs,
            childItemCount: childItemCount,
            isUploading: activeUploadingItemIDs.contains(item.id),
            isCloudDomain: isCloudDomain,
            isTeamDrive: teamSpaceURI != nil,
            currentAccountDID: accountDID,
            isDownloadedLocally: isDownloaded,
            isPinnedOffline: context.pinnedIDs.contains(item.id),
            canEvictLocally: context.canEvictInDomain,
            uploadingError: uploadErr,
            downloadingError: downloadErr
        )
    }

    // MARK: - Item Lookup

    func item(for identifier: NSFileProviderItemIdentifier) async throws -> ItemBox {
        #if os(iOS)
        if case .cloud(let did, _, _, _) = backend { try await requireVaultUnlocked(for: did) }
        #endif
        if identifier == .rootContainer { return ItemBox(value: DriveRootFileProviderItem(displayName: displayName)) }
        if identifier == .trashContainer { return ItemBox(value: DriveTrashFileProviderItem()) }
        guard let uuid = UUID(uuidString: identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let snapshot = try await loadLocalSnapshot()
        let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: false)
        guard let item = snapshot.catalog.items[uuid],
              !stateStore.isHidden(item: item, hiddenIDs: context.hiddenIDs, in: snapshot.catalog)
        else {
            throw NSFileProviderError(.noSuchItem)
        }
        let fpItem = await makeFileProviderItem(item: item, snapshot: snapshot, context: context)
        return ItemBox(value: fpItem)
    }

    // MARK: - Enumeration & Incremental Changes

    private func buildStamps(
        catalog: DriveCatalog,
        pendingIDs: Set<UUID>,
        conflictItemIDs: Set<UUID>,
        context: ItemBuildContext
    ) -> [UUID: DriveItemStamp] {
        var stamps: [UUID: DriveItemStamp] = [:]
        stamps.reserveCapacity(catalog.items.count)
        let isTeam = teamSpaceURI != nil
        let did = accountDID
        for item in catalog.items.values {
            if stateStore.isHidden(item: item, hiddenIDs: context.hiddenIDs, in: catalog) { continue }
            let isPending = pendingIDs.contains(item.id)
            let uploadErr = uploadingError(
                for: item.id,
                isPendingUpload: isPending,
                conflictItemIDs: conflictItemIDs,
                context: context
            )
            stamps[item.id] = DriveFileProviderItem.makeStamp(
                item: item,
                catalog: catalog,
                isPendingUpload: isPending,
                conflictItemIDs: conflictItemIDs,
                badgedConflictIDs: context.badgedConflictIDs,
                isUploading: activeUploadingItemIDs.contains(item.id),
                isDownloadedLocally: context.downloadedIDs?.contains(item.id) ?? true,
                isPinnedOffline: context.pinnedIDs.contains(item.id),
                isTeamDrive: isTeam,
                currentAccountDID: did,
                uploadingError: uploadErr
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
        container: NSFileProviderItemIdentifier,
        hierarchy: DriveCatalogHierarchy? = nil
    ) -> Bool {
        if stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: catalog) {
            return false
        }
        let parentRawID = DriveFileProviderItem.parentItemIdentifier(for: item).rawValue
        switch container {
        case .workingSet:
            return true
        case .rootContainer:
            let isTrashed = hierarchy?.isTrashed(item) ?? (item.trashedAt != nil || catalog.ancestors(of: item).contains { $0.trashedAt != nil })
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
        try Task.checkCancellation()
        let snapshot = try await loadLocalSnapshot()
        scheduleBackgroundRefreshIfStale()
        let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: true)

        if container != .rootContainer && container != .trashContainer && container != .workingSet {
            guard let folderUUID = UUID(uuidString: container.rawValue),
                  let folder = snapshot.catalog.items[folderUUID],
                  folder.isFolder,
                  !stateStore.isHidden(item: folder, hiddenIDs: context.hiddenIDs, in: snapshot.catalog)
            else {
                throw NSFileProviderError(.noSuchItem)
            }
        }

        let anchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)
        let hasExistingSnapshot = await stateStore.hasSnapshot(
            forGeneration: snapshot.catalog.revision,
            stateVersion: anchor.stateVersion
        )
        let stamps: [UUID: DriveItemStamp]?
        if !hasExistingSnapshot {
            let built = buildStamps(
                catalog: snapshot.catalog,
                pendingIDs: snapshot.pendingIDs,
                conflictItemIDs: snapshot.conflictItemIDs,
                context: context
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
                matches = matchesContainer(
                    item: item,
                    catalog: snapshot.catalog,
                    hiddenIDs: context.hiddenIDs,
                    container: container,
                    hierarchy: context.hierarchy
                )
            }
            guard matches else { continue }
            let depth = item.trashedAt != nil ? 0 : (context.hierarchy?.ancestors(of: item).count ?? snapshot.catalog.ancestors(of: item).count)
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
            ? DriveFileProviderItem.directChildCounts(in: snapshot.catalog, hiddenIDs: context.hiddenIDs)
            : [:]
        var items: [NSFileProviderItem] = []
        items.reserveCapacity(slice.count)
        for pair in slice {
            let downloaded = context.downloadedIDs?.contains(pair.item.id) ?? true
            let fpItem = await makeFileProviderItem(
                item: pair.item,
                snapshot: snapshot,
                context: context,
                childItemCount: pair.item.isFolder ? (childCounts[pair.item.id] ?? 0) : nil,
                downloadedOverride: downloaded
            )
            items.append(fpItem)
        }
        return EnumerationPage(items: items, nextOffset: nextOffset, syncAnchor: anchor)
    }

    func currentSyncAnchor() async throws -> DriveSyncAnchor {
        try Task.checkCancellation()
        let snapshot = try await loadLocalSnapshot()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        let pinnedIDs = try await stateStore.prunePinned(against: snapshot.catalog)
        let anchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)
        if await stateStore.hasSnapshot(forGeneration: snapshot.catalog.revision, stateVersion: anchor.stateVersion) {
            return anchor
        }
        let context = try await makeItemBuildContext(
            snapshot: snapshot,
            includeAvailabilityMap: isCloudDomain,
            precomputedHiddenIDs: hiddenIDs,
            precomputedPinnedIDs: pinnedIDs
        )
        let stamps = buildStamps(
            catalog: snapshot.catalog,
            pendingIDs: snapshot.pendingIDs,
            conflictItemIDs: snapshot.conflictItemIDs,
            context: context
        )
        try await stateStore.recordSnapshot(generation: snapshot.catalog.revision, stateVersion: anchor.stateVersion, items: stamps)
        return anchor
    }

    func enumerateChanges(
        container: NSFileProviderItemIdentifier,
        from anchor: DriveSyncAnchor
    ) async throws -> ChangeSet {
        try Task.checkCancellation()
        let snapshot = try await loadLocalSnapshot()
        scheduleBackgroundRefreshIfStale()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        let pinnedIDs = try await stateStore.prunePinned(against: snapshot.catalog)
        let nextAnchor = await stateStore.currentAnchor(generation: snapshot.catalog.revision)

        if anchor == nextAnchor {
            return ChangeSet(updated: [], deleted: [], nextAnchor: nextAnchor)
        }

        guard let previousStamps = await stateStore.snapshot(forGeneration: anchor.generation, stateVersion: anchor.stateVersion) else {
            throw NSFileProviderError(.syncAnchorExpired)
        }

        let context = try await makeItemBuildContext(
            snapshot: snapshot,
            includeAvailabilityMap: true,
            precomputedHiddenIDs: hiddenIDs,
            precomputedPinnedIDs: pinnedIDs
        )

        let currentStamps = buildStamps(
            catalog: snapshot.catalog,
            pendingIDs: snapshot.pendingIDs,
            conflictItemIDs: snapshot.conflictItemIDs,
            context: context
        )
        try await stateStore.recordSnapshot(generation: snapshot.catalog.revision, stateVersion: nextAnchor.stateVersion, items: currentStamps)

        var updatedEntries: [(depth: Int, item: DriveItem)] = []
        for (id, currentStamp) in currentStamps {
            guard matchesContainer(currentStamp, container: container) else { continue }
            let previousStamp = previousStamps[id]
            let wasInContainer = previousStamp.map { matchesContainer($0, container: container) } ?? false
            if !wasInContainer || previousStamp != currentStamp {
                if let item = snapshot.catalog.items[id] {
                    let depth = item.trashedAt != nil ? 0 : (context.hierarchy?.ancestors(of: item).count ?? snapshot.catalog.ancestors(of: item).count)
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
            ? DriveFileProviderItem.directChildCounts(in: snapshot.catalog, hiddenIDs: context.hiddenIDs)
            : [:]
        var updatedItems: [NSFileProviderItem] = []
        updatedItems.reserveCapacity(updatedEntries.count)
        for pair in updatedEntries {
            let downloaded = context.downloadedIDs?.contains(pair.item.id) ?? true
            let fpItem = await makeFileProviderItem(
                item: pair.item,
                snapshot: snapshot,
                context: context,
                childItemCount: pair.item.isFolder ? (childCounts[pair.item.id] ?? 0) : nil,
                downloadedOverride: downloaded
            )
            updatedItems.append(fpItem)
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
        try Task.checkCancellation()
        if progress.isCancelled { throw CancellationError() }
        guard let uuid = UUID(uuidString: identifier.rawValue) else {
            throw NSFileProviderError(.noSuchItem)
        }
        let snapshot = try await loadLocalSnapshot()
        let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: false)
        guard let item = snapshot.catalog.items[uuid],
              !item.isFolder,
              let version = item.current,
              !stateStore.isHidden(item: item, hiddenIDs: context.hiddenIDs, in: snapshot.catalog)
        else {
            throw NSFileProviderError(.noSuchItem)
        }

        if let requestedVersion, !requestedVersion.contentVersion.isEmpty {
            let currentContentVersion = DriveFileProviderItem.contentVersion(for: item)
            if requestedVersion.contentVersion != currentContentVersion {
                #if os(iOS)
                throw NSFileProviderError(.noSuchItem)
                #else
                throw NSFileProviderError(.versionNoLongerAvailable)
                #endif
            }
        }

        try DiskDriveStorage.makePrivateDirectory(destinationDirectory)
        let sanitizedExt = String(
            item.fileExtension.unicodeScalars
                .filter { CharacterSet.alphanumerics.contains($0) }
                .prefix(16)
        )
        let tempName = sanitizedExt.isEmpty
            ? "atd-fetch-\(UUID().uuidString)"
            : "atd-fetch-\(UUID().uuidString).\(sanitizedExt)"
        let tempURL = destinationDirectory.appendingPathComponent(tempName)
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var succeeded = false
        defer {
            try? handle.close()
            if !succeeded { try? FileManager.default.removeItem(at: tempURL) }
        }

        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: tempURL.path)
        #endif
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
                        try handle.seek(toOffset: offset)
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

        #if os(iOS)
        try Task.checkCancellation()
        if progress.isCancelled { throw CancellationError() }
        if case .cloud(let did, _, _, _) = backend { try await requireVaultUnlocked(for: did) }
        #endif
        try handle.close()
        try? FileManager.default.setAttributes([.modificationDate: version.date], ofItemAtPath: tempURL.path)
        try DriveQuarantine.applyIfRequired(for: trustOrigin, to: tempURL, applier: applyQuarantine)
        progress.completedUnitCount = progress.totalUnitCount
        succeeded = true

        let fpItem = await makeFileProviderItem(
            item: item,
            snapshot: snapshot,
            context: context,
            downloadedOverride: true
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
            let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: false)
            if let existing = snapshot.catalog.items[existingID],
               !stateStore.isHidden(item: existing, hiddenIDs: context.hiddenIDs, in: snapshot.catalog) {
                return await makeFileProviderItem(item: existing, snapshot: snapshot, context: context)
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
            let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: false)
            var draft = snapshot.catalog
            if let parentID {
                guard let parent = draft.items[parentID], parent.isFolder, !draft.isTrashed(parent) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let parentShared = DriveFileProviderItem.sharedState(
                    for: parent,
                    in: draft,
                    isTeamDrive: teamSpaceURI != nil,
                    currentAccountDID: accountDID
                )
                if parentShared.isReadOnly {
                    throw CocoaError(.fileWriteNoPermission)
                }
            }
            let nameKey = DriveFormat.nameKey(template.filename)
            if let colliding = draft.items.values.first(where: {
                $0.parent == parentID && $0.trashedAt == nil && DriveFormat.nameKey($0.name) == nameKey
            }) {
                if options.contains(.mayAlreadyExist) && colliding.isFolder == isFolder {
                    try await stateStore.rememberClientID(template.clientID, itemID: colliding.id)
                    return await makeFileProviderItem(item: colliding, snapshot: snapshot, context: context)
                }
                let collidingItem = await makeFileProviderItem(item: colliding, snapshot: snapshot, context: context)
                throw NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.filenameCollision.rawValue,
                    userInfo: [NSFileProviderErrorItemKey: collidingItem]
                )
            }

            let newID = UUID()
            let createdDate = template.creationDate ?? template.contentModificationDate ?? Date()
            let explicitModified = fields.contains(.contentModificationDate) ? template.contentModificationDate : nil
            let modifiedDate = explicitModified ?? staged?.modified ?? template.contentModificationDate ?? createdDate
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
                let postSnapshot = (catalog: next, pendingIDs: postState.pendingIDs, conflictItemIDs: postState.conflictItemIDs)
                let postContext = try await makeItemBuildContext(snapshot: postSnapshot, includeAvailabilityMap: false)
                return await makeFileProviderItem(
                    item: newItem,
                    snapshot: postSnapshot,
                    context: postContext,
                    downloadedOverride: true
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
            let context = try await makeItemBuildContext(snapshot: snapshot, includeAvailabilityMap: false)
            var draft = snapshot.catalog
            guard let existing = draft.items[uuid],
                  !stateStore.isHidden(item: existing, hiddenIDs: context.hiddenIDs, in: draft)
            else {
                throw NSFileProviderError(.noSuchItem)
            }

            let existingShared = DriveFileProviderItem.sharedState(
                for: existing,
                in: draft,
                isTeamDrive: teamSpaceURI != nil,
                currentAccountDID: accountDID
            )
            if existingShared.isReadOnly {
                throw CocoaError(.fileWriteNoPermission)
            }

            let targetParentIdentifier = changedFields.contains(.parentItemIdentifier)
                ? item.parentItemIdentifier
                : (existing.trashedAt != nil ? .trashContainer : (existing.parent.map { NSFileProviderItemIdentifier($0.uuidString.lowercased()) } ?? .rootContainer))
            let targetName = changedFields.contains(.filename) ? item.filename : existing.name
            let itemModified = item.contentModificationDate
            let explicitModified = changedFields.contains(.contentModificationDate) ? itemModified : nil
            let targetModified = explicitModified ?? staged?.modified ?? existing.modified

            var didTrash = false
            var didRestore = false

            if changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier == .trashContainer {
                if existing.trashedAt == nil && !draft.isTrashed(existing) {
                    try draft.trash([uuid])
                    didTrash = true
                }
            } else if existing.trashedAt != nil && changedFields.contains(.parentItemIdentifier) && item.parentItemIdentifier != .trashContainer {
                let destination = try parseParentID(targetParentIdentifier)
                if let destination, let destFolder = draft.items[destination] {
                    let destShared = DriveFileProviderItem.sharedState(
                        for: destFolder,
                        in: draft,
                        isTeamDrive: teamSpaceURI != nil,
                        currentAccountDID: accountDID
                    )
                    if destShared.isReadOnly {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
                do {
                    try draft.restoreFromTrash(uuid, to: destination, named: targetName, modified: targetModified)
                    didRestore = true
                } catch DriveError.duplicateName {
                    throw await collisionError(for: targetName, in: destination, excluding: uuid, snapshot: snapshot, context: context)
                } catch DriveError.invalidLocation {
                    throw NSFileProviderError(.noSuchItem)
                }
            } else if changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier) {
                if existing.trashedAt != nil {
                    try draft.renameTrashed(uuid, to: targetName, modified: targetModified)
                } else {
                    let destination = try parseParentID(targetParentIdentifier)
                    if let destination, let destFolder = draft.items[destination] {
                        let destShared = DriveFileProviderItem.sharedState(
                            for: destFolder,
                            in: draft,
                            isTeamDrive: teamSpaceURI != nil,
                            currentAccountDID: accountDID
                        )
                        if destShared.isReadOnly {
                            throw CocoaError(.fileWriteNoPermission)
                        }
                    }
                    do {
                        try draft.relocate(uuid, to: destination, named: targetName, modified: targetModified)
                    } catch DriveError.duplicateName {
                        throw await collisionError(for: targetName, in: destination, excluding: uuid, snapshot: snapshot, context: context)
                    } catch DriveError.invalidLocation {
                        throw NSFileProviderError(.noSuchItem)
                    }
                }
            }

            if let staged, !existing.isFolder, let currentItem = draft.items[uuid], !draft.isTrashed(currentItem) {
                let contentDate = explicitModified ?? staged.modified
                // A list that isn't on this Mac counts as a change, so this never asks the server.
                if let currentVer = currentItem.current, currentVer.size == staged.size,
                   let blocks = try? await localStorage().blocks(of: currentVer), blocks == staged.blocks {
                    // Identical content bytes: avoid appending a redundant version entry.
                    try draft.updateModified(uuid, to: contentDate)
                } else {
                    try draft.addVersion(
                        DriveVersion(date: contentDate, size: staged.size, blocks: staged.blocks),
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
                return await makeFileProviderItem(item: updatedItem, snapshot: snapshot, context: context)
            }

            let next = try draft.nextRevision()
            do {
                try await saveLocalCatalog(next, replacing: snapshot.catalog.revision)
                if didTrash || didRestore {
                    try await stateStore.clearHiddenTrash(id: uuid)
                }
                let postState = await scheduleBackgroundPushIfCloud()
                onNotifyChange(domainID, didTrash || didRestore)
                let postSnapshot = (catalog: next, pendingIDs: postState.pendingIDs, conflictItemIDs: postState.conflictItemIDs)
                let postContext = try await makeItemBuildContext(snapshot: postSnapshot, includeAvailabilityMap: false)
                return await makeFileProviderItem(
                    item: updatedItem,
                    snapshot: postSnapshot,
                    context: postContext,
                    downloadedOverride: staged != nil ? true : nil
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
        snapshot: (catalog: DriveCatalog, pendingIDs: Set<UUID>, conflictItemIDs: Set<UUID>),
        context: ItemBuildContext
    ) async -> Error {
        let key = DriveFormat.nameKey(name)
        if let colliding = snapshot.catalog.items.values.first(where: {
            $0.parent == parent && $0.trashedAt == nil && $0.id != id && DriveFormat.nameKey($0.name) == key
        }) {
            let fpItem = await makeFileProviderItem(item: colliding, snapshot: snapshot, context: context)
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

            if let effectiveTrashedAt = existing.trashedAt ?? draft.ancestors(of: existing).compactMap(\.trashedAt).first {
                // Non-destructive Trash invariant: hide from Finder Trash while keeping
                // the item recoverable inside ATProtoDrive.
                try await stateStore.hideInFinderTrash(id: uuid, trashedAt: effectiveTrashedAt)
                onNotifyChange(domainID, true)
                return
            }

            let existingShared = DriveFileProviderItem.sharedState(
                for: existing,
                in: draft,
                isTeamDrive: teamSpaceURI != nil,
                currentAccountDID: accountDID
            )
            if existingShared.isReadOnly {
                throw CocoaError(.fileWriteNoPermission)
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

    private enum ThumbnailKind {
        case image
        case pdf
        case quickLook
    }

    private static func normalizedMaxPixel(for requestedSize: CGSize) -> Int {
        let raw = max(requestedSize.width, requestedSize.height)
        guard raw.isFinite, raw > 0 else { return 256 }
        return max(32, min(1024, Int(raw.rounded())))
    }

    private static func thumbnailKind(for item: DriveItem) -> ThumbnailKind? {
        let ext = item.fileExtension
        let type = item.contentType
        if type.conforms(to: .pdf) || ext == "pdf" {
            return .pdf
        }
        if type == .svg || ext == "svg" {
            return .quickLook
        }
        if supportedImageTypes.contains(type.identifier)
            || supportedImageExtensions.contains(ext)
            || type.conforms(to: .image) {
            return .image
        }
        if supportedQuickLookExtensions.contains(ext)
            || type.conforms(to: .movie)
            || type.conforms(to: .audiovisualContent)
            || type.conforms(to: .rtf)
            || type.conforms(to: .rtfd)
            || type.conforms(to: .html)
            || type.conforms(to: .spreadsheet)
            || type.conforms(to: .presentation)
            || type.conforms(to: .plainText) {
            return .quickLook
        }
        return nil
    }

    func fetchThumbnail(for identifier: NSFileProviderItemIdentifier, requestedSize: CGSize) async throws -> Data? {
        try Task.checkCancellation()
        guard let uuid = UUID(uuidString: identifier.rawValue) else { return nil }
        let snapshot = try await loadLocalSnapshot()
        let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
        guard let item = snapshot.catalog.items[uuid],
              !item.isFolder,
              !stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: snapshot.catalog),
              let version = item.current,
              version.size > 0,
              let kind = Self.thumbnailKind(for: item)
        else { return nil }

        let sizeLimit = (kind == .quickLook) ? Self.maxQuickLookThumbnailInputBytes : Self.maxThumbnailInputBytes
        guard version.size <= sizeLimit else { return nil }

        let maxPixel = Self.normalizedMaxPixel(for: requestedSize)
        let cacheKey = "\(version.id.uuidString.lowercased()):\(maxPixel)"
        if let cached = thumbnailCache.data(forKey: cacheKey) {
            return cached
        }

        if case .cloud(_, let replica, _, _) = backend {
            let isLocallyCached = await replica.contains(version)
            if kind == .quickLook && !isLocallyCached {
                // Never trigger surprise cloud downloads for large documents/videos just for thumbnails.
                return nil
            }
            // Finder asks for many of these at once, so uncached items wait for the server's limit to end.
            if limitEnds() != nil && !isLocallyCached {
                throw NSFileProviderError(.serverUnreachable)
            }
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-thumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fetched = try await fetchContents(for: identifier, destinationDirectory: tempDir)
        try Task.checkCancellation()

        let rendered: Data?
        let fileURL = fetched.url
        switch kind {
        case .image:
            let direct = await Task.detached(priority: .utility) {
                Self.renderImageThumbnail(from: fileURL, maxPixel: maxPixel)
            }.value
            try Task.checkCancellation()
            if let direct {
                rendered = direct
            } else {
                rendered = await Self.renderQuickLookThumbnail(from: fileURL, maxPixel: maxPixel)
            }
        case .pdf:
            rendered = await Task.detached(priority: .utility) {
                Self.renderPDFThumbnail(from: fileURL, maxPixel: maxPixel)
            }.value
        case .quickLook:
            rendered = await Self.renderQuickLookThumbnail(from: fileURL, maxPixel: maxPixel)
        }
        try Task.checkCancellation()

        if let rendered {
            thumbnailCache.setData(rendered, forKey: cacheKey)
        }
        return rendered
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

    nonisolated private static func renderImageThumbnail(from url: URL, maxPixel: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return encodePNG(image)
    }

    nonisolated private static func renderPDFThumbnail(from url: URL, maxPixel: Int) -> Data? {
        guard let document = CGPDFDocument(url as CFURL),
              let page = document.page(at: 1)
        else { return nil }

        var box = page.getBoxRect(.cropBox)
        if box.isEmpty || box.width <= 0 || box.height <= 0 {
            box = page.getBoxRect(.mediaBox)
        }
        guard !box.isEmpty, box.width > 0, box.height > 0 else { return nil }

        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let rotatedSize = (rotation == 90 || rotation == 270)
            ? CGSize(width: box.height, height: box.width)
            : box.size
        let longestSide = max(rotatedSize.width, rotatedSize.height)
        guard longestSide > 0 else { return nil }

        let scale = CGFloat(maxPixel) / longestSide
        let pixelWidth = max(1, Int((rotatedSize.width * scale).rounded()))
        let pixelHeight = max(1, Int((rotatedSize.height * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let targetRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(targetRect)
        context.interpolationQuality = .high
        let transform = page.getDrawingTransform(.cropBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
        context.concatenate(transform)
        context.drawPDFPage(page)

        guard let image = context.makeImage() else { return nil }
        return encodePNG(image)
    }

    nonisolated private static func renderQuickLookThumbnail(from url: URL, maxPixel: Int) async -> Data? {
        #if canImport(QuickLookThumbnailing)
        if Task.isCancelled { return nil }
        let requestBox = SendableRefBox(value: QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixel, height: maxPixel),
            scale: 1.0,
            representationTypes: .thumbnail
        ))
        let state = QuickLookCancellationState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                let timeoutTask = Task.detached(priority: .utility) {
                    try? await Task.sleep(for: .seconds(5))
                    state.cancel(request: requestBox.value)
                }
                guard state.install(continuation: continuation, timeoutTask: timeoutTask) else {
                    QLThumbnailGenerator.shared.cancel(requestBox.value)
                    return
                }
                if Task.isCancelled {
                    state.cancel(request: requestBox.value)
                    return
                }
                QLThumbnailGenerator.shared.generateBestRepresentation(for: requestBox.value) { representation, _ in
                    guard let cgImage = representation?.cgImage else {
                        state.finish(returning: nil)
                        return
                    }
                    state.finish(returning: Self.encodePNG(cgImage))
                }
            }
        } onCancel: {
            state.cancel(request: requestBox.value)
        }
        #else
        return nil
        #endif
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

    private func revealDeepLink(for itemIDs: [NSFileProviderItemIdentifier]) async throws -> URL {
        let firstUUID = itemIDs.compactMap { UUID(uuidString: $0.rawValue) }.first
        guard let firstUUID else {
            return DriveDeepLink.revealURL(
                domainID: domainID,
                accountDID: accountDID,
                teamSpaceURI: teamSpaceURI
            )
        }
        let snapshot = try await loadLocalSnapshot()
        guard let item = snapshot.catalog.items[firstUUID] else {
            return DriveDeepLink.revealURL(
                domainID: domainID,
                accountDID: accountDID,
                teamSpaceURI: teamSpaceURI,
                itemID: firstUUID
            )
        }
        let isTrashed = snapshot.catalog.isTrashed(item)
        let folderID = isTrashed ? nil : item.parent
        return DriveDeepLink.revealURL(
            domainID: domainID,
            accountDID: accountDID,
            teamSpaceURI: teamSpaceURI,
            folderID: folderID,
            itemID: item.id,
            section: isTrashed ? "trash" : "files"
        )
    }

    func performAction(identifier: NSFileProviderExtensionActionIdentifier, itemIDs: [NSFileProviderItemIdentifier]) async throws {
        if identifier == DriveCustomActionID.syncNow {
            if isCloudDomain {
                _ = try await syncWithRemote(force: true)
            }
            onNotifyChange(domainID, true)
            return
        }
        if identifier == DriveCustomActionID.revealInApp {
            let url = try await revealDeepLink(for: itemIDs)
            _ = await onOpenURL(url)
            return
        }
        if identifier == DriveCustomActionID.resolveConflict {
            let firstUUID = itemIDs.compactMap { UUID(uuidString: $0.rawValue) }.first
            let url = DriveDeepLink.conflictsURL(
                domainID: domainID,
                accountDID: accountDID,
                teamSpaceURI: teamSpaceURI,
                itemID: firstUUID
            )
            _ = await onOpenURL(url)
            return
        }
        if identifier == DriveCustomActionID.copyLink {
            let url = try await revealDeepLink(for: itemIDs)
            _ = await onCopyString(url.absoluteString)
            return
        }
        if identifier == DriveCustomActionID.keepOffline {
            guard case .cloud(let did, let replica, _, _) = backend else { return }
            try await requireVaultUnlocked(for: did)
            let snapshot = try await loadLocalSnapshot()
            let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
            let targetItems = itemIDs
                .compactMap { UUID(uuidString: $0.rawValue) }
                .compactMap { snapshot.catalog.items[$0] }
                .filter { !snapshot.catalog.isTrashed($0) && !stateStore.isHidden(item: $0, hiddenIDs: hiddenIDs, in: snapshot.catalog) }
            guard !targetItems.isEmpty else { return }

            let (remote, generation) = try await resolveRemoteStorage()
            try Task.checkCancellation()
            do {
                try await replica.pinItems(targetItems, in: snapshot.catalog, from: remote)
            } catch {
                if error is CancellationError { throw error }
                if DriveSharedAuthClient.isAuthError(error) {
                    let refreshedRemote = try await refreshRemoteStorageAfterAuthError(failedGeneration: generation)
                    try await replica.pinItems(targetItems, in: snapshot.catalog, from: refreshedRemote)
                } else {
                    await noteLimit(error, replica)
                    throw error
                }
            }
            let pinnedIDs = Set(targetItems.map(\.id))
            let changed = try await stateStore.setPinned(pinnedIDs, pinned: true)
            if !changed {
                try? await stateStore.bumpStateVersion()
            }
            onNotifyChange(domainID, true)
            return
        }
        if identifier == DriveCustomActionID.evictLocal {
            guard case .cloud(let did, let replica, _, _) = backend else { return }
            try await requireVaultUnlocked(for: did)
            let snapshot = try await loadLocalSnapshot()
            let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
            let targetItems = itemIDs
                .compactMap { UUID(uuidString: $0.rawValue) }
                .compactMap { snapshot.catalog.items[$0] }
                .filter { !snapshot.catalog.isTrashed($0) && !stateStore.isHidden(item: $0, hiddenIDs: hiddenIDs, in: snapshot.catalog) }
            guard !targetItems.isEmpty else { return }

            try Task.checkCancellation()
            _ = try await replica.evictItems(targetItems, in: snapshot.catalog)
            let evictedIDs = Set(targetItems.map(\.id))
            if !evictedIDs.isEmpty {
                var idsToUnpin = evictedIDs
                for item in targetItems where evictedIDs.contains(item.id) && item.isFolder {
                    idsToUnpin.formUnion(
                        DriveDomainStateStore.descendantItemIDs(of: item, in: snapshot.catalog, includeFolders: true)
                    )
                }
                let unpinned = try await stateStore.setPinned(idsToUnpin, pinned: false)
                if !unpinned {
                    try? await stateStore.bumpStateVersion()
                }
                onNotifyChange(domainID, true)
            }
            return
        }
        guard identifier == DriveCustomActionID.star || identifier == DriveCustomActionID.unstar else {
            return
        }
        let starValue = (identifier == DriveCustomActionID.star)
        let uuids = Set(itemIDs.compactMap { UUID(uuidString: $0.rawValue) })
        guard !uuids.isEmpty else { return }

        for attempt in 0..<5 {
            try Task.checkCancellation()
            let snapshot = try await loadLocalSnapshot()
            let hiddenIDs = try await stateStore.pruneHiddenTrash(against: snapshot.catalog)
            var draft = snapshot.catalog
            let activeIDs = uuids.filter { id in
                guard let item = draft.items[id] else { return false }
                return !draft.isTrashed(item) && !stateStore.isHidden(item: item, hiddenIDs: hiddenIDs, in: draft)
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
        coalescedWorkingSetSignalTask?.cancel()
        coalescedWorkingSetSignalTask = nil
        activeUploadingItemIDs.removeAll()
    }

    func waitForBackgroundSync() async {
        while let task = backgroundSyncTask {
            await task.value
        }
        while let signalTask = coalescedWorkingSetSignalTask {
            await signalTask.value
        }
    }

    private func scheduleCoalescedWorkingSetSignal() {
        guard coalescedWorkingSetSignalTask == nil else { return }
        let delay = workingSetSignalCoalesceDelay
        coalescedWorkingSetSignalTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            await self?.flushCoalescedWorkingSetSignal()
        }
    }

    private func flushCoalescedWorkingSetSignal() {
        coalescedWorkingSetSignalTask = nil
        guard !Task.isCancelled else { return }
        onNotifyChange(domainID, true)
    }

    private func beginUploading(_ itemIDs: Set<UUID>) async {
        guard !itemIDs.isEmpty else { return }
        let previous = activeUploadingItemIDs
        activeUploadingItemIDs.formUnion(itemIDs)
        guard activeUploadingItemIDs != previous else { return }
        try? await stateStore.bumpStateVersion()
        scheduleCoalescedWorkingSetSignal()
    }

    private func endUploading(
        _ itemIDs: Set<UUID>,
        alreadyBumpedState: Bool,
        willSignalWorkingSet: Bool
    ) async {
        guard !itemIDs.isEmpty else { return }
        let previous = activeUploadingItemIDs
        activeUploadingItemIDs.subtract(itemIDs)
        guard activeUploadingItemIDs != previous else { return }
        if !alreadyBumpedState {
            try? await stateStore.bumpStateVersion()
        }
        if willSignalWorkingSet {
            coalescedWorkingSetSignalTask?.cancel()
            coalescedWorkingSetSignalTask = nil
        } else {
            scheduleCoalescedWorkingSetSignal()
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
                    let conflictsChanged = (try? await stateStore.setConflicts(
                        itemIDs: conflictIDs,
                        catalogLevel: beforeSnap.status.catalogLevelConflict
                    )) ?? false
                    if beforeSnap.status.hasConflicts {
                        let reportedIDs = conflictIDs.isEmpty ? pendingBefore : conflictIDs
                        let reportedCount = beforeSnap.status.conflicts.isEmpty
                            ? pendingBefore.count
                            : beforeSnap.status.conflicts.count
                        let conflictItems = Self.makeTransferItems(
                            from: beforeSnap.catalog,
                            pendingIDs: reportedIDs,
                            state: .conflict,
                            errorMessage: DriveError.offlineConflict.localizedDescription
                        )
                        try? recordStatus(
                            state: .conflict,
                            lastCheckedAt: Date(),
                            pendingCount: reportedCount,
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

            if !pendingBefore.isEmpty {
                await beginUploading(pendingBefore)
            }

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
                let conflictsChanged = (try? await stateStore.setConflicts(
                    itemIDs: conflictIDs,
                    catalogLevel: result.status.catalogLevelConflict
                )) ?? false
                let revisionChanged = beforeSnap?.catalog.revision != result.catalog.revision
                let catalogChanged = revisionChanged
                    || beforeSnap?.catalog.items != result.catalog.items
                let afterState = try? await replica.readState()
                let pendingAfter = afterState?.pendingItemIDs ?? []
                let pendingCleared = !pendingBefore.isEmpty && pendingAfter.isEmpty
                let anchorChanged = revisionChanged || conflictsChanged
                var bumpedStateVersion = false
                if (catalogChanged || pendingCleared) && !anchorChanged {
                    try? await stateStore.bumpStateVersion()
                    bumpedStateVersion = true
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
                if !pendingBefore.isEmpty {
                    await endUploading(
                        pendingBefore,
                        alreadyBumpedState: anchorChanged || bumpedStateVersion,
                        willSignalWorkingSet: shouldNotify
                    )
                }
                if shouldNotify {
                    onNotifyChange(domainID, true)
                }
                return shouldNotify
            } catch DriveError.offlineConflict {
                if !pendingBefore.isEmpty {
                    await endUploading(
                        pendingBefore,
                        alreadyBumpedState: false,
                        willSignalWorkingSet: false
                    )
                }
                lastRemoteCheckAt = Date()
                var updatedSnap: DriveReplica.Snapshot?
                do {
                    updatedSnap = try await replica.setCatalogLevelConflict(true, waitForLock: .seconds(5))
                } catch {
                    DriveConflictStateReconciler.scheduleSafeCatalogConflictRetry(
                        replica: replica,
                        domainID: domainID,
                        syncStateRoot: configStore.root,
                        expectedLastSync: beforeSnap?.status.lastSync,
                        expectedBaseRevision: beforeBaseRev
                    )
                }
                let conflictSnap = updatedSnap ?? beforeSnap
                let conflictIDs = conflictSnap.map { $0.status.catalogConflictIDs(in: $0.catalog) } ?? []
                let conflictsChanged = (try? await stateStore.setConflicts(
                    itemIDs: conflictIDs,
                    catalogLevel: true
                )) ?? false
                let conflictItems = Self.makeTransferItems(
                    from: conflictSnap?.catalog,
                    pendingIDs: pendingBefore,
                    state: .conflict,
                    errorMessage: DriveError.offlineConflict.localizedDescription
                )
                try? recordStatus(
                    state: .conflict,
                    lastCheckedAt: Date(),
                    pendingCount: pendingBefore.count,
                    remoteRevision: beforeBaseRev,
                    localGeneration: conflictSnap?.catalog.revision,
                    lastError: DriveError.offlineConflict.localizedDescription,
                    transferItems: conflictItems
                )
                if conflictsChanged {
                    onNotifyChange(domainID, true)
                }
                throw DriveError.offlineConflict
            } catch {
                if !pendingBefore.isEmpty {
                    await endUploading(
                        pendingBefore,
                        alreadyBumpedState: false,
                        willSignalWorkingSet: false
                    )
                }
                throw error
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
            return NSFileProviderError(
                .notAuthenticated,
                userInfo: [
                    NSLocalizedDescriptionKey: error.localizedDescription,
                    NSLocalizedRecoverySuggestionErrorKey: "Open ATProtoDrive to reconnect this account.",
                ]
            )
        }
        if DriveSharedAuthClient.isNetworkUnreachableError(error) {
            return NSFileProviderError(.serverUnreachable)
        }
        if let driveError = error as? DriveError {
            switch driveError {
            case .missing:
                return NSFileProviderError(.noSuchItem)
            case .duplicateName:
                return NSFileProviderError(.filenameCollision)
            case .invalidName:
                return CocoaError(.fileWriteInvalidFileName)
            case .readOnly:
                return CocoaError(.fileWriteNoPermission)
            case .insufficientDiskSpace:
                return CocoaError(.fileWriteOutOfSpace)
            case .storageFull:
                return NSFileProviderError(
                    .insufficientQuota,
                    userInfo: [NSLocalizedDescriptionKey: driveError.localizedDescription]
                )
            case .offline, .paused:
                return NSFileProviderError(.serverUnreachable)
            case .unsupportedFile:
                return NSFileProviderError(.excludedFromSync)
            case .vaultLocked:
                return NSFileProviderError(
                    .notAuthenticated,
                    userInfo: [
                        NSLocalizedDescriptionKey: driveError.localizedDescription,
                        NSLocalizedRecoverySuggestionErrorKey: "Open ATProtoDrive and enter your 40-character Labyrinth recovery code to unlock this drive.",
                    ]
                )
            case .disconnected, .accountChanged, .uploadPermissionMissing:
                return NSFileProviderError(
                    .notAuthenticated,
                    userInfo: [
                        NSLocalizedDescriptionKey: driveError.localizedDescription,
                        NSLocalizedRecoverySuggestionErrorKey: "Open ATProtoDrive to reconnect this account.",
                    ]
                )
            case .offlineConflict, .conflict, .vaultMissing, .rolledBack, .folderKeyOmitted, .wrongPolicy, .pendingChanges, .tooLarge, .expansionLimitExceeded:
                return NSFileProviderError(
                    .cannotSynchronize,
                    userInfo: [NSLocalizedDescriptionKey: driveError.localizedDescription]
                )
            default:
                return NSFileProviderError(
                    .cannotSynchronize,
                    userInfo: [NSLocalizedDescriptionKey: driveError.localizedDescription]
                )
            }
        }
        if let keychainError = error as? DriveKeychainError {
            switch keychainError {
            case .locked, .authenticationFailed:
                return NSFileProviderError(
                    .notAuthenticated,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Unlock your Mac Keychain or open ATProtoDrive to access this encrypted drive.",
                    ]
                )
            case .entitlementMissing, .invalidPayload, .unexpectedStatus:
                return NSFileProviderError(
                    .cannotSynchronize,
                    userInfo: [NSLocalizedDescriptionKey: keychainError.localizedDescription]
                )
            }
        }
        return error
    }
}
