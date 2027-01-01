import Foundation
import Petrel

public struct SpaceMemberEntry: Identifiable, Hashable, Sendable {
    public var id: String { did }
    public let did: String
    public let read: Bool
    public let write: Bool

    public init(did: String, read: Bool = true, write: Bool = true) {
        self.did = did
        self.read = read
        self.write = write
    }
}

public struct SpaceGroupRoleGrant: Equatable, Hashable, Codable, Sendable {
    public let role: String
    public let read: Bool
    public let write: Bool
    public let permissions: [String]

    public init(
        role: String,
        read: Bool = false,
        write: Bool = false,
        permissions: [String] = []
    ) {
        self.role = role
        self.read = read
        self.write = write
        self.permissions = permissions
    }
}

public enum SpacePolicySummary: Equatable, Hashable, Sendable {
    case personal
    case memberList(
        publicRead: Bool,
        publicWrite: Bool,
        allowedApps: [String],
        publishPolicy: Bool,
        publishMembers: Bool
    )
    case managed(managingApp: String, publishPolicy: Bool)
    case group(
        publicRead: Bool,
        unlisted: Bool,
        grants: [SpaceGroupRoleGrant]
    )
    case other(String)

    public var title: String {
        switch self {
        case .personal:
            return "Personal Space"
        case let .memberList(publicRead, publicWrite, _, _, _):
            if publicRead && publicWrite {
                return "Member Space (Public Read & Write)"
            } else if publicRead {
                return "Member Space (Public Read)"
            } else if publicWrite {
                return "Member Space (Public Write)"
            }
            return "Member Space"
        case .managed:
            return "Managed Space"
        case let .group(publicRead, _, _):
            return publicRead ? "Group Space (Public Read)" : "Group Space"
        case let .other(name):
            return name
        }
    }

    public var allowedApps: [String] {
        switch self {
        case let .memberList(_, _, apps, _, _):
            return apps
        default:
            return []
        }
    }
}

public enum SpacePolicyOption: String, CaseIterable, Identifiable, Sendable {
    case personal = "personal"
    case memberList = "memberList"
    case publicRead = "publicRead"
    case `public` = "public"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .personal: return "Personal Space"
        case .memberList: return "Member List Policy"
        case .publicRead: return "Public Read-Only Policy"
        case .public: return "Public Policy"
        }
    }
    public var description: String {
        switch self {
        case .personal: return "Only your account can read and write records."
        case .memberList: return "Only authorized members can read and write records."
        case .publicRead: return "Anyone can read encrypted records; only your account can write."
        case .public: return "Anyone can read and write records."
        }
    }
    public var appAccessSummary: String {
        switch self {
        case .personal: return "Owner account only"
        case .memberList, .publicRead, .public: return "All apps allowed (no allowedApps restriction)"
        }
    }
}

public enum SpacePolicyHelper {
    /// Summarizes a `com.atproto.space.getSpace` policy union for UI and background sync validation.
    nonisolated public static func summarizePolicy(
        _ policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion
    ) -> SpacePolicySummary {
        switch policy {
        case .comAtprotoPersonalspacePolicy:
            return .personal
        case let .comAtprotoMemberspacePolicy(memberPolicy):
            return .memberList(
                publicRead: memberPolicy.publicRead == true,
                publicWrite: memberPolicy.publicWrite == true,
                allowedApps: memberPolicy.allowedApps?.map(\.description) ?? [],
                publishPolicy: memberPolicy.publishPolicy == true,
                publishMembers: memberPolicy.publishMembers == true
            )
        case let .comAtprotoManagedspacePolicy(managedPolicy):
            return .managed(
                managingApp: managedPolicy.managingApp,
                publishPolicy: managedPolicy.publishPolicy == true
            )
        case let .unexpected(container):
            if let groupPolicy = parseGroupPolicy(container) {
                return groupPolicy
            }
            return .other(container.typeIdentifier ?? "Custom Policy")
        }
    }

