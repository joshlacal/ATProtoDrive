import CoreFoundation
import Darwin
import Foundation
#if canImport(FileProvider)
import FileProvider
#endif

/// Non-secret account descriptor mirrored from `AccountStore` so the File Provider
/// extension and background sync agent can reconstruct pinned `ATProtoClient` instances.
public struct DrivePersistedAccountRecord: Codable, Equatable, Hashable, Sendable {
    public let id: String       // DID
    public let handle: String
    public let authMode: String // "cab" or "publicOAuth"

    public init(id: String, handle: String, authMode: String) {
        self.id = id
        self.handle = handle
        self.authMode = authMode
    }
}

/// Non-secret Team Shared Drive descriptor persisted for Finder File Provider mounting
/// and background synchronization. Keys and recovery codes are never stored here.
public struct DrivePersistedTeamDriveRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let spaceURI: String
    public let groupDID: String
    public let accountDID: String
    public let displayName: String

    public var id: String { spaceURI }

    public init(spaceURI: String, groupDID: String, accountDID: String, displayName: String) {
        self.spaceURI = spaceURI
        self.groupDID = groupDID
        self.accountDID = accountDID
        self.displayName = displayName
    }
}

public struct DriveFinderConfig: Codable, Equatable, Sendable {
    public var enabledAccountDIDs: Set<String> = []
    public var accountHandles: [String: String] = [:]
    public var enabledTeamDrives: [DrivePersistedTeamDriveRecord] = []
    public var localDriveEnabled: Bool = false
    public var backgroundSyncEnabled: Bool = true
    public var showMenuBarExtra: Bool = true
    public var syncPaused: Bool = false
    public var pollIntervalSeconds: Int = 60
    public var pausedAccountDIDs: Set<String> = []

    public init(
        enabledAccountDIDs: Set<String> = [],
        accountHandles: [String: String] = [:],
        enabledTeamDrives: [DrivePersistedTeamDriveRecord] = [],
        localDriveEnabled: Bool = false,
        backgroundSyncEnabled: Bool = true,
        showMenuBarExtra: Bool = true,
        syncPaused: Bool = false,
        pollIntervalSeconds: Int = 60,
        pausedAccountDIDs: Set<String> = []
    ) {
        self.enabledAccountDIDs = enabledAccountDIDs
        self.accountHandles = accountHandles
        self.enabledTeamDrives = enabledTeamDrives
        self.localDriveEnabled = localDriveEnabled
        self.backgroundSyncEnabled = backgroundSyncEnabled
        self.showMenuBarExtra = showMenuBarExtra
        self.syncPaused = syncPaused
        self.pollIntervalSeconds = pollIntervalSeconds
        self.pausedAccountDIDs = pausedAccountDIDs
    }

    private enum CodingKeys: String, CodingKey {
        case enabledAccountDIDs
        case accountHandles
        case enabledTeamDrives
        case localDriveEnabled
        case backgroundSyncEnabled
        case showMenuBarExtra
        case syncPaused
        case pollIntervalSeconds
        case pausedAccountDIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabledAccountDIDs = try container.decodeIfPresent(Set<String>.self, forKey: .enabledAccountDIDs) ?? []
        accountHandles = try container.decodeIfPresent([String: String].self, forKey: .accountHandles) ?? [:]
        enabledTeamDrives = try container.decodeIfPresent([DrivePersistedTeamDriveRecord].self, forKey: .enabledTeamDrives) ?? []
        localDriveEnabled = try container.decodeIfPresent(Bool.self, forKey: .localDriveEnabled) ?? false
        backgroundSyncEnabled = try container.decodeIfPresent(Bool.self, forKey: .backgroundSyncEnabled) ?? true
        showMenuBarExtra = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarExtra) ?? true
        syncPaused = try container.decodeIfPresent(Bool.self, forKey: .syncPaused) ?? false
        pollIntervalSeconds = try container.decodeIfPresent(Int.self, forKey: .pollIntervalSeconds) ?? 60
        pausedAccountDIDs = try container.decodeIfPresent(Set<String>.self, forKey: .pausedAccountDIDs) ?? []
    }

    public func isPaused(accountDID: String?) -> Bool {
        if syncPaused { return true }
        if let accountDID {
            return pausedAccountDIDs.contains(accountDID)
        }
        return false
    }

    public var clampedPollIntervalSeconds: Int {
        min(max(pollIntervalSeconds, 15), 3600)
    }

    public mutating func sanitize() {
        pollIntervalSeconds = clampedPollIntervalSeconds
    }
}

