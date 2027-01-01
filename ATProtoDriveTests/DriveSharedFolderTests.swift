import CryptoKit
import Foundation
import os
import Petrel
import Testing
import XCTest
@testable import ATProtoDrive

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
        private(set) var listRecordsCount = 0
        private(set) var fetchedSharingKeyDIDs: [String] = []
        private(set) var downloadedBlobCIDs: [String] = []
        var ownerDID: String
        var onApply: (@Sendable () async throws -> Void)?
        var onFetchSharingKey: (@Sendable (String) async throws -> Void)?
        var onDownloadBlob: (@Sendable (String) async throws -> Void)?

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

        func setOnFetchSharingKey(_ action: (@Sendable (String) async throws -> Void)?) {
            onFetchSharingKey = action
        }

        func setOnDownloadBlob(_ action: (@Sendable (String) async throws -> Void)?) {
            onDownloadBlob = action
        }

        func resetListRecordsCount() {
            listRecordsCount = 0
        }

        func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws {
            sharingKeys[did] = record
        }

        func fetchSharingKey(for did: String) async throws -> ATProtocolUnknown? {
            fetchedSharingKeyDIDs.append(did)
            if let hook = onFetchSharingKey {
                try await hook(did)
            }
            return sharingKeys[did]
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
            listRecordsCount += 1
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
            downloadedBlobCIDs.append(cid)
            if let hook = onDownloadBlob {
                try await hook(cid)
            }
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

    // MARK: - Client Pooling, PDS Hoisting, Bounded Concurrency & Head-Only Key Check (#135)

    private actor ConcurrencyProbe {
        private let barrierCount: Int
        private var inFlight = 0
        private(set) var maxInFlight = 0
        private(set) var totalEntered = 0
        private var barrierOpened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        init(barrierCount: Int) {
            self.barrierCount = max(1, barrierCount)
        }

        func enter() async {
            totalEntered += 1
            inFlight += 1
            if inFlight > maxInFlight {
                maxInFlight = inFlight
            }
            if !barrierOpened {
                if inFlight >= barrierCount {
                    barrierOpened = true
                    let pending = waiters
                    waiters.removeAll()
                    for waiter in pending {
                        waiter.resume()
                    }
                } else {
                    await withCheckedContinuation { continuation in
                        if barrierOpened {
                            continuation.resume()
                        } else {
                            waiters.append(continuation)
                        }
                    }
                }
            }
        }

        func leave() {
            inFlight = max(0, inFlight - 1)
        }
    }

    private actor CancellationBarrier {
        private let expectedParked: Int
        private var parked = 0
        private var readyWaiters: [CheckedContinuation<Void, Never>] = []

        init(expectedParked: Int) {
            self.expectedParked = expectedParked
        }

        func markParked() {
            parked += 1
            if parked >= expectedParked {
                let pending = readyWaiters
                readyWaiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }
        }

        func waitUntilAllParked() async {
            if parked >= expectedParked { return }
            await withCheckedContinuation { continuation in
                if parked >= expectedParked {
                    continuation.resume()
                } else {
                    readyWaiters.append(continuation)
                }
            }
        }
    }

    private func makeTestAccount(did: String) async throws -> AccountStore.Account {
        let baseURL = try XCTUnwrap(URL(string: "https://account.example.com"))
        let client = await ATProtoClient(baseURL: baseURL)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        return AccountStore.Account(
            id: did,
            handle: "owner.test",
            client: client,
            credentials: credentials,
            authMode: .cab
        )
    }

    func testDriveSharedPetrelHostFetchSharingKeyReusesPooledClient() async throws {
        let ownerDID = "did:plc:ownerpool\(UUID().uuidString.prefix(8).lowercased())"
        let bobDID = "did:plc:bobpool\(UUID().uuidString.prefix(8).lowercased())"
        let carolDID = "did:plc:carolpool\(UUID().uuidString.prefix(8).lowercased())"
        let account = try await makeTestAccount(did: ownerDID)

        let bobIdentity = try DriveV3Keys.generate(space: "s-bob").sharingIdentity()
        let bobRecord = bobIdentity.publicKey.toRecord()
        let pdsVariantA = try XCTUnwrap(URL(string: "https://PDS.SHARED.EXAMPLE.COM:443/"))
        let pdsVariantB = try XCTUnwrap(URL(string: "https://pds.shared.example.com"))

        let createdClientCount = OSAllocatedUnfairLock(initialState: 0)
        let pool = PublicATProtoClientPool(maxOrigins: 4) { baseURL in
            createdClientCount.withLock { $0 += 1 }
            return await ATProtoClient(baseURL: baseURL)
        }

        let observedClientIDs = OSAllocatedUnfairLock(initialState: [ObjectIdentifier]())
        let observedAuthModes = OSAllocatedUnfairLock(initialState: [Bool]())
        let transport = DriveSharedPetrelHost.Transport(
            checkAccount: {},
            resolvePDSURL: { did in
                if did == bobDID {
                    return pdsVariantA
                }
                return pdsVariantB
            },
            getSharingKeyRecord: { client, _ in
                let isAnonymous = await client.authMode == .none
                observedClientIDs.withLock { $0.append(ObjectIdentifier(client)) }
                observedAuthModes.withLock { $0.append(isAnonymous) }
                let uri = try ATProtocolURI(uriString: "at://\(bobDID)/\(DriveSharingPublicKey.collection)/\(DriveSharingPublicKey.recordKey)")
                let output = ComAtprotoRepoGetRecord.Output(uri: uri, cid: nil, value: bobRecord)
                return (200, output)
            },
            getForeignSpaceBytes: { _, _, _ in
                throw DriveError.unsupportedServer
            }
        )

        let host = DriveSharedPetrelHost(
            account: account,
            publicClientPool: pool,
            transport: transport
        )

        let first = try await host.fetchSharingKey(for: bobDID)
        let second = try await host.fetchSharingKey(for: carolDID)
        let third = try await host.fetchSharingKey(for: bobDID)

        XCTAssertNotNil(first)
        XCTAssertNotNil(second)
        XCTAssertNotNil(third)
        XCTAssertEqual(createdClientCount.withLock { $0 }, 1)
        let cachedOrigins = await pool.cachedOriginCount
        XCTAssertEqual(cachedOrigins, 1)

        let ids = observedClientIDs.withLock { $0 }
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(observedAuthModes.withLock { $0 }, [true, true, true])
    }

    func testDriveSharedPetrelHostListRecordsResolvesForeignPDSOnceAcrossPages() async throws {
        let localDID = "did:plc:localreader\(UUID().uuidString.prefix(8).lowercased())"
        let ownerDID = "did:plc:foreignowner\(UUID().uuidString.prefix(8).lowercased())"
        let account = try await makeTestAccount(did: localDID)
        let space = try SpaceRef(uriString: "at:space/\(ownerDID)/\(DriveSharedFolder.spaceType)/multi-page")
        let foreignPDS = try XCTUnwrap(URL(string: "https://foreign-pds.example.com"))

        let cid = try CIDString(cidString: CID.fromBlob(Data([1, 2, 3])).string)
        let collection = try NSID(nsidString: DriveV3Kind.folderKey.collection)
        let page1 = ComAtprotoSpaceListRecords.Output(
            cursor: "cursor-2",
            records: [
                ComAtprotoSpaceListRecords.Record(
                    collection: collection,
                    rkey: try RecordKey(keyString: "1"),
                    cid: cid,
                    value: ATProtocolUnknown(data: .object(["v": .integer(1)]))
                ),
            ]
        )
        let page2 = ComAtprotoSpaceListRecords.Output(
            cursor: "cursor-3",
            records: [
                ComAtprotoSpaceListRecords.Record(
                    collection: collection,
                    rkey: try RecordKey(keyString: "2"),
                    cid: cid,
                    value: ATProtocolUnknown(data: .object(["v": .integer(2)]))
                ),
            ]
        )
        let page3 = ComAtprotoSpaceListRecords.Output(
            cursor: nil,
            records: [
                ComAtprotoSpaceListRecords.Record(
                    collection: collection,
                    rkey: try RecordKey(keyString: "3"),
                    cid: cid,
                    value: ATProtocolUnknown(data: .object(["v": .integer(3)]))
                ),
            ]
        )
        let page1Bytes = try JSONEncoder().encode(page1)
        let page2Bytes = try JSONEncoder().encode(page2)
        let page3Bytes = try JSONEncoder().encode(page3)

        let resolveCount = OSAllocatedUnfairLock(initialState: 0)
        let requestedCursors = OSAllocatedUnfairLock(initialState: [String?]())
        let transport = DriveSharedPetrelHost.Transport(
            checkAccount: {},
            resolvePDSURL: { did in
                XCTAssertEqual(did, ownerDID)
                resolveCount.withLock { $0 += 1 }
                return foreignPDS
            },
            getSharingKeyRecord: { _, _ in
                throw DriveError.unsupportedServer
            },
            getForeignSpaceBytes: { url, _, audience in
                XCTAssertEqual(audience, ownerDID)
                let cursor = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .first(where: { $0.name == "cursor" })?
                    .value
                requestedCursors.withLock { $0.append(cursor) }
                switch cursor {
                case nil:
                    return (page1Bytes, 200)
                case "cursor-2":
                    return (page2Bytes, 200)
                case "cursor-3":
                    return (page3Bytes, 200)
                default:
                    return (Data(), 400)
                }
            }
        )

        let host = DriveSharedPetrelHost(account: account, transport: transport)
        let listed = try await host.listRecords(in: space, repo: ownerDID, kind: .folderKey)

        XCTAssertEqual(resolveCount.withLock { $0 }, 1)
        XCTAssertEqual(requestedCursors.withLock { $0 }, [nil, "cursor-2", "cursor-3"])
        XCTAssertEqual(listed.map(\.key), ["1", "2", "3"])
    }

    func testCreateSharedFolderFetchesSharingKeysConcurrentlyInOrderAndRespectsPinChanges() async throws {
        let ownerDID = "did:plc:alicecreate\(UUID().uuidString.prefix(8).lowercased())"
        let host = FakeSharedSpaceHost(ownerDID: ownerDID)
        let service = DriveSharedFolderService(host: host)

        let ownerKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        _ = try await service.enableSharing(for: ownerDID, driveKeys: ownerKeys)

        let recipientDIDs = (0..<6).map { "did:plc:recip\($0)\(UUID().uuidString.prefix(6).lowercased())" }
        for did in recipientDIDs {
            let keys = DriveV3Keys.generate(space: "at:space/\(did)/blue.catbird.drive.library/main")
            _ = try await service.enableSharing(for: did, driveKeys: keys)
        }

        let probe = ConcurrencyProbe(barrierCount: DriveBlockRunner.defaultMaxConcurrency)
        await host.setOnFetchSharingKey { _ in
            await probe.enter()
            await probe.leave()
        }

        var pinStore = DrivePinStore()
        // Include owner DID, whitespace padding, and a duplicate recipient DID to verify normalization & deduplication.
        let recipients: [(did: String, handle: String?, role: DriveSharedRole)] = [
            (ownerDID, "owner.test", .admin),
            ("  \(recipientDIDs[0])  ", "r0.test", .edit),
            (recipientDIDs[1], "r1.test", .view),
            (" \(recipientDIDs[1]) ", "r1-dup.test", .edit),
            (recipientDIDs[2], "r2.test", .admin),
            (recipientDIDs[3], "r3.test", .view),
            (recipientDIDs[4], "r4.test", .edit),
            (recipientDIDs[5], "r5.test", .view),
        ]

        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "owner.test",
            driveKeys: ownerKeys,
            recipients: recipients,
            pinStore: &pinStore
        )

        let maxConcurrent = await probe.maxInFlight
        XCTAssertGreaterThan(maxConcurrent, 1)
        XCTAssertLessThanOrEqual(maxConcurrent, DriveBlockRunner.defaultMaxConcurrency)
        XCTAssertEqual(maxConcurrent, DriveBlockRunner.defaultMaxConcurrency)

        let fetchedDIDs = await host.fetchedSharingKeyDIDs
        XCTAssertEqual(fetchedDIDs.count, recipientDIDs.count)
        XCTAssertEqual(Set(fetchedDIDs), Set(recipientDIDs))

        // Member ordering is deterministic and preserves caller order; non-owner .admin is coerced to .edit.
        XCTAssertEqual(created.memberList.members.map(\.did), [ownerDID] + recipientDIDs)
        XCTAssertEqual(created.memberList.members[3].role, .edit)

        // Pin-change rejection is evaluated sequentially in recipient order.
        await host.setOnFetchSharingKey(nil)
        let rotatedKeys = DriveV3Keys.generate(space: "at:space/\(recipientDIDs[2])/blue.catbird.drive.library/rotated")
        _ = try await service.enableSharing(for: recipientDIDs[2], driveKeys: rotatedKeys)

        do {
            _ = try await service.createSharedFolder(
                ownerDID: ownerDID,
                ownerHandle: "owner.test",
                driveKeys: ownerKeys,
                recipients: recipientDIDs.map { ($0, nil, .view) },
                pinStore: &pinStore
            )
            XCTFail("Expected sharingKeyChanged error")
        } catch let error as DriveError {
            XCTAssertEqual(error, .sharingKeyChanged(did: recipientDIDs[2]))
        }

        // Missing sharing key error is also reported in recipient order.
        let missingA = "did:plc:missinga\(UUID().uuidString.prefix(6).lowercased())"
        let missingB = "did:plc:missingb\(UUID().uuidString.prefix(6).lowercased())"
        do {
            _ = try await service.createSharedFolder(
                ownerDID: ownerDID,
                ownerHandle: "owner.test",
                driveKeys: ownerKeys,
                recipients: [(missingA, nil, .view), (missingB, nil, .view)],
                pinStore: &pinStore
            )
            XCTFail("Expected recipientSharingNotEnabled error")
        } catch let error as DriveError {
            XCTAssertEqual(error, .recipientSharingNotEnabled(did: missingA))
        }
    }

    func testRemoveMemberCopiesUniqueBlobsConcurrentlyWithinBoundAndCancelsOnFailure() async throws {
        let ownerDID = "did:plc:aliceremove\(UUID().uuidString.prefix(8).lowercased())"
        let bobDID = "did:plc:bobremove\(UUID().uuidString.prefix(8).lowercased())"
        let carolDID = "did:plc:carolremove\(UUID().uuidString.prefix(8).lowercased())"
        let host = FakeSharedSpaceHost(ownerDID: ownerDID)
        let service = DriveSharedFolderService(host: host)

        let aliceKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        let bobKeys = DriveV3Keys.generate(space: "at:space/\(bobDID)/blue.catbird.drive.library/main")
        let carolKeys = DriveV3Keys.generate(space: "at:space/\(carolDID)/blue.catbird.drive.library/main")
        let aliceID = try await service.enableSharing(for: ownerDID, driveKeys: aliceKeys)
        _ = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)
        let carolID = try await service.enableSharing(for: carolDID, driveKeys: carolKeys)

        var pinStore = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: aliceKeys,
            recipients: [(bobDID, "bob.test", .edit), (carolDID, "carol.test", .view)],
            pinStore: &pinStore
        )

        // Seed 6 unique blobs for Bob + 1 blob already owned by Alice.
        let ownerExistingBlob = await host.seedBlob(Data(repeating: 0xAA, count: 64))
        let ownerExistingCID = try XCTUnwrap(ownerExistingBlob.ref?.cid.string)

        var bobItems: [DriveV3Item] = []
        var bobContents: [UUID: [DriveV3Content]] = [:]
        var expectedUniqueCIDs: [String] = []
        for idx in 0..<6 {
            let blob = await host.seedBlob(Data(repeating: UInt8(idx + 1), count: 96))
            let cid = try XCTUnwrap(blob.ref?.cid.string)
            expectedUniqueCIDs.append(cid)
            let versionID = UUID()
            var parts = [DriveV3Content.Part(key: Data(repeating: UInt8(idx + 10), count: 32), blocks: 1, blob: blob)]
            if idx == 0 {
                parts.append(DriveV3Content.Part(key: Data(repeating: 0x77, count: 32), blocks: 1, blob: ownerExistingBlob))
            }
            let blockCount = parts.reduce(0) { $0 + $1.blocks }
            bobContents[versionID] = [
                DriveV3Content(version: versionID, hashes: Data(repeating: UInt8(idx + 20), count: blockCount * 32), body: .parts(parts)),
            ]
            bobItems.append(DriveV3Item(
                id: UUID(),
                parent: nil,
                name: "File\(idx).bin",
                kind: .file,
                created: Date(),
                modified: Date(),
                starred: false,
                trashedAt: nil,
                versions: [DriveV3Version(id: versionID, date: Date(), size: 96, content: [])]
            ))
        }

        let probe = ConcurrencyProbe(barrierCount: DriveBlockRunner.defaultMaxConcurrency)
        await host.setOnDownloadBlob { _ in
            await probe.enter()
            await probe.leave()
        }

        let removal = try await service.removeMember(
            did: bobDID,
            from: created.space,
            ownerDID: ownerDID,
            ownerIdentity: aliceID,
            currentKeyVersion: 1,
            currentFolderKey: created.folderKey,
            currentMemberList: created.memberList,
            recipientKeys: [ownerDID: aliceID.publicKey, carolDID: carolID.publicKey],
            removedEditorLastHead: 7,
            removedEditorItems: bobItems,
            removedEditorContents: bobContents,
            ownerExistingBlobCIDs: [ownerExistingCID]
        )

        let maxConcurrent = await probe.maxInFlight
        XCTAssertGreaterThan(maxConcurrent, 1)
        XCTAssertLessThanOrEqual(maxConcurrent, DriveBlockRunner.defaultMaxConcurrency)
        XCTAssertEqual(maxConcurrent, DriveBlockRunner.defaultMaxConcurrency)
        XCTAssertEqual(removal.copiedBlobCIDs, expectedUniqueCIDs)
        XCTAssertEqual(removal.rewrittenItems.map(\.name), bobItems.map(\.name))

        // Failure case: when one blob transfer fails, remaining in-flight tasks are cancelled immediately.
        let failingCID = expectedUniqueCIDs[0]
        let cancellationBarrier = CancellationBarrier(expectedParked: DriveBlockRunner.defaultMaxConcurrency - 1)
        let cancelledCount = OSAllocatedUnfairLock(initialState: 0)
        await host.setOnDownloadBlob { cid in
            if cid == failingCID {
                await cancellationBarrier.waitUntilAllParked()
                throw DriveError.offline
            }
            await cancellationBarrier.markParked()
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(30))
            } onCancel: {
                cancelledCount.withLock { $0 += 1 }
            }
        }

        do {
            _ = try await service.removeMember(
                did: bobDID,
                from: created.space,
                ownerDID: ownerDID,
                ownerIdentity: aliceID,
                currentKeyVersion: 1,
                currentFolderKey: created.folderKey,
                currentMemberList: created.memberList,
                recipientKeys: [ownerDID: aliceID.publicKey, carolDID: carolID.publicKey],
                removedEditorLastHead: 7,
                removedEditorItems: bobItems,
                removedEditorContents: bobContents,
                ownerExistingBlobCIDs: [ownerExistingCID]
            )
            XCTFail("Expected DriveError.offline from failing blob download")
        } catch let error as DriveError {
            XCTAssertEqual(error, .offline)
        }

        XCTAssertEqual(cancelledCount.withLock { $0 }, DriveBlockRunner.defaultMaxConcurrency - 1)
    }

    func testCommitWithKeyCheckOpensOnceUncontendedSkipsHistoricalChainAndReusesRotatedKey() async throws {
        let ownerDID = "did:plc:alicehead\(UUID().uuidString.prefix(8).lowercased())"
        let bobDID = "did:plc:bobhead\(UUID().uuidString.prefix(8).lowercased())"
        let host = FakeSharedSpaceHost(ownerDID: ownerDID)

        let openedVersions = OSAllocatedUnfairLock(initialState: [Int]())
        let service = DriveSharedFolderService(host: host) { record, recipientDID, identity, ownerPublicKey, spaceURI in
            openedVersions.withLock { $0.append(record.keyVersion) }
            return try record.open(
                for: recipientDID,
                identity: identity,
                ownerPublicKey: ownerPublicKey,
                spaceURI: spaceURI
            )
        }

        let aliceKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        let bobKeys = DriveV3Keys.generate(space: "at:space/\(bobDID)/blue.catbird.drive.library/main")
        let aliceID = try await service.enableSharing(for: ownerDID, driveKeys: aliceKeys)
        let bobID = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)

        var pinStore = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: aliceKeys,
            recipients: [(bobDID, "bob.test", .edit)],
            pinStore: &pinStore
        )

        let key2 = try DriveFolderKeyRecord.generateFolderKey()
        let key2Record = try DriveFolderKeyRecord.create(
            spaceURI: created.space.uriString(),
            keyVersion: 2,
            folderKey: key2,
            previousKey: created.folderKey,
            memberList: created.memberList,
            recipientKeys: [ownerDID: aliceID.publicKey, bobDID: bobID.publicKey],
            ownerDID: ownerDID,
            ownerIdentity: aliceID
        )
        let sealedKey2 = try key2Record.toRecord()

        // Part A: Uncontended write at v2 with a corrupted historical v1 signature.
        // Walking the chain via unwrapKeyChain must fail, while commitWithKeyCheck must succeed with 1 open(...) call.
        let tamperedKey1 = DriveFolderKeyRecord(
            keyVersion: created.folderKeyRecord.keyVersion,
            ownerDID: created.folderKeyRecord.ownerDID,
            wrappedKeys: created.folderKeyRecord.wrappedKeys,
            sealedPreviousKey: created.folderKeyRecord.sealedPreviousKey,
            sealedMemberList: created.folderKeyRecord.sealedMemberList,
            signature: Data(repeating: 0x00, count: 64)
        )
        XCTAssertThrowsError(try DriveFolderKeyRecord.unwrapKeyChain(
            records: [1: tamperedKey1, 2: key2Record],
            for: bobDID,
            identity: bobID,
            ownerPublicKey: aliceID.publicKey,
            spaceURI: created.space.uriString()
        ))

        let sealedTamperedKey1 = try tamperedKey1.toRecord()
        try await host.applyWrites(
            [
                .update(.folderKey, key: sealedTamperedKey1.key, sealedTamperedKey1.record),
                .create(.folderKey, key: sealedKey2.key, sealedKey2.record),
            ],
            in: created.space,
            repo: ownerDID
        )

        await host.resetListRecordsCount()
        openedVersions.withLock { $0.removeAll() }

        let itemA = DriveV3Item(
            id: UUID(),
            parent: nil,
            name: "Uncontended.md",
            kind: .file,
            created: Date(),
            modified: Date(),
            starred: false,
            trashedAt: nil,
            versions: []
        )
        let uncontended = try await service.commitWithKeyCheck(
            items: [itemA],
            in: created.space,
            authorDID: bobDID,
            authorIdentity: bobID,
            ownerDID: ownerDID,
            ownerPublicKey: aliceID.publicKey
        )
        XCTAssertEqual(uncontended.committedKeyVersion, 2)
        XCTAssertFalse(uncontended.resealedAfterRotation)
        XCTAssertEqual(openedVersions.withLock { $0 }, [2])
        let uncontendedListCount = await host.listRecordsCount
        XCTAssertEqual(uncontendedListCount, 2)

        // Part B: Concurrent rotation (v2 -> v3) between applyWrites and the post-commit check.
        // Must open v2 once, detect v3, open v3 once and reuse it on retry without a 3rd open or 4th listRecords.
        let key3 = try DriveFolderKeyRecord.generateFolderKey()
        let key3Record = try DriveFolderKeyRecord.create(
            spaceURI: created.space.uriString(),
            keyVersion: 3,
            folderKey: key3,
            previousKey: key2,
            memberList: created.memberList,
            recipientKeys: [ownerDID: aliceID.publicKey, bobDID: bobID.publicKey],
            ownerDID: ownerDID,
            ownerIdentity: aliceID
        )
        let sealedKey3 = try key3Record.toRecord()
        await host.setOnApply {
            try await host.applyWrites(
                [.create(.folderKey, key: sealedKey3.key, sealedKey3.record)],
                in: created.space,
                repo: ownerDID
            )
        }

        await host.resetListRecordsCount()
        openedVersions.withLock { $0.removeAll() }

        let itemB = DriveV3Item(
            id: UUID(),
            parent: nil,
            name: "Rotated.md",
            kind: .file,
            created: Date(),
            modified: Date(),
            starred: false,
            trashedAt: nil,
            versions: []
        )
        let rotated = try await service.commitWithKeyCheck(
            items: [itemB],
            in: created.space,
            authorDID: bobDID,
            authorIdentity: bobID,
            ownerDID: ownerDID,
            ownerPublicKey: aliceID.publicKey
        )
        XCTAssertEqual(rotated.committedKeyVersion, 3)
        XCTAssertTrue(rotated.resealedAfterRotation)
        XCTAssertEqual(openedVersions.withLock { $0 }, [2, 3])
        let rotatedListCount = await host.listRecordsCount
        XCTAssertEqual(rotatedListCount, 3)
    }
}

