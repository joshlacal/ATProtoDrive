import CryptoKit
import Foundation
import Petrel
import XCTest
@testable import ATProtoDrive
@testable import DriveCore

final class DriveSharedFolderTests: XCTestCase {

    // MARK: - Test Double Host

    actor FakeSharedSpaceHost: DriveSharedSpaceHost {
        private(set) var sharingKeys: [String: ATProtocolUnknown] = [:]
        private(set) var spaces: [String: SpaceRef] = [:]
        private(set) var memberGrants: [String: [(did: String, read: Bool, write: Bool)]] = [:]
        private(set) var removedMembers: [String: [String]] = [:]
        private(set) var records: [String: [String: [DriveV3Kind: [String: ATProtocolUnknown]]]] = [:]
        private(set) var blobs: [String: Data] = [:]
        private(set) var uploadedBlobCount = 0
        var ownerDID: String
        var onApply: (@Sendable () async throws -> Void)?

        init(ownerDID: String) {
            self.ownerDID = ownerDID
        }

        func seedBlob(_ data: Data) -> Blob {
            let cid = CID.fromBlob(data)
            blobs[cid.string] = data
            return Blob(ref: ATProtoLink(cid: cid), mimeType: "application/octet-stream", size: data.count)
        }

        func setOnApply(_ action: (@Sendable () async throws -> Void)?) {
            onApply = action
        }

        func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws {
            sharingKeys[did] = record
        }

        func fetchSharingKey(for did: String) async throws -> ATProtocolUnknown? {
            sharingKeys[did]
        }

        func createFolderSpace(skey: String) async throws -> SpaceRef {
            let ref = try SpaceRef(uriString: "at:space/\(ownerDID)/\(DriveSharedFolder.spaceType)/\(skey)")
            spaces[ref.uriString()] = ref
            return ref
        }

        func putMembers(_ members: [(did: String, read: Bool, write: Bool)], in space: SpaceRef) async throws {
            memberGrants[space.uriString(), default: []].append(contentsOf: members)
        }

        func removeMembers(_ dids: [String], from space: SpaceRef) async throws {
            removedMembers[space.uriString(), default: []].append(contentsOf: dids)
        }

        func listWriters(in space: SpaceRef) async throws -> [String: String] {
            let repos = records[space.uriString()] ?? [:]
            return Dictionary(uniqueKeysWithValues: repos.keys.map { ($0, "rev-1") })
        }

        func listRecords(in space: SpaceRef, repo: String, kind: DriveV3Kind) async throws -> [DriveV3Listed] {
            let entries = records[space.uriString()]?[repo]?[kind] ?? [:]
            return entries.sorted { $0.key < $1.key }.map { DriveV3Listed(key: $0.key, record: $0.value) }
        }

        func applyWrites(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
            let uri = space.uriString()
            for write in writes {
                switch write {
                case .create(let kind, let key, let record), .update(let kind, let key, let record):
                    records[uri, default: [:]][repo, default: [:]][kind, default: [:]][key] = record
                case .delete(let kind, let key):
                    records[uri]?[repo]?[kind]?[key] = nil
                }
            }
            if let hook = onApply {
                onApply = nil
                try await hook()
            }
        }

        func downloadBlob(cid: String, in space: SpaceRef, repo: String) async throws -> Data {
            guard let data = blobs[cid] else { throw DriveError.invalidBlock }
            return data
        }

        func uploadBlob(_ bytes: Data) async throws -> Blob {
            uploadedBlobCount += 1
            return seedBlob(bytes)
        }
    }

    // MARK: - Requirement 1: Sharing Identity (X25519 + ML-KEM-768 + Ed25519)

