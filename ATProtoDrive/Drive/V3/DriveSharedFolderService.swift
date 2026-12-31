import CryptoKit
import Foundation
import Petrel

// MARK: - Mode 1 Shared Space Host Protocol (PDS-only, no extra server)

/// Transport abstraction for Mode 1 shared folders. Uses only each participant's PDS.
protocol DriveSharedSpaceHost: Sendable {
    func publishSharingKey(_ record: ATProtocolUnknown, for did: String) async throws
    func fetchSharingKey(for did: String) async throws -> ATProtocolUnknown?
    func createFolderSpace(skey: String) async throws -> SpaceRef
    func putMembers(_ members: [(did: String, read: Bool, write: Bool)], in space: SpaceRef) async throws
    func removeMembers(_ dids: [String], from space: SpaceRef) async throws
    func listWriters(in space: SpaceRef) async throws -> [String: String]
    func listRecords(in space: SpaceRef, repo: String, kind: DriveV3Kind) async throws -> [DriveV3Listed]
    func applyWrites(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws
    func downloadBlob(cid: String, in space: SpaceRef, repo: String) async throws -> Data
    func uploadBlob(_ bytes: Data) async throws -> Blob
}

// MARK: - Removal Mode & Results

enum DriveMemberRemovalMode: Equatable, Sendable {
    /// Default: copy all unique blobs from the removed editor's account to the owner's account before revoking access.
    case copyBeforeRemoval
    /// Remove immediately and copy afterward if the editor's server still permits; lists files at risk.
    case removeNow
}

enum DriveMemberRemovalStage: Equatable, Sendable {
    case fetchingKeys
    case inspectingRecords
    case copyingBlobs(completed: Int, total: Int)
    case rotatingKey
    case finalizing

    var isCancellable: Bool {
        self != .finalizing
    }

    var label: String {
        switch self {
        case .fetchingKeys:
            return "Fetching collaborator keys…"
        case .inspectingRecords:
            return "Inspecting collaborator files…"
        case .copyingBlobs(let completed, let total):
            return "Copying unique files (\(completed) of \(total))…"
        case .rotatingKey:
            return "Rotating folder key…"
        case .finalizing:
            return "Finalizing access revocation…"
        }
    }
}

struct DriveMemberRemovalRecordScan: Equatable, Sendable {
    struct DecodeWarning: Equatable, Hashable, Identifiable, Sendable {
        let kind: DriveV3Kind
        let key: String
        let detail: String

        var id: String { "\(kind.collection)/\(key)" }
    }

    let removedLastHead: Int?
    let removedItems: [DriveV3Item]
    let removedContents: [UUID: [DriveV3Content]]
    let ownerBlobCIDs: Set<String>
    let warnings: [DecodeWarning]
}

struct DriveMemberMutationResult: Equatable, Sendable {
    let keyVersion: Int
    let folderKey: Data
    let folderKeyRecord: DriveFolderKeyRecord
    let memberList: DriveSharedMemberList
    let sealedPinRecords: [DriveV3Sealed]
    let mount: DriveSharedMount
}

struct DriveSharedFolderMountPreview: Equatable, Sendable {
    let space: SpaceRef
    let ownerDID: String
    let ownerPublicKey: DriveSharingPublicKey
    let keyChangedWarning: Bool
    let latestKeyVersion: Int
    let memberList: DriveSharedMemberList
    let role: DriveSharedRole
    let mount: DriveSharedMount
    let suggestedName: String
    let sealedPinRecord: DriveV3Sealed?
}

struct DriveMemberRemovalResult: Equatable, Sendable {
    let removedDID: String
    let newKeyVersion: Int
    let newFolderKey: Data
    let newFolderKeyRecord: DriveFolderKeyRecord
    let copiedBlobCIDs: [String]
    let atRiskItemNames: [String]
    let rewrittenItems: [DriveV3Item]
}

struct DriveSharedFolderCreationResult: Equatable, Sendable {
    let space: SpaceRef
    let folderKey: Data
    let folderKeyRecord: DriveFolderKeyRecord
    let memberList: DriveSharedMemberList
    let mount: DriveSharedMount
    let sealedPinRecords: [DriveV3Sealed]
    let reusedContentRecords: [DriveV3Sealed]
}

/// Result of a write operation guarded by pre- and post-commit folder key version checks (§8.6).
struct DriveSharedWriteResult: Equatable, Sendable {
    let committedKeyVersion: Int
    let resealedAfterRotation: Bool
    let sealedRecords: [DriveV3Sealed]
}

// MARK: - Mode 1 Shared Folder Service

/// Coordinates Mode 1 Labyrinth-encrypted live shared folders across PDSes.
struct DriveSharedFolderService: Sendable {
    typealias FolderKeyOpener = @Sendable (
        DriveFolderKeyRecord,
        String,
        DriveSharingIdentity,
        DriveSharingPublicKey,
        String
    ) throws -> DriveFolderKeyRecord.Opened

    private struct NormalizedRecipient: Sendable {
        let did: String
        let handle: String?
        let role: DriveSharedRole
    }

    private struct FetchedSharingKey: Sendable {
        let did: String
        let publicKey: DriveSharingPublicKey?
    }

    private struct CopiedBlob: Sendable {
        let cid: String
        let blob: Blob
    }