public enum DriveTransferDirection: String, Codable, Equatable, Hashable, Sendable {
    case upload
    case download
}

public enum DriveTransferItemState: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case transferring
    case synced
    case conflict
    case failed
}

public struct DriveDomainTransferItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let itemID: UUID?
    public let filename: String
    public let relativePath: String
    public let direction: DriveTransferDirection
    public let byteSize: Int64
    public var state: DriveTransferItemState
    public var errorMessage: String?
    public var updatedAt: Date

    public init(
        id: String? = nil,
        itemID: UUID? = nil,
        filename: String,
        relativePath: String,
        direction: DriveTransferDirection = .upload,
        byteSize: Int64 = 0,
        state: DriveTransferItemState = .pending,
        errorMessage: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id ?? itemID?.uuidString.lowercased() ?? relativePath
        self.itemID = itemID
        self.filename = filename
        self.relativePath = relativePath
        self.direction = direction
        self.byteSize = max(0, byteSize)
        self.state = state
        self.errorMessage = errorMessage
        self.updatedAt = updatedAt
    }
}

public enum DriveSyncHealthState: String, Codable, Equatable, Sendable {
    case upToDate
    case syncing
    case pendingUpload
    case offline
    case conflict
    case vaultLocked
    case authRequired
    /// The server takes no more requests for now.
    case limited
    case paused
    case error

    public var displayLabel: String {
        switch self {
        case .upToDate: "Up to date"
        case .syncing: "Syncing"
        case .pendingUpload: "Changes pending"
        case .offline: "Offline"
        case .conflict: "Needs attention"
        case .vaultLocked: "Unlock required"
        case .authRequired: "Sign in required"
        case .limited: "Waiting for server"
        case .paused: "Paused"
        case .error: "Sync error"
        }
    }

    public var systemImage: String {
        switch self {
        case .upToDate: "checkmark.icloud"
        case .syncing: "arrow.triangle.2.circlepath.icloud"
        case .pendingUpload: "icloud.and.arrow.up"
        case .offline: "icloud.slash"
        case .conflict: "exclamationmark.icloud"
        case .vaultLocked: "lock.icloud"
        case .authRequired: "person.crop.circle.badge.exclamationmark"
        case .limited: "hourglass"
        case .paused: "pause.circle"
        case .error: "exclamationmark.triangle"
        }
    }
}

public struct DriveDomainSyncStatus: Codable, Equatable, Identifiable, Sendable {
    public static let maxSerializedTransferItems = 25

    public var id: String { domainID }
    public let domainID: String
    public let accountDID: String?
    public let displayName: String
    public var state: DriveSyncHealthState
    public var lastCheckedAt: Date?
    public var lastSyncedAt: Date?
    public var pendingChangesCount: Int
    public var remoteRevision: Int?
    public var localGeneration: Int?
    public var lastError: String?
    /// When the server takes requests again, while `state` is `limited`.
    public var resumesAt: Date?
    public var updatedAt: Date
    public var transferItems: [DriveDomainTransferItem]

    public init(
        domainID: String,
        accountDID: String?,
        displayName: String,
        state: DriveSyncHealthState = .upToDate,
        lastCheckedAt: Date? = nil,
        lastSyncedAt: Date? = nil,
        pendingChangesCount: Int = 0,
        remoteRevision: Int? = nil,
        localGeneration: Int? = nil,
        lastError: String? = nil,
        resumesAt: Date? = nil,
        updatedAt: Date = Date(),
        transferItems: [DriveDomainTransferItem] = []
    ) {
        self.domainID = domainID
        self.accountDID = accountDID
        self.displayName = displayName
        self.state = state
        self.lastCheckedAt = lastCheckedAt
        self.lastSyncedAt = lastSyncedAt
        self.pendingChangesCount = pendingChangesCount
        self.remoteRevision = remoteRevision
        self.localGeneration = localGeneration
        self.lastError = lastError
        self.resumesAt = resumesAt
        self.updatedAt = updatedAt
        self.transferItems = Array(transferItems.prefix(Self.maxSerializedTransferItems))
    }