    func testSharingIdentityIsDeterministicAndRoundTripsPublicRecordAndHybridWrap() throws {
        let driveKey = Data(repeating: 0x42, count: 32)
        let space = "at:space/did:plc:alice/blue.catbird.drive.library/main"
        let keysA = try DriveV3Keys(drive: driveKey, space: space)
        let keysB = try DriveV3Keys(drive: driveKey, space: space)

        let idA = try keysA.sharingIdentity()
        let idB = try keysB.sharingIdentity()
        XCTAssertEqual(idA.publicKey, idB.publicKey)
        XCTAssertEqual(idA.publicKey.x25519PublicKey.count, 32)
        XCTAssertEqual(idA.publicKey.mlkem768PublicKey.count, MLKEM768.encapsulationKeyBytes)
        XCTAssertEqual(idA.publicKey.ed25519PublicKey.count, 32)

        // Public record serialization round-trip (`blue.catbird.drive.sharingKey/self`)
        let record = idA.publicKey.toRecord()
        let decoded = try DriveSharingPublicKey.fromRecord(record)
        XCTAssertEqual(decoded, idA.publicKey)

        // Hybrid X25519 + ML-KEM-768 folder key wrap/unwrap
        let recipientKeys = DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main")
        let recipientID = try recipientKeys.sharingIdentity()
        let folderKey = try DriveFolderKeyRecord.generateFolderKey()
        let folderSpaceURI = "at:space/did:plc:alice/blue.catbird.drive.folder/test-folder"

        let wrapped = try DriveSharingIdentity.wrapFolderKey(
            folderKey,
            for: "did:plc:bob",
            recipientKey: recipientID.publicKey,
            spaceURI: folderSpaceURI,
            keyVersion: 1
        )
        let unwrapped = try recipientID.unwrapFolderKey(wrapped, spaceURI: folderSpaceURI, keyVersion: 1)
        XCTAssertEqual(unwrapped, folderKey)

        // Wrong recipient identity cannot unwrap
        XCTAssertThrowsError(try idA.unwrapFolderKey(wrapped, spaceURI: folderSpaceURI, keyVersion: 1))
        // Wrong key version cannot unwrap
        XCTAssertThrowsError(try recipientID.unwrapFolderKey(wrapped, spaceURI: folderSpaceURI, keyVersion: 2))
    }

    // MARK: - Requirement 2: Contact Key Pinning & Safety Numbers

    func testContactKeyPinningBlocksChangedKeyAndCoversStateDigest() throws {
        let ownerKeys = DriveV3Keys.generate(space: "at:space/did:plc:alice/blue.catbird.drive.library/main")
        let bobKeys1 = DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main")
        let bobKeys2 = DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main")
        let bobPub1 = try bobKeys1.sharingIdentity().publicKey
        let bobPub2 = try bobKeys2.sharingIdentity().publicKey

        var pinStore = DrivePinStore()
        let baseDigest = DriveV3Codec.stateDigest([:])

        // First sight pins the key and updates the state digest
        let (firstResult, firstSealed) = try pinStore.evaluate(did: "did:plc:bob", observedKey: bobPub1, keys: ownerKeys)
        if case .newlyPinned(let pin) = firstResult {
            XCTAssertEqual(pin.publicKey, bobPub1)
        } else {
            XCTFail("Expected newlyPinned on first sight")
        }
        XCTAssertNotNil(firstSealed)
        let pinnedDigest = DriveV3Codec.stateDigest([:], extra: pinStore.sealedHashes)
        XCTAssertNotEqual(baseDigest, pinnedDigest)

        // Same key matches without creating a new pin
        let (matchResult, matchSealed) = try pinStore.evaluate(did: "did:plc:bob", observedKey: bobPub1, keys: ownerKeys)
        if case .matched = matchResult {} else { XCTFail("Expected matched for same key") }
        XCTAssertNil(matchSealed)

        // Changed key is flagged and blocks sharing until explicitly confirmed
        let (changedResult, changedSealed) = try pinStore.evaluate(did: "did:plc:bob", observedKey: bobPub2, keys: ownerKeys)
        if case .keyChanged(let existing, let observed) = changedResult {
            XCTAssertEqual(existing.publicKey, bobPub1)
            XCTAssertEqual(observed, bobPub2)
        } else {
            XCTFail("Expected keyChanged when contact key rotated")
        }
        XCTAssertNil(changedSealed)

        // Confirming the new key updates the pin and state digest
        _ = try pinStore.confirmChangedKey(for: "did:plc:bob", newKey: bobPub2, keys: ownerKeys, verified: true)
        let (afterConfirm, _) = try pinStore.evaluate(did: "did:plc:bob", observedKey: bobPub2, keys: ownerKeys)
        if case .matched(let pin) = afterConfirm {
            XCTAssertNotNil(pin.verifiedAt)
        } else {
            XCTFail("Expected matched after confirming changed key")
        }
        let updatedDigest = DriveV3Codec.stateDigest([:], extra: pinStore.sealedHashes)
        XCTAssertNotEqual(pinnedDigest, updatedDigest)

        // Safety number symmetry: compute(A, B) == compute(B, A)
        let alicePub = try ownerKeys.sharingIdentity().publicKey
        let snAB = DriveSafetyNumber.compute(localDID: "did:plc:alice", localKey: alicePub, remoteDID: "did:plc:bob", remoteKey: bobPub2)
        let snBA = DriveSafetyNumber.compute(localDID: "did:plc:bob", localKey: bobPub2, remoteDID: "did:plc:alice", remoteKey: alicePub)
        XCTAssertEqual(snAB, snBA)
        XCTAssertEqual(snAB.digits.count, 60)
        XCTAssertEqual(snAB.groups.count, 12)
    }

