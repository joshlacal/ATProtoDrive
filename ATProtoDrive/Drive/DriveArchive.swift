import Foundation
import Petrel
import DriveCore

/// An encrypted file contains either a self-contained Drive snapshot or a verified
/// repository archive. Only the format identifier, salt and frame lengths are clear.
enum DriveArchive {
    static let fileExtension = "atdlock"

    struct OpenFile: Identifiable {
        let url: URL
        let id = UUID()

        init?(_ url: URL) {
            guard url.isFileURL, url.pathExtension.lowercased() == DriveArchive.fileExtension else { return nil }
            self.url = url
        }
    }

    /// A non-secret reference chosen before the recovery code is saved. It is
    /// independent of the source, the code and the archive's cryptographic salt.
    struct Name: Sendable {
        let filename: String

        init() {
            let date = Date().formatted(.iso8601.year().month().day())
            filename = "ATProtoDrive \(date) \(UUID().uuidString.prefix(8)).\(DriveArchive.fileExtension)"
        }
    }

    enum Phase: String, Sendable {
        case scanning = "Reading files from Finder"
        case encrypting = "Encrypting backup"
        case verifying = "Verifying encrypted backup"
        case uploading = "Uploading and checking encrypted files"
        case restoring = "Restoring to this Mac"
        case extracting = "Saving current files to Finder"
    }

    typealias PhaseHandler = @Sendable (Phase) async -> Void

    enum Source: Sendable {
        case drive(DriveCatalog, any DriveReadable)
        case finder([URL])
        case repository(BackupPackageSummary, BackupService)
    }

    enum Result: Sendable {
        case drive(DriveChange)
        case repository(BackupPackageSummary)
    }

    enum Kind: String, Codable, Sendable { case drive, repository }
    private struct Descriptor: Codable {
        let kind: Kind
        let indexLength: Int
    }

    struct Summary: Equatable, Sendable {
        let kind: Kind
        let count: Int
        let bytes: Int64
        let catalog: DriveCatalog?
        fileprivate let identity: Data
    }

    private enum Contents {
        case drive(DriveCatalog, LabyrinthFrames.Position)
        case repository(BackupManifest, Data, VerifiedCARSnapshot)

        func summary(identity: Data) -> Summary {
            switch self {
            case .drive(let catalog, _):
                Summary(kind: .drive, count: catalog.items.count, bytes: catalog.byteCount, catalog: catalog, identity: identity)
            case .repository(let manifest, _, _):
                Summary(kind: .repository, count: manifest.recordCount, bytes: manifest.carByteCount, catalog: nil, identity: identity)
            }
        }
    }

    /// A selected backup keeps history for active items. Do not include names
    /// of unselected parents, siblings, or files removed from a selected folder.
    static func selectedItems(_ ids: Set<UUID>, in catalog: DriveCatalog) async throws -> DriveCatalog {
        try Task.checkCancellation()
        for id in ids {
            guard let item = catalog.items[id], !catalog.isTrashed(item) else { throw DriveError.missing }
        }
        return try catalog.projection(of: ids, currentOnly: false)
    }

