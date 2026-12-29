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
public struct DriveV3TeamDriveBridge: Sendable {
    public static let defaultTeamRoles: [SpaceGroupRoleGrant] = [
        SpaceGroupRoleGrant(role: "admin", read: true, write: true),
        SpaceGroupRoleGrant(role: "member", read: true, write: true),
    ]

    public let client: ATProtoClient

    public init(client: ATProtoClient) {
        self.client = client
    }

    /// Builds a strictly private (`publicRead == false`) `OrgAtgrpPolicy` for a Team Shared Drive.
    /// Fails closed if `roles` is empty or contains no read/write grants.
    public static func makePrivatePolicy(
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
    public static func makeCreateSpaceInput(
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
    public func createTeamDriveSpace(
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
    public static func matchesCreatedSpace(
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
    public static func makeEncryptedStore(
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
    public func listActorGroups(
        public actor: String,
        host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) async throws -> ActorGroupsResponse {
        public let groupClient = client.groupHost(host, proxyMode: proxyMode)
        return try await groupClient.getActorGroups(actor: try ATIdentifier(string: actor))
    }

    /// Fetches group details (roles, spaces, join policy) via `PetrelGroups.GroupHostClient`.
    public func inspectGroup(
        groupDID: String,
        host: GroupHostConfiguration,
        proxyMode: GroupHostProxyMode = .pdsProxy
    ) async throws -> GroupDetailsResponse {
        let groupClient = client.groupHost(host, proxyMode: proxyMode)
        return try await groupClient.getGroup(group: try DID(didString: groupDID))
    }
}