    let host: any DriveSharedSpaceHost
    private let openFolderKey: FolderKeyOpener

    init(
        host: any DriveSharedSpaceHost,
        openFolderKey: @escaping FolderKeyOpener = { record, recipientDID, identity, ownerPublicKey, spaceURI in
            try record.open(
                for: recipientDID,
                identity: identity,
                ownerPublicKey: ownerPublicKey,
                spaceURI: spaceURI
            )
        }
    ) {
        self.host = host
        self.openFolderKey = openFolderKey
    }

    // MARK: 1. Sharing Identity Enrollment

    /// Derives the account's X25519 + ML-KEM-768 + Ed25519 sharing identity from the drive key
    /// and publishes `blue.catbird.drive.sharingKey/self` to the user's public repository.
    func enableSharing(for did: String, driveKeys: DriveV3Keys) async throws -> DriveSharingIdentity {
        let identity = try driveKeys.sharingIdentity()
        try await host.publishSharingKey(identity.publicKey.toRecord(), for: did)
        return identity
    }

    /// Fetches and validates a user's `blue.catbird.drive.sharingKey/self` public record.
    func fetchSharingKey(for did: String) async throws -> DriveSharingPublicKey? {
        guard let record = try await host.fetchSharingKey(for: did) else { return nil }
        return try DriveSharingPublicKey.fromRecord(record)
    }

    // MARK: 2. Creating a Shared Folder (`blue.catbird.drive.folder`)

    /// Creates a new `blue.catbird.drive.folder` Space, pins recipients' sharing keys (blocking on
    /// unconfirmed key changes), wraps folder key 1, signs the member list, grants View/Edit permissions,
    /// and reuses existing encrypted blob parts without re-uploading large payloads.
    func createSharedFolder(
        ownerDID: String,
        ownerHandle: String?,
        driveKeys: DriveV3Keys,
        recipients: [(did: String, handle: String?, role: DriveSharedRole)],
        pinStore: inout DrivePinStore,
        existingContentsToMove: [(content: DriveV3Content, index: Int)] = [],
        now: Date = Date()
    ) async throws -> DriveSharedFolderCreationResult {
        let ownerIdentity = try driveKeys.sharingIdentity()

        var members: [DriveSharedMember] = [
            DriveSharedMember(did: ownerDID, handle: ownerHandle, role: .admin, addedAt: now),
        ]
        var recipientKeys: [String: DriveSharingPublicKey] = [ownerDID: ownerIdentity.publicKey]
        var sealedPins: [DriveV3Sealed] = []

        var normalizedRecipients: [NormalizedRecipient] = []
        var seenRecipientDIDs: Set<String> = [ownerDID]
        for recipient in recipients {
            let did = recipient.did.trimmingCharacters(in: .whitespacesAndNewlines)
            guard seenRecipientDIDs.insert(did).inserted else { continue }
            normalizedRecipients.append(NormalizedRecipient(
                did: did,
                handle: recipient.handle,
                role: recipient.role
            ))
        }

        let service = self
        var fetchedKeys: [String: DriveSharingPublicKey] = [:]
        try await DriveBlockRunner.run(
            normalizedRecipients.map(\.did),
            maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
            operation: { did in
                let pubKey = try await service.fetchSharingKey(for: did)
                return FetchedSharingKey(did: did, publicKey: pubKey)
            },
            onComplete: { fetched in
                if let pubKey = fetched.publicKey {
                    fetchedKeys[fetched.did] = pubKey
                }
            }
        )

        for recipient in normalizedRecipients {
            let did = recipient.did
            guard let pubKey = fetchedKeys[did] else {
                throw DriveError.recipientSharingNotEnabled(did: did)
            }
            let (verification, sealedPin) = try pinStore.evaluate(did: did, observedKey: pubKey, keys: driveKeys, now: now)
            switch verification {
            case .keyChanged:
                throw DriveError.sharingKeyChanged(did: did)
            case .newlyPinned, .matched:
                if let sealedPin { sealedPins.append(sealedPin) }
            }
            recipientKeys[did] = pubKey
            // Mode 1: only the owner holds .admin; coerce any non-owner admin request to .edit.
            let role: DriveSharedRole = recipient.role == .admin ? .edit : recipient.role
            members.append(DriveSharedMember(did: did, handle: recipient.handle, role: role, addedAt: now))
        }

        let memberList = try DriveSharedMemberList(members: members, formerEditors: [])
        let skey = UUID().uuidString.lowercased()
        let space = try await host.createFolderSpace(skey: skey)
        let spaceURI = space.uriString()

        let folderKey = try DriveFolderKeyRecord.generateFolderKey()
        let folderKeyRecord = try DriveFolderKeyRecord.create(
            spaceURI: spaceURI,
            keyVersion: 1,
            folderKey: folderKey,
            previousKey: nil,
            memberList: memberList,
            recipientKeys: recipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealedKeyRecord = try folderKeyRecord.toRecord()

        // Reuse existing encrypted blob parts (§8.5): create content records in the shared folder
        // pointing at the exact same blob CIDs and part keys without re-uploading any blob bytes.
        let folderKeys = try DriveV3Keys(drive: folderKey, space: spaceURI)
        let reusedContents = try existingContentsToMove.map { entry in
            try Self.reuseContentRecord(entry.content, index: entry.index, folderKeys: folderKeys)
        }

        var writes: [DriveV3Write] = [
            .create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record),
        ]
        writes += reusedContents.map { .create(.content, key: $0.key, $0.record) }
        try await host.applyWrites(writes, in: space, repo: ownerDID)

        let memberGrants = memberList.members
            .filter { $0.did != ownerDID }
            .map { (did: $0.did, read: true, write: $0.role.canWrite) }
        try await host.putMembers(memberGrants, in: space)

        let mount = DriveSharedMount(
            spaceURI: spaceURI,
            ownerDID: ownerDID,
            latestKeyVersion: 1,
            role: .admin,
            memberCount: memberList.members.count,
            isEncrypted: true
        )

        return DriveSharedFolderCreationResult(
            space: space,
            folderKey: folderKey,
            folderKeyRecord: folderKeyRecord,
            memberList: memberList,
            mount: mount,
            sealedPinRecords: sealedPins,
            reusedContentRecords: reusedContents
        )
    }

