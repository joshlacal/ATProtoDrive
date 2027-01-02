import Darwin
import Foundation

/// Read-only block sources also include Finder selections. Their paths stay in
/// memory while a backup is made and never become part of a file catalog.
public protocol DriveReadable: Sendable {
    func blocks(of version: DriveVersion) async throws -> [String]
    func get(_ block: DriveBlock) async throws -> Data
}

public typealias DriveProgress = @Sendable (_ completed: Int64, _ total: Int64?) -> Void

/// New contents are stored before the catalog that refers to them. A conditional
/// catalog write is the only operation that makes new files visible to readers.
public protocol DriveStorage: DriveReadable {
    /// The Space address of a v3 drive, otherwise nil.
    var v3Space: String? { get }
    func load() async throws -> DriveCatalog
    /// Stores the contents of versions that `before` lacks, reading them from `source`, then the catalog.
    /// Returns exactly what the next `load()` returns.
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog
}

extension DriveStorage {
    public var v3Space: String? { nil }

    public func save(_ draft: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable = DriveNoContents(),
                     progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveCatalog {
        try Task.checkCancellation()
        return try await commit(draft.atRevision(before.revision).nextRevision(), replacing: before, from: source, progress: progress)
    }
}

extension DriveReadable {
    public func blocks(of version: DriveVersion) async throws -> [String] {
        guard let blocks = version.blocks else { throw DriveError.invalidBlock }
        return blocks
    }

    public func verified(_ block: DriveBlock) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(block.key), (1...DriveFormat.blockSize).contains(block.size) else { throw DriveError.invalidBlock }
        let bytes = try await get(block)
        guard bytes.count == block.size, DriveFormat.digest(bytes) == block.key else { throw DriveError.invalidBlock }
        return bytes
    }

    /// The parts of one version in order. The list is checked against the version's size.
    public func parts(of version: DriveVersion) async throws -> [DriveBlock] {
        try version.validate()
        let list = try await blocks(of: version)
        try version.validate(list: list)
        return list.enumerated().map { version.block($1, at: $0) }
    }

    /// Every list filled in, for formats that store them.
    public func listed(_ catalog: DriveCatalog) async throws -> DriveCatalog {
        var lists: [UUID: [String]] = [:]
        for item in catalog.items.values {
            for version in item.versions where version.blocks == nil && lists[version.id] == nil {
                lists[version.id] = try await parts(of: version).map(\.key)
            }
        }
        return catalog.mapVersions {
            DriveVersion(id: $0.id, date: $0.date, size: $0.size, blocks: $0.blocks ?? lists[$0.id])
        }
    }
}

/// For changes that add no contents, such as a rename.
public struct DriveNoContents: DriveReadable {
    public init() {}
    public func get(_ block: DriveBlock) async throws -> Data { throw DriveError.invalidBlock }
}

/// A small file that is already in memory.
public struct DriveMemoryBlocks: DriveReadable {
    public let keys: [String]
    private let bytes: [String: Data]

    public init(_ data: Data) {
        var keys: [String] = [], bytes: [String: Data] = [:]
        for offset in stride(from: 0, to: data.count, by: DriveFormat.blockSize) {
            let part = data.subdata(in: offset..<min(offset + DriveFormat.blockSize, data.count))
            let key = DriveFormat.digest(part)
            keys.append(key)
            bytes[key] = part
        }
        self.keys = keys
        self.bytes = bytes
    }

    public func get(_ block: DriveBlock) async throws -> Data {
        guard let data = bytes[block.key] else { throw DriveError.invalidBlock }
        return data
    }
}

/// Storage that keeps hash-addressed blocks: the local library, offline copies and format 1 and 2 drives.
public protocol DriveBlockStorage: DriveStorage {
    func put(_ data: Data, key: String) async throws
    func get(_ key: String) async throws -> Data
    /// False only when this storage can cheaply tell that a block it should have is missing or damaged.
    func holds(_ key: String) async -> Bool
}

extension DriveBlockStorage {
    public func get(_ block: DriveBlock) async throws -> Data { try await get(block.key) }

    public func store(_ bytes: Data) async throws -> String {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= DriveFormat.blockSize else { throw DriveError.invalidBlock }
        let key = DriveFormat.digest(bytes)
        try await put(bytes, key: key)
        return key
    }

