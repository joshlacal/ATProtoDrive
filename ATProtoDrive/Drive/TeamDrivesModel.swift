import Foundation
import Observation
import Petrel
import PetrelGroups
import DriveCore

/// An editable role grant row used when creating a new Team Shared Drive Space.
struct TeamDriveRoleGrantDraft: Identifiable, Hashable, Sendable {
    let id: UUID
    var role: String
    var read: Bool
    var write: Bool

    init(id: UUID = UUID(), role: String, read: Bool = true, write: Bool = true) {
        self.id = id
        self.role = role
        self.read = read
        self.write = write
    }

    static var defaultDrafts: [TeamDriveRoleGrantDraft] {
        [
            TeamDriveRoleGrantDraft(role: "admin", read: true, write: true),
            TeamDriveRoleGrantDraft(role: "member", read: true, write: true),
        ]
    }

    /// Returns a specific plain-English validation reason when role grants are invalid, or `nil` when valid.
    static func validationError(for drafts: [TeamDriveRoleGrantDraft]) -> String? {
        guard !drafts.isEmpty else {
            return "Add at least one role grant. Empty role lists are rejected."
        }
        var seen: Set<String> = []
        for draft in drafts {
            let trimmed = draft.role.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Every role row needs a role name (for example: admin, editor, or viewer)."
            }
            if !seen.insert(trimmed).inserted {
                return "Duplicate role “\(trimmed)”. Each role can only appear once."
            }
            if !draft.read && !draft.write {
                return "Role “\(trimmed)” must allow Read, Write, or both."
            }
        }
        return nil
    }

    /// Validates and converts editable drafts into `SpaceGroupRoleGrant` entries.
    /// Rejects empty lists, blank/duplicate role names, and grants with neither read nor write access.
    static func validatedGrants(from drafts: [TeamDriveRoleGrantDraft]) throws -> [SpaceGroupRoleGrant] {
        var result: [SpaceGroupRoleGrant] = []
        var seen: Set<String> = []
        for draft in drafts {
            let trimmed = draft.role.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else {
                throw DriveError.wrongPolicy
            }
            guard draft.read || draft.write else {
                throw DriveError.wrongPolicy
            }
            result.append(SpaceGroupRoleGrant(role: trimmed, read: draft.read, write: draft.write))
        }
        guard !result.isEmpty else {
            throw DriveError.wrongPolicy
        }
        return result
    }
}

/// Summary of an Atmosphere Group discovered via `DriveV3TeamDriveBridge.listActorGroups`
/// and enriched via `DriveV3TeamDriveBridge.inspectGroup`.
struct DiscoveredAtmosphereGroup: Identifiable, Hashable, Sendable {
    let did: String
    let handle: String?
    let displayName: String
    let description: String?
    let roles: [String]
    let spaceURIs: [String]

    var id: String { did }
}

/// A discovered `blue.catbird.drive.team` Space associated with an Atmosphere Group.
struct DiscoveredTeamDriveSpace: Identifiable, Hashable, Sendable {
    let ref: SpaceRef
    let groupDID: String
    let groupHandle: String?
    let groupDisplayName: String
    let driveName: String
    let roleGrants: [SpaceGroupRoleGrant]
    let publicRead: Bool
    let unlisted: Bool
    let policyValid: Bool

    var id: String { ref.uriString() }
    var spaceURI: String { ref.uriString() }

    var metadata: TeamDriveMetadata {
        TeamDriveMetadata(
            spaceURI: spaceURI,
            groupDID: groupDID,
            groupHandle: groupHandle,
            groupDisplayName: groupDisplayName,
            driveName: driveName,
            roleGrants: roleGrants,
            publicRead: publicRead,
            unlisted: unlisted
        )
    }
}

/// Parses `PetrelGroups` `ActorGroupsResponse` and `GroupDetailsResponse` JSON payloads
/// without coupling to internal struct field naming across Petrel versions.
enum TeamDriveDiscoveryParser {
    /// Produces a readable default Team Drive title for a Space key (`skey`), preserving short human slugs
    /// like `design-docs` while compacting generated UUID keys to an 8-character prefix.
    static func defaultDriveName(forSkey skey: String) -> String {
        let trimmed = skey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Team Drive" }
        if UUID(uuidString: trimmed) != nil || trimmed.count > 24 {
            return "Team Drive · \(trimmed.prefix(8))"
        }
        return "Team Drive · \(trimmed)"
    }

    static func parseActorGroups(from data: Data) -> [DiscoveredAtmosphereGroup] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let rawEntries = (root["groups"] as? [[String: Any]])
            ?? (root["memberships"] as? [[String: Any]])
            ?? (root["items"] as? [[String: Any]])
            ?? []

        var seen: Set<String> = []
        var groups: [DiscoveredAtmosphereGroup] = []