    // MARK: 3. Zero-Reupload Move Into Shared Folder (§8.5)

    /// Re-seals a `DriveV3Content` record under the shared folder's `DriveV3Keys` while keeping the
    /// exact same blob references and 32-byte part keys. Because part AADs are Space-independent
    /// (`blue.catbird.drive.v3|part`), zero large blob payloads are re-uploaded.
    static func reuseContentRecord(
        _ content: DriveV3Content,
        index: Int,
        folderKeys: DriveV3Keys
    ) throws -> DriveV3Sealed {
        try DriveV3Codec.seal(content, index: index, folderKeys)
    }

    // MARK: 3b. Adding Members, Changing Roles & Recipient Mount Inspection

    /// Adds one or more collaborators to an active Mode 1 shared folder, enforcing
    /// `DriveSharedFolder.maxMembers` (100) and `DriveSharedFolder.maxEditors` (20),
    /// verifying/pinning sharing keys, rotating to `keyVersion + 1`, and updating Space permissions.
    func addMembers(
        _ newRecipients: [(did: String, handle: String?, role: DriveSharedRole)],
        to space: SpaceRef,
        ownerDID: String,
        driveKeys: DriveV3Keys,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        existingRecipientKeys: [String: DriveSharingPublicKey] = [:],
        pinStore: inout DrivePinStore,
        now: Date = Date()
    ) async throws -> DriveMemberMutationResult {
        guard space.spaceType == DriveSharedFolder.spaceType else { throw DriveError.wrongPolicy }
        let ownerIdentity = try driveKeys.sharingIdentity()

        var existingDIDs = Set(currentMemberList.members.map(\.did))
        existingDIDs.insert(ownerDID)

        var normalizedNew: [NormalizedRecipient] = []
        var seenNew: Set<String> = []
        for recipient in newRecipients {
            let did = recipient.did.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !did.isEmpty, !existingDIDs.contains(did), seenNew.insert(did).inserted else { continue }
            let role: DriveSharedRole = recipient.role == .admin ? .edit : recipient.role
            normalizedNew.append(NormalizedRecipient(did: did, handle: recipient.handle, role: role))
        }
        guard !normalizedNew.isEmpty else { throw DriveError.invalidReaders }
        let projectedMembers = currentMemberList.members.count + normalizedNew.count
        guard projectedMembers <= DriveSharedFolder.maxMembers else { throw DriveError.invalidReaders }
        let projectedEditors = currentMemberList.members.filter(\.role.canWrite).count
            + normalizedNew.filter(\.role.canWrite).count
        guard projectedEditors <= DriveSharedFolder.maxEditors else { throw DriveError.tooManyEditors }

        let missingExistingDIDs = currentMemberList.members
            .map(\.did)
            .filter { $0 != ownerDID && existingRecipientKeys[$0] == nil }
        let didsToFetch = Array(Set(normalizedNew.map(\.did) + missingExistingDIDs)).sorted()

        let service = self
        var fetchedKeys: [String: DriveSharingPublicKey] = [:]
        try await DriveBlockRunner.run(
            didsToFetch,
            maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
            operation: { did in
                let pubKey = try await service.fetchSharingKey(for: did)
                return FetchedSharingKey(did: did, publicKey: pubKey)
            },
            onComplete: { fetched in
                if let pubKey = fetched.publicKey {
                    fetchedKeys[fetched.did] = pubKey
                }
            }
        )

        var allRecipientKeys = existingRecipientKeys
        allRecipientKeys[ownerDID] = ownerIdentity.publicKey
        for did in missingExistingDIDs {
            guard let pubKey = fetchedKeys[did] else {
                throw DriveError.recipientSharingNotEnabled(did: did)
            }
            allRecipientKeys[did] = pubKey
        }

        var sealedPins: [DriveV3Sealed] = []
        var addedMembers: [DriveSharedMember] = []
        for recipient in normalizedNew {
            guard let pubKey = fetchedKeys[recipient.did] else {
                throw DriveError.recipientSharingNotEnabled(did: recipient.did)
            }
            let (verification, sealedPin) = try pinStore.evaluate(
                did: recipient.did,
                observedKey: pubKey,
                keys: driveKeys,
                now: now
            )
            switch verification {
            case .keyChanged:
                throw DriveError.sharingKeyChanged(did: recipient.did)
            case .newlyPinned, .matched:
                if let sealedPin { sealedPins.append(sealedPin) }
            }
            allRecipientKeys[recipient.did] = pubKey
            addedMembers.append(DriveSharedMember(
                did: recipient.did,
                handle: recipient.handle,
                role: recipient.role,
                addedAt: now
            ))
        }

        let addedDIDSet = Set(addedMembers.map(\.did))
        let nextFormerEditors = currentMemberList.formerEditors.filter { !addedDIDSet.contains($0.did) }
        let nextMemberList = try DriveSharedMemberList(
            members: currentMemberList.members + addedMembers,
            formerEditors: nextFormerEditors
        )
        let nextKeyVersion = currentKeyVersion + 1
        let nextFolderKey = try DriveFolderKeyRecord.generateFolderKey()
        let nextKeyRecord = try DriveFolderKeyRecord.create(
            spaceURI: space.uriString(),
            keyVersion: nextKeyVersion,
            folderKey: nextFolderKey,
            previousKey: currentFolderKey,
            memberList: nextMemberList,
            recipientKeys: allRecipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealedKeyRecord = try nextKeyRecord.toRecord()
        try await host.applyWrites(
            [.create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record)],
            in: space,
            repo: ownerDID
        )

        let grants = addedMembers.map { (did: $0.did, read: true, write: $0.role.canWrite) }
        try await host.putMembers(grants, in: space)

        let mount = DriveSharedMount(
            spaceURI: space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: nextKeyVersion,
            role: .admin,
            memberCount: nextMemberList.members.count,
            isEncrypted: true
        )
        return DriveMemberMutationResult(
            keyVersion: nextKeyVersion,
            folderKey: nextFolderKey,
            folderKeyRecord: nextKeyRecord,
            memberList: nextMemberList,
            sealedPinRecords: sealedPins,
            mount: mount
        )
    }

