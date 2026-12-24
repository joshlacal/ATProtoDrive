import Darwin
import Foundation

/// Read-only block sources also include Finder selections. Their paths stay in
/// memory while a backup is made and never become part of a file catalog.
protocol DriveReadable: Sendable {
    func blocks(of version: DriveVersion) async throws -> [String]
    func get(_ block: DriveBlock) async throws -> Data
}

typealias DriveProgress = @Sendable (_ completed: Int64, _ total: Int64?) -> Void

/// New contents are stored before the catalog that refers to them. A conditional
/// catalog write is the only operation that makes new files visible to readers.
protocol DriveStorage: DriveReadable {
    /// The Space address of a v3 drive, otherwise nil.
    var v3Space: String? { get }
    func load() async throws -> DriveCatalog
    /// Stores the contents of versions that `before` lacks, reading them from `source`, then the catalog.
    /// Returns exactly what the next `load()` returns.
    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog
}

extension DriveStorage {
    var v3Space: String? { nil }

    func save(_ draft: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable = DriveNoContents(),
              progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveCatalog {
        try Task.checkCancellation()
        return try await commit(draft.atRevision(before.revision).nextRevision(), replacing: before, from: source, progress: progress)
    }
}

extension DriveReadable {
    func blocks(of version: DriveVersion) async throws -> [String] {
        guard let blocks = version.blocks else { throw DriveError.invalidBlock }
        return blocks
    }

    func verified(_ block: DriveBlock) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(block.key), (1...DriveFormat.blockSize).contains(block.size) else { throw DriveError.invalidBlock }
        let bytes = try await get(block)
        guard bytes.count == block.size, DriveFormat.digest(bytes) == block.key else { throw DriveError.invalidBlock }
        return bytes
    }

    /// The parts of one version in order. The list is checked against the version's size.
    func parts(of version: DriveVersion) async throws -> [DriveBlock] {
        try version.validate()
        let list = try await blocks(of: version)
        try version.validate(list: list)
        return list.enumerated().map { version.block($1, at: $0) }
    }

    /// Every list filled in, for formats that store them.
    func listed(_ catalog: DriveCatalog) async throws -> DriveCatalog {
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
struct DriveNoContents: DriveReadable {
    func get(_ block: DriveBlock) async throws -> Data { throw DriveError.invalidBlock }
}

/// A small file that is already in memory.
struct DriveMemoryBlocks: DriveReadable {
    let keys: [String]
    private let bytes: [String: Data]

    init(_ data: Data) {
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

    func get(_ block: DriveBlock) async throws -> Data {
        guard let data = bytes[block.key] else { throw DriveError.invalidBlock }
        return data
    }
}

/// Storage that keeps hash-addressed blocks: the local library, offline copies and format 1 and 2 drives.
protocol DriveBlockStorage: DriveStorage {
    func put(_ data: Data, key: String) async throws
    func get(_ key: String) async throws -> Data
    /// False only when this storage can cheaply tell that a block it should have is missing or damaged.
    func holds(_ key: String) async -> Bool
}

extension DriveBlockStorage {
    func get(_ block: DriveBlock) async throws -> Data { try await get(block.key) }

    func store(_ bytes: Data) async throws -> String {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= DriveFormat.blockSize else { throw DriveError.invalidBlock }
        let key = DriveFormat.digest(bytes)
        try await put(bytes, key: key)
        return key
    }

    /// Stores the blocks that `catalog` needs and `before` doesn't list.
    func storeContents(of catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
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
        for block in new {
            let bytes = try await source.verified(block)
            try Task.checkCancellation()
            try await put(bytes, key: block.key)
            done += Int64(block.size)
            progress(done, total)
        }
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

actor DiskDriveStorage: DriveBlockStorage {
    let root: URL

    init(root: URL) { self.root = root }

    static func liveRoot() -> URL {
        DriveSharedContainer.libraryRootURL()
    }

    private var index: URL { root.appendingPathComponent("catalog.json") }
    private var objects: URL { root.appendingPathComponent("Objects", isDirectory: true) }

    static func makePrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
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

    func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                progress: @escaping DriveProgress) async throws -> DriveCatalog {
        guard try load().revision == before.revision else { throw DriveError.conflict }
        try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
        try commit(catalog, replacing: before.revision)
        return catalog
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
        try bytes.write(to: index, options: .atomic)
    }

    func put(_ data: Data, key: String) throws {
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        let url = objects.appendingPathComponent(key)
        if let existing = try? Self.readBounded(url, maximum: DriveFormat.blockSize), existing == data, renew(url) { return }
        try Self.makePrivateDirectory(objects)
        try data.write(to: url, options: .atomic)
    }

    func get(_ key: String) throws -> Data {
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        let bytes = try Self.readBounded(objects.appendingPathComponent(key), maximum: DriveFormat.blockSize)
        guard DriveFormat.digest(bytes) == key else { throw DriveError.invalidBlock }
        return bytes
    }

    func holds(_ key: String) -> Bool { (try? get(key)) != nil }

    /// As if the block had just been stored, so `removeBlocks` leaves it for whoever is about to use it.
    func claim(_ key: String) -> Bool { holds(key) && renew(objects.appendingPathComponent(key)) }

    private func renew(_ url: URL) -> Bool {
        (try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)) != nil
    }

    /// Removes blocks last stored before `date`. Returns how many bytes that freed.
    func removeBlocks(except needed: Set<String>, storedBefore date: Date) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: objects.path) else { return 0 }
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        let prefix = ".removing-"
        var freed: Int64 = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: objects.path) {
            try Task.checkCancellation()
            let url = objects.appendingPathComponent(name)
            if name.hasPrefix(prefix) {
                // Left by an interruption.
                if let age = modified(url), age < date { try? FileManager.default.removeItem(at: url) }
                continue
            }
            guard DriveFormat.isDigest(name), !needed.contains(name), let age = modified(url), age < date else { continue }
            // Another process may store the same block right now. Once it is set aside, that process either has made
            // it new, which shows here, or finds nothing and writes it again.
            let aside = objects.appendingPathComponent(prefix + name)
            guard rename(url.path, aside.path) == 0 else { continue }
            if let age = modified(aside), age >= date {
                if renamex_np(aside.path, url.path, UInt32(RENAME_EXCL)) != 0 { try? FileManager.default.removeItem(at: aside) }
                continue
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: aside.path))?[.size] as? Int64 ?? 0
            try FileManager.default.removeItem(at: aside)
            freed += size
        }
        return freed
    }

    func contains(_ version: DriveVersion) -> Bool {
        guard let blocks = version.blocks else { return false }
        return blocks.allSatisfy { DriveFormat.isDigest($0) && FileManager.default.fileExists(atPath: objects.appendingPathComponent($0).path) }
    }
}

struct DriveHybridReadable: DriveReadable {
    let local: any DriveBlockStorage
    let remote: any DriveStorage

    func blocks(of version: DriveVersion) async throws -> [String] {
        if let list = try? await local.blocks(of: version) { return list }
        return try await remote.blocks(of: version)
    }

    func get(_ block: DriveBlock) async throws -> Data {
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

enum DriveCopy {
    static func transfer(_ subset: DriveCatalog, from source: any DriveReadable,
                         to target: any DriveStorage, catalog: DriveCatalog, parent: UUID?,
                         progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveChange {
        var result = catalog
        // The target may store lists that the source keeps to itself.
        let selection = try await result.append(source.listed(subset), into: parent)
        let saved = try await target.save(result, replacing: catalog, from: source, progress: progress)
        return DriveChange(saved, selection)
    }
}
