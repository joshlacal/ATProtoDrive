import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum DriveError: LocalizedError, Equatable {
    case invalidName, duplicateName, missing, invalidLocation, invalidData, invalidBlock
    case conflict, readOnly, notConfigured, wrongPolicy, offline, accountChanged
    case tooLarge, unsupportedFile, fileChanged, cannotWrite, invalidArchive, invalidCode
    case unsupportedArchive, noSelection, unsupportedServer, disconnected
    case offlineConflict, syncInProgress, pendingChanges, invalidReaders, unconfirmedShare
    case vaultLocked, vaultMissing, rolledBack, storageFull, uploadPermissionMissing
    /// The account server takes no more requests until then.
    case paused(until: Date)

    var errorDescription: String? {
        switch self {
        case .invalidReaders: "Choose 1 to 100 different recipients. Exclude your own account and any duplicate handles or identifiers."
        case .unconfirmedShare: "Drive could not confirm read-only access for exactly those readers. Check Shared by Me before trying again."
        case .invalidName: "Choose a name up to 255 bytes without slashes, colons or control characters."
        case .duplicateName: "An item with this name already exists in that folder."
        case .missing: "This item is no longer available. Refresh and try again."
        case .invalidLocation: "Choose an active folder outside the selected items."
        case .invalidData: "Drive could not validate the file index. Your last good copy is unchanged."
        case .invalidBlock: "A file part is missing or damaged. The copy could not be verified."
        case .conflict: "Another window or device changed this drive. Refresh before trying again."
        case .readOnly: "This copy is read-only. Save it to your own drive to make changes."
        case .notConfigured: "My Drive needs a personal Space on your account server."
        case .wrongPolicy: "The Space no longer has the required privacy settings. Drive stopped the operation."
        case .offline: "This item isn't available offline. Reconnect to download its contents."
        case .accountChanged: "The connected account changed. Reopen the drive to continue."
        case .tooLarge: "This operation exceeds Drive’s file, folder depth or index limits."
        case .unsupportedFile: "Select ordinary files or folders. Remove links, aliases, packages and special files before importing."
        case .fileChanged: "A file changed while it was being read. Try importing it again."
        case .cannotWrite: "Choose a writable destination with a new name and enough free space."
        case .invalidArchive: "The backup is incomplete, damaged or uses a different recovery code."
        case .invalidCode: "Enter the 40-character offline recovery code that came with this backup."
        case .unsupportedArchive: "Choose an ATProtoDrive encrypted backup in a supported format."
        case .noSelection: "Select a file or folder first."
        case .unsupportedServer: "Your server could not complete this Space request. Check its Spaces support and your account permissions."
        case .offlineConflict: "This Mac and the server have conflicting changes. Both copies are intact."
        case .syncInProgress: "Another window is syncing this drive. Try again when it finishes."
        case .pendingChanges: "Sync your changes or preserve them in On My Mac before removing the offline copy."
        case .disconnected: "Reconnect this account to open its drive."
        case .vaultLocked: "My Drive is end-to-end encrypted with Labyrinth. Enter your 40-character recovery code to unlock it on this Mac."
        case .vaultMissing: "This drive is end-to-end encrypted, but your server no longer reports its encryption record. Drive stopped so nothing is uploaded unencrypted."
        case .storageFull: "Your account server's storage is full. Free some space there, then try again."
        case .uploadPermissionMissing: "Reconnect this account so Drive can upload files. Your changes are safe on this Mac."
        case .paused(let until): "Your account server's limit was reached. Drive will continue at \(Self.time(until))."
        case .rolledBack: "Your server returned an older copy of this drive than this Mac has already seen. Nothing was changed. Open My Drive in ATProtoDrive to repair it."
        }
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

enum DriveFormat {
    static let blockSize = 384 * 1024
    static let maximumIndexBytes = 32 * 1024 * 1024
    static let maximumItems = 100_000
    static let maximumDepth = 128
    static let maximumBlocks = 400_000

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validate(name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 255, name != ".", name != "..",
              !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw DriveError.invalidName }
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

struct DriveVersion: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let date: Date
    let size: Int64
    /// Nil when the storage keeps the list. Ask it with `blocks(of:)`. An empty file always has an empty list.
    let blocks: [String]?
    /// A version with the same contents, for storage that can reuse them. Not part of equality or hashing.
    let copyOf: UUID?

    init(id: UUID = UUID(), date: Date = Date(), size: Int64, blocks: [String]?, copyOf: UUID? = nil) {
        self.id = id
        self.date = date
        self.size = size
        self.blocks = size == 0 ? blocks ?? [] : blocks
        self.copyOf = copyOf
    }

    private enum CodingKeys: CodingKey { case id, date, size, blocks, copyOf }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try fields.decode(UUID.self, forKey: .id), date: try fields.decode(Date.self, forKey: .date),
                  size: try fields.decode(Int64.self, forKey: .size),
                  blocks: try fields.decodeIfPresent([String].self, forKey: .blocks),
                  copyOf: try fields.decodeIfPresent(UUID.self, forKey: .copyOf))
    }

    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.date == b.date && a.size == b.size && a.blocks == b.blocks
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(date)
        hasher.combine(size)
        hasher.combine(blocks)
    }

    var blockCount: Int {
        guard size > 0 else { return 0 }
        return Int((size - 1) / Int64(DriveFormat.blockSize)) + 1
    }

    func validate() throws {
        guard size >= 0, blockCount <= DriveFormat.maximumBlocks else { throw DriveError.invalidData }
        if let blocks { try validate(list: blocks) }
    }

    func validate(list: [String]) throws {
        guard list.count == blockCount, list.allSatisfy(DriveFormat.isDigest) else { throw DriveError.invalidData }
    }

    func sizeOfBlock(at index: Int) -> Int {
        min(DriveFormat.blockSize, Int(size) - index * DriveFormat.blockSize)
    }

    func block(_ key: String, at index: Int) -> DriveBlock {
        DriveBlock(key: key, size: sizeOfBlock(at: index), version: self, index: index)
    }
}