// MARK: - Share Management, Clickable Deep Links & Autocomplete Tests (#111)

private actor ShareManagementTestMembers {
    typealias Member = ComAtprotoMemberspaceDefs.Member
    var grants: [Member] = []
    var putCallCount = 0

    func replace(with members: [Member]) {
        grants = members
    }

    func upsert(_ incoming: [Member]) {
        putCallCount += 1
        var byDID = Dictionary(grants.map { ($0.did.description, $0) }, uniquingKeysWith: { _, latest in latest })
        for member in incoming {
            byDID[member.did.description] = member
        }
        grants = byDID.values.sorted { $0.did.description < $1.did.description }
    }

    func list(_ input: ComAtprotoMemberspaceListMembers.Parameters) -> ComAtprotoMemberspaceListMembers.Output {
        let sorted = grants.sorted { $0.did.description < $1.did.description }
        if input.cursor == nil, sorted.count > 1 {
            return .init(cursor: "page2", members: Array(sorted.prefix(1)))
        }
        return .init(cursor: nil, members: Array(sorted.dropFirst(input.cursor == nil ? 0 : 1)))
    }
}

@Suite("Share Management, Deep Links, and Autocomplete")
struct DriveShareManagementTests {
    static let owner = "did:plc:abcdefghijklmnopqrstuvwx"
    static let alice = "did:plc:bcdefghijklmnopqrstuvwxy"
    static let bob = "did:plc:cdefghijklmnopqrstuvwxyz"
    static let carol = "did:plc:defghijklmnopqrstuvwxyza"

