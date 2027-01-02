import Foundation
import Petrel
import PetrelGroups
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// Unit tests for Atmosphere Groups (`org.atgrp.policy`) Team Shared Drive support on Storage v3.
/// Verifies fail-closed policy enforcement, group DID authority separation, and Labyrinth E2EE round-trip.
struct DriveV3GroupHostTests {
    private static let groupDID = "did:plc:teamgroup000000000000000"
    private static let spaceURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/shared-eng"

    private static func makeSpaceRef() throws -> SpaceRef {
        try SpaceRef(uriString: spaceURI)
    }

    private static func makeGroupPolicy(
        publicRead: Bool = false,
        unlisted: Bool = true,
        grants: [[String: ATProtoData]] = [
            ["role": .string("admin"), "read": .bool(true), "write": .bool(true)],
            ["role": .string("member"), "read": .bool(true), "write": .bool(true)],
        ]
    ) -> ComAtprotoSpaceGetSpace.OutputPolicyUnion {
        .unexpected(ATProtocolUnknown(data: .object([
            "$type": .string("org.atgrp.policy"),
            "publicRead": .bool(publicRead),
            "unlisted": .bool(unlisted),
            "grants": .array(grants.map { .object($0) }),
        ])))
    }

    // MARK: - Policy Parsing

