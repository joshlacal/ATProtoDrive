import Darwin
import DriveCore
import Foundation

/// Origin of a local `.atdlock` encrypted backup snapshot.
/// Retention pruning ONLY ever touches `.scheduled` snapshots and NEVER deletes `.manual` backups.
enum DriveBackupOrigin: String, Codable, Equatable, Sendable {
    case manual
    case scheduled
}

/// Metadata recorded in `.backup-metadata.json` alongside `.atdlock` files on `DriveBackupShelf`.
struct DriveBackupSnapshotMetadata: Codable, Equatable, Sendable {
    let filename: String
    let createdAt: Date
    let sourceLibraryID: String
    let catalogRevision: Int
    let catalogDigest: String
    let origin: DriveBackupOrigin
}

/// Freshness summary comparing a library's current catalog state against its latest recorded backup.
struct DriveBackupFreshness: Equatable, Sendable {
    let sourceLibraryID: String
    let lastBackupAt: Date?
    let lastBackupFilename: String?
    let lastBackupRevision: Int?
    let lastBackupDigest: String?
    let hasUnbackedUpChanges: Bool
}

/// Shared sidecar metadata store (`.backup-metadata.json`) confined strictly to the sandboxed
/// App Group `Encrypted Backups` directory, used by both `DriveBackupShelf` in `ATProtoDrive.app`
/// and `DriveScheduledBackupMonitor` in `ATProtoDriveSyncAgent.app`.
struct DriveBackupMetadataStore: Sendable {
    static let filename = ".backup-metadata.json"

    let root: URL

    var fileURL: URL {
        root.appendingPathComponent(Self.filename)
    }

    func loadAll() -> [String: DriveBackupSnapshotMetadata] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? decoder.decode([String: DriveBackupSnapshotMetadata].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    func record(_ metadata: DriveBackupSnapshotMetadata) throws {
        try DiskDriveStorage.makePrivateDirectory(root)
        var all = loadAll()
        all[metadata.filename] = metadata
        try saveAll(all)
    }

    func remove(filename: String) throws {
        var all = loadAll()
        guard all.removeValue(forKey: filename) != nil else { return }
        try saveAll(all)
    }

    func metadata(forFilename filename: String) -> DriveBackupSnapshotMetadata? {
        loadAll()[filename]
    }

    func freshness(
        for sourceLibraryID: String,
        currentRevision: Int,
        currentDigest: String
    ) -> DriveBackupFreshness {
        let fm = FileManager.default
        let matching = loadAll().values
            .filter { $0.sourceLibraryID == sourceLibraryID }
            .filter { fm.fileExists(atPath: root.appendingPathComponent($0.filename).path) }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.filename < rhs.filename
            }

        guard let latest = matching.first else {
            return DriveBackupFreshness(
                sourceLibraryID: sourceLibraryID,
                lastBackupAt: nil,
                lastBackupFilename: nil,
                lastBackupRevision: nil,
                lastBackupDigest: nil,
                hasUnbackedUpChanges: true
            )
        }

        let changed = latest.catalogRevision != currentRevision || latest.catalogDigest != currentDigest
        return DriveBackupFreshness(
            sourceLibraryID: sourceLibraryID,
            lastBackupAt: latest.createdAt,
            lastBackupFilename: latest.filename,
            lastBackupRevision: latest.catalogRevision,
            lastBackupDigest: latest.catalogDigest,
            hasUnbackedUpChanges: changed
        )
    }

    /// Prunes ONLY snapshots explicitly recorded with `origin == .scheduled` for `sourceLibraryID`
    /// beyond `limit` (keeping the newest `limit` scheduled snapshots). Manual `.atdlock` files
    /// and untracked files are NEVER deleted.
    @discardableResult
    func pruneScheduledSnapshots(for sourceLibraryID: String, keeping limit: Int) throws -> [URL] {
        let clampedLimit = max(1, limit)
        let fm = FileManager.default
        var all = loadAll()
        let scheduled = all.values
            .filter { $0.origin == .scheduled && $0.sourceLibraryID == sourceLibraryID }
            .filter { fm.fileExists(atPath: root.appendingPathComponent($0.filename).path) }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.filename < rhs.filename
            }

        guard scheduled.count > clampedLimit else { return [] }
        let excess = scheduled.dropFirst(clampedLimit)
        var pruned: [URL] = []

        for item in excess {
            let url = root.appendingPathComponent(item.filename)
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true,
                  info.isSymbolicLink != true
            else {
                all.removeValue(forKey: item.filename)
                continue
            }
            var trashedURL: NSURL?
            do {
                try fm.trashItem(at: url, resultingItemURL: &trashedURL)
            } catch {
                try fm.removeItem(at: url)
            }
            all.removeValue(forKey: item.filename)
            pruned.append(url)
        }

        if !pruned.isEmpty {
            try saveAll(all)
        }
        return pruned
    }

    private func saveAll(_ metadata: [String: DriveBackupSnapshotMetadata]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(metadata)
        let stage = root.appendingPathComponent(".\(UUID().uuidString).backup-metadata.tmp")
        let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: stage)
        }
        try handle.write(contentsOf: data)
        try handle.close()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: stage)
        } else {
            try FileManager.default.moveItem(at: stage, to: fileURL)
        }
    }
}

