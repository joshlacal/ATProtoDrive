import Foundation
import Petrel

/// Metadata describing a Team Shared Drive Space governed by an Atmosphere Group (`org.atgrp.policy`).
struct TeamDriveMetadata: Codable, Hashable, Identifiable, Sendable {
    let spaceURI: String
    let groupDID: String
    let groupHandle: String?
    let groupDisplayName: String
    let driveName: String
    let roleGrants: [SpaceGroupRoleGrant]
    let publicRead: Bool
    let unlisted: Bool
    let canWrite: Bool

    init(
        spaceURI: String,
        groupDID: String,
        groupHandle: String?,
        groupDisplayName: String,
        driveName: String,
        roleGrants: [SpaceGroupRoleGrant],
        publicRead: Bool,
        unlisted: Bool,
        canWrite: Bool = false
    ) {
        self.spaceURI = spaceURI
        self.groupDID = groupDID
        self.groupHandle = groupHandle
        self.groupDisplayName = groupDisplayName
        self.driveName = driveName
        self.roleGrants = roleGrants
        self.publicRead = publicRead
        self.unlisted = unlisted
        self.canWrite = canWrite
    }

    private enum CodingKeys: String, CodingKey {
        case spaceURI, groupDID, groupHandle, groupDisplayName, driveName, roleGrants, publicRead, unlisted, canWrite
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.spaceURI = try container.decode(String.self, forKey: .spaceURI)
        self.groupDID = try container.decode(String.self, forKey: .groupDID)
        self.groupHandle = try container.decodeIfPresent(String.self, forKey: .groupHandle)
        self.groupDisplayName = try container.decode(String.self, forKey: .groupDisplayName)
        self.driveName = try container.decode(String.self, forKey: .driveName)
        self.roleGrants = try container.decode([SpaceGroupRoleGrant].self, forKey: .roleGrants)
        self.publicRead = try container.decode(Bool.self, forKey: .publicRead)
        self.unlisted = try container.decode(Bool.self, forKey: .unlisted)
        self.canWrite = try container.decodeIfPresent(Bool.self, forKey: .canWrite) ?? false
    }

    var id: String { spaceURI }

    var displayTitle: String {
        let trimmed = driveName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? groupDisplayName : trimmed
    }

    /// Stable, isolated `DriveReplica` owner key so team drive offline copies never collide
    /// with personal My Drive replicas keyed by account DID.
    static func replicaKey(for spaceURI: String) -> String {
        "team|\(spaceURI)"
    }
}

/// Key wrapping mode for a Team Shared Drive Space.
enum TeamDriveKeyWrappingStatus: Equatable, Sendable {
    /// Legacy Team Drive initialized with only a static recovery code (`vault/self`) and no `folderKey/*` records.
    case legacyRecoveryCode
    /// Versioned per-member hybrid key wrapping (`blue.catbird.drive.folderKey/<epoch>`).
    case wrapped(epoch: Int, ownerDID: String, wrappedRecipientDIDs: [String])
}

/// One active member eligible to receive a wrapped Team Drive key epoch.
struct TeamDriveKeyWrappingRecipient: Sendable {
    let did: String
    let handle: String?
    let role: DriveSharedRole
    let publicKey: DriveSharingPublicKey
}

/// Result of enabling or rotating per-member hybrid key wrapping on a Team Shared Drive.
struct TeamDriveKeyRotationResult: Equatable, Sendable {
    let epoch: Int
    let wrappedMemberDIDs: [String]
    let skippedUnenrolledDIDs: [String]
    let record: DriveFolderKeyRecord
}

/// Resolves a versioned `DriveV3KeyRing` from `blue.catbird.drive.folderKey/<n>` records
/// using the signed-in member's `DriveSharingIdentity` (X25519 + ML-KEM-768 + Ed25519).
struct TeamDriveKeyWrappingProvider: DriveV3MemberKeyProvider {
    let recipientDID: String
    let identityProvider: @Sendable () async throws -> DriveSharingIdentity?
    let publicKeyFetcher: @Sendable (String) async throws -> DriveSharingPublicKey?

