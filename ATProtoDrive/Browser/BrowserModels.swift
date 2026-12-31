import Foundation

public enum BrowserPreferences {
    public static let showDeveloperToolsKey = "ATProtoDrive.showDeveloperTools"
}

public enum AccountDestination: String, CaseIterable, Hashable, Sendable, Codable {
    case drive, driveRecent, driveStarred, driveTrash
    case sharedDrive, teamDrives, overview, publicRecords, publicBlobs, spaces
    case privateAppState, backups, activity, serverAndAccount

    /// Destinations shown under each connected account in the sidebar and Go to Location picker.
    /// Legacy `.backups` and `.activity` remain in `AccountDestination` for Codable restoration
    /// and are routed to the global Backups & Recovery hub and global Activity view.
    public static var sidebarCases: [AccountDestination] {
        allCases.filter { $0 != .backups && $0 != .activity }
    }
}

public enum BrowserRecoverySection: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case encryptedArchives = "Encrypted Archives"
    case repositorySnapshots = "Repository Snapshots"

    public var id: String { rawValue }
}

public enum BrowserActivityAccountFilter: Hashable, Sendable {
    case allAccounts
    case localOnly
    case account(String)
}

extension DriveSection {
    var accountDestination: AccountDestination {
        switch self {
        case .files: .drive
        case .recent: .driveRecent
        case .starred: .driveStarred
        case .trash: .driveTrash
        }
    }

    func accountSource(for did: String) -> BrowserSource {
        .account(did: did, destination: accountDestination)
    }
}

public enum GlobalDestination: String, Hashable, Sendable, Codable {
    case localDrive, localRecent, localStarred, localTrash, recovery, localActivity, finderSync
    case openPublicRepository, openSpace, addAccount
}

public enum BrowserSource: Hashable, Sendable, Codable {
    case account(did: String, destination: AccountDestination)
    case openedPublicRepository(did: String)
    case global(GlobalDestination)

    public struct LegacyMigration: Hashable, Sendable {
        public let source: BrowserSource
        public let recoverySection: BrowserRecoverySection?
        public let accountDID: String?
    }

