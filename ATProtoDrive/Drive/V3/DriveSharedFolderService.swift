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

struct DriveMemberAddResult: Equatable, Sendable {
    let addedMember: DriveSharedMember
    let newKeyVersion: Int
    let newFolderKey: Data
    let newFolderKeyRecord: DriveFolderKeyRecord
    let updatedMemberList: DriveSharedMemberList
    let sealedPinRecords: [DriveV3Sealed]
}

struct DriveMemberRoleChangeResult: Equatable, Sendable {
    let memberDID: String
    let previousRole: DriveSharedRole
    let newRole: DriveSharedRole
    let newKeyVersion: Int
    let newFolderKey: Data
    let newFolderKeyRecord: DriveFolderKeyRecord
    let updatedMemberList: DriveSharedMemberList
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
        existingItemsToMove: [DriveV3Item] = [],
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
        var reusedContents: [DriveV3Sealed] = []
        var reusedByVersionIndex: [UUID: [Int: DriveV3Sealed]] = [:]
        for entry in existingContentsToMove {
            let sealed = try Self.reuseContentRecord(entry.content, index: entry.index, folderKeys: folderKeys)
            reusedContents.append(sealed)
            reusedByVersionIndex[entry.content.version, default: [:]][entry.index] = sealed
        }

        var sealedMovedItems: [DriveV3Sealed] = []
        for item in existingItemsToMove {
            let remappedVersions: [DriveV3Version] = item.versions.map { version in
                guard version.size > 0 else {
                    return DriveV3Version(id: version.id, date: version.date, size: 0, content: [])
                }
                let byIndex = reusedByVersionIndex[version.id] ?? [:]
                let refs = byIndex.keys.sorted().compactMap { idx -> DriveV3ContentRef? in
                    guard let sealed = byIndex[idx] else { return nil }
                    return DriveV3ContentRef(repo: nil, key: sealed.key, digest: sealed.hash)
                }
                return DriveV3Version(
                    id: version.id,
                    date: version.date,
                    size: version.size,
                    content: refs.isEmpty ? version.content : refs
                )
            }
            let moved = DriveV3Item(
                id: item.id,
                parent: item.parent,
                name: item.name,
                kind: item.kind,
                created: item.created,
                modified: item.modified,
                starred: item.starred,
                trashedAt: item.trashedAt,
                versions: remappedVersions,
                sharedMount: nil
            )
            try sealedMovedItems.append(DriveV3Codec.seal(.item(moved), folderKeys))
        }