/// One part of a version. Hash-addressed storage needs only the key. Storage
/// that seals each version separately finds the part by version and index.
struct DriveBlock: Sendable {
    let key: String
    let size: Int
    let version: DriveVersion
    let index: Int
}

struct DriveItem: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case file, folder }

    let id: UUID
    var parent: UUID?
    var name: String
    let kind: Kind
    let created: Date
    var modified: Date
    var starred: Bool
    var trashedAt: Date?
    var versions: [DriveVersion]

    init(id: UUID = UUID(), parent: UUID? = nil, name: String, kind: Kind,
         date: Date = Date(), versions: [DriveVersion] = []) {
        self.id = id
        self.parent = parent
        self.name = name
        self.kind = kind
        self.created = date
        self.modified = date
        self.starred = false
        self.versions = versions
    }

    /// Pending restores from older clients can point to other pending restores. Resolve each
    /// link once, within its file. A source outside this history may still have a cached list.
    func resolvingCopySources() throws -> Self {
        guard versions.contains(where: { $0.copyOf != nil }) else { return self }
        var byID: [UUID: DriveVersion] = [:]
        for version in versions {
            guard byID.updateValue(version, forKey: version.id) == nil else { throw DriveError.invalidData }
        }
        var resolved: [UUID: UUID] = [:]
        var item = self
        item.versions = try versions.map { version in
            guard let source = version.copyOf else { return version }
            var id = source
            var path: Set<UUID> = [version.id]
            while let previous = byID[id] {
                guard previous.size == version.size, path.insert(id).inserted else { throw DriveError.invalidData }
                guard let next = previous.copyOf else { break }
                if let origin = resolved[id] {
                    id = origin
                    break
                }
                id = next
            }
            for visited in path { resolved[visited] = id }
            guard id != source else { return version }
            return DriveVersion(id: version.id, date: version.date, size: version.size, blocks: version.blocks, copyOf: id)
        }
        return item
    }

    var isFolder: Bool { kind == .folder }
    var current: DriveVersion? { versions.last }
    var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    var contentType: UTType {
        isFolder ? .folder : (UTType(filenameExtension: fileExtension) ?? .data)
    }

    var typeLabel: String {
        if isFolder { return "Folder" }
        if contentType == .data || contentType.isDynamic { return fileExtension.isEmpty ? "File" : "\(fileExtension.uppercased()) file" }
        return contentType.localizedDescription ?? "File"
    }
}