    private enum CodingKeys: String, CodingKey {
        case domainID
        case accountDID
        case displayName
        case state
        case lastCheckedAt
        case lastSyncedAt
        case pendingChangesCount
        case remoteRevision
        case localGeneration
        case lastError
        case resumesAt
        case updatedAt
        case transferItems
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        domainID = try container.decode(String.self, forKey: .domainID)
        accountDID = try container.decodeIfPresent(String.self, forKey: .accountDID)
        displayName = try container.decode(String.self, forKey: .displayName)
        state = try container.decode(DriveSyncHealthState.self, forKey: .state)
        lastCheckedAt = try container.decodeIfPresent(Date.self, forKey: .lastCheckedAt)
        lastSyncedAt = try container.decodeIfPresent(Date.self, forKey: .lastSyncedAt)
        pendingChangesCount = try container.decodeIfPresent(Int.self, forKey: .pendingChangesCount) ?? 0
        remoteRevision = try container.decodeIfPresent(Int.self, forKey: .remoteRevision)
        localGeneration = try container.decodeIfPresent(Int.self, forKey: .localGeneration)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        resumesAt = try container.decodeIfPresent(Date.self, forKey: .resumesAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        let decodedItems = try container.decodeIfPresent([DriveDomainTransferItem].self, forKey: .transferItems) ?? []
        transferItems = Array(decodedItems.prefix(Self.maxSerializedTransferItems))
    }

    public mutating func boundTransferItems() {
        if transferItems.count > Self.maxSerializedTransferItems {
            transferItems = Array(transferItems.prefix(Self.maxSerializedTransferItems))
        }
    }
}

public enum DriveDomainDescriptor: Equatable, Hashable, Sendable {
    public static let localDomainRawID = "local-drive"
    public static let localDisplayName = "On My Mac"
    public static let userInfoKindKey = "kind"
    public static let userInfoAccountDIDKey = "accountDID"
    public static let userInfoSpaceURIKey = "spaceURI"
    public static let userInfoGroupDIDKey = "groupDID"

    public static func domainRawID(forAccountDID did: String) -> String {
        "account-\(DriveFormat.digest(Data(did.utf8)).prefix(32))"
    }

    public static func domainRawID(forTeamSpaceURI spaceURI: String) -> String {
        "team-\(DriveFormat.digest(Data(spaceURI.utf8)).prefix(32))"
    }

    public static func displayName(forAccountHandle handle: String, did: String) -> String {
        let stripped = handle
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .controlCharacters)
            .joined()
        if !stripped.isEmpty {
            return "My Drive - \(stripped)"
        }
        let suffix = String(did.suffix(8)).replacingOccurrences(of: ":", with: "-")
        return "My Drive - \(suffix)"
    }

    public static func displayName(forTeamDrive name: String, groupDID: String) -> String {
        let stripped = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .components(separatedBy: .controlCharacters)
            .joined()
        if !stripped.isEmpty {
            return "Team Drive - \(stripped)"
        }
        let suffix = String(groupDID.suffix(8)).replacingOccurrences(of: ":", with: "-")
        return "Team Drive - \(suffix)"
    }

    #if canImport(FileProvider)
    public static func makeLocalDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: localDomainRawID),
            displayName: localDisplayName
        )
        domain.supportsSyncingTrash = true
        domain.userInfo = [userInfoKindKey: "local"]
        return domain
    }

    public static func makeAccountDomain(did: String, handle: String) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: domainRawID(forAccountDID: did)),
            displayName: displayName(forAccountHandle: handle, did: did)
        )
        domain.supportsSyncingTrash = true
        domain.userInfo = [
            userInfoKindKey: "account",
            userInfoAccountDIDKey: did,
        ]
        return domain
    }

    public static func makeTeamDomain(
        spaceURI: String,
        groupDID: String,
        accountDID: String,
        displayName: String
    ) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: domainRawID(forTeamSpaceURI: spaceURI)),
            displayName: Self.displayName(forTeamDrive: displayName, groupDID: groupDID)
        )
        domain.supportsSyncingTrash = true
        domain.userInfo = [
            userInfoKindKey: "team",
            userInfoSpaceURIKey: spaceURI,
            userInfoGroupDIDKey: groupDID,
            userInfoAccountDIDKey: accountDID,
        ]
        return domain
    }
    #endif
}

/// Pure-Foundation canonical deep-link URL builders shared by the File Provider
/// extension, background sync agent, and main app.
public enum DriveDeepLink: Sendable {
    public static let scheme = "atprotodrive"
    public static let fallbackScheme = "blue.catbird.atprotodrive"

    public static func openURL() -> URL {
        buildURL(host: "open", path: nil, queryItems: [])
    }