    /// Strictly parses an `org.atgrp.policy` object from an unknown policy union case.
    /// Fails closed (returns `nil`) if any required field is missing, malformed, or out of schema bounds.
    nonisolated public static func parseGroupPolicy(
        _ container: ATProtocolUnknown
    ) -> SpacePolicySummary? {
        guard container.typeIdentifier == "org.atgrp.policy",
              let data = try? container.toData(),
              case let .object(fields) = data,
              fields["$type"]?.stringValue == "org.atgrp.policy"
        else {
            return nil
        }

        let publicRead: Bool
        if let rawPublicRead = fields["publicRead"] {
            guard let parsed = rawPublicRead.boolValue else { return nil }
            publicRead = parsed
        } else {
            publicRead = false
        }

        let unlisted: Bool
        if let rawUnlisted = fields["unlisted"] {
            guard let parsed = rawUnlisted.boolValue else { return nil }
            unlisted = parsed
        } else {
            unlisted = false
        }

        guard let rawGrants = fields["grants"]?.arrayValue, rawGrants.count <= 100 else {
            return nil
        }

        var grants: [SpaceGroupRoleGrant] = []
        grants.reserveCapacity(rawGrants.count)
        var seenRoles: Set<String> = []

        for entry in rawGrants {
            guard case let .object(grantFields) = entry,
                  let role = grantFields["role"]?.stringValue,
                  !role.isEmpty,
                  seenRoles.insert(role).inserted
            else {
                return nil
            }

            let read: Bool
            if let rawRead = grantFields["read"] {
                guard let parsed = rawRead.boolValue else { return nil }
                read = parsed
            } else {
                read = false
            }

            let write: Bool
            if let rawWrite = grantFields["write"] {
                guard let parsed = rawWrite.boolValue else { return nil }
                write = parsed
            } else {
                write = false
            }

            let permissions: [String]
            if let rawPerms = grantFields["permissions"] {
                guard let permArray = rawPerms.arrayValue, permArray.count <= 100 else {
                    return nil
                }
                var parsedPerms: [String] = []
                parsedPerms.reserveCapacity(permArray.count)
                for item in permArray {
                    guard let perm = item.stringValue, !perm.isEmpty, perm.utf8.count <= 2000 else {
                        return nil
                    }
                    parsedPerms.append(perm)
                }
                permissions = parsedPerms
            } else {
                permissions = []
            }

            grants.append(SpaceGroupRoleGrant(
                role: role,
                read: read,
                write: write,
                permissions: permissions
            ))
        }

        return .group(publicRead: publicRead, unlisted: unlisted, grants: grants)
    }
}

public enum AllowedAppsTokenValidationResult: Equatable, Sendable {
    case valid([String])
    case invalidURI(String)
}

public enum AllowedAppsTokenValidator {
    /// Parses one or more comma- or newline-separated URIs, validates each with `URI.isValidURI(_:)`,
    /// and merges them into `existing` while deduplicating and preserving order.
    nonisolated public static func merge(
        input: String,
        into existing: [String]
    ) -> AllowedAppsTokenValidationResult {
        let separators = CharacterSet(charactersIn: ",\n\r")
        let pieces = input
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for candidate in pieces {
            if !URI.isValidURI(candidate) {
                return .invalidURI(candidate)
            }
        }

        var seen = Set<String>()
        var merged: [String] = []
        for uri in existing + pieces {
            let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                merged.append(trimmed)
            }
        }
        return .valid(merged)
    }

    /// Returns `true` when `apps` is non-empty and omits both ATProtoDrive OAuth client IDs.
    nonisolated public static func omitsATProtoDriveClient(in apps: [String]) -> Bool {
        guard !apps.isEmpty else { return false }
        return !apps.contains(DriveOAuthConfiguration.cabClientId) && !apps.contains(DriveOAuthConfiguration.publicClientId)
    }
}