    @Test("DriveShareSummary derives readable titles, counts, and timestamps from catalog contents")
    func shareSummaryMetadata() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let empty = DriveShareSummary(catalog: DriveCatalog(), fallbackKey: "abcdef123456")
        #expect(empty.title == "Copy · abcdef12")
        #expect(empty.itemCount == 0)
        #expect(empty.itemCountLabel == "0 items")
        #expect(empty.createdAt == nil)

        let one = try await DriveFiles.text("hello", named: "Quarterly Plan.txt", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let oneSummary = DriveShareSummary(catalog: one.catalog, fallbackKey: "abcdef123456")
        #expect(oneSummary.title == "Quarterly Plan.txt")
        #expect(oneSummary.itemCount == 1)
        #expect(oneSummary.itemCountLabel == "1 item")
        #expect(oneSummary.createdAt != nil)

        let two = try await DriveFiles.text("notes", named: "Budget.txt", parent: nil, catalog: one.catalog, storage: folder.disk)
        let twoSummary = DriveShareSummary(catalog: two.catalog, fallbackKey: "abcdef123456")
        #expect(twoSummary.title == "Budget.txt, Quarterly Plan.txt")
        #expect(twoSummary.itemCount == 2)
        #expect(twoSummary.itemCountLabel == "2 items")

        let three = try await DriveFiles.text("slides", named: "Deck.txt", parent: nil, catalog: two.catalog, storage: folder.disk)
        let threeSummary = DriveShareSummary(catalog: three.catalog, fallbackKey: "abcdef123456")
        #expect(threeSummary.title == "Budget.txt + 2 more")
        #expect(threeSummary.itemCount == 3)
        #expect(threeSummary.metadataLine.contains("3 items"))

        var trashedCatalog = three.catalog
        try trashedCatalog.trash(three.selection)
        let afterTrash = DriveShareSummary(catalog: trashedCatalog, fallbackKey: "abcdef123456")
        #expect(afterTrash.itemCount == 2)
        #expect(afterTrash.title == "Budget.txt, Quarterly Plan.txt")
    }