        for entry in rawEntries {
            let nestedGroup = entry["group"] as? [String: Any]
            let did = firstNonEmptyString([
                entry["did"],
                entry["groupDid"],
                entry["groupDID"],
                entry["group"] as? String,
                nestedGroup?["did"],
                nestedGroup?["groupDid"],
            ])
            guard let did, did.hasPrefix("did:"), seen.insert(did).inserted else { continue }

            let handle = firstNonEmptyString([
                entry["handle"],
                nestedGroup?["handle"],
            ])
            let displayName = firstNonEmptyString([
                entry["displayName"],
                entry["name"],
                nestedGroup?["displayName"],
                nestedGroup?["name"],
                handle,
            ]) ?? did
            let description = firstNonEmptyString([
                entry["description"],
                nestedGroup?["description"],
            ])
            let roles = extractStringList(entry["roles"] ?? nestedGroup?["roles"])
            let spaceURIs = extractTeamSpaceURIs(
                from: entry["spaces"] ?? nestedGroup?["spaces"],
                groupDID: did
            )
            groups.append(DiscoveredAtmosphereGroup(
                did: did,
                handle: handle,
                displayName: displayName,
                description: description,
                roles: roles,
                spaceURIs: spaceURIs
            ))
        }
        return groups
    }

    static func parseGroupDetails(
        from data: Data,
        fallbackGroup: DiscoveredAtmosphereGroup
    ) -> DiscoveredAtmosphereGroup {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return fallbackGroup
        }
        let nestedGroup = (root["group"] as? [String: Any]) ?? root
        let did = firstNonEmptyString([
            nestedGroup["did"],
            root["did"],
            root["groupDid"],
        ]) ?? fallbackGroup.did
        let handle = firstNonEmptyString([
            nestedGroup["handle"],
            root["handle"],
        ]) ?? fallbackGroup.handle
        let displayName = firstNonEmptyString([
            nestedGroup["displayName"],
            nestedGroup["name"],
            root["displayName"],
            root["name"],
            handle,
        ]) ?? fallbackGroup.displayName
        let description = firstNonEmptyString([
            nestedGroup["description"],
            root["description"],
        ]) ?? fallbackGroup.description

        let parsedRoles = extractStringList(root["roles"] ?? nestedGroup["roles"])
        let roles = parsedRoles.isEmpty ? fallbackGroup.roles : parsedRoles

        let detailSpaces = extractTeamSpaceURIs(
            from: root["spaces"] ?? nestedGroup["spaces"],
            groupDID: did
        )
        let mergedSpaces = Array(Set(fallbackGroup.spaceURIs + detailSpaces)).sorted()

        return DiscoveredAtmosphereGroup(
            did: did,
            handle: handle,
            displayName: displayName,
            description: description,
            roles: roles,
            spaceURIs: mergedSpaces
        )
    }

    static func extractTeamSpaceURIs(from value: Any?, groupDID: String) -> [String] {
        guard let list = value as? [Any] else { return [] }
        var uris: [String] = []
        var seen: Set<String> = []
        for item in list {
            let candidate: String?
            if let str = item as? String {
                candidate = str
            } else if let dict = item as? [String: Any] {
                candidate = firstNonEmptyString([
                    dict["space"],
                    dict["uri"],
                    dict["spaceUri"],
                    dict["spaceURI"],
                ])
            } else {
                candidate = nil
            }
            guard let candidate,
                  let ref = try? SpaceRef(uriString: candidate),
                  ref.spaceType == DriveV3GroupHost.teamDriveSpaceType,
                  ref.spaceDID == groupDID,
                  seen.insert(ref.uriString()).inserted
            else { continue }
            uris.append(ref.uriString())
        }
        return uris
    }

    private static func firstNonEmptyString(_ candidates: [Any?]) -> String? {
        for candidate in candidates {
            if let str = candidate as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func extractStringList(_ value: Any?) -> [String] {
        guard let array = value as? [Any] else { return [] }
        var results: [String] = []
        var seen: Set<String> = []
        for item in array {
            let text: String?
            if let str = item as? String {
                text = str
            } else if let dict = item as? [String: Any] {
                text = firstNonEmptyString([dict["role"], dict["name"], dict["id"]])
            } else {
                text = nil
            }
            if let text, !text.isEmpty, seen.insert(text).inserted {
                results.append(text)
            }
        }
        return results
    }
}

/// Drives the Team Shared Drives workspace: discovers Atmosphere Groups via `DriveV3TeamDriveBridge`,
/// lists `blue.catbird.drive.team` Spaces with validated `org.atgrp.policy` role summaries,
/// creates new encrypted Team Shared Drives, and builds `TeamDriveStorage` instances.
@MainActor @Observable
final class TeamDrivesModel {
    static let defaultGroupHostOrigin = "https://groups.tidder.online"
    private static let hostOriginDefaultsKey = "ATProtoDrive.TeamDrives.groupHostOrigin"

    /// Validates and normalizes an Atmosphere Group Host origin string, requiring HTTPS and a host.
    nonisolated static func normalizedGroupHostURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let components = URLComponents(string: candidate),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty,
              host.contains(".") || host == "localhost",
              let url = components.url
        else { return nil }
        return url
    }

    var groupHostOrigin: String {
        didSet {
            let trimmed = groupHostOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                UserDefaults.standard.set(trimmed, forKey: Self.hostOriginDefaultsKey)
            }
        }
    }

    private(set) var groups: [DiscoveredAtmosphereGroup] = []
    private(set) var drives: [DiscoveredTeamDriveSpace] = []
    private(set) var isLoading = false
    var error: String?

    init() {
        self.groupHostOrigin = UserDefaults.standard.string(forKey: Self.hostOriginDefaultsKey)
            ?? Self.defaultGroupHostOrigin
    }

    func drive(for spaceURI: String) -> DiscoveredTeamDriveSpace? {
        drives.first { $0.spaceURI == spaceURI }
    }

    func load(account: AccountStore.Account, knownSpaces: [SpaceItem] = []) async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        let bridge = DriveV3TeamDriveBridge(client: account.client)
        var discoveredGroups: [DiscoveredAtmosphereGroup] = []
        var discoveryError: String?

        if let originURL = Self.normalizedGroupHostURL(from: groupHostOrigin),
           let hostConfig = try? GroupHostConfiguration(origin: originURL) {
            do {
                let actorResponse = try await bridge.listActorGroups(actor: account.id, host: hostConfig)
                let encodedActor = try JSONEncoder().encode(actorResponse)
                let baseGroups = TeamDriveDiscoveryParser.parseActorGroups(from: encodedActor)

                for group in baseGroups {
                    do {
                        let detailsResponse = try await bridge.inspectGroup(groupDID: group.did, host: hostConfig)
                        let encodedDetails = try JSONEncoder().encode(detailsResponse)
                        let enriched = TeamDriveDiscoveryParser.parseGroupDetails(
                            from: encodedDetails,
                            fallbackGroup: group
                        )
                        discoveredGroups.append(enriched)
                    } catch {
                        discoveredGroups.append(group)
                    }
                }
            } catch {
                discoveryError = DriveBrowser.describe(error)
            }
        } else {
            discoveryError = "Group Host URL must be a valid https:// address (for example, \(Self.defaultGroupHostOrigin))."
        }

        // Collect all candidate blue.catbird.drive.team SpaceRefs from discovered groups and SpaceListModel.
        var groupByDID: [String: DiscoveredAtmosphereGroup] = Dictionary(
            uniqueKeysWithValues: discoveredGroups.map { ($0.did, $0) }
        )
        var candidateRefs: [SpaceRef] = []
        var seenURIs: Set<String> = []

        for group in discoveredGroups {
            for uri in group.spaceURIs {
                if let ref = try? SpaceRef(uriString: uri),
                   ref.spaceType == DriveV3GroupHost.teamDriveSpaceType,
                   seenURIs.insert(ref.uriString()).inserted {
                    candidateRefs.append(ref)
                }
            }
        }

        for space in knownSpaces where space.spaceType == DriveV3GroupHost.teamDriveSpaceType {
            let uri = space.ref.uriString()
            if seenURIs.insert(uri).inserted {
                candidateRefs.append(space.ref)
            }
            if groupByDID[space.authorityDID] == nil {
                let fallback = DiscoveredAtmosphereGroup(
                    did: space.authorityDID,
                    handle: space.authorityDID == account.id ? account.handle : nil,
                    displayName: space.authorityDID == account.id ? account.handle : space.authorityDID,
                    description: nil,
                    roles: [],
                    spaceURIs: [uri]
                )
                groupByDID[space.authorityDID] = fallback
                discoveredGroups.append(fallback)
            }
        }

        var validatedDrives: [DiscoveredTeamDriveSpace] = []
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)

        for ref in candidateRefs {
            let group = groupByDID[ref.spaceDID]
            let drive = await inspectTeamDriveSpace(
                ref: ref,
                group: group,
                calls: calls
            )
            validatedDrives.append(drive)
        }

        groups = discoveredGroups.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        drives = validatedDrives.sorted {
            $0.driveName.localizedStandardCompare($1.driveName) == .orderedAscending
        }
        if let discoveryError, drives.isEmpty {
            error = discoveryError
        }
    }

    /// Validates a pasted `blue.catbird.drive.team` Space URI against `DriveV3GroupHost.checkPolicy()` (fail-closed)
    /// and adds it to the active list if valid.
    func openCustomSpace(uri: String, account: AccountStore.Account) async throws -> DiscoveredTeamDriveSpace {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let ref: SpaceRef
        do {
            ref = try SpaceRef(uriString: trimmed)
        } catch {
            throw DriveError.invalidLocation
        }
        guard ref.spaceType == DriveV3GroupHost.teamDriveSpaceType else {
            throw DriveError.wrongPolicy
        }

        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        let host = try DriveV3GroupHost(calls: calls, groupDID: ref.spaceDID, space: ref)
        try await host.checkPolicy()

        let existingGroup = groups.first { $0.did == ref.spaceDID }
        let inspected = await inspectTeamDriveSpace(ref: ref, group: existingGroup, calls: calls)
        guard inspected.policyValid else {
            throw DriveError.wrongPolicy
        }
        if !drives.contains(where: { $0.spaceURI == inspected.spaceURI }) {
            drives.append(inspected)
        }
        return inspected
    }

    /// Creates a new strictly-private `blue.catbird.drive.team` Space under `groupDID` using
    /// `DriveV3TeamDriveBridge.createTeamDriveSpace`, then initializes its Labyrinth Storage v3 vault.
    func createTeamDrive(
        groupDID: String,
        groupHandle: String?,
        groupDisplayName: String,
        driveName: String,
        skey: String,
        drafts: [TeamDriveRoleGrantDraft],
        unlisted: Bool,
        recoveryCode: String,
        account: AccountStore.Account
    ) async throws -> DiscoveredTeamDriveSpace {
        let grants = try TeamDriveRoleGrantDraft.validatedGrants(from: drafts)
        let bridge = DriveV3TeamDriveBridge(client: account.client)
        let ref = try await bridge.createTeamDriveSpace(
            groupDID: groupDID,
            skey: skey,
            roles: grants,
            unlisted: unlisted
        )

        let calls = DriveV3ClientCalls(client: account.client, did: groupDID)
        let storage = try TeamDriveStorage(space: ref, groupDID: groupDID, calls: calls)
        _ = try await storage.initializeVault(recoveryCode: recoveryCode)

        let cleanName = driveName.trimmingCharacters(in: .whitespacesAndNewlines)
        let created = DiscoveredTeamDriveSpace(
            ref: ref,
            groupDID: groupDID,
            groupHandle: groupHandle,
            groupDisplayName: groupDisplayName,
            driveName: cleanName.isEmpty ? TeamDriveDiscoveryParser.defaultDriveName(forSkey: ref.skey) : cleanName,
            roleGrants: grants,
            publicRead: false,
            unlisted: unlisted,
            policyValid: true
        )
        if !drives.contains(where: { $0.spaceURI == created.spaceURI }) {
            drives.insert(created, at: 0)
        }
        return created
    }

    /// Builds a `TeamDriveStorage` bound to the selected Space and scoped to the active account DID.
    func makeStorage(
        for drive: TeamDriveMetadata,
        account: AccountStore.Account
    ) throws -> TeamDriveStorage {
        let ref = try SpaceRef(uriString: drive.spaceURI)
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        return try TeamDriveStorage(space: ref, groupDID: drive.groupDID, calls: calls)
    }

    // MARK: - Private

    private func inspectTeamDriveSpace(
        ref: SpaceRef,
        group: DiscoveredAtmosphereGroup?,
        calls: DriveV3ClientCalls
    ) async -> DiscoveredTeamDriveSpace {
        let fallbackName = group?.displayName ?? ref.spaceDID
        let driveLabel = TeamDriveDiscoveryParser.defaultDriveName(forSkey: ref.skey)
        do {
            let found = try await calls.getSpace(.init(space: ref))
            let summary = SpacePolicyHelper.summarizePolicy(found.policy)
            if case let .group(publicRead, unlisted, grants) = summary {
                let valid = !publicRead
                    && !grants.isEmpty
                    && grants.contains(where: { $0.read || $0.write || !$0.permissions.isEmpty })
                return DiscoveredTeamDriveSpace(
                    ref: ref,
                    groupDID: ref.spaceDID,
                    groupHandle: group?.handle,
                    groupDisplayName: fallbackName,
                    driveName: driveLabel,
                    roleGrants: grants,
                    publicRead: publicRead,
                    unlisted: unlisted,
                    policyValid: valid
                )
            }
        } catch {
            // Fall through with policyValid = false so fail-closed UI flags or blocks non-compliant Spaces.
        }
        return DiscoveredTeamDriveSpace(
            ref: ref,
            groupDID: ref.spaceDID,
            groupHandle: group?.handle,
            groupDisplayName: fallbackName,
            driveName: driveLabel,
            roleGrants: [],
            publicRead: false,
            unlisted: true,
            policyValid: false
        )
    }
}
