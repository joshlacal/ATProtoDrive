import Darwin
import Foundation

/// A complete opt-in copy of one personal Drive. Only the explicitly connected
/// account can sync it. A single atomic file holds both sides of the merge base.
/// The file never contains an access token, a recovery code or a shared Space.
actor DriveReplica: DriveStorage {
    struct Status: Equatable, Sendable {
        let lastSync: Date
        let pending: Bool
    }

    struct Snapshot: Sendable {
        let catalog: DriveCatalog
        let status: Status
    }

    private struct State: Codable {
        let schema: Int
        let owner: String
        let generation: Int
        let lastSync: Date
        let base: DriveCatalog
        let edits: DriveCatalog?

        var snapshot: Snapshot {
            Snapshot(catalog: (edits ?? base).atRevision(generation), status: Status(lastSync: lastSync, pending: edits != nil))
        }
    }

    private let account: String
    private let root: URL
    private let lockURL: URL
    private let disk: DiskDriveStorage
    private var metadata: URL { root.appendingPathComponent("state.json") }
    private static let maxBytes = 2 * DriveFormat.maximumIndexBytes + 4096

    init(root: URL, account: String) {
        self.account = account
        let key = DriveFormat.digest(Data(account.utf8))
        let directory = root.appending(path: key, directoryHint: .isDirectory)
        self.root = directory
        self.lockURL = root.appendingPathComponent("\(key).lock")
        self.disk = DiskDriveStorage(root: directory)
    }

    /// A second app instance or window can still read the old snapshot while
    /// a sync is running. Contending writers fail quickly without blocking a thread.
    private func lock() throws -> Int32 {
        try Task.checkCancellation()
        try DiskDriveStorage.makePrivateDirectory(lockURL.deletingLastPathComponent())
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw DriveError.syncInProgress
        }
        return fd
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
        try DiskDriveStorage.makePrivateDirectory(root)
        try Task.checkCancellation()
        try data.write(to: metadata, options: .atomic)
    }

    func snapshot() throws -> Snapshot? { try state()?.snapshot }

    func load() throws -> DriveCatalog {
        guard let current = try state() else { throw DriveError.offline }
        return current.snapshot.catalog
    }

    func get(_ key: String) async throws -> Data { try await disk.get(key) }

    func put(_ data: Data, key: String) async throws {
        guard FileManager.default.fileExists(atPath: metadata.path) else { throw DriveError.offline }
        try await disk.put(data, key: key)
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) throws {
        let fd = try lock()
        defer { close(fd) }
        guard let before = try state(), before.generation == revision, catalog.revision == revision + 1 else {
            throw DriveError.conflict
        }
        _ = try catalog.encoded()
        let pending = before.base.items == catalog.items ? nil : catalog
        try write(State(schema: 1, owner: account, generation: catalog.revision, lastSync: before.lastSync, base: before.base, edits: pending))
    }

    /// Enabling requires an explicit request. Failure never creates an empty
    /// offline Drive or replaces the last good snapshot with an incomplete one.
    func sync(with remote: any DriveStorage, owner: String, enable: Bool = false,
              progress: DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard owner == account else { throw DriveError.accountChanged }
        let fd = try lock()
        defer { close(fd) }
        let previous = try state()
        guard previous != nil || enable else { throw DriveError.offline }
        let latest = try await remote.load()
        if let previous, let edits = previous.edits {
            let merged = try DriveCatalog.merge(base: previous.base, local: edits, remote: latest)
            return try await exchange(before: previous, latest: latest, merged: merged, remote: remote, progress: progress)
        }
        if let previous {
            guard latest.revision >= previous.base.revision,
                  latest.revision != previous.base.revision || latest == previous.base,
                  previous.base.items.keys.allSatisfy({ latest.items[$0] != nil }) else { throw DriveError.offlineConflict }
        }
        return try await exchange(before: previous, latest: latest, merged: latest, remote: remote, progress: progress)
    }

    private func exchange(before: State?, latest: DriveCatalog, merged: DriveCatalog,
                          remote: any DriveStorage, progress: DriveProgress) async throws -> Snapshot {
        _ = try merged.encoded()
        let sizes = try merged.blockSizes()
        let remoteKeys = Set(try latest.blockSizes().keys)
        let onDisk = try (before?.edits ?? before?.base)?.blockSizes() ?? [:]
        let download = sizes.keys.filter { onDisk[$0] == nil && remoteKeys.contains($0) }
        let upload = sizes.keys.filter { !remoteKeys.contains($0) }
        let total = (download + upload).reduce(Int64(0)) { $0 + Int64(sizes[$1] ?? 0) }
        var done: Int64 = 0
        progress(0, total)
        for key in download {
            guard let size = sizes[key] else { throw DriveError.invalidBlock }
            let bytes = try await remote.verified(key, size: size)
            try await disk.put(bytes, key: key)
            done += Int64(size)
            progress(done, total)
        }
        for key in upload {
            guard let size = sizes[key] else { throw DriveError.invalidBlock }
            let bytes = try await disk.verified(key, size: size)
            try await remote.put(bytes, key: key)
            done += Int64(size)
            progress(done, total)
        }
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
        let updated = State(schema: 1, owner: account, generation: generation, lastSync: Date(), base: published, edits: nil)
        try write(updated)
        return updated.snapshot
    }

    /// Verify every cached block, including history and Trash. Repair only
    /// content the server also references. Never replace a pending local edit
    /// with a server version or change the sync baseline during this check.
    func verifyOfflineFiles(with remote: any DriveStorage, owner: String,
                            progress: DriveProgress = { _, _ in }) async throws -> Int {
        guard account == owner else { throw DriveError.accountChanged }
        let fd = try lock()
        defer { close(fd) }
        guard let current = try state() else { throw DriveError.offline }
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
    func preserveAndRefresh(with remote: any DriveStorage, owner: String, library: DiskDriveStorage,
                            progress: DriveProgress = { _, _ in }) async throws -> Snapshot {
        guard account == owner else { throw DriveError.accountChanged }
        let fd = try lock()
        defer { close(fd) }
        guard let previous = try state() else { throw DriveError.offline }
        let latest = try await remote.load()
        let contents = previous.snapshot.catalog
        var local = try await library.load()
        let name = try local.uniqueName("Offline copy", in: nil)
        let parent = try local.createFolder(named: name, parent: nil)
        _ = try await DriveCopy.transfer(contents, from: disk, to: library, catalog: local, parent: parent, progress: progress)
        return try await exchange(before: previous, latest: latest, merged: latest, remote: remote, progress: progress)
    }

    func moveToTrash() throws {
        let fd = try lock()
        defer { close(fd) }
        guard let current = try state() else { throw DriveError.offline }
        guard current.edits == nil else { throw DriveError.pendingChanges }
        try FileManager.default.trashItem(at: root, resultingItemURL: nil)
    }
}
