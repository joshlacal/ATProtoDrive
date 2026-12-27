import CryptoKit
import Foundation
import UniformTypeIdentifiers

enum DriveError: LocalizedError, Equatable {
    case invalidName, duplicateName, missing, invalidLocation, invalidData, invalidBlock
    case conflict, readOnly, notConfigured, wrongPolicy, offline, accountChanged
    case tooLarge, unsupportedFile, fileChanged, cannotWrite, invalidArchive, invalidCode
    case unsupportedArchive, noSelection, unsupportedServer, disconnected
    case offlineConflict, syncInProgress, pendingChanges, invalidReaders, unconfirmedShare
    case vaultLocked, vaultMissing, rolledBack, storageFull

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
        case .rolledBack: "Your server returned an older copy of this drive than this Mac has already seen. Nothing was changed."
        }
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
    let blocks: [String]

    init(id: UUID = UUID(), date: Date = Date(), size: Int64, blocks: [String]) {
        self.id = id
        self.date = date
        self.size = size
        self.blocks = blocks
    }

    func validate() throws {
        let capacity = Int64(blocks.count) * Int64(DriveFormat.blockSize)
        guard size >= 0, size <= capacity, size > capacity - Int64(DriveFormat.blockSize),
              blocks.count <= DriveFormat.maximumBlocks,
              blocks.allSatisfy(DriveFormat.isDigest) else { throw DriveError.invalidData }
    }

    func sizeOfBlock(at index: Int) -> Int {
        min(DriveFormat.blockSize, Int(size) - index * DriveFormat.blockSize)
    }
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

enum DriveConflictReason: String, Codable, Equatable, Hashable, Sendable {
    case divergentEdit
    case duplicateName
    case invalidLocation
    case trashMismatch
    case deletedOnRemote
    case deletedLocally
    case revisionRollback

    var label: String {
        switch self {
        case .divergentEdit: "Edited on both"
        case .duplicateName: "Name collision"
        case .invalidLocation: "Folder conflict"
        case .trashMismatch: "Trash conflict"
        case .deletedOnRemote: "Removed on server"
        case .deletedLocally: "Removed on this Mac"
        case .revisionRollback: "Server history mismatch"
        }
    }
}

enum DriveConflictResolution: String, CaseIterable, Identifiable, Codable, Equatable, Hashable, Sendable {
    case keepLocal = "Keep Local"
    case keepRemote = "Keep Remote"
    case keepBoth = "Keep Both"

    var id: Self { self }
}

struct DriveConflictRecord: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let path: String
    let localItem: DriveItem?
    let remoteItem: DriveItem?
    let baseItem: DriveItem?
    let localVersion: DriveVersion?
    let remoteVersion: DriveVersion?
    let reason: DriveConflictReason

    var displayItem: DriveItem? { localItem ?? remoteItem ?? baseItem }
    var isFolder: Bool { displayItem?.isFolder ?? false }
}

struct DriveConflictManifest: Equatable, Sendable {
    let base: DriveCatalog
    let local: DriveCatalog
    let remote: DriveCatalog
    let records: [DriveConflictRecord]

    var isEmpty: Bool { records.isEmpty }
}

struct DriveMergeResult: Equatable, Sendable {
    let catalog: DriveCatalog
    let conflicts: [DriveConflictRecord]