    @Test("addReaders grants read-only access with full paginated readback verification")
    func addReadersPaginatedReadbackAndLostReply() async throws {
        let server = ShareManagementTestMembers()
        let aliceDID = try DID(didString: Self.alice)
        await server.replace(with: [.init(did: aliceDID, read: true, write: false)])

        let ref = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "existing-share")
        let access = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: {},
            list: { await server.list($0) },
            remove: { _ in Issue.record("Unexpected removal") }
        )

        let additions = try await DriveReaders.resolve("\(Self.bob), \(Self.carol)", owner: Self.owner) { _ in Self.bob }
        let updated = try await access.addReaders(additions) { input in
            #expect(input.space == ref)
            #expect(input.members.allSatisfy { $0.read && !$0.write })
            await server.upsert(input.members)
            throw URLError(.networkConnectionLost)
        }
        #expect(Set(updated.map(\.did)) == Set([Self.alice, Self.bob, Self.carol]))
        #expect(updated.allSatisfy { $0.read && !$0.write })
    }

    @Test("addReaders rejects policy failure, owner mismatch, and unconfirmed or escalated readback")
    func addReadersRejectsUnsafeStates() async throws {
        let server = ShareManagementTestMembers()
        let aliceDID = try DID(didString: Self.alice)
        let bobDID = try DID(didString: Self.bob)
        await server.replace(with: [.init(did: aliceDID, read: true, write: false)])

        let ref = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "policy-check")

        let invalidPolicyAccess = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: { throw DriveError.wrongPolicy },
            list: { await server.list($0) },
            remove: { _ in Issue.record("Unexpected removal") }
        )
        let bobReader = try await DriveReaders.resolve(Self.bob, owner: Self.owner) { _ in Self.bob }
        await #expect(throws: DriveError.wrongPolicy) {
            try await invalidPolicyAccess.addReaders(bobReader) { _ in
                Issue.record("Must not write when policy check fails")
            }
        }

        let wrongOwner = try await DriveReaders.resolve(Self.bob, owner: Self.alice) { _ in Self.bob }
        let validAccess = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: {},
            list: { await server.list($0) },
            remove: { _ in Issue.record("Unexpected removal") }
        )
        await #expect(throws: DriveError.accountChanged) {
            try await validAccess.addReaders(wrongOwner) { _ in
                Issue.record("Must not write on owner mismatch")
            }
        }

        let badReadbacks: [[ShareManagementTestMembers.Member]] = [
            [.init(did: aliceDID, read: true, write: false)],
            [.init(did: aliceDID, read: true, write: false), .init(did: bobDID, read: true, write: true)],
            [.init(did: bobDID, read: true, write: false)],
        ]
        for readback in badReadbacks {
            await server.replace(with: [.init(did: aliceDID, read: true, write: false)])
            await #expect(throws: DriveError.unconfirmedShare) {
                try await validAccess.addReaders(bobReader) { _ in
                    await server.replace(with: readback)
                }
            }
        }
    }

    @Test("deleteShare permits owned share copies and refuses personal, team, folder, and foreign spaces pre-network")
    func deleteShareGuardsProtectedAndForeignSpaces() async throws {
        let deleted = OSAllocatedUnfairLock(initialState: [String]())
        let forbiddenRefs = [
            try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.personalType, skey: "self"),
            try SpaceRef(spaceDID: Self.owner, spaceType: DriveV3GroupHost.teamDriveSpaceType, skey: "team-1"),
            try SpaceRef(spaceDID: Self.owner, spaceType: DriveSharedFolder.spaceType, skey: "folder-1"),
            try SpaceRef(spaceDID: Self.alice, spaceType: SpaceDriveStorage.shareType, skey: "foreign-share"),
        ]

        for ref in forbiddenRefs {
            await #expect(throws: DriveError.readOnly) {
                try await DriveShareAccess.deleteShare(ref: ref, owner: Self.owner) { input in
                    deleted.withLock { $0.append(input.space.uriString()) }
                    return 200
                }
            }
        }
        #expect(deleted.withLock { $0.isEmpty })

        let ownedShare = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "copy-123")
        try await DriveShareAccess.deleteShare(ref: ownedShare, owner: Self.owner) { input in
            deleted.withLock { $0.append(input.space.uriString()) }
            return 200
        }
        #expect(deleted.withLock { $0 } == [ownedShare.uriString()])
    }

    @Test("resolveDetailed reports specific per-entry issues while retaining valid entries and builds DriveReaders when clean")
    func resolveDetailedPerEntryIssuesAndValidConstruction() async throws {
        let input = "@alice.test, \(Self.owner), \(Self.bob), bob.test, @, did:invalid, missing.test, \(Self.carol)"
        let resolution = try await DriveReaders.resolveDetailed(
            input,
            owner: Self.owner,
            existingDIDs: [Self.carol]
        ) { handle in
            switch handle {
            case "alice.test": return Self.alice
            case "bob.test": return Self.bob
            default: throw URLError(.cannotFindHost)
            }
        }

        #expect(!resolution.isValid)
        #expect(resolution.readers == nil)
        #expect(resolution.batchIssue == nil)
        #expect(resolution.resolved.map(\.did) == [Self.alice, Self.bob])

        let reasons = resolution.issues.map(\.reason)
        #expect(reasons.contains(.ownAccount))
        #expect(reasons.contains(.duplicate(firstEntered: Self.bob)))
        #expect(reasons.contains(.invalidIdentifier))
        #expect(reasons.contains(.alreadyHasAccess))
        #expect(resolution.issues.contains(where: {
            if case .lookupFailed = $0.reason { return true }
            return false
        }))

        // Clean batch constructs a validated DriveReaders preserving exact entered order.
        let validResolution = try await DriveReaders.resolveDetailed(
            "@alice.test, \(Self.bob)",
            owner: Self.owner
        ) { handle in
            handle == "alice.test" ? Self.alice : Self.carol
        }
        #expect(validResolution.isValid)
        let builtReaders = try #require(validResolution.readers)
        #expect(builtReaders.owner == Self.owner)
        #expect(builtReaders.people.map(\.entered) == ["@alice.test", Self.bob])
        #expect(builtReaders.people.map(\.did) == [Self.alice, Self.bob])

        let empty = try await DriveReaders.resolveDetailed(" , ", owner: Self.owner) { _ in Self.alice }
        #expect(empty.batchIssue != nil)
        #expect(!empty.isValid)

        let tooMany = try await DriveReaders.resolveDetailed(
            Array(repeating: Self.alice, count: 101).joined(separator: ","),
            owner: Self.owner
        ) { _ in Self.alice }
        #expect(tooMany.batchIssue != nil)
        #expect(!tooMany.isValid)
    }

    @Test("DriveShareLink builds and parses share links while rejecting OAuth and non-share spaces")
    func shareDeepLinkRoundTripAndValidation() throws {
        let shareRef = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "share-abc")
        let url = try #require(DriveShareLink.url(for: shareRef))
        #expect(url.scheme == "blue.catbird.atprotodrive")
        #expect(url.host == "share")
        #expect(DriveShareLink.parse(url) == shareRef)
        #expect(DriveShareLink.parseAddressOrLink(url.absoluteString) == shareRef)
        #expect(DriveShareLink.parseAddressOrLink(shareRef.uriString()) == shareRef)

        // Alternate app scheme and path form support
        let altSchemeURL = try #require(URL(string: "atprotodrive://share?uri=\(shareRef.uriString())"))
        #expect(DriveShareLink.parse(altSchemeURL) == shareRef)
        let pathURL = try #require(URL(string: "blue.catbird.atprotodrive://share/\(Self.owner)/share-abc"))
        #expect(DriveShareLink.parse(pathURL) == shareRef)

        // Non-share space must not produce or parse as a share link
        let personalRef = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        #expect(DriveShareLink.url(for: personalRef) == nil)
        let badSpaceURL = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=\(personalRef.uriString())"))
        #expect(DriveShareLink.parse(badSpaceURL) == nil)
        #expect(DriveShareLink.parseAddressOrLink(personalRef.uriString()) == nil)

        // OAuth callback must never be intercepted as a share link
        let oauthCallback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?code=123&state=abc"))
        #expect(DriveShareLink.parse(oauthCallback) == nil)

        // Wrong scheme must be rejected
        let wrongScheme = try #require(URL(string: "https://example.com/share?uri=\(shareRef.uriString())"))
        #expect(DriveShareLink.parse(wrongScheme) == nil)
    }

    @Test("DriveHandleResolver resolves and caches handles per DID")
    func handleResolverCaching() async {
        actor Counter {
            var calls = 0
            func bump() { calls += 1 }
        }
        let counter = Counter()
        let resolver = DriveHandleResolver { did in
            await counter.bump()
            return did == Self.alice ? "@alice.bsky.social" : nil
        }

        let first = await resolver.resolveHandle(for: Self.alice)
        let second = await resolver.resolveHandle(for: Self.alice)
        #expect(first == "alice.bsky.social")
        #expect(second == "alice.bsky.social")
        #expect(await counter.calls == 1)

        let invalid = await resolver.resolveHandle(for: "not-a-did")
        #expect(invalid == nil)
        #expect(await counter.calls == 1)

        let batch = await resolver.resolveHandles(for: [Self.alice, Self.bob])
        #expect(batch == [Self.alice: "alice.bsky.social"])
    }

    @Test("Recent contacts and recipient autocomplete merge, deduplicate, and replace the active token")
    func recipientAutocompleteAndRecentContacts() async throws {
        let suiteName = "DriveShareManagementTests.recent.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DriveRecentContactsStore.record(
            [
                DriveShareContact(did: Self.alice, handle: "alice.test", displayName: "Alice", lastUsedAt: Date()),
                DriveShareContact(did: Self.owner, handle: "owner.test", displayName: "Owner", lastUsedAt: Date()),
            ],
            for: Self.owner,
            userDefaults: defaults
        )

        // Owner should never be stored as a recent recipient
        let stored = DriveRecentContactsStore.load(for: Self.owner, userDefaults: defaults)
        #expect(stored.map(\.did) == [Self.alice])

        let suggestions = await DriveRecipientAutocomplete.suggest(
            for: "carol.test, al",
            accountDID: Self.owner,
            excludedDIDs: [Self.carol],
            userDefaults: defaults,
            remoteSearch: { query, _ in
                #expect(query == "al")
                return [
                    DriveRecipientSuggestion(did: Self.alice, handle: "alice.test", displayName: "Alice", source: .network),
                    DriveRecipientSuggestion(did: Self.bob, handle: "albert.test", displayName: "Albert", source: .network),
                    DriveRecipientSuggestion(did: Self.carol, handle: "carol.test", displayName: "Carol", source: .network),
                ]
            }
        )

        // Recent Alice comes first (deduplicated against network), Bob follows, excluded Carol is omitted
        #expect(suggestions.map(\.did) == [Self.alice, Self.bob])
        #expect(suggestions.first?.source == .recent)
        #expect(suggestions.last?.source == .network)

        let applied = DriveRecipientAutocomplete.applying(suggestions[0], to: "carol.test, al")
        #expect(applied == "carol.test, alice.test, ")
    }

    @Test("DriveShareSummaryCache caches per account and space, coalesces concurrent loads, seeds from catalog, and evicts")
    func shareSummaryCacheCoalescingSeedingAndEviction() async throws {
        actor LoadCounter {
            private var counts: [String: Int] = [:]
            private var inFlightStarted = 0
            private var gateContinuation: CheckedContinuation<Void, Never>?

            func record(_ key: String) -> Int {
                counts[key, default: 0] += 1
                return counts[key, default: 0]
            }

            func count(for key: String) -> Int {
                counts[key, default: 0]
            }

            func startCoalescedLoad() async {
                inFlightStarted += 1
                if let continuation = gateContinuation {
                    gateContinuation = nil
                    continuation.resume()
                }
                try? await Task.sleep(for: .milliseconds(40))
            }

            func waitForCoalescedStart() async {
                if inFlightStarted > 0 { return }
                await withCheckedContinuation { continuation in
                    if inFlightStarted > 0 {
                        continuation.resume()
                    } else {
                        gateContinuation = continuation
                    }
                }
            }
        }

        let cache = DriveShareSummaryCache()
        let counter = LoadCounter()
        let refA = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "share-a")
        let refB = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "share-b")
        let refSeeded = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "share-seeded")

        let ownerSummary = DriveShareSummary(title: "Owner Copy", itemCount: 3, createdAt: nil)
        let aliceSummary = DriveShareSummary(title: "Alice Copy", itemCount: 1, createdAt: nil)

        // Repeated calls for the same account + space hit the cache without re-running the loader.
        let first = try await cache.summary(for: refA, accountDID: Self.owner) {
            _ = await counter.record("owner-a")
            return ownerSummary
        }
        let second = try await cache.summary(for: refA, accountDID: Self.owner) {
            _ = await counter.record("owner-a")
            return ownerSummary
        }
        #expect(first == ownerSummary)
        #expect(second == ownerSummary)
        #expect(await counter.count(for: "owner-a") == 1)

        // Account isolation: a different account DID for the same space URI has an independent cache slot.
        let aliceLoaded = try await cache.summary(for: refA, accountDID: Self.alice) {
            _ = await counter.record("alice-a")
            return aliceSummary
        }
        #expect(aliceLoaded == aliceSummary)
        #expect(await counter.count(for: "alice-a") == 1)
        #expect(await cache.cachedSummary(for: refA, accountDID: Self.owner) == ownerSummary)

        // Concurrent requests for the same (accountDID, spaceURI) coalesce into a single loader call.
        let coalescedSummary = DriveShareSummary(title: "Coalesced", itemCount: 5, createdAt: nil)
        async let callOne = cache.summary(for: refB, accountDID: Self.owner) {
            _ = await counter.record("owner-b")
            await counter.startCoalescedLoad()
            return coalescedSummary
        }
        await counter.waitForCoalescedStart()
        async let callTwo = cache.summary(for: refB, accountDID: Self.owner) {
            _ = await counter.record("owner-b")
            return coalescedSummary
        }
        let (resultOne, resultTwo) = try await (callOne, callTwo)
        #expect(resultOne == coalescedSummary)
        #expect(resultTwo == coalescedSummary)
        #expect(await counter.count(for: "owner-b") == 1)

        // Seeding from an already-loaded catalog populates the cache without invoking the loader.
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let saved = try await DriveFiles.text("content", named: "Report.txt", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let seeded = await cache.seed(catalog: saved.catalog, for: refSeeded, accountDID: Self.owner)
        #expect(seeded.title == "Report.txt")
        let loadedSeeded = try await cache.summary(for: refSeeded, accountDID: Self.owner) {
            _ = await counter.record("owner-seeded")
            return DriveShareSummary(title: "Unexpected", itemCount: 99, createdAt: nil)
        }
        #expect(loadedSeeded == seeded)
        #expect(await counter.count(for: "owner-seeded") == 0)

        // Targeted eviction and account-wide eviction clear entries without affecting other accounts.
        await cache.evict(ref: refA, accountDID: Self.owner)
        #expect(await cache.cachedSummary(for: refA, accountDID: Self.owner) == nil)
        #expect(await cache.cachedSummary(for: refA, accountDID: Self.alice) == aliceSummary)

        await cache.evictAll(for: Self.owner)
        #expect(await cache.cachedSummary(for: refB, accountDID: Self.owner) == nil)
        #expect(await cache.cachedSummary(for: refSeeded, accountDID: Self.owner) == nil)
        #expect(await cache.cachedSummary(for: refA, accountDID: Self.alice) == aliceSummary)
    }

    @Test("Foreign shared reads cache PDS URLs within TTL, refresh on expiry or transport failure, and verify active account once per RPC")
    func foreignReadPDSCacheAndSingleAccountCheck() async throws {
        actor ForeignReadProbe {
            var accountChecks = 0
            var pdsLookups = 0
            var fetchURLs: [URL] = []
            var accountChanged = false
            var failNextFetch = false
            var currentPDSURL: URL

            init(initialPDSURL: URL) {
                self.currentPDSURL = initialPDSURL
            }

            func checkAccount() throws {
                accountChecks += 1
                if accountChanged {
                    throw DriveError.accountChanged
                }
            }

            func resolvePDS() -> URL {
                pdsLookups += 1
                return currentPDSURL
            }

            func recordFetch(url: URL) throws -> (Data, Int) {
                fetchURLs.append(url)
                if failNextFetch {
                    failNextFetch = false
                    throw URLError(.cannotConnectToHost)
                }
                let output = ComAtprotoSpaceListRecords.Output(records: [])
                let data = try JSONEncoder().encode(output)
                return (data, 200)
            }

            func setFailNextFetch(newPDSURL: URL) {
                failNextFetch = true
                currentPDSURL = newPDSURL
            }

            func setAccountChanged(_ changed: Bool) {
                accountChanged = changed
            }
        }

        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        let pdsCache = DriveForeignPDSCache(
            cacheTTL: 60,
            maxEntries: 16,
            now: { clock.withLock { $0 } }
        )
        let initialPDSURL = try #require(URL(string: "https://pds-initial.example"))
        let probe = ForeignReadProbe(initialPDSURL: initialPDSURL)
        let foreignRef = try SpaceRef(spaceDID: Self.alice, spaceType: SpaceDriveStorage.shareType, skey: "foreign-1")

        let storage = try DriveSpaces.makeForeignReaderStorage(
            ref: foreignRef,
            pdsCache: pdsCache,
            checkAccount: {
                try await probe.checkAccount()
            },
            resolvePDS: { did in
                #expect(did == Self.alice)
                return await probe.resolvePDS()
            },
            fetch: { url, space, audience in
                #expect(space == foreignRef)
                #expect(audience == Self.alice)
                return try await probe.recordFetch(url: url)
            }
        )

        // Two full loads perform 4 listRecords RPCs (vault + revisions each) with 1 PDS lookup and 1 account check per RPC.
        await #expect(throws: DriveError.missing) { _ = try await storage.load() }
        await #expect(throws: DriveError.missing) { _ = try await storage.load() }
        #expect(await probe.pdsLookups == 1)
        let initialFetches = await probe.fetchURLs.count
        #expect(initialFetches == 4)
        #expect(await probe.accountChecks == initialFetches)

        // Advancing past the TTL triggers a fresh PDS lookup on the next RPC.
        clock.withLock { $0 = $0.addingTimeInterval(61) }
        await #expect(throws: DriveError.missing) { _ = try await storage.load() }
        #expect(await probe.pdsLookups == 2)
        #expect(await probe.accountChecks == probe.fetchURLs.count)

        // Transport failure against a cached PDS URL invalidates the cache, re-resolves, and retries once.
        let refreshedURL = try #require(URL(string: "https://pds-migrated.example"))
        await probe.setFailNextFetch(newPDSURL: refreshedURL)
        await #expect(throws: DriveError.missing) { _ = try await storage.load() }
        #expect(await probe.pdsLookups == 3)
        #expect(await probe.fetchURLs.last?.host == "pds-migrated.example")

        // Account mismatch fails immediately before any PDS lookup or network fetch.
        let lookupsBeforeMismatch = await probe.pdsLookups
        let fetchesBeforeMismatch = await probe.fetchURLs.count
        await probe.setAccountChanged(true)
        await #expect(throws: DriveError.accountChanged) {
            _ = try await storage.load()
        }
        #expect(await probe.pdsLookups == lookupsBeforeMismatch)
        #expect(await probe.fetchURLs.count == fetchesBeforeMismatch)
    }

    @Test("DriveReaders.resolveDetailed executes concurrently up to bound, preserves order and issues, and propagates cancellation")
    func resolveDetailedConcurrencyOrderingAndCancellation() async throws {
        actor LookupTracker {
            private var active = 0
            private var peak = 0
            private var started = 0
            private var waitTarget = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            func enter() -> Int {
                started += 1
                active += 1
                peak = max(peak, active)
                if waitTarget > 0, started >= waitTarget, let continuation = waitContinuation {
                    waitContinuation = nil
                    waitTarget = 0
                    continuation.resume()
                }
                return started
            }

            func leave() { active -= 1 }
            func stats() -> (peak: Int, started: Int) { (peak, started) }

            func waitForStarted(_ target: Int) async {
                if started >= target { return }
                waitTarget = target
                await withCheckedContinuation { continuation in
                    if started >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }
        }

        let mapping: [(entered: String, handle: String, did: String)] = (0..<8).map { index in
            let pad = String(repeating: Character(UnicodeScalar(97 + index)!), count: 24)
            return ("@user\(index).test", "user\(index).test", "did:plc:\(pad)")
        }
        let didByHandle = Dictionary(uniqueKeysWithValues: mapping.map { ($0.handle, $0.did) })
        let delayByHandle = Dictionary(uniqueKeysWithValues: mapping.enumerated().map { index, item in
            // Earlier handles take longer so concurrent lookups complete out of order.
            (item.handle, Duration.milliseconds(10 + (7 - index) * 8))
        })

        let tracker = LookupTracker()
        let mixedInput = (
            mapping.map(\.entered) + ["@dup-fast.test", Self.owner, Self.carol, "@", "missing.test"]
        ).joined(separator: ", ")

        let resolution = try await DriveReaders.resolveDetailed(
            mixedInput,
            owner: Self.owner,
            existingDIDs: [Self.carol]
        ) { handle in
            _ = await tracker.enter()
            do {
                if handle == "dup-fast.test" {
                    // Completes faster than user0.test but must still be classified as duplicate of @user0.test.
                    try await Task.sleep(for: .milliseconds(2))
                    await tracker.leave()
                    return mapping[0].did
                }
                if handle == "missing.test" {
                    try await Task.sleep(for: .milliseconds(5))
                    await tracker.leave()
                    throw URLError(.cannotFindHost)
                }
                try await Task.sleep(for: delayByHandle[handle] ?? .milliseconds(10))
                await tracker.leave()
                return didByHandle[handle] ?? ""
            } catch {
                await tracker.leave()
                throw error
            }
        }

        let stats = await tracker.stats()
        #expect(stats.peak > 1)
        #expect(stats.peak <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(resolution.resolved.map(\.entered) == mapping.map(\.entered))
        #expect(resolution.resolved.map(\.did) == mapping.map(\.did))
        #expect(resolution.issues.map(\.id) == [8, 9, 10, 11, 12])
        #expect(resolution.issues[0].reason == .duplicate(firstEntered: "@user0.test"))
        #expect(resolution.issues[1].reason == .ownAccount)
        #expect(resolution.issues[2].reason == .alreadyHasAccess)
        #expect(resolution.issues[3].reason == .invalidIdentifier)
        if case .lookupFailed = resolution.issues[4].reason {
            // Expected lookup failure classification.
        } else {
            Issue.record("Expected lookupFailed for missing.test, got \(resolution.issues[4].reason)")
        }

        // Cancellation propagates promptly and bounds started lookups.
        let cancelTracker = LookupTracker()
        let task = Task {
            try await DriveReaders.resolveDetailed(mapping.map(\.entered).joined(separator: ", "), owner: Self.owner) { handle in
                _ = await cancelTracker.enter()
                try await Task.sleep(for: .seconds(5))
                return didByHandle[handle] ?? ""
            }
        }
        await cancelTracker.waitForStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await cancelTracker.stats().started <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test("DriveRecentContactsStore caches decoded contacts in memory and DriveRecipientAutocomplete runs domain lookups concurrently")
    func recentContactsMemoryCacheAndParallelAutocomplete() async throws {
        final class CountingUserDefaults: UserDefaults, @unchecked Sendable {
            private let lock = NSLock()
            private var readsByKey: [String: Int] = [:]

            override func data(forKey defaultName: String) -> Data? {
                lock.withLock {
                    readsByKey[defaultName, default: 0] += 1
                }
                return super.data(forKey: defaultName)
            }

            func readCount(forKey key: String) -> Int {
                lock.withLock { readsByKey[key, default: 0] }
            }
        }

        actor OverlapGate {
            private var active = 0
            private var overlapped = false
            private var waiting: CheckedContinuation<Void, Never>?

            func enterAndAwaitOverlap() async {
                active += 1
                if active >= 2 {
                    overlapped = true
                    if let continuation = waiting {
                        waiting = nil
                        continuation.resume()
                    }
                    return
                }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await self.waitForPeer()
                    }
                    group.addTask {
                        try? await Task.sleep(for: .milliseconds(300))
                        await self.releaseWaiter()
                    }
                    await group.next()
                    group.cancelAll()
                }
            }

            func leave() {
                active = max(0, active - 1)
            }

            func didOverlap() -> Bool {
                overlapped
            }

            private func waitForPeer() async {
                if overlapped { return }
                await withCheckedContinuation { continuation in
                    if overlapped {
                        continuation.resume()
                    } else {
                        waiting = continuation
                    }
                }
            }

            private func releaseWaiter() {
                if let continuation = waiting {
                    waiting = nil
                    continuation.resume()
                }
            }
        }

        let suiteName = "DriveShareManagementTests.cache.\(UUID().uuidString)"
        let defaults = try #require(CountingUserDefaults(suiteName: suiteName))
        defer {
            DriveRecentContactsStore.invalidateCache(for: Self.owner, userDefaults: defaults)
            DriveRecentContactsStore.invalidateCache(for: Self.alice, userDefaults: defaults)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let storageKey = DriveRecentContactsStore.storageKey(for: Self.owner)
        DriveRecentContactsStore.record(
            [DriveShareContact(did: Self.alice, handle: "alice.custom.domain", displayName: "Alice", lastUsedAt: Date())],
            for: Self.owner,
            userDefaults: defaults
        )

        // Clear memory cache to simulate cold start, then verify repeated matching hits memory cache only.
        DriveRecentContactsStore.invalidateCache(for: Self.owner, userDefaults: defaults)
        let readsBeforeColdLoad = defaults.readCount(forKey: storageKey)
        let firstMatch = DriveRecentContactsStore.matching(query: "alice", for: Self.owner, userDefaults: defaults)
        let secondMatch = DriveRecentContactsStore.matching(query: "alice", for: Self.owner, userDefaults: defaults)
        let thirdMatch = DriveRecentContactsStore.matching(query: "custom", for: Self.owner, userDefaults: defaults)
        #expect(firstMatch.map(\.did) == [Self.alice])
        #expect(secondMatch.map(\.did) == [Self.alice])
        #expect(thirdMatch.map(\.did) == [Self.alice])
        #expect(defaults.readCount(forKey: storageKey) == readsBeforeColdLoad + 1)

        // Recording a new contact updates the in-memory cache immediately without extra UserDefaults reads.
        DriveRecentContactsStore.record(
            [DriveShareContact(did: Self.bob, handle: "bob.custom.domain", displayName: "Bob", lastUsedAt: Date().addingTimeInterval(10))],
            for: Self.owner,
            userDefaults: defaults
        )
        let updatedMatches = DriveRecentContactsStore.matching(query: "custom", for: Self.owner, userDefaults: defaults)
        #expect(updatedMatches.map(\.did) == [Self.bob, Self.alice])
        #expect(defaults.readCount(forKey: storageKey) == readsBeforeColdLoad + 1)

        // Account isolation: another account sees no contacts from Self.owner.
        #expect(DriveRecentContactsStore.matching(query: "custom", for: Self.alice, userDefaults: defaults).isEmpty)

        // Domain-like autocomplete queries run remoteSearch and resolveHandle concurrently.
        let gate = OverlapGate()
        let suggestions = await DriveRecipientAutocomplete.suggest(
            for: "carol.custom.domain",
            accountDID: Self.owner,
            userDefaults: defaults,
            remoteSearch: { query, _ in
                #expect(query == "carol.custom.domain")
                await gate.enterAndAwaitOverlap()
                await gate.leave()
                return [
                    DriveRecipientSuggestion(did: Self.alice, handle: "alice.custom.domain", displayName: "Alice", source: .network)
                ]
            },
            resolveHandle: { handle in
                #expect(handle == "carol.custom.domain")
                await gate.enterAndAwaitOverlap()
                await gate.leave()
                return Self.carol
            }
        )

        #expect(await gate.didOverlap())
        #expect(suggestions.map(\.did) == [Self.alice, Self.carol])
        #expect(suggestions.first?.source == .network)
        #expect(suggestions.last?.handle == "carol.custom.domain")
    }
}

