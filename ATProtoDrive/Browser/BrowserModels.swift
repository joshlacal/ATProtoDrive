import Foundation

public enum AccountDestination: String, CaseIterable, Hashable, Sendable, Codable {
    case drive, sharedDrive, teamDrives, overview, publicRecords, publicBlobs, spaces
    case privateAppState, backups, activity, serverAndAccount

    /// Destinations shown under each connected account in the sidebar and Go to Location picker.
    /// Legacy `.backups` and `.activity` remain in `AccountDestination` for Codable restoration
    /// and are routed to the global Backups & Recovery hub and global Activity view.
    public static var sidebarCases: [AccountDestination] {
        allCases.filter { $0 != .backups && $0 != .activity }
    }
}

public enum RecoveryHubTab: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case encryptedArchives = "Encrypted Archives"
    case repositorySnapshots = "Repository Snapshots"

    public var id: String { rawValue }
}

public enum GlobalDestination: String, Hashable, Sendable, Codable {
    case localDrive, localRecent, localStarred, localTrash, recovery, localActivity
    case openPublicRepository, openSpace, addAccount
}

public enum BrowserSource: Hashable, Sendable, Codable {
    case account(did: String, destination: AccountDestination)
    case openedPublicRepository(did: String)
    case global(GlobalDestination)

    public struct LegacyMigration: Hashable, Sendable {
        public let source: BrowserSource
        public let recoveryTab: RecoveryHubTab?
        public let accountDID: String?
    }

    /// Maps legacy per-account `.backups` and `.activity` routes to their consolidated global destinations.
    public var legacyMigration: LegacyMigration? {
        switch self {
        case .account(let did, .backups):
            return LegacyMigration(source: .global(.recovery), recoveryTab: .repositorySnapshots, accountDID: did)
        case .account(let did, .activity):
            return LegacyMigration(source: .global(.localActivity), recoveryTab: nil, accountDID: did)
        default:
            return nil
        }
    }

    public var canonicalized: BrowserSource {
        legacyMigration?.source ?? self
    }

    var isLocalDrive: Bool {
        if case .global = self { return isDrive }
        return false
    }

    var isDrive: Bool {
        switch self {
        case .account(_, .drive), .account(_, .sharedDrive), .account(_, .teamDrives), .global(.localDrive), .global(.localRecent),
             .global(.localStarred), .global(.localTrash): true
        default: false
        }
    }

    public var stableID: String {
        switch self {
        case .account(let did, let destination):
            return "account|\(did)|\(destination.rawValue)"
        case .openedPublicRepository(let did):
            return "public|\(did)"
        case .global(let destination):
            return "global|\(destination.rawValue)"
        }
    }
}

public struct OpenedRepositorySummary: Identifiable, Hashable, Codable, Sendable {
    public var id: String {
        "\(did)|source|\(sourceAccountDID ?? "anonymous")"
    }
    public let did: String
    public let handle: String?
    public let pdsURL: URL
    public let sourceAccountDID: String?
    public let lastOpenedAt: Date

    public init(
        did: String,
        handle: String? = nil,
        pdsURL: URL,
        sourceAccountDID: String? = nil,
        lastOpenedAt: Date = Date()
    ) {
        self.did = did
        self.handle = handle
        self.pdsURL = pdsURL
        self.sourceAccountDID = sourceAccountDID
        self.lastOpenedAt = lastOpenedAt
    }
}

public enum RepositoryBrowserDestination: String, Hashable, Sendable, Codable {
    case records, files
}

public struct BrowserPath: Hashable, Sendable, Codable {
    public let source: BrowserSource
    public var components: [ResourceReference]
    public var repositoryDestination: RepositoryBrowserDestination
    var driveFolder: UUID?
    var driveSelection: UUID?
    var driveSection: String?
    var driveShareURI: String?
    var driveTeamSpaceURI: String?

    public init(
        source: BrowserSource,
        components: [ResourceReference] = [],
        repositoryDestination: RepositoryBrowserDestination = .records
    ) {
        self.source = source
        self.components = components
        self.repositoryDestination = repositoryDestination
    }

    /// Returns a path whose source has been migrated from any legacy per-account Backups or Activity route.
    public var canonicalized: BrowserPath {
        guard let migration = source.legacyMigration else { return self }
        var copy = BrowserPath(
            source: migration.source,
            components: components,
            repositoryDestination: repositoryDestination
        )
        copy.driveFolder = driveFolder
        copy.driveSelection = driveSelection
        copy.driveSection = driveSection
        copy.driveShareURI = driveShareURI
        copy.driveTeamSpaceURI = driveTeamSpaceURI
        return copy
    }
}

public struct BrowserItem: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable { case repository, collection, record, blob, utility }
    public let id: String
    public let title: String
    public let subtitle: String?
    public let symbolName: String
    public let kind: Kind
    public let reference: ResourceReference?
    public let accessClassification: AccessClassification?

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        kind: Kind,
        reference: ResourceReference? = nil,
        accessClassification: AccessClassification? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.kind = kind
        self.reference = reference
        self.accessClassification = accessClassification
    }
}

public struct BrowserSort: Hashable, Sendable, Codable {
    public var field: String
    public var ascending: Bool

    public init(field: String = "title", ascending: Bool = true) {
        self.field = field
        self.ascending = ascending
    }
}
