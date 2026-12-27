import Darwin
import Foundation

/// A complete opt-in copy of one personal Drive. Only the explicitly connected
/// account can sync it. A single atomic file holds both sides of the merge base.
/// The file never contains an access token, a recovery code or a shared Space.
actor DriveReplica: DriveStorage {
    enum SyncMode: String, Codable, Equatable, Sendable {
        case fullOffline
        case onDemand
    }

    struct Status: Equatable, Sendable {
        let lastSync: Date
        let pending: Bool
    }

    struct Snapshot: Sendable {
        let catalog: DriveCatalog
        let status: Status
    }

    private struct State: Codable, Sendable {
        let schema: Int
        let owner: String
        let generation: Int
        let lastSync: Date
        let base: DriveCatalog
        let edits: DriveCatalog?
        let mode: SyncMode?
        let remoteCheckpoint: DriveRemoteCommitCheckpoint?

        var effectiveMode: SyncMode { mode ?? .fullOffline }

        var snapshot: Snapshot {
            Snapshot(catalog: (edits ?? base).atRevision(generation), status: Status(lastSync: lastSync, pending: edits != nil))
        }
    }

    private let account: String
    private let root: URL
    private let lockURL: URL
    private let syncLockURL: URL
    private let disk: DiskDriveStorage
    private var metadata: URL { root.appendingPathComponent("state.json") }
    private static let maxBytes = 2 * DriveFormat.maximumIndexBytes + 4096

    init(root: URL, account: String) {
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
        guard FileManager.default.fileExists(atPath: metadata.path) else { return nil }
        let bytes = try DiskDriveStorage.readBounded(metadata, maximum: Self.maxBytes)
        guard let saved = try? JSONDecoder().decode(State.self, from: bytes),
              saved.schema == 1, saved.owner == account, (1...999_999_999_999).contains(saved.generation),
              saved.edits == nil || saved.edits?.revision == saved.generation else { throw DriveError.invalidData }
        return saved
    }

    private func write(_ value: State) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= Self.maxBytes else { throw DriveError.tooLarge }
        try Task.checkCancellation()
        try PrivateFileStorage.writePrivateFile(data, to: metadata)
    }

    func snapshot() throws -> Snapshot? { try state()?.snapshot }

    func syncMode() throws -> SyncMode? { try state()?.effectiveMode }

    func baseRevision() throws -> Int? { try state()?.base.revision }

    func remoteCheckpoint() throws -> DriveRemoteCommitCheckpoint? { try state()?.remoteCheckpoint }

    func recordRemoteCheckpoint(_ checkpoint: DriveRemoteCommitCheckpoint, waitForLock: Duration? = nil) async throws {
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
            remoteCheckpoint: checkpoint
        ))
    }

    func pendingItemIDs() throws -> Set<UUID> {
        guard let current = try state(), let edits = current.edits else { return [] }
        var ids = Set<UUID>()
        for (id, item) in edits.items where current.base.items[id] != item {
            ids.insert(id)
        }
        for id in current.base.items.keys where edits.items[id] == nil {
            ids.insert(id)
        }
        return ids
    }

    func localDisk() -> DiskDriveStorage { disk }

    func hybridReadable(remote: any DriveStorage) -> DriveHybridReadable {
        DriveHybridReadable(local: disk, remote: remote)
    }

    func cacheBlock(_ data: Data, key: String) async throws {
        let fd = try await lock(wait: .seconds(5))
        defer { close(fd) }
        guard FileManager.default.fileExists(atPath: metadata.path) else { throw DriveError.offline }
        try await disk.put(data, key: key)
    }

    func load() throws -> DriveCatalog {
        guard let current = try state() else { throw DriveError.offline }
        return current.snapshot.catalog
    }

    func get(_ key: String) async throws -> Data { try await disk.get(key) }

    func put(_ data: Data, key: String) async throws {
        let fd = try await lock(wait: .seconds(5))
        defer { close(fd) }
        guard FileManager.default.fileExists(atPath: metadata.path) else { throw DriveError.offline }
        try await disk.put(data, key: key)
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        try await commit(catalog, replacing: revision, waitForLock: nil)
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int, waitForLock: Duration?) async throws {
        let fd = try await lock(wait: waitForLock ?? .seconds(5))
        defer { close(fd) }
        guard let before = try state(), before.generation == revision, catalog.revision == revision + 1 else {
            throw DriveError.conflict
        }
        _ = try catalog.encoded()
        let pending = before.base.items == catalog.items ? nil : catalog
        try write(State(schema: 1, owner: account, generation: catalog.revision, lastSync: before.lastSync,
                        base: before.base, edits: pending, mode: before.effectiveMode,
                        remoteCheckpoint: before.remoteCheckpoint))
    }

    /// Enabling requires an explicit request. Failure never creates an empty
    /// offline Drive or replaces the last good snapshot with an incomplete one.
    /// When `downloadAllBlocks` is `false` (Finder on-demand mode), untouched remote
    /// blocks are fetched only when opened while local edits still upload completely.
    func sync(with remote: any DriveStorage, owner: String, enable: Bool = false,
              downloadAllBlocks: Bool = true, waitForLock: Duration? = nil,
              progress: DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard owner == account else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let previous = try await readStateLocked()
        guard previous != nil || enable else { throw DriveError.offline }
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
                            progress: DriveProgress) async throws -> Snapshot {
        let latest = try await remote.load()
        let targetMode: SyncMode
        if let previous {
            targetMode = (previous.effectiveMode == .fullOffline || downloadAllBlocks) ? .fullOffline : .onDemand
        } else {
            targetMode = downloadAllBlocks ? .fullOffline : .onDemand
        }
        let shouldDownloadAll = targetMode == .fullOffline
        if let previous, let edits = previous.edits {
            let merged = try DriveCatalog.merge(base: previous.base, local: edits, remote: latest)
            return try await exchange(before: previous, latest: latest, merged: merged, remote: remote,
                                      mode: targetMode, downloadAllBlocks: shouldDownloadAll, progress: progress)
        }
        if let previous {
            guard latest.revision >= previous.base.revision,
                  latest.revision != previous.base.revision || latest == previous.base,
                  previous.base.items.keys.allSatisfy({ latest.items[$0] != nil }) else { throw DriveError.offlineConflict }
        }
        return try await exchange(before: previous, latest: latest, merged: latest, remote: remote,
                                  mode: targetMode, downloadAllBlocks: shouldDownloadAll, progress: progress)
    }

    private func exchange(before: State?, latest: DriveCatalog, merged: DriveCatalog,
                          remote: any DriveStorage, mode: SyncMode, downloadAllBlocks: Bool,
                          progress: DriveProgress) async throws -> Snapshot {
        _ = try merged.encoded()
        let sizes = try merged.blockSizes()
        let remoteKeys = Set(try latest.blockSizes().keys)
        let onDisk = try (before?.edits ?? before?.base)?.blockSizes() ?? [:]
        let download = downloadAllBlocks ? sizes.keys.filter { onDisk[$0] == nil && remoteKeys.contains($0) } : []
        let upload = sizes.keys.filter { !remoteKeys.contains($0) }
        let total = (download + upload).reduce(Int64(0)) { $0 + Int64(sizes[$1] ?? 0) }
        var done: Int64 = 0
        let downloadItems: [DriveBlockEntry] = try download.map { key in
            guard let size = sizes[key] else { throw DriveError.invalidBlock }
            return DriveBlockEntry(key: key, size: size)
        }
        let uploadItems: [DriveBlockEntry] = try upload.map { key in
            guard let size = sizes[key] else { throw DriveError.invalidBlock }
            return DriveBlockEntry(key: key, size: size)
        }
        let disk = self.disk
        progress(0, total)
        try await DriveBlockRunner.run(
            downloadItems,
            operation: { item in
                let bytes = try await remote.verified(item.key, size: item.size)
                try await disk.put(bytes, key: item.key)
                return Int64(item.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        try await DriveBlockRunner.run(
            uploadItems,
            operation: { item in
                let bytes = try await disk.verified(item.key, size: item.size)
                try await remote.put(bytes, key: item.key)
                return Int64(item.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        try Task.checkCancellation()
        let published = merged.items == latest.items ? latest : try await remote.save(merged)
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
            if let mergedDelta = try? DriveCatalog.merge(
                base: baseDelta,
                local: localDelta,
                remote: remoteDelta
            ) {
                let mergedEdits = mergedDelta.items == published.items
                    ? nil
                    : mergedDelta.atRevision(nextGeneration)
                updated = State(schema: 1, owner: account, generation: nextGeneration, lastSync: Date(),
                                base: published, edits: mergedEdits, mode: mode, remoteCheckpoint: checkpoint)
            } else {
                updated = State(schema: 1, owner: account, generation: nextGeneration, lastSync: Date(),
                                base: published, edits: current.snapshot.catalog.atRevision(nextGeneration),
                                mode: mode, remoteCheckpoint: checkpoint)
            }
        } else {
            updated = State(schema: 1, owner: account, generation: generation, lastSync: Date(),
                            base: published, edits: nil, mode: mode, remoteCheckpoint: checkpoint)
        }
        try write(updated)
        return updated.snapshot
    }

    /// Verify every cached block, including history and Trash. Repair only
    /// content the server also references. Never replace a pending local edit
    /// with a server version or change the sync baseline during this check.
    func verifyOfflineFiles(with remote: any DriveStorage, owner: String,
                            waitForLock: Duration? = nil,
                            progress: DriveProgress = { _, _ in }) async throws -> Int {
        guard account == owner else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        guard let current = try await readStateLocked() else { throw DriveError.offline }
        let sizes = try current.snapshot.catalog.blockSizes()
        let total = sizes.values.reduce(Int64(0)) { $0 + Int64($1) }
        var available: [String: Int]?
        var repaired = 0
        var done: Int64 = 0
        progress(0, total)
        for (key, size) in sizes {
            try Task.checkCancellation()
            do {
                _ = try await disk.verified(key, size: size)
            } catch {
                try Task.checkCancellation()
                if available == nil { available = try await remote.load().blockSizes() }
                guard available?[key] == size else { throw DriveError.invalidBlock }
                let downloaded = try await remote.verified(key, size: size)
                try await disk.put(downloaded, key: key)
                _ = try await disk.verified(key, size: size)
                repaired += 1
            }
            done += Int64(size)
            progress(done, total)
        }
        return repaired
    }

    /// Resolve a conflict without discarding the user's edits or sending them
    /// anywhere. Only replace the offline snapshot after its local copy commits.
    /// Uses a hybrid readable source so partially-cached on-demand replicas still
    /// copy every remote file block intact into On My Mac.
    func preserveAndRefresh(with remote: any DriveStorage, owner: String, library: DiskDriveStorage,
                            waitForLock: Duration? = nil,
                            progress: DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard account == owner else { throw DriveError.accountChanged }
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        guard let previous = try await readStateLocked() else { throw DriveError.offline }
        if let space = remote as? SpaceDriveStorage, !space.hasActiveSyncPass {
            return try await space.withSyncPass(checkpoint: nil) {
                try await preserveAndRefreshLocked(previous: previous, remote: remote, library: library, progress: progress)
            }.value
        }
        return try await preserveAndRefreshLocked(previous: previous, remote: remote, library: library, progress: progress)
    }

    private func preserveAndRefreshLocked(previous: State, remote: any DriveStorage, library: DiskDriveStorage,
                                          progress: DriveProgress) async throws -> Snapshot {
        let latest = try await remote.load()
        let contents = previous.snapshot.catalog
        var local = try await library.load()
        let name = try local.uniqueName("Offline copy", in: nil)
        let parent = try local.createFolder(named: name, parent: nil)
        let source = DriveHybridReadable(local: disk, remote: remote)
        _ = try await Self.transferHybrid(contents, from: source, to: library, catalog: local, parent: parent, progress: progress)
        let mode = previous.effectiveMode
        return try await exchange(before: previous, latest: latest, merged: latest, remote: remote,
                                  mode: mode, downloadAllBlocks: mode == .fullOffline, progress: progress)
    }

    private static func transferHybrid(_ subset: DriveCatalog, from source: any DriveReadable,
                                       to target: any DriveStorage, catalog: DriveCatalog, parent: UUID?,
                                       progress: DriveProgress) async throws -> DriveChange {
        var result = catalog
        let selection = try result.append(subset, into: parent)
        _ = try result.encoded()
        let sizes = try subset.blockSizes()
        let entries = sizes.map { DriveBlockEntry(key: $0.key, size: $0.value) }
        let total = Int64(sizes.values.reduce(0, +))
        var done: Int64 = 0
        try await DriveBlockRunner.run(
            entries,
            operation: { entry in
                let data = try await source.verified(entry.key, size: entry.size)
                try Task.checkCancellation()
                try await target.put(data, key: entry.key)
                return Int64(entry.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        return DriveChange(try await target.save(result), selection)
    }

    func moveToTrash(waitForLock: Duration? = nil) async throws {
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        guard let current = try state() else { throw DriveError.offline }
        guard current.edits == nil else { throw DriveError.pendingChanges }
        try FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }

    /// Permanently deletes the local plaintext replica directory (`state.json` and `Objects/`)
    /// directly from disk while holding the replica sync and state locks. Never moves files to Finder Trash.
    /// Succeeds as a no-op if no replica directory exists on disk.
    func purgePermanently(
        discardingPendingEdits: Bool = false,
        waitForLock: Duration? = nil,
        beforeRemove: (@Sendable () throws -> Void)? = nil
    ) async throws {
        let syncFD = try await lock(at: syncLockURL, wait: waitForLock)
        defer { close(syncFD) }
        let fd = try await lock(wait: waitForLock)
        defer { close(fd) }
        if !discardingPendingEdits, let current = try state(), current.edits != nil {
            throw DriveError.pendingChanges
        }
        try beforeRemove?()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }
}
