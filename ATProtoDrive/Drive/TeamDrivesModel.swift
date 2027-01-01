import Foundation
import Observation
import Petrel
import PetrelGroups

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

/// Typed inspection status for a discovered `blue.catbird.drive.team` Space.
enum TeamDriveInspectionStatus: Equatable, Hashable, Sendable {
    case valid
    case policyInvalid(reason: String)
    case fetchFailed(message: String)

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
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
    let canWrite: Bool
    let inspectionStatus: TeamDriveInspectionStatus

    var id: String { ref.uriString() }
    var spaceURI: String { ref.uriString() }
    var policyValid: Bool { inspectionStatus.isValid }

    var metadata: TeamDriveMetadata {
        TeamDriveMetadata(
            spaceURI: spaceURI,
            groupDID: groupDID,
            groupHandle: groupHandle,
            groupDisplayName: groupDisplayName,
            driveName: driveName,
            roleGrants: roleGrants,
            publicRead: publicRead,
            unlisted: unlisted,
            canWrite: canWrite
        )
    }
}

/// Per-account local persistence for Team Shared Drive display names and manually opened
/// `blue.catbird.drive.team` Space URIs. Plaintext display names stay exclusively local to
/// `UserDefaults` and are never uploaded to the group host.
enum TeamDriveLocalStore {
    nonisolated static func customSpacesKey(for accountDID: String) -> String {
        "blue.catbird.atprotodrive.teamDrives.customSpaces.\(accountDID)"
    }

    nonisolated static func displayNamesKey(for accountDID: String) -> String {
        "blue.catbird.atprotodrive.teamDrives.displayNames.\(accountDID)"
    }

    nonisolated static func normalizedSpaceURI(_ uri: String) -> String {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = LegacySpaceURI.normalized(trimmed)
        if let ref = try? SpaceRef(uriString: normalized) {
            return ref.uriString()
        }
        return normalized
    }

    nonisolated static func defaultDisplayName(for ref: SpaceRef) -> String {
        TeamDriveDiscoveryParser.defaultDriveName(forSkey: ref.skey)
    }

    nonisolated static func loadCustomSpaceURIs(
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) -> [String] {
        let stored = userDefaults.stringArray(forKey: customSpacesKey(for: accountDID)) ?? []
        var uris: [String] = []
        for raw in stored {
            let normalized = normalizedSpaceURI(raw)
            guard let ref = try? SpaceRef(uriString: normalized),
                  ref.spaceType == DriveV3GroupHost.teamDriveSpaceType,
                  !uris.contains(ref.uriString())
            else { continue }
            uris.append(ref.uriString())
        }
        if uris != stored {
            userDefaults.set(uris, forKey: customSpacesKey(for: accountDID))
        }
        return uris
    }

    nonisolated static func saveCustomSpaceURIs(
        _ uris: [String],
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        var cleaned: [String] = []
        for raw in uris {
            let normalized = normalizedSpaceURI(raw)
            guard let ref = try? SpaceRef(uriString: normalized),
                  ref.spaceType == DriveV3GroupHost.teamDriveSpaceType,
                  !cleaned.contains(ref.uriString())
            else { continue }
            cleaned.append(ref.uriString())
        }
        userDefaults.set(cleaned, forKey: customSpacesKey(for: accountDID))
    }

    nonisolated static func addCustomSpaceURI(
        _ uri: String,
        for accountDID: String,
        syncSpaceList: Bool = true,
        userDefaults: UserDefaults = .standard
    ) {
        let normalized = normalizedSpaceURI(uri)
        guard let ref = try? SpaceRef(uriString: normalized),
              ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
        else { return }
        let canonical = ref.uriString()

        var teamURIs = loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        if !teamURIs.contains(canonical) {
            teamURIs.append(canonical)
            saveCustomSpaceURIs(teamURIs, for: accountDID, userDefaults: userDefaults)
        }

        if syncSpaceList {
            var spaceListURIs = SpaceListModel.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
            if !spaceListURIs.contains(canonical) {
                spaceListURIs.append(canonical)
                SpaceListModel.saveCustomSpaceURIs(spaceListURIs, for: accountDID, userDefaults: userDefaults)
            }
        }
    }

    nonisolated static func removeCustomSpaceURI(
        _ uri: String,
        for accountDID: String,
        syncSpaceList: Bool = true,
        userDefaults: UserDefaults = .standard
    ) {
        let canonical = normalizedSpaceURI(uri)
        guard !canonical.isEmpty else { return }

        var teamURIs = loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        let previousTeamCount = teamURIs.count
        teamURIs.removeAll { normalizedSpaceURI($0) == canonical }
        if teamURIs.count != previousTeamCount {
            saveCustomSpaceURIs(teamURIs, for: accountDID, userDefaults: userDefaults)
        }

        if syncSpaceList {
            var spaceListURIs = SpaceListModel.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
            let previousSpaceCount = spaceListURIs.count
            spaceListURIs.removeAll { normalizedSpaceURI($0) == canonical }
            if spaceListURIs.count != previousSpaceCount {
                SpaceListModel.saveCustomSpaceURIs(spaceListURIs, for: accountDID, userDefaults: userDefaults)
            }
        }
    }

    nonisolated static func removeDisplayName(
        for spaceURI: String,
        accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        let key = normalizedSpaceURI(spaceURI)
        guard !key.isEmpty else { return }
        var map = loadDisplayNames(for: accountDID, userDefaults: userDefaults)
        guard map.removeValue(forKey: key) != nil else { return }
        userDefaults.set(map, forKey: displayNamesKey(for: accountDID))
    }