    public static func revealURL(
        domainID: String,
        accountDID: String? = nil,
        teamSpaceURI: String? = nil,
        folderID: UUID? = nil,
        itemID: UUID? = nil,
        section: String? = nil
    ) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("domain", domainID, to: &items)
        appendNonEmpty("account", accountDID, to: &items)
        appendNonEmpty("team", teamSpaceURI, to: &items)
        if let folderID {
            items.append(URLQueryItem(name: "folder", value: folderID.uuidString.lowercased()))
        }
        if let itemID {
            items.append(URLQueryItem(name: "item", value: itemID.uuidString.lowercased()))
        }
        appendNonEmpty("section", section, to: &items)
        return buildURL(host: "reveal", path: nil, queryItems: items)
    }

    public static func conflictsURL(
        domainID: String,
        accountDID: String? = nil,
        teamSpaceURI: String? = nil,
        itemID: UUID? = nil
    ) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("domain", domainID, to: &items)
        appendNonEmpty("account", accountDID, to: &items)
        appendNonEmpty("team", teamSpaceURI, to: &items)
        if let itemID {
            items.append(URLQueryItem(name: "item", value: itemID.uuidString.lowercased()))
        }
        return buildURL(host: "conflicts", path: nil, queryItems: items)
    }

    public static func unlockURL(
        domainID: String,
        accountDID: String? = nil,
        teamSpaceURI: String? = nil
    ) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("domain", domainID, to: &items)
        appendNonEmpty("account", accountDID, to: &items)
        appendNonEmpty("team", teamSpaceURI, to: &items)
        return buildURL(host: "unlock", path: nil, queryItems: items)
    }

    public static func syncURL(
        domainID: String,
        accountDID: String? = nil,
        teamSpaceURI: String? = nil
    ) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("domain", domainID, to: &items)
        appendNonEmpty("account", accountDID, to: &items)
        appendNonEmpty("team", teamSpaceURI, to: &items)
        return buildURL(host: "sync", path: nil, queryItems: items)
    }

    public static func reconnectURL(accountDID: String) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("account", accountDID, to: &items)
        return buildURL(host: "reconnect", path: nil, queryItems: items)
    }

    public static func settingsURL(tab: String? = nil) -> URL {
        let trimmed = tab?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = trimmed.isEmpty ? nil : "/\(trimmed)"
        return buildURL(host: "settings", path: path, queryItems: [])
    }

    private static func appendNonEmpty(_ name: String, _ value: String?, to items: inout [URLQueryItem]) {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
        items.append(URLQueryItem(name: name, value: value))
    }

    private static func buildURL(host: String, path: String?, queryItems: [URLQueryItem]) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if let path, !path.isEmpty {
            components.path = path
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url ?? URL(string: "\(scheme)://\(host)")!
    }
}

public struct DriveSharedConfigStore: Sendable {
    public let root: URL
    private static let maxFileBytes = 1024 * 1024

    public init(root: URL = DriveSharedContainer.syncStateRootURL()) {
        self.root = root
    }

    private var lockURL: URL { root.appendingPathComponent("config.lock") }
    private var accountsURL: URL { root.appendingPathComponent("accounts.json") }
    private var configURL: URL { root.appendingPathComponent("finder-config.json") }
    private var statusDirectory: URL { root.appending(path: "domain-status", directoryHint: .isDirectory) }

    private func statusURL(for domainID: String) -> URL {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        return statusDirectory.appendingPathComponent("\(safe).json")
    }

    private func statusLockURL(for domainID: String) -> URL {
        DriveCrossProcessLock.domainStatusLockURL(forDomainID: domainID, root: root)
    }

    public func loadAccounts() -> [DrivePersistedAccountRecord] {
        guard let data = try? DiskDriveStorage.readBounded(accountsURL, maximum: Self.maxFileBytes),
              let records = try? JSONDecoder().decode([DrivePersistedAccountRecord].self, from: data)
        else { return [] }
        return records
    }

