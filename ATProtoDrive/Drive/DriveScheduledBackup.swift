import Darwin
import Foundation
import Security

/// Origin of a local `.atdlock` encrypted backup snapshot.
/// Retention pruning ONLY ever touches `.scheduled` snapshots and NEVER deletes `.manual` backups.
enum DriveBackupOrigin: String, Codable, Equatable, Sendable {
    case manual
    case scheduled
}

/// Metadata recorded in `.backup-metadata.json` alongside `.atdlock` files on `DriveBackupShelf`
/// (or a custom scheduled backup destination folder).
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

/// Shared sidecar metadata store (`.backup-metadata.json`) used by both `DriveBackupShelf`
/// in `ATProtoDrive.app` and `DriveScheduledBackupRunner` in `ATProtoDriveSyncAgent.app`.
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

/// Shared Keychain abstraction for storing the opt-in scheduled backup recovery code.
/// Only populated after the user explicitly confirms they have saved the 40-character code.
protocol DriveScheduledBackupKeyStore: Sendable {
    func recoveryCode() throws -> String?
    func setRecoveryCode(_ code: String) throws
    func removeRecoveryCode() throws
}

struct KeychainDriveScheduledBackupKeyStore: DriveScheduledBackupKeyStore {
    static let service = "blue.catbird.atprotodrive.scheduled-backup.v1"
    static let account = "scheduled-backup-recovery-code"

    let accessGroup: String?
    private let backend: any DriveKeychainBackend

    init(
        accessGroup: String? = DriveSharedContainer.keychainAccessGroup,
        backend: any DriveKeychainBackend = SystemDriveKeychainBackend()
    ) {
        self.accessGroup = accessGroup
        self.backend = backend
    }

    private func baseQuery(dataProtection: Bool = true) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func recoveryCode() throws -> String? {
        var query = baseQuery(dataProtection: true)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, result) = backend.copyMatching(query)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw DriveKeychainError.from(status: status)
        }
        guard let data = result as? Data,
              let code = String(data: data, encoding: .utf8),
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw DriveKeychainError.invalidPayload
        }
        return code
    }

    func setRecoveryCode(_ code: String) throws {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, let data = normalized.data(using: .utf8) else {
            throw DriveError.invalidCode
        }
        let query = baseQuery(dataProtection: true)
        let updateStatus = backend.update(query, attributes: [kSecValueData as String: data])
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw DriveKeychainError.from(status: updateStatus)
        }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = backend.add(attributes)
        guard addStatus == errSecSuccess else {
            throw DriveKeychainError.from(status: addStatus)
        }
    }

    func removeRecoveryCode() throws {
        let status = backend.delete(baseQuery(dataProtection: true))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DriveKeychainError.from(status: status)
        }
    }
}

/// Self-contained `.atdlock` Drive archive writer & verifier usable in `ATProtoDriveSyncAgent`
/// without pulling in SwiftUI or `BackupService`. Produces archives byte-compatible with `DriveArchive.inspect`.
enum DriveScheduledBackupArchiveWriter {
    static let fileExtension = "atdlock"

    private struct Descriptor: Codable {
        let kind: String
        let indexLength: Int
    }

    static func makeFilename(now: Date = Date()) -> String {
        let date = now.formatted(.iso8601.year().month().day())
        return "ATProtoDrive \(date) \(UUID().uuidString.prefix(8)).\(fileExtension)"
    }

    /// Exports `catalog` and all referenced blocks from `storage` into an encrypted `.atdlock`
    /// file in `directory`, verifies the completed ciphertext by reading back every frame,
    /// and atomically moves it into place.
    static func exportDrive(
        catalog original: DriveCatalog,
        storage: any DriveReadable,
        code: String,
        to directory: URL,
        filename: String? = nil
    ) async throws -> URL {
        try Task.checkCancellation()
        try DiskDriveStorage.makePrivateDirectory(directory)
        let targetName = filename ?? makeFilename()
        let stage = directory.appendingPathComponent(".\(UUID().uuidString).partial")
        let destination = directory.appendingPathComponent(targetName)

        let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            try? FileManager.default.removeItem(at: stage)
        }

