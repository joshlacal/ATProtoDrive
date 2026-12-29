import CryptoKit
import Foundation
import Petrel

public struct DriveV3ContentRef: Codable, Hashable, Sendable {
    /// The account holding the record, or nil for the drive's own.
    public let repo: String?
    public let key: String
    /// SHA-256 of the content record's `sealed` bytes.
    public let digest: Data

    public init(repo: String?, key: String, digest: Data) {
        self.repo = repo
        self.key = key
        self.digest = digest
    }
}

public struct DriveV3Version: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let date: Date
    public let size: Int64
    public let content: [DriveV3ContentRef]

    public init(id: UUID, date: Date, size: Int64, content: [DriveV3ContentRef]) {
        self.id = id
        self.date = date
        self.size = size
        self.content = content
    }
}

public struct DriveV3Item: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public var parent: UUID?
    public var name: String
    public let kind: DriveItem.Kind
    public let created: Date
    public var modified: Date
    public var starred: Bool
    public var trashedAt: Date?
    public var versions: [DriveV3Version]
    public var sharedMount: DriveSharedMount?

    public init(
        id: UUID,
        parent: UUID?,
        name: String,
        kind: DriveItem.Kind,
        created: Date,
        modified: Date,
        starred: Bool,
        trashedAt: Date?,
        versions: [DriveV3Version],
        sharedMount: DriveSharedMount? = nil
    ) {
        self.id = id
        self.parent = parent
        self.name = name
        self.kind = kind
        self.created = created
        self.modified = modified
        self.starred = starred
        self.trashedAt = trashedAt
        self.versions = versions
        self.sharedMount = sharedMount
    }
}

public enum DriveV3Entry: Codable, Equatable, Sendable {
    case item(DriveV3Item)
    /// Written by a newer app. Its exact bytes are kept, and it can't be edited.
    case unknown(id: UUID, plain: Data)

    public var id: UUID {
        switch self {
        case .item(let item): item.id
        case .unknown(let id, _): id
        }
    }
}

/// How to rebuild up to 4 GiB of one version of one file.
public struct DriveV3Content: Equatable, Sendable {
    public static let maximumBlocks = 10_923
    public static let maximumPartBlocks = 10

    public struct Part: Equatable, Sendable {
        public let key: Data
        public let blocks: Int
        public let blob: Blob

        public init(key: Data, blocks: Int, blob: Blob) {
            self.key = key
            self.blocks = blocks
            self.blob = blob
        }
    }

    public enum Body: Equatable, Sendable { case inline(Data), parts([Part]) }

    public let version: UUID
    /// 32 bytes per block, in order.
    public let hashes: Data
    public let body: Body

    public init(version: UUID, hashes: Data, body: Body) {
        self.version = version
        self.hashes = hashes
        self.body = body
    }

    public func validate() throws {
        let count = hashes.count / 32
        guard hashes.count == count * 32, (1...Self.maximumBlocks).contains(count) else { throw DriveError.invalidData }
        switch body {
        case .inline(let bytes):
            guard (1...DriveFormat.blockSize).contains(bytes.count), hashes == Data(SHA256.hash(data: bytes)) else {
                throw DriveError.invalidData
            }
        case .parts(let parts):
            guard parts.allSatisfy({
                (1...Self.maximumPartBlocks).contains($0.blocks) && $0.key.count == 32 && $0.blob.ref != nil
            }), parts.reduce(0, { $0 + $1.blocks }) == count else { throw DriveError.invalidData }
        }
    }
}

public struct DriveV3Head: Codable, Equatable, Sendable {
    public let sequence: Int
    public let count: Int
    public let digest: Data
    /// Lets a Mac recognize its own commit when the server's answer is lost.
    public let commit: UUID
    public var history = DriveV3History()