    /// Changes an existing non-owner collaborator's role between `.edit` and `.view`, enforcing
    /// `DriveSharedFolder.maxEditors` (20), rotating to `keyVersion + 1` (recording `formerEditors`
    /// on editor→viewer demotion), writing the signed `DriveFolderKeyRecord`, and calling `host.putMembers(...)`.
    func updateMemberRole(
        did targetDID: String,
        to newRole: DriveSharedRole,
        in space: SpaceRef,
        ownerDID: String,
        driveKeys: DriveV3Keys,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        recipientKeys: [String: DriveSharingPublicKey] = [:],
        demotedEditorLastHead: Int? = nil,
        now: Date = Date()
    ) async throws -> DriveMemberMutationResult {
        guard space.spaceType == DriveSharedFolder.spaceType else { throw DriveError.wrongPolicy }
        guard targetDID != ownerDID, newRole != .admin else { throw DriveError.invalidReaders }
        guard let existing = currentMemberList.members.first(where: { $0.did == targetDID }) else {
            throw DriveError.missing
        }
        guard existing.role != newRole else { throw DriveError.invalidData }

        let ownerIdentity = try driveKeys.sharingIdentity()
        let updatedMembers = currentMemberList.members.map { member -> DriveSharedMember in
            guard member.did == targetDID else { return member }
            var copy = member
            copy.role = newRole
            return copy
        }
        var updatedFormerEditors = currentMemberList.formerEditors.filter { $0.did != targetDID }
        if existing.role.canWrite, !newRole.canWrite, let lastHead = demotedEditorLastHead {
            updatedFormerEditors.append(DriveFormerEditor(
                did: targetDID,
                lastAcceptedHead: lastHead,
                removedAt: now
            ))
        }
        let nextMemberList = try DriveSharedMemberList(
            members: updatedMembers,
            formerEditors: updatedFormerEditors
        )

        var allRecipientKeys = recipientKeys
        allRecipientKeys[ownerDID] = ownerIdentity.publicKey
        let missingDIDs = nextMemberList.members
            .map(\.did)
            .filter { allRecipientKeys[$0] == nil }
        if !missingDIDs.isEmpty {
            let service = self
            var fetchedKeys: [String: DriveSharingPublicKey] = [:]
            try await DriveBlockRunner.run(
                missingDIDs,
                maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
                operation: { did in
                    let pubKey = try await service.fetchSharingKey(for: did)
                    return FetchedSharingKey(did: did, publicKey: pubKey)
                },
                onComplete: { fetched in
                    if let pubKey = fetched.publicKey {
                        fetchedKeys[fetched.did] = pubKey
                    }
                }
            )
            for did in missingDIDs {
                guard let pubKey = fetchedKeys[did] else {
                    throw DriveError.recipientSharingNotEnabled(did: did)
                }
                allRecipientKeys[did] = pubKey
            }
        }

        let nextKeyVersion = currentKeyVersion + 1
        let nextFolderKey = try DriveFolderKeyRecord.generateFolderKey()
        let nextKeyRecord = try DriveFolderKeyRecord.create(
            spaceURI: space.uriString(),
            keyVersion: nextKeyVersion,
            folderKey: nextFolderKey,
            previousKey: currentFolderKey,
            memberList: nextMemberList,
            recipientKeys: allRecipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealedKeyRecord = try nextKeyRecord.toRecord()
        try await host.applyWrites(
            [.create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record)],
            in: space,
            repo: ownerDID
        )

        try await host.putMembers([(did: targetDID, read: true, write: newRole.canWrite)], in: space)

        let mount = DriveSharedMount(
            spaceURI: space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: nextKeyVersion,
            role: .admin,
            memberCount: nextMemberList.members.count,
            isEncrypted: true
        )
        return DriveMemberMutationResult(
            keyVersion: nextKeyVersion,
            folderKey: nextFolderKey,
            folderKeyRecord: nextKeyRecord,
            memberList: nextMemberList,
            sealedPinRecords: [],
            mount: mount
        )
    }

