import CryptoKit
import Foundation
import UniformTypeIdentifiers

public enum DriveError: LocalizedError, Equatable {
    case invalidName, duplicateName, missing, invalidLocation, invalidData, invalidBlock
    case conflict, readOnly, notConfigured, wrongPolicy, offline, accountChanged, groupAuthorityRequired
    case tooLarge, unsupportedFile, fileChanged, cannotWrite, invalidArchive, invalidCode
    case unsupportedArchive, noSelection, unsupportedServer, disconnected
    case offlineConflict, syncInProgress, pendingChanges, invalidReaders, unconfirmedShare
    case vaultLocked, vaultMissing, rolledBack, storageFull, uploadPermissionMissing
    /// The account server takes no more requests until then.
    case paused(until: Date)
    case expansionLimitExceeded, previewTooLarge
    case insufficientDiskSpace(required: Int64, available: Int64)
    case sharingIdentityRequired
    case recipientSharingNotEnabled(did: String)
    case sharingKeyChanged(did: String)
    case tooManyEditors
    case folderKeyOmitted
    case memberRemovalIncomplete
    case quarantineFailed(path: String, reason: String)
    case previewFormatNotAllowed(fileName: String, format: String)

    public var errorDescription: String? {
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
        case .groupAuthorityRequired: "Creating a Team Shared Drive for this group requires signing into the group authority account in ATProtoDrive."
        case .tooLarge: "This operation exceeds Drive’s file, folder depth or index limits."
        case .unsupportedFile: "Select ordinary files or folders. Remove links, aliases, packages and special files before importing."
        case .fileChanged: "A file changed while it was being read. Try importing it again."
        case .cannotWrite: "Choose a writable destination with a new name and enough free space."
        case .invalidArchive: "The backup is incomplete, damaged or uses a different recovery code."
        case .invalidCode: "That recovery code doesn’t match. Use the one saved from ATProtoDrive for this exact drive or backup. Codes for another account or for Catbird chat won’t work."
        case .unsupportedArchive: "Choose an ATProtoDrive encrypted backup in a supported format."
        case .noSelection: "Select a file or folder first."
        case .unsupportedServer: "Your account server could not complete this Space request. My Drive requires an AT Protocol Spaces host (#atproto_space_host and #atproto_kem) and Space permissions."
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
        case .expansionLimitExceeded: "This export exceeds Drive’s expanded size or deduplication safety limits. Nothing was written."
        case .previewTooLarge: "This file is too large for Quick Look preview. Save it to Finder to open it."
        case .insufficientDiskSpace(let required, let available):
            "Not enough free space at the destination. At least \(ByteCountFormatter.string(fromByteCount: required, countStyle: .file)) is required, but only \(ByteCountFormatter.string(fromByteCount: available, countStyle: .file)) is available."
        case .sharingIdentityRequired:
            "Enable your Labyrinth sharing identity before creating or joining encrypted shared folders."
        case .recipientSharingNotEnabled(let did):
            "\(did) has not enabled ATProtoDrive sharing yet. Ask them to turn on sharing in ATProtoDrive, or use Share a Copy for a static snapshot."
        case .sharingKeyChanged(let did):
            "The sharing key for \(did) has changed since you last shared with them. Verify their safety number and confirm the new key before sharing."
        case .tooManyEditors:
            "A shared folder supports at most 20 editors and 100 members total."
        case .folderKeyOmitted:
            "Another editor has seen a newer folder key than the host returned. Drive stopped writing to protect your files."
        case .memberRemovalIncomplete:
            "Some files from the removed editor could not be copied yet. Drive will retry automatically."
        case .quarantineFailed(let path, let reason):
            "Could not apply macOS quarantine protection to \(URL(fileURLWithPath: path).lastPathComponent): \(reason)."
        case .previewFormatNotAllowed(let fileName, let format):
            "“\(fileName)” (\(format)) cannot be previewed inline. Save a quarantined copy to Finder to open it safely."
        }
    }

    public static func time(_ date: Date) -> String {
        date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }
}

public enum DriveFormat {
    public static let blockSize = 384 * 1024
    public static let maximumIndexBytes = 32 * 1024 * 1024
    public static let maximumItems = 100_000
    public static let maximumDepth = 128
    public static let maximumBlocks = 400_000
    public static let maximumExpandedBytes: Int64 = 16 * 1024 * 1024 * 1024
    public static let expansionBaselineBytes: Int64 = 64 * 1024 * 1024
    public static let maximumExpansionFactor: Int64 = 16
    public static let exportFreeSpaceHeadroomBytes: Int64 = 256 * 1024 * 1024
    public static let maximumQuickLookBytes: Int64 = 256 * 1024 * 1024

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func isDigest(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func validate(name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.utf8.count <= 255, name != ".", name != "..",
              !name.contains("/"), !name.contains(":"),
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw DriveError.invalidName }
    }

    public static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

public struct DriveVersion: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let size: Int64
    /// Nil when the storage keeps the list. Ask it with `blocks(of:)`. An empty file always has an empty list.
    public let blocks: [String]?
    /// A version with the same contents, for storage that can reuse them. Not part of equality or hashing.
    public let copyOf: UUID?