    // MARK: - Requirements 3 & 4: Folder Key Chain, Signed Member List & Limits

    func testMemberListEnforces100MemberAnd20EditorLimits() throws {
        let now = Date()
        let tooManyEditors = (0..<21).map { i in
            DriveSharedMember(did: "did:plc:editor\(i)", handle: nil, role: i == 0 ? .admin : .edit, addedAt: now)
        }
        XCTAssertThrowsError(try DriveSharedMemberList(members: tooManyEditors)) { error in
            XCTAssertEqual(error as? DriveError, .tooManyEditors)
        }

        let tooManyMembers = (0..<101).map { i in
            DriveSharedMember(did: "did:plc:member\(i)", handle: nil, role: i == 0 ? .admin : .view, addedAt: now)
        }
        XCTAssertThrowsError(try DriveSharedMemberList(members: tooManyMembers)) { error in
            XCTAssertEqual(error as? DriveError, .invalidReaders)
        }

        // Exactly 20 editors + 80 viewers = 100 members succeeds
        let maxValid = (0..<100).map { i in
            let role: DriveSharedRole = i == 0 ? .admin : (i < 20 ? .edit : .view)
            return DriveSharedMember(did: "did:plc:m\(i)", handle: nil, role: role, addedAt: now)
        }
        let list = try DriveSharedMemberList(members: maxValid)
        XCTAssertEqual(list.members.count, 100)
    }

    func testNewMemberWalksFolderKeyChainBackwards() throws {
        let spaceURI = "at:space/did:plc:alice/blue.catbird.drive.folder/project"
        let aliceID = try DriveV3Keys.generate(space: "s1").sharingIdentity()
        let bobID = try DriveV3Keys.generate(space: "s2").sharingIdentity()
        let carolID = try DriveV3Keys.generate(space: "s3").sharingIdentity()

        let key1 = try DriveFolderKeyRecord.generateFolderKey()
        let key2 = try DriveFolderKeyRecord.generateFolderKey()

        let members1 = try DriveSharedMemberList(members: [
            DriveSharedMember(did: "did:plc:alice", handle: "alice", role: .admin, addedAt: Date()),
            DriveSharedMember(did: "did:plc:bob", handle: "bob", role: .edit, addedAt: Date()),
        ])
        let rec1 = try DriveFolderKeyRecord.create(
            spaceURI: spaceURI, keyVersion: 1, folderKey: key1, previousKey: nil,
            memberList: members1,
            recipientKeys: ["did:plc:alice": aliceID.publicKey, "did:plc:bob": bobID.publicKey],
            ownerDID: "did:plc:alice", ownerIdentity: aliceID
        )

        // Carol joins at key version 2
        let members2 = try DriveSharedMemberList(members: members1.members + [
            DriveSharedMember(did: "did:plc:carol", handle: "carol", role: .view, addedAt: Date()),
        ])
        let rec2 = try DriveFolderKeyRecord.create(
            spaceURI: spaceURI, keyVersion: 2, folderKey: key2, previousKey: key1,
            memberList: members2,
            recipientKeys: [
                "did:plc:alice": aliceID.publicKey,
                "did:plc:bob": bobID.publicKey,
                "did:plc:carol": carolID.publicKey,
            ],
            ownerDID: "did:plc:alice", ownerIdentity: aliceID
        )

        let chain = try DriveFolderKeyRecord.unwrapKeyChain(
            records: [1: rec1, 2: rec2],
            for: "did:plc:carol",
            identity: carolID,
            ownerPublicKey: aliceID.publicKey,
            spaceURI: spaceURI
        )
        XCTAssertEqual(chain.latestVersion, 2)
        XCTAssertEqual(chain.keysByVersion[2], key2)
        XCTAssertEqual(chain.keysByVersion[1], key1)
    }

