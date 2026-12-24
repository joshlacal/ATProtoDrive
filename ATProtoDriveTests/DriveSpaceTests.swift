import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

/// Cross the actual Petrel JSON boundary, including $bytes and $type, for every simulated Space call.
actor DriveTestSpace {
    private var records: [String: Data] = [:]
    private var policy: SpacePolicySummary = .personal
    private var dropReply = false
    private var refuseAfter: Int?

    func usePolicy(_ policy: SpacePolicySummary) { self.policy = policy }
    func loseNextCommitReply() { dropReply = true }
    func refuseWrites(after limit: Int?) { refuseAfter = limit }
    var recordCount: Int { records.count }

    nonisolated func drive(_ access: SpaceDriveStorage.Access = .personal) -> SpaceDriveStorage {
        SpaceDriveStorage(access: access, wire: .init(
            policy: { await self.policy },
            latest: { try await self.latest() },
            read: { try await self.read($0, $1) },
            create: { try await self.create($0, $1, $2) }
        ))
    }

    private func read(_ collection: String, _ key: String) throws -> ATProtocolUnknown {
        guard let data = records["\(collection)/\(key)"] else { throw DriveError.missing }
        return try JSONDecoder().decode(ATProtocolUnknown.self, from: data)
    }

    private func latest() throws -> SpaceDriveStorage.Record? {
        let prefix = SpaceDriveStorage.revisionCollection + "/"
        guard let path = records.keys.filter({ $0.hasPrefix(prefix) }).max() else { return nil }
        let key = String(path.dropFirst(prefix.count))
        return try .init(key: key, value: read(SpaceDriveStorage.revisionCollection, key))
    }

    private func create(_ collection: String, _ key: String, _ value: ATProtocolUnknown) throws {
        if let refuseAfter, records.count >= refuseAfter { throw DriveError.unsupportedServer }
        let path = "\(collection)/\(key)"
        guard records[path] == nil else { throw DriveError.conflict }
        let input = try ComAtprotoSpaceCreateRecord.Input(
            space: SpaceRef(uriString: "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/blue.catbird.drive.library/self"),
            repo: DID(didString: "did:plc:ewvi7nxzyoun6zhxrhs64oiz"), collection: NSID(nsidString: collection),
            rkey: RecordKey(keyString: key), validate: false, record: value
        )
        let json = try JSONEncoder().encode(input)
        guard json.count < 1_048_576 else { throw DriveError.tooLarge }
        let decoded = try JSONDecoder().decode(ComAtprotoSpaceCreateRecord.Input.self, from: json)
        records[path] = try JSONEncoder().encode(decoded.record)
        if dropReply && collection == SpaceDriveStorage.revisionCollection {
            dropReply = false
            throw URLError(.timedOut)
        }
    }
}

@Suite("Drive Space storage")
struct DriveSpaceTests {
    @Test func uploadSurvivesLostCommitResponseAndAnotherClientCanRecoverContents() async throws {
        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let first = server.drive()
        let second = server.drive()
        let bytes = Data(repeating: 0x77, count: DriveFormat.blockSize + 1)
        let url = try local.file("Photos/Frame.bin", bytes: bytes)
        await server.loseNextCommitReply()
        let result = try await DriveFiles.importItems([url], into: nil, catalog: first.load(), storage: first)
        let reloaded = try await second.load()
        #expect(reloaded == result.catalog)
        let current = try #require(reloaded.items.values.first?.current)
        #expect(try await DriveFiles.read(current, from: second, maximum: bytes.count) == bytes)
        var draft = reloaded
        _ = try draft.createFolder(named: "New", parent: nil)
        let updated = try await second.save(draft)
        await #expect(throws: DriveError.conflict) { try await first.save(reloaded) }
        #expect(try await first.load() == updated)
    }

