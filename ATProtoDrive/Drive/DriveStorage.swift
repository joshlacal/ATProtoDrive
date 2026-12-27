import Darwin
import Foundation

/// Read-only block sources also include Finder selections. Their paths stay in
/// memory while a backup is made and never become part of a file catalog.
protocol DriveReadable: Sendable {
    func get(_ key: String) async throws -> Data
}

/// Writers put immutable, hash-addressed blocks first. A conditional catalog write is
/// the only operation that makes new files visible to readers.
protocol DriveStorage: DriveReadable {
    func load() async throws -> DriveCatalog
    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws
    func put(_ data: Data, key: String) async throws
}

typealias DriveProgress = @Sendable (_ completed: Int64, _ total: Int64?) -> Void

extension DriveStorage {
    func save(_ changes: DriveCatalog) async throws -> DriveCatalog {
        try Task.checkCancellation()
        let snapshot = try changes.nextRevision()
        try await commit(snapshot, replacing: changes.revision)
        return snapshot
    }

    func store(_ bytes: Data) async throws -> String {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= DriveFormat.blockSize else { throw DriveError.invalidBlock }
        let key = DriveFormat.digest(bytes)
        try await put(bytes, key: key)
        return key
    }
}

extension DriveReadable {
    func verified(_ key: String, size: Int) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(key), (1...DriveFormat.blockSize).contains(size) else { throw DriveError.invalidBlock }
        let bytes = try await get(key)
        guard bytes.count == size, DriveFormat.digest(bytes) == key else { throw DriveError.invalidBlock }
        return bytes
    }
}

