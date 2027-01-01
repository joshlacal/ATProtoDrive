import Foundation
import DriveCore
#if canImport(FileProvider)
import FileProvider
#endif

/// Compact anchor encoded into `NSFileProviderSyncAnchor` (<128 bytes).
struct DriveSyncAnchor: Codable, Equatable, Hashable, Sendable {
    let generation: Int
    let stateVersion: Int
    let hiddenTrashVersion: Int
    let conflictFlag: Bool

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    #if canImport(FileProvider)
    func toFileProviderAnchor() -> NSFileProviderSyncAnchor? {
        guard let data = try? encoded(), data.count <= 500 else { return nil }
        return NSFileProviderSyncAnchor(data)
    }

    static func from(_ anchor: NSFileProviderSyncAnchor) -> Self? {
        try? decode(anchor.rawValue)
    }
    #endif
}

struct DriveItemStamp: Codable, Equatable, Sendable {
    let parentRawID: String
    let name: String
    let contentVersion: Data
    let metadataVersion: Data
    let isTrashed: Bool
    let isFolder: Bool
    let isHidden: Bool
}

struct DriveCatalogGenerationSnapshot: Codable, Equatable, Sendable {
    let generation: Int
    let stateVersion: Int?
    let items: [UUID: DriveItemStamp]

    init(generation: Int, stateVersion: Int? = nil, items: [UUID: DriveItemStamp]) {
        self.generation = generation
        self.stateVersion = stateVersion
        self.items = items
    }
}