        var writer = try LabyrinthFrames.Writer(file: file, code: code)
        let catalog = try await storage.listed(original)
        let index = try catalog.encoded()
        let descriptor = try JSONEncoder().encode(Descriptor(kind: "drive", indexLength: index.count))
        try writer.write(descriptor, as: .descriptor)
        try writer.writeChunks(index, as: .index)
        let blocks = try catalog.blocks().values.sorted { $0.key < $1.key }
        for block in blocks {
            let bytes = try await storage.verified(block)
            try writer.write(bytes, as: .content)
        }
        try writer.finish()

        try verifyDriveArchive(at: stage, code: code)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: stage, to: destination)
        return destination
    }

    /// Reads back and authenticates every frame and block digest in a `.atdlock` Drive archive.
    static func verifyDriveArchive(at url: URL, code: String) throws {
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var reader = try LabyrinthFrames.Reader(file: file, code: code)
        guard let descriptorFrame = try reader.next(), descriptorFrame.kind == .descriptor else {
            throw DriveError.invalidArchive
        }
        let descriptor = try JSONDecoder().decode(Descriptor.self, from: descriptorFrame.data)
        guard descriptor.kind == "drive",
              descriptor.indexLength > 0,
              descriptor.indexLength <= DriveFormat.maximumIndexBytes
        else {
            throw DriveError.invalidArchive
        }

        var indexData = Data()
        indexData.reserveCapacity(descriptor.indexLength)
        while indexData.count < descriptor.indexLength {
            guard let chunk = try reader.next(), chunk.kind == .index else {
                throw DriveError.invalidArchive
            }
            indexData.append(chunk.data)
            guard indexData.count <= descriptor.indexLength else {
                throw DriveError.invalidArchive
            }
        }
        let catalog = try DriveCatalog.decode(indexData)
        let expectedBlocks = try catalog.blocks().values.sorted { $0.key < $1.key }
        for block in expectedBlocks {
            guard let frame = try reader.next(), frame.kind == .content else {
                throw DriveError.invalidArchive
            }
            guard frame.data.count == block.size, DriveFormat.digest(frame.data) == block.key else {
                throw DriveError.invalidArchive
            }
        }
        guard let endFrame = try reader.next(),
              endFrame.kind == .end,
              endFrame.data == LabyrinthFrames.terminal,
              try reader.next() == nil
        else {
            throw DriveError.invalidArchive
        }
    }
}

/// Outcome of a single scheduled backup pass across configured libraries.
struct DriveScheduledBackupRunOutcome: Equatable, Sendable {
    let createdSnapshots: [String: URL]
    let skippedUnchangedLibraries: Set<String>
    let prunedSnapshots: [URL]
    let errorsByLibrary: [String: String]
}