    @Test func summarizePolicyDecodesValidOrgAtgrpPolicy() {
        let summary = SpacePolicyHelper.summarizePolicy(Self.makeGroupPolicy())
        #expect(
            summary == .group(
                publicRead: false,
                unlisted: true,
                grants: [
                    SpaceGroupRoleGrant(role: "admin", read: true, write: true),
                    SpaceGroupRoleGrant(role: "member", read: true, write: true),
                ]
            )
        )
        #expect(summary.title == "Group Space")
    }

    @Test func summarizePolicyFailsClosedOnMalformedOrgAtgrpPolicy() {
        // Missing required grants array
        let missingGrants = ComAtprotoSpaceGetSpace.OutputPolicyUnion.unexpected(
            ATProtocolUnknown(data: .object([
                "$type": .string("org.atgrp.policy"),
                "publicRead": .bool(false),
            ]))
        )
        #expect(SpacePolicyHelper.summarizePolicy(missingGrants) == .other("org.atgrp.policy"))

        // Duplicate role entries violate org.atgrp.policy ("At most one entry per role")
        let duplicateRoles = Self.makeGroupPolicy(grants: [
            ["role": .string("admin"), "read": .bool(true)],
            ["role": .string("admin"), "write": .bool(true)],
        ])
        #expect(SpacePolicyHelper.summarizePolicy(duplicateRoles) == .other("org.atgrp.policy"))

        // Wrong type for publicRead
        let badBool = ComAtprotoSpaceGetSpace.OutputPolicyUnion.unexpected(
            ATProtocolUnknown(data: .object([
                "$type": .string("org.atgrp.policy"),
                "publicRead": .string("false"),
                "grants": .array([]),
            ]))
        )
        #expect(SpacePolicyHelper.summarizePolicy(badBool) == .other("org.atgrp.policy"))
    }

    // MARK: - Fail-Closed Group Host Checks

    @Test func initRejectsSpaceOwnedByAnotherDID() throws {
        let calls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy())
        let otherSpace = try SpaceRef(uriString: "at:space/did:plc:someoneelse/blue.catbird.drive.team/x")
        #expect(throws: DriveError.wrongPolicy) {
            try DriveV3GroupHost(
                calls: calls,
                groupDID: Self.groupDID,
                space: otherSpace
            )
        }
    }

    @Test func checkPolicyAcceptsPrivateGroupPolicyAndRejectsPublicOrOtherPolicies() async throws {
        let space = try Self.makeSpaceRef()

        // Valid private org.atgrp.policy succeeds
        let privateCalls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let privateHost = try DriveV3GroupHost(
            calls: privateCalls,
            groupDID: Self.groupDID,
            space: space
        )
        try await privateHost.checkPolicy()

        // Public-read org.atgrp.policy MUST fail closed
        let publicCalls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: true))
        let publicHost = try DriveV3GroupHost(
            calls: publicCalls,
            groupDID: Self.groupDID,
            space: space
        )
        await #expect(throws: DriveError.wrongPolicy) {
            try await publicHost.checkPolicy()
        }

        // Empty grants array MUST fail closed
        let emptyGrantCalls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: false, grants: []))
        let emptyHost = try DriveV3GroupHost(
            calls: emptyGrantCalls,
            groupDID: Self.groupDID,
            space: space
        )
        await #expect(throws: DriveError.wrongPolicy) {
            try await emptyHost.checkPolicy()
        }

        // Personal policy MUST fail closed on a group host
        let personalCalls = InMemoryGroupDriveCalls(
            policy: .comAtprotoPersonalspacePolicy(.init())
        )
        let personalHost = try DriveV3GroupHost(
            calls: personalCalls,
            groupDID: Self.groupDID,
            space: space
        )
        await #expect(throws: DriveError.wrongPolicy) {
            try await personalHost.checkPolicy()
        }
    }

    // MARK: - Labyrinth E2EE Round-Trip Over Group Host

    @Test func encryptedDriveV3StoreRoundTripsCiphertextAcrossGroupMembers() async throws {
        let space = try Self.makeSpaceRef()
        let calls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: false))

        // Member A initializes the shared group vault in the group DID's shared repository.
        let aliceHost = try DriveV3GroupHost(
            calls: calls,
            groupDID: Self.groupDID,
            space: space
        )
        let aliceStore = DriveV3Store(
            space: space.uriString(),
            host: aliceHost,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )

        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        let initial = try await aliceStore.create(recoveryCode: recoveryCode)
        #expect(initial.sequence == 1)
        #expect(initial.entries.isEmpty)

        // Verify stored records live in the shared group repository under the group's Space
        // authority and NEVER contain the recovery code in plaintext.
        let storedSnapshot = await calls.storedRecords()
        #expect(storedSnapshot.keys.contains("\(Self.groupDID)|\(DriveV3Kind.vault.collection)|\(DriveV3Vault.recordKey)"))
        #expect(storedSnapshot.keys.contains("\(Self.groupDID)|\(DriveV3Kind.head.collection)|\(DriveV3Codec.headKey(1))"))

        let encodedAll = try JSONEncoder().encode(Array(storedSnapshot.values))
        let rawString = String(decoding: encodedAll, as: UTF8.self)
        #expect(!rawString.contains(recoveryCode))

        // Member B opens the same Space with an independent host/store instance and unlocks
        // Member A's shared vault cleanly using the team recovery code.
        let bobHost = try DriveV3GroupHost(
            calls: calls,
            groupDID: Self.groupDID,
            space: space
        )
        let bobStore = DriveV3Store(
            space: space.uriString(),
            host: bobHost,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        try await bobStore.unlock(recoveryCode: recoveryCode)
        let synced = try await bobStore.sync(from: nil)
        #expect(synced.sequence == 1)
        #expect(synced.entries.isEmpty)
    }

    // MARK: - PetrelGroups Team Drive Bridge

    @Test func teamDriveBridgeBuildsPrivateOrgAtgrpPolicyAndRoundTripsSummary() throws {
        let policy = try DriveV3TeamDriveBridge.makePrivatePolicy()
        #expect(policy.publicRead == false)
        #expect(policy.unlisted == true)
        #expect(policy.grants.count == 2)

        let unknown = try policy.asTypedUnknown()
        let decoded = try OrgAtgrpPolicy.decode(from: unknown)
        #expect(decoded.publicRead == false)
        #expect(decoded.unlisted == true)
        #expect(decoded.grants.count == 2)

        let summary = SpacePolicyHelper.summarizePolicy(.unexpected(unknown))
        #expect(
            summary == .group(
                publicRead: false,
                unlisted: true,
                grants: DriveV3TeamDriveBridge.defaultTeamRoles
            )
        )

        let createInput = try DriveV3TeamDriveBridge.makeCreateSpaceInput(skey: " team-design ")
        #expect(createInput.spaceType.description == DriveV3GroupHost.teamDriveSpaceType)
        #expect(createInput.skey?.description == "team-design")

        let returnedRef = try SpaceRef(
            uriString: "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/team-design"
        )
        #expect(
            DriveV3TeamDriveBridge.matchesCreatedSpace(
                returnedRef,
                groupDID: Self.groupDID,
                request: createInput
            )
        )
        let wrongKeyRef = try SpaceRef(
            uriString: "at:space/\(Self.groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/other-key"
        )
        #expect(
            !DriveV3TeamDriveBridge.matchesCreatedSpace(
                wrongKeyRef,
                groupDID: Self.groupDID,
                request: createInput
            )
        )

        // Rejects empty grants and duplicate roles (fail closed)
        #expect(throws: DriveError.wrongPolicy) {
            try DriveV3TeamDriveBridge.makePrivatePolicy(roles: [])
        }
        #expect(throws: DriveError.wrongPolicy) {
            try DriveV3TeamDriveBridge.makePrivatePolicy(roles: [
                SpaceGroupRoleGrant(role: "admin", read: true, write: true),
                SpaceGroupRoleGrant(role: "admin", read: true, write: false),
            ])
        }
    }

    @Test func teamDriveBridgeConstructsEncryptedStoreAndHostConfiguration() async throws {
        let hostConfig = try GroupHostConfiguration(origin: URL(string: "https://groups.tidder.online")!)
        #expect(hostConfig.serviceDID == "did:web:groups.tidder.online")
        #expect(hostConfig.proxyHeaderValue == "did:web:groups.tidder.online#atgrp")

        let space = try Self.makeSpaceRef()
        let policy = try DriveV3TeamDriveBridge.makePrivatePolicy()
        let calls = InMemoryGroupDriveCalls(policy: .unexpected(try policy.asTypedUnknown()))
        let store = try DriveV3TeamDriveBridge.makeEncryptedStore(
            groupDID: Self.groupDID,
            space: space,
            calls: calls,
            vaultStore: InMemoryDriveVaultKeyStore(),
            marks: InMemoryDriveV3MarkStore()
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        let state = try await store.create(recoveryCode: recoveryCode)
        #expect(state.sequence == 1)
    }

    // MARK: - Shared Policy Cache TTL, Coalescing & Fail-Closed Invalidation

    @Test func policyCacheHitsWithinTTLRefreshesAfterExpiryAndCoalescesInFlightRequests() async throws {
        let space = try Self.makeSpaceRef()
        let calls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: false))
        await calls.setGetSpaceDelay(.milliseconds(40))

        let host = try DriveV3GroupHost(
            calls: calls,
            groupDID: Self.groupDID,
            space: space,
            policyCacheTTL: .milliseconds(250)
        )

        // Concurrent checkPolicy calls coalesce into a single live getSpace RPC.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    try await host.checkPolicy()
                }
            }
            try await group.waitForAll()
        }
        #expect(await calls.getSpaceCallCount() == 1)

        // Subsequent calls within the TTL window hit the cache with zero additional RPCs.
        try await host.checkPolicy()
        _ = try await host.verifiedPolicySummary()
        #expect(await calls.getSpaceCallCount() == 1)

        // Forced refresh bypasses TTL and queries the server immediately.
        try await host.checkPolicy(forceRefresh: true)
        #expect(await calls.getSpaceCallCount() == 2)

        // After TTL expiry, the next checkPolicy refreshes from the server.
        try await Task.sleep(for: .milliseconds(300))
        try await host.checkPolicy()
        #expect(await calls.getSpaceCallCount() == 3)
    }

    @Test func policyCacheInvalidatesImmediatelyOnRevocationSpaceNotFoundAndAuthErrors() async throws {
        let space = try Self.makeSpaceRef()
        let calls = InMemoryGroupDriveCalls(policy: Self.makeGroupPolicy(publicRead: false))
        let host = try DriveV3GroupHost(
            calls: calls,
            groupDID: Self.groupDID,
            space: space,
            policyCacheTTL: .seconds(30)
        )

        // Warm the policy cache.
        try await host.checkPolicy()
        #expect(await calls.getSpaceCallCount() == 1)

        // An auth failure (403) during a regular host RPC immediately clears the policy cache.
        await calls.setListRecordsError(ATProtoXRPCError(error: "Forbidden", statusCode: 403))
        await #expect(throws: ATProtoXRPCError.self) {
            _ = try await host.list(.head, values: true)
        }
        await calls.setListRecordsError(nil)

        // Because the cache was invalidated, changing the policy to publicRead fails closed immediately
        // even though the 30-second TTL has not elapsed.
        await calls.setPolicy(Self.makeGroupPolicy(publicRead: true))
        await #expect(throws: DriveError.wrongPolicy) {
            try await host.checkPolicy()
        }
        #expect(await calls.getSpaceCallCount() == 2)

        // Restore valid policy, warm cache again, then simulate SpaceNotFound on forced refresh.
        await calls.setPolicy(Self.makeGroupPolicy(publicRead: false))
        try await host.checkPolicy()
        #expect(await calls.getSpaceCallCount() == 3)

        await calls.setGetSpaceError(ATProtoXRPCError(error: "SpaceNotFound", statusCode: 404))
        await #expect(throws: DriveError.notConfigured) {
            try await host.checkPolicy(forceRefresh: true)
        }
        #expect(await calls.getSpaceCallCount() == 4)

        // Subsequent non-forced checkPolicy must NOT reuse any stale cached entry.
        await #expect(throws: DriveError.notConfigured) {
            try await host.checkPolicy()
        }
        #expect(await calls.getSpaceCallCount() == 5)
    }
}