    public init(id: UUID = UUID(), date: Date = Date(), size: Int64, blocks: [String]?, copyOf: UUID? = nil) {
        self.id = id
        self.date = date
        self.size = size
        self.blocks = size == 0 ? blocks ?? [] : blocks
        self.copyOf = copyOf
    }

    private enum CodingKeys: CodingKey { case id, date, size, blocks, copyOf }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try fields.decode(UUID.self, forKey: .id), date: try fields.decode(Date.self, forKey: .date),
                  size: try fields.decode(Int64.self, forKey: .size),
                  blocks: try fields.decodeIfPresent([String].self, forKey: .blocks),
                  copyOf: try fields.decodeIfPresent(UUID.self, forKey: .copyOf))
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.date == b.date && a.size == b.size && a.blocks == b.blocks
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(date)
        hasher.combine(size)
        hasher.combine(blocks)
    }

    public var blockCount: Int {
        guard size > 0 else { return 0 }
        return Int((size - 1) / Int64(DriveFormat.blockSize)) + 1
    }

    public func validate() throws {
        guard size >= 0, blockCount <= DriveFormat.maximumBlocks else { throw DriveError.invalidData }
        let (capacity, overflow) = Int64(blockCount).multipliedReportingOverflow(by: Int64(DriveFormat.blockSize))
        guard !overflow, size <= capacity, blockCount == 0 || size > capacity - Int64(DriveFormat.blockSize) else {
            throw DriveError.invalidData
        }
        if let blocks { try validate(list: blocks) }
    }

    public func validate(list: [String]) throws {
        guard list.count == blockCount, list.allSatisfy(DriveFormat.isDigest) else { throw DriveError.invalidData }
    }

    public func sizeOfBlock(at index: Int) -> Int {
        min(DriveFormat.blockSize, Int(size) - index * DriveFormat.blockSize)
    }

    public func block(_ key: String, at index: Int) -> DriveBlock {
        DriveBlock(key: key, size: sizeOfBlock(at: index), version: self, index: index)
    }
}

/// One part of a version. Hash-addressed storage needs only the key. Storage
/// that seals each version separately finds the part by version and index.
public struct DriveBlock: Sendable {
    public let key: String
    public let size: Int
    public let version: DriveVersion
    public let index: Int

    public init(key: String, size: Int, version: DriveVersion, index: Int) {
        self.key = key
        self.size = size
        self.version = version
        self.index = index
    }
}

public struct DriveItem: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case file, folder, shared }

    public let id: UUID
    public var parent: UUID?
    public var name: String
    public let kind: Kind
    public let created: Date
    public var modified: Date
    public var starred: Bool
    public var trashedAt: Date?
    public var versions: [DriveVersion]
    public var sharedMount: DriveSharedMount?

    public init(id: UUID = UUID(), parent: UUID? = nil, name: String, kind: Kind,
                date: Date = Date(), versions: [DriveVersion] = [], sharedMount: DriveSharedMount? = nil) {
        self.id = id
        self.parent = parent
        self.name = name
        self.kind = kind
        self.created = date
        self.modified = date
        self.starred = false
        self.versions = versions
        self.sharedMount = sharedMount
    }

    /// Pending restores from older clients can point to other pending restores. Resolve each
    /// link once, within its file. A source outside this history may still have a cached list.
    public func resolvingCopySources() throws -> Self {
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

    public var isFolder: Bool { kind == .folder || kind == .shared }
    public var isSharedFolder: Bool { kind == .shared }
    public var current: DriveVersion? { versions.last }
    public var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    public var contentType: UTType {
        isFolder ? .folder : (UTType(filenameExtension: fileExtension) ?? .data)
    }

    public var typeLabel: String {
        if kind == .shared { return "Shared Folder" }
        if isFolder { return "Folder" }
        if contentType == .data || contentType.isDynamic { return fileExtension.isEmpty ? "File" : "\(fileExtension.uppercased()) file" }
        return contentType.localizedDescription ?? "File"
    }
}

public enum DriveConflictReason: String, Codable, Hashable, Sendable {
    case concurrentEdit
    case nameCollision
    case invalidLocation
    case trashVersusEdit

    public var label: String {
        switch self {
        case .concurrentEdit: "Edited on both this Mac and the server"
        case .nameCollision: "Same name used on this Mac and the server"
        case .invalidLocation: "Folder location changed incompatibly"
        case .trashVersusEdit: "Moved to Trash on one side and edited on the other"
        }
    }
}

public enum DriveConflictResolution: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case keepLocal
    case keepRemote
    case keepBoth

    public var id: Self { self }

    public var label: String {
        switch self {
        case .keepLocal: "Keep Local"
        case .keepRemote: "Keep Remote"
        case .keepBoth: "Keep Both"
        }
    }
}