    /// Stores the blocks that `catalog` needs and `before` doesn't list.
    public func storeContents(of catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                              progress: DriveProgress) async throws {
        _ = try catalog.encoded()
        let existing = try before.blocks()
        let known = Set(before.items.values.flatMap { $0.versions.map(\.id) })
        // One version after another, so a source that seals versions separately opens each once.
        let blocks = try catalog.blocks().values.sorted {
            $0.version.id == $1.version.id ? $0.index < $1.index : $0.version.id.uuidString < $1.version.id.uuidString
        }
        let new = blocks.filter { existing[$0.key] == nil }
        let total = new.reduce(Int64(0)) { $0 + Int64($1.size) }
        var done: Int64 = 0
        if total > 0 { progress(0, total) }
        try await DriveBlockRunner.run(
            new,
            operation: { block in
                let bytes = try await source.verified(block)
                try Task.checkCancellation()
                try await self.put(bytes, key: block.key)
                return Int64(block.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
        // Adding a file again repairs its stored contents, if the source still has them.
        for version in catalog.items.values.flatMap(\.versions) where !known.contains(version.id) {
            for (i, key) in (version.blocks ?? []).enumerated() where existing[key] != nil {
                guard await !holds(key), let bytes = try? await source.verified(version.block(key, at: i)) else { continue }
                try await put(bytes, key: key)
            }
        }
        try Task.checkCancellation()
    }
}

/// Shared helper for creating backup-excluded private directories (`0o700`) and
/// atomically writing backup-excluded private files (`0o600`).
public enum PrivateFileStorage {
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    public enum ReadError: LocalizedError, Equatable, Sendable {
        case unsupportedFile
        case tooLarge(maximumBytes: Int)

        public var errorDescription: String? {
            switch self {
            case .unsupportedFile:
                return "Target must be a regular local file."
            case .tooLarge(let maximumBytes):
                return "File exceeds the maximum allowed size of \(maximumBytes) bytes."
            }
        }
    }

    private static func normalizedPath(_ url: URL) -> String {
        let path = url.path
        if path.count > 1, path.hasSuffix("/") {
            return String(path.dropLast())
        }
        return path
    }

    /// Marks an existing file or directory as excluded from Time Machine and cloud backups.
    public static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    /// Creates (if needed) and hardens a private directory with `0o700` POSIX permissions
    /// and `isExcludedFromBackup = true`. Refuses to follow a symlink at `directory`.
    public static func createPrivateDirectory(
        at directory: URL,
        withIntermediateDirectories: Bool = true
    ) throws {
        guard directory.isFileURL else { throw ReadError.unsupportedFile }
        let dirPath = normalizedPath(directory)
        var existingInfo = stat()
        if lstat(dirPath, &existingInfo) == 0, (existingInfo.st_mode & S_IFMT) == S_IFLNK {
            throw ReadError.unsupportedFile
        }
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: withIntermediateDirectories,
            attributes: [.posixPermissions: directoryPermissions]
        )
        try fm.setAttributes([.posixPermissions: directoryPermissions], ofItemAtPath: dirPath)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dirPath)
        #endif
        try excludeFromBackup(directory)
    }

    /// Opens an existing local regular file using `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`
    /// and verifies `S_IFREG` via `fstat`. Returns `nil` when the path does not exist (`ENOENT`).
    public static func openRegularFileIfPresent(_ url: URL) throws -> FileHandle? {
        guard url.isFileURL else { throw ReadError.unsupportedFile }
        let path = normalizedPath(url)
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 {
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                throw ReadError.unsupportedFile
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw ReadError.unsupportedFile
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Opens an existing local regular file using `O_RDONLY | O_NOFOLLOW | O_NONBLOCK`
    /// and verifies `S_IFREG` via `fstat`.
    public static func openRegularFile(_ url: URL) throws -> FileHandle {
        guard let handle = try openRegularFileIfPresent(url) else {
            throw POSIXError(.ENOENT)
        }
        return handle
    }

    /// Reads an existing local regular file up to `maximumBytes` bytes without following
    /// symbolic links or blocking on FIFOs. Returns `nil` when the path does not exist (`ENOENT`).
    public static func readBoundedIfPresent(_ url: URL, maximumBytes: Int) throws -> Data? {
        guard maximumBytes >= 0 else {
            throw ReadError.tooLarge(maximumBytes: 0)
        }
        guard let handle = try openRegularFileIfPresent(url) else {
            return nil
        }
        defer { try? handle.close() }
        return try readBounded(from: handle, maximumBytes: maximumBytes)
    }

    /// Reads a local regular file up to `maximumBytes` bytes without following symbolic links
    /// or blocking on FIFOs.
    public static func readBounded(_ url: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes >= 0 else {
            throw ReadError.tooLarge(maximumBytes: 0)
        }
        let handle = try openRegularFile(url)
        defer { try? handle.close() }
        return try readBounded(from: handle, maximumBytes: maximumBytes)
    }

    private static func readBounded(from handle: FileHandle, maximumBytes: Int) throws -> Data {
        var info = stat()
        if fstat(handle.fileDescriptor, &info) == 0, info.st_size > Int64(maximumBytes) {
            throw ReadError.tooLarge(maximumBytes: maximumBytes)
        }
        let readLimit = maximumBytes < Int.max ? maximumBytes + 1 : Int.max
        let data = try handle.read(upToCount: readLimit) ?? Data()
        guard data.count <= maximumBytes else {
            throw ReadError.tooLarge(maximumBytes: maximumBytes)
        }
        return data
    }

    /// Verifies that an existing file and its immediate parent directory are real non-symlink
    /// entries (`S_IFDIR` and `S_IFREG` respectively) and idempotently tightens their POSIX
    /// permissions (`0o700`/`0o600`) and backup-exclusion flags in place.
    ///
    /// Aborts without modifying link targets if either the parent directory or target file is
    /// a symlink or does not have the expected file type.
    public static func hardenExistingPrivateFile(_ url: URL) throws {
        guard url.isFileURL else { throw ReadError.unsupportedFile }
        let directory = url.deletingLastPathComponent()
        let dirPath = normalizedPath(directory)
        let filePath = normalizedPath(url)

        let dirFD = open(dirPath, O_RDONLY | O_NOFOLLOW | O_DIRECTORY)
        guard dirFD >= 0 else {
            let err = errno
            if err == ELOOP || err == ENOTDIR {
                throw ReadError.unsupportedFile
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer { close(dirFD) }

        var dirInfo = stat()
        guard fstat(dirFD, &dirInfo) == 0, (dirInfo.st_mode & S_IFMT) == S_IFDIR else {
            throw ReadError.unsupportedFile
        }

        let fileFD = open(filePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fileFD >= 0 else {
            let err = errno
            if err == ELOOP {
                throw ReadError.unsupportedFile
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
        defer { close(fileFD) }

        var fileInfo = stat()
        guard fstat(fileFD, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) == S_IFREG else {
            throw ReadError.unsupportedFile
        }

        if Int(dirInfo.st_mode & 0o777) != directoryPermissions {
            guard fchmod(dirFD, mode_t(directoryPermissions)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if Int(fileInfo.st_mode & 0o777) != filePermissions {
            guard fchmod(fileFD, mode_t(filePermissions)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        let freshDirectory = URL(fileURLWithPath: dirPath, isDirectory: true)
        if try freshDirectory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            try excludeFromBackup(freshDirectory)
        }
        let freshFile = URL(fileURLWithPath: filePath, isDirectory: false)
        if try freshFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            try excludeFromBackup(freshFile)
        }
    }

    /// Atomically writes `data` to `destination` by staging a `0o600`, backup-excluded
    /// temporary file in the same directory and renaming it into place.
    /// When `maximumBytes` is provided, rejects payloads larger than `maximumBytes`
    /// before creating directories, staging temporary files, or replacing `destination`.
    public static func writePrivateFile(
        _ data: Data,
        to destination: URL,
        hardenDirectory: Bool = true,
        maximumBytes: Int? = nil
    ) throws {
        if let maximumBytes {
            guard maximumBytes >= 0 else {
                throw ReadError.tooLarge(maximumBytes: 0)
            }
            guard data.count <= maximumBytes else {
                throw ReadError.tooLarge(maximumBytes: maximumBytes)
            }
        }
        let folder = destination.deletingLastPathComponent()
        let fm = FileManager.default
        if hardenDirectory {
            try createPrivateDirectory(at: folder, withIntermediateDirectories: true)
        } else {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let stage = folder.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: filePermissions]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        guard fm.createFile(
            atPath: stage.path,
            contents: data,
            attributes: attributes
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try fm.setAttributes([.posixPermissions: filePermissions], ofItemAtPath: stage.path)
            try excludeFromBackup(stage)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
        guard rename(stage.path, destination.path) == 0 else {
            let err = errno
            unlink(stage.path)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    /// Writes a private file at a place the user picked in a save panel.
    ///
    /// The sandbox lets the app write only the picked file, not its neighbours, so
    /// this can't stage a temporary file beside it as `writePrivateFile` does.
    public static func writeUserSelectedPrivateFile(_ data: Data, to destination: URL) throws {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // An existing file keeps its contents until the new bytes are written over them.
        let descriptor = open(destination.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, mode_t(filePermissions))
        guard descriptor >= 0 else { throw failure() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fchmod(descriptor, mode_t(filePermissions)) == 0 else { throw failure() }
        try handle.write(contentsOf: data)
        try handle.truncate(atOffset: UInt64(data.count))
        try handle.synchronize()
        try handle.seek(toOffset: 0)
        guard try handle.readToEnd() ?? Data() == data else { throw CocoaError(.fileWriteUnknown) }
        try handle.close()
        // The file is safely written by now, so a volume that can't store this mark isn't a failure.
        try? excludeFromBackup(destination)
    }
}

/// POSIX file metadata fingerprint used to validate in-memory caches across processes.
/// Device and inode detect atomic file replacement, while size and nanosecond timestamps
/// detect in-place edits and metadata updates.
public struct FileStatFingerprint: Equatable, Sendable {
    public let device: dev_t
    public let inode: ino_t
    public let size: off_t
    public let modifiedSeconds: Int
    public let modifiedNanos: Int
    public let changedSeconds: Int
    public let changedNanos: Int

    public init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }

    public static func capture(at url: URL) -> Self? {
        guard url.isFileURL else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return Self(info)
    }

    static func captureDirectory(at url: URL) -> Self? {
        guard url.isFileURL else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return Self(info)
    }
}

public actor DiskDriveStorage: DriveBlockStorage {
    nonisolated public let root: URL

    public init(root: URL) { self.root = root }

    public static func liveRoot() -> URL {
        DriveSharedContainer.libraryRootURL()
    }

    private var index: URL { root.appendingPathComponent("catalog.json") }
    private var objects: URL { root.appendingPathComponent("Objects", isDirectory: true) }

    public static func makePrivateDirectory(_ directory: URL) throws {
        try PrivateFileStorage.createPrivateDirectory(at: directory)
    }

    public static func openRegularFile(_ url: URL) throws -> FileHandle {
        do {
            return try PrivateFileStorage.openRegularFile(url)
        } catch PrivateFileStorage.ReadError.unsupportedFile {
            throw DriveError.unsupportedFile
        } catch {
            throw CocoaError(.fileReadUnknown)
        }
    }

    public static func readBounded(_ url: URL, maximum: Int) throws -> Data {
        do {
            return try PrivateFileStorage.readBounded(url, maximumBytes: maximum)
        } catch PrivateFileStorage.ReadError.unsupportedFile {
            throw DriveError.unsupportedFile
        } catch PrivateFileStorage.ReadError.tooLarge {
            throw DriveError.tooLarge
        } catch let error as POSIXError where error.code == .ENOENT {
            throw error
        } catch {
            throw CocoaError(.fileReadUnknown)
        }
    }

    public static func readBoundedWithFingerprint(_ url: URL, maximum: Int) throws -> (data: Data, fingerprint: FileStatFingerprint) {
        guard url.isFileURL else { throw DriveError.unsupportedFile }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw DriveError.unsupportedFile
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw DriveError.tooLarge }
        return (data, FileStatFingerprint(info))
    }

    public func load() throws -> DriveCatalog {
        guard FileManager.default.fileExists(atPath: index.path) else { return DriveCatalog() }
        return try DriveCatalog.decode(Self.readBounded(index, maximum: DriveFormat.maximumIndexBytes))
    }

    public func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                       progress: @escaping DriveProgress) async throws -> DriveCatalog {
        guard try load().revision == before.revision else { throw DriveError.conflict }
        try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
        try commit(catalog, replacing: before.revision)
        return catalog
    }

    public func commit(_ catalog: DriveCatalog, replacing revision: Int) throws {
        let bytes = try catalog.encoded()
        try Self.makePrivateDirectory(root)
        let fd = open(root.appendingPathComponent(".catalog.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw DriveError.cannotWrite }
        defer { flock(fd, LOCK_UN) }
        try writeLocked(bytes: bytes, catalog: catalog, replacing: revision)
    }

    public func commit(_ catalog: DriveCatalog, replacing revision: Int, waitForLock: Duration?) async throws {
        guard let waitForLock else {
            try commit(catalog, replacing: revision)
            return
        }
        let bytes = try catalog.encoded()
        try Self.makePrivateDirectory(root)
        let fd = open(root.appendingPathComponent(".catalog.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }
        let deadline = ContinuousClock.now.advanced(by: waitForLock)
        var delay: Duration = .milliseconds(25)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DriveError.conflict }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .milliseconds(150))
        }
        defer { flock(fd, LOCK_UN) }
        try writeLocked(bytes: bytes, catalog: catalog, replacing: revision)
    }

    private func writeLocked(bytes: Data, catalog: DriveCatalog, replacing revision: Int) throws {
        guard try load().revision == revision, catalog.revision == revision + 1 else { throw DriveError.conflict }
        try Task.checkCancellation()
        try PrivateFileStorage.writePrivateFile(bytes, to: index, hardenDirectory: false)
    }

    public func put(_ data: Data, key: String) throws {
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        let url = objects.appendingPathComponent(key)
        if let existing = try? Self.readBounded(url, maximum: DriveFormat.blockSize), existing == data, renew(url) { return }
        try PrivateFileStorage.writePrivateFile(data, to: url)
    }

    public func get(_ key: String) throws -> Data {
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        let bytes = try Self.readBounded(objects.appendingPathComponent(key), maximum: DriveFormat.blockSize)
        guard DriveFormat.digest(bytes) == key else { throw DriveError.invalidBlock }
        return bytes
    }

    public func holds(_ key: String) -> Bool { (try? get(key)) != nil }

    /// As if the block had just been stored, so `removeBlocks` leaves it for whoever is about to use it.
    public func claim(_ key: String) -> Bool { holds(key) && renew(objects.appendingPathComponent(key)) }

    private func renew(_ url: URL) -> Bool {
        (try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)) != nil
    }

    private static let removingPrefix = ".removing-"

    private func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func removeBlockIfOlder(named name: String, storedBefore date: Date) throws -> Int64 {
        let url = objects.appendingPathComponent(name)
        guard let age = modified(url), age < date else { return 0 }
        // Another process may store the same block right now. Once it is set aside, that process either has made
        // it new, which shows here, or finds nothing and writes it again.
        let aside = objects.appendingPathComponent(Self.removingPrefix + name)
        guard rename(url.path, aside.path) == 0 else { return 0 }
        if let age = modified(aside), age >= date {
            if renamex_np(aside.path, url.path, UInt32(RENAME_EXCL)) != 0 { try? FileManager.default.removeItem(at: aside) }
            return 0
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: aside.path))?[.size] as? Int64 ?? 0
        try FileManager.default.removeItem(at: aside)
        return size
    }

    /// Removes blocks last stored before `date`. Returns how many bytes that freed.
    public func removeBlocks(except needed: Set<String>, storedBefore date: Date) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: objects.path) else { return 0 }
        var freed: Int64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: objects.path) {
            try Task.checkCancellation()
            let url = objects.appendingPathComponent(name)
            if name.hasPrefix(Self.removingPrefix) {
                // Left by an interruption.
                if let age = modified(url), age < date { try? FileManager.default.removeItem(at: url) }
                continue
            }
            guard DriveFormat.isDigest(name), !needed.contains(name) else { continue }
            freed += try removeBlockIfOlder(named: name, storedBefore: date)
        }
        return freed
    }

    /// Removes only blocks in `candidates` (excluding `needed`) last stored before `date`.
    /// Leaves unrelated or recently staged blocks untouched. Returns how many bytes that freed.
    public func removeBlocks(_ candidates: Set<String>, except needed: Set<String>, storedBefore date: Date) throws -> Int64 {
        guard !candidates.isEmpty, FileManager.default.fileExists(atPath: objects.path) else { return 0 }
        var freed: Int64 = 0
        for name in candidates where DriveFormat.isDigest(name) && !needed.contains(name) {
            try Task.checkCancellation()
            freed += try removeBlockIfOlder(named: name, storedBefore: date)
        }
        return freed
    }

    public func contains(_ version: DriveVersion) -> Bool {
        guard let blocks = version.blocks else { return false }
        return blocks.allSatisfy { DriveFormat.isDigest($0) && FileManager.default.fileExists(atPath: objects.appendingPathComponent($0).path) }
    }
}

public struct DriveHybridReadable: DriveReadable {
    public let local: any DriveBlockStorage
    public let remote: any DriveStorage

    public init(local: any DriveBlockStorage, remote: any DriveStorage) {
        self.local = local
        self.remote = remote
    }

    public func blocks(of version: DriveVersion) async throws -> [String] {
        if let list = try? await local.blocks(of: version) { return list }
        return try await remote.blocks(of: version)
    }

    public func get(_ block: DriveBlock) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(block.key) else { throw DriveError.invalidBlock }
        if let cached = try? await local.get(block.key) { return cached }
        let fetched = try await remote.get(block)
        guard DriveFormat.digest(fetched) == block.key else { throw DriveError.invalidBlock }
        try? await local.put(fetched, key: block.key)
        return fetched
    }
}

extension DriveCatalog {
    /// Sharing is a snapshot of the selected current content. Never include unrelated
    /// entries, older versions, star preferences, or descendants already in the trash.
    public func projection(of selection: Set<UUID>, currentOnly: Bool = true) throws -> DriveCatalog {
        let top = Set(try roots(of: selection).map(\.id))
        var subset = DriveCatalog()
        var taken = Set<String>()
        for var item in items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard !isTrashed(item) else {
                if top.contains(item.id) { throw DriveError.missing }
                continue
            }
            if top.contains(item.id) {
                item.parent = nil
                item.name = try Self.uniqueName(item.name, excluding: taken)
                taken.insert(DriveFormat.nameKey(item.name))
            } else if !ancestors(of: item).contains(where: { top.contains($0.id) }) {
                continue
            }
            if currentOnly {
                item.starred = false
                if let version = item.current { item.versions = [version] }
            }
            try subset.insert(item)
        }
        try subset.validate()
        return subset
    }

    /// Keep selected subtrees and just enough parents to re-create their original
    /// paths. Recovery preserves versions and Trash, unlike a shared copy.
    public func recoverySelection(_ selection: Set<UUID>) throws -> DriveCatalog {
        let roots = try roots(of: selection)
        let explicit = Set(roots.map(\.id))
        var required = explicit
        for root in roots { required.formUnion(ancestors(of: root).map(\.id)) }
        var result = DriveCatalog()
        for item in items.values {
            guard required.contains(item.id) || ancestors(of: item).contains(where: { explicit.contains($0.id) }) else { continue }
            try result.insert(item)
        }
        try result.validate()
        return result
    }

    /// Merge by assigning new IDs and resolving sibling names, never overwriting an existing item.
    public mutating func append(_ other: DriveCatalog, into parent: UUID?) throws -> Set<UUID> {
        _ = try folder(parent)
        try other.validate()
        var result = self
        let ids = Dictionary(uniqueKeysWithValues: other.items.keys.map { ($0, UUID()) })
        var added = Set<UUID>()
        var taken = Set(items.values.filter { $0.parent == parent && $0.trashedAt == nil }.map { DriveFormat.nameKey($0.name) })
        for original in other.items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard let id = ids[original.id] else { throw DriveError.invalidData }
            var item = DriveItem(id: id, parent: original.parent.flatMap { ids[$0] } ?? parent, name: original.name,
                                 kind: original.kind, date: original.created, versions: original.versions)
            item.starred = original.starred
            item.modified = original.modified
            item.trashedAt = original.trashedAt
            if original.parent == nil {
                if item.trashedAt == nil {
                    item.name = try Self.uniqueName(item.name, excluding: taken)
                    taken.insert(DriveFormat.nameKey(item.name))
                }
                added.insert(id)
            }
            try result.insert(item)
        }
        try result.validate()
        self = result
        return added
    }
}

public struct DriveChange: Sendable {
    public let catalog: DriveCatalog
    public let selection: Set<UUID>

    public init(_ catalog: DriveCatalog, _ selection: Set<UUID> = []) {
        self.catalog = catalog
        self.selection = selection
    }
}

public struct DriveBlockEntry: Sendable {
    public let key: String
    public let size: Int

    public init(key: String, size: Int) {
        self.key = key
        self.size = size
    }
}

public enum DriveBlockRunner {
    public static let defaultMaxConcurrency = 4

    private struct IndexedOutput<Output: Sendable>: Sendable {
        let index: Int
        let value: Output
    }

    /// Runs `operation` over `items` with at most `maxConcurrency` tasks in flight.
    /// `onComplete` runs sequentially on the caller's task as each item finishes,
    /// keeping progress updates monotonic and race-free.
    public static func run<Item: Sendable, Result: Sendable>(
        _ items: [Item],
        maxConcurrency: Int = defaultMaxConcurrency,
        operation: @escaping @Sendable (Item) async throws -> Result,
        onComplete: (Result) throws -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        guard !items.isEmpty else { return }
        let limit = max(1, min(maxConcurrency, items.count))
        try await withThrowingTaskGroup(of: Result.self) { group in
            var nextIndex = 0
            func scheduleNext() throws {
                try Task.checkCancellation()
                guard nextIndex < items.count else { return }
                let item = items[nextIndex]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    return try await operation(item)
                }
            }

            do {
                for _ in 0..<limit {
                    try scheduleNext()
                }
                while let result = try await group.next() {
                    try Task.checkCancellation()
                    try onComplete(result)
                    try scheduleNext()
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// Runs `operation` over `items` with at most `maxConcurrency` tasks in flight and
    /// at most `maxConcurrency` buffered results in memory at any time.
    /// `consume` runs sequentially in exact index order `0..<items.count`.
    public static func forEachOrdered<Item: Sendable, Output: Sendable>(
        _ items: [Item],
        maxConcurrency: Int = defaultMaxConcurrency,
        operation: @escaping @Sendable (Int, Item) async throws -> Output,
        consume: (Int, Output) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard !items.isEmpty else { return }
        let limit = max(1, min(maxConcurrency, items.count))
        try await withThrowingTaskGroup(of: IndexedOutput<Output>.self) { group in
            var nextToSchedule = 0
            var nextToConsume = 0
            var inFlight = 0
            var pending: [Int: Output] = [:]

            func fillWindow() throws {
                while nextToSchedule < items.count && (inFlight + pending.count) < limit {
                    try Task.checkCancellation()
                    let index = nextToSchedule
                    let item = items[index]
                    nextToSchedule += 1
                    inFlight += 1
                    group.addTask {
                        try Task.checkCancellation()
                        return IndexedOutput(index: index, value: try await operation(index, item))
                    }
                }
            }

            do {
                try fillWindow()
                while let completed = try await group.next() {
                    inFlight -= 1
                    try Task.checkCancellation()
                    if completed.index == nextToConsume {
                        try consume(completed.index, completed.value)
                        nextToConsume += 1
                        while let buffered = pending.removeValue(forKey: nextToConsume) {
                            try Task.checkCancellation()
                            try consume(nextToConsume, buffered)
                            nextToConsume += 1
                        }
                    } else {
                        pending[completed.index] = completed.value
                    }
                    try fillWindow()
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    /// Pulls items lazily from `nextItem` and runs `operation` with at most `maxConcurrency`
    /// tasks in flight, keeping peak in-memory buffering bounded by `maxConcurrency`.
    /// `nextItem` and `onComplete` run sequentially on the caller's task.
    public static func runStreaming<Item: Sendable, Result: Sendable>(
        maxConcurrency: Int = defaultMaxConcurrency,
        nextItem: () throws -> Item?,
        operation: @escaping @Sendable (Item) async throws -> Result,
        onComplete: (Result) throws -> Void = { _ in }
    ) async throws {
        try Task.checkCancellation()
        let limit = max(1, maxConcurrency)
        try await withThrowingTaskGroup(of: Result.self) { group in
            var inFlight = 0
            var exhausted = false

            func fillWindow() throws {
                while !exhausted && inFlight < limit {
                    try Task.checkCancellation()
                    guard let item = try nextItem() else {
                        exhausted = true
                        return
                    }
                    inFlight += 1
                    group.addTask {
                        try Task.checkCancellation()
                        return try await operation(item)
                    }
                }
            }

            do {
                try fillWindow()
                while let result = try await group.next() {
                    inFlight -= 1
                    try Task.checkCancellation()
                    try onComplete(result)
                    try fillWindow()
                }
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }
}

public enum DriveCopy {
    public static func transfer(_ subset: DriveCatalog, from source: any DriveReadable,
                                to target: any DriveStorage, catalog: DriveCatalog, parent: UUID?,
                                maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                                progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveChange {
        var result = catalog
        // The target may store lists that the source keeps to itself.
        _ = maxConcurrency
        let selection = try await result.append(source.listed(subset), into: parent)
        let saved = try await target.save(result, replacing: catalog, from: source, progress: progress)
        return DriveChange(saved, selection)
    }
}