    nonisolated static func loadDisplayNames(
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) -> [String: String] {
        let stored = userDefaults.dictionary(forKey: displayNamesKey(for: accountDID)) as? [String: String] ?? [:]
        var normalizedMap: [String: String] = [:]
        for (rawURI, rawName) in stored {
            let normalizedURI = normalizedSpaceURI(rawURI)
            let trimmedName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalizedURI.isEmpty, !trimmedName.isEmpty else { continue }
            normalizedMap[normalizedURI] = trimmedName
        }
        if normalizedMap != stored {
            userDefaults.set(normalizedMap, forKey: displayNamesKey(for: accountDID))
        }
        return normalizedMap
    }

    nonisolated static func displayName(
        for spaceURI: String,
        accountDID: String,
        userDefaults: UserDefaults = .standard
    ) -> String? {
        let key = normalizedSpaceURI(spaceURI)
        return loadDisplayNames(for: accountDID, userDefaults: userDefaults)[key]
    }

    nonisolated static func saveDisplayName(
        _ name: String,
        for spaceURI: String,
        accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        let key = normalizedSpaceURI(spaceURI)
        guard !key.isEmpty else { return }
        var map = loadDisplayNames(for: accountDID, userDefaults: userDefaults)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            map.removeValue(forKey: key)
        } else {
            map[key] = trimmed
        }
        userDefaults.set(map, forKey: displayNamesKey(for: accountDID))
    }

    nonisolated static func resolvedDisplayName(
        for ref: SpaceRef,
        accountDID: String,
        userDefaults: UserDefaults = .standard
    ) -> String {
        displayName(for: ref.uriString(), accountDID: accountDID, userDefaults: userDefaults)
            ?? defaultDisplayName(for: ref)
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

    /// Parses an `org.atgrp.internal.listMembers` JSON payload into normalized `TeamDriveGroupMember` rows.
    static func parseGroupMembers(from data: Data) -> [TeamDriveGroupMember] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMembers = root["members"] as? [[String: Any]]
        else { return [] }

        var members: [TeamDriveGroupMember] = []
        var seen: Set<String> = []
        for entry in rawMembers {
            let actor = entry["actor"] as? [String: Any] ?? entry
            guard let did = firstNonEmptyString([actor["did"], entry["did"]]),
                  seen.insert(did).inserted
            else { continue }
            let handle = firstNonEmptyString([actor["handle"], entry["handle"]])
            let roles = extractStringList(entry["roles"])
            members.append(TeamDriveGroupMember(did: did, handle: handle, roles: roles))
        }
        return members.sorted { lhs, rhs in
            let lhsLabel = lhs.handle ?? lhs.did
            let rhsLabel = rhs.handle ?? rhs.did
            return lhsLabel.localizedStandardCompare(rhsLabel) == .orderedAscending
        }
    }
}

/// Result of loading Atmosphere Group members for the Drive Inspector.
struct TeamDriveMemberLoadResult: Equatable, Sendable {
    let members: [TeamDriveGroupMember]
    let canMutateMembers: Bool
    let readOnlyNotice: String?
}

/// Drives the Team Shared Drives workspace: discovers Atmosphere Groups via `DriveV3TeamDriveBridge`,
/// lists `blue.catbird.drive.team` Spaces with validated `org.atgrp.policy` role summaries,
/// creates new encrypted Team Shared Drives, and builds `TeamDriveStorage` instances.
@MainActor @Observable
final class TeamDrivesModel {
    static let defaultGroupHostOrigin = "https://groups.tidder.online"
    nonisolated static let discoveryMaxConcurrency = 4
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

    let userDefaults: UserDefaults