    func resolveKeyRing(space: String, host: any DriveV3Host) async throws -> DriveV3KeyRing? {
        let listed = try await host.list(.folderKey, values: true)
        var records: [Int: DriveFolderKeyRecord] = [:]
        for entry in listed {
            guard let raw = entry.record else { continue }
            let parsed = try DriveFolderKeyRecord.fromRecord(raw)
            records[parsed.keyVersion] = parsed
        }
        guard let latestVersion = records.keys.max(),
              let latestRecord = records[latestVersion] else {
            return nil
        }
        guard let identity = try await identityProvider() else {
            throw DriveError.vaultLocked
        }
        let ownerPublicKey: DriveSharingPublicKey
        if latestRecord.ownerDID == recipientDID {
            ownerPublicKey = identity.publicKey
        } else if let fetched = try await publicKeyFetcher(latestRecord.ownerDID) {
            ownerPublicKey = fetched
        } else {
            throw DriveError.vaultLocked
        }

        let unwrapped: (keysByVersion: [Int: Data], latestMemberList: DriveSharedMemberList, latestVersion: Int)
        do {
            unwrapped = try DriveFolderKeyRecord.unwrapKeyChain(
                records: records,
                for: recipientDID,
                identity: identity,
                ownerPublicKey: ownerPublicKey,
                spaceURI: space
            )
        } catch DriveError.wrongPolicy {
            throw DriveError.vaultLocked
        }

        var keysByVersion: [Int: DriveV3Keys] = [:]
        for (version, rawKey) in unwrapped.keysByVersion {
            keysByVersion[version] = try DriveV3Keys(drive: rawKey, space: space)
        }
        return try DriveV3KeyRing(activeVersion: unwrapped.latestVersion, keysByVersion: keysByVersion)
    }
}