@Suite("Mounted Shared Folder Overlay Tests")
struct MountedSharedFolderOverlayTests {
    private actor OverlaySharedHost: DriveSharedSpaceHost {
        var ownerDID: String
        var personalHosts: [String: DriveV3FakeHost] = [:]
        var sharingKeys: [String: ATProtocolUnknown] = [:]
        var records: [String: [String: [DriveV3Kind: [String: ATProtocolUnknown]]]] = [:]
        var blobs: [String: Data] = [:]
        var uploadedBlobCount = 0
        var failingSpaces: Set<String> = []

        init(ownerDID: String, personalHosts: [String: DriveV3FakeHost] = [:]) {
            self.ownerDID = ownerDID
            self.personalHosts = personalHosts
        }

        func setFailing(_ spaceURI: String, failing: Bool) {
            if failing {
                failingSpaces.insert(spaceURI)
            } else {
                failingSpaces.remove(spaceURI)
            }
        }

        func seedBlob(_ data: Data) -> Blob {
            let cid = CID.fromBlob(data)
            blobs[cid.string] = data
            return Blob(ref: ATProtoLink(cid: cid), mimeType: "application/octet-stream", size: data.count)
        }

        func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws {
            sharingKeys[did] = record
        }

        func fetchSharingKey(for did: String) async throws -> ATProtocolUnknown? {
            sharingKeys[did]
        }

        func createFolderSpace(skey: String) async throws -> SpaceRef {
            try SpaceRef(uriString: "at:space/\(ownerDID)/\(DriveSharedFolder.spaceType)/\(skey)")
        }

        func putMembers(_ members: [(did: String, read: Bool, write: Bool)], in space: SpaceRef) async throws {}

        func removeMembers(_ dids: [String], from space: SpaceRef) async throws {}

        func listWriters(in space: SpaceRef) async throws -> [String: String] {
            if failingSpaces.contains(space.uriString()) { throw DriveError.offline }
            let repos = records[space.uriString()] ?? [:]
            return Dictionary(uniqueKeysWithValues: repos.keys.map { ($0, "rev-1") })
        }

        func listRecords(in space: SpaceRef, repo: String, kind: DriveV3Kind) async throws -> [DriveV3Listed] {
            if failingSpaces.contains(space.uriString()) { throw DriveError.offline }
            let entries = records[space.uriString()]?[repo]?[kind] ?? [:]
            return entries.sorted { $0.key < $1.key }.map { DriveV3Listed(key: $0.key, record: $0.value) }
        }

        func applyWrites(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
            let uri = space.uriString()
            if failingSpaces.contains(uri) { throw DriveError.offline }
            for write in writes {
                switch write {
                case .create(let kind, let key, let record), .update(let kind, let key, let record):
                    records[uri, default: [:]][repo, default: [:]][kind, default: [:]][key] = record
                case .delete(let kind, let key):
                    records[uri]?[repo]?[kind]?[key] = nil
                }
            }
        }

        func downloadBlob(cid: String, in space: SpaceRef, repo: String) async throws -> Data {
            if failingSpaces.contains(space.uriString()) { throw DriveError.offline }
            if let bytes = blobs[cid] { return bytes }
            if let personalHost = personalHosts[repo], let bytes = await personalHost.blobs[cid] {
                return bytes
            }
            throw DriveError.invalidBlock
        }

        func uploadBlob(_ bytes: Data) async throws -> Blob {
            uploadedBlobCount += 1
            let cid = CID.fromBlob(bytes)
            blobs[cid.string] = bytes
            return Blob(ref: ATProtoLink(cid: cid), mimeType: "application/octet-stream", size: bytes.count)
        }
    }

