import Darwin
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
        case restoring = "Restoring backup"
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

    struct BlockFrameLocation: Equatable, Sendable {
        let offset: UInt64
        let frameIndex: UInt64
        let size: Int
    }

    /// Scoped, in-memory preview handle retaining the derived archive key and verified
    /// block frame locations from an inspection pass. Never serialize, log, or persist;
    /// releasing the reference zeroizes the underlying Rust session key.
    final class PreviewSession: Sendable {
        let summary: Summary
        fileprivate let session: LabyrinthFrames.Session
        let blockLocations: [String: BlockFrameLocation]

        fileprivate init(
            summary: Summary,
            session: LabyrinthFrames.Session,
            blockLocations: [String: BlockFrameLocation]
        ) {
            self.summary = summary
            self.session = session
            self.blockLocations = blockLocations
        }
    }

    struct Inspection: Sendable {
        let summary: Summary
        let previewSession: PreviewSession?
    }

    private enum Contents {
        case drive(DriveCatalog)
        case repository(BackupManifest, Data, VerifiedCARSnapshot)

        func summary(identity: Data) -> Summary {
            switch self {
            case .drive(let catalog):
                Summary(kind: .drive, count: catalog.items.count, bytes: catalog.byteCount, catalog: catalog, identity: identity)
            case .repository(let manifest, _, _):
                Summary(kind: .repository, count: manifest.recordCount, bytes: manifest.carByteCount, catalog: nil, identity: identity)
            }
        }
    }

    private struct OpenedArchive {
        var reader: LabyrinthFrames.Reader
        let kind: Kind
        let index: Data
        let identity: Data
    }

    private static func openAndReadIndex(
        _ file: FileHandle,
        code: String,
        expected: Data? = nil
    ) throws -> OpenedArchive {
        var reader = try LabyrinthFrames.Reader(file: file, code: code)
        return try readIndex(with: &reader, expected: expected)
    }

    private static func openAndReadIndex(
        _ file: FileHandle,
        session: LabyrinthFrames.Session,
        expected: Data
    ) throws -> OpenedArchive {
        var reader = try LabyrinthFrames.Reader(file: file, session: session)
        return try readIndex(with: &reader, expected: expected)
    }

    private static func readIndex(
        with reader: inout LabyrinthFrames.Reader,
        expected: Data?
    ) throws -> OpenedArchive {
        let header = try reader.read(.descriptor)
        guard let info = try? JSONDecoder().decode(Descriptor.self, from: header),
              (1...DriveFormat.maximumIndexBytes).contains(info.indexLength) else { throw DriveError.invalidArchive }
        let index = try reader.readChunks(.index, count: info.indexLength)
        // Bind confirmation to this backup and its authenticated content list.
        let identity = reader.header + Data(DriveFormat.digest(header + index).utf8)
        if let expected, identity != expected { throw DriveError.fileChanged }
        return OpenedArchive(reader: reader, kind: info.kind, index: index, identity: identity)
    }

    private static func pwriteAll(_ data: Data, to fd: Int32, at offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, off_t(offset) + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DriveError.cannotWrite
                }
                if n == 0 { throw DriveError.cannotWrite }
                written += n
            }
        }
    }

    private static func writePrivateStagedBlock(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }
        try pwriteAll(data, to: fd, at: 0)
    }

    /// Bounded open-file-descriptor pool for single-pass scatter writes into staged files.
    private final class StagedFilePool {
        private var paths: [String] = []
        private var remaining: [Int] = []
        private var openFDs: [Int: Int32] = [:]
        private var openOrder: [Int] = []
        private let maxOpen: Int

        init(maxOpen: Int = 32) {
            self.maxOpen = max(1, maxOpen)
        }

        deinit {
            closeAll()
        }

        func createFile(at url: URL, blockCount: Int) throws -> Int {
            let index = paths.count
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DriveError.cannotWrite }
            paths.append(url.path)
            remaining.append(blockCount)
            if blockCount == 0 {
                close(fd)
            } else if openFDs.count < maxOpen {
                openFDs[index] = fd
                openOrder.append(index)
            } else {
                close(fd)
            }
            return index
        }

        func writeBlock(_ data: Data, fileIndex: Int, offset: Int64) throws {
            let fd: Int32
            if let existing = openFDs[fileIndex] {
                fd = existing
            } else {
                while openFDs.count >= maxOpen, !openOrder.isEmpty {
                    let evicted = openOrder.removeFirst()
                    if let evictedFD = openFDs.removeValue(forKey: evicted) {
                        close(evictedFD)
                    }
                }
                let reopened = open(paths[fileIndex], O_WRONLY | O_NOFOLLOW)
                guard reopened >= 0 else { throw DriveError.cannotWrite }
                openFDs[fileIndex] = reopened
                openOrder.append(fileIndex)
                fd = reopened
            }
            try pwriteAll(data, to: fd, at: offset)
            if remaining[fileIndex] > 0 {
                remaining[fileIndex] -= 1
                if remaining[fileIndex] == 0, let doneFD = openFDs.removeValue(forKey: fileIndex) {
                    close(doneFD)
                }
            }
        }

        func closeAll() {
            for fd in openFDs.values {
                close(fd)
            }
            openFDs.removeAll()
            openOrder.removeAll()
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

    private struct StagedBlockReader: DriveReadable {
        let directory: URL

        func get(_ block: DriveBlock) async throws -> Data {
            guard DriveFormat.isDigest(block.key) else { throw DriveError.invalidBlock }
            return try DiskDriveStorage.readBounded(
                directory.appendingPathComponent(block.key),
                maximum: DriveFormat.blockSize
            )
        }
    }

    static func export(_ source: Source, code: String, to directory: URL, name: Name = Name(),
                       phase: PhaseHandler = { _ in },
                       progress: DriveProgress = { _, _ in }) async throws -> URL {
        try await exportVerified(source, code: code, to: directory, name: name, phase: phase, progress: progress).url
    }

    static func exportVerified(_ source: Source, code: String, to directory: URL, name: Name = Name(),
                               phase: PhaseHandler = { _ in },
                               progress: DriveProgress = { _, _ in }) async throws -> (url: URL, summary: Summary) {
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
        let summary = try await inspect(stage, code: code, service: service, progress: progress)
        try Task.checkCancellation()
        try manager.moveItem(at: stage, to: destination)
        return (url: destination, summary: summary)
    }

    static func inspect(_ url: URL, code: String, service: BackupService = BackupService(),
                        progress: DriveProgress = { _, _ in }) async throws -> Summary {
        try await inspectWithSession(url, code: code, service: service, progress: progress).summary
    }

    static func inspectWithSession(_ url: URL, code: String, service: BackupService = BackupService(),
                                   progress: DriveProgress = { _, _ in }) async throws -> Inspection {
        let result = try await read(url, code: code, service: service, progress: progress)
        let summary = result.contents.summary(identity: result.identity)
        let previewSession: PreviewSession?
        if summary.kind == .drive {
            previewSession = PreviewSession(
                summary: summary,
                session: result.session,
                blockLocations: result.blockLocations
            )
        } else {
            previewSession = nil
        }
        return Inspection(summary: summary, previewSession: previewSession)
    }

    /// Restores a verified `.atdlock` archive into any `DriveStorage` target (Local Drive,
    /// personal My Drive, or Team Shared Drive) or restores a repository snapshot into `repositories`.
    static func restore(_ url: URL, code: String, to target: any DriveStorage,
                        repositories: URL, service: BackupService = BackupService(), verified: Summary? = nil,
                        selection: Set<UUID>? = nil, phase: PhaseHandler = { _ in },
                        progress: @escaping DriveProgress = { _, _ in }) async throws -> Result {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        await phase(.verifying)
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var opened = try openAndReadIndex(file, code: code, expected: verified?.identity)
        switch opened.kind {
        case .drive:
            let recovered = try DriveCatalog.decode(opened.index)
            let current = try await target.load()
            var draft = current
            let subset = try selection.map { try recovered.recoverySelection($0) } ?? recovered
            let added = try draft.append(subset, into: nil)
            let keys = Set(try subset.blocks().keys)
            _ = try draft.encoded()

            // Stage verified blocks in a private 0o700 directory during the single streaming pass;
            // no plaintext reaches local or cloud storage until every frame and the terminator authenticate.
            let stage = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: stage) }
            let blocks = try recovered.blocks().values.sorted { $0.key < $1.key }
            let total = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
            var done: Int64 = 0
            progress(0, total)
            for block in blocks {
                let key = block.key
                let data = try opened.reader.read(.content, expected: block.size)
                guard DriveFormat.digest(data) == key else { throw DriveError.invalidBlock }
                if keys.contains(key) {
                    try writePrivateStagedBlock(data, to: stage.appendingPathComponent(key))
                }
                done += Int64(data.count)
                progress(done, total)
            }
            try opened.reader.finish()
            try Task.checkCancellation()

            await phase(.restoring)
            let stagedReader = StagedBlockReader(directory: stage)
            let restored = try await target.save(draft, replacing: current, from: stagedReader, progress: progress)
            return .drive(DriveChange(restored, added))
        case .repository:
            guard selection == nil,
                  let manifest = try? BackupCoding.makeDecoder().decode(BackupManifest.self, from: opened.index),
                  manifest.carByteCount > 0, manifest.carByteCount <= BackupService.defaultMaximumPublicCARBytes else {
                throw DriveError.invalidArchive
            }
            progress(0, manifest.carByteCount)
            let payload = try opened.reader.readChunks(.content, count: Int(manifest.carByteCount))
            try opened.reader.finish()
            let snapshot = try verifyRepository(manifest, payload: payload, service: service)
            progress(manifest.carByteCount, manifest.carByteCount)
            try Task.checkCancellation()
            await phase(.restoring)
            let package = try service.writePackageAtomically(
                carData: payload, snapshot: snapshot, accessClassification: manifest.accessClassification,
                did: manifest.did, handle: manifest.handle, pdsURL: manifest.pdsURL, spaceURI: manifest.spaceURI,
                sanitizedBaseName: "Recovered", rootDirectory: repositories
            )
            return .repository(package)
        }
    }

    /// A Finder extraction reads only current, non-trashed versions in a single sequential
    /// pass. Blocks are staged in a private 0o700 directory and published atomically only
    /// after every frame, content hash, and the end marker authenticate.
    static func extract(_ url: URL, code: String, verified: Summary, selection: Set<UUID>? = nil,
                        to directory: URL,
                        applyQuarantine: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
                        phase: PhaseHandler = { _ in },
                        progress: DriveProgress = { _, _ in }) async throws -> URL {
        guard verified.kind == .drive else { throw DriveError.invalidArchive }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let dirScoped = directory.startAccessingSecurityScopedResource()
        defer { if dirScoped { directory.stopAccessingSecurityScopedResource() } }

        await phase(.verifying)
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var opened = try openAndReadIndex(file, code: code, expected: verified.identity)
        guard opened.kind == .drive else { throw DriveError.invalidArchive }
        let catalog = try DriveCatalog.decode(opened.index)
        if let selection {
            for id in selection {
                guard let item = catalog.items[id], !catalog.isTrashed(item) else { throw DriveError.missing }
            }
        }
        let selected = try selection.map { try catalog.recoverySelection($0) } ?? catalog
        let roots = Set(selected.items.values.filter { $0.parent == nil && $0.trashedAt == nil }.map(\.id))
        let current = try selected.projection(of: roots)
        try current.validate()
        guard !current.items.isEmpty else { throw DriveError.noSelection }
        let budget = try current.validateExpansion(
            maximumExpandedBytes: DriveFormat.maximumExpandedBytes,
            expansionBaselineBytes: DriveFormat.expansionBaselineBytes,
            maximumExpansionFactor: DriveFormat.maximumExpansionFactor
        )
        let (requiredSpace, spaceOverflow) = budget.expandedBytes.addingReportingOverflow(DriveFormat.exportFreeSpaceHeadroomBytes)
        guard !spaceOverflow else { throw DriveError.expansionLimitExceeded }
        let available = try DriveFiles.availableVolumeCapacity(at: directory)
        guard available >= requiredSpace else {
            throw DriveError.insufficientDiskSpace(required: requiredSpace, available: available)
        }

        let manager = FileManager.default
        let stage = directory.appendingPathComponent(".ATProtoDrive-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }

        var paths: [UUID: URL] = [:]
        var targets: [String: [(fileIndex: Int, offset: Int64)]] = [:]
        let pool = StagedFilePool()
        defer { pool.closeAll() }
        let ordered = current.items.values.map { ($0, current.ancestors(of: $0).count) }.sorted { $0.1 < $1.1 }
        for (item, _) in ordered {
            try Task.checkCancellation()
            guard !current.isTrashed(item) else { throw DriveError.invalidData }
            let itemURL = (item.parent.flatMap { paths[$0] } ?? stage).appendingPathComponent(item.name, isDirectory: item.isFolder)
            paths[item.id] = itemURL
            if item.isFolder {
                try manager.createDirectory(at: itemURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } else if let version = item.current {
                try version.validate()
                let blockKeys = version.blocks ?? []
                try version.validate(list: blockKeys)
                let fileIndex = try pool.createFile(at: itemURL, blockCount: blockKeys.count)
                for (blockIndex, key) in blockKeys.enumerated() {
                    let offset = Int64(blockIndex) * Int64(DriveFormat.blockSize)
                    targets[key, default: []].append((fileIndex: fileIndex, offset: offset))
                }
            }
        }

        let allBlocks = try catalog.blocks().values.sorted { $0.key < $1.key }
        let total = allBlocks.reduce(Int64(0)) { $0 + Int64($1.size) }
        var done: Int64 = 0
        var writtenBytes: Int64 = 0
        progress(0, total)
        for block in allBlocks {
            let data = try opened.reader.read(.content, expected: block.size)
            guard DriveFormat.digest(data) == block.key else { throw DriveError.invalidBlock }
            if let fileTargets = targets[block.key] {
                for target in fileTargets {
                    let (nextWritten, overflow) = writtenBytes.addingReportingOverflow(Int64(data.count))
                    guard !overflow, nextWritten <= budget.expandedBytes, nextWritten <= DriveFormat.maximumExpandedBytes else {
                        throw DriveError.expansionLimitExceeded
                    }
                    try pool.writeBlock(data, fileIndex: target.fileIndex, offset: target.offset)
                    writtenBytes = nextWritten
                }
            }
            done += Int64(data.count)
            progress(done, total)
        }
        try opened.reader.finish()
        pool.closeAll()
        try Task.checkCancellation()

        await phase(.extracting)
        // Set folder dates last so adding a child does not reset them.
        for (item, _) in ordered.reversed() {
            try Task.checkCancellation()
            guard let outputURL = paths[item.id] else { throw DriveError.invalidLocation }
            try manager.setAttributes([.modificationDate: item.current?.date ?? item.modified], ofItemAtPath: outputURL.path)
            // Bundles such as .app are folders, so tag those as well as files.
            try DriveQuarantine.applyIfRequired(for: .archive, to: outputURL, applier: applyQuarantine)
        }
        let rootItems = current.items.values.filter { $0.parent == nil }
        let name = rootItems.count == 1 ? rootItems[0].name : "Drive files"
        let existing = Set(try manager.contentsOfDirectory(atPath: directory.path).map(DriveFormat.nameKey))
        let output = directory.appendingPathComponent(try DriveCatalog.uniqueName(name, excluding: existing))
        let ready = rootItems.count == 1 ? paths[rootItems[0].id] ?? stage : stage
        try manager.moveItem(at: ready, to: output)
        return output
    }

    /// Decrypts a single verified archive file's current version into a private `0o700`
    /// scratch directory for Quick Look preview. When `previewSession` is provided, seeks
    /// directly to the target file's `.content` frames without re-deriving keys or reading
    /// unrelated blocks. Enforces the passive-format allowlist and fail-closed
    /// `com.apple.quarantine` tagging on both paths. The caller owns cleanup of `directory`.
    static func extractPreviewFile(_ url: URL, code: String, verified: Summary, itemID: UUID,
                                   previewSession: PreviewSession? = nil,
                                   applyQuarantine: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
                                   progress: DriveProgress = { _, _ in }) async throws -> (directory: URL, file: URL) {
        guard verified.kind == .drive else { throw DriveError.invalidArchive }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var opened: OpenedArchive
        if let previewSession {
            guard previewSession.summary.identity == verified.identity else {
                throw DriveError.fileChanged
            }
            opened = try openAndReadIndex(file, session: previewSession.session, expected: verified.identity)
        } else {
            opened = try openAndReadIndex(file, code: code, expected: verified.identity)
        }
        guard opened.kind == .drive else { throw DriveError.invalidArchive }
        let catalog = try DriveCatalog.decode(opened.index)
        guard let item = catalog.items[itemID], !item.isFolder, let version = item.current else {
            throw DriveError.missing
        }
        guard version.size <= DriveFormat.maximumQuickLookBytes else { throw DriveError.previewTooLarge }
        try DrivePreviewTrustPolicy.validatePreview(
            fileName: item.name,
            contentType: item.contentType,
            origin: .archive
        )
        try version.validate()
        let blockKeys = version.blocks ?? []
        try version.validate(list: blockKeys)
        var offsetsByKey: [String: [Int64]] = [:]
        for (blockIndex, key) in blockKeys.enumerated() {
            offsetsByKey[key, default: []].append(Int64(blockIndex) * Int64(DriveFormat.blockSize))
        }

        let directory = try scratchDirectory()
        do {
            let outputURL = directory.appendingPathComponent(item.name)
            let fd = open(outputURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw DriveError.cannotWrite }
            var fdOpen = true
            defer { if fdOpen { close(fd) } }

            if let previewSession {
                var targetBlocks: [(key: String, location: BlockFrameLocation)] = []
                targetBlocks.reserveCapacity(offsetsByKey.count)
                for key in offsetsByKey.keys {
                    guard let location = previewSession.blockLocations[key] else {
                        throw DriveError.invalidArchive
                    }
                    targetBlocks.append((key: key, location: location))
                }
                targetBlocks.sort { $0.location.offset < $1.location.offset }

                let total = targetBlocks.reduce(Int64(0)) { $0 + Int64($1.location.size) }
                var done: Int64 = 0
                progress(0, total)
                for target in targetBlocks {
                    try Task.checkCancellation()
                    let data = try opened.reader.readFrame(
                        atOffset: target.location.offset,
                        index: target.location.frameIndex,
                        kind: .content,
                        expected: target.location.size
                    )
                    guard DriveFormat.digest(data) == target.key else { throw DriveError.invalidBlock }
                    if let offsets = offsetsByKey[target.key] {
                        for offset in offsets {
                            try pwriteAll(data, to: fd, at: offset)
                        }
                    }
                    done += Int64(data.count)
                    progress(done, total)
                }
            } else {
                let allBlocks = try catalog.blocks().values.sorted { $0.key < $1.key }
                let total = allBlocks.reduce(Int64(0)) { $0 + Int64($1.size) }
                var done: Int64 = 0
                progress(0, total)
                for block in allBlocks {
                    try Task.checkCancellation()
                    let data = try opened.reader.read(.content, expected: block.size)
                    guard DriveFormat.digest(data) == block.key else { throw DriveError.invalidBlock }
                    if let offsets = offsetsByKey[block.key] {
                        for offset in offsets {
                            try pwriteAll(data, to: fd, at: offset)
                        }
                    }
                    done += Int64(data.count)
                    progress(done, total)
                }
                try opened.reader.finish()
            }

            close(fd)
            fdOpen = false
            try? FileManager.default.setAttributes([.modificationDate: version.date], ofItemAtPath: outputURL.path)
            try DrivePreviewTrustPolicy.validatePreview(
                fileName: item.name,
                contentType: item.contentType,
                origin: .archive,
                fileURL: outputURL
            )
            try DriveQuarantine.applyIfRequired(for: .archive, to: outputURL, applier: applyQuarantine)
            return (directory: directory, file: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private struct ReadResult {
        let contents: Contents
        let identity: Data
        let session: LabyrinthFrames.Session
        let blockLocations: [String: BlockFrameLocation]
    }

    private static func read(_ url: URL, code: String, service: BackupService,
                             expected: Data? = nil,
                             progress: DriveProgress = { _, _ in }) async throws -> ReadResult {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try DiskDriveStorage.openRegularFile(url)
        defer { try? file.close() }
        var opened = try openAndReadIndex(file, code: code, expected: expected)
        switch opened.kind {
        case .drive:
            let catalog = try DriveCatalog.decode(opened.index)
            let blocks = try catalog.blocks().values.sorted { $0.key < $1.key }
            let total = blocks.reduce(Int64(0)) { $0 + Int64($1.size) }
            var done: Int64 = 0
            var blockLocations: [String: BlockFrameLocation] = [:]
            blockLocations.reserveCapacity(blocks.count)
            progress(0, total)
            for block in blocks {
                let key = block.key
                let frameOffset = opened.reader.offset
                let frameIndex = opened.reader.index
                let data = try opened.reader.read(.content, expected: block.size)
                guard DriveFormat.digest(data) == key else { throw DriveError.invalidBlock }
                blockLocations[key] = BlockFrameLocation(
                    offset: frameOffset,
                    frameIndex: frameIndex,
                    size: block.size
                )
                done += Int64(data.count)
                progress(done, total)
            }
            try opened.reader.finish()
            return ReadResult(
                contents: .drive(catalog),
                identity: opened.identity,
                session: opened.reader.session,
                blockLocations: blockLocations
            )
        case .repository:
            guard let manifest = try? BackupCoding.makeDecoder().decode(BackupManifest.self, from: opened.index),
                  manifest.carByteCount > 0, manifest.carByteCount <= BackupService.defaultMaximumPublicCARBytes else {
                throw DriveError.invalidArchive
            }
            progress(0, manifest.carByteCount)
            let bytes = try opened.reader.readChunks(.content, count: Int(manifest.carByteCount))
            try opened.reader.finish()
            let snapshot = try verifyRepository(manifest, payload: bytes, service: service)
            progress(manifest.carByteCount, manifest.carByteCount)
            return ReadResult(
                contents: .repository(manifest, bytes, snapshot),
                identity: opened.identity,
                session: opened.reader.session,
                blockLocations: [:]
            )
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