public struct DriveConflictItem: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let relativePath: String
    public let reason: DriveConflictReason
    public let localItem: DriveItem?
    public let remoteItem: DriveItem?

    public init(
        id: UUID,
        relativePath: String,
        reason: DriveConflictReason,
        localItem: DriveItem?,
        remoteItem: DriveItem?
    ) {
        self.id = id
        self.relativePath = relativePath
        self.reason = reason
        self.localItem = localItem
        self.remoteItem = remoteItem
    }

    public var displayItem: DriveItem? { localItem ?? remoteItem }
    public var localVersion: DriveVersion? { localItem?.current }
    public var remoteVersion: DriveVersion? { remoteItem?.current }

    public var displayName: String {
        localItem?.name ?? remoteItem?.name ?? id.uuidString
    }

    public var localModified: Date? {
        localItem?.current?.date ?? localItem?.modified
    }

    public var remoteModified: Date? {
        remoteItem?.current?.date ?? remoteItem?.modified
    }

    public var localSize: Int64? {
        localItem?.isFolder == true ? nil : localItem?.current?.size
    }

    public var remoteSize: Int64? {
        remoteItem?.isFolder == true ? nil : remoteItem?.current?.size
    }

    public var isFolder: Bool {
        localItem?.isFolder ?? remoteItem?.isFolder ?? false
    }

    /// Returns item IDs present in `catalog` that represent this conflict for Finder badging:
    /// the item itself when present, or the colliding remote sibling / parent folder when
    /// a newly created local item could not be placed into `catalog`.
    public func catalogConflictIDs(in catalog: DriveCatalog) -> Set<UUID> {
        var ids = Set<UUID>()
        if catalog.items[id] != nil {
            ids.insert(id)
        } else {
            if let remoteID = remoteItem?.id, catalog.items[remoteID] != nil {
                ids.insert(remoteID)
            }
            if let parentID = localItem?.parent, catalog.items[parentID] != nil {
                ids.insert(parentID)
            }
        }
        return ids
    }
}

public struct DriveMergeResult: Equatable, Sendable {
    public let catalog: DriveCatalog
    public let conflicts: [DriveConflictItem]

    public init(catalog: DriveCatalog, conflicts: [DriveConflictItem]) {
        self.catalog = catalog
        self.conflicts = conflicts
    }

    public var hasConflicts: Bool { !conflicts.isEmpty }
    public var conflictItemIDs: Set<UUID> { Set(conflicts.map(\.id)) }
}

/// A validated, immutable-on-disk snapshot. UUIDs are identities, never path components supplied by a server.
public struct DriveCatalog: Codable, Equatable, Sendable {
    private let schema: Int
    public private(set) var revision: Int
    public private(set) var items: [UUID: DriveItem]

    public init() {
        schema = 1
        revision = 0
        items = [:]
    }

    /// Not checked. Call `validate()` before showing or saving it.
    public init(revision: Int, items: [UUID: DriveItem]) {
        schema = 1
        self.revision = revision
        self.items = items
    }

    private enum CodingKeys: CodingKey { case schema, revision, items }

    public init(from decoder: Decoder) throws {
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

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(schema, forKey: .schema)
        try fields.encode(revision, forKey: .revision)
        try fields.encode(items.values.sorted { $0.id.uuidString < $1.id.uuidString }, forKey: .items)
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
        let catalog: Self
        do { catalog = try JSONDecoder().decode(Self.self, from: bytes) }
        catch DriveError.expansionLimitExceeded { throw DriveError.expansionLimitExceeded }
        catch { throw DriveError.invalidData }
        guard catalog.isListed else { throw DriveError.invalidData }
        return catalog
    }

    /// The local library, format 1 and 2 drives, and backups all promise a block list for every version.
    public func encoded() throws -> Data {
        guard isListed else { throw DriveError.invalidData }
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(withoutHints())
        guard bytes.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
        return bytes
    }

    public func nextRevision() throws -> DriveCatalog {
        var copy = self
        guard revision < 999_999_999_999 else { throw DriveError.tooLarge }
        copy.revision += 1
        return copy
    }

    /// Offline edits have an independent local sequence. A successful merge
    /// always publishes against the server's currently observed revision.
    public func atRevision(_ number: Int) -> DriveCatalog {
        var copy = self
        copy.revision = number
        return copy
    }

    /// Resolve independent edits by stable item ID. Ambiguous changes need a
    /// user decision, including a rename collision or moving a folder to Trash
    /// while another device edits one of its children.
    public static func merge(base: Self, local: Self, remote: Self) throws -> Self {
        let result = try mergeWithConflicts(base: base, local: local, remote: remote)
        guard !result.hasConflicts else { throw DriveError.offlineConflict }
        return result.catalog
    }