    public func saveAccounts(_ accounts: [DrivePersistedAccountRecord]) async throws {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(accounts)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: accountsURL)
        }
    }

    public func loadConfig() -> DriveFinderConfig {
        guard let data = try? DiskDriveStorage.readBounded(configURL, maximum: Self.maxFileBytes),
              var config = try? JSONDecoder().decode(DriveFinderConfig.self, from: data)
        else { return DriveFinderConfig() }
        config.sanitize()
        return config
    }

    public func saveConfig(_ config: DriveFinderConfig) async throws {
        var sanitized = config
        sanitized.sanitize()
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(sanitized)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: configURL)
        }
    }

    public func updateConfig(_ mutate: @Sendable (inout DriveFinderConfig) -> Void) async throws -> DriveFinderConfig {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            var current = loadConfig()
            mutate(&current)
            current.sanitize()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(current)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: configURL)
            return current
        }
    }

    public func loadStatus(for domainID: String) -> DriveDomainSyncStatus? {
        let url = statusURL(for: domainID)
        guard let data = try? DiskDriveStorage.readBounded(url, maximum: Self.maxFileBytes),
              let status = try? JSONDecoder().decode(DriveDomainSyncStatus.self, from: data)
        else { return nil }
        return status
    }

    public func loadAllStatuses() -> [String: DriveDomainSyncStatus] {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: statusDirectory, includingPropertiesForKeys: nil) else {
            return [:]
        }
        var result: [String: DriveDomainSyncStatus] = [:]
        for url in entries where url.pathExtension == "json" {
            if let data = try? DiskDriveStorage.readBounded(url, maximum: Self.maxFileBytes),
               let status = try? JSONDecoder().decode(DriveDomainSyncStatus.self, from: data) {
                result[status.domainID] = status
            }
        }
        return result
    }

    public func saveStatus(_ status: DriveDomainSyncStatus) throws {
        var sanitized = status
        sanitized.boundTransferItems()
        let url = statusURL(for: sanitized.domainID)
        let lock = statusLockURL(for: sanitized.domainID)
        try DriveCrossProcessLock.withSyncLock(at: lock) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(sanitized)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: url)
        }
    }

    /// Atomically reads, mutates, and persists the sync status for `domainID` under a
    /// per-domain advisory `flock(2)` so concurrent writers across the main app,
    /// File Provider extension, and SyncAgent never clobber one another.
    @discardableResult
    public func updateStatus(
        for domainID: String,
        _ build: (DriveDomainSyncStatus?) -> DriveDomainSyncStatus
    ) throws -> DriveDomainSyncStatus {
        let url = statusURL(for: domainID)
        let lock = statusLockURL(for: domainID)
        return try DriveCrossProcessLock.withSyncLock(at: lock) {
            let existing = loadStatus(for: domainID)
            var next = build(existing)
            next.boundTransferItems()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(next)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: url)
            return next
        }
    }

    public func removeStatus(for domainID: String) {
        let url = statusURL(for: domainID)
        let lock = statusLockURL(for: domainID)
        try? DriveCrossProcessLock.withSyncLock(at: lock) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Signal kinds exchanged between `ATProtoDrive.app`, `ATProtoDriveFileProvider.appex`,
/// and `ATProtoDriveSyncAgent` via the private App Group generation ledger.
public enum DriveSignalKind: String, Codable, CaseIterable, Hashable, CodingKeyRepresentable, Sendable {
    case driveDidChange
    case syncRequested
    case configDidChange
    case authResolved
}

/// Explicit target scope for a recorded App Group signal.
/// Eliminates wildcard `nil` matching on untrusted session-wide notifications.
public enum DriveSignalScope: Codable, Equatable, Hashable, Sendable {
    case domain(String)
    case global

    private enum CodingKeys: String, CodingKey {
        case type
        case domainID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "domain":
            let id = try container.decode(String.self, forKey: .domainID)
            guard !id.isEmpty else {
                throw DecodingError.dataCorruptedError(
                    forKey: .domainID,
                    in: container,
                    debugDescription: "Domain signal scope requires a non-empty domainID."
                )
            }
            self = .domain(id)
        case "global":
            self = .global
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown signal scope type: \(type)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .domain(let id):
            try container.encode("domain", forKey: .type)
            try container.encode(id, forKey: .domainID)
        case .global:
            try container.encode("global", forKey: .type)
        }
    }

    public func matches(domainID: String) -> Bool {
        switch self {
        case .global:
            return true
        case .domain(let target):
            return target == domainID
        }
    }
}

/// A verified signal entry persisted in the App Group signal ledger.
public struct DriveSignalEntry: Codable, Equatable, Hashable, Sendable {
    public let generation: UInt64
    public let kind: DriveSignalKind
    public let scope: DriveSignalScope
    public let timestamp: Date

    public init(
        generation: UInt64,
        kind: DriveSignalKind,
        scope: DriveSignalScope,
        timestamp: Date
    ) {
        self.generation = generation
        self.kind = kind
        self.scope = scope
        self.timestamp = timestamp
    }
}

