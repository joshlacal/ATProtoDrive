import Foundation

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
/// requires a recovery code and never claims to have verified its contents.
actor DriveBackupShelf {
    struct Entry: Identifiable, Sendable {
        let url: URL
        let modified: Date
        let size: Int64
        var id: URL { url }
    }

    let root: URL
    init(root: URL) { self.root = root }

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
        var result = [Entry]()
        for url in urls {
            try Task.checkCancellation()
            guard DriveArchive.OpenFile(url) != nil, let info = try? url.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, let date = info.contentModificationDate else { continue }
            result.append(Entry(url: url, modified: date, size: Int64(size)))
        }
        return result.sorted { $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified > $1.modified }
    }
}