/// Executes opt-in scheduled encrypted backups on behalf of `ATProtoDriveSyncAgent` (and manual
/// "Back Up Now" triggers from `DriveRecoveryView`), coordinating with `DriveCrossProcessLock`.
actor DriveScheduledBackupRunner {
    let configStore: DriveSharedConfigStore
    let keyStore: any DriveScheduledBackupKeyStore
    let libraryRoot: URL
    let offlineRoot: URL
    let locksRoot: URL
    let now: @Sendable () -> Date
    let cloudStorageFactory: @Sendable (String) async throws -> any DriveStorage

    init(
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        keyStore: any DriveScheduledBackupKeyStore = KeychainDriveScheduledBackupKeyStore(),
        libraryRoot: URL = DriveSharedContainer.libraryRootURL(),
        offlineRoot: URL = DriveSharedContainer.offlineRootURL(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        now: @escaping @Sendable () -> Date = Date.init,
        cloudStorageFactory: @escaping @Sendable (String) async throws -> any DriveStorage = { did in
            try await DriveSharedAuthClient.makePersonalStorage(
                for: did,
                replica: DriveReplica(root: DriveSharedContainer.offlineRootURL(), account: did),
                acquireAuthLock: false
            )
        }
    ) {
        self.configStore = configStore
        self.keyStore = keyStore
        self.libraryRoot = libraryRoot
        self.offlineRoot = offlineRoot
        self.locksRoot = locksRoot
        self.now = now
        self.cloudStorageFactory = cloudStorageFactory
    }

    /// Runs scheduled backups if enabled, recovery-code-confirmed, and due (or if `force == true`).
    @discardableResult
    func runIfDue(force: Bool = false) async -> DriveScheduledBackupRunOutcome? {
        let config = configStore.loadScheduledBackupConfig()
        guard config.canRunUnattended else {
            return nil
        }
        let timestamp = now()
        guard force || config.isDue(now: timestamp) else {
            return nil
        }

        let recoveryCode: String
        do {
            guard let stored = try keyStore.recoveryCode(),
                  !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                _ = try? await configStore.updateScheduledBackupConfig {
                    $0.lastError = "Scheduled backup recovery code is missing from Keychain. Re-confirm your code in Backups."
                }
                return DriveScheduledBackupRunOutcome(
                    createdSnapshots: [:],
                    skippedUnchangedLibraries: [],
                    prunedSnapshots: [],
                    errorsByLibrary: ["schedule": "Missing scheduled backup recovery code in Keychain."]
                )
            }
            recoveryCode = stored
        } catch {
            let message = error.localizedDescription
            _ = try? await configStore.updateScheduledBackupConfig {
                $0.lastError = message
            }
            return DriveScheduledBackupRunOutcome(
                createdSnapshots: [:],
                skippedUnchangedLibraries: [],
                prunedSnapshots: [],
                errorsByLibrary: ["schedule": message]
            )
        }

        let destinationRoot: URL
        if let customPath = config.customDestinationPath {
            destinationRoot = URL(fileURLWithPath: customPath, isDirectory: true)
        } else {
            destinationRoot = libraryRoot.appending(path: "Encrypted Backups", directoryHint: .isDirectory)
        }
        let metadataStore = DriveBackupMetadataStore(root: destinationRoot)

        var created: [String: URL] = [:]
        var skipped: Set<String> = []
        var pruned: [URL] = []
        var errors: [String: String] = [:]

        for libraryID in config.targetLibraryIDs.sorted() {
            do {
                let lockURL = DriveCrossProcessLock.backupLockURL(forLibraryID: libraryID, locksRoot: locksRoot)
                let result: (url: URL?, prunedURLs: [URL]) = try await DriveCrossProcessLock.withLock(
                    at: lockURL,
                    timeout: .seconds(20)
                ) {
                    let storage: any DriveStorage
                    if libraryID == DriveScheduledBackupConfig.localLibraryID {
                        storage = DiskDriveStorage(root: libraryRoot)
                    } else {
                        storage = try await cloudStorageFactory(libraryID)
                    }

                    let catalog = try await storage.load()
                    let catalogDigest = DriveFormat.digest(try catalog.encoded())
                    let freshness = metadataStore.freshness(
                        for: libraryID,
                        currentRevision: catalog.revision,
                        currentDigest: catalogDigest
                    )
                    if !freshness.hasUnbackedUpChanges && !force {
                        return (nil, [])
                    }

                    let archiveURL = try await DriveScheduledBackupArchiveWriter.exportDrive(
                        catalog: catalog,
                        storage: storage,
                        code: recoveryCode,
                        to: destinationRoot,
                        filename: DriveScheduledBackupArchiveWriter.makeFilename(now: timestamp)
                    )
                    try metadataStore.record(
                        DriveBackupSnapshotMetadata(
                            filename: archiveURL.lastPathComponent,
                            createdAt: timestamp,
                            sourceLibraryID: libraryID,
                            catalogRevision: catalog.revision,
                            catalogDigest: catalogDigest,
                            origin: .scheduled
                        )
                    )
                    let prunedURLs = try metadataStore.pruneScheduledSnapshots(
                        for: libraryID,
                        keeping: config.clampedRetentionLimit
                    )
                    return (archiveURL, prunedURLs)
                }

                if let archiveURL = result.url {
                    created[libraryID] = archiveURL
                    pruned.append(contentsOf: result.prunedURLs)
                } else {
                    skipped.insert(libraryID)
                }
            } catch {
                errors[libraryID] = error.localizedDescription
            }
        }

        let aggregatedError = errors.isEmpty ? nil : errors.values.sorted().joined(separator: " ")
        _ = try? await configStore.updateScheduledBackupConfig {
            $0.lastRunAt = timestamp
            $0.lastError = aggregatedError
        }
        if !created.isEmpty || !pruned.isEmpty {
            DriveSignalLedger(root: configStore.root).record(.driveDidChange, scope: .global)
        }

        return DriveScheduledBackupRunOutcome(
            createdSnapshots: created,
            skippedUnchangedLibraries: skipped,
            prunedSnapshots: pruned,
            errorsByLibrary: errors
        )
    }
}