/// Persisted App Group signal ledger payload.
public struct DriveSignalLedgerState: Codable, Equatable, Sendable {
    public var epoch: String
    public var generations: [DriveSignalKind: UInt64]
    public var recentEvents: [DriveSignalKind: [DriveSignalEntry]]

    public init(
        epoch: String = UUID().uuidString,
        generations: [DriveSignalKind: UInt64] = [:],
        recentEvents: [DriveSignalKind: [DriveSignalEntry]] = [:]
    ) {
        self.epoch = epoch
        self.generations = generations
        self.recentEvents = recentEvents
    }

    public func generation(for kind: DriveSignalKind) -> UInt64 {
        generations[kind] ?? 0
    }
}

private func driveSignalDarwinWakeupCallback(
    _ center: CFNotificationCenter?,
    _ observer: UnsafeMutableRawPointer?,
    _ name: CFNotificationName?,
    _ object: UnsafeRawPointer?,
    _ userInfo: CFDictionary?
) {
    DriveSignalDarwinWakeupRegistry.shared.dispatchAll()
}

/// Process-wide bridge for the single opaque, payload-free Darwin wakeup notification.
/// Uses a singleton observer pointer and lock-protected handler table so token teardown
/// can never race with C callbacks.
private final class DriveSignalDarwinWakeupRegistry: @unchecked Sendable {
    static let shared = DriveSignalDarwinWakeupRegistry()
    private let lock = NSLock()
    private var handlers: [UInt: @Sendable () -> Void] = [:]
    private var nextID: UInt = 1
    private var isRegistered = false

    func register(_ handler: @escaping @Sendable () -> Void) -> UInt {
        lock.lock()
        let id = nextID
        nextID &+= 1
        handlers[id] = handler
        if !isRegistered {
            isRegistered = true
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                driveSignalDarwinWakeupCallback,
                DriveSignalLedger.darwinWakeupNotificationName as CFString,
                nil,
                .deliverImmediately
            )
        }
        lock.unlock()
        return id
    }

    func unregister(_ id: UInt) {
        lock.lock()
        handlers.removeValue(forKey: id)
        if handlers.isEmpty && isRegistered {
            isRegistered = false
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(DriveSignalLedger.darwinWakeupNotificationName as CFString),
                nil
            )
        }
        lock.unlock()
    }

    func dispatchAll() {
        lock.lock()
        let current = Array(handlers.values)
        lock.unlock()
        for handler in current {
            handler()
        }
    }
}

/// Active observation handle returned by `DriveSignalLedger.observe(...)`.
/// Tracks last-processed per-kind generations so duplicate, stale, or spoofed
/// wakeups are ignored unless the verified App Group ledger advanced.
public final class DriveSignalObserverToken: @unchecked Sendable {
    private let ledger: DriveSignalLedger
    private let kinds: Set<DriveSignalKind>
    private let domainFilter: String?
    private let queue: DispatchQueue
    private let lock = NSLock()

    private var handler: (@Sendable (DriveSignalEntry) -> Void)?
    private var lastEpoch: String?
    private var lastSeenGenerations: [DriveSignalKind: UInt64]
    private var directorySource: (any DispatchSourceFileSystemObject)?
    private var darwinRegistrationID: UInt?
    private var isInvalidated = false

    fileprivate init(
        ledger: DriveSignalLedger,
        kinds: Set<DriveSignalKind>,
        domainFilter: String?,
        useDarwinWakeup: Bool,
        handler: @escaping @Sendable (DriveSignalEntry) -> Void
    ) {
        self.ledger = ledger
        self.kinds = kinds
        self.domainFilter = domainFilter
        self.queue = DispatchQueue(label: "blue.catbird.atprotodrive.signal-observer", qos: .utility)
        self.handler = handler

        if let initial = ledger.loadState() {
            self.lastEpoch = initial.epoch
            self.lastSeenGenerations = initial.generations
        } else {
            self.lastEpoch = nil
            self.lastSeenGenerations = [:]
        }

        startWatchingDirectory()
        if useDarwinWakeup {
            self.darwinRegistrationID = DriveSignalDarwinWakeupRegistry.shared.register { [weak self] in
                self?.scheduleCheck()
            }
        }
        // Catch any signal recorded between baseline capture and observer registration.
        scheduleCheck()
    }

    deinit {
        invalidate()
    }