    private func makeStorage(
        host: DriveV3FakeHost,
        root: URL,
        space: String = DriveV3Mac.space,
        code: String,
        coordinator: DriveSharedFolderCoordinator? = nil
    ) throws -> DriveV3Storage {
        let vaults = InMemoryDriveVaultKeyStore()
        try vaults.setRecoveryCode(code, for: space)
        let marks = InMemoryDriveV3MarkStore()
        let store = DriveV3Store(space: space, host: host, vaultStore: vaults, marks: marks)
        let dir = root.appending(path: "Desk-\(UUID().uuidString)")
        return DriveV3Storage(
            store: store,
            vaultStore: vaults,
            journal: DriveV3Journal(file: dir.appending(path: "journal.json")),
            known: DriveV3StateFile(url: dir.appending(path: "state.json"), space: space),
            sharedCoordinator: coordinator
        )
    }

    @Test("DriveV3Storage persists sharedMount on commit and sealed TOFU DrivePinStore across restarts")
    func sharedMountAndPinStorePersistAcrossRestart() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let host = DriveV3FakeHost()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let storage1 = try makeStorage(host: host, root: files.root, code: code)
        let initial = try await storage1.create(recoveryCode: code)

        // Commit a .shared folder with DriveSharedMount directly via save(_:replacing:)
        let mount = DriveSharedMount(
            spaceURI: "at:space/did:plc:alice/\(DriveSharedFolder.spaceType)/design-docs",
            ownerDID: "did:plc:alice",
            latestKeyVersion: 2,
            role: .edit,
            memberCount: 3,
            isEncrypted: true
        )
        let folderID = UUID()
        var draft = initial
        draft.items[folderID] = DriveItem(
            id: folderID,
            parent: nil,
            name: "Design Docs",
            kind: .shared,
            date: Date(),
            versions: [],
            sharedMount: mount
        )
        _ = try await storage1.save(draft, replacing: initial)