    @Test func interruptedUploadResumesWithoutPartialPublication() async throws {
        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let drive = server.drive()
        let file = try local.file("movie.mov", bytes: Data(repeating: 12, count: DriveFormat.blockSize + 42))
        await server.refuseWrites(after: 1)
        await #expect(throws: DriveError.unsupportedServer) {
            try await DriveFiles.importItems([file], into: nil, catalog: DriveCatalog(), storage: drive)
        }
        #expect(try await drive.load().items.isEmpty)
        #expect(await server.recordCount == 1)
        await server.refuseWrites(after: nil)
        let result = try await DriveFiles.importItems([file], into: nil, catalog: DriveCatalog(), storage: drive)
        #expect(result.catalog.items.count == 1)
        #expect(await server.recordCount == 4)
    }

    @Test func personalPolicyIsRequiredAndReadersNeverWrite() async throws {
        let space = DriveTestSpace()
        let drive = space.drive()
        await space.usePolicy(.memberList(publicRead: false, publicWrite: false, allowedApps: [], publishPolicy: false, publishMembers: false))
        await #expect(throws: DriveError.wrongPolicy) { try await drive.load() }
        await #expect(throws: DriveError.wrongPolicy) { try await drive.store(Data([1])) }
        let outgoing = space.drive(.outgoing)
        let saved = try await DriveFiles.text("shared", named: "For you.txt", parent: nil, catalog: DriveCatalog(), storage: outgoing)
        let reader = space.drive(.reader)
        #expect(try await reader.load() == saved.catalog)
        await #expect(throws: DriveError.readOnly) { try await reader.store(Data([2])) }
        await #expect(throws: DriveError.readOnly) { try await reader.save(saved.catalog) }
        await space.usePolicy(.memberList(publicRead: true, publicWrite: false, allowedApps: [], publishPolicy: false, publishMembers: false))
        await #expect(throws: DriveError.wrongPolicy) { try await outgoing.store(Data([3])) }
    }

    @Test func changingPrivacyDuringUseCannotPublish() async throws {
        let space = DriveTestSpace()
        let drive = space.drive()
        let catalog = try await drive.load()
        _ = try await drive.store(Data([1, 2]))
        await space.usePolicy(.other("unsupported"))
        await #expect(throws: DriveError.wrongPolicy) { try await drive.save(catalog) }
        #expect(await space.recordCount == 1)
    }

    @Test func repeatedCursorNeverLooksLikeACompleteDrive() async throws {
        await #expect(throws: DriveError.invalidData) {
            try await SpaceDriveStorage.latestKey { _ in .init(cursor: "same", records: []) }
        }
    }

    @Test func onlyOwnersCanManageCopiesAndAnUnconfirmedRemovalFails() async throws {
        let alice = "did:plc:abcdefghijklmnopqrstuvwx"
        let bob = "did:plc:bcdefghijklmnopqrstuvwxy"
        let share = try SpaceRef(spaceDID: alice, spaceType: SpaceDriveStorage.shareType, skey: "copy")
        let privateDrive = try SpaceRef(spaceDID: alice, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let user = try DID(didString: bob)
        let issuer = try DID(didString: alice)
        @Sendable func access(_ ref: SpaceRef, _ owner: String) throws -> DriveShareAccess {
            try DriveShareAccess(ref: ref, owner: owner, validate: {}, list: { input in
                if input.cursor == nil { return .init(cursor: "page-2", members: [.init(did: issuer, read: true, write: true)]) }
                return .init(cursor: nil, members: [.init(did: user, read: true, write: false)])
            }, remove: { input in
                #expect(input.space == share)
                #expect(input.dids == [user])
            })
        }
        #expect(throws: DriveError.readOnly) { try access(share, bob) }
        #expect(throws: DriveError.readOnly) { try access(privateDrive, alice) }
        let owned = try access(share, alice)
        #expect(try await owned.members() == [SpaceMemberEntry(did: bob, read: true, write: false)])
        await #expect(throws: DriveError.readOnly) { try await owned.revoke(alice) }
        await #expect(throws: DriveError.unsupportedServer) { try await owned.revoke(bob) }
    }

    @Test func shareMembershipStopsOnPolicyChangesOrIncompletePagination() async throws {
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let share = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.shareType, skey: "copy")
        let broken = try DriveShareAccess(ref: share, owner: owner, validate: {}, list: { _ in
            .init(cursor: "repeated", members: [])
        }, remove: { _ in Issue.record("No change expected") })
        await #expect(throws: DriveError.invalidData) { try await broken.members() }
        let changed = try DriveShareAccess(ref: share, owner: owner, validate: { throw DriveError.wrongPolicy }, list: { _ in
            Issue.record("No list expected")
            return .init(cursor: nil, members: [])
        }, remove: { _ in Issue.record("No removal expected") })
        await #expect(throws: DriveError.wrongPolicy) { try await changed.revoke("did:plc:bcdefghijklmnopqrstuvwxy") }
    }
}
