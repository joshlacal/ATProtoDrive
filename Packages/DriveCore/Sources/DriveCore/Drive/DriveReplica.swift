import Darwin
import Foundation

/// A complete opt-in copy of one personal Drive. Only the explicitly connected
/// account can sync it. A single atomic file holds both sides of the merge base.
/// The file never contains an access token, a recovery code or a shared Space.
public actor DriveReplica: DriveBlockStorage {
    public enum SyncMode: String, Codable, Equatable, Sendable {
        case fullOffline
        case onDemand
    }

    public struct Status: Equatable, Sendable {
        public let lastSync: Date
        public let pending: Bool
        public let conflicts: [DriveConflictItem]
        public let catalogLevelConflict: Bool

        public init(
            lastSync: Date,
            pending: Bool,
            conflicts: [DriveConflictItem] = [],
            catalogLevelConflict: Bool = false
        ) {
            self.lastSync = lastSync
            self.pending = pending
            self.conflicts = conflicts
            self.catalogLevelConflict = catalogLevelConflict
        }

        public var hasConflicts: Bool { !conflicts.isEmpty || catalogLevelConflict }
        public var conflictItemIDs: Set<UUID> { Set(conflicts.map(\.id)) }

        public func catalogConflictIDs(in catalog: DriveCatalog) -> Set<UUID> {
            var ids = Set<UUID>()
            for conflict in conflicts {
                ids.formUnion(conflict.catalogConflictIDs(in: catalog))
            }
            return ids
        }
    }

    public struct Snapshot: Sendable {
        public let catalog: DriveCatalog
        public let status: Status
        /// Files whose latest version here could not be kept, because its contents are on neither the server nor
        /// this Mac. Stays until someone has seen it.
        public var dropped: [String] = []

        public init(catalog: DriveCatalog, status: Status, dropped: [String] = []) {
            self.catalog = catalog
            self.status = status
            self.dropped = dropped
        }
    }

    public struct ReadState: Sendable {
        public let snapshot: Snapshot
        public let pendingItemIDs: Set<UUID>
        public let baseRevision: Int
        public let syncMode: SyncMode
        public let remoteCheckpoint: DriveRemoteCommitCheckpoint?

        public init(
            snapshot: Snapshot,
            pendingItemIDs: Set<UUID>,
            baseRevision: Int,
            syncMode: SyncMode,
            remoteCheckpoint: DriveRemoteCommitCheckpoint?
        ) {
            self.snapshot = snapshot
            self.pendingItemIDs = pendingItemIDs
            self.baseRevision = baseRevision
            self.syncMode = syncMode
            self.remoteCheckpoint = remoteCheckpoint
        }
    }

    /// What a sync set out to save. It may have been stored even if the sync never heard so.
    private struct Sent: Codable, Sendable {
        var items: [UUID: DriveItem]
        var removed: Set<UUID>

        init(_ merged: DriveCatalog, over latest: DriveCatalog) {
            items = merged.items.filter { latest.items[$0.key] != $0.value }
            removed = Set(latest.items.keys).subtracting(merged.items.keys)
        }

        /// Counts what did arrive as known, so later edits here build on it instead of conflicting with it.
        func received(in base: DriveCatalog, _ server: DriveV3State, _ latest: DriveCatalog) -> DriveCatalog {
            let stored = server.storedItems
            var known = base.items
            for (id, item) in items where stored[id] == item || latest.items[id] == item { known[id] = latest.items[id] }
            for id in removed where latest.items[id] == nil { known[id] = nil }
            return DriveCatalog(revision: base.revision, items: known)
        }
    }

    /// `base` and `edits` of a v3 drive are in stored form. Their block lists are in `Lists`.
    private struct State: Codable, Sendable {
        let schema: Int
        let owner: String
        let generation: Int
        let lastSync: Date
        let base: DriveCatalog
        var edits: DriveCatalog?
        let mode: SyncMode?
        /// The v3 drive this is a copy of. Older apps refuse schema 2, which comes with it.
        var space: String?
        var dropped: [String]?
        /// The state `base` was read from.
        var seen: DriveV3Mark?
        var sent: Sent?
        let remoteCheckpoint: DriveRemoteCommitCheckpoint?
        let conflicts: [DriveConflictItem]?
        let catalogLevelConflict: Bool?

        init(schema: Int, owner: String, generation: Int, lastSync: Date,
             base: DriveCatalog, edits: DriveCatalog?, mode: SyncMode?,
             space: String? = nil, dropped: [String]? = nil,
             seen: DriveV3Mark? = nil, sent: Sent? = nil,
             remoteCheckpoint: DriveRemoteCommitCheckpoint? = nil,
             conflicts: [DriveConflictItem]? = nil,
             catalogLevelConflict: Bool? = nil) {
            self.schema = schema
            self.owner = owner
            self.generation = generation
            self.lastSync = lastSync
            self.base = base
            self.edits = edits
            self.mode = mode
            self.space = space
            self.dropped = dropped
            self.seen = seen
            self.sent = sent
            self.remoteCheckpoint = remoteCheckpoint
            self.conflicts = conflicts
            self.catalogLevelConflict = catalogLevelConflict
        }

        var isValid: Bool {
            switch schema {
            case 1: space == nil && base.isListed && edits?.isListed != false
            case 2: space != nil
            default: false
            }
        }

        var effectiveMode: SyncMode { mode ?? .fullOffline }
        var activeConflicts: [DriveConflictItem] { conflicts ?? [] }
        var hasCatalogLevelConflict: Bool { catalogLevelConflict == true }

        var snapshot: Snapshot {
            Snapshot(
                catalog: (edits ?? base).atRevision(generation),
                status: Status(
                    lastSync: lastSync,
                    pending: edits != nil,
                    conflicts: activeConflicts,
                    catalogLevelConflict: hasCatalogLevelConflict
                ),
                dropped: dropped ?? []
            )
        }
    }

    nonisolated public let ownerKey: String
    nonisolated public let account: String
    private let root: URL
    private let lockURL: URL
    private let syncLockURL: URL
    private let disk: DiskDriveStorage
    private var metadata: URL { root.appendingPathComponent("state.json") }
    private var lists: URL { root.appending(path: "Lists", directoryHint: .isDirectory) }
    /// For `DriveV3StateFile` and `DriveV3Journal`. The sync lock covers both.
    nonisolated public var stateFile: URL { root.appending(path: "server.json") }
    nonisolated public var journalFile: URL { root.appending(path: "uploads.json") }
    private var unusedFile: URL { root.appending(path: "unused.json") }
    private var freedFile: URL { root.appending(path: "freed") }
    private static let day: TimeInterval = 24 * 60 * 60
    private static let maxBytes = 3 * DriveFormat.maximumIndexBytes + 65536
    private struct ValidatedListEntry {
        let fingerprint: FileStatFingerprint
        /// `nil` means the file at this fingerprint is damaged or invalid; otherwise the validated block count.
        let blockCount: Int?
    }

    private var cachedState: (fingerprint: FileStatFingerprint, state: State)?
    private var listsDirectoryCache: (fingerprint: FileStatFingerprint, filenames: Set<String>)?
    private var validatedListCache: [UUID: ValidatedListEntry] = [:]
    public private(set) var stateDecodeCount = 0
    public private(set) var listDecodeCount = 0
    public private(set) var offlineAvailabilityCallCount = 0
    public private(set) var evictLockAcquisitionCount = 0
    public private(set) var evictListDecodeCount = 0

    public nonisolated static func metadataURL(root: URL, account: String) -> URL {
        let key = DriveFormat.digest(Data(account.utf8))
        return root
            .appending(path: key, directoryHint: .isDirectory)
            .appendingPathComponent("state.json")
    }

    public nonisolated static func hasLocalSnapshot(root: URL, account: String) -> Bool {
        FileManager.default.fileExists(atPath: metadataURL(root: root, account: account).path)
    }

    public nonisolated var hasLocalSnapshot: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("state.json").path)
    }

    public init(root: URL, account: String) {
        self.ownerKey = account
        self.account = account
        let key = DriveFormat.digest(Data(account.utf8))
        let directory = root.appending(path: key, directoryHint: .isDirectory)
        self.root = directory
        self.lockURL = root.appendingPathComponent("\(key).lock")
        self.syncLockURL = root.appendingPathComponent("\(key).sync.lock")
        self.disk = DiskDriveStorage(root: directory)
    }

    /// A second app instance or window can still read the old snapshot while
    /// a sync is running. Contending writers fail quickly unless `wait` is set.
    private func lock(at url: URL? = nil, wait timeout: Duration? = nil) async throws -> Int32 {
        let targetURL = url ?? lockURL
        try Task.checkCancellation()
        try DiskDriveStorage.makePrivateDirectory(targetURL.deletingLastPathComponent())
        let fd = open(targetURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        if let timeout {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            var delay: Duration = .milliseconds(50)
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    close(fd)
                    throw DriveError.syncInProgress
                }
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .milliseconds(200))
            }
            return fd
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw DriveError.syncInProgress
        }
        return fd
    }

    private func readStateLocked() async throws -> State? {
        let fd = try await lock(wait: .seconds(5))
        defer { close(fd) }
        return try state()
    }

    private func state() throws -> State? {
        guard let fingerprint = FileStatFingerprint.capture(at: metadata) else {
            cachedState = nil
            guard FileManager.default.fileExists(atPath: metadata.path) else { return nil }
            let bytes = try DiskDriveStorage.readBounded(metadata, maximum: Self.maxBytes)
            return try decodeAndValidateState(from: bytes)
        }
        if let cached = cachedState, cached.fingerprint == fingerprint {
            return cached.state
        }
        let readResult: (data: Data, fingerprint: FileStatFingerprint)
        do {
            readResult = try DiskDriveStorage.readBoundedWithFingerprint(metadata, maximum: Self.maxBytes)
        } catch {
            cachedState = nil
            throw error
        }
        do {
            let saved = try decodeAndValidateState(from: readResult.data)
            cachedState = (readResult.fingerprint, saved)
            return saved
        } catch {
            cachedState = nil
            throw error
        }
    }

    private func decodeAndValidateState(from bytes: Data) throws -> State {
        stateDecodeCount += 1
        guard var saved = try? JSONDecoder().decode(State.self, from: bytes),
              saved.isValid, saved.owner == account, (1...999_999_999_999).contains(saved.generation),
              saved.edits == nil || saved.edits?.revision == saved.generation else { throw DriveError.invalidData }
        // Make legacy pending copies usable by every reader, including merge and on-demand list lookup.
        if saved.space != nil { saved.edits = try saved.edits?.resolvingCopySources() }
        return saved
    }

    private func write(_ value: State) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= Self.maxBytes else { throw DriveError.tooLarge }
        try Task.checkCancellation()
        do {
            try PrivateFileStorage.writePrivateFile(data, to: metadata)
        } catch {
            cachedState = nil
            throw error
        }
        var cachedValue = value
        if cachedValue.space != nil {
            cachedValue.edits = try cachedValue.edits?.resolvingCopySources()
        }
        if let fingerprint = FileStatFingerprint.capture(at: metadata) {
            cachedState = (fingerprint, cachedValue)
        } else {
            cachedState = nil
        }
    }

    private static func pendingItemIDs(in current: State) -> Set<UUID> {
        guard let edits = current.edits else { return [] }
        var ids = Set<UUID>()
        for (id, item) in edits.items where current.base.items[id] != item {
            ids.insert(id)
        }
        for id in current.base.items.keys where edits.items[id] == nil {
            ids.insert(id)
        }
        return ids
    }

    public func readState() throws -> ReadState? {
        guard let current = try state() else { return nil }
        return ReadState(
            snapshot: current.snapshot,
            pendingItemIDs: Self.pendingItemIDs(in: current),
            baseRevision: current.base.revision,
            syncMode: current.effectiveMode,
            remoteCheckpoint: current.remoteCheckpoint
        )
    }

    public func snapshot() throws -> Snapshot? { try state()?.snapshot }

    /// Whether this is a copy of a drive in the format before storage v3.
    public func copiesCurrentDrive() throws -> Bool { try state().map { $0.space == nil } ?? false }

    public func syncMode() throws -> SyncMode? { try state()?.effectiveMode }

    public func baseRevision() throws -> Int? { try state()?.base.revision }

    public func remoteCheckpoint() throws -> DriveRemoteCommitCheckpoint? { try state()?.remoteCheckpoint }

    public func recordRemoteCheckpoint(_ checkpoint: DriveRemoteCommitCheckpoint, waitForLock: Duration? = nil) async throws {
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        guard let current = try state(),
              current.base.revision == checkpoint.revision,
              current.remoteCheckpoint != checkpoint else { return }
        try write(State(
            schema: 1,
            owner: account,
            generation: current.generation,
            lastSync: current.lastSync,
            base: current.base,
            edits: current.edits,
            mode: current.effectiveMode,
            remoteCheckpoint: checkpoint,
            conflicts: current.conflicts,
            catalogLevelConflict: current.catalogLevelConflict
        ))
    }

    /// Persists or clears the catalog-level conflict flag in replica metadata so
    /// Finder extensions, background sync, and the main app share the same conflict state.
    /// When `onlyIfLastSyncEquals` or `onlyIfBaseRevisionEquals` is supplied, the write is
    /// skipped if a newer sync has already superseded that baseline.
    @discardableResult
    public func setCatalogLevelConflict(
        _ active: Bool,
        waitForLock: Duration? = .seconds(5),
        onlyIfLastSyncEquals expectedLastSync: Date? = nil,
        onlyIfBaseRevisionEquals expectedBaseRevision: Int? = nil
    ) async throws -> Snapshot? {
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        guard let current = try state() else { return nil }
        if let expectedLastSync, current.lastSync != expectedLastSync {
            return current.snapshot
        }
        if let expectedBaseRevision, current.base.revision != expectedBaseRevision {
            return current.snapshot
        }
        let nextValue: Bool? = active ? true : nil
        guard current.catalogLevelConflict != nextValue else { return current.snapshot }
        let updated = State(
            schema: current.schema,
            owner: current.owner,
            generation: current.generation,
            lastSync: current.lastSync,
            base: current.base,
            edits: current.edits,
            mode: current.effectiveMode,
            space: current.space,
            dropped: current.dropped,
            seen: current.seen,
            sent: current.sent,
            remoteCheckpoint: current.remoteCheckpoint,
            conflicts: current.conflicts,
            catalogLevelConflict: nextValue
        )
        try write(updated)
        return updated.snapshot
    }

    public func pendingItemIDs() throws -> Set<UUID> {
        guard let current = try state() else { return [] }
        return Self.pendingItemIDs(in: current)
    }

    public func localDisk() -> DiskDriveStorage { disk }

    public func hybridReadable(remote: any DriveStorage) -> DriveHybridReadable {
        DriveHybridReadable(local: self, remote: remote)
    }

    public func cacheBlock(_ data: Data, key: String) async throws {
        let fd = try await lock(wait: .seconds(5))
        defer { close(fd) }
        guard FileManager.default.fileExists(atPath: metadata.path) else { throw DriveError.offline }
        try await disk.put(data, key: key)
    }

    /// Someone has read which edits were dropped.
    public func acknowledgeDropped() async throws {
        let fd = try await lock(wait: .seconds(10))
        defer { close(fd) }
        guard var current = try state(), current.dropped != nil else { return }
        current.dropped = nil
        try write(current)
    }

    // MARK: Block lists

    private func invalidateListCaches(removedIDs: [UUID]? = nil) {
        listsDirectoryCache = nil
        if let removedIDs {
            for id in removedIDs {
                validatedListCache.removeValue(forKey: id)
            }
        } else {
            validatedListCache.removeAll()
        }
    }

    private func listsDirectoryFilenames() -> Set<String> {
        guard let dirFingerprint = FileStatFingerprint.captureDirectory(at: lists) else {
            listsDirectoryCache = nil
            if !validatedListCache.isEmpty {
                validatedListCache.removeAll()
            }
            return []
        }
        if let cached = listsDirectoryCache, cached.fingerprint == dirFingerprint {
            return cached.filenames
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: lists.path)) ?? []
        let filenames = Set(entries.filter { $0.hasSuffix(".json") })
        listsDirectoryCache = (dirFingerprint, filenames)
        if !validatedListCache.isEmpty {
            validatedListCache = validatedListCache.filter { id, _ in
                filenames.contains("\(id.uuidString).json")
            }
        }
        return filenames
    }

    private func hasValidList(_ id: UUID, expectedBlockCount: Int, directoryFilenames: Set<String>? = nil) -> Bool {
        let filename = "\(id.uuidString).json"
        if let directoryFilenames, !directoryFilenames.contains(filename) {
            validatedListCache.removeValue(forKey: id)
            return false
        }
        let file = lists.appending(path: filename)
        guard let fingerprint = FileStatFingerprint.capture(at: file) else {
            validatedListCache.removeValue(forKey: id)
            return false
        }
        if let cached = validatedListCache[id], cached.fingerprint == fingerprint {
            return cached.blockCount == expectedBlockCount
        }
        guard let readResult = try? DiskDriveStorage.readBoundedWithFingerprint(file, maximum: DriveFormat.maximumIndexBytes) else {
            validatedListCache.removeValue(forKey: id)
            return false
        }
        listDecodeCount += 1
        if let decoded = try? JSONDecoder().decode([String].self, from: readResult.data),
           decoded.allSatisfy(DriveFormat.isDigest) {
            validatedListCache[id] = ValidatedListEntry(fingerprint: readResult.fingerprint, blockCount: decoded.count)
            return decoded.count == expectedBlockCount
        }
        validatedListCache[id] = ValidatedListEntry(fingerprint: readResult.fingerprint, blockCount: nil)
        return false
    }

    private func hasValidList(of version: DriveVersion, directoryFilenames: Set<String>? = nil) -> Bool {
        let expected = version.blockCount
        if hasValidList(version.id, expectedBlockCount: expected, directoryFilenames: directoryFilenames) {
            return true
        }
        if let copyOf = version.copyOf {
            return hasValidList(copyOf, expectedBlockCount: expected, directoryFilenames: directoryFilenames)
        }
        return false
    }

    /// Nil when missing or damaged. A list is written after its blocks, so having it means having them.
    private func list(_ id: UUID, of version: DriveVersion) -> [String]? {
        let file = lists.appending(path: "\(id.uuidString).json")
        guard let readResult = try? DiskDriveStorage.readBoundedWithFingerprint(file, maximum: DriveFormat.maximumIndexBytes) else {
            validatedListCache.removeValue(forKey: id)
            return nil
        }
        listDecodeCount += 1
        guard let list = try? JSONDecoder().decode([String].self, from: readResult.data),
              list.allSatisfy(DriveFormat.isDigest) else {
            validatedListCache[id] = ValidatedListEntry(fingerprint: readResult.fingerprint, blockCount: nil)
            return nil
        }
        validatedListCache[id] = ValidatedListEntry(fingerprint: readResult.fingerprint, blockCount: list.count)
        guard (try? version.validate(list: list)) != nil else { return nil }
        return list
    }

    private func list(of version: DriveVersion) -> [String]? {
        list(version.id, of: version) ?? version.copyOf.flatMap { list($0, of: version) }
    }

    private func write(_ list: [String], of version: DriveVersion) throws {
        let file = lists.appending(path: "\(version.id.uuidString).json")
        try JSONEncoder().encode(list).writePrivately(to: file)
        listsDirectoryCache = nil
        if let fingerprint = FileStatFingerprint.capture(at: file) {
            validatedListCache[version.id] = ValidatedListEntry(fingerprint: fingerprint, blockCount: list.count)
        } else {
            validatedListCache.removeValue(forKey: version.id)
        }
    }

    public func blocks(of version: DriveVersion) async throws -> [String] {
        if let blocks = version.blocks { return blocks }
        guard let list = list(of: version) else { throw DriveError.offline }
        return list
    }

    public func contains(_ version: DriveVersion) async -> Bool {
        if version.blocks == nil {
            return hasValidList(of: version)
        }
        return await disk.contains(version)
    }

    /// Checks whether all given files are locally available in a single actor hop,
    /// reusing the validated `Lists/` directory and fingerprint cache.
    public func areAllAvailableOffline(_ files: [DriveItem]) async -> Bool {
        guard !files.isEmpty else { return true }
        guard (try? state()) != nil else { return false }
        var directoryFilenames: Set<String>?
        for file in files {
            guard let current = file.current, current.size > 0 else { continue }
            let isAvailable: Bool
            if current.blocks == nil {
                if directoryFilenames == nil {
                    directoryFilenames = listsDirectoryFilenames()
                }
                isAvailable = hasValidList(of: current, directoryFilenames: directoryFilenames)
            } else {
                isAvailable = await disk.contains(current)
            }
            if !isAvailable {
                return false
            }
        }
        return true
    }

    /// Checks whether every block for `version` is stored and verified locally via `holds(_:)`.
    public func hasAllBlocksLocally(for version: DriveVersion) async -> Bool {
        guard version.size > 0 else { return true }
        guard let blockKeys = try? await blocks(of: version) else { return false }
        for key in blockKeys {
            guard await holds(key) else { return false }
        }
        return true
    }

    /// Returns the IDs of items in `catalog` whose current contents are completely cached locally,
    /// verified block-by-block via `holds(_:)`. Folders are considered cached when all non-trashed
    /// descendant files (if any) are cached locally.
    public func localBlockAvailability(for catalog: DriveCatalog) async -> Set<UUID> {
        guard (try? state()) != nil else { return [] }
        var cachedFiles = Set<UUID>()
        var allNonTrashedFiles: [DriveItem] = []
        for item in catalog.items.values where !item.isFolder {
            if !catalog.isTrashed(item) {
                allNonTrashedFiles.append(item)
            }
            if let current = item.current {
                let isAvailable = current.size == 0 ? true : await hasAllBlocksLocally(for: current)
                if isAvailable {
                    cachedFiles.insert(item.id)
                }
            } else {
                cachedFiles.insert(item.id)
            }
        }
        var available = cachedFiles
        for item in catalog.items.values where item.isFolder {
            let descendants = allNonTrashedFiles.filter { file in
                catalog.ancestors(of: file).contains(where: { $0.id == item.id })
            }
            if descendants.allSatisfy({ cachedFiles.contains($0.id) }) {
                available.insert(item.id)
            }
        }
        return available
    }

    /// Returns the IDs of non-trashed items in `catalog` whose current contents are cached locally on disk.
    /// Folders are included when all non-trashed descendant files (if any) have their current blocks cached locally.
    /// Explicit user pin intent is tracked separately in `DriveDomainStateStore.pinnedItemIDs`.
    public func offlineItemAvailability(for catalog: DriveCatalog) async -> Set<UUID> {
        let hierarchy = DriveCatalogHierarchy(catalog: catalog)
        return await offlineItemAvailability(for: catalog, hierarchy: hierarchy)
    }

    /// Single-pass `O(N + F)` offline availability computation reusing a prebuilt `DriveCatalogHierarchy`.
    public func offlineItemAvailability(for catalog: DriveCatalog, hierarchy: DriveCatalogHierarchy) async -> Set<UUID> {
        guard (try? state()) != nil else { return [] }
        offlineAvailabilityCallCount += 1

        var cachedFiles = Set<UUID>()
        var unavailableFolders = Set<UUID>()
        var directoryFilenames: Set<String>?

        for item in hierarchy.activeFiles {
            let isAvailable: Bool
            if let current = item.current, current.size > 0 {
                if current.blocks == nil {
                    if directoryFilenames == nil {
                        directoryFilenames = listsDirectoryFilenames()
                    }
                    isAvailable = hasValidList(of: current, directoryFilenames: directoryFilenames)
                } else {
                    isAvailable = await disk.contains(current)
                }
            } else {
                isAvailable = true
            }
            if isAvailable {
                cachedFiles.insert(item.id)
            } else {
                // Propagate upward once per folder; stops immediately on already-marked ancestors.
                var cursor = item.parent
                while let folderID = cursor {
                    guard unavailableFolders.insert(folderID).inserted else { break }
                    cursor = catalog.items[folderID]?.parent
                }
            }
        }

        var pinned = cachedFiles
        for folder in hierarchy.activeFolders where !unavailableFolders.contains(folder.id) {
            pinned.insert(folder.id)
        }
        return pinned
    }

    /// Downloads and caches the current version of `item` (or all non-trashed descendant files for a folder) locally.
    public func pinItem(_ item: DriveItem, in catalog: DriveCatalog, from remote: any DriveStorage,
                        progress: @escaping DriveProgress = { _, _ in }) async throws {
        try await pinItems([item], in: catalog, from: remote, progress: progress)
    }

    /// Downloads and caches the current versions of `items` (and active descendant files for folders) locally.
    /// Fetches and verifies remote blocks and writes content-addressed blocks to `Objects/` outside `flock(2)`,
    /// acquiring `flock(2)` only briefly to read replica state and commit each validated `Lists/<version.id>.json` marker.
    public func pinItems(_ items: [DriveItem], in catalog: DriveCatalog, from remote: any DriveStorage,
                         progress: @escaping DriveProgress = { _, _ in }) async throws {
        try Task.checkCancellation()
        guard !items.isEmpty else { return }

        let isV3: Bool
        do {
            let fd = try await lock(wait: .seconds(10))
            defer { close(fd) }
            guard let current = try state() else { throw DriveError.offline }
            isV3 = current.space != nil
        }

        let hierarchy = items.contains(where: \.isFolder) ? DriveCatalogHierarchy(catalog: catalog) : nil
        var seenItemIDs = Set<UUID>()
        var targets: [DriveItem] = []
        for item in items {
            if item.isFolder {
                if let hierarchy {
                    for file in hierarchy.activeDescendantFiles(of: item.id) where seenItemIDs.insert(file.id).inserted {
                        targets.append(file)
                    }
                }
            } else if seenItemIDs.insert(item.id).inserted {
                targets.append(item)
            }
        }

        var seenVersionIDs = Set<UUID>()
        let versions = targets.compactMap(\.current).filter { $0.size > 0 && seenVersionIDs.insert($0.id).inserted }
        let total = versions.reduce(Int64(0)) { $0 + $1.size }
        var done: Int64 = 0
        let disk = self.disk

        for version in versions {
            try Task.checkCancellation()
            if isV3 {
                if hasValidList(version.id, expectedBlockCount: version.blockCount) {
                    continue
                }
                if let existingList = list(of: version) {
                    let fd = try await lock(wait: .seconds(10))
                    defer { close(fd) }
                    guard try state() != nil else { throw DriveError.offline }
                    try write(existingList, of: version)
                    continue
                }
                // Network downloads and content-addressed disk writes execute outside `flock(2)`.
                let parts = try await remote.parts(of: version)
                try await DriveBlockRunner.run(
                    parts,
                    operation: { part in
                        try Task.checkCancellation()
                        let claimed = await disk.claim(part.key)
                        if !claimed {
                            let bytes = try await remote.verified(part)
                            try Task.checkCancellation()
                            try await disk.put(bytes, key: part.key)
                        }
                        return Int64(part.size)
                    },
                    onComplete: { added in
                        done += added
                        progress(done, total)
                    }
                )
                try Task.checkCancellation()
                let keys = parts.map(\.key)
                try version.validate(list: keys)
                let fd = try await lock(wait: .seconds(10))
                defer { close(fd) }
                guard try state() != nil else { throw DriveError.offline }
                try write(keys, of: version)
            } else {
                let parts = try await remote.parts(of: version)
                try await DriveBlockRunner.run(
                    parts,
                    operation: { part in
                        try Task.checkCancellation()
                        let claimed = await disk.claim(part.key)
                        if !claimed {
                            let bytes = try await remote.verified(part)
                            try Task.checkCancellation()
                            try await disk.put(bytes, key: part.key)
                        }
                        return Int64(part.size)
                    },
                    onComplete: { added in
                        done += added
                        progress(done, total)
                    }
                )
            }
        }
    }

    /// Removes locally cached blocks for `item` (or descendant files if folder) when already synced to a v3 Space.
    /// Refuses to evict items with unsynced local edits so local changes are never lost.
    /// Preserves shared version or `copyOf` list references, validates all remaining lists before deleting anything,
    /// and scopes block deletion to the evicted versions while honoring the staging grace period.
    public func evictItem(_ item: DriveItem, in catalog: DriveCatalog, now: Date = Date()) async throws -> Int64 {
        try await evictItems([item], in: catalog, now: now)
    }

    /// Batch eviction for multiple items/folders in a single `flock(2)` cycle and a single `O(L)` pass over `Lists/`.
    /// Preserves all eviction safety invariants: refuses pending edits, protects shared/copyOf list references,
    /// validates every remaining list before removing anything, and honors the 24-hour staging grace period.
    public func evictItems(_ items: [DriveItem], in catalog: DriveCatalog, now: Date = Date()) async throws -> Int64 {
        try await evictItemsDetailed(items, in: catalog, now: now).reclaimedBytes
    }

    /// Batch eviction returning both reclaimed bytes and the set of target item IDs whose local list file was removed.
    public func evictItemsDetailed(_ items: [DriveItem], in catalog: DriveCatalog, now: Date = Date()) async throws -> (reclaimedBytes: Int64, evictedItemIDs: Set<UUID>) {
        try Task.checkCancellation()
        guard !items.isEmpty else { return (0, []) }
        let fd = try await lock(wait: .seconds(10))
        defer { close(fd) }
        evictLockAcquisitionCount += 1

        guard let current = try state(), current.space != nil else { throw DriveError.pendingChanges }
        let pending = Self.pendingItemIDs(in: current)
        let liveCatalog = current.snapshot.catalog

        let hasFolders = items.contains(where: \.isFolder)
        let catalogHierarchy = hasFolders ? DriveCatalogHierarchy(catalog: catalog) : nil
        let liveHierarchy = hasFolders ? DriveCatalogHierarchy(catalog: liveCatalog) : nil

        var candidateIDs = Set<UUID>()
        for item in items {
            if pending.contains(item.id) {
                throw DriveError.pendingChanges
            }
            if item.isFolder {
                if let catalogHierarchy {
                    for file in catalogHierarchy.activeDescendantFiles(of: item.id) {
                        candidateIDs.insert(file.id)
                    }
                }
                if let liveHierarchy {
                    for file in liveHierarchy.activeDescendantFiles(of: item.id) {
                        candidateIDs.insert(file.id)
                    }
                }
            } else {
                candidateIDs.insert(item.id)
            }
        }

        let itemsByID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let targets: [DriveItem] = candidateIDs.compactMap { id in
            liveCatalog.items[id] ?? catalog.items[id] ?? itemsByID[id]
        }
        if targets.contains(where: { pending.contains($0.id) }) {
            throw DriveError.pendingChanges
        }
        guard FileManager.default.fileExists(atPath: lists.path) else { return (0, []) }

        let selectedVersions = targets.compactMap(\.current).filter { $0.size > 0 }
        guard !selectedVersions.isEmpty else { return (0, []) }

        let targetIDs = Set(targets.map(\.id))
        let selectedVersionIDs = Set(selectedVersions.map(\.id))
        func isSelectedCurrentVersion(_ version: DriveVersion, of candidate: DriveItem) -> Bool {
            targetIDs.contains(candidate.id)
                && candidate.current?.id == version.id
                && selectedVersionIDs.contains(version.id)
        }

        // Preserve any list still referenced directly or via `copyOf` by another item, pending duplicate, or older version.
        var retainedListIDs = Set<UUID>()
        for sourceCatalog in [current.base, current.edits].compactMap({ $0 }) {
            for candidate in sourceCatalog.items.values {
                for version in candidate.versions where !isSelectedCurrentVersion(version, of: candidate) {
                    retainedListIDs.insert(version.id)
                    if let copyOf = version.copyOf {
                        retainedListIDs.insert(copyOf)
                    }
                }
            }
        }

        let candidateListIDs = Set(selectedVersions.flatMap { [$0.id, $0.copyOf].compactMap { $0 } })
        let removableListIDs = candidateListIDs.subtracting(retainedListIDs)
        guard !removableListIDs.isEmpty else { return (0, []) }
        let removableListNames = Set(removableListIDs.map { "\($0.uuidString).json" })

        var neededBlocks = Set<String>()
        var candidateBlocks = Set<String>()
        var removableFiles: [URL] = []

        for name in try FileManager.default.contentsOfDirectory(atPath: lists.path) where name.hasSuffix(".json") {
            try Task.checkCancellation()
            let file = lists.appending(path: name)
            if removableListNames.contains(name) {
                removableFiles.append(file)
                evictListDecodeCount += 1
                if let bytes = try? DiskDriveStorage.readBounded(file, maximum: DriveFormat.maximumIndexBytes),
                   let blockList = try? JSONDecoder().decode([String].self, from: bytes),
                   blockList.allSatisfy(DriveFormat.isDigest) {
                    candidateBlocks.formUnion(blockList)
                }
                continue
            }
            // Without every remaining list, nobody knows which blocks are still needed.
            evictListDecodeCount += 1
            guard let bytes = try? DiskDriveStorage.readBounded(file, maximum: DriveFormat.maximumIndexBytes),
                  let blockList = try? JSONDecoder().decode([String].self, from: bytes),
                  blockList.allSatisfy(DriveFormat.isDigest) else { return (0, []) }
            neededBlocks.formUnion(blockList)
        }

        guard !removableFiles.isEmpty else { return (0, []) }

        // Lists go first, because having one means having its blocks.
        var removedFileNames = Set<String>()
        var removedUUIDs: [UUID] = []
        for file in removableFiles {
            try FileManager.default.removeItem(at: file)
            let filename = file.lastPathComponent
            removedFileNames.insert(filename)
            if let stem = filename.split(separator: ".").first, let uuid = UUID(uuidString: String(stem)) {
                removedUUIDs.append(uuid)
            }
        }
        invalidateListCaches(removedIDs: removedUUIDs)

        var evictedItemIDs = Set<UUID>()
        for target in targets {
            guard let version = target.current, version.size > 0 else { continue }
            let versionName = "\(version.id.uuidString).json"
            let copyName = version.copyOf.map { "\($0.uuidString).json" }
            if removedFileNames.contains(versionName) || (copyName.map(removedFileNames.contains) ?? false) {
                evictedItemIDs.insert(target.id)
            }
        }

        // Finder stores blocks before it saves the file that uses them; preserve the staging grace period
        // and only consider blocks referenced by the evicted lists.
        let date = now - Self.day
        let freed = try await disk.removeBlocks(candidateBlocks, except: neededBlocks, storedBefore: date)
        return (freed, evictedItemIDs)
    }

    /// Records that this Mac has every block of a version.
    public func remember(_ blocks: [String], of version: DriveVersion) async throws {
        try version.validate(list: blocks)
        guard version.size > 0, list(version.id, of: version) != blocks else { return }
        guard await disk.contains(DriveVersion(id: version.id, date: version.date, size: version.size, blocks: blocks)) else {
            throw DriveError.invalidBlock
        }
        try write(blocks, of: version)
    }

    /// Copies one version here unless it is here already.
    private func keep(_ version: DriveVersion, from source: any DriveReadable, progress: (Int64) -> Void = { _ in }) async throws {
        guard version.size > 0, list(version.id, of: version) == nil else { return }
        if let list = list(of: version) { return try write(list, of: version) }
        let parts = try await source.parts(of: version)
        for part in parts {
            try Task.checkCancellation()
            if await !disk.claim(part.key) { try await disk.put(source.verified(part), key: part.key) }
            progress(Int64(part.size))
        }
        try write(parts.map(\.key), of: version)
    }

    public func load() throws -> DriveCatalog {
        guard let current = try state() else { throw DriveError.offline }
        return current.snapshot.catalog
    }

    public func get(_ key: String) async throws -> Data {
        do {
            return try await disk.get(key)
        } catch {
            let nsError = error as NSError
            let isMissingFile = (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
            if isMissingFile {
                throw DriveError.offline
            }
            throw error
        }
    }

    public func put(_ data: Data, key: String) async throws {
        let fd = try await lock(wait: .seconds(5))
        defer { close(fd) }
        guard FileManager.default.fileExists(atPath: metadata.path) else { throw DriveError.offline }
        try await disk.put(data, key: key)
    }

    public func holds(_ key: String) async -> Bool { await disk.holds(key) }

    public func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                       progress: @escaping DriveProgress) async throws -> DriveCatalog {
        guard try load().revision == before.revision else { throw DriveError.conflict }
        if try state()?.space == nil {
            try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
        } else {
            let known = Set(before.items.values.flatMap { $0.versions.map(\.id) })
            let new = try catalog.resolvingCopySources().items.values.flatMap(\.versions).filter { !known.contains($0.id) }
            let total = new.reduce(Int64(0)) { $0 + $1.size }
            var done: Int64 = 0
            for version in new {
                do { try await keep(version, from: source) }
                catch where version.copyOf.map(known.contains) == true { try Task.checkCancellation() } // The server has it.
                done += version.size
                progress(done, total)
            }
        }
        try await commit(catalog, replacing: before.revision, waitForLock: nil)
        return try load()
    }

    public func commit(_ catalog: DriveCatalog, replacing revision: Int, waitForLock: Duration?) async throws {
        let fd = try await lock(wait: waitForLock ?? .seconds(5))
        defer { close(fd) }
        guard let before = try state(), before.generation == revision, catalog.revision == revision + 1 else {
            throw DriveError.conflict
        }
        var catalog = catalog
        if before.space == nil {
            guard catalog.isListed else { throw DriveError.invalidData }
            try catalog.validate()
        } else {
            try catalog.validate()
            catalog = try catalog.resolvingCopySources()
            let known = Set(before.snapshot.catalog.items.values.flatMap { $0.versions.map(\.id) })
            for version in catalog.items.values.flatMap(\.versions) where version.size > 0 && !known.contains(version.id) {
                if let blocks = version.blocks { try await remember(blocks, of: version) }
                guard version.copyOf.map(known.contains) == true || list(of: version) != nil else { throw DriveError.invalidBlock }
            }
            catalog = catalog.storedForm()
        }
        let pending = before.base.items == catalog.items ? nil : catalog
        try write(State(schema: before.schema, owner: account, generation: catalog.revision, lastSync: before.lastSync,
                        base: before.base, edits: pending, mode: before.effectiveMode,
                        space: before.space, dropped: before.dropped, seen: before.seen, sent: before.sent,
                        remoteCheckpoint: before.remoteCheckpoint, conflicts: before.conflicts,
                        catalogLevelConflict: before.catalogLevelConflict))
    }

    private static func combineConflicts(
        existing: [DriveConflictItem],
        new: [DriveConflictItem],
        latest: DriveCatalog
    ) -> [DriveConflictItem] {
        var byID: [UUID: DriveConflictItem] = [:]
        for prior in existing {
            let currentRemote = latest.items[prior.id] ?? prior.remoteItem
            if let local = prior.localItem, latest.items[prior.id] == local {
                continue
            }
            byID[prior.id] = DriveConflictItem(
                id: prior.id,
                relativePath: prior.relativePath,
                reason: prior.reason,
                localItem: prior.localItem,
                remoteItem: currentRemote
            )
        }
        for item in new {
            byID[item.id] = item
        }
        return byID.values.sorted { lhs, rhs in
            let order = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }

    /// Enabling requires an explicit request. Failure never creates an empty
    /// offline Drive or replaces the last good snapshot with an incomplete one.
    /// When `downloadAllBlocks` is `false` (Finder on-demand mode), untouched remote
    /// blocks are fetched only when opened while local edits still upload completely.
    /// Non-conflicting edits are merged and published even when other items collide;
    /// unresolved per-item conflicts are persisted in replica state without discarding
    /// their local block data.
    public func sync(with remote: any DriveStorage, owner: String, enable: Bool = false,
                     downloadAllBlocks: Bool = true, waitForLock: Duration? = nil,
                     progress: @escaping DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard owner == account else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let previous = try await readStateLocked()
        guard previous != nil || enable else { throw DriveError.offline }
        // A copy of another drive has nothing to compare with.
        if let previous, previous.space != remote.v3Space { throw DriveError.offlineConflict }
        let validCheckpoint = previous?.remoteCheckpoint.flatMap { checkpoint in
            checkpoint.revision == previous?.base.revision ? checkpoint : nil
        }
        if let space = remote as? SpaceDriveStorage, !space.hasActiveSyncPass {
            return try await space.withSyncPass(checkpoint: validCheckpoint) {
                try await syncLocked(previous: previous, remote: remote, downloadAllBlocks: downloadAllBlocks, progress: progress)
            }.value
        }
        return try await syncLocked(previous: previous, remote: remote, downloadAllBlocks: downloadAllBlocks, progress: progress)
    }

    private func syncLocked(previous: State?, remote: any DriveStorage, downloadAllBlocks: Bool,
                            progress: @escaping DriveProgress) async throws -> Snapshot {
        let targetMode: SyncMode
        if let previous {
            targetMode = (previous.effectiveMode == .fullOffline || downloadAllBlocks) ? .fullOffline : .onDemand
        } else {
            targetMode = downloadAllBlocks ? .fullOffline : .onDemand
        }
        let shouldDownloadAll = targetMode == .fullOffline
        if remote.v3Space != nil {
            // Nobody else needs the copy before it exists.
            return try await DriveV3PacedHost.$neverWaits.withValue(previous != nil) {
                try await exchange(before: previous, with: remote, mode: targetMode, progress: progress)
            }
        }
        let latest = try await remote.load()
        if let previous, let edits = previous.edits {
            let mergeResult = try DriveCatalog.mergeWithConflicts(base: previous.base, local: edits, remote: latest)
            let combined = Self.combineConflicts(existing: previous.activeConflicts, new: mergeResult.conflicts, latest: latest)
            return try await exchange(before: previous, latest: latest, merged: mergeResult.catalog,
                                      conflicts: combined, remote: remote,
                                      mode: targetMode, downloadAllBlocks: shouldDownloadAll, progress: progress)
        }
        if let previous {
            guard latest.revision >= previous.base.revision,
                  latest.revision != previous.base.revision || latest == previous.base,
                  previous.base.items.keys.allSatisfy({ latest.items[$0] != nil }) else { throw DriveError.offlineConflict }
            let carried = Self.combineConflicts(existing: previous.activeConflicts, new: [], latest: latest)
            return try await exchange(before: previous, latest: latest, merged: latest,
                                      conflicts: carried, remote: remote,
                                      mode: targetMode, downloadAllBlocks: shouldDownloadAll, progress: progress)
        }
        return try await exchange(before: previous, latest: latest, merged: latest,
                                  conflicts: [], remote: remote,
                                  mode: targetMode, downloadAllBlocks: shouldDownloadAll, progress: progress)
    }

    /// Before anything is sent, `state.json` gets the merged result as edits to what the server had. After an
    /// interruption the next sync continues from there. Another Mac may save meanwhile, so it is tried three times.
    private func exchange(before original: State?, with remote: any DriveStorage, mode: SyncMode, keepsEdits: Bool = true,
                          dropped skipped: [String] = [], progress: @escaping DriveProgress) async throws -> Snapshot {
        let drive: DriveV3Storage
        if let direct = remote as? DriveV3Storage {
            drive = direct
        } else if let team = remote as? TeamDriveStorage {
            drive = team.v3Storage
        } else {
            throw DriveError.unsupportedServer
        }
        var attempt = 1, before = original
        while true {
            if let team = remote as? TeamDriveStorage {
                try await team.checkPolicy()
            }
            let server = try await drive.received(), latest = try server.catalog()
            let there = Set(latest.items.values.flatMap { $0.versions.map(\.id) })
            var merged = latest, dropped = skipped
            if keepsEdits, let before {
                (merged, dropped) = try await merge(before, server, latest)
                let gone = withoutGone(merged, there: there, synced: before.base)
                merged = gone.catalog
                dropped += gone.names
                dropped = (before.dropped ?? []) + dropped.sorted()
            }
            let versions = merged.items.values.flatMap(\.versions)
            let download = mode == .fullOffline ? versions.filter { there.contains($0.id) && list($0.id, of: $0) == nil } : []
            let received = download.reduce(Int64(0)) { $0 + $1.size }
            let total = versions.reduce(received) { $0 + (there.contains($1.id) ? 0 : $1.size) }
            var done: Int64 = 0
            progress(0, total)
            for version in download {
                try await keep(version, from: remote) {
                    done += $0
                    progress(done, total)
                }
            }
            // Give copies lists of their own, since the server's versions don't say what they were copied from.
            for version in versions where version.copyOf != nil && version.size > 0 {
                if list(version.id, of: version) == nil, let list = list(of: version) { try write(list, of: version) }
            }
            try Task.checkCancellation()
            if keepsEdits, let current = before, merged.items != latest.items {
                let stateFD = try await lock(wait: .seconds(5))
                defer { close(stateFD) }
                guard try state() != nil else { throw DriveError.offline }
                let generation = current.generation + (current.snapshot.catalog.items == merged.items ? 0 : 1)
                let next = State(schema: 2, owner: account, generation: generation, lastSync: current.lastSync, base: latest,
                                 edits: merged.atRevision(generation), mode: current.effectiveMode, space: current.space,
                                 dropped: dropped.isEmpty ? nil : dropped, seen: server.mark, sent: Sent(merged, over: latest))
                try write(next)
                before = next
            }
            do {
                var published = merged.items == latest.items ? latest
                    : try await remote.save(merged, replacing: latest, from: self) { sent, _ in progress(received + sent, total) }
                // Cleaning up never fails a sync. It moves the revision when it removes something.
                if let cleaned = try? await drive.cleanUp(seen: unusedFile),
                   cleaned.items == published.items { published = cleaned }
                let result = try await finish(before, published, mode: mode, space: remote.v3Space, dropped: dropped,
                                              seen: drive.mark(of: published.revision))
                try? await freeSpaceIfNeeded(original, published)
                return result
            } catch DriveError.conflict where attempt < 3 {
                attempt += 1
            }
        }
    }

    private func merge(_ before: State, _ server: DriveV3State, _ latest: DriveCatalog) async throws -> (DriveCatalog, [String]) {
        let local = before.edits ?? before.base
        let found = Set(((try? FileManager.default.contentsOfDirectory(atPath: lists.path)) ?? []))
        @Sendable func has(_ version: DriveVersion) -> Bool {
            version.size == 0 || [version.id, version.copyOf].compactMap { $0 }.contains { found.contains("\($0.uuidString).json") }
        }
        let digest = before.seen.flatMap { $0.sequence == before.base.revision ? $0.digest : nil }
        if !server.history.includes(before.base.revision, digest: digest, before: server.sequence) {
            // The server was restored, and has gone on from there. What it lacks was lost, not deleted.
            let stored = server.storedVersions, base = before.base.items
            let repair = try await DriveRepair(
                server: server, local: local, edited: Set(local.items.values.filter { base[$0.id] != $0 }.map(\.id)),
                removed: Set(base.keys.filter { local.items[$0] == nil && latest.items[$0] == base[$0] })
            ) { version in
                has(version) || [version.id, version.copyOf].compactMap { $0 }.contains { stored[$0]?.size == version.size }
            }
            return (repair.catalog, (repair.lost + repair.outdated).map(\.name))
        }
        let base = before.sent?.received(in: before.base, server, latest) ?? before.base
        let merge = try DriveMerge(base: base, local: local, remote: latest, stored: server.storedItems, hasContents: has)
        return (merge.catalog, merge.dropped.map(\.name))
    }

    /// Leaves out versions that were deleted for good elsewhere before their contents arrived here, such as those
    /// of a duplicate made offline. Names the files whose newest version that was.
    private func withoutGone(_ catalog: DriveCatalog, there: Set<UUID>, synced: DriveCatalog) -> (catalog: DriveCatalog, names: [String]) {
        let known = Set(synced.items.values.flatMap { $0.versions.map(\.id) })
        var items = catalog.items, names: [String] = []
        for item in catalog.items.values {
            let kept = item.versions.filter { version in
                version.size == 0 || there.contains(version.id) || version.copyOf.map(there.contains) == true
                    // Something made here can only be damaged. That stays an error, which Verify explains.
                    || (version.copyOf == nil && !known.contains(version.id)) || list(of: version) != nil
            }
            guard kept.count < item.versions.count else { continue }
            if kept.last?.id != item.current?.id { names.append(item.name) }
            items[item.id]?.versions = kept
            if kept.isEmpty { items[item.id] = nil }
        }
        return (DriveCatalog(revision: catalog.revision, items: items), names)
    }

    // MARK: Freeing space

    /// After something was deleted, and once a day for blocks that were too new then.
    private func freeSpaceIfNeeded(_ before: State?, _ published: DriveCatalog) async throws {
        func versions(_ catalog: DriveCatalog?) -> Set<UUID> { Set((catalog?.items.values.flatMap(\.versions) ?? []).map(\.id)) }
        let last = (try? FileManager.default.attributesOfItem(atPath: freedFile.path))?[.modificationDate] as? Date
        let removed = !versions(before?.base).union(versions(before?.edits)).isSubset(of: versions(published))
        guard removed || last.map({ abs($0.timeIntervalSinceNow) >= Self.day }) != false else { return }
        _ = try await free(now: Date())
        try Data().writePrivately(to: freedFile)
    }

    /// Removes blocks and lists that neither the drive nor the edits here use. Returns the bytes freed.
    public func freeSpace(now: Date) async throws -> Int64 {
        let fd = try await lock(wait: .seconds(10))
        defer { close(fd) }
        return try await free(now: now)
    }

    /// Older drives keep everything, since nothing can be deleted from them.
    private func free(now: Date) async throws -> Int64 {
        guard let current = try state(), current.space != nil,
              FileManager.default.fileExists(atPath: lists.path) else { return 0 }
        // Finder stores blocks before it saves the file that uses them.
        let date = now - Self.day
        let versions = current.base.items.values.flatMap(\.versions) + (current.edits?.items.values.flatMap(\.versions) ?? [])
        let needed = Set(versions.flatMap { [$0.id, $0.copyOf].compactMap { $0 } }.map { "\($0.uuidString).json" })
        var blocks = Set<String>(), old: [URL] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: lists.path) where name.hasSuffix(".json") {
            let file = lists.appending(path: name)
            let written = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if !needed.contains(name), let written, written < date {
                old.append(file)
                continue
            }
            // Without this list nobody knows which blocks are its own.
            guard let bytes = try? DiskDriveStorage.readBounded(file, maximum: DriveFormat.maximumIndexBytes),
                  let list = try? JSONDecoder().decode([String].self, from: bytes),
                  list.allSatisfy(DriveFormat.isDigest) else { return 0 }
            blocks.formUnion(list)
        }
        // Lists go first, because having one means having its blocks.
        for file in old { try FileManager.default.removeItem(at: file) }
        if !old.isEmpty {
            invalidateListCaches()
        }
        return try await disk.removeBlocks(except: blocks, storedBefore: date)
    }

    private func finish(_ before: State?, _ published: DriveCatalog, mode: SyncMode, space: String?,
                        dropped: [String], seen: DriveV3Mark? = nil) async throws -> Snapshot {
        let generation: Int
        if let before {
            let changed = before.snapshot.catalog.items != published.items
            generation = before.generation + (changed ? 1 : 0)
        } else {
            // Re-enabling must invalidate editors still holding an earlier copy.
            generation = Int.random(in: 1...900_000_000_000)
        }
        guard generation <= 999_999_999_999 else { throw DriveError.tooLarge }
        let stateFD = try await lock(wait: .seconds(5))
        defer { close(stateFD) }
        let current = try state()
        if before != nil, current == nil {
            throw DriveError.offline
        }
        let updated = State(schema: space == nil ? 1 : 2, owner: account, generation: generation, lastSync: Date(),
                            base: published, edits: nil, mode: mode, space: space,
                            dropped: dropped.isEmpty ? nil : dropped, seen: seen)
        try write(updated)
        return updated.snapshot
    }

    /// Resolve a single conflicting item without copying unaffected files into On My Mac.
    public func resolveConflict(_ id: UUID, resolution: DriveConflictResolution,
                                with remote: any DriveStorage, owner: String,
                                waitForLock: Duration? = nil,
                                progress: @escaping DriveProgress = { _, _ in }) async throws -> Snapshot {
        try await resolveConflicts([id: resolution], with: remote, owner: owner,
                                   waitForLock: waitForLock, progress: progress)
    }

    /// Resolve one or more conflicting items atomically, uploading any required local
    /// blocks for items kept locally or kept as sibling conflicted copies.
    public func resolveConflicts(_ resolutions: [UUID: DriveConflictResolution],
                                 with remote: any DriveStorage, owner: String,
                                 waitForLock: Duration? = nil,
                                 progress: @escaping DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard owner == account else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        guard let previous = try await readStateLocked() else { throw DriveError.offline }
        let latest = try await remote.load()

        var workingCatalog: DriveCatalog
        var activeConflicts: [DriveConflictItem]
        if let edits = previous.edits {
            let mergeResult = try DriveCatalog.mergeWithConflicts(base: previous.base, local: edits, remote: latest)
            workingCatalog = mergeResult.catalog
            activeConflicts = Self.combineConflicts(existing: previous.activeConflicts, new: mergeResult.conflicts, latest: latest)
        } else {
            guard latest.revision >= previous.base.revision,
                  latest.revision != previous.base.revision || latest == previous.base,
                  previous.base.items.keys.allSatisfy({ latest.items[$0] != nil }) else {
                throw DriveError.offlineConflict
            }
            workingCatalog = latest
            activeConflicts = Self.combineConflicts(existing: previous.activeConflicts, new: [], latest: latest)
        }

        var remainingConflicts: [DriveConflictItem] = []
        for conflict in activeConflicts {
            guard let resolution = resolutions[conflict.id] else {
                remainingConflicts.append(conflict)
                continue
            }
            try Self.applyResolution(resolution, for: conflict, to: &workingCatalog)
        }

        try workingCatalog.validate()
        let mode = previous.effectiveMode
        return try await exchange(before: previous, latest: latest, merged: workingCatalog,
                                  conflicts: remainingConflicts, remote: remote,
                                  mode: mode, downloadAllBlocks: mode == .fullOffline, progress: progress)
    }

    private static func validActiveParent(
        preferred: UUID?,
        fallback: UUID? = nil,
        excluding itemID: UUID? = nil,
        in catalog: DriveCatalog
    ) -> UUID? {
        func isValid(_ candidate: UUID?) -> Bool {
            guard let candidate else { return true }
            guard let folder = catalog.items[candidate], folder.isFolder, !catalog.isTrashed(folder) else {
                return false
            }
            if let itemID {
                if candidate == itemID { return false }
                if catalog.ancestors(of: folder).contains(where: { $0.id == itemID }) { return false }
            }
            return true
        }
        if isValid(preferred) { return preferred }
        if isValid(fallback) { return fallback }
        return nil
    }

    private static func applyResolution(
        _ resolution: DriveConflictResolution,
        for conflict: DriveConflictItem,
        to catalog: inout DriveCatalog
    ) throws {
        switch resolution {
        case .keepRemote:
            // The remote item is already present in `catalog`.
            return

        case .keepLocal:
            guard var localItem = conflict.localItem else { return }
            if !localItem.isFolder, let remoteItem = conflict.remoteItem, !remoteItem.isFolder {
                let remoteIDs = Set(remoteItem.versions.map(\.id))
                let localOnly = localItem.versions.filter { !remoteIDs.contains($0.id) }
                if !remoteItem.versions.isEmpty && !localOnly.isEmpty {
                    localItem.versions = remoteItem.versions + localOnly
                }
            }
            if localItem.trashedAt != nil {
                // Applying a local trash action.
                localItem.parent = validActiveParent(preferred: localItem.parent, excluding: localItem.id, in: catalog)
                try catalog.upsert(localItem)
                return
            }

            let targetParent = validActiveParent(
                preferred: localItem.parent,
                fallback: conflict.remoteItem?.parent,
                excluding: localItem.id,
                in: catalog
            )
            localItem.parent = targetParent

            if conflict.reason == .nameCollision {
                let key = DriveFormat.nameKey(localItem.name)
                if let colliding = catalog.items.values.first(where: {
                    $0.parent == targetParent && $0.trashedAt == nil && $0.id != localItem.id && DriveFormat.nameKey($0.name) == key
                }) {
                    var trashedSibling = colliding
                    trashedSibling.trashedAt = Date()
                    try catalog.upsert(trashedSibling)
                }
            } else {
                localItem.name = try catalog.uniqueName(localItem.name, in: targetParent, ignoring: localItem.id)
            }
            try catalog.upsert(localItem)

        case .keepBoth:
            guard let localItem = conflict.localItem else { return }
            let targetParent = validActiveParent(
                preferred: localItem.parent,
                fallback: conflict.remoteItem?.parent,
                in: catalog
            )
            let copyName = try catalog.conflictedCopyName(for: localItem.name, in: targetParent)
            var copy = DriveItem(
                id: UUID(),
                parent: targetParent,
                name: copyName,
                kind: localItem.kind,
                date: localItem.created,
                versions: localItem.versions
            )
            copy.starred = localItem.starred
            copy.modified = localItem.modified
            try catalog.insert(copy)
        }
    }

    private func exchange(before: State?, latest: DriveCatalog, merged: DriveCatalog,
                          conflicts: [DriveConflictItem] = [],
                          remote: any DriveStorage, mode: SyncMode, downloadAllBlocks: Bool,
                          progress: @escaping DriveProgress) async throws -> Snapshot {
        guard merged.isListed else { throw DriveError.invalidData }
        try merged.validate()
        let blocks = try merged.blocks()
        let remoteKeys = Set(try latest.blocks().keys)
        let onDisk = try (before?.edits ?? before?.base)?.blocks() ?? [:]
        let download = downloadAllBlocks ? blocks.values.filter { onDisk[$0.key] == nil && remoteKeys.contains($0.key) } : []
        let received = download.reduce(Int64(0)) { $0 + Int64($1.size) }
        let total = blocks.values.reduce(received) { $0 + (remoteKeys.contains($1.key) ? 0 : Int64($1.size)) }
        var done: Int64 = 0
        let disk = self.disk
        progress(0, total)
        try await DriveBlockRunner.run(
            download,
            operation: { block in
                let bytes = try await remote.verified(block)
                try await disk.put(bytes, key: block.key)
                return Int64(block.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        try Task.checkCancellation()
        let published = merged.items == latest.items ? latest
            : try await remote.save(merged, replacing: latest, from: disk) { sent, _ in progress(received + sent, total) }
        let generation: Int
        if let before {
            let changed = before.snapshot.catalog.items != published.items
            generation = before.generation + (changed ? 1 : 0)
        } else {
            // Re-enabling must invalidate editors still holding an earlier copy.
            generation = Int.random(in: 1...900_000_000_000)
        }
        guard generation <= 999_999_999_999 else { throw DriveError.tooLarge }
        let checkpoint: DriveRemoteCommitCheckpoint?
        if let space = remote as? SpaceDriveStorage,
           let candidate = await space.activeSyncPassCheckpoint(),
           candidate.revision == published.revision {
            checkpoint = candidate
        } else if let prior = before?.remoteCheckpoint, prior.revision == published.revision {
            checkpoint = prior
        } else {
            checkpoint = nil
        }
        let stateFD = try await lock(wait: .seconds(5))
        defer { close(stateFD) }
        let current = try state()
        if before != nil, current == nil {
            throw DriveError.offline
        }
        let updated: State
        if let before, let current, current.generation != before.generation {
            let baseDelta = before.snapshot.catalog.atRevision(0)
            let localDelta = current.snapshot.catalog.atRevision(0)
            let remoteDelta = published.atRevision(1)
            let nextGeneration = current.generation + 1
            guard nextGeneration <= 999_999_999_999 else { throw DriveError.tooLarge }
            if let deltaMerge = try? DriveCatalog.mergeWithConflicts(
                base: baseDelta,
                local: localDelta,
                remote: remoteDelta
            ) {
                let mergedEdits = deltaMerge.catalog.items == published.items
                    ? nil
                    : deltaMerge.catalog.atRevision(nextGeneration)
                let mergedConflicts = Self.combineConflicts(
                    existing: conflicts,
                    new: deltaMerge.conflicts,
                    latest: published
                )
                updated = State(schema: 1, owner: account, generation: nextGeneration, lastSync: Date(),
                                base: published, edits: mergedEdits, mode: mode,
                                remoteCheckpoint: checkpoint,
                                conflicts: mergedConflicts.isEmpty ? nil : mergedConflicts)
            } else {
                updated = State(schema: 1, owner: account, generation: nextGeneration, lastSync: Date(),
                                base: published, edits: current.snapshot.catalog.atRevision(nextGeneration),
                                mode: mode, remoteCheckpoint: checkpoint,
                                conflicts: conflicts.isEmpty ? nil : conflicts)
            }
        } else {
            updated = State(schema: 1, owner: account, generation: generation, lastSync: Date(),
                            base: published, edits: nil, mode: mode,
                            remoteCheckpoint: checkpoint,
                            conflicts: conflicts.isEmpty ? nil : conflicts)
        }
        try write(updated)
        return updated.snapshot
    }

    /// Verify every cached block, including history and Trash. Repair only
    /// content the server also references. Never replace a pending local edit
    /// with a server version or change the sync baseline during this check.
    public func verifyOfflineFiles(with remote: any DriveStorage, owner: String,
                                   waitForLock: Duration? = nil,
                                   progress: DriveProgress = { _, _ in }) async throws -> Int {
        guard account == owner else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        guard let current = try await readStateLocked() else { throw DriveError.offline }
        if let space = current.space {
            guard remote.v3Space == space else { throw DriveError.offlineConflict }
            return try await DriveV3PacedHost.$neverWaits.withValue(true) {
                try await verifyVersions(of: current, with: remote, progress: progress)
            }
        }
        struct VerifiedBlock: Sendable {
            let block: DriveBlock
            let intact: Bool
        }
        let blocks = Array(try current.snapshot.catalog.blocks().values)
        let total = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
        let disk = self.disk
        var damaged: [DriveBlock] = []
        var done: Int64 = 0
        progress(0, total)
        try await DriveBlockRunner.run(
            blocks,
            operation: { block in
                do {
                    _ = try await disk.verified(block)
                    return VerifiedBlock(block: block, intact: true)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    return VerifiedBlock(block: block, intact: false)
                }
            },
            onComplete: { result in
                if result.intact {
                    done += Int64(result.block.size)
                    progress(done, total)
                } else {
                    damaged.append(result.block)
                }
            }
        )
        guard !damaged.isEmpty else { return 0 }
        let available = try await remote.load().blocks()
        var sources: [DriveBlock] = []
        sources.reserveCapacity(damaged.count)
        for block in damaged {
            guard let source = available[block.key], source.size == block.size else { throw DriveError.invalidBlock }
            sources.append(source)
        }
        var repaired = 0
        try await DriveBlockRunner.run(
            sources,
            operation: { source in
                let downloaded = try await remote.verified(source)
                try await disk.put(downloaded, key: source.key)
                return Int64(source.size)
            },
            onComplete: { size in
                repaired += 1
                done += size
                progress(done, total)
            }
        )
        return repaired
    }

    private func verifyVersions(of current: State, with remote: any DriveStorage, progress: DriveProgress) async throws -> Int {
        let versions = current.snapshot.catalog.items.values.flatMap(\.versions).filter {
            // Files that Finder hasn't downloaded aren't damaged. A list that can't be read is.
            $0.size > 0 && (current.effectiveMode == .fullOffline
                || FileManager.default.fileExists(atPath: lists.appending(path: "\($0.id.uuidString).json").path))
        }
        let total = versions.reduce(Int64(0)) { $0 + $1.size }
        let disk = self.disk
        var repaired = 0, done: Int64 = 0
        progress(0, total)
        for version in versions {
            let known = list(of: version)
            // The list may be damaged in a way that still reads as one, so the server's is used for repairs.
            let keys: [String]
            if let known { keys = known } else { keys = try await remote.blocks(of: version) }
            try version.validate(list: keys)
            struct VerifiedBlock: Sendable {
                let block: DriveBlock
                let intact: Bool
            }
            let versionBlocks = keys.enumerated().map { version.block($1, at: $0) }
            var damagedBlocks: [DriveBlock] = []
            var damagedBytes: [String: Int64] = [:]
            try await DriveBlockRunner.run(
                versionBlocks,
                operation: { block in
                    do {
                        _ = try await disk.verified(block)
                        return VerifiedBlock(block: block, intact: true)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        try Task.checkCancellation()
                        return VerifiedBlock(block: block, intact: false)
                    }
                },
                onComplete: { result in
                    if result.intact {
                        done += Int64(result.block.size)
                        progress(done, total)
                    } else {
                        if damagedBytes[result.block.key] == nil {
                            damagedBlocks.append(result.block)
                        }
                        damagedBytes[result.block.key, default: 0] += Int64(result.block.size)
                    }
                }
            )
            if !damagedBlocks.isEmpty {
                try await DriveBlockRunner.run(
                    damagedBlocks,
                    operation: { block -> String in
                        let downloaded = try await remote.verified(block)
                        try await disk.put(downloaded, key: block.key)
                        return block.key
                    },
                    onComplete: { key in
                        if known != nil { repaired += 1 }
                        done += damagedBytes[key] ?? 0
                        progress(done, total)
                    }
                )
            }
            if known == nil {
                try write(keys, of: version)
                repaired += 1
            }
        }
        return repaired
    }

    /// This Mac's version of a v3 drive, edits included. Its revision changes with every edit.
    public func catalog(of space: String) throws -> DriveCatalog? {
        guard let current = try state(), current.space == space else { return nil }
        return current.snapshot.catalog
    }

    /// Takes `server` as the merge base and the rest of `repaired` as edits, for the next sync to send.
    public func rebase(onto server: DriveCatalog, with repaired: DriveCatalog, replacing revision: Int, space: String) async throws {
        let fd = try await lock(wait: .seconds(10))
        defer { close(fd) }
        guard let before = try state(), before.space == space, before.generation == revision else { throw DriveError.conflict }
        let edits = try repaired.atRevision(revision).nextRevision().storedForm()
        try edits.validate()
        try write(State(schema: before.schema, owner: account, generation: edits.revision, lastSync: before.lastSync, base: server,
                        edits: edits.items == server.items ? nil : edits, mode: before.effectiveMode, space: space,
                        dropped: before.dropped))
    }

    /// Resolve a conflict without discarding the user's edits or sending them
    /// anywhere. Only replace the offline snapshot after its local copy commits.
    /// Uses a hybrid readable source so partially-cached on-demand replicas still
    /// copy every remote file block intact into On My Mac. Files that were deleted for good before they were
    /// downloaded here can't be copied. They are named instead.
    public func preserveAndRefresh(with remote: any DriveStorage, owner: String, library: DiskDriveStorage,
                                   waitForLock: Duration? = nil,
                                   progress: @escaping DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard account == owner else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        guard let previous = try await readStateLocked() else { throw DriveError.offline }
        return try await DriveV3PacedHost.$neverWaits.withValue(true) {
            if let space = remote as? SpaceDriveStorage, !space.hasActiveSyncPass {
                return try await space.withSyncPass(checkpoint: nil) {
                    try await preserveAndRefreshLocked(previous: previous, remote: remote, library: library, progress: progress)
                }.value
            }
            return try await preserveAndRefreshLocked(previous: previous, remote: remote, library: library, progress: progress)
        }
    }

    private func preserveAndRefreshLocked(previous: State, remote: any DriveStorage, library: DiskDriveStorage,
                                          progress: @escaping DriveProgress) async throws -> Snapshot {
        var contents = previous.snapshot.catalog, gone: [String] = []
        if previous.space != nil, previous.space == remote.v3Space {
            let there = try await Set(remote.load().items.values.flatMap { $0.versions.map(\.id) })
            (contents, gone) = withoutGone(contents, there: there, synced: previous.base)
        } else {
            for conflict in previous.activeConflicts {
                guard var localItem = conflict.localItem else { continue }
                let targetParent = Self.validActiveParent(
                    preferred: localItem.parent,
                    fallback: conflict.remoteItem?.parent,
                    excluding: localItem.id,
                    in: contents
                )
                localItem.parent = targetParent
                if localItem.trashedAt == nil {
                    localItem.name = try contents.uniqueName(localItem.name, in: targetParent, ignoring: localItem.id)
                }
                try contents.upsert(localItem)
            }
        }
        let before = try await library.load()
        var local = before
        let name = try local.uniqueName("Offline copy", in: nil)
        let parent = try local.createFolder(named: name, parent: nil)
        let source = DriveHybridReadable(local: self, remote: remote)
        _ = try await DriveCopy.transfer(contents, from: source, to: library, catalog: local, parent: parent, progress: progress)
        let mode = previous.effectiveMode
        if remote.v3Space != nil {
            return try await exchange(before: previous, with: remote, mode: mode, keepsEdits: false, dropped: gone.sorted(),
                                      progress: progress)
        }
        let latest = try await remote.load()
        return try await exchange(before: previous, latest: latest, merged: latest,
                                  conflicts: [], remote: remote,
                                  mode: mode, downloadAllBlocks: mode == .fullOffline, progress: progress)
    }
    public func moveToTrash(waitForLock: Duration? = nil) async throws {
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        guard let current = try state() else { throw DriveError.offline }
        guard current.edits == nil && current.activeConflicts.isEmpty && !current.hasCatalogLevelConflict else { throw DriveError.pendingChanges }
        cachedState = nil
        invalidateListCaches()
        try FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }

    /// Permanently deletes the local plaintext replica directory (`state.json` and `Objects/`)
    /// directly from disk while holding the replica sync and state locks. Never moves files to Finder Trash.
    /// Succeeds as a no-op if no replica directory exists on disk.
    public func purgePermanently(
        discardingPendingEdits: Bool = false,
        waitForLock: Duration? = nil,
        beforeRemove: (@Sendable () async throws -> Void)? = nil
    ) async throws {
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        if !discardingPendingEdits,
           let current = try state(),
           current.edits != nil || !current.activeConflicts.isEmpty || current.hasCatalogLevelConflict {
            throw DriveError.pendingChanges
        }
        try await beforeRemove?()
        cachedState = nil
        invalidateListCaches()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }
}