private actor InMemoryGroupDriveCalls: DriveV3Calls {
    private var policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion
    private var getSpaceError: (any Error)?
    private var listRecordsError: (any Error)?
    private var getSpaceDelay: Duration?
    private var getSpaceCalls = 0
    private var records: [String: (collection: NSID, rkey: RecordKey, value: ATProtocolUnknown)] = [:]
    private var blobs: [String: Data] = [:]
    private var revCounter = 0

    init(policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion) {
        self.policy = policy
    }

    func setPolicy(_ policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion) {
        self.policy = policy
    }

    func setGetSpaceError(_ error: (any Error)?) {
        self.getSpaceError = error
    }

    func setListRecordsError(_ error: (any Error)?) {
        self.listRecordsError = error
    }

    func setGetSpaceDelay(_ delay: Duration?) {
        self.getSpaceDelay = delay
    }

    func getSpaceCallCount() -> Int {
        getSpaceCalls
    }

    func storedRecords() -> [String: ATProtocolUnknown] {
        records.mapValues(\.value)
    }

    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
        getSpaceCalls += 1
        if let getSpaceDelay {
            try await Task.sleep(for: getSpaceDelay)
        }
        if let getSpaceError {
            throw getSpaceError
        }
        return ComAtprotoSpaceGetSpace.Output(space: input.space, policy: policy)
    }

    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        if let listRecordsError {
            throw listRecordsError
        }
        let prefix = input.collection.map { "\(input.repo.didString())|\($0.description)|" } ?? "\(input.repo.didString())|"
        let matching = try records
            .filter { $0.key.hasPrefix(prefix) }
            .sorted { $0.key < $1.key }
            .map { _, entry in
                try ComAtprotoSpaceListRecords.Record(
                    collection: entry.collection,
                    rkey: entry.rkey,
                    cid: CIDString(cidString: CID.fromBlob(Data(entry.rkey.description.utf8)).string),
                    value: input.excludeValues == true ? nil : entry.value
                )
            }
        return ComAtprotoSpaceListRecords.Output(cursor: nil, records: matching)
    }

    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
        let key = "\(input.repo.didString())|\(input.collection.description)|\(input.rkey.description)"
        guard let entry = records[key] else {
            throw ATProtoXRPCError(error: "RecordNotFound", statusCode: 404)
        }
        let uri = try input.space.recordURI(
            authorDID: input.repo.didString(),
            collection: input.collection.description,
            recordKey: input.rkey.description
        )
        return ComAtprotoSpaceGetRecord.Output(
            uri: uri,
            cid: try CIDString(cidString: CID.fromBlob(Data(key.utf8)).string),
            value: entry.value
        )
    }

    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
        throw ATProtoXRPCError(error: "RepoNotFound", statusCode: 404)
    }

    func getLatestCommit(_ input: ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        throw ATProtoXRPCError(error: "RepoNotFound", statusCode: 404)
    }

    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
        revCounter += 1
        for write in input.writes {
            switch write {
            case let .comAtprotoSpaceApplyWritesCreate(create):
                let rkey = try create.rkey ?? RecordKey(keyString: "auto-\(revCounter)")
                let key = "\(input.repo.didString())|\(create.collection.description)|\(rkey.description)"
                records[key] = (create.collection, rkey, create.value)
            case let .comAtprotoSpaceApplyWritesUpdate(update):
                let key = "\(input.repo.didString())|\(update.collection.description)|\(update.rkey.description)"
                records[key] = (update.collection, update.rkey, update.value)
            case let .comAtprotoSpaceApplyWritesDelete(delete):
                let key = "\(input.repo.didString())|\(delete.collection.description)|\(delete.rkey.description)"
                records.removeValue(forKey: key)
            }
        }
    }

    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
        let cid = CID.fromBlob(bytes)
        blobs[cid.string] = bytes
        return ComAtprotoRepoUploadBlob.Output(
            blob: Blob(
                type: "blob",
                ref: ATProtoLink(cid: cid),
                mimeType: "application/octet-stream",
                size: bytes.count
            )
        )
    }

    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
        guard let bytes = blobs[input.cid.string] else {
            throw ATProtoXRPCError(error: "BlobNotFound", statusCode: 404)
        }
        return bytes
    }
}
