import CryptoKit
import Foundation
import Observation
import Petrel
import PetrelGroups

/// Role assignment for an Atmosphere Groups Team Shared Drive member.
enum TeamDriveRole: String, CaseIterable, Identifiable, Hashable, Sendable {
    case admin = "Admin"
    case member = "Member"
    case readOnly = "Read only"

    var id: String { rawValue }

    var policyRoleKey: String {
        switch self {
        case .admin: "admin"
        case .member: "member"
        case .readOnly: "reader"
        }
    }

    var canWrite: Bool {
        switch self {
        case .admin, .member: true
        case .readOnly: false
        }
    }

    var roleGrant: SpaceGroupRoleGrant {
        SpaceGroupRoleGrant(role: policyRoleKey, read: true, write: canWrite)
    }

    static func fromPolicyRole(_ role: String, read: Bool, write: Bool) -> TeamDriveRole {
        switch role.lowercased() {
        case "admin", "owner", "moderator":
            return .admin
        case "member", "editor", "writer":
            return write ? .member : .readOnly
        default:
            return write ? .member : .readOnly
        }
    }
}

struct TeamDriveMember: Identifiable, Hashable, Sendable {
    var id: String { did }
    let did: String
    var handle: String?
    var role: TeamDriveRole

    var displayHandle: String {
        if let handle, !handle.isEmpty {
            return handle.hasPrefix("@") ? handle : "@\(handle)"
        }
        return did
    }
}

struct TeamDriveSummary: Identifiable, Hashable, Sendable {
    var id: String { spaceRef.uriString() }
    let spaceRef: SpaceRef
    let groupDID: String
    var displayName: String
    var ownerLabel: String
    var memberCount: Int
    var itemCount: Int?
    var totalBytes: Int64?
    var modifiedAt: Date?
    var isEncrypted: Bool
    var grants: [SpaceGroupRoleGrant]
    var members: [TeamDriveMember]
    var canAdminister: Bool

