import Foundation
import Petrel
import PetrelGroups

/// Bridge connecting Atmosphere Groups (`PetrelGroups` / `org.atgrp.policy`) with
/// ATProtoDrive's Storage v3 Labyrinth-encrypted shared folder engine.
///
/// Security & E2EE invariants:
/// - Atmosphere Groups (`org.atgrp.*`) govern **Space access policy** and **group DID authority**
///   so a team drive survives individual account departures.
/// - All file metadata, directory trees, and blob parts remain end-to-end encrypted on the Mac
///   with Labyrinth (`DriveV3Keys` / `DriveV3Vault` / `DriveV3Part`) bound to the Space URI.
/// - Team drive Spaces are ALWAYS created private (`publicRead == false`). Empty role grant
///   lists are rejected before hitting the network.
struct DriveV3TeamDriveBridge: Sendable {
    static let defaultTeamRoles: [SpaceGroupRoleGrant] = [
        SpaceGroupRoleGrant(role: "admin", read: true, write: true),
        SpaceGroupRoleGrant(role: "member", read: true, write: true),
    ]

    let client: ATProtoClient

    init(client: ATProtoClient) {
        self.client = client
    }

    /// Builds a strictly private (`publicRead == false`) `OrgAtgrpPolicy` for a Team Shared Drive.
    /// Fails closed if `roles` is empty or contains no read/write grants.
    static func makePrivatePolicy(
        roles: [SpaceGroupRoleGrant] = defaultTeamRoles,
        unlisted: Bool = true
    ) throws -> OrgAtgrpPolicy {
        guard !roles.isEmpty,
              roles.contains(where: { $0.read || $0.write || !$0.permissions.isEmpty })
        else {
            throw DriveError.wrongPolicy
        }

        var builder = OrgAtgrpPolicy.builder()
            .publicRead(false)
            .unlisted(unlisted)

        var seenRoles: Set<String> = []
        for grant in roles {
            guard !grant.role.isEmpty, seenRoles.insert(grant.role).inserted else {
                throw DriveError.wrongPolicy
            }
            builder = try builder.grant(
                role: grant.role,
                read: grant.read,
                write: grant.write,
                permissions: grant.permissions.isEmpty ? nil : grant.permissions
            )
        }
        return builder.build()
    }