    static func export(_ source: Source, code: String, to directory: URL, name: Name = Name(),
                       phase: PhaseHandler = { _ in },
                       progress: DriveProgress = { _, _ in }) async throws -> URL {
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        let scoped: [URL]
        if case .finder(let urls) = source {
            scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        } else { scoped = [] }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        // Capture the source before creating a partial file, even when the user
        // chose to save the encrypted copy inside the folder being backed up.
        let drive: (DriveCatalog, any DriveReadable)?
        switch source {
        case .drive(let catalog, let storage): drive = (catalog, storage)
        case .finder(let urls):
            await phase(.scanning)
            drive = try await DriveFiles.finderSnapshot(urls, progress: progress)
        case .repository: drive = nil
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        let id = UUID().uuidString
        let stage = directory.appendingPathComponent(".\(id).partial")
        let destination = directory.appendingPathComponent(name.filename)
        let fd = open(stage.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            try? manager.removeItem(at: stage)
        }
        await phase(.encrypting)
        var writer = try LabyrinthFrames.Writer(file: file, code: code)
        let service: BackupService
        if let (original, storage) = drive {
            service = BackupService()
            // The archive format stores every block list, wherever the drive keeps them.
            let catalog = try await storage.listed(original)
            let index = try catalog.encoded()
            try writer.write(JSONEncoder().encode(Descriptor(kind: .drive, indexLength: index.count)), as: .descriptor)
            try writer.writeChunks(index, as: .index)
            let blocks = try catalog.blocks().values.sorted { $0.key < $1.key }
            let total = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
            var done: Int64 = 0
            progress(0, total)
            for block in blocks {
                let bytes = try await storage.verified(block)
                try writer.write(bytes, as: .content)
                done += Int64(bytes.count)
                progress(done, total)
            }
        } else if case .repository(let package, let verifier) = source {
            service = verifier
            let manifest = package.manifest
            let url = package.packageURL.appendingPathComponent(BackupManifest.defaultCARFilename)
            let payload = try DiskDriveStorage.readBounded(url, maximum: BackupService.defaultMaximumPublicCARBytes)
            _ = try verifyRepository(manifest, payload: payload, service: service)
            let index = try BackupCoding.makeEncoder().encode(manifest)
            try writer.write(JSONEncoder().encode(Descriptor(kind: .repository, indexLength: index.count)), as: .descriptor)
            try writer.writeChunks(index, as: .index)
            try writer.writeChunks(payload, as: .content)
            progress(Int64(payload.count), Int64(payload.count))
        } else { throw DriveError.invalidArchive }
        try writer.finish()
        // Read back the completed ciphertext, including the terminator, before publishing.
        await phase(.verifying)
        _ = try await inspect(stage, code: code, service: service, progress: progress)
        try Task.checkCancellation()
        try manager.moveItem(at: stage, to: destination)
        return destination
    }

    static func inspect(_ url: URL, code: String, service: BackupService = BackupService(),
                        progress: DriveProgress = { _, _ in }) async throws -> Summary {
        let (contents, identity) = try await read(url, code: code, service: service, progress: progress)
        return contents.summary(identity: identity)
    }

    /// Always restore into the local library. A cloud upload is a separate explicit action.
    static func restore(_ url: URL, code: String, to disk: DiskDriveStorage,
                        repositories: URL, service: BackupService = BackupService(), verified: Summary? = nil,
                        selection: Set<UUID>? = nil, phase: PhaseHandler = { _ in },
                        progress: DriveProgress = { _, _ in }) async throws -> Result {
        await phase(.verifying)
        let (contents, identity) = try await read(url, code: code, service: service, expected: verified?.identity, progress: progress)
        try Task.checkCancellation()
        await phase(.restoring)
        switch contents {
        case .drive(let recovered, _):
            var current = try await disk.load()
            let subset = try selection.map { try recovered.recoverySelection($0) } ?? recovered
            let added = try current.append(subset, into: nil)
            let keys = Set(try subset.blocks().keys)
            _ = try current.encoded()
            // No plaintext reaches local storage until the whole backup has authenticated.
            // During pass two we also re-check the index and every content hash.
            _ = try await read(url, code: code, service: service, destination: disk, selectedKeys: keys,
                               expected: identity, progress: progress)
            let restored = try current.nextRevision()
            try await disk.commit(restored, replacing: current.revision, waitForLock: nil)
            return .drive(DriveChange(restored, added))
        case .repository(let manifest, let payload, let snapshot):
            guard selection == nil else { throw DriveError.invalidArchive }
            let package = try service.writePackageAtomically(
                carData: payload, snapshot: snapshot, accessClassification: manifest.accessClassification,
                did: manifest.did, handle: manifest.handle, pdsURL: manifest.pdsURL, spaceURI: manifest.spaceURI,
                sanitizedBaseName: "Recovered", rootDirectory: repositories
            )
            return .repository(package)
        }
    }

    /// A Finder extraction reads only current, non-trashed versions. Recheck
    /// the entire archive before writing. Each seek is authenticated at the
    /// original frame number, then checked against the catalog's content hash.
    static func extract(_ url: URL, code: String, verified: Summary, selection: Set<UUID>? = nil,
                        to directory: URL, phase: PhaseHandler = { _ in },
                        progress: DriveProgress = { _, _ in }) async throws -> URL {
        guard verified.kind == .drive else { throw DriveError.invalidArchive }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        await phase(.verifying)
        let (contents, identity) = try await read(url, code: code, service: BackupService(), expected: verified.identity,
                                                  progress: progress)
        guard case .drive(let catalog, let start) = contents else { throw DriveError.invalidArchive }
        if let selection {
            for id in selection {
                guard let item = catalog.items[id], !catalog.isTrashed(item) else { throw DriveError.missing }
            }
        }
        let selected = try selection.map { try catalog.recoverySelection($0) } ?? catalog
        let roots = Set(selected.items.values.filter { $0.parent == nil && $0.trashedAt == nil }.map(\.id))
        let current = try selected.projection(of: roots)
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        let reader = try LabyrinthFrames.Reader(file: file, code: code)
        guard identity.starts(with: reader.header) else { throw DriveError.fileChanged }
        let source = try ArchivedBlocks(reader: reader, start: start, catalog: catalog)
        await phase(.extracting)
        progress(0, current.byteCount)
        return try await DriveFiles.export(current, from: source, to: directory, progress: progress)
    }

    /// Decrypts a single verified archive file's current version into a private `0o700`
    /// scratch directory for Quick Look preview. The caller owns cleanup of `directory`.
    static func extractPreviewFile(_ url: URL, code: String, verified: Summary, itemID: UUID,
                                   progress: DriveProgress = { _, _ in }) async throws -> (directory: URL, file: URL) {
        guard verified.kind == .drive else { throw DriveError.invalidArchive }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let (contents, identity) = try await read(url, code: code, service: BackupService(),
                                                  expected: verified.identity, progress: progress)
        guard case .drive(let catalog, let start) = contents,
              let item = catalog.items[itemID], !item.isFolder, let version = item.current else {
            throw DriveError.missing
        }
        guard version.size <= DriveFormat.maximumQuickLookBytes else { throw DriveError.previewTooLarge }
        try version.validate()
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        let reader = try LabyrinthFrames.Reader(file: file, code: code)
        guard identity.starts(with: reader.header) else { throw DriveError.fileChanged }
        let source = try ArchivedBlocks(reader: reader, start: start, catalog: catalog)
        let directory = try scratchDirectory()
        do {
            let outputURL = directory.appendingPathComponent(item.name)
            let fd = open(outputURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DriveError.cannotWrite }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var done: Int64 = 0
            progress(0, version.size)
            for block in try await source.parts(of: version) {
                try Task.checkCancellation()
                let data = try await source.verified(block)
                try handle.write(contentsOf: data)
                done += Int64(data.count)
                progress(done, version.size)
            }
            try handle.close()
            try? FileManager.default.setAttributes([.modificationDate: version.date], ofItemAtPath: outputURL.path)
            return (directory: directory, file: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private actor ArchivedBlocks: DriveReadable {
        private var reader: LabyrinthFrames.Reader
        private let entries: [String: (LabyrinthFrames.Position, Int)]

        init(reader: LabyrinthFrames.Reader, start: LabyrinthFrames.Position, catalog: DriveCatalog) throws {
            self.reader = reader
            var next = start
            var entries = [String: (LabyrinthFrames.Position, Int)]()
            for block in try catalog.blocks().values.sorted(by: { $0.key < $1.key }) {
                entries[block.key] = (next, block.size)
                next = next.after(contentSize: block.size)
            }
            self.entries = entries
        }

        func get(_ block: DriveBlock) throws -> Data {
            guard let (position, size) = entries[block.key] else { throw DriveError.invalidBlock }
            return try reader.readContent(at: position, size: size)
        }
    }

    private static func read(_ url: URL, code: String, service: BackupService,
                             destination: DiskDriveStorage? = nil, selectedKeys: Set<String> = [], expected: Data? = nil,
                             progress: DriveProgress = { _, _ in }) async throws -> (Contents, Data) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var reader = try LabyrinthFrames.Reader(file: file, code: code)
        let header = try reader.read(.descriptor)
        guard let info = try? JSONDecoder().decode(Descriptor.self, from: header),
              (1...DriveFormat.maximumIndexBytes).contains(info.indexLength) else { throw DriveError.invalidArchive }
        let index = try reader.readChunks(.index, count: info.indexLength)
        // Bind confirmation to this backup and its authenticated content list.
        let identity = reader.header + Data(DriveFormat.digest(header + index).utf8)
        if let expected, identity != expected { throw DriveError.fileChanged }
        switch info.kind {
        case .drive:
            let catalog = try DriveCatalog.decode(index)
            let contentStart = try reader.position()
            let blocks = try catalog.blocks().values.sorted { $0.key < $1.key }
            let total = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
            var done: Int64 = 0
            progress(0, total)
            for block in blocks {
                let key = block.key
                let data = try reader.read(.content, expected: block.size)
                guard DriveFormat.digest(data) == key else { throw DriveError.invalidBlock }
                if let destination, selectedKeys.contains(key) { try await destination.put(data, key: key) }
                done += Int64(data.count)
                progress(done, total)
            }
            try reader.finish()
            return (.drive(catalog, contentStart), identity)
        case .repository:
            guard destination == nil,
                  let manifest = try? BackupCoding.makeDecoder().decode(BackupManifest.self, from: index),
                  manifest.carByteCount > 0, manifest.carByteCount <= BackupService.defaultMaximumPublicCARBytes else {
                throw DriveError.invalidArchive
            }
            progress(0, manifest.carByteCount)
            let bytes = try reader.readChunks(.content, count: Int(manifest.carByteCount))
            try reader.finish()
            let snapshot = try verifyRepository(manifest, payload: bytes, service: service)
            progress(manifest.carByteCount, manifest.carByteCount)
            return (.repository(manifest, bytes, snapshot), identity)
        }
    }

    /// Rebuild the browser index from the verified CAR or STAR, never from a supplied path or index file.
    private static func verifyRepository(_ manifest: BackupManifest, payload: Data,
                                         service: BackupService) throws -> VerifiedCARSnapshot {
        guard manifest.schemaVersion == BackupManifest.currentSchemaVersion,
              manifest.carFilename == BackupManifest.defaultCARFilename,
              manifest.carByteCount == payload.count,
              manifest.carSHA256 == BackupCoding.sha256Hex(of: payload) else { throw DriveError.invalidArchive }
        let snapshot: VerifiedCARSnapshot
        switch manifest.accessClassification {
        case .publicRepository(let did) where did == manifest.did && manifest.spaceURI == nil:
            snapshot = try service.operations.verifyPublicCAR(payload, did)
        case .permissionedSpace(let uri, let did) where did == manifest.did && uri == manifest.spaceURI:
            snapshot = try service.operations.verifySpaceArchive(payload, SpaceRef(uriString: LegacySpaceURI.normalized(uri)), did)
        default:
            throw DriveError.invalidArchive
        }
        guard snapshot.commitRev == manifest.commitRev, snapshot.commitCID == manifest.commitCID,
              snapshot.records.count == manifest.recordCount,
              Dictionary(grouping: snapshot.records, by: \.collection).mapValues(\.count) == manifest.collectionCounts else {
            throw DriveError.invalidArchive
        }
        return snapshot
    }
}