        // Persist a sealed TOFU pin in the personal v3 Space
        let keys = try await storage1.store.keys()
        let bobIdentity = try DriveV3Keys.generate(space: "at:space/did:plc:bob/blue.catbird.drive.library/main").sharingIdentity()
        var pinStore = try await storage1.loadPinStore()
        let (_, sealedPin) = try pinStore.evaluate(did: "did:plc:bob", observedKey: bobIdentity.publicKey, keys: keys)
        let requiredPin = try #require(sealedPin)
        try await storage1.savePin(requiredPin, updating: pinStore)

        // Fresh storage instance (simulating app restart with empty memory)
        let storage2 = try makeStorage(host: host, root: files.root, code: code)
        let reloaded = try await storage2.load()
        let reloadedFolder = try #require(reloaded.items[folderID])
        #expect(reloadedFolder.kind == .shared)
        #expect(reloadedFolder.sharedMount == mount)

        let reloadedPins = try await storage2.loadPinStore()
        #expect(reloadedPins.pins["did:plc:bob"]?.publicKey == bobIdentity.publicKey)
    }

    @Test("Sharing an existing folder moves its subtree with zero blob re-uploads and syncs bidirectionally via coordinator")
    func shareExistingFolderMovesSubtreeAndSyncsBidirectionally() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let ownerDID = "did:plc:aliceoverlay"
        let bobDID = "did:plc:boboverlay"
        let ownerV3Host = DriveV3FakeHost()
        let bobV3Host = DriveV3FakeHost()
        let sharedHost = OverlaySharedHost(
            ownerDID: ownerDID,
            personalHosts: [ownerDID: ownerV3Host, bobDID: bobV3Host]
        )
        let service = DriveSharedFolderService(host: sharedHost)

        let ownerCode = try DriveSpaceCipher.generateRecoveryCode()
        let ownerCoordinator = DriveSharedFolderCoordinator(localDID: ownerDID, service: service)
        let ownerStorage = try makeStorage(
            host: ownerV3Host,
            root: files.root,
            space: "at:space/\(ownerDID)/blue.catbird.drive.library/main",
            code: ownerCode,
            coordinator: ownerCoordinator
        )
        let ownerInitial = try await ownerStorage.create(recoveryCode: ownerCode)

        let bobCode = try DriveSpaceCipher.generateRecoveryCode()
        let bobCoordinator = DriveSharedFolderCoordinator(localDID: bobDID, service: service)
        let bobStorage = try makeStorage(
            host: bobV3Host,
            root: files.root,
            space: "at:space/\(bobDID)/blue.catbird.drive.library/main",
            code: bobCode,
            coordinator: bobCoordinator
        )
        _ = try await bobStorage.create(recoveryCode: bobCode)

        let ownerKeys = try await ownerStorage.store.keys()
        let bobKeys = try await bobStorage.store.keys()
        _ = try await service.enableSharing(for: ownerDID, driveKeys: ownerKeys)
        _ = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)

        // Owner creates a regular folder containing a file in My Drive.
        let payloadText = "Hello encrypted shared folder!"
        let payload = Data(payloadText.utf8)
        let folderID = UUID()
        var draft = ownerInitial
        draft.items[folderID] = DriveItem(id: folderID, parent: nil, name: "Product", kind: .folder, date: Date(), versions: [])
        let withFolder = try await ownerStorage.save(draft, replacing: ownerInitial)
        let textChange = try await DriveFiles.text(
            payloadText,
            named: "Roadmap.txt",
            parent: folderID,
            catalog: withFolder,
            storage: ownerStorage
        )
        let fileID = try #require(textChange.selection.first)

        // Collect subtree and create shared folder with zero blob re-uploads.
        let subtree = try await ownerStorage.collectSubtreeForSharing(folderID: folderID)
        #expect(subtree.items.count == 1)
        #expect(subtree.items[0].id == fileID)
        #expect(subtree.items[0].parent == nil)

        var ownerPins = try await ownerStorage.loadPinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: ownerKeys,
            recipients: [(bobDID, "bob.test", .edit)],
            pinStore: &ownerPins,
            existingContentsToMove: subtree.contents,
            existingItemsToMove: subtree.items
        )
        #expect(await sharedHost.uploadedBlobCount == 0)
        try await ownerStorage.savePins(created.newPins, updating: ownerPins)
        let ownerAfterShare = try await ownerStorage.convertFolderToShared(
            folderID: folderID,
            mount: created.mount,
            removingMovedIDs: Set(subtree.items.map(\.id))
        )
        #expect(ownerAfterShare.items[folderID]?.kind == .shared)
        #expect(ownerAfterShare.items[fileID]?.parent == folderID)

        // Recipient mounts the shared folder and reads the moved file through DriveV3Storage overlay.
        let bobMount = DriveSharedMount(
            spaceURI: created.space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: 1,
            role: .edit,
            memberCount: 2,
            isEncrypted: true
        )
        let (bobFolder, bobLoaded) = try await bobStorage.mountSharedFolder(name: "Product", parent: nil, mount: bobMount)
        let bobFile = try #require(bobLoaded.items[fileID])
        #expect(bobFile.parent == bobFolder.id)
        let bobVersion = try #require(bobFile.current)
        let decrypted = try await DriveFiles.read(bobVersion, from: bobStorage, maximum: 1 << 20)
        #expect(decrypted == payload)

        // Recipient commits a new file inside the mounted shared folder; owner sees it on load().
        let replyText = "Bob's notes from Finder"
        let replyPayload = Data(replyText.utf8)
        let replyChange = try await DriveFiles.text(
            replyText,
            named: "BobNotes.txt",
            parent: bobFolder.id,
            catalog: bobLoaded,
            storage: bobStorage
        )
        let replyID = try #require(replyChange.selection.first)

        let ownerReloaded = try await ownerStorage.load()
        let ownerSeesReply = try #require(ownerReloaded.items[replyID])
        #expect(ownerSeesReply.parent == folderID)
        let ownerReplyVersion = try #require(ownerSeesReply.current)
        let ownerReplyBytes = try await DriveFiles.read(ownerReplyVersion, from: ownerStorage, maximum: 1 << 20)
        #expect(ownerReplyBytes == replyPayload)
    }

    @Test("Degraded foreign PDS does not block personal load or commit and surfaces per-folder warning")
    func degradedForeignPDSIsolatedFromPersonalDrive() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let ownerDID = "did:plc:alicedegraded"
        let bobDID = "did:plc:bobdegraded"
        let sharedHost = OverlaySharedHost(ownerDID: ownerDID)
        let service = DriveSharedFolderService(host: sharedHost)

        let bobV3Host = DriveV3FakeHost()
        let bobCode = try DriveSpaceCipher.generateRecoveryCode()
        let bobCoordinator = DriveSharedFolderCoordinator(localDID: bobDID, service: service)
        let bobStorage = try makeStorage(
            host: bobV3Host,
            root: files.root,
            space: "at:space/\(bobDID)/blue.catbird.drive.library/main",
            code: bobCode,
            coordinator: bobCoordinator
        )
        _ = try await bobStorage.create(recoveryCode: bobCode)

        let ownerKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        let bobKeys = try await bobStorage.store.keys()
        _ = try await service.enableSharing(for: ownerDID, driveKeys: ownerKeys)
        _ = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)

        var pins = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: ownerKeys,
            recipients: [(bobDID, "bob.test", .edit)],
            pinStore: &pins
        )
        let bobMount = DriveSharedMount(
            spaceURI: created.space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: 1,
            role: .edit,
            memberCount: 2,
            isEncrypted: true
        )
        let (mountedFolder, _) = try await bobStorage.mountSharedFolder(name: "Foreign", parent: nil, mount: bobMount)

        // Simulate unreachable foreign PDS.
        await sharedHost.setFailing(created.space.uriString(), failing: true)

        let loaded = try await bobStorage.load()
        #expect(loaded.items[mountedFolder.id]?.kind == .shared)
        let warnings = await bobStorage.sharedMountWarnings()
        let warning = try #require(warnings[mountedFolder.id])
        #expect(!warning.isSecurityHalt)

        // Personal commit must still succeed while foreign PDS is offline.
        var personalDraft = loaded
        let personalFolderID = UUID()
        personalDraft.items[personalFolderID] = DriveItem(
            id: personalFolderID,
            parent: nil,
            name: "Personal Notes",
            kind: .folder,
            date: Date(),
            versions: []
        )
        let committed = try await bobStorage.save(personalDraft, replacing: loaded)
        #expect(committed.items[personalFolderID]?.name == "Personal Notes")
    }

    @Test("Tampered folderKey signature surfaces security halt and blocks writes to mounted folder")
    func tamperedFolderKeySignatureHaltsWrites() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let ownerDID = "did:plc:alicetamper"
        let bobDID = "did:plc:bobtamper"
        let sharedHost = OverlaySharedHost(ownerDID: ownerDID)
        let service = DriveSharedFolderService(host: sharedHost)

        let bobV3Host = DriveV3FakeHost()
        let bobCode = try DriveSpaceCipher.generateRecoveryCode()
        let bobCoordinator = DriveSharedFolderCoordinator(localDID: bobDID, service: service)
        let bobStorage = try makeStorage(
            host: bobV3Host,
            root: files.root,
            space: "at:space/\(bobDID)/blue.catbird.drive.library/main",
            code: bobCode,
            coordinator: bobCoordinator
        )
        _ = try await bobStorage.create(recoveryCode: bobCode)

        let ownerKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        let bobKeys = try await bobStorage.store.keys()
        _ = try await service.enableSharing(for: ownerDID, driveKeys: ownerKeys)
        _ = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)

        var pins = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: ownerKeys,
            recipients: [(bobDID, "bob.test", .edit)],
            pinStore: &pins
        )
        let bobMount = DriveSharedMount(
            spaceURI: created.space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: 1,
            role: .edit,
            memberCount: 2,
            isEncrypted: true
        )
        let (mountedFolder, _) = try await bobStorage.mountSharedFolder(name: "Tampered", parent: nil, mount: bobMount)

        // Corrupt the owner's folderKey signature on the server.
        let tampered = DriveFolderKeyRecord(
            keyVersion: created.folderKeyRecord.keyVersion,
            ownerDID: created.folderKeyRecord.ownerDID,
            wrappedKeys: created.folderKeyRecord.wrappedKeys,
            sealedPreviousKey: created.folderKeyRecord.sealedPreviousKey,
            sealedMemberList: created.folderKeyRecord.sealedMemberList,
            signature: Data(repeating: 0x00, count: 64)
        )
        let sealedTampered = try tampered.toRecord()
        try await sharedHost.applyWrites(
            [.update(.folderKey, key: sealedTampered.key, sealedTampered.record)],
            in: created.space,
            repo: ownerDID
        )

        let loaded = try await bobStorage.load()
        let warnings = await bobStorage.sharedMountWarnings()
        let warning = try #require(warnings[mountedFolder.id])
        #expect(warning.isSecurityHalt)

        // Attempting to write into the halted mounted folder must fail rather than sealing under an unverified key.
        var draft = loaded
        let newFolderID = UUID()
        draft.items[newFolderID] = DriveItem(
            id: newFolderID,
            parent: mountedFolder.id,
            name: "Blocked",
            kind: .folder,
            date: Date(),
            versions: []
        )
        await #expect(throws: DriveError.self) {
            _ = try await bobStorage.save(draft, replacing: loaded)
        }
    }

    @Test("addMember and changeMemberRole support inviting, promoting, and demoting with key rotation")
    func addMemberAndRoleChanges() async throws {
        let ownerDID = "did:plc:alicemember"
        let bobDID = "did:plc:bobmember"
        let carolDID = "did:plc:carolmember"
        let sharedHost = OverlaySharedHost(ownerDID: ownerDID)
        let service = DriveSharedFolderService(host: sharedHost)

        let aliceKeys = DriveV3Keys.generate(space: "at:space/\(ownerDID)/blue.catbird.drive.library/main")
        let bobKeys = DriveV3Keys.generate(space: "at:space/\(bobDID)/blue.catbird.drive.library/main")
        let carolKeys = DriveV3Keys.generate(space: "at:space/\(carolDID)/blue.catbird.drive.library/main")
        let aliceID = try await service.enableSharing(for: ownerDID, driveKeys: aliceKeys)
        let bobID = try await service.enableSharing(for: bobDID, driveKeys: bobKeys)
        let carolID = try await service.enableSharing(for: carolDID, driveKeys: carolKeys)

        var pinStore = DrivePinStore()
        let created = try await service.createSharedFolder(
            ownerDID: ownerDID,
            ownerHandle: "alice.test",
            driveKeys: aliceKeys,
            recipients: [(bobDID, "bob.test", .view)],
            pinStore: &pinStore
        )

        // Add Carol as Viewer
        let added = try await service.addMember(
            did: carolDID,
            handle: "carol.test",
            role: .view,
            to: created.space,
            ownerDID: ownerDID,
            driveKeys: aliceKeys,
            currentKeyVersion: 1,
            currentFolderKey: created.folderKey,
            currentMemberList: created.memberList,
            pinStore: &pinStore
        )
        #expect(added.newKeyVersion == 2)
        #expect(added.updatedMemberList.members.count == 3)
        #expect(added.updatedMemberList.role(for: carolDID) == .view)

        let recipientKeys = [
            ownerDID: aliceID.publicKey,
            bobDID: bobID.publicKey,
            carolDID: carolID.publicKey,
        ]

        // Promote Bob from Viewer to Editor
        let promoted = try await service.changeMemberRole(
            did: bobDID,
            to: .edit,
            in: created.space,
            ownerDID: ownerDID,
            ownerIdentity: aliceID,
            currentKeyVersion: added.newKeyVersion,
            currentFolderKey: added.folderKey,
            currentMemberList: added.updatedMemberList,
            recipientKeys: recipientKeys
        )
        #expect(promoted.newKeyVersion == 3)
        #expect(promoted.previousRole == .view)
        #expect(promoted.newRole == .edit)
        #expect(promoted.updatedMemberList.role(for: bobDID) == .edit)

        // Demote Bob from Editor back to Viewer (rotates folder key and records formerEditor)
        let demoted = try await service.changeMemberRole(
            did: bobDID,
            to: .view,
            in: created.space,
            ownerDID: ownerDID,
            ownerIdentity: aliceID,
            currentKeyVersion: promoted.newKeyVersion,
            currentFolderKey: promoted.newFolderKey,
            currentMemberList: promoted.updatedMemberList,
            recipientKeys: recipientKeys,
            demotedEditorLastHead: 4
        )
        #expect(demoted.newKeyVersion == 4)
        #expect(demoted.newFolderKey != promoted.newFolderKey)
        #expect(demoted.updatedMemberList.role(for: bobDID) == .view)
        #expect(demoted.updatedMemberList.formerEditor(for: bobDID)?.lastAcceptedHead == 4)
    }

    @Test("Nested shared folders are rejected and DriveShareLink.parseSharedSpace accepts both share and folder Spaces")
    func nestedSharedFoldersRejectedAndParseSharedSpace() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let host = DriveV3FakeHost()
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try makeStorage(host: host, root: files.root, code: code)
        _ = try await storage.create(recoveryCode: code)

        let mount = DriveSharedMount(
            spaceURI: "at:space/did:plc:alice/\(DriveSharedFolder.spaceType)/outer",
            ownerDID: "did:plc:alice",
            latestKeyVersion: 1,
            role: .edit,
            memberCount: 2,
            isEncrypted: true
        )
        let (outer, _) = try await storage.mountSharedFolder(name: "Outer", parent: nil, mount: mount)

        let innerMount = DriveSharedMount(
            spaceURI: "at:space/did:plc:alice/\(DriveSharedFolder.spaceType)/inner",
            ownerDID: "did:plc:alice",
            latestKeyVersion: 1,
            role: .edit,
            memberCount: 2,
            isEncrypted: true
        )
        await #expect(throws: DriveError.invalidLocation) {
            _ = try await storage.mountSharedFolder(name: "Inner", parent: outer.id, mount: innerMount)
        }

        // DriveShareLink.parseSharedSpace accepts both share copies and encrypted folders,
        // while parseAddressOrLink remains strict for blue.catbird.drive.share.
        let shareRef = try SpaceRef(spaceDID: "did:plc:alice", spaceType: SpaceDriveStorage.shareType, skey: "copy-1")
        let folderRef = try SpaceRef(spaceDID: "did:plc:alice", spaceType: DriveSharedFolder.spaceType, skey: "folder-1")
        let personalRef = try SpaceRef(spaceDID: "did:plc:alice", spaceType: SpaceDriveStorage.personalType, skey: "main")

        #expect(DriveShareLink.parseSharedSpace(shareRef.uriString()) == shareRef)
        #expect(DriveShareLink.parseSharedSpace(folderRef.uriString()) == folderRef)
        #expect(DriveShareLink.parseSharedSpace(personalRef.uriString()) == nil)
        #expect(DriveShareLink.parseAddressOrLink(folderRef.uriString()) == nil)
    }
}