/// A validated, immutable-on-disk snapshot. UUIDs are identities, never path components supplied by a server.
struct DriveCatalog: Codable, Equatable, Sendable {
    private let schema: Int
    private(set) var revision: Int
    private(set) var items: [UUID: DriveItem]

    init() {
        schema = 1
        revision = 0
        items = [:]
    }

    /// Not checked. Call `validate()` before showing or saving it.
    init(revision: Int, items: [UUID: DriveItem]) {
        schema = 1
        self.revision = revision
        self.items = items
    }

    private enum CodingKeys: CodingKey { case schema, revision, items }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        schema = try fields.decode(Int.self, forKey: .schema)
        revision = try fields.decode(Int.self, forKey: .revision)
        let entries = try fields.decode([DriveItem].self, forKey: .items)
        var index: [UUID: DriveItem] = [:]
        for entry in entries {
            guard index.updateValue(entry, forKey: entry.id) == nil else { throw DriveError.invalidData }
        }
        items = index
        try validate()
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(schema, forKey: .schema)
        try fields.encode(revision, forKey: .revision)
        try fields.encode(items.values.sorted { $0.id.uuidString < $1.id.uuidString }, forKey: .items)
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
        guard let catalog = try? JSONDecoder().decode(Self.self, from: bytes), catalog.isListed else { throw DriveError.invalidData }
        return catalog
    }

    /// The local library, format 1 and 2 drives, and backups all promise a block list for every version.
    func encoded() throws -> Data {
        guard isListed else { throw DriveError.invalidData }
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(withoutHints())
        guard bytes.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
        return bytes
    }

    func nextRevision() throws -> DriveCatalog {
        var copy = self
        guard revision < 999_999_999_999 else { throw DriveError.tooLarge }
        copy.revision += 1
        return copy
    }

    /// Offline edits have an independent local sequence. A successful merge
    /// always publishes against the server's currently observed revision.
    func atRevision(_ number: Int) -> DriveCatalog {
        var copy = self
        copy.revision = number
        return copy
    }

    /// Resolve independent edits by stable item ID. Ambiguous changes need a
    /// user decision, including a rename collision or moving a folder to Trash
    /// while another device edits one of its children.
    static func merge(base: Self, local: Self, remote: Self) throws -> Self {
        guard remote.revision >= base.revision,
              remote.revision != base.revision || remote.items == base.items,
              base.items.keys.allSatisfy({ local.items[$0] != nil && remote.items[$0] != nil }) else {
            throw DriveError.offlineConflict
        }
        return try combine(base: base, local: local, remote: remote)
    }

    var byteCount: Int64 { items.values.reduce(0) { $0 + ($1.current?.size ?? 0) } }

    var isListed: Bool { items.values.allSatisfy { $0.versions.allSatisfy { $0.blocks != nil } } }

    /// Every distinct block. Throws when the storage keeps some of the lists.
    func blocks() throws -> [String: DriveBlock] {
        guard isListed else { throw DriveError.invalidData }
        return try knownBlocks()
    }

    private func knownBlocks() throws -> [String: DriveBlock] {
        var known: [String: DriveBlock] = [:]
        for item in items.values {
            for version in item.versions {
                for (i, key) in (version.blocks ?? []).enumerated() {
                    let block = version.block(key, at: i)
                    if let prior = known.updateValue(block, forKey: key), prior.size != block.size { throw DriveError.invalidData }
                }
            }
        }
        return known
    }

    func mapVersions(_ change: (DriveVersion) throws -> DriveVersion) rethrows -> DriveCatalog {
        var copy = self
        for (id, item) in items where !item.versions.isEmpty {
            copy.items[id]?.versions = try item.versions.map(change)
        }
        return copy
    }

    func resolvingCopySources() throws -> Self {
        var result = self
        result.items = try items.mapValues { try $0.resolvingCopySources() }
        return result
    }

    func unlisted() -> DriveCatalog {
        mapVersions { DriveVersion(id: $0.id, date: $0.date, size: $0.size, blocks: nil, copyOf: $0.copyOf) }
    }

    private func withoutHints() -> DriveCatalog {
        guard items.values.contains(where: { $0.versions.contains { $0.copyOf != nil } }) else { return self }
        return mapVersions { DriveVersion(id: $0.id, date: $0.date, size: $0.size, blocks: $0.blocks) }
    }

    func validate() throws {
        guard schema == 1, (0...999_999_999_999).contains(revision),
              items.count <= DriveFormat.maximumItems else { throw DriveError.invalidData }
        var siblingNames = [UUID?: Set<String>]()
        var count = 0
        for item in items.values {
            try DriveFormat.validate(name: item.name)
            guard item.isFolder == item.versions.isEmpty,
                  Set(item.versions.map(\.id)).count == item.versions.count else { throw DriveError.invalidData }
            for version in item.versions {
                try version.validate()
                count += version.blocks?.count ?? 0
                guard count <= DriveFormat.maximumBlocks else { throw DriveError.tooLarge }
            }
            if item.trashedAt == nil {
                guard siblingNames[item.parent, default: []].insert(DriveFormat.nameKey(item.name)).inserted else {
                    throw DriveError.duplicateName
                }
            }
            var parent = item.parent
            var seen = Set([item.id])
            while let id = parent {
                guard let ancestor = items[id], ancestor.isFolder, seen.insert(id).inserted else { throw DriveError.invalidLocation }
                guard seen.count <= DriveFormat.maximumDepth else { throw DriveError.tooLarge }
                parent = ancestor.parent
            }
        }
        _ = try knownBlocks()
    }

    func ancestors(of item: DriveItem) -> [DriveItem] {
        var chain = [DriveItem]()
        var next = item.parent
        while let id = next, let ancestor = items[id], chain.count < DriveFormat.maximumDepth {
            chain.append(ancestor)
            next = ancestor.parent
        }
        return chain.reversed()
    }

    func isTrashed(_ item: DriveItem) -> Bool {
        item.trashedAt != nil || ancestors(of: item).contains { $0.trashedAt != nil }
    }

    func folder(_ id: UUID?) throws -> DriveItem? {
        guard let id else { return nil }
        guard let item = items[id], item.isFolder, !isTrashed(item) else { throw DriveError.invalidLocation }
        return item
    }

    /// A leading slash means this catalog's root. Resolve only when submitted,
    /// using the same case and Unicode rules as folder creation.
    func resolveFolder(_ path: String, from current: UUID?) throws -> UUID? {
        guard !path.isEmpty, path.utf8.count <= 256 * DriveFormat.maximumDepth else {
            throw DriveError.invalidLocation
        }
        var parent = path.hasPrefix("/") ? nil : try folder(current)?.id
        let components = path.split(separator: "/")
        guard components.count <= DriveFormat.maximumDepth else { throw DriveError.invalidLocation }
        if components.isEmpty { return nil }
        let children = Dictionary(grouping: items.values.lazy.filter { $0.isFolder && $0.trashedAt == nil }, by: \.parent)
        for component in components {
            if component == "." { continue }
            if component == ".." {
                guard let id = parent else { throw DriveError.invalidLocation }
                parent = items[id]?.parent
                continue
            }
            let key = DriveFormat.nameKey(String(component))
            guard let next = children[parent]?.first(where: { DriveFormat.nameKey($0.name) == key }) else {
                throw DriveError.invalidLocation
            }
            parent = next.id
        }
        return parent
    }

    func roots(of selection: Set<UUID>) throws -> [DriveItem] {
        guard !selection.isEmpty else { throw DriveError.noSelection }
        return try selection.compactMap { id in
            guard let item = items[id] else { throw DriveError.missing }
            return ancestors(of: item).contains(where: { selection.contains($0.id) }) ? nil : item
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func occupiedNames(in parent: UUID?, ignoring: UUID? = nil) -> Set<String> {
        Set(items.values.lazy.filter {
            $0.parent == parent && $0.trashedAt == nil && $0.id != ignoring
        }.map { DriveFormat.nameKey($0.name) })
    }

    func uniqueName(_ original: String, in parent: UUID?, ignoring: UUID? = nil) throws -> String {
        try DriveFormat.validate(name: original)
        return try Self.uniqueName(original, excluding: occupiedNames(in: parent, ignoring: ignoring))
    }

    static func uniqueName(_ original: String, excluding names: Set<String>) throws -> String {
        try DriveFormat.validate(name: original)
        if !names.contains(DriveFormat.nameKey(original)) { return original }
        let ext = (original as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let stem = (original as NSString).deletingPathExtension
        for number in 2...(names.count + 2) {
            let counter = " (\(number))"
            // A legal extension can itself occupy nearly all 255 bytes. In that
            // case number the whole name, truncating only at Character boundaries.
            let preserveExtension = stem.prefix(1).utf8.count + suffix.utf8.count + counter.utf8.count <= 255
            let ending = counter + (preserveExtension ? suffix : "")
            var base = preserveExtension ? stem : original
            while !base.isEmpty && base.utf8.count + ending.utf8.count > 255 { base.removeLast() }
            let candidate = (base.isEmpty ? "Copy" : base) + ending
            if !names.contains(DriveFormat.nameKey(candidate)) { return candidate }
        }
        throw DriveError.duplicateName
    }

    mutating func insert(_ item: DriveItem) throws {
        try DriveFormat.validate(name: item.name)
        guard items[item.id] == nil else { throw DriveError.invalidData }
        guard items.count < DriveFormat.maximumItems else { throw DriveError.tooLarge }
        items[item.id] = item
    }

    mutating func createFolder(named name: String, parent: UUID?) throws -> UUID {
        _ = try folder(parent)
        guard try uniqueName(name, in: parent) == name else { throw DriveError.duplicateName }
        let item = DriveItem(parent: parent, name: name, kind: .folder)
        try insert(item)
        return item.id
    }

    mutating func rename(_ id: UUID, to name: String) throws {
        guard var item = items[id], !isTrashed(item) else { throw DriveError.missing }
        guard try uniqueName(name, in: item.parent, ignoring: id) == name else { throw DriveError.duplicateName }
        item.name = name
        item.modified = Date()
        items[id] = item
    }

    /// Duplicate each selected subtree once, beside its source. Search results
    /// can span parents, so neither the destination nor the name pool is shared.
    mutating func duplicateBesideOriginals(_ selection: Set<UUID>) throws -> Set<UUID> {
        let sources = try roots(of: selection)
        guard !sources.contains(where: isTrashed) else { throw DriveError.missing }

        // Index the original snapshot once, before inserting any copies.
        let children = Dictionary(grouping: items.values.filter { $0.trashedAt == nil }, by: \.parent)
        var result = self
        var copies = Set<UUID>()
        var pending = [(source: DriveItem, parent: UUID?, name: String)]()
        for (parent, siblings) in Dictionary(grouping: sources, by: \.parent) {
            var taken = Set(children[parent, default: []].map { DriveFormat.nameKey($0.name) })
            for source in siblings {
                let name = try Self.uniqueName(source.name, excluding: taken)
                taken.insert(DriveFormat.nameKey(name))
                pending.append((source, parent, name))
            }
        }

        let rootIDs = Set(sources.map(\.id))
        while let (source, parent, name) = pending.popLast() {
            var copy = DriveItem(parent: parent, name: name, kind: source.kind,
                                 date: source.created, versions: source.versions)
            copy.starred = source.starred
            copy.modified = source.modified
            try result.insert(copy)
            if rootIDs.contains(source.id) { copies.insert(copy.id) }
            for child in children[source.id, default: []] {
                pending.append((child, copy.id, child.name))
            }
        }
        try result.validate()
        self = result
        return copies
    }

    mutating func move(_ selection: Set<UUID>, into destination: UUID?) throws {
        let parent = try folder(destination)
        let targets = try roots(of: selection)
        if let parent, selection.contains(parent.id) || ancestors(of: parent).contains(where: { selection.contains($0.id) }) {
            throw DriveError.invalidLocation
        }
        var result = self
        for var item in targets {
            guard !isTrashed(item) else { throw DriveError.invalidLocation }
            item.parent = destination
            item.modified = Date()
            result.items[item.id] = item
        }
        try result.validate()
        self = result
    }

    /// Atomically move and/or rename an active item, enforcing name validity,
    /// cycle checks, and exact collision rejection (for File Provider sync).
    mutating func relocate(_ id: UUID, to destination: UUID?, named newName: String, modified: Date = Date()) throws {
        guard var item = items[id], !isTrashed(item) else { throw DriveError.missing }
        let parent = try folder(destination)
        if let parent, parent.id == id || ancestors(of: parent).contains(where: { $0.id == id }) {
            throw DriveError.invalidLocation
        }
        try DriveFormat.validate(name: newName)
        guard try uniqueName(newName, in: destination, ignoring: id) == newName else {
            throw DriveError.duplicateName
        }
        var result = self
        item.parent = destination
        item.name = newName
        item.modified = modified
        result.items[id] = item
        try result.validate()
        self = result
    }

    /// Restore a trashed item to a specific active folder and name, throwing
    /// `.duplicateName` on collision so Finder can present native conflict UI.
    mutating func restoreFromTrash(_ id: UUID, to destination: UUID?, named newName: String? = nil, modified: Date = Date()) throws {
        guard var item = items[id], item.trashedAt != nil else { throw DriveError.missing }
        let parent = try folder(destination)
        if let parent, parent.id == id || ancestors(of: parent).contains(where: { $0.id == id }) {
            throw DriveError.invalidLocation
        }
        let targetName = newName ?? item.name
        try DriveFormat.validate(name: targetName)
        guard try uniqueName(targetName, in: destination, ignoring: id) == targetName else {
            throw DriveError.duplicateName
        }
        var result = self
        item.parent = destination
        item.name = targetName
        item.trashedAt = nil
        item.modified = modified
        result.items[id] = item
        try result.validate()
        self = result
    }

    mutating func updateModified(_ id: UUID, to date: Date) throws {
        guard var item = items[id] else { throw DriveError.missing }
        item.modified = date
        items[id] = item
    }

    mutating func renameTrashed(_ id: UUID, to name: String, modified: Date) throws {
        guard var item = items[id], item.trashedAt != nil else { throw DriveError.missing }
        try DriveFormat.validate(name: name)
        item.name = name
        item.modified = modified
        items[id] = item
    }

    mutating func star(_ selection: Set<UUID>, value: Bool) throws {
        for id in selection {
            guard let item = items[id], !isTrashed(item) else { throw DriveError.missing }
            items[id]?.starred = value
        }
    }

    mutating func trash(_ selection: Set<UUID>) throws {
        for item in try roots(of: selection) {
            guard !isTrashed(item) else { throw DriveError.missing }
            items[item.id]?.trashedAt = Date()
        }
    }

    mutating func restore(_ selection: Set<UUID>) throws {
        for var item in try roots(of: selection) {
            guard item.trashedAt != nil else { throw DriveError.missing }
            if ancestors(of: item).contains(where: { $0.trashedAt != nil }) { item.parent = nil }
            item.name = try uniqueName(item.name, in: item.parent)
            item.trashedAt = nil
            items[item.id] = item
        }
    }

    /// Only items in Trash, with everything inside them.
    mutating func deletePermanently(_ selection: Set<UUID>) throws {
        guard try roots(of: selection).allSatisfy(isTrashed) else { throw DriveError.missing }
        items = items.filter { id, item in
            !selection.contains(id) && !ancestors(of: item).contains { selection.contains($0.id) }
        }
    }

    /// Never the current version.
    mutating func removeVersions(_ versions: Set<UUID>, of id: UUID) throws {
        guard let item = items[id], versions.isSubset(of: item.versions.map(\.id)) else { throw DriveError.missing }
        guard let current = item.current, !versions.contains(current.id) else { throw DriveError.invalidData }
        items[id]?.versions.removeAll { versions.contains($0.id) }
    }

    /// Leaves every file its current version. Returns the number removed.
    mutating func removeVersions(before date: Date) -> Int {
        var removed = 0
        for (id, item) in items {
            guard let current = item.current else { continue }
            let kept = item.versions.filter { $0.id == current.id || $0.date >= date }
            guard kept.count < item.versions.count else { continue }
            removed += item.versions.count - kept.count
            items[id]?.versions = kept
        }
        return removed
    }

    mutating func addVersion(_ version: DriveVersion, to id: UUID) throws {
        guard var item = items[id], !item.isFolder, !isTrashed(item) else { throw DriveError.missing }
        try version.validate()
        item.versions.append(version)
        item.modified = version.date
        items[id] = item
    }

    mutating func restoreVersion(_ versionID: UUID, of id: UUID) throws {
        guard let old = try items[id]?.resolvingCopySources().versions.first(where: { $0.id == versionID }) else {
            throw DriveError.missing
        }
        // An offline restore may still have no block list of its own. Keep the source the server knows.
        let source = old.blocks == nil ? (old.copyOf ?? old.id) : nil
        try addVersion(DriveVersion(size: old.size, blocks: old.blocks, copyOf: source), to: id)
    }
}
