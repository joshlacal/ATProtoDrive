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
    let items: [UUID: DriveItemStamp]
}

/// Persists per-domain Finder sync state: generation snapshots for incremental
/// change enumeration, non-destructive `finderHiddenTrash` records, conflict flags,
/// and crash-replay `clientIDMap` entries for idempotent `createItem`.
actor DriveDomainStateStore {
    struct PersistedState: Codable {
        var schema: Int = 1
        var snapshots: [DriveCatalogGenerationSnapshot] = []
        var finderHiddenTrash: [UUID: Date] = [:]
        var hiddenTrashVersion: Int = 0
        var stateVersion: Int = 1
        var hasConflict: Bool = false
        var clientIDEntries: [ClientIDEntry] = []
    }

    struct ClientIDEntry: Codable, Equatable, Sendable {
        let clientID: String
        let itemID: UUID
    }

    private let url: URL
    private let maxSnapshots = 64
    private let maxClientIDs = 4096
    private static let maxFileBytes = 32 * 1024 * 1024
    private var cached: PersistedState?

    init(domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        self.url = root.appending(path: "domain-state", directoryHint: .isDirectory)
            .appendingPathComponent("\(safe).json")
    }

    private func loadState() -> PersistedState {
        if let cached { return cached }
        guard let data = try? DiskDriveStorage.readBounded(url, maximum: Self.maxFileBytes),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data),
              decoded.schema == 1
        else {
            let fresh = PersistedState()
            cached = fresh
            return fresh
        }
        cached = decoded
        return decoded
    }

    private func reloadFromDisk() -> PersistedState {
        cached = nil
        return loadState()
    }

    private func saveState(_ state: PersistedState) throws {
        try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(state)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        cached = state
    }

    func currentAnchor(generation: Int) -> DriveSyncAnchor {
        let state = reloadFromDisk()
        return DriveSyncAnchor(
            generation: generation,
            stateVersion: state.stateVersion,
            hiddenTrashVersion: state.hiddenTrashVersion,
            conflictFlag: state.hasConflict
        )
    }

    func hasConflict() -> Bool {
        reloadFromDisk().hasConflict
    }

    func setConflict(_ flag: Bool) throws -> Bool {
        var state = reloadFromDisk()
        guard state.hasConflict != flag else { return false }
        state.hasConflict = flag
        state.stateVersion += 1
        try saveState(state)
        return true
    }

    func recordSnapshot(generation: Int, items: [UUID: DriveItemStamp]) throws {
        var state = reloadFromDisk()
        state.snapshots.removeAll { $0.generation == generation }
        state.snapshots.append(DriveCatalogGenerationSnapshot(generation: generation, items: items))
        if state.snapshots.count > maxSnapshots {
            state.snapshots.removeFirst(state.snapshots.count - maxSnapshots)
        }
        try saveState(state)
    }

    func snapshot(forGeneration generation: Int) -> [UUID: DriveItemStamp]? {
        reloadFromDisk().snapshots.first(where: { $0.generation == generation })?.items
    }

    func hideInFinderTrash(id: UUID, trashedAt: Date) throws {
        var state = reloadFromDisk()
        if state.finderHiddenTrash[id] == trashedAt { return }
        state.finderHiddenTrash[id] = trashedAt
        state.hiddenTrashVersion += 1
        try saveState(state)
    }

    func clearHiddenTrash(id: UUID) throws {
        var state = reloadFromDisk()
        guard state.finderHiddenTrash.removeValue(forKey: id) != nil else { return }
        state.hiddenTrashVersion += 1
        try saveState(state)
    }

    func hiddenTrashIDs() -> Set<UUID> {
        Set(reloadFromDisk().finderHiddenTrash.keys)
    }

    /// Removes hidden-trash entries when an item has been restored in ATProtoDrive
    /// (or removed from the catalog entirely), so restored items reappear in Finder.
    func pruneHiddenTrash(against catalog: DriveCatalog) throws -> Set<UUID> {
        var state = reloadFromDisk()
        var changed = false
        for (id, hiddenDate) in state.finderHiddenTrash {
            guard let item = catalog.items[id],
                  let currentTrashedAt = item.trashedAt,
                  abs(currentTrashedAt.timeIntervalSince(hiddenDate)) < 0.001
            else {
                state.finderHiddenTrash.removeValue(forKey: id)
                changed = true
                continue
            }
        }
        if changed {
            state.hiddenTrashVersion += 1
            try saveState(state)
        }
        return Set(state.finderHiddenTrash.keys)
    }

    func isHidden(item: DriveItem, hiddenIDs: Set<UUID>, in catalog: DriveCatalog) -> Bool {
        if hiddenIDs.contains(item.id) { return true }
        return catalog.ancestors(of: item).contains { hiddenIDs.contains($0.id) }
    }

    func mappedUUID(forClientID clientID: String) -> UUID? {
        reloadFromDisk().clientIDEntries.first(where: { $0.clientID == clientID })?.itemID
    }

    func rememberClientID(_ clientID: String, itemID: UUID) throws {
        var state = reloadFromDisk()
        state.clientIDEntries.removeAll { $0.clientID == clientID }
        state.clientIDEntries.append(ClientIDEntry(clientID: clientID, itemID: itemID))
        if state.clientIDEntries.count > maxClientIDs {
            state.clientIDEntries.removeFirst(state.clientIDEntries.count - maxClientIDs)
        }
        try saveState(state)
    }

    func bumpStateVersion() throws {
        var state = reloadFromDisk()
        state.stateVersion += 1
        try saveState(state)
    }

    /// Permanently removes persisted Finder domain state (including cached item-name
    /// generation snapshots) from disk and clears the in-memory cache.
    func clear() throws {
        cached = nil
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
