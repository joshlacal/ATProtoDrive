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

    @Test func commitRevUnchangedShortCircuitsLatestRevisionWithoutListScans() async throws {
        actor CallCounter {
            var listCalls = 0
            var commitCalls = 0
            var repoOpsCalls = 0
            func recordList() { listCalls += 1 }
            func recordCommit() { commitCalls += 1 }
            func recordRepoOps() { repoOpsCalls += 1 }
        }
        let counter = CallCounter()
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let rev = "3l3vbfz2zsk22"
        let storage = try SpaceDriveStorage.make(
            ref: ref,
            access: .personal,
            policy: { .personal },
            list: { _ in
                await counter.recordList()
                return .init(records: [])
            },
            get: { _ in throw DriveError.missing },
            create: { _ in throw DriveError.readOnly },
            getLatestCommit: { _ in
                await counter.recordCommit()
                return ComAtprotoSpaceGetLatestCommit.Output(
                    commit: ComAtprotoSpaceDefs.Commit(
                        ver: 1,
                        repo: try DID(didString: owner),
                        space: ref,
                        rev: try TID(tidString: rev),
                        data: Bytes(data: Data([1]))
                    )
                )
            },
            listRepoOps: { _ in
                await counter.recordRepoOps()
                throw DriveError.unsupportedServer
            }
        )

        let checkpoint = DriveRemoteCommitCheckpoint(commitRev: rev, revision: 42)
        let result = try await storage.withSyncPass(checkpoint: checkpoint) {
            try await storage.latestRevision()
        }
        #expect(result.value == 42)
        #expect(result.checkpoint == checkpoint)
        #expect(await counter.commitCalls == 1)
        #expect(await counter.listCalls == 0)
        #expect(await counter.repoOpsCalls == 0)
    }

    @Test func commitRevAdvanceUsesListRepoOpsWithoutScanningOlderPages() async throws {
        actor Probe {
            var commitRev = "3kq2w7hxyzs2a"
            var opsSince: [String: Set<String>] = [:]
            var latestCalls = 0
            var latestRevCalls = 0
            var repoOpsCalls = 0
            func setCommitRev(_ rev: String) { commitRev = rev }
            func setOps(since rev: String, keys: Set<String>) { opsSince[rev] = keys }
            func recordLatest() { latestCalls += 1 }
            func recordLatestRev() { latestRevCalls += 1 }
            func recordRepoOps() { repoOpsCalls += 1 }
        }
        let probe = Probe()
        let backing = DriveTestSpace()
        let writer = backing.drive()
        let rev1 = try await DriveFiles.text("one", named: "a.txt", parent: nil, catalog: DriveCatalog(), storage: writer)
        let rev2 = try await DriveFiles.text("two", named: "b.txt", parent: nil, catalog: rev1.catalog, storage: writer)
        await probe.setCommitRev("3kq2w7hxyzs2b")
        await probe.setOps(since: "3kq2w7hxyzs2a", keys: [SpaceDriveStorage.revisionKey(2)])

        let storage = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: { .personal },
                latest: {
                    await probe.recordLatest()
                    return try await writer.wire.latest()
                },
                read: { collection, key in
                    try await writer.wire.read(collection, key)
                },
                create: { collection, key, record in
                    try await writer.wire.create(collection, key, record)
                },
                latestRevisionNumber: {
                    await probe.recordLatestRev()
                    return try await writer.latestRevision()
                },
                latestCommitRev: {
                    await probe.commitRev
                },
                listRepoOps: { since in
                    await probe.recordRepoOps()
                    return await probe.opsSince[since]
                }
            )
        )

        let prior = DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2a", revision: 1)
        let pass = try await storage.withSyncPass(checkpoint: prior) {
            let discoveredRev = try await storage.latestRevision()
            let loaded = try await storage.load()
            return (discoveredRev, loaded)
        }
        #expect(pass.value.0 == 2)
        #expect(pass.value.1 == rev2.catalog)
        #expect(pass.checkpoint == DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2b", revision: 2))
        #expect(await probe.repoOpsCalls == 1)
        #expect(await probe.latestCalls == 0)
        #expect(await probe.latestRevCalls == 0)
    }

    @Test func listRepoOpsServerRefusalFallsBackToListRecordsWithLimit1000() async throws {
        actor Probe {
            var limits: [Int?] = []
            var repoOpsError: Error = ATProtoXRPCError(error: "full_repo_recovery_required", statusCode: 409)
            func recordLimit(_ limit: Int?) { limits.append(limit) }
            func setError(_ error: Error) { repoOpsError = error }
        }
        let probe = Probe()
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let storage = try SpaceDriveStorage.make(
            ref: ref,
            access: .personal,
            policy: { .personal },
            list: { input in
                await probe.recordLimit(input.limit)
                let record = try ComAtprotoSpaceListRecords.Record(
                    collection: NSID(nsidString: SpaceDriveStorage.revisionCollection),
                    rkey: RecordKey(keyString: SpaceDriveStorage.revisionKey(2)),
                    cid: CIDString(cidString: CID.fromBlob(Data([1])).string),
                    value: nil
                )
                return .init(cursor: nil, records: [record])
            },
            get: { _ in throw DriveError.missing },
            create: { _ in throw DriveError.readOnly },
            getLatestCommit: { _ in
                ComAtprotoSpaceGetLatestCommit.Output(
                    commit: ComAtprotoSpaceDefs.Commit(
                        ver: 1,
                        repo: try DID(didString: owner),
                        space: ref,
                        rev: try TID(tidString: "3l3vbfz2zsk23"),
                        data: Bytes(data: Data([1]))
                    )
                )
            },
            listRepoOps: { _ in
                throw await probe.repoOpsError
            }
        )

        let prior = DriveRemoteCommitCheckpoint(commitRev: "3l3vbfz2zsk22", revision: 1)
        let fallback = try await storage.withSyncPass(checkpoint: prior) {
            try await storage.latestRevision()
        }
        #expect(fallback.value == 2)
        #expect(fallback.checkpoint == DriveRemoteCommitCheckpoint(commitRev: "3l3vbfz2zsk23", revision: 2))
        #expect(await probe.limits == [SpaceDriveStorage.revisionPageSize])

        await probe.setError(ATProtoXRPCError(error: "Unauthorized", statusCode: 401))
        await #expect(throws: ATProtoXRPCError.self) {
            _ = try await storage.withSyncPass(checkpoint: prior) {
                try await storage.latestRevision()
            }
        }
    }
}