    public func invalidate() {
        lock.lock()
        guard !isInvalidated else {
            lock.unlock()
            return
        }
        isInvalidated = true
        let source = directorySource
        directorySource = nil
        let darwinID = darwinRegistrationID
        darwinRegistrationID = nil
        handler = nil
        lock.unlock()

        source?.cancel()
        if let darwinID {
            DriveSignalDarwinWakeupRegistry.shared.unregister(darwinID)
        }
    }

    /// Synchronously inspects the App Group ledger and dispatches any newly observed entries.
    /// Useful for deterministic verification in unit tests and immediate wakeup processing.
    public func pollNow() {
        let pending = collectVerifiedNewEntries()
        guard !pending.isEmpty else { return }
        lock.lock()
        let activeHandler = isInvalidated ? nil : handler
        lock.unlock()
        guard let activeHandler else { return }
        for entry in pending {
            activeHandler(entry)
        }
    }

    private func scheduleCheck() {
        queue.async { [weak self] in
            self?.pollNow()
        }
    }

    private func startWatchingDirectory() {
        try? DiskDriveStorage.makePrivateDirectory(ledger.root)
        let fd = open(ledger.root.path, O_EVTONLY)
        guard fd >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .attrib],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.pollNow()
        }
        source.setCancelHandler {
            close(fd)
        }

        lock.lock()
        if isInvalidated {
            lock.unlock()
            source.cancel()
            return
        }
        directorySource = source
        lock.unlock()
        source.resume()
    }

    private func collectVerifiedNewEntries() -> [DriveSignalEntry] {
        guard let state = ledger.loadState() else {
            return []
        }

        lock.lock()
        defer { lock.unlock() }
        guard !isInvalidated else { return [] }

        if let priorEpoch = lastEpoch, priorEpoch != state.epoch {
            // The ledger was recreated after deletion or corruption recovery.
            lastSeenGenerations.removeAll()
        }
        lastEpoch = state.epoch

        var newlyObserved: [DriveSignalEntry] = []
        for kind in DriveSignalKind.allCases where kinds.contains(kind) {
            let latestGeneration = state.generation(for: kind)
            let lastSeen = lastSeenGenerations[kind] ?? 0
            guard latestGeneration > lastSeen else { continue }

            let retained = (state.recentEvents[kind] ?? [])
                .filter { $0.generation > lastSeen && $0.generation <= latestGeneration }
                .sorted { $0.generation < $1.generation }

            let eventsToProcess: [DriveSignalEntry]
            if let first = retained.first, first.generation == lastSeen + 1 {
                eventsToProcess = retained
            } else {
                // Bounded ring buffer overflowed since lastSeen: emit a single global catch-up
                // at latestGeneration so no domain misses an update.
                let latestTimestamp = retained.last?.timestamp ?? Date()
                eventsToProcess = [
                    DriveSignalEntry(
                        generation: latestGeneration,
                        kind: kind,
                        scope: .global,
                        timestamp: latestTimestamp
                    )
                ]
            }

            lastSeenGenerations[kind] = latestGeneration

            for entry in eventsToProcess {
                if let domainFilter {
                    guard entry.scope.matches(domainID: domainFilter) else { continue }
                }
                newlyObserved.append(entry)
            }
        }
        return newlyObserved
    }
}

/// App Group-scoped monotonic generation ledger for verified cross-process signaling.
/// Replaces unauthenticated session-wide notification broadcasts with atomic
/// `0600` ledger persistence in the private `0700` App Group `SyncState` directory,
/// paired with directory `DispatchSource` monitoring and an optional opaque, payload-free
/// Darwin wakeup hint.
public struct DriveSignalLedger: Sendable {
    public static let ledgerFilename = "signal-ledger.json"
    public static let lockFilename = "signal-ledger.lock"
    public static let maxFileBytes = 256 * 1024
    public static let maxRecentEventsPerKind = 64
    /// Single opaque, payload-free Darwin notification used strictly as an untrusted hint
    /// to inspect the App Group ledger. Carries no signal kind, domain ID, or userInfo.
    public static let darwinWakeupNotificationName = "blue.catbird.atprotodrive.wakeup"

    public let root: URL
    public let useDarwinWakeup: Bool

    public init(
        root: URL = DriveSharedContainer.syncStateRootURL(),
        useDarwinWakeup: Bool? = nil
    ) {
        self.root = root
        if let useDarwinWakeup {
            self.useDarwinWakeup = useDarwinWakeup
        } else {
            let isDefaultRoot = root.standardizedFileURL == DriveSharedContainer.syncStateRootURL().standardizedFileURL
            self.useDarwinWakeup = isDefaultRoot && !DriveSharedContainer.isTestingOrFixtureEnvironment()
        }
    }

