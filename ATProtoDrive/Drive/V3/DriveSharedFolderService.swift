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

struct DriveMemberRemovalResult: Equatable, Sendable {
    let removedDID: String
    let newKeyVersion: Int
    let newFolderKey: Data
    let newFolderKeyRecord: DriveFolderKeyRecord
    let copiedBlobCIDs: [String]
    let atRiskItemNames: [String]
    let rewrittenItems: [DriveV3Item]
}

struct DriveMemberUpdateResult: Equatable, Sendable {
    let newKeyVersion: Int
    let newFolderKey: Data
    let newFolderKeyRecord: DriveFolderKeyRecord
    let memberList: DriveSharedMemberList
    let sealedPinRecords: [DriveV3Sealed]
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

    // MARK: 4. Safe Member Removal & Role Demotion (§8.6)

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
        now: Date = Date()
    ) async throws -> DriveMemberRemovalResult {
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
            let host = self.host
            try await DriveBlockRunner.run(
                uniqueBlobs.map(\.cid),
                maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
                operation: { cid in
                    let bytes = try await host.downloadBlob(cid: cid, in: space, repo: removedDID)
                    let uploaded = try await host.uploadBlob(bytes)
                    return CopiedBlob(cid: cid, blob: uploaded)
                },
                onComplete: { copied in
                    copiedBlobMap[copied.cid] = copied.blob
                }
            )
            copiedCIDs = uniqueBlobs.map(\.cid)
        } else {
            atRiskItems = Array(Set(uniqueBlobs.map(\.itemName))).sorted()
        }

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

        // Atomic owner batch: folderKey/<n+1> + signed member list + rewritten items.
        try await host.applyWrites(ownerWrites, in: space, repo: ownerDID)

        // Step 4: Update Space member permissions.
        try await host.removeMembers([removedDID], from: space)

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

    // MARK: 4b. Post-Share Collaborator Addition & Role Editing

    /// Adds a collaborator to an active Mode 1 shared folder by fetching and pinning their sharing key,
    /// signing a chained `folderKey/<n+1>` record that includes the updated member list, and granting
    /// Space read/write permissions.
    func addMember(
        did newMemberDID: String,
        handle: String?,
        role requestedRole: DriveSharedRole,
        to space: SpaceRef,
        ownerDID: String,
        ownerIdentity: DriveSharingIdentity,
        driveKeys: DriveV3Keys,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        recipientKeys existingRecipientKeys: [String: DriveSharingPublicKey],
        pinStore: inout DrivePinStore,
        now: Date = Date()
    ) async throws -> DriveMemberUpdateResult {
        let normalizedDID = newMemberDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedDID.isEmpty, normalizedDID != ownerDID else {
            throw DriveError.invalidReaders
        }
        guard !currentMemberList.members.contains(where: { $0.did == normalizedDID }) else {
            throw DriveError.conflict
        }
        guard let pubKey = try await fetchSharingKey(for: normalizedDID) else {
            throw DriveError.recipientSharingNotEnabled(did: normalizedDID)
        }
        let (verification, sealedPin) = try pinStore.evaluate(
            did: normalizedDID,
            observedKey: pubKey,
            keys: driveKeys,
            now: now
        )
        var sealedPins: [DriveV3Sealed] = []
        switch verification {
        case .keyChanged:
            throw DriveError.sharingKeyChanged(did: normalizedDID)
        case .newlyPinned, .matched:
            if let sealedPin {
                sealedPins.append(sealedPin)
            }
        }

        // Mode 1: only the owner holds .admin; coerce non-owner admin requests to .edit.
        let role: DriveSharedRole = requestedRole == .admin ? .edit : requestedRole
        let addedMember = DriveSharedMember(did: normalizedDID, handle: handle, role: role, addedAt: now)
        let nextMemberList = try DriveSharedMemberList(
            members: currentMemberList.members + [addedMember],
            formerEditors: currentMemberList.formerEditors.filter { $0.did != normalizedDID }
        )

        var recipientKeys = existingRecipientKeys
        recipientKeys[ownerDID] = ownerIdentity.publicKey
        recipientKeys[normalizedDID] = pubKey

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

        try await host.applyWrites(
            [.create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record)],
            in: space,
            repo: ownerDID
        )
        try await host.putMembers(
            [(did: normalizedDID, read: true, write: role.canWrite)],
            in: space
        )

        return DriveMemberUpdateResult(
            newKeyVersion: nextKeyVersion,
            newFolderKey: nextFolderKey,
            newFolderKeyRecord: nextKeyRecord,
            memberList: nextMemberList,
            sealedPinRecords: sealedPins
        )
    }

    /// Updates an existing collaborator's role (`Editor` <-> `Viewer`) in an active Mode 1 shared folder,
    /// recording `formerEditors` when demoting an editor so prior work remains valid while future writes
    /// are rejected, signing `folderKey/<n+1>`, and updating Space permissions.
    func updateMemberRole(
        did memberDID: String,
        to requestedRole: DriveSharedRole,
        in space: SpaceRef,
        ownerDID: String,
        ownerIdentity: DriveSharingIdentity,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        recipientKeys existingRecipientKeys: [String: DriveSharingPublicKey],
        demotedEditorLastHead: Int? = nil,
        now: Date = Date()
    ) async throws -> DriveMemberUpdateResult {
        guard memberDID != ownerDID else { throw DriveError.invalidReaders }
        guard let existingIndex = currentMemberList.members.firstIndex(where: { $0.did == memberDID }) else {
            throw DriveError.missing
        }
        let targetRole: DriveSharedRole = requestedRole == .admin ? .edit : requestedRole
        let existingMember = currentMemberList.members[existingIndex]

        var updatedMembers = currentMemberList.members
        updatedMembers[existingIndex].role = targetRole

        var updatedFormerEditors = currentMemberList.formerEditors.filter { $0.did != memberDID }
        if existingMember.role.canWrite && !targetRole.canWrite, let lastHead = demotedEditorLastHead {
            updatedFormerEditors.append(
                DriveFormerEditor(did: memberDID, lastAcceptedHead: lastHead, removedAt: now)
            )
        }

        let nextMemberList = try DriveSharedMemberList(
            members: updatedMembers,
            formerEditors: updatedFormerEditors
        )

        var recipientKeys = existingRecipientKeys
        recipientKeys[ownerDID] = ownerIdentity.publicKey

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

        try await host.applyWrites(
            [.create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record)],
            in: space,
            repo: ownerDID
        )
        try await host.putMembers(
            [(did: memberDID, read: true, write: targetRole.canWrite)],
            in: space
        )

        return DriveMemberUpdateResult(
            newKeyVersion: nextKeyVersion,
            newFolderKey: nextFolderKey,
            newFolderKeyRecord: nextKeyRecord,
            memberList: nextMemberList,
            sealedPinRecords: []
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
