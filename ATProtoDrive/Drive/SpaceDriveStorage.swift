import Foundation
import Petrel

/// One Drive per writer. Only the owner's account can create records. Shared copies
/// use a separate memberspace and give the recipient read access only.
struct SpaceDriveStorage: DriveStorage {
    static let personalType = "blue.catbird.drive.library"
    static let shareType = "blue.catbird.drive.share"
    static let revisionCollection = "blue.catbird.drive.revision"
    static let blockCollection = "blue.catbird.drive.block"

    struct Record: Sendable {
        let key: String
        let value: ATProtocolUnknown
    }

    struct Transport: Sendable {
        let policy: @Sendable () async throws -> SpacePolicySummary
        let latest: @Sendable () async throws -> Record?
        let read: @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown
        let create: @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void
    }

    enum Access: Sendable { case personal, outgoing, reader }
    let access: Access
    let wire: Transport

    static func revisionKey(_ revision: Int) -> String {
        String(format: "%012lld", Int64(revision))
    }

    func checkPolicy() async throws {
        try Task.checkCancellation()
        if access == .reader { return }
        switch (access, try await wire.policy()) {
        case (.personal, .personal), (.outgoing, .memberList(false, false, _, false, false)): return
        default: throw DriveError.wrongPolicy
        }
    }

    private func head() async throws -> (revision: Int, blocks: [String])? {
        guard let record = try await wire.latest() else { return nil }
        guard case .object(let fields) = try record.value.toData(),
              fields["$type"]?.stringValue == Self.revisionCollection,
              fields["format"]?.intValue == 1,
              let revision = fields["revision"]?.intValue, (1...999_999_999_999).contains(revision),
              Self.revisionKey(revision) == record.key,
              case .array(let keys) = fields["blocks"],
              !keys.isEmpty, keys.count <= (DriveFormat.maximumIndexBytes + DriveFormat.blockSize - 1) / DriveFormat.blockSize
        else { throw DriveError.invalidData }
        let blocks = try keys.map { field in
            guard let key = field.stringValue, DriveFormat.isDigest(key) else { throw DriveError.invalidData }
            return key
        }
        return (revision, blocks)
    }

    func load() async throws -> DriveCatalog {
        try await checkPolicy()
        guard let latest = try await head() else {
            guard access != .reader else { throw DriveError.missing }
            return DriveCatalog()
        }
        var index = Data()
        for key in latest.blocks {
            let part = try await get(key)
            guard index.count + part.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
            index.append(part)
        }
        let catalog = try DriveCatalog.decode(index)
        guard catalog.revision == latest.revision else { throw DriveError.invalidData }
        return catalog
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        guard access != .reader else { throw DriveError.readOnly }
        try await checkPolicy()
        guard catalog.revision == revision + 1, try await head()?.revision ?? 0 == revision else { throw DriveError.conflict }
        let index = try catalog.encoded()
        var keys: [ATProtoData] = []
        for offset in stride(from: 0, to: index.count, by: DriveFormat.blockSize) {
            let key = try await store(index.subdata(in: offset..<min(offset + DriveFormat.blockSize, index.count)))
            keys.append(.string(key))
        }
        let key = Self.revisionKey(catalog.revision)
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.revisionCollection), "format": .integer(1),
            "revision": .integer(catalog.revision), "blocks": .array(keys)
        ]))
        try await checkPolicy()
        // createRecord rejects a competing writer at the same sequence number.
        // On a lost response, accept only this exact snapshot at that exact path.
        do {
            try await wire.create(Self.revisionCollection, key, record)
        } catch {
            try Task.checkCancellation()
            guard let stored = try? await wire.read(Self.revisionCollection, key) else { throw error }
            guard try stored.toData() == record.toData() else { throw DriveError.conflict }
        }
    }

    func put(_ data: Data, key: String) async throws {
        guard access != .reader else { throw DriveError.readOnly }
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.blockCollection), "data": .bytes(Bytes(data: data))
        ]))
        try await checkPolicy()
        do {
            try await wire.create(Self.blockCollection, key, record)
        } catch {
            try Task.checkCancellation()
            // Identical content from a previous or interrupted upload is reusable.
            guard let previous = try? await get(key), previous == data else { throw error }
        }
    }

    func get(_ key: String) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        let record = try await wire.read(Self.blockCollection, key)
        guard case .object(let fields) = try record.toData(),
              fields["$type"]?.stringValue == Self.blockCollection,
              case .bytes(let bytes) = fields["data"],
              (1...DriveFormat.blockSize).contains(bytes.data.count),
              DriveFormat.digest(bytes.data) == key else { throw DriveError.invalidBlock }
        return bytes.data
    }
}

