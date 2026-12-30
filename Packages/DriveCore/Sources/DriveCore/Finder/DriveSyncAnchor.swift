import Foundation
#if canImport(FileProvider)
import FileProvider
#endif

/// Compact anchor encoded into `NSFileProviderSyncAnchor` (<128 bytes).
public struct DriveSyncAnchor: Codable, Equatable, Hashable, Sendable {
    public let generation: Int
    public let stateVersion: Int
    public let hiddenTrashVersion: Int
    public let conflictFlag: Bool

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }

    #if canImport(FileProvider)
    public func toFileProviderAnchor() -> NSFileProviderSyncAnchor? {
        guard let data = try? encoded(), data.count <= 500 else { return nil }
        return NSFileProviderSyncAnchor(data)
    }

    public static func from(_ anchor: NSFileProviderSyncAnchor) -> Self? {
        try? decode(anchor.rawValue)
    }
    #endif

    public init(generation: Int, stateVersion: Int, hiddenTrashVersion: Int, conflictFlag: Bool) {
        self.generation = generation
        self.stateVersion = stateVersion
        self.hiddenTrashVersion = hiddenTrashVersion
        self.conflictFlag = conflictFlag
    }
}

public struct DriveItemStamp: Codable, Equatable, Sendable {
    public let parentRawID: String
    public let name: String
    public let contentVersion: Data
    public let metadataVersion: Data
    public let isTrashed: Bool
    public let isFolder: Bool
    public let isHidden: Bool

    public init(parentRawID: String, name: String, contentVersion: Data, metadataVersion: Data, isTrashed: Bool, isFolder: Bool, isHidden: Bool) {
        self.parentRawID = parentRawID
        self.name = name
        self.contentVersion = contentVersion
        self.metadataVersion = metadataVersion
        self.isTrashed = isTrashed
        self.isFolder = isFolder
        self.isHidden = isHidden
    }
}

public struct DriveCatalogGenerationSnapshot: Codable, Equatable, Sendable {
    public let generation: Int
    public let stateVersion: Int?
    public let items: [UUID: DriveItemStamp]

    public init(generation: Int, stateVersion: Int? = nil, items: [UUID: DriveItemStamp]) {
        self.generation = generation
        self.stateVersion = stateVersion
        self.items = items
    }
}