/// Shared helper for creating backup-excluded private directories (`0o700`) and
/// atomically writing backup-excluded private files (`0o600`).
public enum PrivateFileStorage {
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    /// Marks an existing file or directory as excluded from Time Machine and cloud backups.
    public static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    /// Creates (if needed) and hardens a private directory with `0o700` POSIX permissions
    /// and `isExcludedFromBackup = true`.
    public static func createPrivateDirectory(
        at directory: URL,
        withIntermediateDirectories: Bool = true
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: directory,
            withIntermediateDirectories: withIntermediateDirectories,
            attributes: [.posixPermissions: directoryPermissions]
        )
        try fm.setAttributes([.posixPermissions: directoryPermissions], ofItemAtPath: directory.path)
        try excludeFromBackup(directory)
    }

    /// Atomically writes `data` to `destination` by staging a `0o600`, backup-excluded
    /// temporary file in the same directory and renaming it into place.
    public static func writePrivateFile(
        _ data: Data,
        to destination: URL,
        hardenDirectory: Bool = true
    ) throws {
        let folder = destination.deletingLastPathComponent()
        let fm = FileManager.default
        if hardenDirectory {
            try createPrivateDirectory(at: folder, withIntermediateDirectories: true)
        } else {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let stage = folder.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        guard fm.createFile(
            atPath: stage.path,
            contents: data,
            attributes: [.posixPermissions: filePermissions]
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
}

actor DiskDriveStorage: DriveStorage {
    let root: URL

    init(root: URL) { self.root = root }

    static func liveRoot() -> URL {
        DriveSharedContainer.libraryRootURL()
    }

    private var index: URL { root.appendingPathComponent("catalog.json") }
    private var objects: URL { root.appendingPathComponent("Objects", isDirectory: true) }

    static func makePrivateDirectory(_ directory: URL) throws {
        try PrivateFileStorage.createPrivateDirectory(at: directory)
    }

    static func openRegularFile(_ url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw DriveError.unsupportedFile }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw DriveError.unsupportedFile
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    static func readBounded(_ url: URL, maximum: Int) throws -> Data {
        let handle = try openRegularFile(url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw DriveError.tooLarge }
        return data
    }

    func load() throws -> DriveCatalog {
        guard FileManager.default.fileExists(atPath: index.path) else { return DriveCatalog() }
        return try DriveCatalog.decode(Self.readBounded(index, maximum: DriveFormat.maximumIndexBytes))
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) throws {
        let bytes = try catalog.encoded()
        try Self.makePrivateDirectory(root)
        let fd = open(root.appendingPathComponent(".catalog.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw DriveError.cannotWrite }
        defer { flock(fd, LOCK_UN) }
        try writeLocked(bytes: bytes, catalog: catalog, replacing: revision)
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int, waitForLock: Duration?) async throws {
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

    func put(_ data: Data, key: String) throws {
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        let url = objects.appendingPathComponent(key)
        if let existing = try? Self.readBounded(url, maximum: DriveFormat.blockSize), existing == data { return }
        try PrivateFileStorage.writePrivateFile(data, to: url)
    }

    func get(_ key: String) throws -> Data {
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        let bytes = try Self.readBounded(objects.appendingPathComponent(key), maximum: DriveFormat.blockSize)
        guard DriveFormat.digest(bytes) == key else { throw DriveError.invalidBlock }
        return bytes
    }

    func contains(_ version: DriveVersion) -> Bool {
        version.blocks.allSatisfy { DriveFormat.isDigest($0) && FileManager.default.fileExists(atPath: objects.appendingPathComponent($0).path) }
    }
}

struct DriveHybridReadable: DriveReadable {
    let local: DiskDriveStorage
    let remote: any DriveStorage

    func get(_ key: String) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        if let cached = try? await local.get(key), DriveFormat.digest(cached) == key {
            return cached
        }
        let fetched = try await remote.get(key)
        guard DriveFormat.digest(fetched) == key else { throw DriveError.invalidBlock }
        try? await local.put(fetched, key: key)
        return fetched
    }
}

extension DriveCatalog {
    /// Sharing is a snapshot of the selected current content. Never include unrelated
    /// entries, older versions, star preferences, or descendants already in the trash.
    func projection(of selection: Set<UUID>, currentOnly: Bool = true) throws -> DriveCatalog {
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
    func recoverySelection(_ selection: Set<UUID>) throws -> DriveCatalog {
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
    mutating func append(_ other: DriveCatalog, into parent: UUID?) throws -> Set<UUID> {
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

struct DriveChange: Sendable {
    let catalog: DriveCatalog
    let selection: Set<UUID>

    init(_ catalog: DriveCatalog, _ selection: Set<UUID> = []) {
        self.catalog = catalog
        self.selection = selection
    }
}

struct DriveBlockEntry: Sendable {
    let key: String
    let size: Int
}

enum DriveBlockRunner {
    static let defaultMaxConcurrency = 4

    private struct IndexedOutput<Output: Sendable>: Sendable {
        let index: Int
        let value: Output
    }

    /// Runs `operation` over `items` with at most `maxConcurrency` tasks in flight.
    /// `onComplete` runs sequentially on the caller's task as each item finishes,
    /// keeping progress updates monotonic and race-free.
    static func run<Item: Sendable, Result: Sendable>(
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
    static func forEachOrdered<Item: Sendable, Output: Sendable>(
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
    static func runStreaming<Item: Sendable, Result: Sendable>(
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

enum DriveCopy {
    static func transfer(_ subset: DriveCatalog, from source: any DriveStorage,
                         to target: any DriveStorage, catalog: DriveCatalog, parent: UUID?,
                         maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                         progress: DriveProgress = { _, _ in }) async throws -> DriveChange {
        var result = catalog
        let selection = try result.append(subset, into: parent)
        _ = try result.encoded()
        let sizes = try subset.blockSizes()
        let entries = sizes.map { DriveBlockEntry(key: $0.key, size: $0.value) }
        let total = Int64(sizes.values.reduce(0, +))
        var done: Int64 = 0
        try await DriveBlockRunner.run(
            entries,
            maxConcurrency: maxConcurrency,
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
}