    /// Merge all non-conflicting local edits onto `remote` while isolating
    /// colliding items into typed `DriveConflictItem` records. Throws
    /// `DriveError.offlineConflict` only on catalog-level integrity violations
    /// (such as server rollback or missing base items).
    public static func mergeWithConflicts(base: Self, local: Self, remote: Self) throws -> DriveMergeResult {
        guard remote.revision >= base.revision,
              remote.revision != base.revision || remote.items == base.items,
              base.items.keys.allSatisfy({ local.items[$0] != nil && remote.items[$0] != nil }) else {
            throw DriveError.offlineConflict
        }
        var result = remote
        var appliedLocalIDs = Set<UUID>()
        var conflictsByID: [UUID: DriveConflictItem] = [:]

        func pathFor(localItem: DriveItem?, remoteItem: DriveItem?) -> String {
            if let localItem { return local.relativePath(of: localItem) }
            if let remoteItem { return remote.relativePath(of: remoteItem) }
            return ""
        }

        func recordConflict(
            id: UUID,
            reason: DriveConflictReason,
            localItem: DriveItem?,
            remoteItem: DriveItem?
        ) {
            if conflictsByID[id] == nil {
                conflictsByID[id] = DriveConflictItem(
                    id: id,
                    relativePath: pathFor(localItem: localItem, remoteItem: remoteItem),
                    reason: reason,
                    localItem: localItem,
                    remoteItem: remoteItem
                )
            }
        }

        // Phase 1: Apply locally modified/created items whose UUID was not changed differently on remote.
        let localChangedIDs = local.items.keys
            .filter { base.items[$0] != local.items[$0] }
            .sorted { $0.uuidString < $1.uuidString }

        for id in localChangedIDs {
            guard let localItem = local.items[id] else { continue }
            let baseItem = base.items[id]
            let remoteItem = remote.items[id]

            if remoteItem == localItem {
                continue
            }
            if remoteItem != baseItem {
                let reason: DriveConflictReason = ((localItem.trashedAt != nil) != (remoteItem?.trashedAt != nil))
                    ? .trashVersusEdit
                    : .concurrentEdit
                recordConflict(id: id, reason: reason, localItem: localItem, remoteItem: remoteItem)
                continue
            }
            result.items[id] = localItem
            appliedLocalIDs.insert(id)
        }

        // Phase 2: Iteratively isolate any applied local items that introduce invalid locations,
        // trash-versus-edit mismatches, or active sibling name collisions.
        var changed = true
        while changed {
            changed = false

            // 2a. Invalid locations: missing parent, non-folder parent, cycles, or excessive depth.
            for id in appliedLocalIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                guard let item = result.items[id] else {
                    appliedLocalIDs.remove(id)
                    continue
                }
                var parent = item.parent
                var seen = Set([id])
                var invalid = false
                while let parentID = parent {
                    guard let ancestor = result.items[parentID],
                          ancestor.isFolder,
                          seen.insert(parentID).inserted,
                          seen.count <= DriveFormat.maximumDepth else {
                        invalid = true
                        break
                    }
                    parent = ancestor.parent
                }
                if invalid {
                    result.items[id] = remote.items[id]
                    appliedLocalIDs.remove(id)
                    recordConflict(
                        id: id,
                        reason: .invalidLocation,
                        localItem: local.items[id],
                        remoteItem: remote.items[id]
                    )
                    changed = true
                }
            }
            if changed { continue }

            // 2b. Trash-versus-edit: an item edited on one side must not change trashed state via the other side.
            let touchedIDs = result.items.keys
                .filter { appliedLocalIDs.contains($0) || remote.items[$0] != base.items[$0] }
                .sorted { $0.uuidString < $1.uuidString }

            for id in touchedIDs {
                guard let item = result.items[id] else { continue }
                let isLocalEdit = appliedLocalIDs.contains(id)
                let branch = isLocalEdit ? local : remote
                guard result.isTrashed(item) != branch.isTrashed(item) else { continue }

                if isLocalEdit {
                    result.items[id] = remote.items[id]
                    appliedLocalIDs.remove(id)
                    recordConflict(
                        id: id,
                        reason: .trashVersusEdit,
                        localItem: local.items[id],
                        remoteItem: remote.items[id]
                    )
                    changed = true
                } else {
                    // Remote edited/created `item` inside a folder that local trashed.
                    let trashedAncestors = result.ancestors(of: item)
                        .filter { appliedLocalIDs.contains($0.id) && $0.trashedAt != nil }
                    for ancestor in trashedAncestors {
                        result.items[ancestor.id] = remote.items[ancestor.id]
                        appliedLocalIDs.remove(ancestor.id)
                        recordConflict(
                            id: ancestor.id,
                            reason: .trashVersusEdit,
                            localItem: local.items[ancestor.id],
                            remoteItem: remote.items[ancestor.id]
                        )
                        changed = true
                    }
                }
            }
            if changed { continue }

            // 2c. Name collisions: duplicate active sibling names (case/Unicode folded).
            var buckets: [UUID?: [String: [DriveItem]]] = [:]
            for item in result.items.values where item.trashedAt == nil {
                buckets[item.parent, default: [:]][DriveFormat.nameKey(item.name), default: []].append(item)
            }
            for (_, byName) in buckets {
                for (_, siblings) in byName where siblings.count > 1 {
                    let remoteSibling = siblings
                        .filter { !appliedLocalIDs.contains($0.id) }
                        .min { $0.id.uuidString < $1.id.uuidString }
                    let localSiblings = siblings
                        .filter { appliedLocalIDs.contains($0.id) }
                        .sorted { $0.id.uuidString < $1.id.uuidString }
                    for colliding in localSiblings {
                        result.items[colliding.id] = remote.items[colliding.id]
                        appliedLocalIDs.remove(colliding.id)
                        recordConflict(
                            id: colliding.id,
                            reason: .nameCollision,
                            localItem: local.items[colliding.id],
                            remoteItem: remote.items[colliding.id] ?? remoteSibling
                        )
                        changed = true
                    }
                }
            }
        }

        try result.validate()

