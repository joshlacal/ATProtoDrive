import Foundation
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
    struct SnapshotRef: Codable, Equatable, Hashable, Sendable {
        let generation: Int
        let stateVersion: Int?
        let fileName: String
    }

    struct PersistedState: Codable {
        var schema: Int = 2
        /// Legacy inline snapshots decoded from schema 1 state files on upgrade.
        /// Migrated to external snapshot files on the first write and omitted from schema 2 files.
        var snapshots: [DriveCatalogGenerationSnapshot] = []
        var snapshotIndex: [SnapshotRef] = []
        var finderHiddenTrash: [UUID: Date] = [:]
        var hiddenTrashVersion: Int = 0
        var stateVersion: Int = 1
        var conflictItemIDs: Set<UUID> = []
        var pinnedItemIDs: Set<UUID> = []
        var clientIDEntries: [ClientIDEntry] = []

        init() {}

        private enum CodingKeys: String, CodingKey {
            case schema, snapshots, snapshotIndex, finderHiddenTrash, hiddenTrashVersion, stateVersion, conflictItemIDs, pinnedItemIDs, clientIDEntries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.schema = try container.decodeIfPresent(Int.self, forKey: .schema) ?? 1
            self.snapshots = try container.decodeIfPresent([DriveCatalogGenerationSnapshot].self, forKey: .snapshots) ?? []
            self.snapshotIndex = try container.decodeIfPresent([SnapshotRef].self, forKey: .snapshotIndex) ?? []
            self.finderHiddenTrash = try container.decodeIfPresent([UUID: Date].self, forKey: .finderHiddenTrash) ?? [:]
            self.hiddenTrashVersion = try container.decodeIfPresent(Int.self, forKey: .hiddenTrashVersion) ?? 0
            self.stateVersion = try container.decodeIfPresent(Int.self, forKey: .stateVersion) ?? 1
            self.conflictItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .conflictItemIDs) ?? []
            self.pinnedItemIDs = try container.decodeIfPresent(Set<UUID>.self, forKey: .pinnedItemIDs) ?? []
            self.clientIDEntries = try container.decodeIfPresent([ClientIDEntry].self, forKey: .clientIDEntries) ?? []
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schema, forKey: .schema)
            if !snapshots.isEmpty {
                try container.encode(snapshots, forKey: .snapshots)
            }
            try container.encode(snapshotIndex, forKey: .snapshotIndex)
            try container.encode(finderHiddenTrash, forKey: .finderHiddenTrash)
            try container.encode(hiddenTrashVersion, forKey: .hiddenTrashVersion)
            try container.encode(stateVersion, forKey: .stateVersion)
            try container.encode(conflictItemIDs, forKey: .conflictItemIDs)
            try container.encode(pinnedItemIDs, forKey: .pinnedItemIDs)
            try container.encode(clientIDEntries, forKey: .clientIDEntries)
        }
    }

    struct ClientIDEntry: Codable, Equatable, Sendable {
        let clientID: String
        let itemID: UUID
    }

    nonisolated let stateFileURL: URL
    nonisolated let snapshotsDirectoryURL: URL
    private var url: URL { stateFileURL }
    private var snapshotsDirectory: URL { snapshotsDirectoryURL }
    private let lockURL: URL
    private let maxSnapshots = 64
    private let maxClientIDs = 4096
    private static let maxFileBytes = 32 * 1024 * 1024
    private var cached: PersistedState?
    private var cachedFingerprint: FileStatFingerprint?
    private var cachedSnapshots: [String: (fingerprint: FileStatFingerprint, items: [UUID: DriveItemStamp])] = [:]
    private(set) var diskDecodeCount = 0
    private(set) var diskWriteCount = 0
    private(set) var snapshotDiskDecodeCount = 0
    private(set) var snapshotDiskWriteCount = 0

    init(domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        let baseDir = root.appending(path: "domain-state", directoryHint: .isDirectory)
        self.stateFileURL = baseDir.appendingPathComponent("\(safe).json")
        self.snapshotsDirectoryURL = baseDir.appending(path: "\(safe)-snapshots", directoryHint: .isDirectory)
        self.lockURL = DriveCrossProcessLock.domainStateLockURL(forDomainID: domainID, root: root)
    }

    private static func snapshotFileName(generation: Int, stateVersion: Int?) -> String {
        if let stateVersion {
            return "g\(generation)-s\(stateVersion).json"
        }
        return "g\(generation).json"
    }

    private func snapshotURL(for fileName: String) -> URL {
        snapshotsDirectory.appendingPathComponent(fileName)
    }

    private func writeSnapshotFile(_ snapshot: DriveCatalogGenerationSnapshot, fileName: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        let fileURL = snapshotURL(for: fileName)
        try PrivateFileStorage.writePrivateFile(data, to: fileURL)
        snapshotDiskWriteCount += 1
        if let fingerprint = FileStatFingerprint.capture(at: fileURL) {
            cachedSnapshots[fileName] = (fingerprint, snapshot.items)
        } else {
            cachedSnapshots.removeValue(forKey: fileName)
        }
    }

    private func loadSnapshotFile(named fileName: String) -> [UUID: DriveItemStamp]? {
        let fileURL = snapshotURL(for: fileName)
        guard let fingerprint = FileStatFingerprint.capture(at: fileURL) else {
            cachedSnapshots.removeValue(forKey: fileName)
            return nil
        }
        if let cachedEntry = cachedSnapshots[fileName], cachedEntry.fingerprint == fingerprint {
            return cachedEntry.items
        }
        guard let (data, readFingerprint) = try? DiskDriveStorage.readBoundedWithFingerprint(fileURL, maximum: Self.maxFileBytes),
              let decoded = try? JSONDecoder().decode(DriveCatalogGenerationSnapshot.self, from: data)
        else {
            cachedSnapshots.removeValue(forKey: fileName)
            return nil
        }
        snapshotDiskDecodeCount += 1
        cachedSnapshots[fileName] = (readFingerprint, decoded.items)
        return decoded.items
    }

    private func removeSnapshotFiles(_ fileNames: [String]) {
        for fileName in fileNames {
            cachedSnapshots.removeValue(forKey: fileName)
            let fileURL = snapshotURL(for: fileName)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    private func migrateLegacySnapshotsIfNeeded(_ state: inout PersistedState) throws {
        guard !state.snapshots.isEmpty else {
            state.schema = 2
            return
        }
        for legacy in state.snapshots {
            let fileName = Self.snapshotFileName(generation: legacy.generation, stateVersion: legacy.stateVersion)
            let ref = SnapshotRef(generation: legacy.generation, stateVersion: legacy.stateVersion, fileName: fileName)
            if !state.snapshotIndex.contains(ref) {
                try writeSnapshotFile(legacy, fileName: fileName)
                state.snapshotIndex.append(ref)
            }
        }
        state.snapshots.removeAll()
        if state.snapshotIndex.count > maxSnapshots {
            let evicted = Array(state.snapshotIndex.prefix(state.snapshotIndex.count - maxSnapshots))
            state.snapshotIndex.removeFirst(state.snapshotIndex.count - maxSnapshots)
            let retained = Set(state.snapshotIndex.map(\.fileName))
            let orphanFiles = evicted.map(\.fileName).filter { !retained.contains($0) }
            removeSnapshotFiles(orphanFiles)
        }
        state.schema = 2
    }

    private func reloadFromDisk() -> PersistedState {
        guard let fingerprint = FileStatFingerprint.capture(at: url) else {
            cached = nil
            cachedFingerprint = nil
            cachedSnapshots.removeAll()
            return PersistedState()
        }
        if let cached, cachedFingerprint == fingerprint {
            return cached
        }
        guard let (data, readFingerprint) = try? DiskDriveStorage.readBoundedWithFingerprint(url, maximum: Self.maxFileBytes),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data),
              decoded.schema == 1 || decoded.schema == 2
        else {
            cached = nil
            cachedFingerprint = nil
            cachedSnapshots.removeAll()
            return PersistedState()
        }
        diskDecodeCount += 1
        cached = decoded
        cachedFingerprint = readFingerprint
        return decoded
    }

    private func saveState(_ state: PersistedState) throws {
        var persisted = state
        persisted.schema = 2
        persisted.snapshots.removeAll()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(persisted)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        try PrivateFileStorage.writePrivateFile(data, to: url)
        diskWriteCount += 1
        if let fingerprint = FileStatFingerprint.capture(at: url) {
            cached = persisted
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
                try migrateLegacySnapshotsIfNeeded(&state)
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
            conflictFlag: !state.conflictItemIDs.isEmpty
        )
    }

    func conflictItemIDs() -> Set<UUID> {
        reloadFromDisk().conflictItemIDs
    }

    func hasConflict() -> Bool {
        !reloadFromDisk().conflictItemIDs.isEmpty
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

    func recordSnapshot(generation: Int, stateVersion: Int? = nil, items: [UUID: DriveItemStamp]) throws {
        var filesToDelete: [String] = []
        try mutateState { state in
            let migratedLegacy = !state.snapshots.isEmpty
            try migrateLegacySnapshotsIfNeeded(&state)
            let effectiveStateVersion = stateVersion ?? state.stateVersion
            let fileName = Self.snapshotFileName(generation: generation, stateVersion: effectiveStateVersion)
            let incomingRef = SnapshotRef(
                generation: generation,
                stateVersion: effectiveStateVersion,
                fileName: fileName
            )
            if state.snapshotIndex.last == incomingRef,
               loadSnapshotFile(named: fileName) == items {
                return (migratedLegacy, ())
            }
            let incomingSnapshot = DriveCatalogGenerationSnapshot(
                generation: generation,
                stateVersion: effectiveStateVersion,
                items: items
            )
            try writeSnapshotFile(incomingSnapshot, fileName: fileName)

            var removedRefs: [SnapshotRef] = []
            state.snapshotIndex.removeAll { ref in
                let shouldRemove = ref.generation == generation && (ref.stateVersion == effectiveStateVersion || ref.stateVersion == nil)
                if shouldRemove {
                    removedRefs.append(ref)
                }
                return shouldRemove
            }
            state.snapshotIndex.append(incomingRef)
            if state.snapshotIndex.count > maxSnapshots {
                let overflow = state.snapshotIndex.count - maxSnapshots
                removedRefs.append(contentsOf: state.snapshotIndex.prefix(overflow))
                state.snapshotIndex.removeFirst(overflow)
            }
            let retainedNames = Set(state.snapshotIndex.map(\.fileName))
            filesToDelete = removedRefs.map(\.fileName).filter { !retainedNames.contains($0) }
            return (true, ())
        }
        if !filesToDelete.isEmpty {
            removeSnapshotFiles(filesToDelete)
        }
    }

    func snapshot(forGeneration generation: Int, stateVersion: Int? = nil) -> [UUID: DriveItemStamp]? {
        let state = reloadFromDisk()
        if let stateVersion {
            if let exact = state.snapshotIndex.first(where: { $0.generation == generation && $0.stateVersion == stateVersion }),
               let items = loadSnapshotFile(named: exact.fileName) {
                return items
            }
            if let legacyRef = state.snapshotIndex.first(where: { $0.generation == generation && $0.stateVersion == nil }),
               let items = loadSnapshotFile(named: legacyRef.fileName) {
                return items
            }
            if let exact = state.snapshots.first(where: { $0.generation == generation && $0.stateVersion == stateVersion }) {
                return exact.items
            }
            return state.snapshots.first(where: { $0.generation == generation && $0.stateVersion == nil })?.items
        }
        if let ref = state.snapshotIndex.first(where: { $0.generation == generation }),
           let items = loadSnapshotFile(named: ref.fileName) {
            return items
        }
        return state.snapshots.first(where: { $0.generation == generation })?.items
    }

    func hasSnapshot(forGeneration generation: Int, stateVersion: Int) -> Bool {
        let state = reloadFromDisk()
        if state.snapshotIndex.contains(where: { $0.generation == generation && $0.stateVersion == stateVersion }) {
            return true
        }
        return state.snapshots.contains { $0.generation == generation && $0.stateVersion == stateVersion }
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
            cachedSnapshots.removeAll()
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            if FileManager.default.fileExists(atPath: snapshotsDirectory.path) {
                try FileManager.default.removeItem(at: snapshotsDirectory)
            }
        }
    }
}