    var hasConflicts: Bool { !conflicts.isEmpty }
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
        do { return try JSONDecoder().decode(Self.self, from: bytes) }
        catch { throw DriveError.invalidData }
    }

    func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(self)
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

    func path(of item: DriveItem) -> String {
        (ancestors(of: item).map(\.name) + [item.name]).joined(separator: " / ")
    }

    /// Resolve independent edits by stable item ID. Ambiguous changes are
    /// collected as structured per-item conflict records so users can inspect
    /// and resolve each colliding file individually.
    static func merge(base: Self, local: Self, remote: Self) throws -> DriveMergeResult {
        var conflicts = [UUID: DriveConflictRecord]()

        func itemPath(id: UUID, localItem: DriveItem?, remoteItem: DriveItem?, baseItem: DriveItem?) -> String {
            if let localItem { return local.path(of: localItem) }
            if let remoteItem { return remote.path(of: remoteItem) }
            if let baseItem { return base.path(of: baseItem) }
            return id.uuidString
        }

        func record(id: UUID, localItem: DriveItem? = nil, remoteItem: DriveItem? = nil,
                    baseItem: DriveItem? = nil, reason: DriveConflictReason) {
            guard conflicts[id] == nil else { return }
            let resolvedLocal = localItem ?? local.items[id]
            let resolvedRemote = remoteItem ?? remote.items[id]
            let resolvedBase = baseItem ?? base.items[id]
            let path = itemPath(id: id, localItem: resolvedLocal, remoteItem: resolvedRemote, baseItem: resolvedBase)
            conflicts[id] = DriveConflictRecord(
                id: id,
                path: path,
                localItem: resolvedLocal,
                remoteItem: resolvedRemote,
                baseItem: resolvedBase,
                localVersion: resolvedLocal?.current,
                remoteVersion: resolvedRemote?.current,
                reason: reason
            )
        }

        func sortedConflicts() -> [DriveConflictRecord] {
            conflicts.values.sorted { lhs, rhs in
                let order = lhs.path.localizedStandardCompare(rhs.path)
                return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
            }
        }

        if remote.revision < base.revision || (remote.revision == base.revision && remote.items != base.items) {
            let allIDs = Set(local.items.keys).union(remote.items.keys).union(base.items.keys)
            for id in allIDs where local.items[id] != remote.items[id] {
                record(id: id, reason: .revisionRollback)
            }
            if conflicts.isEmpty {
                let fallbackID = base.items.keys.first ?? local.items.keys.first ?? UUID()
                conflicts[fallbackID] = DriveConflictRecord(
                    id: fallbackID,
                    path: "/",
                    localItem: local.items[fallbackID],
                    remoteItem: remote.items[fallbackID],
                    baseItem: base.items[fallbackID],
                    localVersion: local.items[fallbackID]?.current,
                    remoteVersion: remote.items[fallbackID]?.current,
                    reason: .revisionRollback
                )
            }
            return DriveMergeResult(catalog: remote, conflicts: sortedConflicts())
        }

        for id in base.items.keys {
            if remote.items[id] == nil {
                record(id: id, reason: .deletedOnRemote)
            } else if local.items[id] == nil {
                record(id: id, reason: .deletedLocally)
            }
        }

        var result = remote
        var edits = Set<UUID>()
        for (id, item) in local.items where base.items[id] != item {
            if conflicts[id] != nil { continue }
            if remote.items[id] == base.items[id] || remote.items[id] == item {
                result.items[id] = item
                edits.insert(id)
            } else {
                record(id: id, localItem: item, remoteItem: remote.items[id], baseItem: base.items[id], reason: .divergentEdit)
            }
        }

        // Detect sibling name collisions introduced by merging local edits into remote.
        struct SiblingKey: Hashable {
            let parent: UUID?
            let nameKey: String
        }
        var siblings = [SiblingKey: [DriveItem]]()
        for item in result.items.values where item.trashedAt == nil {
            let key = SiblingKey(parent: item.parent, nameKey: DriveFormat.nameKey(item.name))
            siblings[key, default: []].append(item)
        }
        for group in siblings.values where group.count > 1 {
            let remoteSibling = group.first { !edits.contains($0.id) }
            let localColliders = group.filter { edits.contains($0.id) }
            let targets = localColliders.isEmpty ? group : localColliders
            for collider in targets {
                record(id: collider.id, localItem: local.items[collider.id] ?? collider,
                       remoteItem: remoteSibling, baseItem: base.items[collider.id], reason: .duplicateName)
            }
        }

        // Detect invalid folder hierarchy (cycles or missing/non-folder ancestors).
        for item in result.items.values {
            var parent = item.parent
            var seen = Set([item.id])
            while let parentID = parent {
                guard let ancestor = result.items[parentID], ancestor.isFolder, seen.insert(parentID).inserted else {
                    record(id: item.id, reason: .invalidLocation)
                    break
                }
                guard seen.count <= DriveFormat.maximumDepth else {
                    throw DriveError.tooLarge
                }
                parent = ancestor.parent
            }
        }

        // Detect trash-state mismatches (e.g. folder trashed on one side while child edited on the other).
        for (id, item) in result.items where edits.contains(id) || remote.items[id] != base.items[id] {
            let branch = edits.contains(id) ? local : remote
            if result.isTrashed(item) != branch.isTrashed(item) {
                record(id: id, reason: .trashMismatch)
            }
        }

        let resolvedConflicts = sortedConflicts()
        if resolvedConflicts.isEmpty {
            try result.validate()
        }
        return DriveMergeResult(catalog: result, conflicts: resolvedConflicts)
    }

    /// Apply per-file user conflict resolutions on top of a clean three-way merge
    /// without duplicating untouched files or discarding version history.
    static func resolveMerge(base: Self, local: Self, remote: Self,
                             resolutions: [UUID: DriveConflictResolution]) throws -> Self {
        let merged = try Self.merge(base: base, local: local, remote: remote)
        if !merged.hasConflicts { return merged.catalog }

        var result = remote
        let conflictIDs = Set(merged.conflicts.map(\.id))

        // First apply all non-conflicting local edits.
        for (id, item) in local.items where base.items[id] != item && !conflictIDs.contains(id) {
            if remote.items[id] == base.items[id] || remote.items[id] == item {
                result.items[id] = item
            }
        }

        func validParent(_ candidate: UUID?, in catalog: DriveCatalog) -> UUID? {
            guard let candidate, let folder = catalog.items[candidate], folder.isFolder, !catalog.isTrashed(folder) else {
                return nil
            }
            return candidate
        }

        for conflict in merged.conflicts {
            let decision = resolutions[conflict.id] ?? .keepBoth
            switch decision {
            case .keepRemote:
                if let remoteItem = remote.items[conflict.id] {
                    result.items[conflict.id] = remoteItem
                } else {
                    result.items.removeValue(forKey: conflict.id)
                }

            case .keepLocal:
                if var localItem = local.items[conflict.id] {
                    localItem.parent = validParent(localItem.parent, in: result)
                    if !localItem.isFolder, let remoteItem = remote.items[conflict.id], !remoteItem.isFolder {
                        let remoteIDs = Set(remoteItem.versions.map(\.id))
                        let localOnly = localItem.versions.filter { !remoteIDs.contains($0.id) }
                        if !remoteItem.versions.isEmpty && !localOnly.isEmpty {
                            localItem.versions = remoteItem.versions + localOnly
                        }
                    }
                    if localItem.trashedAt == nil {
                        let key = DriveFormat.nameKey(localItem.name)
                        if let collider = result.items.values.first(where: {
                            $0.id != localItem.id && $0.parent == localItem.parent && $0.trashedAt == nil &&
                                DriveFormat.nameKey($0.name) == key
                        }) {
                            var renamed = collider
                            renamed.name = try result.uniqueName(collider.name, in: collider.parent, ignoring: collider.id)
                            result.items[renamed.id] = renamed
                        }
                    }
                    result.items[localItem.id] = localItem
                } else {
                    result.items.removeValue(forKey: conflict.id)
                }

            case .keepBoth:
                if let remoteItem = remote.items[conflict.id] {
                    result.items[conflict.id] = remoteItem
                }
                if let localItem = local.items[conflict.id] {
                    let targetParent = validParent(localItem.parent, in: result)
                    let unique = try result.uniqueName(localItem.name, in: targetParent)
                    var copy = DriveItem(parent: targetParent, name: unique, kind: localItem.kind,
                                         date: localItem.created, versions: localItem.versions)
                    copy.starred = localItem.starred
                    copy.modified = localItem.modified
                    try result.insert(copy)
                }
            }
        }

        // Repair any active item whose parent became missing or trashed after resolution.
        for id in Array(result.items.keys) {
            guard var item = result.items[id], item.trashedAt == nil else { continue }
            if let parent = item.parent, validParent(parent, in: result) == nil {
                item.parent = nil
                item.name = try result.uniqueName(item.name, in: nil, ignoring: item.id)
                result.items[id] = item
            }
        }

        try result.validate()
        return result
    }

    var byteCount: Int64 { items.values.reduce(0) { $0 + ($1.current?.size ?? 0) } }

    func blockSizes() throws -> [String: Int] {
        var sizes: [String: Int] = [:]
        for item in items.values {
            for version in item.versions {
                for (i, key) in version.blocks.enumerated() {
                    let size = version.sizeOfBlock(at: i)
                    if let prior = sizes.updateValue(size, forKey: key), prior != size { throw DriveError.invalidData }
                }
            }
        }
        return sizes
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
                count += version.blocks.count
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
        _ = try blockSizes()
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

    mutating func addVersion(_ version: DriveVersion, to id: UUID) throws {
        guard var item = items[id], !item.isFolder, !isTrashed(item) else { throw DriveError.missing }
        try version.validate()
        item.versions.append(version)
        item.modified = version.date
        items[id] = item
    }

    mutating func restoreVersion(_ versionID: UUID, of id: UUID) throws {
        guard let old = items[id]?.versions.first(where: { $0.id == versionID }) else { throw DriveError.missing }
        try addVersion(DriveVersion(size: old.size, blocks: old.blocks), to: id)
    }
}