    /// Inspects a `blue.catbird.drive.folder` Space for a recipient, verifying the owner's
    /// `DriveSharingPublicKey`, unwrapping the signed `DriveFolderKeyRecord` chain, and
    /// building the `DriveSharedMount` metadata for mounting into My Drive and Finder.
    func inspectFolderForMount(
        space: SpaceRef,
        recipientDID: String,
        driveKeys: DriveV3Keys,
        pinStore: inout DrivePinStore,
        now: Date = Date()
    ) async throws -> DriveSharedFolderMountPreview {
        guard space.spaceType == DriveSharedFolder.spaceType else { throw DriveError.wrongPolicy }
        let identity = try driveKeys.sharingIdentity()
        let ownerDID = space.spaceDID

        let ownerPublicKey: DriveSharingPublicKey
        var keyChangedWarning = false
        var sealedPinRecord: DriveV3Sealed?

        if ownerDID == recipientDID {
            ownerPublicKey = identity.publicKey
        } else {
            guard let fetched = try await fetchSharingKey(for: ownerDID) else {
                throw DriveError.notConfigured
            }
            ownerPublicKey = fetched
            let (verification, sealedPin) = try pinStore.evaluate(
                did: ownerDID,
                observedKey: fetched,
                keys: driveKeys,
                now: now
            )
            switch verification {
            case .keyChanged:
                keyChangedWarning = true
            case .newlyPinned, .matched:
                sealedPinRecord = sealedPin
            }
        }

        let listed = try await host.listRecords(in: space, repo: ownerDID, kind: .folderKey)
        var records: [Int: DriveFolderKeyRecord] = [:]
        for entry in listed {
            guard let raw = entry.record else { continue }
            let (parsed, _) = try DriveFolderKeyRecord.fromRecord(raw, key: entry.key)
            records[parsed.keyVersion] = parsed
        }
        let chain = try DriveFolderKeyRecord.unwrapKeyChain(
            records: records,
            for: recipientDID,
            identity: identity,
            ownerPublicKey: ownerPublicKey,
            spaceURI: space.uriString()
        )
        guard let role = chain.latestMemberList.role(for: recipientDID) else {
            throw DriveError.wrongPolicy
        }

        let mount = DriveSharedMount(
            spaceURI: space.uriString(),
            ownerDID: ownerDID,
            latestKeyVersion: chain.latestVersion,
            role: role,
            memberCount: chain.latestMemberList.members.count,
            isEncrypted: true
        )
        let suggestedName = "Shared Folder · \(space.skey.prefix(8))"
        return DriveSharedFolderMountPreview(
            space: space,
            ownerDID: ownerDID,
            ownerPublicKey: ownerPublicKey,
            keyChangedWarning: keyChangedWarning,
            latestKeyVersion: chain.latestVersion,
            memberList: chain.latestMemberList,
            role: role,
            mount: mount,
            suggestedName: suggestedName,
            sealedPinRecord: sealedPinRecord
        )
    }

    // MARK: 4. Safe Member Removal & Role Demotion (§8.6)