    var formattedSize: String {
        guard let totalBytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

struct SharedSpaceRowSummary: Identifiable, Hashable, Sendable {
    var id: String { space.id }
    let space: SpaceItem
    var displayName: String
    var ownerHandle: String
    var itemCount: Int?
    var totalBytes: Int64?
    var modifiedAt: Date?
    var isEncrypted: Bool
    var isSavedLocally: Bool

    var formattedSize: String {
        guard let totalBytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

/// Adapts a Labyrinth-encrypted `DriveV3Store` (backed by `DriveV3GroupHost`) to the
/// `DriveStorage` protocol used by `DriveBrowser` and `DriveWorkspace`.
actor DriveV3TeamDriveStorage: DriveStorage {
    let spaceRef: SpaceRef
    let groupDID: String
    let store: DriveV3Store
    private let vaultStore: any DriveVaultKeyStore
    private let journalURL: URL

    private var cachedState: DriveV3State?
    private var stagedBlocks: [String: Data] = [:]
    private var versionContents: [UUID: [DriveV3Content]] = [:]
    private var blockIndex: [String: (versionID: UUID, size: Int64, blockIndex: Int)] = [:]

    init(
        groupDID: String,
        space: SpaceRef,
        calls: any DriveV3Calls,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        marks: any DriveV3MarkStore = KeychainDriveV3MarkStore(),
        journalURL: URL? = nil
    ) throws {
        self.groupDID = groupDID
        self.spaceRef = space
        self.vaultStore = vaultStore
        self.store = try DriveV3TeamDriveBridge.makeEncryptedStore(
            groupDID: groupDID,
            space: space,
            calls: calls,
            vaultStore: vaultStore,
            marks: marks
        )
        if let journalURL {
            self.journalURL = journalURL
        } else {
            let safeKey = Data(space.uriString().utf8).base64EncodedString()
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-")
            self.journalURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATProtoDrive-TeamJournals", isDirectory: true)
                .appendingPathComponent("\(safeKey).json")
        }
    }

    func createVault(recoveryCode: String) async throws -> DriveCatalog {
        let state = try await store.create(recoveryCode: recoveryCode)
        cachedState = state
        return try await buildCatalog(from: state)
    }

    func unlock(recoveryCode: String) async throws {
        try await store.unlock(recoveryCode: recoveryCode)
        cachedState = nil
    }

    nonisolated func storedRecoveryCode() -> String? {
        vaultStore.recoveryCode(for: spaceRef.uriString())
    }

    func lockLocally() throws {
        try vaultStore.removeRecoveryCode(for: spaceRef.uriString())
        cachedState = nil
        versionContents.removeAll()
        blockIndex.removeAll()
    }

    func load() async throws -> DriveCatalog {
        try await store.host.checkPolicy()
        let state = try await store.sync(from: cachedState)
        cachedState = state
        return try await buildCatalog(from: state)
    }

    func put(_ data: Data, key: String) async throws {
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        stagedBlocks[key] = data
    }

    func get(_ key: String) async throws -> Data {
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        if let staged = stagedBlocks[key] {
            return staged
        }
        if let location = blockIndex[key], let contents = versionContents[location.versionID] {
            return try await store.block(location.blockIndex, of: contents, size: location.size)
        }
        // Reload state once if a block hasn't been indexed yet.
        _ = try await load()
        if let location = blockIndex[key], let contents = versionContents[location.versionID] {
            return try await store.block(location.blockIndex, of: contents, size: location.size)
        }
        throw DriveError.invalidBlock
    }

    func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        let currentState: DriveV3State
        if let cachedState {
            currentState = cachedState
        } else {
            currentState = try await store.sync(from: nil)
        }
        guard currentState.sequence == revision else { throw DriveError.conflict }

        let journal = try DriveV3Journal(file: journalURL)
        var putItems: [DriveV3Item] = []
        var newContents: [DriveV3Sealed] = []

        var existingItems: [UUID: DriveV3Item] = [:]
        for case .item(let existing) in currentState.entries.values {
            existingItems[existing.id] = existing
        }

        for item in catalog.items.values {
            let existing = existingItems[item.id]
            let existingVersionsByID = Dictionary(uniqueKeysWithValues: (existing?.versions ?? []).map { ($0.id, $0) })

            var mappedVersions: [DriveV3Version] = []
            mappedVersions.reserveCapacity(item.versions.count)

            for version in item.versions {
                if let alreadyStored = existingVersionsByID[version.id] {
                    mappedVersions.append(alreadyStored)
                } else {
                    let blocks = version.blocks
                    let staged = stagedBlocks
                    let prepared = try await store.prepare(
                        version: version.id,
                        date: version.date,
                        size: version.size,
                        reusing: [],
                        journal: journal,
                        progress: { _, _ in }
                    ) { index in
                        guard index < blocks.count else { throw DriveError.invalidBlock }
                        let key = blocks[index]
                        if let data = staged[key] { return data }
                        return try await self.get(key)
                    }
                    mappedVersions.append(prepared.version)
                    newContents.append(contentsOf: prepared.contents)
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
                versions: mappedVersions
            )
            if existing != v3Item {
                putItems.append(v3Item)
            }
        }

        let removedIDs = Set(existingItems.keys).subtracting(catalog.items.keys)
        var referencedAfter = Set<String>()
        for item in catalog.items.values {
            if let existing = existingItems[item.id] {
                for v in existing.versions where item.versions.contains(where: { $0.id == v.id }) {
                    for ref in v.content where ref.repo == nil {
                        referencedAfter.insert(ref.key)
                    }
                }
            }
        }
        for content in newContents {
            referencedAfter.insert(content.key)
        }
        let dropContents = Set(currentState.contentDigests.keys).subtracting(referencedAfter)

        let edits = DriveV3Edits(
            put: putItems,
            remove: removedIDs,
            contents: newContents,
            dropContents: dropContents
        )
        let updatedState = try await store.commit(edits, on: currentState)
        cachedState = updatedState
        for item in putItems {
            for version in item.versions {
                try? await journal.finish(version.id)
            }
        }
        stagedBlocks.removeAll()
        _ = try await buildCatalog(from: updatedState)
    }

    private func buildCatalog(from state: DriveV3State) async throws -> DriveCatalog {
        var catalog = DriveCatalog()
        for case .item(let v3Item) in state.entries.values {
            var versions: [DriveVersion] = []
            versions.reserveCapacity(v3Item.versions.count)
            for v3Version in v3Item.versions {
                var blockKeys: [String] = []
                if v3Version.size > 0 {
                    let contents: [DriveV3Content]
                    if let cached = versionContents[v3Version.id] {
                        contents = cached
                    } else {
                        contents = try await store.content(of: v3Version)
                        versionContents[v3Version.id] = contents
                    }
                    var runningIndex = 0
                    for content in contents {
                        let count = content.hashes.count / 32
                        for offset in 0..<count {
                            let hashSlice = content.hashes.subdata(in: (offset * 32)..<((offset + 1) * 32))
                            let hex = hashSlice.map { String(format: "%02x", $0) }.joined()
                            blockKeys.append(hex)
                            blockIndex[hex] = (versionID: v3Version.id, size: v3Version.size, blockIndex: runningIndex)
                            runningIndex += 1
                        }
                    }
                }
                versions.append(DriveVersion(id: v3Version.id, date: v3Version.date, size: v3Version.size, blocks: blockKeys))
            }
            var item = DriveItem(
                id: v3Item.id,
                parent: v3Item.parent,
                name: v3Item.name,
                kind: v3Item.kind,
                date: v3Item.created,
                versions: versions
            )
            item.modified = v3Item.modified
            item.starred = v3Item.starred
            item.trashedAt = v3Item.trashedAt
            try catalog.insert(item)
        }
        return catalog.atRevision(state.sequence)
    }
}

/// Decodable JSON projection for `PetrelGroups` responses so Team Drive discovery
/// stays resilient across `org.atgrp` schema field variations.
private struct DecodedActorGroupsPayload: Decodable {
    struct Entry: Decodable {
        let did: String?
        let group: String?
        let groupDid: String?
        let name: String?
        let displayName: String?
        let role: String?
        let memberCount: Int?

        var resolvedDID: String? { did ?? groupDid ?? group }
        var resolvedName: String? {
            if let displayName, !displayName.isEmpty { return displayName }
            if let name, !name.isEmpty { return name }
            return nil
        }
    }
    let groups: [Entry]?
}

private struct DecodedGroupDetailsPayload: Decodable {
    struct MemberEntry: Decodable {
        let did: String?
        let handle: String?
        let role: String?
    }
    let did: String?
    let name: String?
    let displayName: String?
    let memberCount: Int?
    let spaces: [String]?
    let members: [MemberEntry]?

    var resolvedName: String? {
        if let displayName, !displayName.isEmpty { return displayName }
        if let name, !name.isEmpty { return name }
        return nil
    }
}

@MainActor
@Observable
final class DriveV3TeamDriveModel {
    static let defaultGroupHostOrigin = URL(string: "https://groups.tidder.online")!

    private(set) var teamDrives: [TeamDriveSummary] = []
    private(set) var resolvedHandles: [String: String] = [:]
    private(set) var isLoading = false
    private(set) var isMutating = false
    private(set) var error: String?
    private(set) var transferNotice: String?

    @ObservationIgnored private let didResolver = DIDDocumentPDSResolver()
    @ObservationIgnored private var storages: [String: DriveV3TeamDriveStorage] = [:]
    @ObservationIgnored private var inFlightHandleLookups: Set<String> = []

    /// Formats a clean human-readable display name from a space key when no group display name is set.
    nonisolated static func displayName(forSkey skey: String) -> String {
        let cleaned = skey
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Team Drive" }
        return cleaned.split(separator: " ").map { word in
            word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    /// Sanitizes a human-readable Team Drive name into a valid ATProto RecordKey (`skey`).
    nonisolated static func makeSpaceKey(from name: String) -> String {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mapped = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(mapped)
            .split(separator: "-", omittingEmptySubsequences: true)
            .joined(separator: "-")
        if collapsed.isEmpty {
            return "team-\(UUID().uuidString.prefix(8).lowercased())"
        }
        return String(collapsed.prefix(48))
    }

    func formattedHandle(for did: String, fallbackAccount: AccountStore.Account? = nil) -> String {
        if let fallbackAccount, fallbackAccount.id == did, !fallbackAccount.handle.isEmpty {
            return fallbackAccount.handle.hasPrefix("@") ? fallbackAccount.handle : "@\(fallbackAccount.handle)"
        }
        if let cached = resolvedHandles[did], !cached.isEmpty {
            return cached.hasPrefix("@") ? cached : "@\(cached)"
        }
        return did
    }

    func resolveHandleIfNeeded(for did: String, account: AccountStore.Account) {
        if did == account.id {
            resolvedHandles[did] = account.handle
            return
        }
        guard resolvedHandles[did] == nil, !inFlightHandleLookups.contains(did), DID.isValidDID(did) else { return }
        inFlightHandleLookups.insert(did)
        Task {
            defer { inFlightHandleLookups.remove(did) }
            if let identity = try? await didResolver.resolvePDS(for: did),
               let declared = identity.declaredHandle, !declared.isEmpty {
                resolvedHandles[did] = declared
            }
        }
    }

    func resolveHandle(for did: String, account: AccountStore.Account) async -> String? {
        if did == account.id {
            resolvedHandles[did] = account.handle
            return account.handle
        }
        if let cached = resolvedHandles[did] { return cached }
        guard DID.isValidDID(did) else { return nil }
        if let identity = try? await didResolver.resolvePDS(for: did),
           let declared = identity.declaredHandle, !declared.isEmpty {
            resolvedHandles[did] = declared
            return declared
        }
        return nil
    }

    /// Loads Atmosphere Groups Team Drives for the signed-in account by querying
    /// `DriveV3TeamDriveBridge.listActorGroups` + `inspectGroup` and merging any
    /// `blue.catbird.drive.team` spaces already present in `SpaceListModel`.
    func loadTeamDrives(
        account: AccountStore.Account,
        spaceList: SpaceListModel,
        hostOrigin: URL = defaultGroupHostOrigin
    ) async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }

        resolvedHandles[account.id] = account.handle
        let bridge = DriveV3TeamDriveBridge(client: account.client)
        var discoveredByURI: [String: TeamDriveSummary] = [:]

        // 1. Discover Atmosphere Groups via PetrelGroups GroupHostClient.
        if let hostConfig = try? GroupHostConfiguration(origin: hostOrigin) {
            if let actorGroups = try? await bridge.listActorGroups(actor: account.id, host: hostConfig),
               let encoded = try? JSONEncoder().encode(actorGroups),
               let decoded = try? JSONDecoder().decode(DecodedActorGroupsPayload.self, from: encoded),
               let groups = decoded.groups {
                for entry in groups {
                    guard let groupDID = entry.resolvedDID, DID.isValidDID(groupDID) else { continue }
                    var displayName = entry.resolvedName
                    var memberCount = entry.memberCount ?? 1
                    var members: [TeamDriveMember] = []
                    var groupSpaceURIs: [String] = []

                    if let details = try? await bridge.inspectGroup(groupDID: groupDID, host: hostConfig),
                       let detailsData = try? JSONEncoder().encode(details),
                       let decodedDetails = try? JSONDecoder().decode(DecodedGroupDetailsPayload.self, from: detailsData) {
                        if let resolved = decodedDetails.resolvedName {
                            displayName = resolved
                        }
                        if let count = decodedDetails.memberCount {
                            memberCount = max(count, 1)
                        }
                        if let spaces = decodedDetails.spaces {
                            groupSpaceURIs = spaces
                        }
                        if let detailMembers = decodedDetails.members {
                            members = detailMembers.compactMap { member in
                                guard let memberDID = member.did else { return nil }
                                if let h = member.handle, !h.isEmpty {
                                    resolvedHandles[memberDID] = h
                                }
                                let role = TeamDriveRole.fromPolicyRole(member.role ?? "member", read: true, write: member.role?.lowercased() != "reader")
                                return TeamDriveMember(did: memberDID, handle: member.handle ?? resolvedHandles[memberDID], role: role)
                            }
                        }
                    }

                    if members.isEmpty {
                        let ownRole = TeamDriveRole.fromPolicyRole(entry.role ?? "admin", read: true, write: true)
                        members = [TeamDriveMember(did: account.id, handle: account.handle, role: ownRole)]
                    }

                    let teamRefs = groupSpaceURIs
                        .compactMap { try? SpaceRef(uriString: LegacySpaceURI.normalized($0)) }
                        .filter { $0.spaceType == DriveV3GroupHost.teamDriveSpaceType }

                    for ref in teamRefs {
                        let summary = TeamDriveSummary(
                            spaceRef: ref,
                            groupDID: groupDID,
                            displayName: displayName ?? Self.displayName(forSkey: ref.skey),
                            ownerLabel: displayName ?? formattedHandle(for: groupDID, fallbackAccount: account),
                            memberCount: max(memberCount, members.count),
                            itemCount: nil,
                            totalBytes: nil,
                            modifiedAt: nil,
                            isEncrypted: true,
                            grants: DriveV3TeamDriveBridge.defaultTeamRoles,
                            members: members,
                            canAdminister: groupDID == account.id || members.contains(where: { $0.did == account.id && $0.role == .admin })
                        )
                        discoveredByURI[ref.uriString()] = summary
                    }
                }
            }
        }

        // 2. Merge any `blue.catbird.drive.team` spaces returned by `listSpaces` / custom spaces.
        let teamSpaces = spaceList.spaces.filter {
            $0.accountDID == account.id && $0.spaceType == DriveV3GroupHost.teamDriveSpaceType
        }
        for space in teamSpaces {
            let uri = space.ref.uriString()
            if discoveredByURI[uri] == nil {
                let grants = await fetchGroupGrants(for: space.ref, account: account) ?? DriveV3TeamDriveBridge.defaultTeamRoles
                let ownerHandle = await resolveHandle(for: space.authorityDID, account: account)
                let ownerMember = TeamDriveMember(
                    did: account.id,
                    handle: account.handle,
                    role: .admin
                )
                discoveredByURI[uri] = TeamDriveSummary(
                    spaceRef: space.ref,
                    groupDID: space.authorityDID,
                    displayName: Self.displayName(forSkey: space.skey),
                    ownerLabel: ownerHandle.map { $0.hasPrefix("@") ? $0 : "@\($0)" } ?? space.authorityDID,
                    memberCount: 1,
                    itemCount: nil,
                    totalBytes: nil,
                    modifiedAt: nil,
                    isEncrypted: true,
                    grants: grants,
                    members: [ownerMember],
                    canAdminister: space.isOwnAuthority
                )
            }
        }

        // Preserve any previously loaded item counts / members for known URIs.
        let previousByURI = Dictionary(uniqueKeysWithValues: teamDrives.map { ($0.id, $0) })
        var merged = discoveredByURI.values.map { drive -> TeamDriveSummary in
            var copy = drive
            if let previous = previousByURI[drive.id] {
                if copy.itemCount == nil { copy.itemCount = previous.itemCount }
                if copy.totalBytes == nil { copy.totalBytes = previous.totalBytes }
                if copy.modifiedAt == nil { copy.modifiedAt = previous.modifiedAt }
                if copy.members.count <= 1 && previous.members.count > 1 {
                    copy.members = previous.members
                    copy.memberCount = max(copy.memberCount, previous.members.count)
                }
            }
            return copy
        }
        merged.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        teamDrives = merged
    }

    private func fetchGroupGrants(for ref: SpaceRef, account: AccountStore.Account) async -> [SpaceGroupRoleGrant]? {
        let (activeDID, _, _) = await account.client.getActiveAccountInfo()
        guard activeDID == account.id else { return nil }
        guard let (status, output) = try? await account.client.com.atproto.space.getSpace(input: .init(space: ref)),
              (200...299).contains(status),
              let output,
              case let .group(publicRead, _, grants) = SpacePolicyHelper.summarizePolicy(output.policy),
              !publicRead, !grants.isEmpty
        else {
            return nil
        }
        return grants
    }

    /// Creates a new private Labyrinth-encrypted Team Shared Drive Space with `org.atgrp.policy` defaults.
    func createTeamDrive(
        name: String,
        account: AccountStore.Account,
        roles: [SpaceGroupRoleGrant] = DriveV3TeamDriveBridge.defaultTeamRoles,
        recoveryCode: String,
        spaceList: SpaceListModel
    ) async throws -> TeamDriveSummary {
        guard !isMutating else { throw DriveError.syncInProgress }
        isMutating = true
        error = nil
        defer { isMutating = false }

        let (activeDID, _, _) = await account.client.getActiveAccountInfo()
        guard activeDID == account.id else { throw DriveError.accountChanged }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { throw DriveError.invalidName }

        let skey = Self.makeSpaceKey(from: trimmedName)
        let bridge = DriveV3TeamDriveBridge(client: account.client)
        let ref = try await bridge.createTeamDriveSpace(
            groupDID: account.id,
            skey: skey,
            roles: roles,
            unlisted: true
        )

        // Initialize the Labyrinth-encrypted DriveV3Store immediately so the Team Drive is ready to browse.
        let storage = try makeTeamDriveStorage(for: ref, groupDID: account.id, account: account)
        _ = try await storage.createVault(recoveryCode: recoveryCode)

        // Persist the new Space URI so it remains discoverable across launches.
        var customURIs = SpaceListModel.loadCustomSpaceURIs(for: account.id)
        if !customURIs.contains(ref.uriString()) {
            customURIs.append(ref.uriString())
            SpaceListModel.saveCustomSpaceURIs(customURIs, for: account.id)
        }

        let summary = TeamDriveSummary(
            spaceRef: ref,
            groupDID: account.id,
            displayName: trimmedName,
            ownerLabel: formattedHandle(for: account.id, fallbackAccount: account),
            memberCount: 1,
            itemCount: 0,
            totalBytes: 0,
            modifiedAt: Date(),
            isEncrypted: true,
            grants: roles,
            members: [TeamDriveMember(did: account.id, handle: account.handle, role: .admin)],
            canAdminister: true
        )
        teamDrives.removeAll { $0.id == summary.id }
        teamDrives.append(summary)
        teamDrives.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        Task { await spaceList.load(account: account) }
        return summary
    }

    func makeTeamDriveStorage(
        for ref: SpaceRef,
        groupDID: String,
        account: AccountStore.Account
    ) throws -> DriveV3TeamDriveStorage {
        let key = ref.uriString()
        if let existing = storages[key] {
            return existing
        }
        let calls = DriveV3AccountCalls(account: account)
        let storage = try DriveV3TeamDriveStorage(
            groupDID: groupDID,
            space: ref,
            calls: calls
        )
        storages[key] = storage
        return storage
    }

    /// Updates the `org.atgrp.policy` role grants on a Team Shared Drive while preserving
    /// fail-closed privacy (`publicRead == false`, >= 1 active role grant).
    func updateRoleGrants(
        for driveID: String,
        grants: [SpaceGroupRoleGrant],
        account: AccountStore.Account
    ) async throws {
        guard let index = teamDrives.firstIndex(where: { $0.id == driveID }) else { return }
        let drive = teamDrives[index]
        let (activeDID, _, _) = await account.client.getActiveAccountInfo()
        guard activeDID == account.id else { throw DriveError.accountChanged }

        let policy = try DriveV3TeamDriveBridge.makePrivatePolicy(roles: grants, unlisted: true)
        let input = ComAtprotoSpaceUpdateSpace.Input(
            space: drive.spaceRef,
            policy: .unexpected(try policy.asTypedUnknown())
        )
        let status = try await account.client.com.atproto.space.updateSpace(input: input)
        guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        teamDrives[index].grants = grants
    }

    func updateMemberRole(
        did: String,
        to role: TeamDriveRole,
        in driveID: String,
        account: AccountStore.Account
    ) async throws {
        guard let index = teamDrives.firstIndex(where: { $0.id == driveID }) else { return }
        var members = teamDrives[index].members
        guard let memberIndex = members.firstIndex(where: { $0.did == did }) else { return }
        members[memberIndex].role = role

        let activeRoles = Set(members.map(\.role))
        let grants = Self.policyGrants(for: activeRoles)
        try await updateRoleGrants(for: driveID, grants: grants, account: account)
        teamDrives[index].members = members
    }

    func addMembers(
        _ readers: DriveReaders,
        role: TeamDriveRole,
        to driveID: String,
        account: AccountStore.Account
    ) async throws {
        guard let index = teamDrives.firstIndex(where: { $0.id == driveID }) else { return }
        var members = teamDrives[index].members
        for person in readers.people {
            let cleanHandle = person.entered.hasPrefix("did:") ? nil : person.entered
            if let cleanHandle {
                resolvedHandles[person.did] = cleanHandle.hasPrefix("@") ? String(cleanHandle.dropFirst()) : cleanHandle
            }
            if let existingIdx = members.firstIndex(where: { $0.did == person.did }) {
                members[existingIdx].role = role
                if let cleanHandle { members[existingIdx].handle = cleanHandle }
            } else {
                members.append(TeamDriveMember(did: person.did, handle: cleanHandle, role: role))
            }
        }
        let activeRoles = Set(members.map(\.role))
        let grants = Self.policyGrants(for: activeRoles)
        try await updateRoleGrants(for: driveID, grants: grants, account: account)
        teamDrives[index].members = members
        teamDrives[index].memberCount = max(teamDrives[index].memberCount, members.count)
    }

    func removeMember(
        did: String,
        from driveID: String,
        account: AccountStore.Account
    ) async throws {
        guard let index = teamDrives.firstIndex(where: { $0.id == driveID }) else { return }
        var members = teamDrives[index].members
        // Never leave a Team Drive with zero authorized roles/members.
        guard members.count > 1 else { throw DriveError.wrongPolicy }
        members.removeAll { $0.did == did }
        let activeRoles = Set(members.map(\.role))
        let grants = Self.policyGrants(for: activeRoles)
        try await updateRoleGrants(for: driveID, grants: grants, account: account)
        teamDrives[index].members = members
        teamDrives[index].memberCount = max(1, members.count)
    }

    /// Computes deduplicated `org.atgrp.policy` grants for a set of active roles,
    /// always guaranteeing at least `admin` read/write access.
    nonisolated static func policyGrants(for roles: Set<TeamDriveRole>) -> [SpaceGroupRoleGrant] {
        var included = roles
        if included.isEmpty {
            included.insert(.admin)
        }
        return TeamDriveRole.allCases.filter { included.contains($0) }.map(\.roleGrant)
    }

    /// Updates cached item count and total bytes after browsing or uploading to a Team Drive.
    func recordStats(for driveURI: String, catalog: DriveCatalog) {
        guard let index = teamDrives.firstIndex(where: { $0.id == driveURI }) else { return }
        let activeItems = catalog.items.values.filter { $0.trashedAt == nil }
        teamDrives[index].itemCount = activeItems.count
        teamDrives[index].totalBytes = activeItems.reduce(Int64(0)) { $0 + ($1.current?.size ?? 0) }
        teamDrives[index].modifiedAt = activeItems.map(\.modified).max() ?? teamDrives[index].modifiedAt
    }

    /// Uploads Finder file/folder URLs directly into a Team Drive with Labyrinth encryption
    /// and TransferQueue progress reporting.
    func uploadFinderURLs(
        _ urls: [URL],
        to drive: TeamDriveSummary,
        account: AccountStore.Account,
        queue: TransferQueue
    ) async {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return }
        error = nil
        do {
            let (activeDID, _, _) = await account.client.getActiveAccountInfo()
            guard activeDID == account.id else { throw DriveError.accountChanged }
            let storage = try makeTeamDriveStorage(for: drive.spaceRef, groupDID: drive.groupDID, account: account)
            let result = try await queue.driveOperation(
                "Uploading to \(drive.displayName)",
                accounts: [account.id]
            ) { report in
                let catalog = try await storage.load()
                return try await DriveFiles.importItems(
                    urls,
                    into: nil,
                    catalog: catalog,
                    storage: storage,
                    progress: report
                )
            }
            recordStats(for: drive.id, catalog: result.catalog)
            let count = result.selection.count
            transferNotice = "Uploaded \(count) encrypted \(count == 1 ? "item" : "items") to \(drive.displayName)"
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }

    /// Copies selected items from a local or personal Drive into a Labyrinth-encrypted Team Drive.
    func uploadDriveItems(
        _ ids: Set<UUID>,
        from sourceStorage: any DriveStorage,
        to drive: TeamDriveSummary,
        account: AccountStore.Account,
        queue: TransferQueue
    ) async {
        guard !ids.isEmpty else { return }
        error = nil
        do {
            let (activeDID, _, _) = await account.client.getActiveAccountInfo()
            guard activeDID == account.id else { throw DriveError.accountChanged }
            let targetStorage = try makeTeamDriveStorage(for: drive.spaceRef, groupDID: drive.groupDID, account: account)
            let result = try await queue.driveOperation(
                "Copying to \(drive.displayName)",
                accounts: [account.id]
            ) { report in
                let sourceCatalog = try await sourceStorage.load()
                let subset = try sourceCatalog.projection(of: ids, currentOnly: true)
                let targetCatalog = try await targetStorage.load()
                return try await DriveCopy.transfer(
                    subset,
                    from: sourceStorage,
                    to: targetStorage,
                    catalog: targetCatalog,
                    parent: nil,
                    progress: report
                )
            }
            recordStats(for: drive.id, catalog: result.catalog)
            let count = result.selection.count
            transferNotice = "Copied \(count) encrypted \(count == 1 ? "item" : "items") to \(drive.displayName)"
        } catch {
            self.error = DriveBrowser.describe(error)
        }
    }
}
