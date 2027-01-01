import Foundation

public enum DriveSpaceURIRouteDestination: Hashable, Sendable {
    case teamDrives(spaceURI: String)
    case sharedDrive(shareURI: String)
    case myDrive
    case spacesDiagnostics(spaceURI: String)

    public var accountDestination: AccountDestination {
        switch self {
        case .teamDrives:
            .teamDrives
        case .sharedDrive:
            .sharedDrive
        case .myDrive:
            .drive
        case .spacesDiagnostics:
            .spaces
        }
    }

    public var isDriveDestination: Bool {
        switch self {
        case .teamDrives, .sharedDrive, .myDrive:
            true
        case .spacesDiagnostics:
            false
        }
    }
}

public struct DriveSpaceURIRoute: Hashable, Sendable {
    public let canonicalURI: String
    public let spaceType: String
    public let skey: String
    public let authorityDID: String
    public let destination: DriveSpaceURIRouteDestination

    public init(
        canonicalURI: String,
        spaceType: String,
        skey: String,
        authorityDID: String,
        destination: DriveSpaceURIRouteDestination
    ) {
        self.canonicalURI = canonicalURI
        self.spaceType = spaceType
        self.skey = skey
        self.authorityDID = authorityDID
        self.destination = destination
    }

    public var actionTitle: String {
        switch destination {
        case .teamDrives:
            "Open Team Drive · \(skey)"
        case .sharedDrive:
            spaceType == DriveSharedFolder.spaceType
                ? "Open Shared Folder · \(skey)"
                : "Open Shared Copy · \(skey)"
        case .myDrive:
            "Open My Drive · \(skey)"
        case .spacesDiagnostics:
            "Open Space · \(skey)"
        }
    }

    public var destinationLabel: String {
        switch destination {
        case .teamDrives:
            "Team Drives"
        case .sharedDrive:
            "Shared with Me"
        case .myDrive:
            "My Drive"
        case .spacesDiagnostics:
            "Spaces"
        }
    }

    public var symbolName: String {
        switch destination {
        case .teamDrives:
            "person.3.fill"
        case .sharedDrive:
            "folder.badge.person.crop"
        case .myDrive:
            "externaldrive.fill"
        case .spacesDiagnostics:
            "square.stack.3d.up.fill"
        }
    }

    public func browserPath(for accountDID: String) -> BrowserPath {
        var path = BrowserPath(
            source: .account(did: accountDID, destination: destination.accountDestination)
        )
        switch destination {
        case .teamDrives(let spaceURI):
            path.driveTeamSpaceURI = spaceURI
        case .sharedDrive(let shareURI):
            path.driveShareURI = shareURI
        case .myDrive, .spacesDiagnostics:
            break
        }
        return path
    }
}

/// Shared Space URI router dispatching Drive-backing Space types directly to their
/// owning Drive workspaces while preserving `.spaces` diagnostics routing for all
/// other Space types or explicit diagnostics inspection.
public enum DriveSpaceURIRouter {
    public static let legacySwanDriveSpaceType = "space.swan.drive"

    public static func resolve(
        spaceType: String,
        canonicalURI: String,
        authorityDID: String,
        skey: String
    ) -> DriveSpaceURIRoute {
        let destination: DriveSpaceURIRouteDestination
        switch spaceType {
        case DriveV3GroupHost.teamDriveSpaceType:
            destination = .teamDrives(spaceURI: canonicalURI)
        case SpaceDriveStorage.shareType, DriveSharedFolder.spaceType:
            destination = .sharedDrive(shareURI: canonicalURI)
        case SpaceDriveStorage.personalType, legacySwanDriveSpaceType:
            destination = .myDrive
        default:
            destination = .spacesDiagnostics(spaceURI: canonicalURI)
        }
        return DriveSpaceURIRoute(
            canonicalURI: canonicalURI,
            spaceType: spaceType,
            skey: skey,
            authorityDID: authorityDID,
            destination: destination
        )
    }

    public static func resolve(_ reference: SpaceURIReference) -> DriveSpaceURIRoute {
        resolve(
            spaceType: reference.spaceType,
            canonicalURI: reference.canonicalURI,
            authorityDID: reference.authorityDID,
            skey: reference.skey
        )
    }

    public static func resolve(_ space: SpaceItem) -> DriveSpaceURIRoute {
        resolve(
            spaceType: space.spaceType,
            canonicalURI: space.ref.uriString(),
            authorityDID: space.authorityDID,
            skey: space.skey
        )
    }

    @MainActor
    public static func apply(
        _ route: DriveSpaceURIRoute,
        accountDID: String,
        to session: BrowserSession,
        forceDiagnostics: Bool = false
    ) {
        if forceDiagnostics || !route.destination.isDriveDestination {
            session.pendingOpenSpaceURI = route.canonicalURI
            session.selectSource(.account(did: accountDID, destination: .spaces))
            return
        }
        session.pendingOpenSpaceURI = nil
        session.navigate(to: route.browserPath(for: accountDID))
    }
}