    /// Scans a collaborator's head, item, and content records (plus the owner's content records when
    /// checking existing blobs) without silently discarding decode failures. Any undecodable or missing
    /// record is captured in `warnings` so callers can abort safely or require explicit owner confirmation.
    func scanRecordsForRemoval(
        member: DriveSharedMember,
        in space: SpaceRef,
        ownerDID: String,
        orderedKeys: [DriveV3Keys],
        includeOwnerBlobs: Bool
    ) async throws -> DriveMemberRemovalRecordScan {
        guard member.role.canWrite else {
            return DriveMemberRemovalRecordScan(
                removedLastHead: nil,
                removedItems: [],
                removedContents: [:],
                ownerBlobCIDs: [],
                warnings: []
            )
        }

        var warnings: [DriveMemberRemovalRecordScan.DecodeWarning] = []
        var removedLastHead: Int?
        var removedItems: [DriveV3Item] = []
        var removedContents: [UUID: [DriveV3Content]] = [:]
        var ownerBlobCIDs: Set<String> = []

        try Task.checkCancellation()
        let headRecords = try await host.listRecords(in: space, repo: member.did, kind: .head)
        for listed in headRecords {
            try Task.checkCancellation()
            guard let raw = listed.record else {
                warnings.append(.init(kind: .head, key: listed.key, detail: "Missing head record payload"))
                continue
            }
            var decodedHead: DriveV3Head?
            var lastError: String?
            for keySet in orderedKeys {
                do {
                    decodedHead = try DriveV3Codec.head(raw, key: listed.key, keySet)
                    break
                } catch {
                    lastError = error.localizedDescription
                }
            }
            if let head = decodedHead {
                removedLastHead = max(removedLastHead ?? 0, head.sequence)
            } else {
                warnings.append(.init(
                    kind: .head,
                    key: listed.key,
                    detail: lastError ?? "Could not decrypt head record with any known folder key"
                ))
            }
        }

        try Task.checkCancellation()
        let itemRecords = try await host.listRecords(in: space, repo: member.did, kind: .item)
        for listed in itemRecords {
            try Task.checkCancellation()
            guard let raw = listed.record else {
                warnings.append(.init(kind: .item, key: listed.key, detail: "Missing item record payload"))
                continue
            }
            var decodedItem: DriveV3Item?
            var lastError: String?
            for keySet in orderedKeys {
                do {
                    let (entry, _) = try DriveV3Codec.entry(raw, key: listed.key, keySet)
                    if case .item(let item) = entry {
                        decodedItem = item
                        break
                    }
                    lastError = "Unsupported newer item format"
                } catch {
                    lastError = error.localizedDescription
                }
            }
            if let item = decodedItem {
                removedItems.append(item)
            } else {
                warnings.append(.init(
                    kind: .item,
                    key: listed.key,
                    detail: lastError ?? "Could not decrypt item record with any known folder key"
                ))
            }
        }

        try Task.checkCancellation()
        let memberContentRecords = try await host.listRecords(in: space, repo: member.did, kind: .content)
        let memberContentByKey = Dictionary(
            memberContentRecords.compactMap { entry in
                entry.record.map { (entry.key, $0) }
            },
            uniquingKeysWith: { _, latest in latest }
        )
        for item in removedItems {
            for version in item.versions {
                try Task.checkCancellation()
                var opened: [DriveV3Content] = []
                for ref in version.content {
                    guard let raw = memberContentByKey[ref.key] else {
                        warnings.append(.init(
                            kind: .content,
                            key: ref.key,
                            detail: "Content record referenced by “\(item.name)” was not found"
                        ))
                        continue
                    }
                    var decodedContent: DriveV3Content?
                    var lastError: String?
                    for keySet in orderedKeys {
                        do {
                            decodedContent = try DriveV3Codec.content(raw, ref: ref, keySet)
                            break
                        } catch {
                            lastError = error.localizedDescription
                        }
                    }
                    if let content = decodedContent {
                        opened.append(content)
                    } else {
                        warnings.append(.init(
                            kind: .content,
                            key: ref.key,
                            detail: lastError ?? "Could not decrypt content record for “\(item.name)”"
                        ))
                    }
                }
                if !opened.isEmpty {
                    removedContents[version.id] = opened
                }
            }
        }

        if includeOwnerBlobs {
            try Task.checkCancellation()
            let ownerContentRecords = try await host.listRecords(in: space, repo: ownerDID, kind: .content)
            for listed in ownerContentRecords {
                try Task.checkCancellation()
                guard let raw = listed.record else {
                    warnings.append(.init(kind: .content, key: listed.key, detail: "Missing owner content record payload"))
                    continue
                }
                let decodedData: ATProtoData
                do {
                    decodedData = try raw.toData()
                } catch {
                    warnings.append(.init(kind: .content, key: listed.key, detail: error.localizedDescription))
                    continue
                }
                guard case .object(let fields) = decodedData else {
                    warnings.append(.init(kind: .content, key: listed.key, detail: "Owner content record is not an object"))
                    continue
                }
                guard let blobsField = fields["blobs"] else { continue }
                guard case .array(let blobs) = blobsField else {
                    warnings.append(.init(kind: .content, key: listed.key, detail: "Owner content record has malformed blobs field"))
                    continue
                }
                for blob in blobs {
                    guard case .object(let dict) = blob else {
                        warnings.append(.init(kind: .content, key: listed.key, detail: "Owner content record has malformed blob entry"))
                        continue
                    }
                    if case .link(let refLink) = dict["ref"] {
                        ownerBlobCIDs.insert(refLink.cid.string)
                    } else if case .object(let refObj) = dict["ref"],
                              let cid = refObj["$link"]?.stringValue {
                        ownerBlobCIDs.insert(cid)
                    } else {
                        warnings.append(.init(kind: .content, key: listed.key, detail: "Owner content blob is missing a CID reference"))
                    }
                }
            }
        }

        return DriveMemberRemovalRecordScan(
            removedLastHead: removedLastHead,
            removedItems: removedItems,
            removedContents: removedContents,
            ownerBlobCIDs: ownerBlobCIDs,
            warnings: warnings
        )
    }