/// Persists per-domain Finder sync state: generation snapshots for incremental
/// change enumeration, non-destructive `finderHiddenTrash` records, per-item conflict IDs,
/// offline-pinned item IDs, and crash-replay `clientIDMap` entries for idempotent `createItem`.
actor DriveDomainStateStore {
    struct PersistedState: Codable {
        var schema: Int = 1
        var snapshots: [DriveCatalogGenerationSnapshot] = []
        var finderHiddenTrash: [UUID: Date] = [:]
        var hiddenTrashVersion: Int = 0
        var stateVersion: Int = 1
        var conflictItemIDs: Set<UUID> = []
        var catalogLevelConflict: Bool = false
        var pinnedItemIDs: Set<UUID> = []
        var clientIDEntries: [ClientIDEntry] = []

        init() {}

        private enum CodingKeys: String, CodingKey {
            case schema, snapshots, finderHiddenTrash, hiddenTrashVersion, stateVersion, conflictItemIDs, catalogLevelConflict, pinnedItemIDs, clientIDEntries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.schema = try container.decodeIfPresent(Int.self, forKey: .schema) ?? 1
            self.snapshots = try container.decodeIfPresent([DriveCatalogGenerationSnapshot].self, forKey: .snapshots) ?? []
            self.finderHiddenTrash = try container.decodeIfPresent([UUID: Date].self, forKey: .finderHiddenTrash) ?? [:]
            self.hiddenTrashVersion = try container.decodeIfPresent(Int.self, forKey: .hiddenTrashVersion) ?? 0
            self.stateVersion = try container.decodeIfPresent(Int.self, forKey: .stateVersion) ?? 1
            self.conflictItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .conflictItemIDs) ?? []
            self.catalogLevelConflict = try container.decodeIfPresent(Bool.self, forKey: .catalogLevelConflict) ?? false
            self.pinnedItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .pinnedItemIDs) ?? []
            self.clientIDEntries = try container.decodeIfPresent([ClientIDEntry].self, forKey: .clientIDEntries) ?? []
        }
    }

    struct ClientIDEntry: Codable, Equatable, Sendable {
        let clientID: String
        let itemID: UUID
    }

    private let url: URL
    private let lockURL: URL
    private let maxSnapshots = 64
    private let maxClientIDs = 4096
    private static let maxFileBytes = 32 * 1024 * 1024
    private var cached: PersistedState?
    private var cachedFingerprint: FileStatFingerprint?
    private(set) var diskDecodeCount = 0
    private(set) var diskWriteCount = 0

    init(domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        self.url = root.appending(path: "domain-state", directoryHint: .isDirectory)
            .appendingPathComponent("\(safe).json")
        self.lockURL = DriveCrossProcessLock.domainStateLockURL(forDomainID: domainID, root: root)
    }

    private func reloadFromDisk() -> PersistedState {
        guard let fingerprint = FileStatFingerprint.capture(at: url) else {
            cached = nil
            cachedFingerprint = nil
            return PersistedState()
        }
        if let cached, cachedFingerprint == fingerprint {
            return cached
        }
        guard let (data, readFingerprint) = try? DiskDriveStorage.readBoundedWithFingerprint(url, maximum: Self.maxFileBytes),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data),
              decoded.schema == 1
        else {
            cached = nil
            cachedFingerprint = nil
            return PersistedState()
        }
        diskDecodeCount += 1
        cached = decoded
        cachedFingerprint = readFingerprint
        return decoded
    }

    private func saveState(_ state: PersistedState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(state)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        try PrivateFileStorage.writePrivateFile(data, to: url)
        diskWriteCount += 1
        if let fingerprint = FileStatFingerprint.capture(at: url) {
            cached = state
            cachedFingerprint = fingerprint
        } else {
            cached = nil
            cachedFingerprint = nil
        }
    }

    /// Serializes read-modify-write mutations across processes via per-domain advisory `flock(2)`.
    private func mutateState<T>(_ body: (inout PersistedState) throws -> (changed: Bool, result: T)) throws -> T {
        try DriveCrossProcessLock.withSyncLock(at: lockURL) {
            var state = reloadFromDisk()
            let (changed, result) = try body(&state)
            if changed {
                try saveState(state)
            }
            return result
        }
    }

    func currentAnchor(generation: Int) -> DriveSyncAnchor {
        let state = reloadFromDisk()
        return DriveSyncAnchor(
            generation: generation,
            stateVersion: state.stateVersion,
            hiddenTrashVersion: state.hiddenTrashVersion,
            conflictFlag: !state.conflictItemIDs.isEmpty || state.catalogLevelConflict
        )
    }

    func conflictItemIDs() -> Set<UUID> {
        reloadFromDisk().conflictItemIDs
    }

    func hasCatalogLevelConflict() -> Bool {
        reloadFromDisk().catalogLevelConflict
    }

    func hasConflict() -> Bool {
        let state = reloadFromDisk()
        return !state.conflictItemIDs.isEmpty || state.catalogLevelConflict
    }

    @discardableResult
    func setConflictItemIDs(_ ids: Set<UUID>) throws -> Bool {
        try mutateState { state in
            guard state.conflictItemIDs != ids else { return (false, false) }
            state.conflictItemIDs = ids
            state.stateVersion += 1
            return (true, true)
        }
    }

    func pinnedItemIDs() -> Set<UUID> {
        reloadFromDisk().pinnedItemIDs
    }

    @discardableResult
    func setPinned(_ ids: Set<UUID>, pinned: Bool) throws -> Bool {
        guard !ids.isEmpty else { return false }
        return try mutateState { state in
            let before = state.pinnedItemIDs
            if pinned {
                state.pinnedItemIDs.formUnion(ids)
            } else {
                state.pinnedItemIDs.subtract(ids)
            }
            guard state.pinnedItemIDs != before else { return (false, false) }
            state.stateVersion += 1
            return (true, true)
        }
    }

    func prunePinned(against catalog: DriveCatalog) throws -> Set<UUID> {
        let current = reloadFromDisk().pinnedItemIDs
        guard !current.isEmpty else { return [] }
        let needsPrune = current.contains { id in
            guard let item = catalog.items[id] else { return true }
            return catalog.isTrashed(item)
        }
        guard needsPrune else { return current }
        return try mutateState { state in
            let before = state.pinnedItemIDs
            state.pinnedItemIDs = state.pinnedItemIDs.filter { id in
                guard let item = catalog.items[id] else { return false }
                return !catalog.isTrashed(item)
            }
            guard state.pinnedItemIDs != before else { return (false, state.pinnedItemIDs) }
            state.stateVersion += 1
            return (true, state.pinnedItemIDs)
        }
    }

    @discardableResult
    func setConflicts(itemIDs ids: Set<UUID>, catalogLevel: Bool) throws -> Bool {
        try mutateState { state in
            guard state.conflictItemIDs != ids || state.catalogLevelConflict != catalogLevel else {
                return (false, false)
            }
            state.conflictItemIDs = ids
            state.catalogLevelConflict = catalogLevel
            state.stateVersion += 1
            return (true, true)
        }
    }

    func recordSnapshot(generation: Int, stateVersion: Int? = nil, items: [UUID: DriveItemStamp]) throws {
        try mutateState { state in
            let effectiveStateVersion = stateVersion ?? state.stateVersion
            let incoming = DriveCatalogGenerationSnapshot(
                generation: generation,
                stateVersion: effectiveStateVersion,
                items: items
            )
            if state.snapshots.last == incoming {
                return (false, ())
            }
            state.snapshots.removeAll { $0.generation == generation && ($0.stateVersion == effectiveStateVersion || $0.stateVersion == nil) }
            state.snapshots.append(incoming)
            if state.snapshots.count > maxSnapshots {
                state.snapshots.removeFirst(state.snapshots.count - maxSnapshots)
            }
            return (true, ())
        }
    }

    func snapshot(forGeneration generation: Int, stateVersion: Int? = nil) -> [UUID: DriveItemStamp]? {
        let snapshots = reloadFromDisk().snapshots
        if let stateVersion {
            if let exact = snapshots.first(where: { $0.generation == generation && $0.stateVersion == stateVersion }) {
                return exact.items
            }
            return snapshots.first(where: { $0.generation == generation && $0.stateVersion == nil })?.items
        }
        return snapshots.first(where: { $0.generation == generation })?.items
    }

    func hasSnapshot(forGeneration generation: Int, stateVersion: Int) -> Bool {
        reloadFromDisk().snapshots.contains { $0.generation == generation && $0.stateVersion == stateVersion }
    }

    func hideInFinderTrash(id: UUID, trashedAt: Date) throws {
        try mutateState { state in
            if state.finderHiddenTrash[id] == trashedAt { return (false, ()) }
            state.finderHiddenTrash[id] = trashedAt
            state.hiddenTrashVersion += 1
            state.stateVersion += 1
            return (true, ())
        }
    }

    func clearHiddenTrash(id: UUID) throws {
        try mutateState { state in
            guard state.finderHiddenTrash.removeValue(forKey: id) != nil else { return (false, ()) }
            state.hiddenTrashVersion += 1
            state.stateVersion += 1
            return (true, ())
        }
    }

    func hiddenTrashIDs() -> Set<UUID> {
        Set(reloadFromDisk().finderHiddenTrash.keys)
    }

    /// Removes hidden-trash entries when an item has been restored in ATProtoDrive
    /// (or removed from the catalog entirely), so restored items reappear in Finder.
    func pruneHiddenTrash(against catalog: DriveCatalog) throws -> Set<UUID> {
        let current = reloadFromDisk().finderHiddenTrash
        guard !current.isEmpty else { return [] }
        let needsPrune = current.contains { id, hiddenDate in
            guard let item = catalog.items[id],
                  let currentTrashedAt = item.trashedAt ?? catalog.ancestors(of: item).compactMap(\.trashedAt).first,
                  abs(currentTrashedAt.timeIntervalSince(hiddenDate)) < 0.001
            else {
                return true
            }
            return false
        }
        guard needsPrune else { return Set(current.keys) }
        return try mutateState { state in
            var changed = false
            for (id, hiddenDate) in state.finderHiddenTrash {
                guard let item = catalog.items[id],
                      let currentTrashedAt = item.trashedAt ?? catalog.ancestors(of: item).compactMap(\.trashedAt).first,
                      abs(currentTrashedAt.timeIntervalSince(hiddenDate)) < 0.001
                else {
                    state.finderHiddenTrash.removeValue(forKey: id)
                    changed = true
                    continue
                }
            }
            if changed {
                state.hiddenTrashVersion += 1
                state.stateVersion += 1
            }
            return (changed, Set(state.finderHiddenTrash.keys))
        }
    }

    nonisolated func isHidden(item: DriveItem, hiddenIDs: Set<UUID>, in catalog: DriveCatalog) -> Bool {
        guard !hiddenIDs.isEmpty else { return false }
        if hiddenIDs.contains(item.id) { return true }
        return catalog.ancestors(of: item).contains { hiddenIDs.contains($0.id) }
    }

    nonisolated static func isPinned(item: DriveItem, pinnedIDs: Set<UUID>, in catalog: DriveCatalog) -> Bool {
        guard !pinnedIDs.isEmpty else { return false }
        if pinnedIDs.contains(item.id) { return true }
        return catalog.ancestors(of: item).contains { pinnedIDs.contains($0.id) }
    }

    nonisolated static func descendantItemIDs(
        of item: DriveItem,
        in catalog: DriveCatalog,
        includeFolders: Bool
    ) -> Set<UUID> {
        guard item.isFolder else { return [] }
        return Set(
            catalog.items.values.compactMap { candidate in
                guard !catalog.isTrashed(candidate) else { return nil }
                if !includeFolders && candidate.isFolder { return nil }
                guard catalog.ancestors(of: candidate).contains(where: { $0.id == item.id }) else { return nil }
                return candidate.id
            }
        )
    }

    func mappedUUID(forClientID clientID: String) -> UUID? {
        reloadFromDisk().clientIDEntries.first(where: { $0.clientID == clientID })?.itemID
    }

    func rememberClientID(_ clientID: String, itemID: UUID) throws {
        try mutateState { state in
            if state.clientIDEntries.last == ClientIDEntry(clientID: clientID, itemID: itemID) {
                return (false, ())
            }
            state.clientIDEntries.removeAll { $0.clientID == clientID }
            state.clientIDEntries.append(ClientIDEntry(clientID: clientID, itemID: itemID))
            if state.clientIDEntries.count > maxClientIDs {
                state.clientIDEntries.removeFirst(state.clientIDEntries.count - maxClientIDs)
            }
            return (true, ())
        }
    }

    func bumpStateVersion() throws {
        try mutateState { state in
            state.stateVersion += 1
            return (true, ())
        }
    }

    /// Permanently removes persisted Finder domain state (including cached item-name
    /// generation snapshots) from disk and clears the in-memory cache.
    func clear() throws {
        try DriveCrossProcessLock.withSyncLock(at: lockURL) {
            cached = nil
            cachedFingerprint = nil
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}

/// Shared cross-target coordinator that keeps `DriveReplica` metadata, `DriveDomainStateStore`,
/// and `DriveSharedConfigStore` consistent for both browser and non-browser callers (such as
/// background transfer replays and the File Provider engine).
enum DriveConflictStateReconciler {
    struct ConflictRecordResult: Sendable {
        let snapshot: DriveReplica.Snapshot?
        let replicaPersisted: Bool
        let finderConflictsChanged: Bool
        let persistenceErrorDescription: String?
    }

    static func domainID(owner: String, teamSpaceURI: String? = nil) -> String {
        if let teamSpaceURI {
            return DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)
        }
        return DriveDomainDescriptor.domainRawID(forAccountDID: owner)
    }

    /// Reconciles `DriveDomainStateStore` and any existing `DriveSharedConfigStore` status record
    /// to match `snapshot` (or a known catalog-level conflict when `forcedCatalogLevelConflict` is
    /// `true`, even if replica persistence failed under lock contention).
    ///
    /// Preserves per-domain `flock(2)` protection and never fabricates a status file for an
    /// unmounted domain.
    @discardableResult
    static func syncFinderState(
        domainID: String,
        syncStateRoot: URL,
        snapshot: DriveReplica.Snapshot?,
        forcedCatalogLevelConflict: Bool = false
    ) async -> Bool {
        let stateStore = DriveDomainStateStore(domainID: domainID, root: syncStateRoot)
        let effectiveCatalogLevel = forcedCatalogLevelConflict || (snapshot?.status.catalogLevelConflict ?? false)
        let conflictIDs: Set<UUID>
        if let snapshot {
            conflictIDs = snapshot.status.catalogConflictIDs(in: snapshot.catalog)
        } else {
            conflictIDs = await stateStore.conflictItemIDs()
        }
        let hasConflicts = effectiveCatalogLevel || !(snapshot?.status.conflicts.isEmpty ?? true)
        let conflictsChanged = (try? await stateStore.setConflicts(
            itemIDs: conflictIDs,
            catalogLevel: effectiveCatalogLevel
        )) ?? false
        let configStore = DriveSharedConfigStore(root: syncStateRoot)
        _ = try? configStore.updateExistingStatus(for: domainID) { existing in
            let pendingCount: Int
            if hasConflicts {
                if let snapshot, !snapshot.status.conflicts.isEmpty {
                    pendingCount = snapshot.status.conflicts.count
                } else if let snapshot, snapshot.status.pending {
                    pendingCount = max(1, existing.pendingChangesCount)
                } else {
                    pendingCount = existing.pendingChangesCount
                }
            } else {
                pendingCount = 0
            }
            let transferItems = hasConflicts
                ? existing.transferItems
                : existing.transferItems.filter { $0.state == .synced }
            return DriveDomainSyncStatus(
                domainID: existing.domainID,
                accountDID: existing.accountDID,
                displayName: existing.displayName,
                state: hasConflicts ? .conflict : .upToDate,
                lastCheckedAt: Date(),
                lastSyncedAt: snapshot?.status.lastSync ?? existing.lastSyncedAt,
                pendingChangesCount: pendingCount,
                remoteRevision: existing.remoteRevision,
                localGeneration: snapshot?.catalog.revision ?? existing.localGeneration,
                lastError: hasConflicts ? DriveError.offlineConflict.localizedDescription : nil,
                resumesAt: existing.resumesAt,
                updatedAt: Date(),
                transferItems: transferItems
            )
        }
        return conflictsChanged
    }

    /// Schedules a guarded background retry to persist `catalogLevelConflict = true` once a
    /// competing lock holder releases the replica metadata lock, without clobbering any newer sync.
    static func scheduleSafeCatalogConflictRetry(
        replica: DriveReplica,
        domainID: String,
        syncStateRoot: URL,
        expectedLastSync: Date?,
        expectedBaseRevision: Int?,
        retryWaitForLock: Duration = .seconds(30),
        onRetryComplete: (@Sendable (DriveReplica.Snapshot?) async -> Void)? = nil
    ) {
        Task.detached(priority: .utility) {
            let retried = try? await replica.setCatalogLevelConflict(
                true,
                waitForLock: retryWaitForLock,
                onlyIfLastSyncEquals: expectedLastSync,
                onlyIfBaseRevisionEquals: expectedBaseRevision
            )
            if let retried {
                _ = await syncFinderState(
                    domainID: domainID,
                    syncStateRoot: syncStateRoot,
                    snapshot: retried,
                    forcedCatalogLevelConflict: false
                )
            }
            if let onRetryComplete {
                await onRetryComplete(retried)
            }
        }
    }

    /// Persists a catalog-level conflict to `replica` and propagates it to Finder stores.
    /// If persisting to `replica` fails (for example, due to lock contention), Finder still
    /// receives `catalogLevelConflict = true` with existing pending details preserved, and a
    /// safe guarded retry is scheduled when `retryWaitForLock` is non-nil.
    @discardableResult
    static func recordOfflineConflict(
        replica: DriveReplica,
        domainID: String,
        syncStateRoot: URL,
        waitForLock: Duration? = .seconds(5),
        retryWaitForLock: Duration? = .seconds(30),
        onRetryComplete: (@Sendable (DriveReplica.Snapshot?) async -> Void)? = nil
    ) async -> ConflictRecordResult {
        let preState = try? await replica.readState()
        var persistedSnapshot: DriveReplica.Snapshot?
        var persistenceError: (any Error)?
        do {
            persistedSnapshot = try await replica.setCatalogLevelConflict(true, waitForLock: waitForLock)
        } catch {
            persistenceError = error
        }
        let fallbackSnapshot: DriveReplica.Snapshot?
        if let persistedSnapshot {
            fallbackSnapshot = persistedSnapshot
        } else if let preSnapshot = preState?.snapshot {
            fallbackSnapshot = preSnapshot
        } else {
            fallbackSnapshot = try? await replica.snapshot()
        }
        let finderConflictsChanged = await syncFinderState(
            domainID: domainID,
            syncStateRoot: syncStateRoot,
            snapshot: fallbackSnapshot,
            forcedCatalogLevelConflict: true
        )
        if persistenceError != nil, let retryWaitForLock {
            scheduleSafeCatalogConflictRetry(
                replica: replica,
                domainID: domainID,
                syncStateRoot: syncStateRoot,
                expectedLastSync: preState?.snapshot.status.lastSync,
                expectedBaseRevision: preState?.baseRevision,
                retryWaitForLock: retryWaitForLock,
                onRetryComplete: onRetryComplete
            )
        }
        return ConflictRecordResult(
            snapshot: fallbackSnapshot,
            replicaPersisted: persistenceError == nil && persistedSnapshot != nil,
            finderConflictsChanged: finderConflictsChanged,
            persistenceErrorDescription: persistenceError?.localizedDescription
        )
    }

    /// Reusable offline sync entry point for non-browser callers (such as background transfer
    /// replays). Reconciles `DriveDomainStateStore` and `DriveSharedConfigStore` on both
    /// `DriveError.offlineConflict` failures and successful syncs (including no-change syncs
    /// that clear a prior catalog-level conflict).
    @discardableResult
    static func performOfflineSync(
        replica: DriveReplica,
        remote: any DriveStorage,
        owner: String,
        teamSpaceURI: String? = nil,
        enable: Bool = false,
        preserve: Bool = false,
        library: DiskDriveStorage? = nil,
        downloadAllBlocks: Bool = true,
        waitForLock: Duration? = nil,
        conflictLockTimeout: Duration? = .seconds(5),
        retryLockTimeout: Duration? = .seconds(30),
        syncStateRoot: URL = DriveSharedContainer.syncStateRootURL(),
        onNotifyChange: (@Sendable (String) async -> Void)? = nil,
        progress: @escaping DriveProgress = { _, _ in }
    ) async throws -> DriveReplica.Snapshot {
        let domainID = Self.domainID(owner: owner, teamSpaceURI: teamSpaceURI)
        do {
            let result: DriveReplica.Snapshot
            if preserve {
                guard let library else { throw DriveError.invalidData }
                result = try await replica.preserveAndRefresh(
                    with: remote,
                    owner: owner,
                    library: library,
                    progress: progress
                )
            } else {
                result = try await replica.sync(
                    with: remote,
                    owner: owner,
                    enable: enable,
                    downloadAllBlocks: downloadAllBlocks,
                    waitForLock: waitForLock,
                    progress: progress
                )
            }
            let conflictsChanged = await syncFinderState(
                domainID: domainID,
                syncStateRoot: syncStateRoot,
                snapshot: result
            )
            if conflictsChanged, let onNotifyChange {
                await onNotifyChange(domainID)
            }
            return result
        } catch DriveError.offlineConflict {
            let outcome = await recordOfflineConflict(
                replica: replica,
                domainID: domainID,
                syncStateRoot: syncStateRoot,
                waitForLock: conflictLockTimeout,
                retryWaitForLock: retryLockTimeout
            )
            if outcome.finderConflictsChanged, let onNotifyChange {
                await onNotifyChange(domainID)
            }
            throw DriveError.offlineConflict
        }
    }
}