/// Persists per-domain Finder sync state: generation snapshots for incremental
/// change enumeration, non-destructive `finderHiddenTrash` records, per-item conflict IDs,
/// offline-pinned item IDs, and crash-replay `clientIDMap` entries for idempotent `createItem`.
public actor DriveDomainStateStore {
    public struct PersistedState: Codable, Sendable {
        public var schema: Int = 1
        public var snapshots: [DriveCatalogGenerationSnapshot] = []
        public var finderHiddenTrash: [UUID: Date] = [:]
        public var hiddenTrashVersion: Int = 0
        public var stateVersion: Int = 1
        public var conflictItemIDs: Set<UUID> = []
        public var pinnedItemIDs: Set<UUID> = []
        public var clientIDEntries: [ClientIDEntry] = []

        public init() {}

        private enum CodingKeys: String, CodingKey {
            case schema, snapshots, finderHiddenTrash, hiddenTrashVersion, stateVersion, conflictItemIDs, pinnedItemIDs, clientIDEntries
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.schema = try container.decodeIfPresent(Int.self, forKey: .schema) ?? 1
            self.snapshots = try container.decodeIfPresent([DriveCatalogGenerationSnapshot].self, forKey: .snapshots) ?? []
            self.finderHiddenTrash = try container.decodeIfPresent([UUID: Date].self, forKey: .finderHiddenTrash) ?? [:]
            self.hiddenTrashVersion = try container.decodeIfPresent(Int.self, forKey: .hiddenTrashVersion) ?? 0
            self.stateVersion = try container.decodeIfPresent(Int.self, forKey: .stateVersion) ?? 1
            self.conflictItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .conflictItemIDs) ?? []
            self.pinnedItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .pinnedItemIDs) ?? []
            self.clientIDEntries = try container.decodeIfPresent([ClientIDEntry].self, forKey: .clientIDEntries) ?? []
        }
    }

    public struct ClientIDEntry: Codable, Equatable, Sendable {
        public let clientID: String
        public let itemID: UUID

        public init(clientID: String, itemID: UUID) {
            self.clientID = clientID
            self.itemID = itemID
        }
    }

    private let url: URL
    private let lockURL: URL
    private let maxSnapshots = 64
    private let maxClientIDs = 4096
    private static let maxFileBytes = 32 * 1024 * 1024
    private var cached: PersistedState?
    private var cachedFingerprint: FileStatFingerprint?
    public private(set) var diskDecodeCount = 0
    public private(set) var diskWriteCount = 0

    public init(domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) {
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

    public func currentAnchor(generation: Int) -> DriveSyncAnchor {
        let state = reloadFromDisk()
        return DriveSyncAnchor(
            generation: generation,
            stateVersion: state.stateVersion,
            hiddenTrashVersion: state.hiddenTrashVersion,
            conflictFlag: !state.conflictItemIDs.isEmpty
        )
    }

    public func conflictItemIDs() -> Set<UUID> {
        reloadFromDisk().conflictItemIDs
    }

    public func hasConflict() -> Bool {
        !reloadFromDisk().conflictItemIDs.isEmpty
    }

    @discardableResult
    public func setConflictItemIDs(_ ids: Set<UUID>) throws -> Bool {
        try mutateState { state in
            guard state.conflictItemIDs != ids else { return (false, false) }
            state.conflictItemIDs = ids
            state.stateVersion += 1
            return (true, true)
        }
    }

    public func pinnedItemIDs() -> Set<UUID> {
        reloadFromDisk().pinnedItemIDs
    }

    @discardableResult
    public func setPinned(_ ids: Set<UUID>, pinned: Bool) throws -> Bool {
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

    public func prunePinned(against catalog: DriveCatalog) throws -> Set<UUID> {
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

    public func recordSnapshot(generation: Int, stateVersion: Int? = nil, items: [UUID: DriveItemStamp]) throws {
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

    public func snapshot(forGeneration generation: Int, stateVersion: Int? = nil) -> [UUID: DriveItemStamp]? {
        let snapshots = reloadFromDisk().snapshots
        if let stateVersion {
            if let exact = snapshots.first(where: { $0.generation == generation && $0.stateVersion == stateVersion }) {
                return exact.items
            }
            return snapshots.first(where: { $0.generation == generation && $0.stateVersion == nil })?.items
        }
        return snapshots.first(where: { $0.generation == generation })?.items
    }

    public func hasSnapshot(forGeneration generation: Int, stateVersion: Int) -> Bool {
        reloadFromDisk().snapshots.contains { $0.generation == generation && $0.stateVersion == stateVersion }
    }

    public func hideInFinderTrash(id: UUID, trashedAt: Date) throws {
        try mutateState { state in
            if state.finderHiddenTrash[id] == trashedAt { return (false, ()) }
            state.finderHiddenTrash[id] = trashedAt
            state.hiddenTrashVersion += 1
            state.stateVersion += 1
            return (true, ())
        }
    }

    public func clearHiddenTrash(id: UUID) throws {
        try mutateState { state in
            guard state.finderHiddenTrash.removeValue(forKey: id) != nil else { return (false, ()) }
            state.hiddenTrashVersion += 1
            state.stateVersion += 1
            return (true, ())
        }
    }

    public func hiddenTrashIDs() -> Set<UUID> {
        Set(reloadFromDisk().finderHiddenTrash.keys)
    }

    /// Removes hidden-trash entries when an item has been restored in ATProtoDrive
    /// (or removed from the catalog entirely), so restored items reappear in Finder.
    public func pruneHiddenTrash(against catalog: DriveCatalog) throws -> Set<UUID> {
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

    nonisolated public func isHidden(item: DriveItem, hiddenIDs: Set<UUID>, in catalog: DriveCatalog) -> Bool {
        guard !hiddenIDs.isEmpty else { return false }
        if hiddenIDs.contains(item.id) { return true }
        return catalog.ancestors(of: item).contains { hiddenIDs.contains($0.id) }
    }

    public func mappedUUID(forClientID clientID: String) -> UUID? {
        reloadFromDisk().clientIDEntries.first(where: { $0.clientID == clientID })?.itemID
    }

    public func rememberClientID(_ clientID: String, itemID: UUID) throws {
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

    public func bumpStateVersion() throws {
        try mutateState { state in
            state.stateVersion += 1
            return (true, ())
        }
    }

    /// Permanently removes persisted Finder domain state (including cached item-name
    /// generation snapshots) from disk and clears the in-memory cache.
    public func clear() throws {
        try DriveCrossProcessLock.withSyncLock(at: lockURL) {
            cached = nil
            cachedFingerprint = nil
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }
}
