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
        let latestRevisionNumber: (@Sendable () async throws -> Int)?

        init(
            policy: @escaping @Sendable () async throws -> SpacePolicySummary,
            latest: @escaping @Sendable () async throws -> Record?,
            read: @escaping @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown,
            create: @escaping @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void,
            latestRevisionNumber: (@Sendable () async throws -> Int)? = nil
        ) {
            self.policy = policy
            self.latest = latest
            self.read = read
            self.create = create
            self.latestRevisionNumber = latestRevisionNumber
        }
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

    /// Cheap head check that inspects only revision keys without downloading catalog blocks.
    func latestRevision() async throws -> Int {
        try await checkPolicy()
        if let latestRevisionNumber = wire.latestRevisionNumber {
            return try await latestRevisionNumber()
        }
        return try await head()?.revision ?? 0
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
        let latestRev: @Sendable () async throws -> Int = {
            let collection = Self.revisionCollection
            guard let key = try await latestKey(fetch: { cursor in
                let input = try ComAtprotoSpaceListRecords.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                      limit: 100, cursor: cursor, excludeValues: true)
                return try await list(input)
            }) else { return 0 }
            guard let number = Int(key), number > 0 else { throw DriveError.invalidData }
            return number
        }
        return Self(access: access, wire: .init(policy: policy, latest: latest, read: read, create: write, latestRevisionNumber: latestRev))
    }

    /// Pure Petrel-only factory for background agents and the File Provider extension.
    /// Matches `DriveSpaces.personal()` semantics without depending on UI or AccountStore.
    static func personal(client: ATProtoClient, did: String) throws -> Self {
        let checkAccount: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let (activeDID, _, _) = await client.getActiveAccountInfo()
            guard activeDID == did else { throw DriveError.accountChanged }
        }
        let ref = try SpaceRef(spaceDID: did, spaceType: personalType, skey: "self")
        return try make(
            ref: ref,
            access: .personal,
            policy: {
                try await checkAccount()
                do {
                    let (status, output) = try await client.com.atproto.space.getSpace(input: .init(space: ref))
                    guard (200...299).contains(status), let output, output.space == ref else { throw DriveError.wrongPolicy }
                    return SpacePolicyHelper.summarizePolicy(output.policy)
                } catch let typed as ATProtoError<ComAtprotoSpaceGetSpace.Error> where typed.error == .spaceNotFound {
                    throw DriveError.notConfigured
                } catch let xrpc as ATProtoXRPCError where xrpc.error == "SpaceNotFound" {
                    throw DriveError.notConfigured
                }
            },
            list: { input in
                try await checkAccount()
                do {
                    let (status, output) = try await client.com.atproto.space.listRecords(input: input)
                    guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                    return output
                } catch let typed as ATProtoError<ComAtprotoSpaceListRecords.Error> where typed.error == .repoNotFound && input.cursor == nil {
                    return .init(records: [])
                } catch let xrpc as ATProtoXRPCError where xrpc.error == "RepoNotFound" && input.cursor == nil {
                    return .init(records: [])
                }
            },
            get: { input in
                try await checkAccount()
                let (status, output) = try await client.com.atproto.space.getRecord(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.invalidBlock }
                return output
            },
            create: { input in
                try await checkAccount()
                let (status, output) = try await client.com.atproto.space.createRecord(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.invalidData }
                return output
            }
        )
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

    /// Do not release access until this fresh, restricted Space has returned the
    /// published catalog. Never add readers to an unrelated or previously used drive.
    func publish(_ subset: DriveCatalog, from source: any DriveStorage, to target: SpaceDriveStorage,
                 readers: DriveReaders, progress: DriveProgress = { _, _ in },
                 put: @Sendable (ComAtprotoMemberspacePutMembers.Input) async throws -> Void) async throws -> DriveChange {
        guard readers.owner == ref.spaceDID else { throw DriveError.accountChanged }
        guard target.access == .outgoing, !subset.items.isEmpty,
              subset.items.values.allSatisfy({ !$0.starred && $0.trashedAt == nil && $0.versions.count <= 1 }),
              try await target.load() == DriveCatalog(), try await members().isEmpty else { throw DriveError.wrongPolicy }
        let published = try await DriveCopy.transfer(subset, from: source, to: target, catalog: DriveCatalog(), parent: nil, progress: progress)
        guard try await target.load() == published.catalog else { throw DriveError.conflict }
        _ = try await grantInitialAccess(readers, put: put)
        return published
    }

    /// A new shared copy starts with no readers. Write a single membership
    /// update, then confirm the exact resulting rights across every page.
    /// A missing write response is safe to accept only after this readback.
    func grantInitialAccess(_ readers: DriveReaders,
                            put: @Sendable (ComAtprotoMemberspacePutMembers.Input) async throws -> Void)
        async throws -> [SpaceMemberEntry] {
        guard readers.owner == ref.spaceDID else { throw DriveError.accountChanged }
        let grants = try readers.people.map { person in
            try ComAtprotoMemberspaceDefs.Member(did: DID(didString: person.did), read: true, write: false)
        }
        guard try await members().isEmpty else { throw DriveError.wrongPolicy }
        try Task.checkCancellation()
        do {
            try await put(.init(space: ref, members: grants))
        } catch {
            try Task.checkCancellation()
            // Resolve an ambiguous result without retrying a permission change.
        }
        do {
            let current = try await members()
            guard Set(current.map(\.did)) == Set(readers.people.map(\.did)),
                  current.allSatisfy({ $0.read && !$0.write }) else { throw DriveError.unconfirmedShare }
            return current
        } catch {
            try Task.checkCancellation()
            throw DriveError.unconfirmedShare
        }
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

/// Resolve handles before presenting the final confirmation. The values granted
/// are exactly these DIDs even if a handle changes owners while the sheet is open.
struct DriveReaders: Equatable, Sendable {
    struct Person: Identifiable, Equatable, Sendable {
        let entered: String
        let did: String
        var id: String { did }
    }

    let owner: String
    let people: [Person]

    private init(owner: String, people: [Person]) {
        self.owner = owner
        self.people = people
    }

    static func resolve(_ input: String, owner: String,
                        using lookup: @Sendable (String) async throws -> String) async throws -> Self {
        let names = input.split { $0 == "," || $0.isWhitespace }
        guard (1...100).contains(names.count) else { throw DriveError.invalidReaders }
        var people: [Person] = []
        var seen = Set([owner])
        for name in names {
            try Task.checkCancellation()
            let entered = String(name)
            let identifier = entered.hasPrefix("@") ? String(entered.dropFirst()) : entered
            guard !identifier.isEmpty else { throw DriveError.invalidReaders }
            let did = identifier.hasPrefix("did:") ? identifier : try await lookup(identifier)
            guard DID.isValidDID(did), seen.insert(did).inserted else { throw DriveError.invalidReaders }
            people.append(Person(entered: entered, did: did))
        }
        return Self(owner: owner, people: people)
    }
}