    public init(
        sequence: Int,
        count: Int,
        digest: Data,
        commit: UUID,
        history: DriveV3History = DriveV3History()
    ) {
        self.sequence = sequence
        self.count = count
        self.digest = digest
        self.commit = commit
        self.history = history
    }
}

/// What a head was made from. A server restored from a backup continues from an older state, so a higher number
/// alone doesn't mean that a head includes everything before it. Without this, files that the server lost would
/// look like files deleted on another Mac.
public struct DriveV3History: Codable, Equatable, Sendable {
    /// The states between the two were lost. Whoever repaired the drive had seen them.
    public struct Rewind: Codable, Equatable, Sendable {
        public var after: Int
        public var before: Int

        public init(after: Int, before: Int) {
            self.after = after
            self.before = before
        }
    }

    private static let digestBytes = 6
    private static let maximumDigests = 64
    private static let maximumRewinds = 16

    public private(set) var rewinds: [Rewind] = []
    /// The start of each earlier state's digest, newest last. Also tells when a Mac that noticed nothing carried on
    /// from an older state.
    public private(set) var recent = Data()

    public init(rewinds: [Rewind] = [], recent: Data = Data()) {
        self.rewinds = rewinds
        self.recent = recent
    }

    public var isValid: Bool {
        recent.count.isMultiple(of: Self.digestBytes) && recent.count <= Self.maximumDigests * Self.digestBytes
            && rewinds.count <= Self.maximumRewinds && rewinds.allSatisfy { $0.after < $0.before }
    }

    /// The history of head `next`, made from the state `sequence` with this history.
    public func adding(_ digest: Data, at sequence: Int, next: Int) -> DriveV3History {
        var result = self
        result.recent = Data((recent + digest.prefix(Self.digestBytes)).suffix(Self.maximumDigests * Self.digestBytes))
        if next > sequence + 1 { result.rewinds.append(Rewind(after: sequence, before: next)) }
        if result.rewinds.count > Self.maximumRewinds {
            // Covering too much only means asking for less to be deleted.
            let first = result.rewinds.removeFirst()
            result.rewinds[0] = Rewind(after: min(first.after, result.rewinds[0].after), before: max(first.before, result.rewinds[0].before))
        }
        return result
    }

    /// Whether the head `sequence` with this history was made from a state seen earlier. True when nothing says otherwise.
    public func includes(_ earlier: Int, digest: Data?, before sequence: Int) -> Bool {
        guard earlier < sequence else { return true }
        var current = sequence, end = recent.endIndex
        while end > recent.startIndex {
            let start = end - Self.digestBytes
            current = rewinds.last { $0.before == current }?.after ?? current - 1
            if current == earlier { return digest.map { $0.prefix(Self.digestBytes) == recent[start..<end] } ?? true }
            if current < earlier { return false }
            end = start
        }
        return !rewinds.contains { $0.after < earlier && earlier < $0.before }
    }
}

public struct DriveV3Sealed: Equatable, Sendable {
    public let key: String
    public let record: ATProtocolUnknown
    /// SHA-256 of the record's `sealed` bytes.
    public let hash: Data

    public init(key: String, record: ATProtocolUnknown, hash: Data) {
        self.key = key
        self.record = record
        self.hash = hash
    }
}

public enum DriveV3Codec {
    public static let maximumSequence = 999_999_999_999

    // MARK: Items

    public static func seal(_ entry: DriveV3Entry, _ keys: DriveV3Keys) throws -> DriveV3Sealed {
        let plain = switch entry {
        case .item(let item): try encode(ItemWire(item))
        case .unknown(_, let plain): plain
        }
        return try record(plain, .item, key: keys.recordKey(.item, id: entry.id), keys)
    }

