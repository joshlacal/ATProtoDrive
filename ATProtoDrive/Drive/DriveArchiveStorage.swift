import Foundation
import DriveCore

extension DriveArchive {
    struct Attachment: Sendable {
        let name: String
        let version: DriveVersion
        let storage: any DriveStorage

        /// Fetch only ciphertext to a private temporary file. Always reconstruct by
        /// digest and use an app-generated path rather than the remote filename.
        func materialize(in directory: URL, progress: DriveProgress = { _, _ in }) async throws -> URL {
            try version.validate()
            let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(DriveArchive.fileExtension)
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DriveError.cannotWrite }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var done: Int64 = 0
            for block in try await storage.parts(of: version) {
                let bytes = try await storage.verified(block)
                try file.write(contentsOf: bytes)
                done += Int64(bytes.count)
                progress(done, version.size)
            }
            try file.close()
            return url
        }
    }

    static func exportToDrive(_ source: Source, code: String, target: any DriveStorage,
                              name: Name = Name(), phase: PhaseHandler = { _ in }, progress: @escaping DriveProgress = { _, _ in }) async throws -> String {
        // Confirm the personal Space exists before encrypting. Never create a
        // Space silently or fall back to a public record or plaintext package.
        let catalog = try await target.load()
        guard try catalog.uniqueName(name.filename, in: nil) == name.filename else { throw DriveError.duplicateName }
        let scratch = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = try await export(source, code: code, to: scratch, name: name, phase: phase, progress: progress)
        await phase(.uploading)
        let result = try await DriveFiles.importItems([file], into: nil, catalog: catalog, storage: target, progress: progress)
        guard let id = result.selection.first, let saved = result.catalog.items[id], let version = saved.current else { throw DriveError.invalidArchive }
        // Read everything back. A backup that can't be read must not look like a good one.
        do {
            for block in try await target.parts(of: version) { _ = try await target.verified(block) }
        } catch DriveError.invalidBlock {
            var draft = result.catalog
            try draft.trash([id])
            _ = try await target.save(draft, replacing: result.catalog)
            throw DriveError.invalidArchive
        }
        return saved.name
    }

    static func scratchDirectory() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ATD-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }
}