    /// Safely removes an editor (or viewer) from a shared folder:
    /// 1. Identifies blobs stored only in the removed editor's account and copies them to the owner's account
    ///    (before removal by default; or reports at-risk files in `.removeNow` mode).
    /// 2. Rotates to folder key `n + 1` encrypted only for remaining members (chaining to `n`).
    /// 3. Writes the updated signed member list naming the removed editor's `lastAcceptedHead` in the same batch.
    /// 4. Updates Space permissions via `removeMembers`.
    /// 5. Rewrites the removed editor's live items into the owner's repo with merged version vectors.
    func removeMember(
        did removedDID: String,
        from space: SpaceRef,
        ownerDID: String,
        ownerIdentity: DriveSharingIdentity,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        recipientKeys: [String: DriveSharingPublicKey],
        removedEditorLastHead: Int?,
        removedEditorItems: [DriveV3Item],
        removedEditorContents: [UUID: [DriveV3Content]],
        ownerExistingBlobCIDs: Set<String>,
        mode: DriveMemberRemovalMode = .copyBeforeRemoval,
        now: Date = Date(),
        onProgress: (@Sendable (DriveMemberRemovalStage) -> Void)? = nil
    ) async throws -> DriveMemberRemovalResult {
        try Task.checkCancellation()
        guard removedDID != ownerDID else { throw DriveError.invalidReaders }
        guard let removedMember = currentMemberList.members.first(where: { $0.did == removedDID }) else {
            throw DriveError.missing
        }

        // Step 1: Identify unique blobs stored only in the removed editor's repo.
        var uniqueBlobs: [(cid: String, itemName: String)] = []
        var seenCIDs = ownerExistingBlobCIDs
        for item in removedEditorItems {
            for version in item.versions {
                for content in removedEditorContents[version.id] ?? [] {
                    if case .parts(let parts) = content.body {
                        for part in parts {
                            if let cid = part.blob.ref?.cid.string, seenCIDs.insert(cid).inserted {
                                uniqueBlobs.append((cid: cid, itemName: item.name))
                            }
                        }
                    }
                }
            }
        }

        var copiedCIDs: [String] = []
        var atRiskItems: [String] = []
        var copiedBlobMap: [String: Blob] = [:]

        if mode == .copyBeforeRemoval {
            let totalBlobs = uniqueBlobs.count
            if totalBlobs > 0 {
                onProgress?(.copyingBlobs(completed: 0, total: totalBlobs))
            }
            var completedBlobs = 0
            let host = self.host
            try await DriveBlockRunner.run(
                uniqueBlobs.map(\.cid),
                maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
                operation: { cid in
                    try Task.checkCancellation()
                    let bytes = try await host.downloadBlob(cid: cid, in: space, repo: removedDID)
                    try Task.checkCancellation()
                    let uploaded = try await host.uploadBlob(bytes)
                    return CopiedBlob(cid: cid, blob: uploaded)
                },
                onComplete: { copied in
                    copiedBlobMap[copied.cid] = copied.blob
                    completedBlobs += 1
                    onProgress?(.copyingBlobs(completed: completedBlobs, total: totalBlobs))
                }
            )
            copiedCIDs = uniqueBlobs.map(\.cid)
        } else {
            atRiskItems = Array(Set(uniqueBlobs.map(\.itemName))).sorted()
        }

        try Task.checkCancellation()
        onProgress?(.rotatingKey)

        // Step 2 & 3: Rotate folder key to n+1 and sign updated member list with lastAcceptedHead.
        let remainingMembers = currentMemberList.members.filter { $0.did != removedDID }
        var formerEditors = currentMemberList.formerEditors.filter { $0.did != removedDID }
        if removedMember.role.canWrite, let lastHead = removedEditorLastHead {
            formerEditors.append(DriveFormerEditor(did: removedDID, lastAcceptedHead: lastHead, removedAt: now))
        }
        let nextMemberList = try DriveSharedMemberList(members: remainingMembers, formerEditors: formerEditors)
        let nextKeyVersion = currentKeyVersion + 1
        let nextFolderKey = try DriveFolderKeyRecord.generateFolderKey()
        let nextKeyRecord = try DriveFolderKeyRecord.create(
            spaceURI: space.uriString(),
            keyVersion: nextKeyVersion,
            folderKey: nextFolderKey,
            previousKey: currentFolderKey,
            memberList: nextMemberList,
            recipientKeys: recipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealedKeyRecord = try nextKeyRecord.toRecord()

        // Step 5 preparation: Rewrite removed editor's items and content records into the owner's repo
        // under the new folder key n+1.
        let nextFolderKeys = try DriveV3Keys(drive: nextFolderKey, space: space.uriString())
        var ownerWrites: [DriveV3Write] = [
            .create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record),
        ]
        var rewrittenItems: [DriveV3Item] = []

        for item in removedEditorItems {
            try Task.checkCancellation()
            var rewrittenVersions: [DriveV3Version] = []
            for version in item.versions {
                var newRefs: [DriveV3ContentRef] = []
                let contents = removedEditorContents[version.id] ?? []
                for (index, content) in contents.enumerated() {
                    let updatedContent: DriveV3Content
                    switch content.body {
                    case .inline:
                        updatedContent = content
                    case .parts(let parts):
                        let remapped = parts.map { part -> DriveV3Content.Part in
                            if let cid = part.blob.ref?.cid.string, let copied = copiedBlobMap[cid] {
                                return DriveV3Content.Part(key: part.key, blocks: part.blocks, blob: copied)
                            }
                            return part
                        }
                        updatedContent = DriveV3Content(version: content.version, hashes: content.hashes, body: .parts(remapped))
                    }
                    let sealedContent = try DriveV3Codec.seal(updatedContent, index: index, nextFolderKeys)
                    ownerWrites.append(.create(.content, key: sealedContent.key, sealedContent.record))
                    newRefs.append(DriveV3ContentRef(repo: nil, key: sealedContent.key, digest: sealedContent.hash))
                }
                rewrittenVersions.append(DriveV3Version(id: version.id, date: version.date, size: version.size, content: newRefs))
            }
            let rewritten = DriveV3Item(
                id: item.id,
                parent: item.parent,
                name: item.name,
                kind: item.kind,
                created: item.created,
                modified: item.modified,
                starred: item.starred,
                trashedAt: item.trashedAt,
                versions: rewrittenVersions
            )
            let sealedItem = try DriveV3Codec.seal(.item(rewritten), nextFolderKeys)
            ownerWrites.append(.create(.item, key: sealedItem.key, sealedItem.record))
            rewrittenItems.append(rewritten)
        }

        // Last cancellation checkpoint before committing folderKey/<n+1>.
        try Task.checkCancellation()

        // Atomic owner batch: folderKey/<n+1> + signed member list + rewritten items.
        try await host.applyWrites(ownerWrites, in: space, repo: ownerDID)

        // Commit succeeded — enter non-cancellable finalizing phase so permissions do not diverge.
        onProgress?(.finalizing)
        let hostForRemoval = self.host
        try await Task.detached {
            try await hostForRemoval.removeMembers([removedDID], from: space)
        }.value

        return DriveMemberRemovalResult(
            removedDID: removedDID,
            newKeyVersion: nextKeyVersion,
            newFolderKey: nextFolderKey,
            newFolderKeyRecord: nextKeyRecord,
            copiedBlobCIDs: copiedCIDs,
            atRiskItemNames: atRiskItems,
            rewrittenItems: rewrittenItems
        )
    }

