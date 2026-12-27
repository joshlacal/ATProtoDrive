import CryptoKit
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

/// Shared encryption management interface satisfied by both personal `SpaceDriveStorage`
/// and group-backed `TeamDriveStorage`.
protocol DriveEncryptedSpaceStorage: DriveStorage {
    var spaceURI: String { get }
    var isAlwaysEncrypted: Bool { get }
    func isEncrypted() async throws -> Bool
    func storedRecoveryCode() async -> String?
    func unlock(with recoveryCode: String) async throws
    func lockLocally() async throws
}

/// `DriveStorage` adapter wrapping `DriveV3Store` + `DriveV3GroupHost` so `DriveWorkspace`,
/// `DriveReplica`, `DriveFileProviderEngine`, and `DriveBackgroundSyncRunner` can browse,
/// upload, download, unlock, and sync Labyrinth-encrypted Team Shared Drives.
///
/// Security invariants:
/// - Every read, write, and vault initialization calls `store.host.checkPolicy()` (fail-closed
///   against `org.atgrp.policy` with `publicRead == false` and active role grants).
/// - All file metadata, folder hierarchy, and file content blocks are end-to-end encrypted via
///   `DriveV3Store` / Labyrinth before leaving the Mac; keys and recovery codes stay local to
///   `KeychainDriveVaultKeyStore`.
actor TeamDriveStorage: DriveEncryptedSpaceStorage {
    let spaceURI: String
    let groupDID: String
    let store: DriveV3Store
    private let journal: DriveV3Journal

    private var cachedState: DriveV3State?
    private var cachedContents: [UUID: [DriveV3Content]] = [:]
    private var blockToLocation: [String: (versionID: UUID, blockIndex: Int, size: Int64)] = [:]
    private var stagedBlocks: [String: Data] = [:]

    nonisolated var isAlwaysEncrypted: Bool { true }

    init(
        spaceURI: String,
        groupDID: String,
        store: DriveV3Store,
        journal: DriveV3Journal = DriveV3Journal()
    ) {
        self.spaceURI = spaceURI
        self.groupDID = groupDID
        self.store = store
        self.journal = journal
    }

    /// Convenience factory over any `DriveV3Calls` transport (e.g., `DriveV3ClientCalls` or `DriveV3AccountCalls`).
    init(
        space: SpaceRef,
        groupDID: String,
        calls: any DriveV3Calls,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        marks: any DriveV3MarkStore = KeychainDriveV3MarkStore(),
        journal: DriveV3Journal = DriveV3Journal()
    ) throws {
        let host = try DriveV3GroupHost(calls: calls, groupDID: groupDID, space: space)
        let uri = space.uriString()
        self.spaceURI = uri
        self.groupDID = groupDID
        self.store = DriveV3Store(space: uri, host: host, vaultStore: vaultStore, marks: marks)
        self.journal = journal
    }

    // MARK: - Policy & Vault Lifecycle

    func checkPolicy() async throws {
        try await store.host.checkPolicy()
    }

    func isEncrypted() async throws -> Bool {
        true
    }

    func storedRecoveryCode() async -> String? {
        await store.storedRecoveryCode()
    }

    /// Initializes the Labyrinth vault and empty sequence-1 head for a newly created Team Shared Drive Space.
    func initializeVault(recoveryCode: String) async throws -> DriveCatalog {
        let state = try await store.create(recoveryCode: recoveryCode)
        cachedState = state
        return try await catalog(from: state)
    }

    func unlock(with recoveryCode: String) async throws {
        try await store.host.checkPolicy()
        try await store.unlock(recoveryCode: recoveryCode)
    }

    func lockLocally() async throws {
        try await store.lock()
        cachedState = nil
        cachedContents.removeAll()
        blockToLocation.removeAll()
        stagedBlocks.removeAll()
    }

    /// Fetches the live `org.atgrp.policy` summary from the host if backed by `DriveV3GroupHost`.
    func fetchPolicySummary() async throws -> SpacePolicySummary? {
        guard let groupHost = store.host as? DriveV3GroupHost else { return nil }
        let found = try await groupHost.calls.getSpace(.init(space: groupHost.space))
        guard found.space == groupHost.space else { throw DriveError.wrongPolicy }
        return SpacePolicyHelper.summarizePolicy(found.policy)
    }

    // MARK: - DriveStorage

    func load() async throws -> DriveCatalog {
        try Task.checkCancellation()
        try await store.host.checkPolicy()
        let state = try await store.sync(from: cachedState)
        cachedState = state
        return try await catalog(from: state)
    }

    func put(_ data: Data, key: String) async throws {
        try Task.checkCancellation()
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        try await store.host.checkPolicy()
        _ = try await store.keys()
        stagedBlocks[key] = data
    }

    func get(_ key: String) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        if let staged = stagedBlocks[key] {
            return staged
        }
        if blockToLocation[key] == nil {
            _ = try await load()
        }
        guard let loc = blockToLocation[key], let contents = cachedContents[loc.versionID] else {
            throw DriveError.invalidBlock
        }
        let bytes = try await store.block(loc.blockIndex, of: contents, size: loc.size)
        guard DriveFormat.digest(bytes) == key else { throw DriveError.invalidBlock }
        return bytes
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        try Task.checkCancellation()
        try catalog.validate()
        try await store.host.checkPolicy()

        if cachedState == nil || cachedState?.sequence != revision {
            cachedState = try await store.sync(from: cachedState)
        }
        guard let state = cachedState, state.sequence == revision, catalog.revision == revision + 1 else {
            throw DriveError.conflict
        }

        var existingItems: [UUID: DriveV3Item] = [:]
        var hasUnknown = false
        for (id, entry) in state.entries {
            switch entry {
            case .item(let item): existingItems[id] = item
            case .unknown: hasUnknown = true
            }
        }

        let removedIDs = Set(existingItems.keys).subtracting(catalog.items.keys)
        var putItems: [DriveV3Item] = []
        var newContents: [DriveV3Sealed] = []
        var referencedContentKeys: Set<String> = []
        var preparedVersionIDs: [UUID] = []

        for item in catalog.items.values.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            let previous = existingItems[item.id]
            let earlierContents: [DriveV3Content] = previous?.versions.flatMap { cachedContents[$0.id] ?? [] } ?? []
            var v3Versions: [DriveV3Version] = []

            for version in item.versions {
                if let existingVersion = previous?.versions.first(where: { $0.id == version.id }),
                   existingVersion.size == version.size {
                    v3Versions.append(existingVersion)
                    for ref in existingVersion.content where ref.repo == nil {
                        referencedContentKeys.insert(ref.key)
                    }
                } else {
                    let blockData = try await resolveBlocks(for: version)
                    let prepared = try await store.prepare(
                        version: version.id,
                        date: version.date,
                        size: version.size,
                        reusing: earlierContents,
                        journal: journal,
                        progress: { _, _ in },
                        block: { index in
                            guard index >= 0, index < blockData.count else { throw DriveError.invalidBlock }
                            return blockData[index]
                        }
                    )
                    v3Versions.append(prepared.version)
                    newContents.append(contentsOf: prepared.contents)
                    preparedVersionIDs.append(version.id)
                    for ref in prepared.version.content where ref.repo == nil {
                        referencedContentKeys.insert(ref.key)
                    }
                }
            }

            let v3Item = DriveV3Item(
                id: item.id,
                parent: item.parent,
                name: item.name,
                kind: item.kind,
                created: item.created,
                modified: item.modified,
                starred: item.starred,
                trashedAt: item.trashedAt,
                versions: v3Versions
            )
            if previous != v3Item {
                putItems.append(v3Item)
            }
        }

        let oldContentKeys = Set(state.contentDigests.keys)
        let dropContents = hasUnknown ? Set<String>() : oldContentKeys.subtracting(referencedContentKeys)

        if putItems.isEmpty && removedIDs.isEmpty && dropContents.isEmpty {
            return
        }

        let edits = DriveV3Edits(
            put: putItems,
            remove: removedIDs,
            contents: newContents,
            dropContents: dropContents
        )
        let nextState = try await store.commit(edits, on: state)
        cachedState = nextState
        for versionID in preparedVersionIDs {
            try? await journal.finish(versionID)
        }
        stagedBlocks.removeAll()
        _ = try await self.catalog(from: nextState)
    }

    // MARK: - Helpers

    private func resolveBlocks(for version: DriveVersion) async throws -> [Data] {
        var result: [Data] = []
        result.reserveCapacity(version.blocks.count)
        for (index, key) in version.blocks.enumerated() {
            let expectedSize = version.sizeOfBlock(at: index)
            let data: Data
            if let staged = stagedBlocks[key] {
                data = staged
            } else {
                data = try await get(key)
            }
            guard data.count == expectedSize, DriveFormat.digest(data) == key else {
                throw DriveError.invalidBlock
            }
            result.append(data)
        }
        return result
    }

    private func catalog(from state: DriveV3State) async throws -> DriveCatalog {
        var catalog = DriveCatalog()
        var activeVersionIDs: Set<UUID> = []

        for entry in state.entries.values {
            guard case .item(let v3Item) = entry else { continue }
            var driveVersions: [DriveVersion] = []
            driveVersions.reserveCapacity(v3Item.versions.count)

            for v3Version in v3Item.versions {
                activeVersionIDs.insert(v3Version.id)
                let blocks: [String]
                if v3Version.size == 0 {
                    blocks = []
                } else {
                    let contents: [DriveV3Content]
                    if let cached = cachedContents[v3Version.id] {
                        contents = cached
                    } else {
                        let loaded = try await store.content(of: v3Version)
                        cachedContents[v3Version.id] = loaded
                        contents = loaded
                    }
                    blocks = Self.hexDigests(from: contents)
                    for (index, digest) in blocks.enumerated() {
                        blockToLocation[digest] = (v3Version.id, index, v3Version.size)
                    }
                }
                driveVersions.append(DriveVersion(
                    id: v3Version.id,
                    date: v3Version.date,
                    size: v3Version.size,
                    blocks: blocks
                ))
            }

            var item = DriveItem(
                id: v3Item.id,
                parent: v3Item.parent,
                name: v3Item.name,
                kind: v3Item.kind,
                date: v3Item.created,
                versions: driveVersions
            )
            item.modified = v3Item.modified
            item.starred = v3Item.starred
            item.trashedAt = v3Item.trashedAt
            try catalog.insert(item)
        }

        // Prune cached contents for versions no longer in the state
        cachedContents = cachedContents.filter { activeVersionIDs.contains($0.key) }
        try catalog.validate()
        return catalog.atRevision(state.sequence)
    }

    private static func hexDigests(from contents: [DriveV3Content]) -> [String] {
        var digests: [String] = []
        for content in contents {
            let hashes = content.hashes
            let count = hashes.count / 32
            for index in 0..<count {
                let slice = hashes.subdata(in: (index * 32)..<((index + 1) * 32))
                digests.append(slice.map { String(format: "%02x", $0) }.joined())
            }
        }
        return digests
    }
}