    var groupHostOrigin: String {
        didSet {
            let trimmed = groupHostOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                userDefaults.set(trimmed, forKey: Self.hostOriginDefaultsKey)
            }
        }
    }

    private(set) var groups: [DiscoveredAtmosphereGroup] = []
    private(set) var drives: [DiscoveredTeamDriveSpace] = []
    private(set) var retryingSpaceURIs: Set<String> = []
    private(set) var isLoading = false
    var error: String?

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.groupHostOrigin = userDefaults.string(forKey: Self.hostOriginDefaultsKey)
            ?? Self.defaultGroupHostOrigin
    }

    /// Resolves the connected authority session in `AccountStore` whose DID matches `groupDID`.
    /// Returns `nil` when no signed-in account matches the target group authority DID.
    static func resolveSigningAccount(
        for groupDID: String,
        currentAccount: AccountStore.Account,
        availableAccounts: [AccountStore.Account]
    ) -> AccountStore.Account? {
        let targetDID = groupDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetDID.isEmpty else { return nil }
        if currentAccount.id == targetDID {
            return currentAccount
        }
        return availableAccounts.first { $0.id == targetDID }
    }

    /// Computes effective write access by matching the signed-in user's Atmosphere Group roles
    /// against `org.atgrp.policy` `roleGrants`. Fails closed to read-only (`false`) when roles
    /// are empty, unconfirmed, or only permit read access.
    nonisolated static func effectiveCanWrite(
        memberRoles: [String],
        roleGrants: [SpaceGroupRoleGrant]
    ) -> Bool {
        let heldRoles = Set(
            memberRoles
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        guard !heldRoles.isEmpty, !roleGrants.isEmpty else { return false }
        return roleGrants.contains { grant in
            let roleName = grant.role.trimmingCharacters(in: .whitespacesAndNewlines)
            return !roleName.isEmpty && heldRoles.contains(roleName) && grant.write
        }
    }

    /// Computes effective write access for a valid Team Drive Space, granting write access when the
    /// signed-in account is the Space authority (`accountDID == spaceDID`) and otherwise failing
    /// closed through `effectiveCanWrite(memberRoles:roleGrants:)`.
    nonisolated static func effectiveCanWrite(
        accountDID: String,
        spaceDID: String,
        memberRoles: [String],
        roleGrants: [SpaceGroupRoleGrant]
    ) -> Bool {
        let normalizedAccount = accountDID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSpace = spaceDID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedAccount.isEmpty, normalizedAccount == normalizedSpace {
            return true
        }
        return effectiveCanWrite(memberRoles: memberRoles, roleGrants: roleGrants)
    }

    func drive(for spaceURI: String) -> DiscoveredTeamDriveSpace? {
        drives.first { $0.spaceURI == spaceURI }
    }

    /// Executes `transform` across `items` off `@MainActor` with at most `maxConcurrency`
    /// tasks in flight at once, preserving the original element order.
    nonisolated static func mapConcurrently<Input: Sendable, Output: Sendable>(
        _ items: [Input],
        maxConcurrency: Int = discoveryMaxConcurrency,
        transform: @escaping @Sendable (Input) async -> Output
    ) async -> [Output] {
        guard !items.isEmpty else { return [] }
        let limit = max(1, min(maxConcurrency, items.count))
        return await withTaskGroup(of: (Int, Output).self) { group in
            var iterator = items.enumerated().makeIterator()
            for _ in 0..<limit {
                if let (index, item) = iterator.next() {
                    group.addTask {
                        let output = await transform(item)
                        return (index, output)
                    }
                }
            }
            var results: [(Int, Output)] = []
            results.reserveCapacity(items.count)
            while let completed = await group.next() {
                results.append(completed)
                if let (index, item) = iterator.next() {
                    group.addTask {
                        let output = await transform(item)
                        return (index, output)
                    }
                }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    nonisolated private static func fetchActorGroups(
        bridge: DriveV3TeamDriveBridge,
        actor: String,
        host: GroupHostConfiguration
    ) async throws -> [DiscoveredAtmosphereGroup] {
        let actorResponse = try await bridge.listActorGroups(actor: actor, host: host)
        let encodedActor = try JSONEncoder().encode(actorResponse)
        return TeamDriveDiscoveryParser.parseActorGroups(from: encodedActor)
    }

    nonisolated private static func fetchGroupDetails(
        bridge: DriveV3TeamDriveBridge,
        group: DiscoveredAtmosphereGroup,
        host: GroupHostConfiguration
    ) async throws -> DiscoveredAtmosphereGroup {
        let detailsResponse = try await bridge.inspectGroup(groupDID: group.did, host: host)
        let encodedDetails = try JSONEncoder().encode(detailsResponse)
        return TeamDriveDiscoveryParser.parseGroupDetails(from: encodedDetails, fallbackGroup: group)
    }

    nonisolated static func discoverGroups(
        listGroups: @escaping @Sendable () async throws -> [DiscoveredAtmosphereGroup],
        inspectGroup: @escaping @Sendable (DiscoveredAtmosphereGroup) async throws -> DiscoveredAtmosphereGroup,
        maxConcurrency: Int = discoveryMaxConcurrency
    ) async throws -> [DiscoveredAtmosphereGroup] {
        let baseGroups = try await listGroups()
        return await mapConcurrently(baseGroups, maxConcurrency: maxConcurrency) { group in
            do {
                return try await inspectGroup(group)
            } catch {
                return group
            }
        }
    }

    func load(account: AccountStore.Account, knownSpaces: [SpaceItem] = []) async {
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        if let originURL = Self.normalizedGroupHostURL(from: groupHostOrigin),
           let hostConfig = try? GroupHostConfiguration(origin: originURL) {
            let bridge = DriveV3TeamDriveBridge(client: account.client)
            let actorID = account.id
            await load(
                accountID: account.id,
                accountHandle: account.handle,
                calls: calls,
                knownSpaces: knownSpaces,
                listGroups: {
                    try await Self.fetchActorGroups(bridge: bridge, actor: actorID, host: hostConfig)
                },
                inspectGroup: { group in
                    try await Self.fetchGroupDetails(bridge: bridge, group: group, host: hostConfig)
                }
            )
        } else {
            await load(
                accountID: account.id,
                accountHandle: account.handle,
                calls: calls,
                knownSpaces: knownSpaces,
                initialDiscoveryError: "Group Host URL must be a valid https:// address (for example, \(Self.defaultGroupHostOrigin)).",
                listGroups: nil,
                inspectGroup: nil
            )
        }
    }

    func load(
        accountID: String,
        accountHandle: String,
        calls: any DriveV3Calls,
        knownSpaces: [SpaceItem] = [],
        maxConcurrency: Int = discoveryMaxConcurrency,
        initialDiscoveryError: String? = nil,
        listGroups: (@Sendable () async throws -> [DiscoveredAtmosphereGroup])?,
        inspectGroup: (@Sendable (DiscoveredAtmosphereGroup) async throws -> DiscoveredAtmosphereGroup)?
    ) async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        var discoveredGroups: [DiscoveredAtmosphereGroup] = []
        var discoveryError = initialDiscoveryError

        if let listGroups, let inspectGroup {
            do {
                discoveredGroups = try await Self.discoverGroups(
                    listGroups: listGroups,
                    inspectGroup: inspectGroup,
                    maxConcurrency: maxConcurrency
                )
            } catch {
                discoveryError = DriveBrowser.describe(error)
            }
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
                    handle: space.authorityDID == accountID ? accountHandle : nil,
                    displayName: space.authorityDID == accountID ? accountHandle : space.authorityDID,
                    description: nil,
                    roles: [],
                    spaceURIs: [uri]
                )
                groupByDID[space.authorityDID] = fallback
                discoveredGroups.append(fallback)
            }
        }

        let persistedTeamURIs = TeamDriveLocalStore.loadCustomSpaceURIs(for: accountID, userDefaults: userDefaults)
            + SpaceListModel.loadCustomSpaceURIs(for: accountID, userDefaults: userDefaults)
        for uri in persistedTeamURIs {
            guard let ref = try? SpaceRef(uriString: TeamDriveLocalStore.normalizedSpaceURI(uri)),
                  ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
            else { continue }
            let canonical = ref.uriString()
            if seenURIs.insert(canonical).inserted {
                candidateRefs.append(ref)
            }
            if groupByDID[ref.spaceDID] == nil {
                let fallback = DiscoveredAtmosphereGroup(
                    did: ref.spaceDID,
                    handle: ref.spaceDID == accountID ? accountHandle : nil,
                    displayName: ref.spaceDID == accountID ? accountHandle : ref.spaceDID,
                    description: nil,
                    roles: [],
                    spaceURIs: [canonical]
                )
                groupByDID[ref.spaceDID] = fallback
                discoveredGroups.append(fallback)
            }
        }

        let displayNames = TeamDriveLocalStore.loadDisplayNames(for: accountID, userDefaults: userDefaults)
        let inspectionInputs = candidateRefs.map { ref in
            let uri = ref.uriString()
            let driveLabel = displayNames[uri] ?? TeamDriveLocalStore.defaultDisplayName(for: ref)
            return CandidateSpaceInput(ref: ref, group: groupByDID[ref.spaceDID], driveLabel: driveLabel)
        }
        let validatedDrives = await Self.inspectCandidateSpaces(
            inspectionInputs,
            calls: calls,
            accountDID: accountID,
            maxConcurrency: maxConcurrency
        )

        groups = discoveredGroups.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.did < $1.did : order == .orderedAscending
        }
        drives = validatedDrives.sorted {
            let order = $0.driveName.localizedStandardCompare($1.driveName)
            return order == .orderedSame ? $0.spaceURI < $1.spaceURI : order == .orderedAscending
        }
        if let discoveryError, drives.isEmpty {
            error = discoveryError
        }
    }

    /// Validates a pasted `blue.catbird.drive.team` Space URI against `DriveV3GroupHost` (fail-closed)
    /// in a single `getSpace` RPC, persists it locally for this account, and adds or updates it in the active list.
    func openCustomSpace(uri: String, account: AccountStore.Account) async throws -> DiscoveredTeamDriveSpace {
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        return try await openCustomSpace(uri: uri, accountDID: account.id, calls: calls)
    }

    func openCustomSpace(
        uri: String,
        accountDID: String,
        calls: any DriveV3Calls
    ) async throws -> DiscoveredTeamDriveSpace {
        let normalized = TeamDriveLocalStore.normalizedSpaceURI(uri)
        let ref: SpaceRef
        do {
            ref = try SpaceRef(uriString: normalized)
        } catch {
            throw DriveError.invalidLocation
        }
        guard ref.spaceType == DriveV3GroupHost.teamDriveSpaceType else {
            throw DriveError.wrongPolicy
        }

        let host = try DriveV3GroupHost(calls: calls, groupDID: ref.spaceDID, space: ref)
        let summary = try await host.verifiedPolicySummary()

        let existingGroup = groups.first { $0.did == ref.spaceDID }
        let driveLabel = TeamDriveLocalStore.resolvedDisplayName(
            for: ref,
            accountDID: accountDID,
            userDefaults: userDefaults
        )
        let inspected = Self.makeDiscoveredSpace(
            ref: ref,
            group: existingGroup,
            summary: summary,
            accountDID: accountDID,
            driveLabel: driveLabel
        )
        guard inspected.inspectionStatus.isValid else {
            throw DriveError.wrongPolicy
        }

        TeamDriveLocalStore.addCustomSpaceURI(
            inspected.spaceURI,
            for: accountDID,
            syncSpaceList: true,
            userDefaults: userDefaults
        )
        if let index = drives.firstIndex(where: { $0.spaceURI == inspected.spaceURI }) {
            drives[index] = inspected
        } else {
            drives.append(inspected)
        }
        drives.sort {
            let order = $0.driveName.localizedStandardCompare($1.driveName)
            return order == .orderedSame ? $0.spaceURI < $1.spaceURI : order == .orderedAscending
        }
        return inspected
    }

    /// Creates a new strictly-private `blue.catbird.drive.team` Space under `groupDID` using
    /// the connected authority session from `AccountStore`, then initializes its Labyrinth Storage v3 vault.
    func createTeamDrive(
        groupDID: String,
        groupHandle: String?,
        groupDisplayName: String,
        driveName: String,
        skey: String,
        drafts: [TeamDriveRoleGrantDraft],
        unlisted: Bool,
        recoveryCode: String,
        account: AccountStore.Account,
        availableAccounts: [AccountStore.Account] = [],
        replica: DriveReplica? = nil,
        memberKeyProvider: (any DriveV3MemberKeyProvider)? = nil
    ) async throws -> DiscoveredTeamDriveSpace {
        let targetDID = groupDID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let signingAccount = Self.resolveSigningAccount(
            for: targetDID,
            currentAccount: account,
            availableAccounts: availableAccounts
        ) else {
            throw DriveError.groupAuthorityRequired
        }

        let grants = try TeamDriveRoleGrantDraft.validatedGrants(from: drafts)
        let bridge = DriveV3TeamDriveBridge(client: signingAccount.client)
        let ref = try await bridge.createTeamDriveSpace(
            groupDID: targetDID,
            skey: skey,
            roles: grants,
            unlisted: unlisted
        )

        let calls = DriveV3ClientCalls(client: signingAccount.client, did: signingAccount.id)
        let storage = try TeamDriveStorage(
            space: ref,
            groupDID: targetDID,
            calls: calls,
            replica: replica,
            memberKeyProvider: memberKeyProvider
        )
        _ = try await storage.initializeVault(recoveryCode: recoveryCode)

        let cleanName = driveName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanName.isEmpty {
            TeamDriveLocalStore.saveDisplayName(
                cleanName,
                for: ref.uriString(),
                accountDID: account.id,
                userDefaults: userDefaults
            )
            if signingAccount.id != account.id {
                TeamDriveLocalStore.saveDisplayName(
                    cleanName,
                    for: ref.uriString(),
                    accountDID: signingAccount.id,
                    userDefaults: userDefaults
                )
            }
        }
        TeamDriveLocalStore.addCustomSpaceURI(
            ref.uriString(),
            for: account.id,
            syncSpaceList: true,
            userDefaults: userDefaults
        )
        if signingAccount.id != account.id {
            TeamDriveLocalStore.addCustomSpaceURI(
                ref.uriString(),
                for: signingAccount.id,
                syncSpaceList: true,
                userDefaults: userDefaults
            )
        }

        let existingGroup = groups.first { $0.did == targetDID }
        let canWrite = Self.effectiveCanWrite(
            accountDID: account.id,
            spaceDID: targetDID,
            memberRoles: existingGroup?.roles ?? [],
            roleGrants: grants
        )
        let resolvedName = cleanName.isEmpty
            ? TeamDriveLocalStore.resolvedDisplayName(for: ref, accountDID: account.id, userDefaults: userDefaults)
            : cleanName

        let created = DiscoveredTeamDriveSpace(
            ref: ref,
            groupDID: targetDID,
            groupHandle: groupHandle,
            groupDisplayName: groupDisplayName,
            driveName: resolvedName,
            roleGrants: grants,
            publicRead: false,
            unlisted: unlisted,
            canWrite: canWrite,
            inspectionStatus: .valid
        )
        if let index = drives.firstIndex(where: { $0.spaceURI == created.spaceURI }) {
            drives[index] = created
        } else {
            drives.insert(created, at: 0)
        }
        return created
    }

    /// Re-inspects a single Team Drive Space row after a transient network, offline, or auth failure.
    func retryInspection(for spaceURI: String, account: AccountStore.Account) async {
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        await retryInspection(for: spaceURI, accountDID: account.id, calls: calls)
    }

    func retryInspection(
        for spaceURI: String,
        accountDID: String,
        calls: any DriveV3Calls
    ) async {
        let normalized = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        guard let ref = try? SpaceRef(uriString: normalized),
              ref.spaceType == DriveV3GroupHost.teamDriveSpaceType
        else { return }
        let canonical = ref.uriString()

        retryingSpaceURIs.insert(canonical)
        defer { retryingSpaceURIs.remove(canonical) }

        let existing = drives.first { $0.spaceURI == canonical }
        let group = groups.first { $0.did == ref.spaceDID } ?? existing.map {
            DiscoveredAtmosphereGroup(
                did: $0.groupDID,
                handle: $0.groupHandle,
                displayName: $0.groupDisplayName,
                description: nil,
                roles: [],
                spaceURIs: [$0.spaceURI]
            )
        }
        let inspected = await inspectTeamDriveSpace(
            ref: ref,
            group: group,
            calls: calls,
            accountDID: accountDID
        )
        if let index = drives.firstIndex(where: { $0.spaceURI == inspected.spaceURI }) {
            drives[index] = inspected
        } else {
            drives.append(inspected)
        }
        drives.sort {
            let order = $0.driveName.localizedStandardCompare($1.driveName)
            return order == .orderedSame ? $0.spaceURI < $1.spaceURI : order == .orderedAscending
        }
    }

    /// Returns a `TeamDriveStorage` bound to the selected Space and scoped to the active account DID,
    /// reusing the shared `DriveLibrary` cache and isolated team replica when `library` is provided,
    /// and wiring optional per-member hybrid key wrapping.
    func makeStorage(
        for drive: TeamDriveMetadata,
        account: AccountStore.Account,
        library: DriveLibrary? = nil,
        replica: DriveReplica? = nil,
        memberKeyProvider: (any DriveV3MemberKeyProvider)? = nil
    ) throws -> TeamDriveStorage {
        if let library {
            return try library.teamDrive(
                for: drive,
                account: account,
                memberKeyProvider: memberKeyProvider
            )
        }
        let ref = try SpaceRef(uriString: TeamDriveLocalStore.normalizedSpaceURI(drive.spaceURI))
        let calls = DriveV3ClientCalls(client: account.client, did: account.id)
        return try TeamDriveStorage(
            space: ref,
            groupDID: drive.groupDID,
            calls: calls,
            replica: replica,
            memberKeyProvider: memberKeyProvider
        )
    }

    // MARK: - Local Drive Lifecycle & Live Space Management

    /// Renames a Team Shared Drive locally in `UserDefaults` (`TeamDriveLocalStore`).
    /// Plaintext display names never leave this Mac.
    func renameDrive(spaceURI: String, newName: String, accountDID: String) {
        let canonical = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        TeamDriveLocalStore.saveDisplayName(
            newName,
            for: canonical,
            accountDID: accountDID,
            userDefaults: userDefaults
        )
        guard let index = drives.firstIndex(where: { $0.spaceURI == canonical }) else { return }
        let existing = drives[index]
        let resolvedName = TeamDriveLocalStore.resolvedDisplayName(
            for: existing.ref,
            accountDID: accountDID,
            userDefaults: userDefaults
        )
        drives[index] = DiscoveredTeamDriveSpace(
            ref: existing.ref,
            groupDID: existing.groupDID,
            groupHandle: existing.groupHandle,
            groupDisplayName: existing.groupDisplayName,
            driveName: resolvedName,
            roleGrants: existing.roleGrants,
            publicRead: existing.publicRead,
            unlisted: existing.unlisted,
            canWrite: existing.canWrite,
            inspectionStatus: existing.inspectionStatus
        )
        drives.sort {
            $0.driveName.localizedStandardCompare($1.driveName) == .orderedAscending
        }
    }

    /// Removes a Team Shared Drive from local saved URIs and locks its local vault cache without
    /// deleting any remote records or Spaces.
    func forgetSavedDrive(
        spaceURI: String,
        accountDID: String,
        storage: TeamDriveStorage? = nil
    ) async {
        let canonical = TeamDriveLocalStore.normalizedSpaceURI(spaceURI)
        TeamDriveLocalStore.removeCustomSpaceURI(
            canonical,
            for: accountDID,
            syncSpaceList: true,
            userDefaults: userDefaults
        )
        TeamDriveLocalStore.removeDisplayName(
            for: canonical,
            accountDID: accountDID,
            userDefaults: userDefaults
        )
        if let storage {
            try? await storage.lockLocally()
        }
        SpaceVaultLockRegistry.shared.lockSpace(canonical)
        drives.removeAll { $0.spaceURI == canonical }
    }

    /// Updates a Team Shared Drive's live `org.atgrp.policy` via `com.atproto.space.updateSpace`
    /// and re-inspects the Space so `effectiveCanWrite` and `roleGrants` reflect the new policy.
    func updatePolicy(
        for drive: DiscoveredTeamDriveSpace,
        drafts: [TeamDriveRoleGrantDraft],
        unlisted: Bool,
        currentAccount: AccountStore.Account,
        availableAccounts: [AccountStore.Account]
    ) async throws -> DiscoveredTeamDriveSpace {
        let grants = try TeamDriveRoleGrantDraft.validatedGrants(from: drafts)
        guard let signingAccount = Self.resolveSigningAccount(
            for: drive.groupDID,
            currentAccount: currentAccount,
            availableAccounts: availableAccounts
        ) else {
            throw DriveError.groupAuthorityRequired
        }

        let bridge = DriveV3TeamDriveBridge(client: signingAccount.client)
        try await bridge.updateTeamDrivePolicy(
            space: drive.ref,
            groupDID: drive.groupDID,
            roles: grants,
            unlisted: unlisted
        )

        await retryInspection(for: drive.spaceURI, account: currentAccount)
        if let refreshed = self.drive(for: drive.spaceURI) {
            return refreshed
        }
        let existingGroup = groups.first { $0.did == drive.groupDID }
        let updatedCanWrite = Self.effectiveCanWrite(
            accountDID: currentAccount.id,
            spaceDID: drive.groupDID,
            memberRoles: existingGroup?.roles ?? [],
            roleGrants: grants
        )
        return DiscoveredTeamDriveSpace(
            ref: drive.ref,
            groupDID: drive.groupDID,
            groupHandle: drive.groupHandle,
            groupDisplayName: drive.groupDisplayName,
            driveName: drive.driveName,
            roleGrants: grants,
            publicRead: false,
            unlisted: unlisted,
            canWrite: updatedCanWrite,
            inspectionStatus: .valid
        )
    }

    /// Permanently deletes a Team Shared Drive Space using the group authority session, unmounts
    /// any Finder domain, moves local replica state to Trash, clears local vault keys/marks, and
    /// removes local saved URIs.
    func deleteSpace(
        for drive: DiscoveredTeamDriveSpace,
        currentAccount: AccountStore.Account,
        availableAccounts: [AccountStore.Account],
        replica: DriveReplica? = nil,
        storage: TeamDriveStorage? = nil,
        finderController: DriveFinderController? = nil
    ) async throws {
        guard let signingAccount = Self.resolveSigningAccount(
            for: drive.groupDID,
            currentAccount: currentAccount,
            availableAccounts: availableAccounts
        ) else {
            throw DriveError.groupAuthorityRequired
        }

        let bridge = DriveV3TeamDriveBridge(client: signingAccount.client)
        try await bridge.deleteTeamDriveSpace(space: drive.ref, groupDID: drive.groupDID)

        if let finderController {
            try? await finderController.unmountTeamDriveForOfflineRemoval(drive: drive.metadata)
        }
        if let replica {
            try? await replica.moveToTrash()
        }
        if let storage {
            try? await storage.lockLocally()
        }
        let vaultStore = KeychainDriveVaultKeyStore()
        try? vaultStore.removeRecoveryCode(for: drive.spaceURI)
        try? vaultStore.setVaultState(nil, for: drive.spaceURI)
        try? KeychainDriveV3MarkStore().setMark(nil, for: drive.spaceURI)
        SpaceVaultLockRegistry.shared.lockSpace(drive.spaceURI)

        TeamDriveLocalStore.removeCustomSpaceURI(
            drive.spaceURI,
            for: currentAccount.id,
            syncSpaceList: true,
            userDefaults: userDefaults
        )
        TeamDriveLocalStore.removeDisplayName(
            for: drive.spaceURI,
            accountDID: currentAccount.id,
            userDefaults: userDefaults
        )
        if signingAccount.id != currentAccount.id {
            TeamDriveLocalStore.removeCustomSpaceURI(
                drive.spaceURI,
                for: signingAccount.id,
                syncSpaceList: true,
                userDefaults: userDefaults
            )
            TeamDriveLocalStore.removeDisplayName(
                for: drive.spaceURI,
                accountDID: signingAccount.id,
                userDefaults: userDefaults
            )
        }
        drives.removeAll { $0.spaceURI == drive.spaceURI }
    }

    /// Loads Atmosphere Group members for the Drive Inspector, reporting whether member mutations
    /// are available for the current signed-in sessions.
    func loadGroupMembers(
        for drive: DiscoveredTeamDriveSpace,
        currentAccount: AccountStore.Account,
        availableAccounts: [AccountStore.Account]
    ) async -> TeamDriveMemberLoadResult {
        let signingAccount = Self.resolveSigningAccount(
            for: drive.groupDID,
            currentAccount: currentAccount,
            availableAccounts: availableAccounts
        )
        guard let originURL = Self.normalizedGroupHostURL(from: groupHostOrigin),
              let hostConfig = try? GroupHostConfiguration(origin: originURL)
        else {
            return TeamDriveMemberLoadResult(
                members: [],
                canMutateMembers: false,
                readOnlyNotice: "Configure a valid HTTPS Group Host URL to load Atmosphere Group members."
            )
        }

        let queryAccount = signingAccount ?? currentAccount
        let bridge = DriveV3TeamDriveBridge(client: queryAccount.client)
        do {
            let members = try await bridge.listGroupMembers(groupDID: drive.groupDID, host: hostConfig)
            if signingAccount != nil {
                return TeamDriveMemberLoadResult(
                    members: members,
                    canMutateMembers: true,
                    readOnlyNotice: nil
                )
            }
            return TeamDriveMemberLoadResult(
                members: members,
                canMutateMembers: false,
                readOnlyNotice: "Sign in as the group authority (\(drive.groupDID)) or manage membership on the Atmosphere Group host to add or remove members."
            )
        } catch {
            return TeamDriveMemberLoadResult(
                members: [],
                canMutateMembers: false,
                readOnlyNotice: "Members could not be loaded from the Group Host (\(DriveBrowser.describe(error))). Manage membership directly on the Atmosphere Group host."
            )
        }
    }

    /// Attempts to remove a member from the Atmosphere Group using the group authority session.
    func removeGroupMember(
        memberDID: String,
        from drive: DiscoveredTeamDriveSpace,
        currentAccount: AccountStore.Account,
        availableAccounts: [AccountStore.Account]
    ) async throws {
        guard let signingAccount = Self.resolveSigningAccount(
            for: drive.groupDID,
            currentAccount: currentAccount,
            availableAccounts: availableAccounts
        ) else {
            throw DriveError.groupAuthorityRequired
        }
        let bridge = DriveV3TeamDriveBridge(client: signingAccount.client)
        try await bridge.removeGroupMember(groupDID: drive.groupDID, memberDID: memberDID)
    }

    /// Fetches `blue.catbird.drive.sharingKey/self` public keys for all listed group members.
    func inspectMemberSharingKeys(
        members: [TeamDriveGroupMember],
        account: AccountStore.Account
    ) async -> [String: DriveSharingPublicKey] {
        let host = DriveSharedPetrelHost(account: account)
        let service = DriveSharedFolderService(host: host)
        var found: [String: DriveSharingPublicKey] = [:]
        for member in members {
            if let key = try? await service.fetchSharingKey(for: member.did) {
                found[member.did] = key
            }
        }
        return found
    }

    /// Builds a `TeamDriveKeyWrappingProvider` that unwraps `blue.catbird.drive.folderKey/<n>`
    /// using the signed-in user's personal `DriveSharingIdentity`.
    nonisolated static func makeMemberKeyProvider(
        for account: AccountStore.Account,
        personalDrive: DriveV3Storage?
    ) -> TeamDriveKeyWrappingProvider {
        let host = DriveSharedPetrelHost(account: account)
        let service = DriveSharedFolderService(host: host)
        return TeamDriveKeyWrappingProvider(
            recipientDID: account.id,
            identityProvider: {
                guard let personalDrive else { return nil }
                guard let personalKeys = try? await personalDrive.store.keys() else { return nil }
                return try? personalKeys.sharingIdentity()
            },
            publicKeyFetcher: { did in
                try? await service.fetchSharingKey(for: did)
            }
        )
    }

    /// Resolves the signed-in user's `DriveSharingIdentity` from their unlocked personal My Drive
    /// vault and ensures `blue.catbird.drive.sharingKey/self` is published on their PDS.
    nonisolated static func resolveAndEnrollSharingIdentity(
        for account: AccountStore.Account,
        personalDrive: DriveV3Storage?
    ) async throws -> DriveSharingIdentity {
        guard let personalDrive else {
            throw DriveError.sharingIdentityRequired
        }
        let personalKeys: DriveV3Keys
        do {
            personalKeys = try await personalDrive.store.keys()
        } catch {
            throw DriveError.sharingIdentityRequired
        }
        let host = DriveSharedPetrelHost(account: account)
        let service = DriveSharedFolderService(host: host)
        return try await service.enableSharing(for: account.id, driveKeys: personalKeys)
    }

    /// Resolves valid discovered and locally configured Team Shared Drives across all connected accounts.
    struct AccountTeamDrive: Identifiable, Hashable, Sendable {
        let accountDID: String
        let accountHandle: String
        let drive: DiscoveredTeamDriveSpace

        var id: String { "\(accountDID)|\(drive.spaceURI)" }
    }

    static func discoverDrives(
        for accounts: [AccountStore.Account],
        userDefaults: UserDefaults = .standard
    ) async -> [AccountTeamDrive] {
        var discovered: [AccountTeamDrive] = []
        for account in accounts {
            if Task.isCancelled { break }
            let model = TeamDrivesModel(userDefaults: userDefaults)
            await model.load(account: account)
            for drive in model.drives where drive.policyValid {
                discovered.append(
                    AccountTeamDrive(
                        accountDID: account.id,
                        accountHandle: account.handle,
                        drive: drive
                    )
                )
            }
        }
        return discovered.sorted { lhs, rhs in
            let nameOrder = lhs.drive.metadata.displayTitle.localizedStandardCompare(rhs.drive.metadata.displayTitle)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.accountHandle.localizedStandardCompare(rhs.accountHandle) == .orderedAscending
        }
    }

    // MARK: - Inspection

    struct CandidateSpaceInput: Sendable {
        let ref: SpaceRef
        let group: DiscoveredAtmosphereGroup?
        let driveLabel: String
    }

    nonisolated static func inspectCandidateSpaces(
        _ candidates: [CandidateSpaceInput],
        calls: any DriveV3Calls,
        accountDID: String,
        maxConcurrency: Int = discoveryMaxConcurrency
    ) async -> [DiscoveredTeamDriveSpace] {
        await mapConcurrently(candidates, maxConcurrency: maxConcurrency) { candidate in
            await inspectTeamDriveSpace(
                ref: candidate.ref,
                group: candidate.group,
                calls: calls,
                accountDID: accountDID,
                driveLabel: candidate.driveLabel
            )
        }
    }

    func inspectTeamDriveSpace(
        ref: SpaceRef,
        group: DiscoveredAtmosphereGroup?,
        calls: any DriveV3Calls,
        accountDID: String
    ) async -> DiscoveredTeamDriveSpace {
        let driveLabel = TeamDriveLocalStore.resolvedDisplayName(
            for: ref,
            accountDID: accountDID,
            userDefaults: userDefaults
        )
        return await Self.inspectTeamDriveSpace(
            ref: ref,
            group: group,
            calls: calls,
            accountDID: accountDID,
            driveLabel: driveLabel
        )
    }

    nonisolated static func inspectTeamDriveSpace(
        ref: SpaceRef,
        group: DiscoveredAtmosphereGroup?,
        calls: any DriveV3Calls,
        accountDID: String,
        driveLabel: String
    ) async -> DiscoveredTeamDriveSpace {
        let fallbackName = group?.displayName ?? ref.spaceDID
        do {
            let found = try await calls.getSpace(.init(space: ref))
            guard found.space == ref else {
                return DiscoveredTeamDriveSpace(
                    ref: ref,
                    groupDID: ref.spaceDID,
                    groupHandle: group?.handle,
                    groupDisplayName: fallbackName,
                    driveName: driveLabel,
                    roleGrants: [],
                    publicRead: false,
                    unlisted: true,
                    canWrite: false,
                    inspectionStatus: .policyInvalid(reason: "Space reference mismatch.")
                )
            }
            let summary = SpacePolicyHelper.summarizePolicy(found.policy)
            return makeDiscoveredSpace(
                ref: ref,
                group: group,
                summary: summary,
                accountDID: accountDID,
                driveLabel: driveLabel
            )
        } catch DriveError.wrongPolicy {
            return DiscoveredTeamDriveSpace(
                ref: ref,
                groupDID: ref.spaceDID,
                groupHandle: group?.handle,
                groupDisplayName: fallbackName,
                driveName: driveLabel,
                roleGrants: [],
                publicRead: false,
                unlisted: true,
                canWrite: false,
                inspectionStatus: .policyInvalid(reason: DriveError.wrongPolicy.localizedDescription)
            )
        } catch {
            return DiscoveredTeamDriveSpace(
                ref: ref,
                groupDID: ref.spaceDID,
                groupHandle: group?.handle,
                groupDisplayName: fallbackName,
                driveName: driveLabel,
                roleGrants: [],
                publicRead: false,
                unlisted: true,
                canWrite: false,
                inspectionStatus: .fetchFailed(message: DriveBrowser.describe(error))
            )
        }
    }

    nonisolated static func makeDiscoveredSpace(
        ref: SpaceRef,
        group: DiscoveredAtmosphereGroup?,
        summary: SpacePolicySummary,
        accountDID: String,
        driveLabel: String
    ) -> DiscoveredTeamDriveSpace {
        let fallbackName = group?.displayName ?? ref.spaceDID
        switch summary {
        case let .group(publicRead, unlisted, grants):
            let hasEffectiveGrant = !grants.isEmpty
                && grants.contains(where: { $0.read || $0.write || !$0.permissions.isEmpty })
            let status: TeamDriveInspectionStatus
            if publicRead {
                status = .policyInvalid(reason: "Public read access is not allowed for Team Shared Drives.")
            } else if !hasEffectiveGrant {
                status = .policyInvalid(reason: "Group policy has no active role grants.")
            } else {
                status = .valid
            }
            let canWrite = status.isValid
                ? effectiveCanWrite(
                    accountDID: accountDID,
                    spaceDID: ref.spaceDID,
                    memberRoles: group?.roles ?? [],
                    roleGrants: grants
                )
                : false
            return DiscoveredTeamDriveSpace(
                ref: ref,
                groupDID: ref.spaceDID,
                groupHandle: group?.handle,
                groupDisplayName: fallbackName,
                driveName: driveLabel,
                roleGrants: grants,
                publicRead: publicRead,
                unlisted: unlisted,
                canWrite: canWrite,
                inspectionStatus: status
            )
        default:
            return DiscoveredTeamDriveSpace(
                ref: ref,
                groupDID: ref.spaceDID,
                groupHandle: group?.handle,
                groupDisplayName: fallbackName,
                driveName: driveLabel,
                roleGrants: [],
                publicRead: false,
                unlisted: true,
                canWrite: false,
                inspectionStatus: .policyInvalid(reason: "Space is not governed by an Atmosphere Group policy (org.atgrp.policy).")
            )
        }
    }
}
