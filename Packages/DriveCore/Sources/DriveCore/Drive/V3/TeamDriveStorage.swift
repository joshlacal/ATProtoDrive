import Foundation
import Petrel

/// Metadata describing a Team Shared Drive Space governed by an Atmosphere Group (`org.atgrp.policy`).
public struct TeamDriveMetadata: Codable, Hashable, Identifiable, Sendable {
    public let spaceURI: String
    public let groupDID: String
    public let groupHandle: String?
    public let groupDisplayName: String
    public let driveName: String
    public let roleGrants: [SpaceGroupRoleGrant]
    public let publicRead: Bool
    public let unlisted: Bool
    public let canWrite: Bool

    public init(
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

    public init(from decoder: Decoder) throws {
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

    public var id: String { spaceURI }

    public var displayTitle: String {
        let trimmed = driveName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? groupDisplayName : trimmed
    }

    /// Stable, isolated `DriveReplica` owner key so team drive offline copies never collide
    /// with personal My Drive replicas keyed by account DID.
    public static func replicaKey(for spaceURI: String) -> String {
        "team|\(spaceURI)"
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
public actor TeamDriveStorage: DriveCloudStorage {
    nonisolated public let spaceURI: String
    nonisolated public let groupDID: String
    nonisolated public var v3Space: String? { spaceURI }

    public let store: DriveV3Store
    public let v3Storage: DriveV3Storage

    public init(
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
    public init(
        space: SpaceRef,
        groupDID: String,
        calls: any DriveV3Calls,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        marks: any DriveV3MarkStore = KeychainDriveV3MarkStore(),
        replica: DriveReplica? = nil,
        journal: DriveV3Journal? = nil,
        known: DriveV3StateFile? = nil,
        lockRegistry: SpaceVaultLockRegistry = .shared,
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
            policyCacheTTL: policyCacheTTL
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

    public func checkPolicy(forceRefresh: Bool = false) async throws {
        if forceRefresh {
            await store.invalidatePolicyCache()
        }
        if let groupHost = store.host as? DriveV3GroupHost {
            try await groupHost.checkPolicy(forceRefresh: forceRefresh)
        } else {
            try await store.verifyPolicy(forceRefresh: forceRefresh)
        }
    }

    public func invalidatePolicyCache() async {
        await store.invalidatePolicyCache()
        if let groupHost = store.host as? DriveV3GroupHost {
            await groupHost.invalidatePolicyCache()
        }
    }

    public func isEncrypted() async throws -> Bool {
        true
    }

    public func storedRecoveryCode() async throws -> String? {
        try await v3Storage.storedRecoveryCode()
    }

    /// Initializes the Labyrinth vault and empty sequence-1 head for a newly created Team Shared Drive Space.
    /// Policy verification is enforced inside `DriveV3Store.create(recoveryCode:)`.
    public func initializeVault(recoveryCode: String) async throws -> DriveCatalog {
        try await v3Storage.create(recoveryCode: recoveryCode)
    }

    public func unlock(with recoveryCode: String) async throws {
        try await store.verifyPolicy()
        try await v3Storage.unlock(with: recoveryCode)
    }

    public func lockLocally() async throws {
        try await v3Storage.lockLocally()
    }

    nonisolated public func invalidateUnlockedCache() {
        v3Storage.invalidateUnlockedCache()
    }

    /// Fetches the live `org.atgrp.policy` summary from the host if backed by `DriveV3GroupHost`.
    public func fetchPolicySummary() async throws -> SpacePolicySummary? {
        guard let groupHost = store.host as? DriveV3GroupHost else { return nil }
        let found = try await groupHost.calls.getSpace(.init(space: groupHost.space))
        guard found.space == groupHost.space else { throw DriveError.wrongPolicy }
        return SpacePolicyHelper.summarizePolicy(found.policy)
    }

    // MARK: - DriveCloudStorage / DriveStorage

    public func load() async throws -> DriveCatalog {
        try Task.checkCancellation()
        try await store.verifyPolicy()
        return try await v3Storage.load()
    }

    public func latestRevision() async throws -> Int {
        try Task.checkCancellation()
        try await store.verifyPolicy()
        return try await v3Storage.latestRevision()
    }

    public func blocks(of version: DriveVersion) async throws -> [String] {
        try await v3Storage.blocks(of: version)
    }

    public func get(_ block: DriveBlock) async throws -> Data {
        try await v3Storage.get(block)
    }

    public func commit(
        _ catalog: DriveCatalog,
        replacing before: DriveCatalog,
        from source: any DriveReadable,
        progress: @escaping DriveProgress
    ) async throws -> DriveCatalog {
        try Task.checkCancellation()
        return try await v3Storage.commit(catalog, replacing: before, from: source, progress: progress)
    }
}
