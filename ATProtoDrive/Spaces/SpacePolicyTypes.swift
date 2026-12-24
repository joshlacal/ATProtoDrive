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
    case `public` = "public"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .personal: return "Personal Space"
        case .memberList: return "Member List Policy"
        case .public: return "Public Policy"
        }
    }
    public var description: String {
        switch self {
        case .personal: return "Only your account can read and write records."
        case .memberList: return "Only authorized members can read and write records."
        case .public: return "Anyone can read and write records."
        }
    }
    public var appAccessSummary: String {
        switch self {
        case .personal: return "Owner account only"
        case .memberList, .public: return "All apps allowed (no allowedApps restriction)"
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
            return .other(container.typeIdentifier ?? "Custom Policy")
        }
    }
}