/// Only explicitly saved local backups appear here. Listing a backup never
/// requires a recovery code and never claims to have verified its contents
/// unless its current file size and modification timestamp match a recorded
/// verification on this Mac.
actor DriveBackupShelf {
    struct VerificationRecord: Codable, Equatable, Sendable {
        let verifiedAt: Date
        let itemCount: Int
        let kind: DriveArchive.Kind
    }

    struct Entry: Identifiable, Sendable {
        let url: URL
        let modified: Date
        let size: Int64
        let verification: VerificationRecord?
        let origin: DriveBackupOrigin
        let sourceLibraryID: String?
        var id: URL { url }

        init(
            url: URL,
            modified: Date,
            size: Int64,
            verification: VerificationRecord? = nil,
            origin: DriveBackupOrigin = .manual,
            sourceLibraryID: String? = nil
        ) {
            self.url = url
            self.modified = modified
            self.size = size
            self.verification = verification
            self.origin = origin
            self.sourceLibraryID = sourceLibraryID
        }
    }

    private struct StoredVerification: Codable, Equatable, Sendable {
        let fileSize: Int64
        let modifiedAt: Date
        let verification: VerificationRecord
    }

    private static let historyFilename = ".verification-history.json"

    let root: URL
    init(root: URL) { self.root = root }

    private var historyURL: URL {
        root.appendingPathComponent(Self.historyFilename)
    }

    private var metadataStore: DriveBackupMetadataStore {
        DriveBackupMetadataStore(root: root)
    }

    func directory() throws -> URL {
        try DiskDriveStorage.makePrivateDirectory(root)
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw DriveError.cannotWrite }
        return root
    }

    func list() throws -> [Entry] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory(), includingPropertiesForKeys: Array(keys))
        let history = loadHistory()
        let metadataByFilename = metadataStore.loadAll()
        var result = [Entry]()
        for url in urls {
            try Task.checkCancellation()
            guard DriveArchive.OpenFile(url) != nil, let info = try? url.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, let date = info.contentModificationDate else { continue }
            let byteCount = Int64(size)
            let verification = matchedVerification(for: url, size: byteCount, modified: date, in: history)
            let snapshotMeta = metadataByFilename[url.lastPathComponent]
            result.append(
                Entry(
                    url: url,
                    modified: date,
                    size: byteCount,
                    verification: verification,
                    origin: snapshotMeta?.origin ?? .manual,
                    sourceLibraryID: snapshotMeta?.sourceLibraryID
                )
            )
        }
        return result.sorted { $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified > $1.modified }
    }

    /// Records snapshot metadata in the `.backup-metadata.json` sidecar for freshness tracking
    /// and scheduled retention management.
    func recordSnapshot(
        for url: URL,
        sourceLibraryID: String,
        catalogRevision: Int,
        catalogDigest: String,
        origin: DriveBackupOrigin,
        createdAt: Date = Date()
    ) throws {
        guard DriveArchive.OpenFile(url) != nil else { return }
        _ = try directory()
        try metadataStore.record(
            DriveBackupSnapshotMetadata(
                filename: url.lastPathComponent,
                createdAt: createdAt,
                sourceLibraryID: sourceLibraryID,
                catalogRevision: catalogRevision,
                catalogDigest: catalogDigest,
                origin: origin
            )
        )
    }

    /// Returns backup freshness comparing `currentRevision` and `currentDigest` against the
    /// latest recorded snapshot for `sourceLibraryID` still present on disk.
    func freshness(
        for sourceLibraryID: String,
        currentRevision: Int,
        currentDigest: String
    ) -> DriveBackupFreshness {
        metadataStore.freshness(
            for: sourceLibraryID,
            currentRevision: currentRevision,
            currentDigest: currentDigest
        )
    }

    /// Moves a local `.atdlock` shelf entry to Finder Trash and removes its sidecar metadata.
    func delete(entry: Entry) throws {
        try delete(url: entry.url)
    }

    /// Moves a local `.atdlock` file in the shelf to Finder Trash and cleans up its sidecar records.
    func delete(url: URL) throws {
        guard DriveArchive.OpenFile(url) != nil else { throw DriveError.invalidLocation }
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalParent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
        guard canonicalParent == canonicalRoot else { throw DriveError.invalidLocation }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true else { throw DriveError.invalidLocation }

        var trashedURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashedURL)

        var history = loadHistory()
        if history.removeValue(forKey: canonicalKey(for: url)) != nil {
            try? saveHistory(history)
        }
        try? metadataStore.remove(filename: url.lastPathComponent)
    }

    /// Prunes ONLY scheduled snapshots for `sourceLibraryID` beyond `limit`.
    /// Manual `.atdlock` files are never deleted automatically.
    @discardableResult
    func pruneScheduledSnapshots(for sourceLibraryID: String, keeping limit: Int) throws -> [URL] {
        let pruned = try metadataStore.pruneScheduledSnapshots(for: sourceLibraryID, keeping: limit)
        if !pruned.isEmpty {
            var history = loadHistory()
            var historyChanged = false
            for url in pruned where history.removeValue(forKey: canonicalKey(for: url)) != nil {
                historyChanged = true
            }
            if historyChanged {
                try? saveHistory(history)
            }
        }
        return pruned
    }

    /// Persists verification history bound to the file's current size and modification timestamp.
    /// If the file is later modified or replaced, `list()` will no longer report it as verified.
    func recordVerification(for url: URL, summary: DriveArchive.Summary, verifiedAt: Date = Date()) throws {
        guard DriveArchive.OpenFile(url) != nil else { return }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        guard let info = try? freshURL.resourceValues(forKeys: keys),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, let modified = info.contentModificationDate else {
            return
        }
        _ = try directory()
        var history = loadHistory()
        let record = StoredVerification(
            fileSize: Int64(size),
            modifiedAt: modified,
            verification: VerificationRecord(verifiedAt: verifiedAt, itemCount: summary.count, kind: summary.kind)
        )
        history[canonicalKey(for: url)] = record
        try saveHistory(history)
    }

    /// Moves a managed `.atdlock` archive to the macOS Trash and removes its verification and sidecar metadata records.
    func trash(_ entry: Entry) throws {
        let key = canonicalKey(for: entry.url)
        var trashedURL: NSURL?
        try FileManager.default.trashItem(at: entry.url, resultingItemURL: &trashedURL)
        try removeVerification(forCanonicalKey: key)
        try? metadataStore.remove(filename: entry.url.lastPathComponent)
    }

    /// Removes any persisted verification record for `url`.
    func removeVerification(for url: URL) throws {
        try removeVerification(forCanonicalKey: canonicalKey(for: url))
    }

    private func removeVerification(forCanonicalKey key: String) throws {
        var history = loadHistory()
        guard history.removeValue(forKey: key) != nil else { return }
        try saveHistory(history)
    }

    private func canonicalKey(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func matchedVerification(
        for url: URL,
        size: Int64,
        modified: Date,
        in history: [String: StoredVerification]
    ) -> VerificationRecord? {
        guard let stored = history[canonicalKey(for: url)],
              stored.fileSize == size,
              abs(stored.modifiedAt.timeIntervalSince(modified)) < 0.001 else {
            return nil
        }
        return stored.verification
    }

    private func loadHistory() -> [String: StoredVerification] {
        guard let data = try? Data(contentsOf: historyURL),
              let decoded = try? JSONDecoder().decode([String: StoredVerification].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveHistory(_ history: [String: StoredVerification]) throws {
        let data = try JSONEncoder().encode(history)
        let stage = root.appendingPathComponent(".\(UUID().uuidString).history.tmp")
        let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: stage)
        }
        try handle.write(contentsOf: data)
        try handle.close()
        if FileManager.default.fileExists(atPath: historyURL.path) {
            _ = try FileManager.default.replaceItemAt(historyURL, withItemAt: stage)
        } else {
            try FileManager.default.moveItem(at: stage, to: historyURL)
        }
    }
}