    public var ledgerURL: URL { root.appendingPathComponent(Self.ledgerFilename) }
    public var lockURL: URL { root.appendingPathComponent(Self.lockFilename) }

    /// Loads the current signal ledger state, returning `nil` if missing, empty, oversized,
    /// or corrupted so callers recover cleanly without crashing.
    public func loadState() -> DriveSignalLedgerState? {
        guard let data = try? DiskDriveStorage.readBounded(ledgerURL, maximum: Self.maxFileBytes),
              !data.isEmpty,
              let state = try? JSONDecoder().decode(DriveSignalLedgerState.self, from: data),
              !state.epoch.isEmpty
        else {
            return nil
        }
        return state
    }

    /// Atomically appends a monotonic signal generation to the App Group ledger under
    /// `DriveCrossProcessLock` and nudges peer observers.
    @discardableResult
    public func record(
        _ kind: DriveSignalKind,
        scope: DriveSignalScope,
        now: Date = Date()
    ) -> DriveSignalEntry? {
        let recorded: DriveSignalEntry? = try? DriveCrossProcessLock.withSyncLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            var state = loadState() ?? DriveSignalLedgerState()
            let nextGeneration = state.generation(for: kind) &+ 1
            let generation = nextGeneration == 0 ? 1 : nextGeneration
            let entry = DriveSignalEntry(
                generation: generation,
                kind: kind,
                scope: scope,
                timestamp: now
            )
            state.generations[kind] = generation
            var recent = state.recentEvents[kind] ?? []
            recent.append(entry)
            if recent.count > Self.maxRecentEventsPerKind {
                recent.removeFirst(recent.count - Self.maxRecentEventsPerKind)
            }
            state.recentEvents[kind] = recent

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(state)
            if data.count > Self.maxFileBytes {
                // Keep only the latest entry per kind if abnormally large domain IDs exceed the byte cap.
                for eachKind in DriveSignalKind.allCases {
                    if let last = state.recentEvents[eachKind]?.last {
                        state.recentEvents[eachKind] = [last]
                    }
                }
                data = try encoder.encode(state)
                guard data.count <= Self.maxFileBytes else {
                    throw DriveError.tooLarge
                }
            }
            try PrivateFileStorage.writePrivateFile(data, to: ledgerURL)
            return entry
        }

        if recorded != nil, useDarwinWakeup {
            postOpaqueDarwinWakeup()
        }
        return recorded
    }

    /// Starts observing verified signal increments for `kinds`, optionally filtered to an
    /// explicit `domainID` (matching `.domain(domainID)` or explicit `.global` entries only).
    public func observe(
        kinds: Set<DriveSignalKind>,
        domainID: String? = nil,
        handler: @escaping @Sendable (DriveSignalEntry) -> Void
    ) -> DriveSignalObserverToken {
        DriveSignalObserverToken(
            ledger: self,
            kinds: kinds,
            domainFilter: domainID,
            useDarwinWakeup: useDarwinWakeup,
            handler: handler
        )
    }

    private func postOpaqueDarwinWakeup() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(Self.darwinWakeupNotificationName as CFString),
            nil,
            nil,
            true
        )
    }
}

/// Coalesces rapid bursts of verified signals into debounced batches without overlapping executions.
public actor DriveSignalCoalescer<Item: Hashable & Sendable> {
    private let delay: Duration
    private let handler: @Sendable (Set<Item>) async -> Void
    private var pending: Set<Item> = []
    private var scheduledTask: Task<Void, Never>?
    private var isFlushing = false

    public init(
        delay: Duration = .milliseconds(150),
        handler: @escaping @Sendable (Set<Item>) async -> Void
    ) {
        self.delay = delay
        self.handler = handler
    }

    public func submit(_ item: Item) {
        pending.insert(item)
        guard scheduledTask == nil, !isFlushing else { return }
        scheduleFlush()
    }

    public func cancel() {
        scheduledTask?.cancel()
        scheduledTask = nil
        pending.removeAll()
    }

    private func scheduleFlush() {
        let delay = self.delay
        scheduledTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    private func flush() async {
        scheduledTask = nil
        guard !pending.isEmpty, !isFlushing else { return }
        isFlushing = true
        let batch = pending
        pending.removeAll()
        await handler(batch)
        isFlushing = false
        if !pending.isEmpty && scheduledTask == nil {
            scheduleFlush()
        }
    }
}