    public static func entry(
        _ record: ATProtocolUnknown, key: String, _ keys: DriveV3Keys
    ) throws -> (DriveV3Entry, hash: Data) {
        let (plain, hash, _) = try open(record, .item, key: key, keys)
        let id = try decode(Identity.self, plain).id
        guard try keys.recordKey(.item, id: id) == key else { throw DriveError.invalidData }
        // Anything this version doesn't fully understand fails to reproduce the same bytes.
        guard let wire = try? decode(ItemWire.self, plain), try encode(wire) == plain else {
            return (.unknown(id: id, plain: plain), hash)
        }
        return (.item(wire.item), hash)
    }

    // MARK: Contents

    public static func seal(_ content: DriveV3Content, index: Int, _ keys: DriveV3Keys) throws -> DriveV3Sealed {
        try content.validate()
        var wire = ContentWire(version: content.version, hashes: content.hashes)
        var blobs: [Blob]?
        switch content.body {
        case .inline(let bytes): wire.inline = bytes
        case .parts(let parts):
            wire.parts = parts.map { .init(key: $0.key, blocks: $0.blocks) }
            blobs = parts.map(\.blob)
        }
        let key = try keys.recordKey(.content, id: content.version, index: index)
        return try record(encode(wire), .content, key: key, blobs: blobs, keys)
    }

    public static func content(
        _ record: ATProtocolUnknown, ref: DriveV3ContentRef, _ keys: DriveV3Keys
    ) throws -> DriveV3Content {
        let (plain, hash, blobs) = try open(record, .content, key: ref.key, keys)
        guard hash == ref.digest else { throw DriveError.invalidData }
        let wire = try decode(ContentWire.self, plain)
        let body: DriveV3Content.Body
        switch (wire.inline, wire.parts) {
        case (let bytes?, nil): body = .inline(bytes)
        case (nil, let parts?):
            guard parts.count == blobs.count else { throw DriveError.invalidData }
            body = .parts(zip(parts, blobs).map { .init(key: $0.key, blocks: $0.blocks, blob: $1) })
        default: throw DriveError.invalidData
        }
        let content = DriveV3Content(version: wire.version, hashes: wire.hashes, body: body)
        try content.validate()
        return content
    }

    // MARK: Heads

    public static func seal(_ head: DriveV3Head, _ keys: DriveV3Keys) throws -> DriveV3Sealed {
        guard (1...maximumSequence).contains(head.sequence) else { throw DriveError.tooLarge }
        return try record(encode(head), .head, key: headKey(head.sequence), keys)
    }

    public static func head(_ record: ATProtocolUnknown, key: String, _ keys: DriveV3Keys) throws -> DriveV3Head {
        let head = try decode(DriveV3Head.self, open(record, .head, key: key, keys).plain)
        guard (1...maximumSequence).contains(head.sequence), headKey(head.sequence) == key,
              (0...).contains(head.count), head.digest.count == 32, head.history.isValid else { throw DriveError.invalidData }
        return head
    }

    public static func headKey(_ sequence: Int) -> String { String(format: "%012ld", sequence) }

    /// Covers every item (and any `pin` / `folderKey` records when present), so a server can't quietly leave one out.
    public static func stateDigest(_ hashes: [String: Data], extra: [String: Data] = [:]) -> Data {
        var combined = hashes
        for (key, hash) in extra { combined[key] = hash }
        var hasher = SHA256()
        hasher.update(data: Data("blue.catbird.drive.v3|state".utf8))
        for (key, hash) in combined.sorted(by: { $0.key < $1.key }) {
            hasher.update(data: Data(key.utf8))
            hasher.update(data: hash)
        }
        return Data(hasher.finalize())
    }

    // MARK: The shared record shape

    private static func record(
        _ plain: Data, _ kind: DriveV3Kind, key: String, blobs: [Blob]? = nil, _ keys: DriveV3Keys
    ) throws -> DriveV3Sealed {
        let sealed = try keys.seal(plain, kind, key: key)
        var fields: [String: ATProtoData] = [
            "$type": .string(kind.collection), "v": .integer(3), "key": .integer(1),
            "sealed": .bytes(Bytes(data: sealed)),
        ]
        if let blobs { fields["blobs"] = try .array(blobs.map(blobData)) }
        return DriveV3Sealed(
            key: key, record: ATProtocolUnknown(data: .object(fields)), hash: Data(SHA256.hash(data: sealed))
        )
    }