    // MARK: - Requirement 5: Deterministic Multi-Repo Merge

    func testConcurrentEditsProduceDeterministicWinnerAndConflictCopyWithZeroDataLoss() throws {
        let itemID = UUID()
        let vAlice = DriveV3Version(id: UUID(), date: Date(), size: 100, content: [
            DriveV3ContentRef(repo: "did:plc:alice", key: "k-alice", digest: Data(repeating: 1, count: 32)),
        ])
        let vDana = DriveV3Version(id: UUID(), date: Date(), size: 120, content: [
            DriveV3ContentRef(repo: "did:plc:dana", key: "k-dana", digest: Data(repeating: 2, count: 32)),
        ])

        let recAlice = DriveSharedItemRecord(
            item: DriveV3Item(id: itemID, parent: nil, name: "Budget.xlsx", kind: .file,
                              created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: [vAlice]),
            authorDID: "did:plc:alice",
            authorLabel: "Alice",
            vector: DriveVersionVector(["did:plc:alice": 2, "did:plc:dana": 1]),
            deletedAt: nil
        )
        let recDana = DriveSharedItemRecord(
            item: DriveV3Item(id: itemID, parent: nil, name: "Budget.xlsx", kind: .file,
                              created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: [vDana]),
            authorDID: "did:plc:dana",
            authorLabel: "Dana",
            vector: DriveVersionVector(["did:plc:alice": 1, "did:plc:dana": 2]),
            deletedAt: nil
        )

        let mergeAB = try DriveSharedMerger.merge(records: [recAlice, recDana])
        let mergeBA = try DriveSharedMerger.merge(records: [recDana, recAlice])
        XCTAssertEqual(mergeAB, mergeBA)

        // Alice wins tie-break (both maxCount == 2, "did:plc:alice" < "did:plc:dana")
        XCTAssertEqual(mergeAB.items[itemID]?.versions.last?.id, vAlice.id)
        // Dana's edit is preserved as a deterministic conflict copy
        XCTAssertEqual(mergeAB.conflictCopies.count, 1)
        let copy = try XCTUnwrap(mergeAB.conflictCopies.first)
        XCTAssertEqual(copy.copyItem.name, "Budget (Dana's copy).xlsx")
        XCTAssertEqual(copy.copyItem.versions.last?.id, vDana.id)
        XCTAssertNotNil(mergeAB.items[copy.copyItem.id])
    }

    func testThreeWayFolderMoveCycleResolvesDeterministicallyInEveryOrder() throws {
        let idA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let idC = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

        let recA = DriveSharedItemRecord(
            item: DriveV3Item(id: idA, parent: idB, name: "A", kind: .folder, created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: []),
            authorDID: "did:plc:alice", authorLabel: "Alice", vector: DriveVersionVector(["did:plc:alice": 1]), deletedAt: nil
        )
        let recB = DriveSharedItemRecord(
            item: DriveV3Item(id: idB, parent: idC, name: "B", kind: .folder, created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: []),
            authorDID: "did:plc:bob", authorLabel: "Bob", vector: DriveVersionVector(["did:plc:bob": 1]), deletedAt: nil
        )
        let recC = DriveSharedItemRecord(
            item: DriveV3Item(id: idC, parent: idA, name: "C", kind: .folder, created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: []),
            authorDID: "did:plc:carol", authorLabel: "Carol", vector: DriveVersionVector(["did:plc:carol": 1]), deletedAt: nil
        )

        let permutations = [
            [recA, recB, recC], [recA, recC, recB],
            [recB, recA, recC], [recB, recC, recA],
            [recC, recA, recB], [recC, recB, recA],
        ]
        var expected: DriveSharedMergeResult?
        for perm in permutations {
            let merged = try DriveSharedMerger.merge(records: perm)
            // Highest ID (idC) must move to root so all three folders are reachable
            XCTAssertNil(merged.items[idC]?.parent)
            XCTAssertEqual(merged.items[idB]?.parent, idC)
            XCTAssertEqual(merged.items[idA]?.parent, idB)
            if let expected {
                XCTAssertEqual(merged, expected)
            } else {
                expected = merged
            }
        }
    }