    /// Builds a `com.atproto.space.createSpace` input targeting `blue.catbird.drive.team`
    /// with a strictly private `org.atgrp.policy`.
    static func makeCreateSpaceInput(
        skey: String,
        roles: [SpaceGroupRoleGrant] = defaultTeamRoles,
        unlisted: Bool = true
    ) throws -> ComAtprotoSpaceCreateSpace.Input {
        let trimmedKey = skey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw DriveError.invalidName }
        let policy = try makePrivatePolicy(roles: roles, unlisted: unlisted)
        return ComAtprotoSpaceCreateSpace.Input(
            spaceType: try NSID(nsidString: DriveV3GroupHost.teamDriveSpaceType),
            skey: try RecordKey(keyString: trimmedKey),
            policy: try policy.toCreateSpacePolicyUnion()
        )
    }

    /// Creates a private Team Shared Drive Space under the signed-in Atmosphere Group account DID.
    /// Verifies that the returned `SpaceRef` authority matches `groupDID` and the team drive type.
    func createTeamDriveSpace(
        groupDID: String,
        skey: String = UUID().uuidString.lowercased(),
        roles: [SpaceGroupRoleGrant] = defaultTeamRoles,
        unlisted: Bool = true
    ) async throws -> SpaceRef {
        let (activeDID, _, _) = await client.getActiveAccountInfo()
        guard activeDID == groupDID else { throw DriveError.groupAuthorityRequired }

        let input = try Self.makeCreateSpaceInput(skey: skey, roles: roles, unlisted: unlisted)
        let (status, output) = try await client.com.atproto.space.createSpace(input: input)
        guard (200...299).contains(status),
              let ref = output?.space,
              Self.matchesCreatedSpace(ref, groupDID: groupDID, request: input)
        else {
            throw DriveError.wrongPolicy
        }
        return ref
    }

    /// Validates that a server-returned `SpaceRef` matches the group DID, team drive space type,
    /// and normalized `skey` sent in the `createSpace` request.
    static func matchesCreatedSpace(
        _ ref: SpaceRef,
        groupDID: String,
        request: ComAtprotoSpaceCreateSpace.Input
    ) -> Bool {
        guard let expectedKey = request.skey?.description else { return false }
        return ref.spaceDID == groupDID
            && ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
            && ref.skey == expectedKey
    }

    /// Constructs a Labyrinth-encrypted Storage v3 store backed by `DriveV3GroupHost` against the
    /// shared group repository (`repo == groupDID`).
    /// The group host enforces `org.atgrp.policy` and stores ciphertext only; vault keys and
    /// recovery codes stay exclusively in `vaultStore`.
    static func makeEncryptedStore(
        groupDID: String,
        space: SpaceRef,
        calls: any DriveV3Calls,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        marks: any DriveV3MarkStore = KeychainDriveV3MarkStore()
    ) throws -> DriveV3Store {
        let host = try DriveV3GroupHost(
            calls: calls,
            groupDID: groupDID,
            space: space
        )
        return DriveV3Store(
            space: space.uriString(),
            host: host,
            vaultStore: vaultStore,
            marks: marks
        )
    }

    /// Lists Atmosphere Groups the signed-in account belongs to via `PetrelGroups.GroupHostClient`.
    func listActorGroups(
        actor: String,
        host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) async throws -> ActorGroupsResponse {
        let groupClient = client.groupHost(host, proxyMode: proxyMode)
        return try await groupClient.getActorGroups(actor: try ATIdentifier(string: actor))
    }

    /// Fetches group details (roles, spaces, join policy) via `PetrelGroups.GroupHostClient`.
    func inspectGroup(
        groupDID: String,
        host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) async throws -> GroupDetailsResponse {
        let groupClient = client.groupHost(host, proxyMode: proxyMode)
        return try await groupClient.getGroup(group: try DID(didString: groupDID))
    }

    /// Builds a `com.atproto.space.updateSpace` input with a strictly private (`publicRead == false`)
    /// `org.atgrp.policy`. Fails closed before hitting the network if `roles` is invalid or empty.
    static func makeUpdateSpaceInput(
        space: SpaceRef,
        roles: [SpaceGroupRoleGrant],
        unlisted: Bool = true
    ) throws -> ComAtprotoSpaceUpdateSpace.Input {
        guard space.spaceType == DriveV3GroupHost.teamDriveSpaceType else {
            throw DriveError.wrongPolicy
        }
        let policy = try makePrivatePolicy(roles: roles, unlisted: unlisted)
        return ComAtprotoSpaceUpdateSpace.Input(
            space: space,
            policy: try policy.toUpdateSpacePolicyUnion()
        )
    }

    /// Updates a Team Shared Drive Space's live `org.atgrp.policy` via `com.atproto.space.updateSpace`.
    /// Requires the signed-in client session to match `groupDID` (the Space authority).
    func updateTeamDrivePolicy(
        space: SpaceRef,
        groupDID: String,
        roles: [SpaceGroupRoleGrant],
        unlisted: Bool = true
    ) async throws {
        let (activeDID, _, _) = await client.getActiveAccountInfo()
        guard activeDID == groupDID, space.spaceDID == groupDID else {
            throw DriveError.groupAuthorityRequired
        }
        let input = try Self.makeUpdateSpaceInput(space: space, roles: roles, unlisted: unlisted)
        let status = try await client.com.atproto.space.updateSpace(input: input)
        guard (200...299).contains(status) else {
            throw DriveError.wrongPolicy
        }
    }

    /// Permanently deletes a Team Shared Drive Space via `com.atproto.space.deleteSpace`.
    /// Requires the signed-in client session to match `groupDID` (the Space authority).
    func deleteTeamDriveSpace(
        space: SpaceRef,
        groupDID: String
    ) async throws {
        let (activeDID, _, _) = await client.getActiveAccountInfo()
        guard activeDID == groupDID, space.spaceDID == groupDID else {
            throw DriveError.groupAuthorityRequired
        }
        guard space.spaceType == DriveV3GroupHost.teamDriveSpaceType else {
            throw DriveError.wrongPolicy
        }
        let status = try await client.com.atproto.space.deleteSpace(
            input: ComAtprotoSpaceDeleteSpace.Input(space: space)
        )
        guard (200...299).contains(status) else {
            throw DriveError.cannotWrite
        }
    }

    /// Lists members and their assigned roles for an Atmosphere Group via `org.atgrp.internal.listMembers`.
    func listGroupMembers(
        groupDID: String,
        host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) async throws -> [TeamDriveGroupMember] {
        let groupClient = client.groupHost(host, proxyMode: proxyMode)
        let targetGroup = try DID(didString: groupDID)
        var members: [TeamDriveGroupMember] = []
        var seenDIDs: Set<String> = []
        var cursor: String?

        repeat {
            let response = try await groupClient.listMembers(
                group: targetGroup,
                limit: 100,
                cursor: cursor
            )
            for view in response.members {
                let did = view.actor.did.didString()
                guard seenDIDs.insert(did).inserted else { continue }
                let roles = view.roles.map(\.role).filter { !$0.isEmpty }
                members.append(TeamDriveGroupMember(
                    did: did,
                    handle: view.actor.handle?.description,
                    roles: roles
                ))
            }
            if let nextCursor = response.cursor, !nextCursor.isEmpty, nextCursor != cursor {
                cursor = nextCursor
            } else {
                cursor = nil
            }
        } while cursor != nil

        return members.sorted { lhs, rhs in
            let lhsLabel = lhs.handle ?? lhs.did
            let rhsLabel = rhs.handle ?? rhs.did
            return lhsLabel.localizedStandardCompare(rhsLabel) == .orderedAscending
        }
    }

    /// Attempts to remove a member from an Atmosphere Group by deleting their `org.atgrp.membership`
    /// record in `at:space/<groupDID>/org.atgrp.members/self`. Callers should fall back gracefully
    /// to a read-only host-management notice if the group host rejects direct membership mutations.
    func removeGroupMember(
        groupDID: String,
        memberDID: String
    ) async throws {
        let (activeDID, _, _) = await client.getActiveAccountInfo()
        guard activeDID == groupDID else {
            throw DriveError.groupAuthorityRequired
        }
        let trimmedMember = memberDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMember.isEmpty else {
            throw DriveError.invalidData
        }
        let membersSpace = try SpaceRef(uriString: "at:space/\(groupDID)/org.atgrp.members/self")
        let deleteWrite = ComAtprotoSpaceApplyWrites.Delete(
            collection: try NSID(nsidString: "org.atgrp.membership"),
            rkey: try RecordKey(keyString: trimmedMember)
        )
        let input = ComAtprotoSpaceApplyWrites.Input(
            space: membersSpace,
            repo: try DID(didString: groupDID),
            writes: [.comAtprotoSpaceApplyWritesDelete(deleteWrite)]
        )
        let (status, _) = try await client.com.atproto.space.applyWrites(input: input)
        guard (200...299).contains(status) else {
            throw DriveError.cannotWrite
        }
    }
}

/// An Atmosphere Group member and their assigned roles.
struct TeamDriveGroupMember: Identifiable, Codable, Hashable, Sendable {
    let did: String
    let handle: String?
    let roles: [String]

    var id: String { did }

    var displayLabel: String {
        if let handle, !handle.isEmpty {
            return "@\(handle)"
        }
        return did
    }
}