    /// Maps legacy per-account `.backups` and `.activity` routes to their consolidated global destinations.
    public var legacyMigration: LegacyMigration? {
        switch self {
        case .account(let did, .backups):
            return LegacyMigration(source: .global(.recovery), recoverySection: .repositorySnapshots, accountDID: did)
        case .account(let did, .activity):
            return LegacyMigration(source: .global(.localActivity), recoverySection: nil, accountDID: did)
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

    var accountDriveDID: String? {
        switch self {
        case .account(let did, .drive), .account(let did, .driveRecent),
             .account(let did, .driveStarred), .account(let did, .driveTrash):
            return did
        default:
            return nil
        }
    }

    var isDrive: Bool {
        switch self {
        case .account(_, .drive), .account(_, .driveRecent), .account(_, .driveStarred), .account(_, .driveTrash),
             .account(_, .sharedDrive), .account(_, .teamDrives), .global(.localDrive), .global(.localRecent),
             .global(.localStarred), .global(.localTrash): true
        default: false
        }
    }

    /// Destinations hidden from the sidebar and menus unless Developer Tools is enabled.
    /// Team Drives stays visible in standard mode alongside My Drive and Shared with Me.
    public var isDeveloperToolDestination: Bool {
        switch self {
        case .openedPublicRepository:
            return true
        case .account(_, let destination):
            switch destination {
            case .drive, .driveRecent, .driveStarred, .driveTrash,
                 .sharedDrive, .teamDrives, .backups, .activity, .serverAndAccount:
                return false
            case .overview, .publicRecords, .publicBlobs, .spaces, .privateAppState:
                return true
            }
        case .global(let destination):
            switch destination {
            case .openPublicRepository, .openSpace:
                return true
            case .localDrive, .localRecent, .localStarred, .localTrash, .recovery, .localActivity, .finderSync, .addAccount:
                return false
            }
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

public enum DriveSettingsTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case general
    case finder
    case accounts

    public var id: Self { self }

    public var title: String {
        switch self {
        case .general: "General"
        case .finder: "Finder & Sync"
        case .accounts: "Accounts"
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .finder: "externaldrive.badge.icloud"
        case .accounts: "person.crop.circle"
        }
    }
}

public struct DriveDeepLinkTarget: Equatable, Hashable, Sendable {
    public var domainID: String?
    public var accountDID: String?
    public var teamSpaceURI: String?

    public init(domainID: String? = nil, accountDID: String? = nil, teamSpaceURI: String? = nil) {
        self.domainID = domainID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.accountDID = accountDID?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
        self.teamSpaceURI = teamSpaceURI?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil
    }

    public var isEmpty: Bool {
        domainID == nil && accountDID == nil && teamSpaceURI == nil
    }
}

/// Typed deep-link router for `atprotodrive://` and `blue.catbird.atprotodrive://` URLs.
/// Preserves OAuth callbacks (`blue.catbird.atprotodrive:/callback`) and leaves `/share`
/// untouched for share-link handling.
public enum DriveDeepLinkRoute: Equatable, Hashable, Sendable {
    public static let primaryScheme = "atprotodrive"
    public static let bundleScheme = "blue.catbird.atprotodrive"
    private static let validSections: Set<String> = ["files", "recent", "starred", "trash"]

    case open
    case reveal(target: DriveDeepLinkTarget, folderID: UUID?, itemID: UUID?, section: String?)
    case conflicts(target: DriveDeepLinkTarget, itemID: UUID?)
    case unlock(target: DriveDeepLinkTarget)
    case sync(target: DriveDeepLinkTarget)
    case reconnect(accountDID: String?)
    case settings(tab: DriveSettingsTab, accountDID: String?)
    case finderSync(domainID: String?, connectAccount: Bool)
    case backups(accountDID: String?)
    case activity(accountDID: String?)

    public static func isSupportedScheme(_ scheme: String?) -> Bool {
        guard let lower = scheme?.lowercased() else { return false }
        return lower == primaryScheme || lower == bundleScheme
    }

    public static func parse(_ url: URL) -> DriveDeepLinkRoute? {
        guard isSupportedScheme(url.scheme),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        let schemeLower = url.scheme?.lowercased() ?? ""
        let hostLower = components.host?.lowercased().nonEmptyOrNil
        let pathParts = components.path
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        let query = Self.queryDictionary(from: components.queryItems)

        // Never intercept OAuth callbacks (`blue.catbird.atprotodrive:/callback?...`)
        // or share-copy links (`blue.catbird.atprotodrive://share/...`).
        if schemeLower == bundleScheme {
            if hostLower == "callback" || pathParts.first?.lowercased() == "callback" {
                return nil
            }
            if hostLower == nil, query["code"] != nil, query["state"] != nil {
                return nil
            }
        }
        if hostLower == "share" || pathParts.first?.lowercased() == "share" {
            return nil
        }

        let action: String
        let remainingPath: [String]
        if let hostLower {
            action = hostLower
            remainingPath = pathParts
        } else if let first = pathParts.first?.lowercased() {
            action = first
            remainingPath = Array(pathParts.dropFirst())
        } else {
            return .open
        }

        let target = DriveDeepLinkTarget(
            domainID: query["domain"] ?? remainingPath.first?.nonEmptyOrNil,
            accountDID: query["account"] ?? query["did"],
            teamSpaceURI: query["team"] ?? query["space"]
        )
        let explicitTarget = DriveDeepLinkTarget(
            domainID: query["domain"],
            accountDID: query["account"] ?? query["did"],
            teamSpaceURI: query["team"] ?? query["space"]
        )

        switch action {
        case "open":
            return .open
        case "reveal":
            let pathItemUUID = remainingPath.count >= 2 ? UUID(uuidString: remainingPath[1]) : nil
            let folderID = query["folder"].flatMap(UUID.init(uuidString:))
            let itemID = query["item"].flatMap(UUID.init(uuidString:)) ?? pathItemUUID
            let normalizedSection = query["section"]?.lowercased()
            let section = normalizedSection.flatMap { validSections.contains($0) ? $0 : nil }
            let revealTarget = DriveDeepLinkTarget(
                domainID: query["domain"] ?? (remainingPath.first?.nonEmptyOrNil),
                accountDID: query["account"] ?? query["did"],
                teamSpaceURI: query["team"] ?? query["space"]
            )
            return .reveal(target: revealTarget, folderID: folderID, itemID: itemID, section: section)
        case "conflicts":
            let itemID = query["item"].flatMap(UUID.init(uuidString:))
            return .conflicts(target: target, itemID: itemID)
        case "unlock":
            return .unlock(target: target)
        case "sync":
            return .sync(target: target)
        case "reconnect":
            return .reconnect(accountDID: explicitTarget.accountDID ?? remainingPath.first?.nonEmptyOrNil)
        case "finder":
            return .settings(tab: .finder, accountDID: explicitTarget.accountDID)
        case "finder-sync":
            let connect = query["connect"]?.lowercased()
            let showConnect = connect == "1" || connect == "true" || connect == "yes"
            return .finderSync(
                domainID: explicitTarget.domainID ?? remainingPath.first?.nonEmptyOrNil,
                connectAccount: showConnect
            )
        case "settings", "preferences":
            let rawTab = (query["tab"] ?? remainingPath.first)?.lowercased()
            let tab = rawTab.flatMap(DriveSettingsTab.init(rawValue:)) ?? .general
            return .settings(tab: tab, accountDID: explicitTarget.accountDID)
        case "backups", "recovery":
            return .backups(accountDID: explicitTarget.accountDID)
        case "activity":
            return .activity(accountDID: explicitTarget.accountDID)
        default:
            return nil
        }
    }

    public func url(scheme: String = DriveDeepLinkRoute.primaryScheme) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        var items: [URLQueryItem] = []

        func appendTarget(_ target: DriveDeepLinkTarget) {
            if let domainID = target.domainID { items.append(URLQueryItem(name: "domain", value: domainID)) }
            if let accountDID = target.accountDID { items.append(URLQueryItem(name: "account", value: accountDID)) }
            if let teamSpaceURI = target.teamSpaceURI { items.append(URLQueryItem(name: "team", value: teamSpaceURI)) }
        }

        switch self {
        case .open:
            components.host = "open"
        case .reveal(let target, let folderID, let itemID, let section):
            components.host = "reveal"
            appendTarget(target)
            if let folderID { items.append(URLQueryItem(name: "folder", value: folderID.uuidString.lowercased())) }
            if let itemID { items.append(URLQueryItem(name: "item", value: itemID.uuidString.lowercased())) }
            if let section, Self.validSections.contains(section.lowercased()) {
                items.append(URLQueryItem(name: "section", value: section.lowercased()))
            }
        case .conflicts(let target, let itemID):
            components.host = "conflicts"
            appendTarget(target)
            if let itemID { items.append(URLQueryItem(name: "item", value: itemID.uuidString.lowercased())) }
        case .unlock(let target):
            components.host = "unlock"
            appendTarget(target)
        case .sync(let target):
            components.host = "sync"
            appendTarget(target)
        case .reconnect(let accountDID):
            components.host = "reconnect"
            if let accountDID = accountDID?.nonEmptyOrNil {
                items.append(URLQueryItem(name: "account", value: accountDID))
            }
        case .settings(let tab, let accountDID):
            components.host = "settings"
            components.path = "/\(tab.rawValue)"
            if let accountDID = accountDID?.nonEmptyOrNil {
                items.append(URLQueryItem(name: "account", value: accountDID))
            }
        case .finderSync(let domainID, let connectAccount):
            components.host = "finder-sync"
            if let domainID = domainID?.nonEmptyOrNil {
                items.append(URLQueryItem(name: "domain", value: domainID))
            }
            if connectAccount {
                items.append(URLQueryItem(name: "connect", value: "1"))
            }
        case .backups(let accountDID):
            components.host = "backups"
            if let accountDID = accountDID?.nonEmptyOrNil {
                items.append(URLQueryItem(name: "account", value: accountDID))
            }
        case .activity(let accountDID):
            components.host = "activity"
            if let accountDID = accountDID?.nonEmptyOrNil {
                items.append(URLQueryItem(name: "account", value: accountDID))
            }
        }

        if !items.isEmpty {
            components.queryItems = items
        }
        return components.url
    }

    private static func queryDictionary(from items: [URLQueryItem]?) -> [String: String] {
        guard let items else { return [:] }
        var dict: [String: String] = [:]
        for item in items {
            let key = item.name.lowercased()
            if dict[key] == nil, let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyOrNil {
                dict[key] = value
            }
        }
        return dict
    }
}

public struct DriveWindowChromeTitle: Equatable, Sendable {
    public let title: String
    public let subtitle: String

    public static func resolve(
        location: String,
        baseSubtitle: String,
        sectionTitle: String?,
        folderName: String?,
        ancestorNames: [String]
    ) -> DriveWindowChromeTitle {
        if let folderName = folderName?.nonEmptyOrNil {
            let trail = ([location] + ancestorNames.filter { !$0.isEmpty }).joined(separator: " › ")
            return DriveWindowChromeTitle(title: folderName, subtitle: trail)
        }
        if let sectionTitle = sectionTitle?.nonEmptyOrNil {
            return DriveWindowChromeTitle(title: location, subtitle: "\(baseSubtitle) · \(sectionTitle)")
        }
        return DriveWindowChromeTitle(title: location, subtitle: baseSubtitle)
    }
}

private extension String {
    var nonEmptyOrNil: String? {
        isEmpty ? nil : self
    }
}