    func testSevenDayTombstonesAndDeletionVersusConcurrentContentEdit() throws {
        let now = Date()
        let eightDaysAgo = now.addingTimeInterval(-8 * 24 * 60 * 60)
        let deletedID = UUID()
        let vOld = DriveV3Version(id: UUID(), date: eightDaysAgo, size: 50, content: [
            DriveV3ContentRef(repo: "did:plc:alice", key: "old-content", digest: Data(repeating: 9, count: 32)),
        ])

        // Deletion beats concurrent rename-only edit
        let renameOnly = DriveSharedItemRecord(
            item: DriveV3Item(id: deletedID, parent: nil, name: "Renamed.txt", kind: .file, created: eightDaysAgo, modified: now, starred: false, trashedAt: nil, versions: [vOld]),
            authorDID: "did:plc:bob", authorLabel: "Bob", vector: DriveVersionVector(["did:plc:bob": 1]), deletedAt: nil
        )
        let tombstone = DriveSharedItemRecord(
            item: DriveV3Item(id: deletedID, parent: nil, name: "Original.txt", kind: .file, created: eightDaysAgo, modified: eightDaysAgo, starred: false, trashedAt: nil, versions: [vOld]),
            authorDID: "did:plc:alice", authorLabel: "Alice", vector: DriveVersionVector(["did:plc:alice": 1]), deletedAt: eightDaysAgo
        )

        let merged = try DriveSharedMerger.merge(records: [renameOnly, tombstone], now: now)
        XCTAssertNil(merged.items[deletedID])
        XCTAssertNotNil(merged.tombstones[deletedID])

        let reclaimable = DriveSharedMerger.reclaimableTombstoneContents(result: merged, authorDID: "did:plc:alice", now: now)
        XCTAssertEqual(reclaimable, ["old-content"])
    }

    // MARK: - Requirement 6 & Constraint 4: Safe Member Removal, Pre/Post-Write Key Check & Blob Reuse