extension SpaceDriveStorage {
    /// The app and the local Swan test use identical Petrel requests and response checks.
    static func make(
        ref: SpaceRef, access: Access,
        policy: @escaping @Sendable () async throws -> SpacePolicySummary,
        list: @escaping @Sendable (ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output,
        get: @escaping @Sendable (ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output,
        create: @escaping @Sendable (ComAtprotoSpaceCreateRecord.Input) async throws -> ComAtprotoSpaceCreateRecord.Output
    ) throws -> Self {
        let did = try DID(didString: ref.spaceDID)
        let read: @Sendable (String, String) async throws -> ATProtocolUnknown = { collection, key in
            try Task.checkCancellation()
            let input = try ComAtprotoSpaceGetRecord.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                rkey: RecordKey(keyString: key))
            let response = try await get(input)
            let expected = try ref.recordURI(authorDID: ref.spaceDID, collection: collection, recordKey: key)
            guard response.uri == expected else { throw DriveError.invalidData }
            return response.value
        }
        let latest: @Sendable () async throws -> Record? = {
            let collection = Self.revisionCollection
            let key = try await latestKey { cursor in
                let input = try ComAtprotoSpaceListRecords.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                      limit: 100, cursor: cursor, excludeValues: true)
                return try await list(input)
            }
            guard let key else { return nil }
            return try await .init(key: key, value: read(collection, key))
        }
        let write: @Sendable (String, String, ATProtocolUnknown) async throws -> Void = { collection, key, record in
            try Task.checkCancellation()
            guard access != .reader else { throw DriveError.readOnly }
            let input = try ComAtprotoSpaceCreateRecord.Input(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                              rkey: RecordKey(keyString: key), validate: false, record: record)
            let stored = try await create(input)
            let expected = try ref.recordURI(authorDID: ref.spaceDID, collection: collection, recordKey: key)
            guard stored.uri == expected else { throw DriveError.invalidData }
        }
        return Self(access: access, wire: .init(policy: policy, latest: latest, read: read, create: write))
    }

    static func latestKey(fetch: @Sendable (String?) async throws -> ComAtprotoSpaceListRecords.Output) async throws -> String? {
        var cursor: String?
        var seen = Set<String>()
        var latest: String?
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            for record in page.records {
                let key = record.rkey.description
                guard record.collection.description == SpaceDriveStorage.revisionCollection, key.utf8.count == 12,
                      let number = Int(key), number > 0, key == SpaceDriveStorage.revisionKey(number) else {
                    throw DriveError.invalidData
                }
                if key > (latest ?? "") { latest = key }
            }
            guard let next = page.cursor, !next.isEmpty else { break }
            guard seen.count < 10_000, seen.insert(next).inserted else { throw DriveError.invalidData }
            cursor = next
        } while cursor != nil
        return latest
    }
}

/// Drive only manages membership of its own shared copies. Full Space policy
/// administration stays in Spaces. A missing page cannot be treated as proof
/// that someone no longer has access.
struct DriveShareAccess: Sendable {
    let ref: SpaceRef
    private let validate: @Sendable () async throws -> Void
    private let list: @Sendable (ComAtprotoMemberspaceListMembers.Parameters) async throws -> ComAtprotoMemberspaceListMembers.Output
    private let remove: @Sendable (ComAtprotoMemberspaceRemoveMembers.Input) async throws -> Void

    init(ref: SpaceRef, owner: String, validate: @escaping @Sendable () async throws -> Void,
         list: @escaping @Sendable (ComAtprotoMemberspaceListMembers.Parameters) async throws -> ComAtprotoMemberspaceListMembers.Output,
         remove: @escaping @Sendable (ComAtprotoMemberspaceRemoveMembers.Input) async throws -> Void) throws {
        guard ref.spaceDID == owner, ref.spaceType == SpaceDriveStorage.shareType else { throw DriveError.readOnly }
        self.ref = ref
        self.validate = validate
        self.list = list
        self.remove = remove
    }

    func members() async throws -> [SpaceMemberEntry] {
        try await validate()
        var entries = [SpaceMemberEntry]()
        var ids = Set<String>()
        var cursors = Set<String>()
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await list(.init(space: ref, cursor: cursor))
            for member in page.members {
                let id = member.did.description
                guard ids.insert(id).inserted else { throw DriveError.invalidData }
                if id != ref.spaceDID {
                    entries.append(SpaceMemberEntry(did: id, read: member.read, write: member.write))
                }
            }
            guard let next = page.cursor, !next.isEmpty else { break }
            guard cursors.count < 10_000, cursors.insert(next).inserted else { throw DriveError.invalidData }
            cursor = next
        } while cursor != nil
        return entries
    }

    func revoke(_ identifier: String) async throws -> [SpaceMemberEntry] {
        guard identifier != ref.spaceDID else { throw DriveError.readOnly }
        let did = try DID(didString: identifier)
        try await validate()
        try Task.checkCancellation()
        try await remove(.init(space: ref, dids: [did]))
        let current = try await members()
        guard !current.contains(where: { $0.did == identifier }) else { throw DriveError.unsupportedServer }
        return current
    }
}