        let sortedConflicts = conflictsByID.values.sorted { lhs, rhs in
            let order = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
        return DriveMergeResult(catalog: result, conflicts: sortedConflicts)
    }

    public var byteCount: Int64 { items.values.reduce(0) { $0 + ($1.current?.size ?? 0) } }

    public var isListed: Bool { items.values.allSatisfy { $0.versions.allSatisfy { $0.blocks != nil } } }

    /// Every distinct block. Throws when the storage keeps some of the lists.
    public func blocks() throws -> [String: DriveBlock] {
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

    public func mapVersions(_ change: (DriveVersion) throws -> DriveVersion) rethrows -> DriveCatalog {
        var copy = self
        for (id, item) in items where !item.versions.isEmpty {
            copy.items[id]?.versions = try item.versions.map(change)
        }
        return copy
    }

    public func resolvingCopySources() throws -> Self {
        var result = self
        result.items = try items.mapValues { try $0.resolvingCopySources() }
        return result
    }

    public func unlisted() -> DriveCatalog {
        mapVersions { DriveVersion(id: $0.id, date: $0.date, size: $0.size, blocks: nil, copyOf: $0.copyOf) }
    }

    private func withoutHints() -> DriveCatalog {
        guard items.values.contains(where: { $0.versions.contains { $0.copyOf != nil } }) else { return self }
        return mapVersions { DriveVersion(id: $0.id, date: $0.date, size: $0.size, blocks: $0.blocks) }
    }

    public struct ExpansionBudget: Equatable, Sendable {
        public let uniqueBytes: Int64
        public let expandedBytes: Int64

        public init(uniqueBytes: Int64, expandedBytes: Int64) {
            self.uniqueBytes = uniqueBytes
            self.expandedBytes = expandedBytes
        }
    }

    public func validateExpansion(
        maximumExpandedBytes: Int64 = DriveFormat.maximumExpandedBytes,
        expansionBaselineBytes: Int64 = DriveFormat.expansionBaselineBytes,
        maximumExpansionFactor: Int64 = DriveFormat.maximumExpansionFactor
    ) throws -> ExpansionBudget {
        var expandedBytes: Int64 = 0
        var uniqueBytes: Int64 = 0
        var seenBlocks = Set<String>()
        for item in items.values where !isTrashed(item) {
            guard let version = item.current else { continue }
            let (nextExpanded, expandedOverflow) = expandedBytes.addingReportingOverflow(version.size)
            guard !expandedOverflow else { throw DriveError.expansionLimitExceeded }
            expandedBytes = nextExpanded
            if let blocks = version.blocks {
                for (index, key) in blocks.enumerated() where seenBlocks.insert(key).inserted {
                    let blockLength = Int64(version.sizeOfBlock(at: index))
                    let (nextUnique, uniqueOverflow) = uniqueBytes.addingReportingOverflow(blockLength)
                    guard !uniqueOverflow else { throw DriveError.expansionLimitExceeded }
                    uniqueBytes = nextUnique
                }
            } else {
                let (nextUnique, uniqueOverflow) = uniqueBytes.addingReportingOverflow(version.size)
                guard !uniqueOverflow else { throw DriveError.expansionLimitExceeded }
                uniqueBytes = nextUnique
            }
        }
        guard expandedBytes <= maximumExpandedBytes else { throw DriveError.expansionLimitExceeded }
        let (scaledUnique, scaleOverflow) = uniqueBytes.multipliedReportingOverflow(by: maximumExpansionFactor)
        let allowedByRatio = scaleOverflow ? Int64.max : max(expansionBaselineBytes, scaledUnique)
        guard expandedBytes <= allowedByRatio else { throw DriveError.expansionLimitExceeded }
        return ExpansionBudget(uniqueBytes: uniqueBytes, expandedBytes: expandedBytes)
    }

    public func validate() throws {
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
        _ = try validateExpansion()
    }

    public func ancestors(of item: DriveItem) -> [DriveItem] {
        var chain = [DriveItem]()
        var next = item.parent
        while let id = next, let ancestor = items[id], chain.count < DriveFormat.maximumDepth {
            chain.append(ancestor)
            next = ancestor.parent
        }
        return chain.reversed()
    }

    public func relativePath(of item: DriveItem) -> String {
        (ancestors(of: item).map(\.name) + [item.name]).joined(separator: "/")
    }

    public func isTrashed(_ item: DriveItem) -> Bool {
        item.trashedAt != nil || ancestors(of: item).contains { $0.trashedAt != nil }
    }

    public func folder(_ id: UUID?) throws -> DriveItem? {
        guard let id else { return nil }
        guard let item = items[id], item.isFolder, !isTrashed(item) else { throw DriveError.invalidLocation }
        return item
    }

    /// A leading slash means this catalog's root. Resolve only when submitted,
    /// using the same case and Unicode rules as folder creation.
    public func resolveFolder(_ path: String, from current: UUID?) throws -> UUID? {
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

    public func roots(of selection: Set<UUID>) throws -> [DriveItem] {
        guard !selection.isEmpty else { throw DriveError.noSelection }
        return try selection.compactMap { id in
            guard let item = items[id] else { throw DriveError.missing }
            return ancestors(of: item).contains(where: { selection.contains($0.id) }) ? nil : item
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public func occupiedNames(in parent: UUID?, ignoring: UUID? = nil) -> Set<String> {
        Set(items.values.lazy.filter {
            $0.parent == parent && $0.trashedAt == nil && $0.id != ignoring
        }.map { DriveFormat.nameKey($0.name) })
    }

    public func uniqueName(_ original: String, in parent: UUID?, ignoring: UUID? = nil) throws -> String {
        try DriveFormat.validate(name: original)
        return try Self.uniqueName(original, excluding: occupiedNames(in: parent, ignoring: ignoring))
    }

    public func conflictedCopyName(for original: String, in parent: UUID?) throws -> String {
        try DriveFormat.validate(name: original)
        let ext = (original as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let stem = (original as NSString).deletingPathExtension
        let tag = " (Conflicted Copy)"
        let preserveExtension = stem.prefix(1).utf8.count + tag.utf8.count + suffix.utf8.count <= 255
        let ending = tag + (preserveExtension ? suffix : "")
        var base = preserveExtension ? stem : original
        while !base.isEmpty && base.utf8.count + ending.utf8.count > 255 { base.removeLast() }
        let candidate = (base.isEmpty ? "Conflicted Copy" : base) + ending
        return try uniqueName(candidate, in: parent)
    }

    public static func uniqueName(_ original: String, excluding names: Set<String>) throws -> String {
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

    public mutating func insert(_ item: DriveItem) throws {
        try DriveFormat.validate(name: item.name)
        guard items[item.id] == nil else { throw DriveError.invalidData }
        guard items.count < DriveFormat.maximumItems else { throw DriveError.tooLarge }
        items[item.id] = item
    }

    public mutating func upsert(_ item: DriveItem) throws {
        try DriveFormat.validate(name: item.name)
        if items[item.id] == nil {
            guard items.count < DriveFormat.maximumItems else { throw DriveError.tooLarge }
        }
        items[item.id] = item
    }

    public mutating func createFolder(named name: String, parent: UUID?) throws -> UUID {
        _ = try folder(parent)
        guard try uniqueName(name, in: parent) == name else { throw DriveError.duplicateName }
        let item = DriveItem(parent: parent, name: name, kind: .folder)
        try insert(item)
        return item.id
    }

    public mutating func rename(_ id: UUID, to name: String) throws {
        guard var item = items[id], !isTrashed(item) else { throw DriveError.missing }
        guard try uniqueName(name, in: item.parent, ignoring: id) == name else { throw DriveError.duplicateName }
        item.name = name
        item.modified = Date()
        items[id] = item
    }

    /// Duplicate each selected subtree once, beside its source. Search results
    /// can span parents, so neither the destination nor the name pool is shared.
    public mutating func duplicateBesideOriginals(_ selection: Set<UUID>) throws -> Set<UUID> {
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

    public mutating func move(_ selection: Set<UUID>, into destination: UUID?) throws {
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
    public mutating func relocate(_ id: UUID, to destination: UUID?, named newName: String, modified: Date = Date()) throws {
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
    public mutating func restoreFromTrash(_ id: UUID, to destination: UUID?, named newName: String? = nil, modified: Date = Date()) throws {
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

    public mutating func updateModified(_ id: UUID, to date: Date) throws {
        guard var item = items[id] else { throw DriveError.missing }
        item.modified = date
        items[id] = item
    }

    public mutating func renameTrashed(_ id: UUID, to name: String, modified: Date) throws {
        guard var item = items[id], item.trashedAt != nil else { throw DriveError.missing }
        try DriveFormat.validate(name: name)
        item.name = name
        item.modified = modified
        items[id] = item
    }

    public mutating func star(_ selection: Set<UUID>, value: Bool) throws {
        for id in selection {
            guard let item = items[id], !isTrashed(item) else { throw DriveError.missing }
            items[id]?.starred = value
        }
    }

    public mutating func trash(_ selection: Set<UUID>) throws {
        for item in try roots(of: selection) {
            guard !isTrashed(item) else { throw DriveError.missing }
            items[item.id]?.trashedAt = Date()
        }
    }

    public mutating func restore(_ selection: Set<UUID>) throws {
        for var item in try roots(of: selection) {
            guard item.trashedAt != nil else { throw DriveError.missing }
            if ancestors(of: item).contains(where: { $0.trashedAt != nil }) { item.parent = nil }
            item.name = try uniqueName(item.name, in: item.parent)
            item.trashedAt = nil
            items[item.id] = item
        }
    }

    /// Only items in Trash, with everything inside them.
    public mutating func deletePermanently(_ selection: Set<UUID>) throws {
        guard try roots(of: selection).allSatisfy(isTrashed) else { throw DriveError.missing }
        items = items.filter { id, item in
            !selection.contains(id) && !ancestors(of: item).contains { selection.contains($0.id) }
        }
    }

    /// Never the current version.
    public mutating func removeVersions(_ versions: Set<UUID>, of id: UUID) throws {
        guard let item = items[id], versions.isSubset(of: item.versions.map(\.id)) else { throw DriveError.missing }
        guard let current = item.current, !versions.contains(current.id) else { throw DriveError.invalidData }
        items[id]?.versions.removeAll { versions.contains($0.id) }
    }

    /// Leaves every file its current version. Returns the number removed.
    public mutating func removeVersions(before date: Date) -> Int {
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

    public mutating func addVersion(_ version: DriveVersion, to id: UUID) throws {
        guard var item = items[id], !item.isFolder, !isTrashed(item) else { throw DriveError.missing }
        try version.validate()
        item.versions.append(version)
        item.modified = version.date
        items[id] = item
    }

    public mutating func restoreVersion(_ versionID: UUID, of id: UUID) throws {
        guard let old = try items[id]?.resolvingCopySources().versions.first(where: { $0.id == versionID }) else {
            throw DriveError.missing
        }
        // An offline restore may still have no block list of its own. Keep the source the server knows.
        let source = old.blocks == nil ? (old.copyOf ?? old.id) : nil
        try addVersion(DriveVersion(size: old.size, blocks: old.blocks, copyOf: source), to: id)
    }

    /// Permanently remove all trashed items and descendants of trashed folders.
    @discardableResult
    public mutating func emptyTrash() throws -> Int {
        let trashedIDs = Set(items.values.filter { isTrashed($0) }.map(\.id))
        guard !trashedIDs.isEmpty else { return 0 }
        var result = self
        for id in trashedIDs {
            result.items.removeValue(forKey: id)
        }
        try result.validate()
        self = result
        return trashedIDs.count
    }

    /// Permanently drop earlier versions of active files, keeping each file's current version.
    @discardableResult
    public mutating func prunePreviousVersions() throws -> Int {
        var result = self
        var pruned = 0
        for (id, var item) in result.items where !item.isFolder && !isTrashed(item) && item.versions.count > 1 {
            guard let current = item.current else { continue }
            pruned += item.versions.count - 1
            item.versions = [current]
            result.items[id] = item
        }
        guard pruned > 0 else { return 0 }
        try result.validate()
        self = result
        return pruned
    }

    /// Duplicate each selected subtree into an active destination folder,
    /// choosing non-colliding names in the destination while preserving descendants.
    public mutating func pasteCopies(of selection: Set<UUID>, into destination: UUID?) throws -> Set<UUID> {
        let parentFolder = try folder(destination)
        let sources = try roots(of: selection)
        guard !sources.contains(where: isTrashed) else { throw DriveError.missing }
        if let parentFolder,
           selection.contains(parentFolder.id) || ancestors(of: parentFolder).contains(where: { selection.contains($0.id) }) {
            throw DriveError.invalidLocation
        }

        let children = Dictionary(grouping: items.values.filter { $0.trashedAt == nil }, by: \.parent)
        var result = self
        var copies = Set<UUID>()
        var taken = Set(children[destination, default: []].map { DriveFormat.nameKey($0.name) })
        var pending = [(source: DriveItem, parent: UUID?, name: String)]()
        for source in sources {
            let name = try Self.uniqueName(source.name, excluding: taken)
            taken.insert(DriveFormat.nameKey(name))
            pending.append((source, destination, name))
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

    /// Replay a recorded undo or redo delta after verifying that every affected item
    /// still matches the expected state.
    public mutating func apply(_ delta: DriveCatalogDelta, reversing: Bool) throws {
        guard delta.canApply(reversing: reversing, onto: self) else {
            throw DriveError.conflict
        }
        var result = self
        let targetState = reversing ? delta.before : delta.after
        for (id, item) in targetState {
            if let item {
                result.items[id] = item
            } else {
                result.items.removeValue(forKey: id)
            }
        }
        try result.validate()
        self = result
    }
}

/// Minimal before/after item diff used by `UndoManager` to reverse or replay a catalog mutation.
public struct DriveCatalogDelta: Equatable, Sendable {
    public let before: [UUID: DriveItem?]
    public let after: [UUID: DriveItem?]

    public var isEmpty: Bool { before.isEmpty && after.isEmpty }
    public var affectedIDs: Set<UUID> { Set(before.keys).union(after.keys) }

    public init(from previous: DriveCatalog, to next: DriveCatalog) {
        var beforeMap: [UUID: DriveItem?] = [:]
        var afterMap: [UUID: DriveItem?] = [:]
        let allIDs = Set(previous.items.keys).union(next.items.keys)
        for id in allIDs {
            let oldItem = previous.items[id]
            let newItem = next.items[id]
            if oldItem != newItem {
                beforeMap[id] = oldItem
                afterMap[id] = newItem
            }
        }
        self.before = beforeMap
        self.after = afterMap
    }

    public func canApply(reversing: Bool, onto catalog: DriveCatalog) -> Bool {
        let expectedCurrent = reversing ? after : before
        for (id, expectedItem) in expectedCurrent where catalog.items[id] != expectedItem {
            return false
        }
        return true
    }
}

/// Lightweight, dependency-free single-pass `O(N + F)` hierarchy index for `DriveCatalog`.
/// Available in every target (app, File Provider extension, Sync Agent, and Swan integration)
/// without depending on UI/AppKit filter or archive types.
public struct DriveCatalogHierarchy: Sendable {
    /// Direct non-trashed (`trashedAt == nil`) children grouped by parent folder (`nil` = drive root).
    public let childrenByParent: [UUID?: [DriveItem]]
    /// All effectively trashed item IDs (directly trashed or descending from a trashed folder).
    public let trashedIDs: Set<UUID>
    /// All active (effectively non-trashed) files.
    public let activeFiles: [DriveItem]
    /// All active (effectively non-trashed) folders.
    public let activeFolders: [DriveItem]
    /// Root-to-folder chain for each folder ID (including the folder itself as the last element).
    public let ancestorsByFolder: [UUID: [DriveItem]]

    public init(catalog: DriveCatalog) {
        if catalog.items.isEmpty {
            self.childrenByParent = [:]
            self.trashedIDs = []
            self.activeFiles = []
            self.activeFolders = []
            self.ancestorsByFolder = [:]
            return
        }

        var directChildren: [UUID?: [DriveItem]] = [:]
        var allFoldersByParent: [UUID?: [DriveItem]] = [:]
        var allFolders: [DriveItem] = []

        for item in catalog.items.values {
            if item.trashedAt == nil {
                directChildren[item.parent, default: []].append(item)
            }
            if item.isFolder {
                allFolders.append(item)
                let effectiveParent: UUID? = item.parent.flatMap { catalog.items[$0]?.isFolder == true ? $0 : nil }
                allFoldersByParent[effectiveParent, default: []].append(item)
            }
        }

        var ancestorsMap: [UUID: [DriveItem]] = [:]
        var trashedFolders = Set<UUID>()
        var visitedFolders = Set<UUID>()

        struct FolderFrame {
            let folder: DriveItem
            let ancestors: [DriveItem]
            let parentTrashed: Bool
        }

        var stack: [FolderFrame] = []
        if let rootFolders = allFoldersByParent[nil] {
            stack.reserveCapacity(rootFolders.count)
            for folder in rootFolders {
                stack.append(FolderFrame(folder: folder, ancestors: [], parentTrashed: false))
            }
        }

        while let frame = stack.popLast() {
            let folder = frame.folder
            guard visitedFolders.insert(folder.id).inserted else { continue }
            guard frame.ancestors.count < DriveFormat.maximumDepth else { continue }

            var chain = frame.ancestors
            chain.append(folder)
            let effectiveTrashed = frame.parentTrashed || folder.trashedAt != nil

            ancestorsMap[folder.id] = chain
            if effectiveTrashed {
                trashedFolders.insert(folder.id)
            }

            if let childFolders = allFoldersByParent[folder.id] {
                for child in childFolders {
                    stack.append(FolderFrame(folder: child, ancestors: chain, parentTrashed: effectiveTrashed))
                }
            }
        }

        if visitedFolders.count < allFolders.count {
            for folder in allFolders where !visitedFolders.contains(folder.id) {
                var chain: [DriveItem] = []
                var seen = Set<UUID>()
                var cursor: DriveItem? = folder
                var anyTrashed = false
                while let current = cursor,
                      seen.insert(current.id).inserted,
                      chain.count < DriveFormat.maximumDepth {
                    chain.append(current)
                    if current.trashedAt != nil || trashedFolders.contains(current.id) {
                        anyTrashed = true
                    }
                    if let parentID = current.parent,
                       let parent = catalog.items[parentID],
                       parent.isFolder {
                        cursor = parent
                    } else {
                        cursor = nil
                    }
                }
                ancestorsMap[folder.id] = Array(chain.reversed())
                if anyTrashed {
                    trashedFolders.insert(folder.id)
                }
                visitedFolders.insert(folder.id)
            }
        }

        var trashed = trashedFolders
        var files: [DriveItem] = []
        var folders: [DriveItem] = []
        files.reserveCapacity(catalog.items.count)

        for item in catalog.items.values {
            let parentTrashed = item.parent.map { trashedFolders.contains($0) } ?? false
            if item.trashedAt != nil || parentTrashed {
                trashed.insert(item.id)
            } else if item.isFolder {
                folders.append(item)
            } else {
                files.append(item)
            }
        }

        self.childrenByParent = directChildren
        self.trashedIDs = trashed
        self.activeFiles = files
        self.activeFolders = folders
        self.ancestorsByFolder = ancestorsMap
    }

    public func isTrashed(_ item: DriveItem) -> Bool {
        trashedIDs.contains(item.id)
    }

    public func ancestors(of item: DriveItem) -> [DriveItem] {
        guard let parentID = item.parent else { return [] }
        return ancestorsByFolder[parentID] ?? []
    }

    /// Collects all active (non-trashed) descendant files inside `folderID` using `childrenByParent`.
    public func activeDescendantFiles(of folderID: UUID) -> [DriveItem] {
        guard !trashedIDs.contains(folderID), ancestorsByFolder[folderID] != nil else { return [] }
        var result: [DriveItem] = []
        var stack: [UUID] = [folderID]
        var visited = Set<UUID>([folderID])
        while let current = stack.popLast() {
            guard let children = childrenByParent[current] else { continue }
            for child in children {
                if child.isFolder {
                    if visited.insert(child.id).inserted {
                        stack.append(child.id)
                    }
                } else {
                    result.append(child)
                }
            }
        }
        return result
    }
}