    func testSafeMemberRemovalCopiesUniqueBlobsRotatesKeyAndBlocksRemovedEditor() async throws {
        let host = FakeSharedSpaceHost(ownerDID: "did:plc:alice")
        let service = DriveSharedFolderService(host: host)

        let aliceKeys = DriveV3Keys.generate(space: "at:space/did:plc:alice/blue.catbird.drive.library/main")
        let bobKeys = DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main")
        let carolKeys = DriveV3Keys.generate(space: "at:space/did:plc:carol/blue.catbird.drive.library/main")

        let aliceID = try await service.enableSharing(for: "did:plc:alice", driveKeys: aliceKeys)
        let bobID = try await service.enableSharing(for: "did:plc:bob", driveKeys: bobKeys)
        let carolID = try await service.enableSharing(for: "did:plc:carol", driveKeys: carolKeys)

        var pinStore = DrivePinStore()
        // Move an existing My Drive blob part into the shared folder without re-uploading it
        let partPlain = Data(repeating: 0xAB, count: 64)
        let partKey = Data(repeating: 0xCD, count: 32)
        let sealedPart = try DriveV3Part.seal(partPlain, key: partKey)
        let existingBlob = await host.seedBlob(sealedPart)
        let existingVersionID = UUID()
        let existingContent = DriveV3Content(
            version: existingVersionID,
            hashes: Data(SHA256.hash(data: partPlain)),
            body: .parts([DriveV3Content.Part(key: partKey, blocks: 1, blob: existingBlob)])
        )

        let created = try await service.createSharedFolder(
            ownerDID: "did:plc:alice",
            ownerHandle: "alice.bsky.social",
            driveKeys: aliceKeys,
            recipients: [
                ("did:plc:bob", "bob.bsky.social", .edit),
                ("did:plc:carol", "carol.bsky.social", .view),
            ],
            pinStore: &pinStore,
            existingContentsToMove: [(existingContent, 0)]
        )
        // Zero blobs re-uploaded when moving existing encrypted blob parts from My Drive!
        let uploadsAfterCreate = await host.uploadedBlobCount
        XCTAssertEqual(uploadsAfterCreate, 0)
        XCTAssertEqual(created.reusedContentRecords.count, 1)

        // Bob creates a file whose unique blob lives only in Bob's repo
        let bobPartData = Data(repeating: 0xEF, count: 128)
        let bobBlob = await host.seedBlob(bobPartData)
        let bobVersionID = UUID()
        let bobContent = DriveV3Content(
            version: bobVersionID,
            hashes: Data(repeating: 0x55, count: 32),
            body: .parts([DriveV3Content.Part(key: Data(repeating: 0x11, count: 32), blocks: 1, blob: bobBlob)])
        )
        let bobItem = DriveV3Item(
            id: UUID(), parent: nil, name: "BobNotes.txt", kind: .file,
            created: Date(), modified: Date(), starred: false, trashedAt: nil,
            versions: [DriveV3Version(id: bobVersionID, date: Date(), size: 128, content: [])]
        )

        // Alice removes Bob: unique blob is copied to Alice's account, folder key rotates to v2
        let removal = try await service.removeMember(
            did: "did:plc:bob",
            from: created.space,
            ownerDID: "did:plc:alice",
            ownerIdentity: aliceID,
            currentKeyVersion: 1,
            currentFolderKey: created.folderKey,
            currentMemberList: created.memberList,
            recipientKeys: [
                "did:plc:alice": aliceID.publicKey,
                "did:plc:carol": carolID.publicKey,
            ],
            removedEditorLastHead: 4,
            removedEditorItems: [bobItem],
            removedEditorContents: [bobVersionID: [bobContent]],
            ownerExistingBlobCIDs: []
        )

        XCTAssertEqual(removal.newKeyVersion, 2)
        XCTAssertEqual(removal.copiedBlobCIDs.count, 1)
        XCTAssertEqual(removal.rewrittenItems.count, 1)

        // Bob cannot unwrap folder key v2
        XCTAssertThrowsError(try removal.newFolderKeyRecord.open(
            for: "did:plc:bob",
            identity: bobID,
            ownerPublicKey: aliceID.publicKey,
            spaceURI: created.space.uriString()
        ))

        // Carol (still a member) can unwrap folder key v2 and see Bob's lastAcceptedHead == 4
        let carolOpened = try removal.newFolderKeyRecord.open(
            for: "did:plc:carol",
            identity: carolID,
            ownerPublicKey: aliceID.publicKey,
            spaceURI: created.space.uriString()
        )
        XCTAssertEqual(carolOpened.folderKey, removal.newFolderKey)
        XCTAssertTrue(carolOpened.memberList.acceptsHead(from: "did:plc:bob", sequence: 4))
        XCTAssertFalse(carolOpened.memberList.acceptsHead(from: "did:plc:bob", sequence: 5))
    }

    func testPreAndPostWriteKeyCheckResealsOnConcurrentRotationAndDetectsOmittedKey() async throws {
        let host = FakeSharedSpaceHost(ownerDID: "did:plc:alice")
        let service = DriveSharedFolderService(host: host)

        let aliceKeys = DriveV3Keys.generate(space: "at:space/did:plc:alice/blue.catbird.drive.library/main")
        let bobKeys = DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main")
        let aliceID = try await service.enableSharing(for: "did:plc:alice", driveKeys: aliceKeys)
        let bobID = try await service.enableSharing(for: "did:plc:bob", driveKeys: bobKeys)

        var pinStore = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: "did:plc:alice",
            ownerHandle: "alice.bsky.social",
            driveKeys: aliceKeys,
            recipients: [("did:plc:bob", "bob.bsky.social", .edit)],
            pinStore: &pinStore
        )

        // Simulate a concurrent key rotation to v2 occurring right as Bob commits his write
        let key2 = try DriveFolderKeyRecord.generateFolderKey()
        let key2Record = try DriveFolderKeyRecord.create(
            spaceURI: created.space.uriString(),
            keyVersion: 2,
            folderKey: key2,
            previousKey: created.folderKey,
            memberList: created.memberList,
            recipientKeys: [
                "did:plc:alice": aliceID.publicKey,
                "did:plc:bob": bobID.publicKey,
            ],
            ownerDID: "did:plc:alice",
            ownerIdentity: aliceID
        )
        let sealedKey2 = try key2Record.toRecord()
        await host.setOnApply {
            try await host.applyWrites(
                [.create(.folderKey, key: sealedKey2.key, sealedKey2.record)],
                in: created.space,
                repo: "did:plc:alice"
            )
        }