    // MARK: 5. Pre- and Post-Write Folder Key Verification (§8.6)

    /// Re-checks the owner's newest `folderKey/<n>` immediately before committing and again afterward.
    /// If a removal rotated the folder key in between, re-seals the records under the new key and commits again.
    func commitWithKeyCheck(
        items: [DriveV3Item],
        in space: SpaceRef,
        authorDID: String,
        authorIdentity: DriveSharingIdentity,
        ownerDID: String,
        ownerPublicKey: DriveSharingPublicKey,
        maxRetries: Int = 2
    ) async throws -> DriveSharedWriteResult {
        let spaceURI = space.uriString()
        var currentRecord = try await fetchLatestFolderKeyRecord(in: space, ownerDID: ownerDID)
        let initialOpened = try openFolderKey(
            currentRecord,
            authorDID,
            authorIdentity,
            ownerPublicKey,
            spaceURI
        )
        var currentVersion = initialOpened.keyVersion
        var currentKey = initialOpened.folderKey
        var resealed = false
        let retryLimit = max(0, maxRetries)

        for attempt in 0...retryLimit {
            let folderKeys = try DriveV3Keys(drive: currentKey, space: spaceURI)
            let sealedItems = try items.map { try DriveV3Codec.seal(.item($0), folderKeys) }
            let writes: [DriveV3Write] = sealedItems.map { .create(.item, key: $0.key, $0.record) }
            try await host.applyWrites(writes, in: space, repo: authorDID)

            // Re-check after commit to catch a removal that raced this write without re-unwrapping when unchanged.
            let afterRecord = try await fetchLatestFolderKeyRecord(in: space, ownerDID: ownerDID)
            if afterRecord.keyVersion == currentVersion {
                guard afterRecord == currentRecord else {
                    throw DriveError.invalidData
                }
                return DriveSharedWriteResult(
                    committedKeyVersion: currentVersion,
                    resealedAfterRotation: resealed,
                    sealedRecords: sealedItems
                )
            }
            if afterRecord.keyVersion < currentVersion {
                throw DriveError.folderKeyOmitted
            }
            if attempt == retryLimit {
                throw DriveError.conflict
            }
            let nextOpened = try openFolderKey(
                afterRecord,
                authorDID,
                authorIdentity,
                ownerPublicKey,
                spaceURI
            )
            currentRecord = afterRecord
            currentVersion = nextOpened.keyVersion
            currentKey = nextOpened.folderKey
            resealed = true
        }
        throw DriveError.conflict
    }

    /// Fetches all `folderKey` records from the owner's repo, verifies the owner's signature,
    /// and unwraps only the newest folder key for `recipientDID`.
    func fetchLatestFolderKey(
        in space: SpaceRef,
        ownerDID: String,
        recipientDID: String,
        identity: DriveSharingIdentity,
        ownerPublicKey: DriveSharingPublicKey
    ) async throws -> (version: Int, folderKey: Data) {
        let latestRecord = try await fetchLatestFolderKeyRecord(in: space, ownerDID: ownerDID)
        let opened = try openFolderKey(
            latestRecord,
            recipientDID,
            identity,
            ownerPublicKey,
            space.uriString()
        )
        return (opened.keyVersion, opened.folderKey)
    }

    private func fetchLatestFolderKeyRecord(
        in space: SpaceRef,
        ownerDID: String
    ) async throws -> DriveFolderKeyRecord {
        let listed = try await host.listRecords(in: space, repo: ownerDID, kind: .folderKey)
        var latestRecord: DriveFolderKeyRecord?
        for entry in listed {
            guard let raw = entry.record else { continue }
            let (parsed, _) = try DriveFolderKeyRecord.fromRecord(raw, key: entry.key)
            if let existing = latestRecord {
                if parsed.keyVersion >= existing.keyVersion {
                    latestRecord = parsed
                }
            } else {
                latestRecord = parsed
            }
        }
        guard let latestRecord else {
            throw DriveError.notConfigured
        }
        return latestRecord
    }
}