/// Outcome of a sandbox-confined backup freshness & schedule evaluation pass.
struct DriveBackupScheduleCheckOutcome: Equatable, Sendable {
    let freshnessByLibrary: [String: DriveBackupFreshness]
    let overdueLibraryIDs: Set<String>
    let unbackedUpLibraryIDs: Set<String>
    let errorsByLibrary: [String: String]
}

/// Monitors opt-in encrypted backup freshness and reminder cadence inside the sandboxed App Group
/// container on behalf of `ATProtoDriveSyncAgent` and `DriveRecoveryView`.
///
/// Security & Labyrinth invariants:
/// - NEVER accesses Keychain or stores/reuses Labyrinth backup recovery codes.
/// - NEVER reads or writes outside the sandboxed App Group container (`libraryRoot`, `offlineRoot`,
///   `locksRoot`, `configStore.root`).
/// - Actual `.atdlock` archive creation remains an explicit user ceremony in `DriveArchiveSheet`
///   with a freshly generated 40-character offline recovery code.
actor DriveScheduledBackupMonitor {
    let configStore: DriveSharedConfigStore
    let libraryRoot: URL
    let offlineRoot: URL
    let locksRoot: URL
    let now: @Sendable () -> Date

    init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        libraryRoot: URL = DriveSharedContainer.libraryRootURL(),
        offlineRoot: URL = DriveSharedContainer.offlineRootURL(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.configStore = configStore
        self.libraryRoot = libraryRoot
        self.offlineRoot = offlineRoot
        self.locksRoot = locksRoot
        self.now = now
    }

    /// Evaluates backup freshness for configured libraries if reminder monitoring is enabled
    /// (or when `force == true`). Returns `nil` when monitoring is disabled.
    @discardableResult
    func evaluateIfEnabled(force: Bool = false) async -> DriveBackupScheduleCheckOutcome? {
        let config = configStore.loadScheduledBackupConfig()
        guard config.canMonitor else {
            return nil
        }

        let timestamp = now()
        if !force, let lastCheckedAt = config.lastCheckedAt,
           timestamp.timeIntervalSince(lastCheckedAt) < min(config.cadence.intervalSeconds, 300) {
            return nil
        }

        let shelfRoot = libraryRoot.appending(path: "Encrypted Backups", directoryHint: .isDirectory)
        let metadataStore = DriveBackupMetadataStore(root: shelfRoot)

        var freshnessByLibrary: [String: DriveBackupFreshness] = [:]
        var overdueLibraryIDs: Set<String> = []
        var unbackedUpLibraryIDs: Set<String> = []
        var errors: [String: String] = [:]

        for libraryID in config.targetLibraryIDs.sorted() {
            do {
                let lockURL = DriveCrossProcessLock.backupLockURL(forLibraryID: libraryID, locksRoot: locksRoot)
                let freshness = try await DriveCrossProcessLock.withLock(
                    at: lockURL,
                    timeout: .seconds(10)
                ) { () async throws -> DriveBackupFreshness? in
                    guard let catalog = try await loadSandboxedCatalog(for: libraryID) else {
                        return nil
                    }
                    let catalogDigest = DriveFormat.digest(try catalog.encoded())
                    return metadataStore.freshness(
                        for: libraryID,
                        currentRevision: catalog.revision,
                        currentDigest: catalogDigest
                    )
                }

                guard let freshness else { continue }
                freshnessByLibrary[libraryID] = freshness
                if freshness.hasUnbackedUpChanges {
                    unbackedUpLibraryIDs.insert(libraryID)
                }
                if config.isOverdue(lastBackupAt: freshness.lastBackupAt, now: timestamp) {
                    overdueLibraryIDs.insert(libraryID)
                }
            } catch {
                errors[libraryID] = error.localizedDescription
            }
        }

        let previousOverdue = config.overdueLibraryIDs
        let previousUnbackedUp = config.unbackedUpLibraryIDs
        let overdueSnapshot = overdueLibraryIDs
        let unbackedUpSnapshot = unbackedUpLibraryIDs
        let aggregatedError = errors.isEmpty ? nil : errors.values.sorted().joined(separator: " ")

        _ = try? await configStore.updateScheduledBackupConfig {
            $0.lastCheckedAt = timestamp
            $0.overdueLibraryIDs = overdueSnapshot
            $0.unbackedUpLibraryIDs = unbackedUpSnapshot
            $0.lastError = aggregatedError
        }

        if overdueLibraryIDs != previousOverdue || unbackedUpLibraryIDs != previousUnbackedUp {
            DriveSignalLedger(root: configStore.root).record(.driveDidChange, scope: .global)
        }

        return DriveBackupScheduleCheckOutcome(
            freshnessByLibrary: freshnessByLibrary,
            overdueLibraryIDs: overdueLibraryIDs,
            unbackedUpLibraryIDs: unbackedUpLibraryIDs,
            errorsByLibrary: errors
        )
    }

    private func loadSandboxedCatalog(for libraryID: String) async throws -> DriveCatalog? {
        if libraryID == DriveScheduledBackupConfig.localLibraryID {
            return try await DiskDriveStorage(root: libraryRoot).load()
        }
        let replica = DriveReplica(root: offlineRoot, account: libraryID)
        do {
            return try await replica.load()
        } catch DriveError.offline {
            return nil
        }
    }
}