        var writes: [DriveV3Write] = [
            .create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record),
        ]
        writes += reusedContents.map { .create(.content, key: $0.key, $0.record) }
        writes += sealedMovedItems.map { .create(.item, key: $0.key, $0.record) }
        try await applyWritesChunked(writes, in: space, repo: ownerDID)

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

    // MARK: 4b. Adding a Member & Changing Roles

    /// Adds a new collaborator to an existing shared folder by evaluating their TOFU pin,
    /// issuing signed `folderKey/<n+1>` chained to `n` (so they can decrypt historical items),
    /// and granting Space read/write permissions.
    func addMember(
        did newMemberDID: String,
        handle newMemberHandle: String?,
        role requestedRole: DriveSharedRole,
        to space: SpaceRef,
        ownerDID: String,
        driveKeys: DriveV3Keys,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        existingRecipientKeys: [String: DriveSharingPublicKey],
        pinStore: inout DrivePinStore,
        now: Date = Date()
    ) async throws -> DriveMemberAddResult {
        let did = newMemberDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard did != ownerDID else { throw DriveError.invalidReaders }
        guard !currentMemberList.members.contains(where: { $0.did == did }) else {
            throw DriveError.invalidReaders
        }
        guard let pubKey = try await fetchSharingKey(for: did) else {
            throw DriveError.recipientSharingNotEnabled(did: newMemberHandle ?? did)
        }

        var sealedPins: [DriveV3Sealed] = []
        let (verification, sealedPin) = try pinStore.evaluate(did: did, observedKey: pubKey, keys: driveKeys, now: now)
        switch verification {
        case .keyChanged:
            throw DriveError.sharingKeyChanged(did: did)
        case .newlyPinned, .matched:
            if let sealedPin { sealedPins.append(sealedPin) }
        }

        let ownerIdentity = try driveKeys.sharingIdentity()
        let role: DriveSharedRole = requestedRole == .admin ? .edit : requestedRole
        let addedMember = DriveSharedMember(did: did, handle: newMemberHandle, role: role, addedAt: now)
        let nextMembers = currentMemberList.members + [addedMember]
        let nextFormerEditors = currentMemberList.formerEditors.filter { $0.did != did }
        let nextMemberList = try DriveSharedMemberList(members: nextMembers, formerEditors: nextFormerEditors)

        var recipientKeys = existingRecipientKeys
        recipientKeys[ownerDID] = ownerIdentity.publicKey
        recipientKeys[did] = pubKey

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
        try await host.applyWrites([.create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record)], in: space, repo: ownerDID)
        try await host.putMembers([(did: did, read: true, write: role.canWrite)], in: space)

        return DriveMemberAddResult(
            addedMember: addedMember,
            newKeyVersion: nextKeyVersion,
            newFolderKey: nextFolderKey,
            newFolderKeyRecord: nextKeyRecord,
            updatedMemberList: nextMemberList,
            sealedPinRecords: sealedPins
        )
    }

    /// Changes an existing collaborator's role between Viewer and Editor.
    /// - Promoting Viewer → Editor publishes a signed `folderKey/<n+1>` with the updated roster and grants write permission.
    /// - Demoting Editor → Viewer copies unique blobs from the editor's repo (per `mode`), rotates to `folderKey/<n+1>`
    ///   recording `DriveFormerEditor.lastAcceptedHead`, rewrites their live items under `n+1`, and revokes write permission.
    func changeMemberRole(
        did memberDID: String,
        to requestedRole: DriveSharedRole,
        in space: SpaceRef,
        ownerDID: String,
        ownerIdentity: DriveSharingIdentity,
        currentKeyVersion: Int,
        currentFolderKey: Data,
        currentMemberList: DriveSharedMemberList,
        recipientKeys: [String: DriveSharingPublicKey],
        demotedEditorLastHead: Int? = nil,
        demotedEditorItems: [DriveV3Item] = [],
        demotedEditorContents: [UUID: [DriveV3Content]] = [:],
        ownerExistingBlobCIDs: Set<String> = [],
        mode: DriveMemberRemovalMode = .copyBeforeRemoval,
        now: Date = Date()
    ) async throws -> DriveMemberRoleChangeResult {
        guard memberDID != ownerDID else { throw DriveError.invalidReaders }
        guard let existingMember = currentMemberList.members.first(where: { $0.did == memberDID }) else {
            throw DriveError.missing
        }
        let targetRole: DriveSharedRole = requestedRole == .admin ? .edit : requestedRole
        guard targetRole != existingMember.role else {
            throw DriveError.invalidData
        }

        let isDemotion = existingMember.role.canWrite && !targetRole.canWrite
        var copiedCIDs: [String] = []
        var atRiskItems: [String] = []
        var copiedBlobMap: [String: Blob] = [:]

        if isDemotion {
            var uniqueBlobs: [(cid: String, itemName: String)] = []
            var seenCIDs = ownerExistingBlobCIDs
            for item in demotedEditorItems {
                for version in item.versions {
                    for content in demotedEditorContents[version.id] ?? [] {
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

            if mode == .copyBeforeRemoval {
                let host = self.host
                try await DriveBlockRunner.run(
                    uniqueBlobs.map(\.cid),
                    maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
                    operation: { cid in
                        let bytes = try await host.downloadBlob(cid: cid, in: space, repo: memberDID)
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
        }

        let updatedMembers = currentMemberList.members.map { member -> DriveSharedMember in
            guard member.did == memberDID else { return member }
            var copy = member
            copy.role = targetRole
            return copy
        }
        var formerEditors = currentMemberList.formerEditors.filter { $0.did != memberDID }
        if isDemotion, let lastHead = demotedEditorLastHead {
            formerEditors.append(DriveFormerEditor(did: memberDID, lastAcceptedHead: lastHead, removedAt: now))
        }
        let nextMemberList = try DriveSharedMemberList(members: updatedMembers, formerEditors: formerEditors)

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

        var ownerWrites: [DriveV3Write] = [
            .create(.folderKey, key: sealedKeyRecord.key, sealedKeyRecord.record),
        ]
        var rewrittenItems: [DriveV3Item] = []

        if isDemotion && !demotedEditorItems.isEmpty {
            let nextFolderKeys = try DriveV3Keys(drive: nextFolderKey, space: space.uriString())
            for item in demotedEditorItems {
                var rewrittenVersions: [DriveV3Version] = []
                for version in item.versions {
                    var newRefs: [DriveV3ContentRef] = []
                    let contents = demotedEditorContents[version.id] ?? []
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
        }

        try await applyWritesChunked(ownerWrites, in: space, repo: ownerDID)
        try await host.putMembers([(did: memberDID, read: true, write: targetRole.canWrite)], in: space)

        return DriveMemberRoleChangeResult(
            memberDID: memberDID,
            previousRole: existingMember.role,
            newRole: targetRole,
            newKeyVersion: nextKeyVersion,
            newFolderKey: nextFolderKey,
            newFolderKeyRecord: nextKeyRecord,
            updatedMemberList: nextMemberList,
            copiedBlobCIDs: copiedCIDs,
            atRiskItemNames: atRiskItems,
            rewrittenItems: rewrittenItems
        )
    }

    private func applyWritesChunked(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
        guard !writes.isEmpty else { return }
        let chunkSize = 180
        var start = 0
        while start < writes.count {
            let end = min(start + chunkSize, writes.count)
            try await host.applyWrites(Array(writes[start..<end]), in: space, repo: repo)
            start = end
        }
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
        existingKeys: Set<String> = [],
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
        var knownKeys = existingKeys
        let retryLimit = max(0, maxRetries)

        for attempt in 0...retryLimit {
            let folderKeys = try DriveV3Keys(drive: currentKey, space: spaceURI)
            let sealedItems = try items.map { try DriveV3Codec.seal(.item($0), folderKeys) }
            let writes: [DriveV3Write] = sealedItems.map { sealed in
                knownKeys.contains(sealed.key)
                    ? .update(.item, key: sealed.key, sealed.record)
                    : .create(.item, key: sealed.key, sealed.record)
            }
            try await host.applyWrites(writes, in: space, repo: authorDID)
            for sealed in sealedItems { knownKeys.insert(sealed.key) }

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

// MARK: - Mounted Shared-Folder Overlay Coordinator

/// Per-mount sync or security status surfaced when a mounted shared folder's foreign PDS is degraded
/// or fails cryptographic verification, without blocking personal My Drive operations.
struct DriveSharedMountSyncWarning: Equatable, Sendable {
    let folderID: UUID
    let spaceURI: String
    let message: String
    let isSecurityHalt: Bool
}

/// Coordinates mounted `blue.catbird.drive.folder` Spaces inside `DriveV3Storage` so both My Drive
/// and Finder File Provider transparently load, merge, decrypt, and commit shared folder subtrees.
actor DriveSharedFolderCoordinator {
    private struct MountedState: Sendable {
        var mount: DriveSharedMount
        var space: SpaceRef
        var latestKeyVersion: Int
        var keysByVersion: [Int: Data]
        var memberList: DriveSharedMemberList
        var ownerPublicKey: DriveSharingPublicKey
        var mergedItems: [UUID: DriveV3Item]
        var mergedAuthorByItem: [UUID: String]
        var localItemKeys: Set<String>
        var cachedContents: [UUID: [DriveV3Content]]
        var writesHalted: Bool
    }

    private struct VersionOwner: Sendable {
        let folderID: UUID
        let version: DriveV3Version
        let authorDID: String
    }

    let localDID: String
    let service: DriveSharedFolderService

    private var mounts: [UUID: MountedState] = [:]
    private var versionOwners: [UUID: VersionOwner] = [:]
    private var warnings: [UUID: DriveSharedMountSyncWarning] = [:]

    init(localDID: String, service: DriveSharedFolderService) {
        self.localDID = localDID
        self.service = service
    }

    func invalidate() {
        mounts.removeAll()
        versionOwners.removeAll()
        warnings.removeAll()
    }

    func activeWarnings() -> [UUID: DriveSharedMountSyncWarning] {
        warnings
    }

    func cachedOverlayItems(for activeMounts: [(folderID: UUID, mount: DriveSharedMount)]) -> [DriveItem] {
        var items: [DriveItem] = []
        for (folderID, _) in activeMounts {
            guard let state = mounts[folderID] else { continue }
            items.append(contentsOf: Self.translateToCatalogItems(state.mergedItems, mountFolderID: folderID))
        }
        return items
    }

    func hasVersion(_ versionID: UUID) -> Bool {
        versionOwners[versionID] != nil
    }

    /// Synchronizes all active mounted shared folders independently so one slow or unreachable
    /// foreign PDS never blocks personal My Drive items or other healthy mounts.
    func syncMounts(
        _ activeMounts: [(folderID: UUID, mount: DriveSharedMount)],
        driveKeys: DriveV3Keys,
        pinStore: DrivePinStore?
    ) async -> [DriveItem] {
        let activeIDs = Set(activeMounts.map(\.folderID))
        for staleID in mounts.keys where !activeIDs.contains(staleID) {
            mounts.removeValue(forKey: staleID)
            warnings.removeValue(forKey: staleID)
        }
        rebuildVersionIndex()

        var overlaid: [DriveItem] = []
        for (folderID, mount) in activeMounts {
            do {
                let state = try await syncSingleMount(
                    folderID: folderID,
                    mount: mount,
                    driveKeys: driveKeys,
                    pinStore: pinStore
                )
                mounts[folderID] = state
                warnings.removeValue(forKey: folderID)
                overlaid.append(contentsOf: Self.translateToCatalogItems(state.mergedItems, mountFolderID: folderID))
            } catch is CancellationError {
                if let cached = mounts[folderID] {
                    overlaid.append(contentsOf: Self.translateToCatalogItems(cached.mergedItems, mountFolderID: folderID))
                }
            } catch {
                let isSecurityHalt = Self.isSecurityVerificationError(error)
                if isSecurityHalt {
                    if var existing = mounts[folderID] {
                        existing.writesHalted = true
                        mounts[folderID] = existing
                    } else if let space = try? SpaceRef(uriString: mount.spaceURI),
                              let identity = try? driveKeys.sharingIdentity(),
                              let emptyMembers = try? DriveSharedMemberList(members: [
                                  DriveSharedMember(did: mount.ownerDID, handle: nil, role: .admin, addedAt: Date()),
                              ]) {
                        mounts[folderID] = MountedState(
                            mount: mount,
                            space: space,
                            latestKeyVersion: mount.latestKeyVersion,
                            keysByVersion: [:],
                            memberList: emptyMembers,
                            ownerPublicKey: identity.publicKey,
                            mergedItems: [:],
                            mergedAuthorByItem: [:],
                            localItemKeys: [],
                            cachedContents: [:],
                            writesHalted: true
                        )
                    }
                }
                let message = Self.describeSyncFailure(error, isSecurityHalt: isSecurityHalt)
                warnings[folderID] = DriveSharedMountSyncWarning(
                    folderID: folderID,
                    spaceURI: mount.spaceURI,
                    message: message,
                    isSecurityHalt: isSecurityHalt
                )
                if let cached = mounts[folderID] {
                    overlaid.append(contentsOf: Self.translateToCatalogItems(cached.mergedItems, mountFolderID: folderID))
                }
            }
        }
        rebuildVersionIndex()
        return overlaid
    }

    /// Commits edits inside a mounted shared folder subtree via `commitWithKeyCheck`,
    /// uploading any new encrypted blocks into the writer's own repo in the shared Space.
    func commitSubtree(
        folderID: UUID,
        mount: DriveSharedMount,
        beforeItems: [UUID: DriveItem],
        draftItems: [UUID: DriveItem],
        from source: any DriveReadable,
        driveKeys: DriveV3Keys,
        pinStore: DrivePinStore?
    ) async throws -> [DriveItem] {
        guard mount.role.canWrite else { throw DriveError.readOnly }
        if mounts[folderID]?.writesHalted == true {
            throw DriveError.folderKeyOmitted
        }

        let currentState: MountedState
        if let cached = mounts[folderID], !cached.keysByVersion.isEmpty {
            currentState = cached
        } else {
            do {
                let synced = try await syncSingleMount(
                    folderID: folderID,
                    mount: mount,
                    driveKeys: driveKeys,
                    pinStore: pinStore
                )
                mounts[folderID] = synced
                warnings.removeValue(forKey: folderID)
                currentState = synced
            } catch {
                if Self.isSecurityVerificationError(error) {
                    if var existing = mounts[folderID] {
                        existing.writesHalted = true
                        mounts[folderID] = existing
                    }
                    warnings[folderID] = DriveSharedMountSyncWarning(
                        folderID: folderID,
                        spaceURI: mount.spaceURI,
                        message: Self.describeSyncFailure(error, isSecurityHalt: true),
                        isSecurityHalt: true
                    )
                }
                throw error
            }
        }

        guard !currentState.writesHalted else { throw DriveError.folderKeyOmitted }
        guard currentState.memberList.role(for: localDID)?.canWrite == true else {
            throw DriveError.readOnly
        }

        let identity = try driveKeys.sharingIdentity()
        let space = currentState.space
        let spaceURI = space.uriString()

        // Verify latest folder key before uploading any new content records.
        let latestKeyInfo: (version: Int, folderKey: Data)
        do {
            latestKeyInfo = try await service.fetchLatestFolderKey(
                in: space,
                ownerDID: mount.ownerDID,
                recipientDID: localDID,
                identity: identity,
                ownerPublicKey: currentState.ownerPublicKey
            )
        } catch {
            if Self.isSecurityVerificationError(error) {
                mounts[folderID]?.writesHalted = true
                warnings[folderID] = DriveSharedMountSyncWarning(
                    folderID: folderID,
                    spaceURI: spaceURI,
                    message: Self.describeSyncFailure(error, isSecurityHalt: true),
                    isSecurityHalt: true
                )
            }
            throw error
        }

        let minimumVersion = max(mount.latestKeyVersion, currentState.latestKeyVersion)
        guard latestKeyInfo.version >= minimumVersion else {
            mounts[folderID]?.writesHalted = true
            warnings[folderID] = DriveSharedMountSyncWarning(
                folderID: folderID,
                spaceURI: spaceURI,
                message: "Folder key version rolled back; writes halted.",
                isSecurityHalt: true
            )
            throw DriveError.folderKeyOmitted
        }

        let latestFolderKeys = try DriveV3Keys(drive: latestKeyInfo.folderKey, space: spaceURI)
        var existingVersions: [UUID: DriveV3Version] = [:]
        for item in currentState.mergedItems.values {
            for version in item.versions {
                existingVersions[version.id] = version
            }
        }

        var changedItems: [DriveV3Item] = []
        var contentWrites: [DriveV3Write] = []
        var newCachedContents: [UUID: [DriveV3Content]] = [:]

        for item in draftItems.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            guard !item.isSharedFolder else { throw DriveError.invalidLocation }
            let previous = beforeItems[item.id]
            guard previous != item else { continue }
            var v3Versions: [DriveV3Version] = []
            for version in item.versions {
                if version.size == 0 {
                    v3Versions.append(DriveV3Version(id: version.id, date: version.date, size: 0, content: []))
                } else if let known = existingVersions[version.id] ?? version.copyOf.flatMap({ existingVersions[$0] }),
                          known.size == version.size {
                    v3Versions.append(DriveV3Version(id: version.id, date: version.date, size: version.size, content: known.content))
                } else {
                    let uploaded = try await uploadVersion(version, from: source, folderKeys: latestFolderKeys)
                    v3Versions.append(uploaded.version)
                    contentWrites.append(contentsOf: uploaded.writes)
                    newCachedContents[version.id] = uploaded.contents
                }
            }
            let sharedParent: UUID? = (item.parent == folderID) ? nil : item.parent
            changedItems.append(DriveV3Item(
                id: item.id,
                parent: sharedParent,
                name: item.name,
                kind: item.kind,
                created: item.created,
                modified: item.modified,
                starred: item.starred,
                trashedAt: item.trashedAt,
                versions: v3Versions,
                sharedMount: nil
            ))
        }

        let removedIDs = Set(beforeItems.keys).subtracting(draftItems.keys)
        guard !changedItems.isEmpty || !removedIDs.isEmpty else {
            return Self.translateToCatalogItems(currentState.mergedItems, mountFolderID: folderID)
        }

        if !contentWrites.isEmpty {
            try await applyWritesChunked(contentWrites, in: space, repo: localDID)
        }

        if !changedItems.isEmpty {
            do {
                _ = try await service.commitWithKeyCheck(
                    items: changedItems,
                    in: space,
                    authorDID: localDID,
                    authorIdentity: identity,
                    ownerDID: mount.ownerDID,
                    ownerPublicKey: currentState.ownerPublicKey,
                    existingKeys: currentState.localItemKeys
                )
            } catch {
                if Self.isSecurityVerificationError(error) {
                    mounts[folderID]?.writesHalted = true
                    warnings[folderID] = DriveSharedMountSyncWarning(
                        folderID: folderID,
                        spaceURI: spaceURI,
                        message: Self.describeSyncFailure(error, isSecurityHalt: true),
                        isSecurityHalt: true
                    )
                }
                throw error
            }
        }

        if !removedIDs.isEmpty {
            var deleteWrites: [DriveV3Write] = []
            let orderedKeySets = try currentState.keysByVersion
                .sorted { $0.key > $1.key }
                .map { try DriveV3Keys(drive: $0.value, space: spaceURI) }
            var keySets = [latestFolderKeys] + orderedKeySets
            var seenDeleteKeys = Set<String>()
            for id in removedIDs {
                for keySet in keySets {
                    let rkey = try keySet.recordKey(.item, id: id)
                    if currentState.localItemKeys.contains(rkey), seenDeleteKeys.insert(rkey).inserted {
                        deleteWrites.append(.delete(.item, key: rkey))
                    }
                }
            }
            if !deleteWrites.isEmpty {
                try await applyWritesChunked(deleteWrites, in: space, repo: localDID)
            }
            keySets.removeAll()
        }

        var refreshed = try await syncSingleMount(
            folderID: folderID,
            mount: mount,
            driveKeys: driveKeys,
            pinStore: pinStore
        )
        for (versionID, contents) in newCachedContents {
            refreshed.cachedContents[versionID] = contents
        }
        mounts[folderID] = refreshed
        warnings.removeValue(forKey: folderID)
        rebuildVersionIndex()
        return Self.translateToCatalogItems(refreshed.mergedItems, mountFolderID: folderID)
    }

    func blocks(of version: DriveVersion) async throws -> [String]? {
        guard let owner = versionOwners[version.id] ?? version.copyOf.flatMap({ versionOwners[$0] }) else {
            return nil
        }
        let records = try await contentRecords(for: owner)
        return records.flatMap { record in
            stride(from: 0, to: record.hashes.count, by: 32).map { start in
                record.hashes.dropFirst(start).prefix(32).map { String(format: "%02x", $0) }.joined()
            }
        }
    }

    func readBlock(_ block: DriveBlock) async throws -> Data? {
        guard let owner = versionOwners[block.version.id] ?? block.version.copyOf.flatMap({ versionOwners[$0] }),
              let state = mounts[owner.folderID] else {
            return nil
        }
        let records = try await contentRecords(for: owner)
        var remaining = block.index
        for record in records {
            let blockCount = record.hashes.count / 32
            if remaining >= blockCount {
                remaining -= blockCount
                continue
            }
            switch record.body {
            case .inline(let bytes):
                guard remaining == 0 else { throw DriveError.invalidBlock }
                return bytes
            case .parts(let parts):
                var partIndex = remaining
                for part in parts {
                    if partIndex >= part.blocks {
                        partIndex -= part.blocks
                        continue
                    }
                    guard let cid = part.blob.ref?.cid.string else { throw DriveError.invalidBlock }
                    let repo = owner.version.content.first?.repo ?? owner.authorDID
                    let sealed = try await service.host.downloadBlob(cid: cid, in: state.space, repo: repo)
                    let plain = try DriveV3Part.open(sealed, key: part.key)
                    let start = partIndex * DriveFormat.blockSize
                    let end = min(start + block.size, plain.count)
                    guard start <= end, end <= plain.count else { throw DriveError.invalidBlock }
                    return plain.subdata(in: start..<end)
                }
            }
        }
        throw DriveError.invalidBlock
    }

    // MARK: Private Helpers

    private func syncSingleMount(
        folderID: UUID,
        mount: DriveSharedMount,
        driveKeys: DriveV3Keys,
        pinStore: DrivePinStore?
    ) async throws -> MountedState {
        let space = try SpaceRef(uriString: mount.spaceURI)
        guard space.spaceType == DriveSharedFolder.spaceType else {
            throw DriveError.wrongPolicy
        }
        let spaceURI = space.uriString()
        let identity = try driveKeys.sharingIdentity()

        let ownerPublicKey: DriveSharingPublicKey
        if mount.ownerDID == localDID {
            ownerPublicKey = identity.publicKey
        } else if let fetched = try await service.fetchSharingKey(for: mount.ownerDID) {
            ownerPublicKey = fetched
        } else {
            throw DriveError.notConfigured
        }

        if let pinStore, let pinned = pinStore.pins[mount.ownerDID], pinned.publicKey != ownerPublicKey {
            throw DriveError.sharingKeyChanged(did: mount.ownerDID)
        }

        let latestCheck = try await service.fetchLatestFolderKey(
            in: space,
            ownerDID: mount.ownerDID,
            recipientDID: localDID,
            identity: identity,
            ownerPublicKey: ownerPublicKey
        )

        let listedKeys = try await service.host.listRecords(in: space, repo: mount.ownerDID, kind: .folderKey)
        var keyRecords: [Int: DriveFolderKeyRecord] = [:]
        for entry in listedKeys {
            guard let raw = entry.record else { continue }
            let (parsed, _) = try DriveFolderKeyRecord.fromRecord(raw, key: entry.key)
            keyRecords[parsed.keyVersion] = parsed
        }
        let chain = try DriveFolderKeyRecord.unwrapKeyChain(
            records: keyRecords,
            for: localDID,
            identity: identity,
            ownerPublicKey: ownerPublicKey,
            spaceURI: spaceURI
        )

        let minimumVersion = max(mount.latestKeyVersion, mounts[folderID]?.latestKeyVersion ?? 0)
        guard chain.latestVersion >= minimumVersion, latestCheck.version == chain.latestVersion else {
            throw DriveError.folderKeyOmitted
        }

        let orderedKeySets = try chain.keysByVersion
            .sorted { $0.key > $1.key }
            .map { try DriveV3Keys(drive: $0.value, space: spaceURI) }

        var candidateRepos = Set(chain.latestMemberList.members.filter(\.role.canWrite).map(\.did))
        candidateRepos.formUnion(chain.latestMemberList.formerEditors.map(\.did))
        if let writers = try? await service.host.listWriters(in: space) {
            for repoDID in writers.keys where chain.latestMemberList.role(for: repoDID)?.canWrite == true
                || chain.latestMemberList.formerEditor(for: repoDID) != nil {
                candidateRepos.insert(repoDID)
            }
        }

        var sharedRecords: [DriveSharedItemRecord] = []
        var localItemKeys = Set<String>()
        var authorByItem: [UUID: String] = [:]

        for repoDID in candidateRepos.sorted() {
            let member = chain.latestMemberList.members.first { $0.did == repoDID }
            let authorLabel = member?.handle ?? repoDID
            let listedItems = try await service.host.listRecords(in: space, repo: repoDID, kind: .item)
            for listed in listedItems {
                if repoDID == localDID {
                    localItemKeys.insert(listed.key)
                }
                guard let raw = listed.record else { continue }
                for keySet in orderedKeySets {
                    if let (entry, _) = try? DriveV3Codec.entry(raw, key: listed.key, keySet),
                       case .item(let item) = entry {
                        let editCount = max(1, item.versions.count)
                        let vector = DriveVersionVector([repoDID: editCount])
                        sharedRecords.append(DriveSharedItemRecord(
                            item: item,
                            authorDID: repoDID,
                            authorLabel: authorLabel,
                            vector: vector,
                            deletedAt: nil
                        ))
                        if authorByItem[item.id] == nil {
                            authorByItem[item.id] = repoDID
                        }
                        break
                    }
                }
            }
        }

        let merged = try DriveSharedMerger.merge(records: sharedRecords)
        for copy in merged.conflictCopies {
            authorByItem[copy.copyItem.id] = copy.sourceAuthorDID
        }
        var updatedMount = mount
        updatedMount.latestKeyVersion = chain.latestVersion
        updatedMount.memberCount = chain.latestMemberList.members.count
        if let updatedRole = chain.latestMemberList.role(for: localDID) {
            updatedMount.role = updatedRole
        }

        return MountedState(
            mount: updatedMount,
            space: space,
            latestKeyVersion: chain.latestVersion,
            keysByVersion: chain.keysByVersion,
            memberList: chain.latestMemberList,
            ownerPublicKey: ownerPublicKey,
            mergedItems: merged.items,
            mergedAuthorByItem: authorByItem,
            localItemKeys: localItemKeys,
            cachedContents: mounts[folderID]?.cachedContents ?? [:],
            writesHalted: false
        )
    }

    private func contentRecords(for owner: VersionOwner) async throws -> [DriveV3Content] {
        guard var state = mounts[owner.folderID] else { throw DriveError.invalidBlock }
        if let cached = state.cachedContents[owner.version.id] {
            return cached
        }
        let orderedKeySets = try state.keysByVersion
            .sorted { $0.key > $1.key }
            .map { try DriveV3Keys(drive: $0.value, space: state.space.uriString()) }

        var contentByRepo: [String: [String: ATProtocolUnknown]] = [:]
        var opened: [DriveV3Content] = []
        for ref in owner.version.content {
            let repo = ref.repo ?? owner.authorDID
            if contentByRepo[repo] == nil {
                let listed = try await service.host.listRecords(in: state.space, repo: repo, kind: .content)
                contentByRepo[repo] = Dictionary(
                    listed.compactMap { entry in entry.record.map { (entry.key, $0) } },
                    uniquingKeysWith: { _, latest in latest }
                )
            }
            guard let raw = contentByRepo[repo]?[ref.key] else { throw DriveError.invalidBlock }
            var decoded: DriveV3Content?
            for keySet in orderedKeySets {
                if let candidate = try? DriveV3Codec.content(raw, ref: ref, keySet) {
                    decoded = candidate
                    break
                }
            }
            guard let decoded else { throw DriveError.invalidBlock }
            opened.append(decoded)
        }
        state.cachedContents[owner.version.id] = opened
        mounts[owner.folderID] = state
        return opened
    }

    private func uploadVersion(
        _ version: DriveVersion,
        from source: any DriveReadable,
        folderKeys: DriveV3Keys
    ) async throws -> (version: DriveV3Version, writes: [DriveV3Write], contents: [DriveV3Content]) {
        let parts = try await source.parts(of: version)
        var hashes = Data(capacity: parts.count * 32)
        var blocksData: [Data] = []
        blocksData.reserveCapacity(parts.count)
        for part in parts {
            let bytes = try await source.verified(part)
            blocksData.append(bytes)
            hashes.append(contentsOf: SHA256.hash(data: bytes))
        }

        if parts.count == 1, let single = blocksData.first {
            let content = DriveV3Content(version: version.id, hashes: hashes, body: .inline(single))
            let sealed = try DriveV3Codec.seal(content, index: 0, folderKeys)
            let ref = DriveV3ContentRef(repo: localDID, key: sealed.key, digest: sealed.hash)
            let v3Version = DriveV3Version(id: version.id, date: version.date, size: version.size, content: [ref])
            return (v3Version, [.create(.content, key: sealed.key, sealed.record)], [content])
        }

        var contentParts: [DriveV3Content.Part] = []
        let chunkSize = DriveV3Content.maximumPartBlocks
        var index = 0
        while index < blocksData.count {
            let end = min(index + chunkSize, blocksData.count)
            var joined = Data()
            for idx in index..<end {
                joined.append(blocksData[idx])
            }
            let partKey = try DriveFolderKeyRecord.generateFolderKey()
            let sealedPart = try DriveV3Part.seal(joined, key: partKey)
            let blob = try await service.host.uploadBlob(sealedPart)
            contentParts.append(DriveV3Content.Part(key: partKey, blocks: end - index, blob: blob))
            index = end
        }
        let content = DriveV3Content(version: version.id, hashes: hashes, body: .parts(contentParts))
        let sealed = try DriveV3Codec.seal(content, index: 0, folderKeys)
        let ref = DriveV3ContentRef(repo: localDID, key: sealed.key, digest: sealed.hash)
        let v3Version = DriveV3Version(id: version.id, date: version.date, size: version.size, content: [ref])
        return (v3Version, [.create(.content, key: sealed.key, sealed.record)], [content])
    }

    private func applyWritesChunked(_ writes: [DriveV3Write], in space: SpaceRef, repo: String) async throws {
        guard !writes.isEmpty else { return }
        let chunkSize = 180
        var start = 0
        while start < writes.count {
            let end = min(start + chunkSize, writes.count)
            try await service.host.applyWrites(Array(writes[start..<end]), in: space, repo: repo)
            start = end
        }
    }

    private func rebuildVersionIndex() {
        var rebuilt: [UUID: VersionOwner] = [:]
        for (folderID, state) in mounts {
            for item in state.mergedItems.values {
                let author = state.mergedAuthorByItem[item.id] ?? state.mount.ownerDID
                for version in item.versions {
                    rebuilt[version.id] = VersionOwner(folderID: folderID, version: version, authorDID: author)
                }
            }
        }
        versionOwners = rebuilt
    }

    private static func translateToCatalogItems(_ items: [UUID: DriveV3Item], mountFolderID: UUID) -> [DriveItem] {
        items.values.map { raw in
            var translated = DriveItem(raw)
            if translated.parent == nil {
                translated.parent = mountFolderID
            }
            return translated
        }
    }

    private static func isSecurityVerificationError(_ error: Error) -> Bool {
        guard let driveError = error as? DriveError else { return false }
        switch driveError {
        case .folderKeyOmitted, .invalidData, .wrongPolicy, .sharingKeyChanged:
            return true
        default:
            return false
        }
    }

    private static func describeSyncFailure(_ error: Error, isSecurityHalt: Bool) -> String {
        if isSecurityHalt {
            return "Shared folder key verification failed; writes are halted until verified."
        }
        return "Shared folder server unreachable; showing cached metadata."
    }
}