/// `DriveCloudStorage` adapter wrapping `DriveV3Storage` + `DriveV3GroupHost` so `DriveWorkspace`,
/// `DriveReplica`, `DriveFileProviderEngine`, and `DriveBackgroundSyncRunner` can browse,
/// upload, download, unlock, and sync Labyrinth-encrypted Team Shared Drives.
///
/// Security invariants:
/// - Every read, write, and vault initialization calls `store.host.checkPolicy()` (fail-closed
///   against `org.atgrp.policy` with `publicRead == false` and active role grants).
/// - All file metadata, folder hierarchy, and file content blocks are end-to-end encrypted via
///   `DriveV3Store` / Labyrinth before leaving the Mac; keys and recovery codes stay local to
///   `KeychainDriveVaultKeyStore`.
actor TeamDriveStorage: DriveCloudStorage {
    nonisolated let spaceURI: String
    nonisolated let groupDID: String
    nonisolated var v3Space: String? { spaceURI }

    let store: DriveV3Store
    let v3Storage: DriveV3Storage

    init(
        spaceURI: String,
        groupDID: String,
        store: DriveV3Store,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        journal: DriveV3Journal? = nil,
        known: DriveV3StateFile? = nil,
        lockRegistry: SpaceVaultLockRegistry? = nil
    ) throws {
        let resolvedJournal = try journal ?? DriveV3Journal(file: Self.defaultJournalURL(for: spaceURI))
        self.spaceURI = spaceURI
        self.groupDID = groupDID
        self.store = store
        self.v3Storage = DriveV3Storage(
            store: store,
            vaultStore: vaultStore,
            journal: resolvedJournal,
            known: known,
            lockRegistry: lockRegistry
        )
    }

    /// Convenience factory over any `DriveV3Calls` transport (e.g., `DriveV3ClientCalls`).
    init(
        space: SpaceRef,
        groupDID: String,
        calls: any DriveV3Calls,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        marks: any DriveV3MarkStore = KeychainDriveV3MarkStore(),
        replica: DriveReplica? = nil,
        journal: DriveV3Journal? = nil,
        known: DriveV3StateFile? = nil,
        lockRegistry: SpaceVaultLockRegistry = .shared,
        memberKeyProvider: (any DriveV3MemberKeyProvider)? = nil,
        policyCacheTTL: Duration = DriveV3GroupHost.defaultPolicyCacheTTL
    ) throws {
        let host = try DriveV3GroupHost(
            calls: calls,
            groupDID: groupDID,
            space: space,
            policyCacheTTL: policyCacheTTL
        )
        let uri = space.uriString()
        let store = DriveV3Store(
            space: uri,
            host: host,
            vaultStore: vaultStore,
            marks: marks,
            lockRegistry: lockRegistry,
            memberKeyProvider: memberKeyProvider
        )
        let resolvedJournal: DriveV3Journal
        if let journal {
            resolvedJournal = journal
        } else if let replica {
            resolvedJournal = try DriveV3Journal(file: replica.journalFile)
        } else {
            resolvedJournal = try DriveV3Journal(file: Self.defaultJournalURL(for: uri))
        }
        let resolvedKnown = known ?? replica.map { DriveV3StateFile(url: $0.stateFile, space: uri) }
        self.spaceURI = uri
        self.groupDID = groupDID
        self.store = store
        self.v3Storage = DriveV3Storage(
            store: store,
            vaultStore: vaultStore,
            journal: resolvedJournal,
            known: resolvedKnown,
            lockRegistry: lockRegistry
        )
    }

    private static func defaultJournalURL(for spaceURI: String) -> URL {
        let digest = DriveFormat.digest(Data(spaceURI.utf8))
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("atprotodrive-team-journal-\(digest).json")
    }

    // MARK: - Policy & Vault Lifecycle

    func checkPolicy(forceRefresh: Bool = false) async throws {
        if let groupHost = store.host as? DriveV3GroupHost {
            try await groupHost.checkPolicy(forceRefresh: forceRefresh)
        } else {
            try await store.host.checkPolicy()
        }
    }

    func invalidatePolicyCache() async {
        if let groupHost = store.host as? DriveV3GroupHost {
            await groupHost.invalidatePolicyCache()
        }
    }

    func isEncrypted() async throws -> Bool {
        true
    }

    func storedRecoveryCode() async throws -> String? {
        try await v3Storage.storedRecoveryCode()
    }

    /// Initializes the Labyrinth vault and empty sequence-1 head for a newly created Team Shared Drive Space.
    /// Policy verification is enforced inside `DriveV3Store.create(recoveryCode:)`.
    func initializeVault(recoveryCode: String) async throws -> DriveCatalog {
        try await v3Storage.create(recoveryCode: recoveryCode)
    }

    func unlock(with recoveryCode: String) async throws {
        try await store.host.checkPolicy()
        try await v3Storage.unlock(with: recoveryCode)
    }

    func lockLocally() async throws {
        try await v3Storage.lockLocally()
    }

    nonisolated func invalidateUnlockedCache() {
        v3Storage.invalidateUnlockedCache()
    }

    /// Fetches the live `org.atgrp.policy` summary from the host if backed by `DriveV3GroupHost`.
    func fetchPolicySummary() async throws -> SpacePolicySummary? {
        guard let groupHost = store.host as? DriveV3GroupHost else { return nil }
        let found = try await groupHost.calls.getSpace(.init(space: groupHost.space))
        guard found.space == groupHost.space else { throw DriveError.wrongPolicy }
        return SpacePolicyHelper.summarizePolicy(found.policy)
    }

    // MARK: - Per-Member Hybrid Key Wrapping (`blue.catbird.drive.folderKey/<n>`)

    /// Inspects whether this Team Shared Drive uses legacy recovery-code-only encryption or
    /// versioned per-member hybrid key wrapping.
    func keyWrappingStatus() async throws -> TeamDriveKeyWrappingStatus {
        let listed = try await store.host.list(.folderKey, values: true)
        var latest: DriveFolderKeyRecord?
        for entry in listed {
            guard let raw = entry.record else { continue }
            let parsed = try DriveFolderKeyRecord.fromRecord(raw)
            if let current = latest {
                if parsed.keyVersion > current.keyVersion {
                    latest = parsed
                }
            } else {
                latest = parsed
            }
        }
        guard let latest else { return .legacyRecoveryCode }
        return .wrapped(
            epoch: latest.keyVersion,
            ownerDID: latest.ownerDID,
            wrappedRecipientDIDs: latest.wrappedKeys.map(\.recipientDID)
        )
    }

    /// Non-destructively upgrades a legacy static-recovery-code Team Shared Drive to epoch-1
    /// per-member hybrid key wrapping (`blue.catbird.drive.folderKey/1`).
    func enableKeyWrapping(
        ownerDID: String,
        ownerHandle: String? = nil,
        ownerIdentity: DriveSharingIdentity,
        recipients: [TeamDriveKeyWrappingRecipient],
        skippedUnenrolledDIDs: [String] = [],
        now: Date = Date()
    ) async throws -> TeamDriveKeyRotationResult {
        try await store.host.checkPolicy()
        let currentStatus = try await keyWrappingStatus()
        guard case .legacyRecoveryCode = currentStatus else {
            throw DriveError.conflict
        }
        let currentRing = try await store.keyRing()
        let epochOneKey = currentRing.activeKeys.rawDriveKeyData()
        let (memberList, recipientKeys) = try buildMemberListAndKeys(
            ownerDID: ownerDID,
            ownerHandle: ownerHandle,
            ownerIdentity: ownerIdentity,
            recipients: recipients,
            now: now
        )
        let record = try DriveFolderKeyRecord.create(
            spaceURI: spaceURI,
            keyVersion: 1,
            folderKey: epochOneKey,
            previousKey: nil,
            memberList: memberList,
            recipientKeys: recipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealed = try record.toRecord()
        try await store.host.apply([.create(.folderKey, key: sealed.key, sealed.record)])
        let upgradedRing = try DriveV3KeyRing(activeVersion: 1, keysByVersion: [1: currentRing.activeKeys])
        await store.adoptKeyRing(upgradedRing)
        return TeamDriveKeyRotationResult(
            epoch: 1,
            wrappedMemberDIDs: record.wrappedKeys.map(\.recipientDID),
            skippedUnenrolledDIDs: skippedUnenrolledDIDs,
            record: record
        )
    }

    /// Rotates the Team Shared Drive to key epoch `n + 1`, wrapping the fresh key exclusively for
    /// `activeRecipients`, chaining `sealedPreviousKey` to epoch `n` for historical read continuity,
    /// and advancing the drive head under epoch `n + 1` so removed members cannot decrypt new writes.
    func rotateDriveKey(
        ownerDID: String,
        ownerHandle: String? = nil,
        ownerIdentity: DriveSharingIdentity,
        activeRecipients: [TeamDriveKeyWrappingRecipient],
        skippedUnenrolledDIDs: [String] = [],
        now: Date = Date()
    ) async throws -> TeamDriveKeyRotationResult {
        try await store.host.checkPolicy()
        let currentRing = try await store.keyRing()
        let status = try await keyWrappingStatus()
        let currentEpoch: Int
        switch status {
        case .legacyRecoveryCode:
            currentEpoch = currentRing.activeVersion
        case .wrapped(let epoch, _, _):
            currentEpoch = max(epoch, currentRing.activeVersion)
        }
        let nextEpoch = currentEpoch + 1
        let previousKeyData = currentRing.activeKeys.rawDriveKeyData()
        let nextFolderKey = try DriveFolderKeyRecord.generateFolderKey()
        let (memberList, recipientKeys) = try buildMemberListAndKeys(
            ownerDID: ownerDID,
            ownerHandle: ownerHandle,
            ownerIdentity: ownerIdentity,
            recipients: activeRecipients,
            now: now
        )
        let record = try DriveFolderKeyRecord.create(
            spaceURI: spaceURI,
            keyVersion: nextEpoch,
            folderKey: nextFolderKey,
            previousKey: previousKeyData,
            memberList: memberList,
            recipientKeys: recipientKeys,
            ownerDID: ownerDID,
            ownerIdentity: ownerIdentity
        )
        let sealed = try record.toRecord()
        try await store.host.apply([.create(.folderKey, key: sealed.key, sealed.record)])

        var updatedKeysByVersion = currentRing.keysByVersion
        updatedKeysByVersion[currentEpoch] = currentRing.activeKeys
        updatedKeysByVersion[nextEpoch] = try DriveV3Keys(drive: nextFolderKey, space: spaceURI)
        let nextRing = try DriveV3KeyRing(activeVersion: nextEpoch, keysByVersion: updatedKeysByVersion)
        await store.adoptKeyRing(nextRing)
        _ = try await store.sealHeadUnderActiveKey()

        return TeamDriveKeyRotationResult(
            epoch: nextEpoch,
            wrappedMemberDIDs: record.wrappedKeys.map(\.recipientDID),
            skippedUnenrolledDIDs: skippedUnenrolledDIDs,
            record: record
        )
    }

    private func buildMemberListAndKeys(
        ownerDID: String,
        ownerHandle: String?,
        ownerIdentity: DriveSharingIdentity,
        recipients: [TeamDriveKeyWrappingRecipient],
        now: Date
    ) throws -> (DriveSharedMemberList, [String: DriveSharingPublicKey]) {
        let normalizedOwner = ownerDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedOwner.isEmpty else { throw DriveError.invalidData }
        var members: [DriveSharedMember] = [
            DriveSharedMember(did: normalizedOwner, handle: ownerHandle, role: .admin, addedAt: now),
        ]
        var recipientKeys: [String: DriveSharingPublicKey] = [normalizedOwner: ownerIdentity.publicKey]
        var seen: Set<String> = [normalizedOwner]

        for recipient in recipients {
            let normalizedDID = recipient.did.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedDID.isEmpty, seen.insert(normalizedDID).inserted else { continue }
            members.append(DriveSharedMember(
                did: normalizedDID,
                handle: recipient.handle,
                role: recipient.role,
                addedAt: now
            ))
            recipientKeys[normalizedDID] = recipient.publicKey
        }
        let memberList = try DriveSharedMemberList(members: members, formerEditors: [])
        return (memberList, recipientKeys)
    }

    // MARK: - DriveCloudStorage / DriveStorage

    func load() async throws -> DriveCatalog {
        try Task.checkCancellation()
        try await store.host.checkPolicy()
        return try await v3Storage.load()
    }

    func latestRevision() async throws -> Int {
        try Task.checkCancellation()
        try await store.host.checkPolicy()
        return try await v3Storage.latestRevision()
    }

    func blocks(of version: DriveVersion) async throws -> [String] {
        try await v3Storage.blocks(of: version)
    }

    func get(_ block: DriveBlock) async throws -> Data {
        try await v3Storage.get(block)
    }

    func commit(
        _ catalog: DriveCatalog,
        replacing before: DriveCatalog,
        from source: any DriveReadable,
        progress: @escaping DriveProgress
    ) async throws -> DriveCatalog {
        try Task.checkCancellation()
        return try await v3Storage.commit(catalog, replacing: before, from: source, progress: progress)
    }
}