        let item = DriveV3Item(
            id: UUID(), parent: nil, name: "Plan.md", kind: .file,
            created: Date(), modified: Date(), starred: false, trashedAt: nil, versions: []
        )
        let writeResult = try await service.commitWithKeyCheck(
            items: [item],
            in: created.space,
            authorDID: "did:plc:bob",
            authorIdentity: bobID,
            ownerDID: "did:plc:alice",
            ownerPublicKey: aliceID.publicKey
        )
        XCTAssertEqual(writeResult.committedKeyVersion, 2)
        XCTAssertTrue(writeResult.resealedAfterRotation)

        // Signed head verification and omitted folder key detection
        let v3Head = DriveV3Head(sequence: 1, count: 1, digest: Data(repeating: 0x33, count: 32), commit: UUID())
        let signedHead = try DriveSharedHead.create(
            head: v3Head,
            authorDID: "did:plc:bob",
            keyVersion: 2,
            spaceURI: created.space.uriString(),
            identity: bobID
        )
        XCTAssertTrue(try signedHead.verify(
            spaceURI: created.space.uriString(),
            authorPublicKey: bobID.publicKey,
            memberList: created.memberList,
            ownerLatestKeyVersion: 2
        ))
        XCTAssertFalse(try signedHead.verify(
            spaceURI: created.space.uriString(),
            authorPublicKey: aliceID.publicKey,
            memberList: created.memberList,
            ownerLatestKeyVersion: 2
        ))
        XCTAssertThrowsError(try signedHead.verify(
            spaceURI: created.space.uriString(),
            authorPublicKey: bobID.publicKey,
            memberList: created.memberList,
            ownerLatestKeyVersion: 1
        )) { error in
            XCTAssertEqual(error as? DriveError, .folderKeyOmitted)
        }
    }

    // MARK: - Requirement 8: Plaintext Downgrade Guardrail in DriveShareSheet

    func testPlaintextDowngradeGuardrailBlocksSubmitUntilConfirmedOnEncryptedDrive() {
        XCTAssertTrue(DriveShareGuardrail.requiresPlaintextConfirmation(isEncrypted: true))
        XCTAssertFalse(DriveShareGuardrail.requiresPlaintextConfirmation(isEncrypted: false))

        // Encrypted drive without confirmation -> disabled
        XCTAssertFalse(DriveShareGuardrail.canSubmit(
            isEncrypted: true,
            confirmedPlaintextDowngrade: false,
            isBusy: false,
            hasRecipients: true,
            hasAccount: true
        ))

        // Encrypted drive with explicit confirmation -> enabled
        XCTAssertTrue(DriveShareGuardrail.canSubmit(
            isEncrypted: true,
            confirmedPlaintextDowngrade: true,
            isBusy: false,
            hasRecipients: true,
            hasAccount: true
        ))

        // Unencrypted drive -> does not require downgrade confirmation
        XCTAssertTrue(DriveShareGuardrail.canSubmit(
            isEncrypted: false,
            confirmedPlaintextDowngrade: false,
            isBusy: false,
            hasRecipients: true,
            hasAccount: true
        ))
    }

    func testDriveV3AEADRejectsNon32ByteKeys() throws {
        let plain = Data("shared-folder-payload".utf8)
        let aad = Data("blue.catbird.drive.folder|test".utf8)
        let validKey = Data(repeating: 0x42, count: 32)
        let sealed = try DriveV3AEAD.seal(plain, key: validKey, aad: aad)
        XCTAssertEqual(try DriveV3AEAD.open(sealed, key: validKey, aad: aad), plain)

        for invalidKey in [Data(), Data(repeating: 0x42, count: 31), Data(repeating: 0x42, count: 33)] {
            XCTAssertThrowsError(try DriveV3AEAD.seal(plain, key: invalidKey, aad: aad)) { error in
                XCTAssertEqual(error as? DriveError, .invalidData)
            }
            XCTAssertThrowsError(try DriveV3AEAD.open(sealed, key: invalidKey, aad: aad)) { error in
                XCTAssertEqual(error as? DriveError, .invalidData)
            }
        }
    }
}