    private static func open(
        _ record: ATProtocolUnknown, _ kind: DriveV3Kind, key: String, _ keys: DriveV3Keys
    ) throws -> (plain: Data, hash: Data, blobs: [Blob]) {
        guard case .object(let fields) = try? record.toData(),
              fields["$type"]?.stringValue == kind.collection,
              fields["v"]?.intValue == 3, fields["key"]?.intValue == 1,
              case .bytes(let sealed) = fields["sealed"]
        else { throw DriveError.invalidData }
        var blobs: [Blob] = []
        if let field = fields["blobs"] {
            guard case .array(let values) = field else { throw DriveError.invalidData }
            blobs = try values.map(blob)
        }
        let plain = try keys.open(sealed.data, kind, key: key)
        return (plain, Data(SHA256.hash(data: sealed.data)), blobs)
    }

    private static func blobData(_ blob: Blob) throws -> ATProtoData {
        guard let ref = blob.ref else { throw DriveError.invalidData }
        return .object([
            "$type": .string("blob"), "ref": .link(ref),
            "mimeType": .string(blob.mimeType), "size": .integer(blob.size),
        ])
    }

    private static func blob(_ value: ATProtoData) throws -> Blob {
        guard case .object(let fields) = value, fields["$type"]?.stringValue == "blob",
              case .link(let ref) = fields["ref"], let type = fields["mimeType"]?.stringValue,
              let size = fields["size"]?.intValue, size >= 0
        else { throw DriveError.invalidData }
        return Blob(ref: ref, mimeType: type, size: size)
    }

    // MARK: Inner JSON

    private struct Identity: Decodable { let id: UUID }

    private struct ContentWire: Codable {
        struct Part: Codable { let key: Data; let blocks: Int }
        let version: UUID
        let hashes: Data
        var inline: Data?
        var parts: [Part]?
    }

    private struct ItemWire: Codable {
        struct Version: Codable {
            let id: UUID
            let date: Milliseconds
            let size: Int64
            let content: [DriveV3ContentRef]
        }

        let id: UUID
        let parent: UUID?
        let name: String
        let kind: DriveItem.Kind
        let created, modified: Milliseconds
        let starred: Bool
        let trashedAt: Milliseconds?
        let versions: [Version]
        let sharedMount: DriveSharedMount?

        init(_ item: DriveV3Item) {
            id = item.id
            parent = item.parent
            name = item.name
            kind = item.kind
            created = Milliseconds(date: item.created)
            modified = Milliseconds(date: item.modified)
            starred = item.starred
            trashedAt = item.trashedAt.map { Milliseconds(date: $0) }
            versions = item.versions.map {
                Version(id: $0.id, date: Milliseconds(date: $0.date), size: $0.size, content: $0.content)
            }
            sharedMount = item.sharedMount
        }

        var item: DriveV3Item {
            DriveV3Item(
                id: id, parent: parent, name: name, kind: kind, created: created.date, modified: modified.date,
                starred: starred, trashedAt: trashedAt?.date,
                versions: versions.map {
                    DriveV3Version(id: $0.id, date: $0.date.date, size: $0.size, content: $0.content)
                },
                sharedMount: sharedMount
            )
        }
    }

    private struct Milliseconds: Codable {
        let date: Date

        init(date: Date) { self.date = date }

        init(from decoder: Decoder) throws {
            date = try Date(timeIntervalSince1970: Double(decoder.singleValueContainer().decode(Int64.self)) / 1000)
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            guard let value = Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded()) else {
                throw DriveError.invalidData
            }
            try container.encode(value)
        }
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw DriveError.invalidData }
    }
}
