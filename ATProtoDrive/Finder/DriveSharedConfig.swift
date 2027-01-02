import CoreFoundation
import Darwin
import Foundation
import DriveCore
#if canImport(FileProvider)
import FileProvider
#endif

/// Non-secret account descriptor mirrored from `AccountStore` so the File Provider
/// extension and background sync agent can reconstruct pinned `ATProtoClient` instances.
struct DrivePersistedAccountRecord: Codable, Equatable, Hashable, Sendable {
    let id: String       // DID
    let handle: String
    let authMode: String // "cab" or "publicOAuth"
}

/// Non-secret Team Shared Drive descriptor persisted for Finder File Provider mounting
/// and background synchronization. Keys and recovery codes are never stored here.
struct DrivePersistedTeamDriveRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    let spaceURI: String
    let groupDID: String
    let accountDID: String
    let displayName: String

    var id: String { spaceURI }
}

struct DriveFinderConfig: Codable, Equatable, Sendable {
    var enabledAccountDIDs: Set<String> = []
    var accountHandles: [String: String] = [:]
    var enabledTeamDrives: [DrivePersistedTeamDriveRecord] = []
    var localDriveEnabled: Bool = false
    var backgroundSyncEnabled: Bool = true
    var showMenuBarExtra: Bool = true
    var syncPaused: Bool = false
    var pollIntervalSeconds: Int = 60
    var pausedAccountDIDs: Set<String> = []

    init(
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

    init(from decoder: Decoder) throws {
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

    func isPaused(accountDID: String?) -> Bool {
        if syncPaused { return true }
        if let accountDID {
            return pausedAccountDIDs.contains(accountDID)
        }
        return false
    }

    var clampedPollIntervalSeconds: Int {
        min(max(pollIntervalSeconds, 15), 3600)
    }

    mutating func sanitize() {
        pollIntervalSeconds = clampedPollIntervalSeconds
    }
}

/// Cadence for opt-in encrypted backup freshness reminders monitored by `ATProtoDriveSyncAgent`.
enum DriveBackupCadence: String, Codable, CaseIterable, Identifiable, Sendable {
    case hourly
    case daily
    case weekly

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .hourly: "Every Hour"
        case .daily: "Daily"
        case .weekly: "Weekly"
        }
    }

    var intervalSeconds: TimeInterval {
        switch self {
        case .hourly: 3_600
        case .daily: 86_400
        case .weekly: 604_800
        }
    }
}

/// Opt-in backup freshness & reminder policy shared through the App Group container.
///
/// Security & Labyrinth invariants:
/// - Off by default (`isEnabled == false`).
/// - NEVER stores, persists, or reuses 40-character Labyrinth backup recovery codes in Keychain,
///   App Group config, or transfer history. Each `.atdlock` archive is created explicitly by the
///   user in `DriveArchiveSheet` with a freshly generated offline recovery code.
/// - Confined strictly to the sandboxed App Group container (no arbitrary filesystem paths).
struct DriveScheduledBackupConfig: Codable, Equatable, Sendable {
    static let localLibraryID = "local"

    var isEnabled: Bool = false
    var cadence: DriveBackupCadence = .weekly
    var targetLibraryIDs: Set<String> = [DriveScheduledBackupConfig.localLibraryID]
    var lastCheckedAt: Date?
    var overdueLibraryIDs: Set<String> = []
    var unbackedUpLibraryIDs: Set<String> = []
    var lastError: String?

    init(
        isEnabled: Bool = false,
        cadence: DriveBackupCadence = .weekly,
        targetLibraryIDs: Set<String> = [DriveScheduledBackupConfig.localLibraryID],
        lastCheckedAt: Date? = nil,
        overdueLibraryIDs: Set<String> = [],
        unbackedUpLibraryIDs: Set<String> = [],
        lastError: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.cadence = cadence
        self.targetLibraryIDs = targetLibraryIDs
        self.lastCheckedAt = lastCheckedAt
        self.overdueLibraryIDs = overdueLibraryIDs
        self.unbackedUpLibraryIDs = unbackedUpLibraryIDs
        self.lastError = lastError
        sanitize()
    }

    var canMonitor: Bool {
        isEnabled && !targetLibraryIDs.isEmpty
    }

    func isOverdue(lastBackupAt: Date?, now: Date = Date()) -> Bool {
        guard canMonitor else { return false }
        guard let lastBackupAt else { return true }
        return now.timeIntervalSince(lastBackupAt) >= cadence.intervalSeconds
    }

    mutating func sanitize() {
        overdueLibraryIDs = overdueLibraryIDs.intersection(targetLibraryIDs)
        unbackedUpLibraryIDs = unbackedUpLibraryIDs.intersection(targetLibraryIDs)
        if !isEnabled {
            overdueLibraryIDs = []
            unbackedUpLibraryIDs = []
            lastError = nil
        }
    }
}

enum DriveTransferDirection: String, Codable, Equatable, Hashable, Sendable {
    case upload
    case download
}

enum DriveTransferItemState: String, Codable, Equatable, Hashable, Sendable {
    case pending
    case transferring
    case synced
    case conflict
    case failed
}

struct DriveDomainTransferItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let itemID: UUID?
    let filename: String
    let relativePath: String
    let direction: DriveTransferDirection
    let byteSize: Int64
    var state: DriveTransferItemState
    var errorMessage: String?
    var updatedAt: Date

    init(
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

enum DriveSyncHealthState: String, Codable, Equatable, Sendable {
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

    var displayLabel: String {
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

    var systemImage: String {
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

struct DriveDomainSyncStatus: Codable, Equatable, Identifiable, Sendable {
    static let maxSerializedTransferItems = 25

    var id: String { domainID }
    let domainID: String
    let accountDID: String?
    let displayName: String
    var state: DriveSyncHealthState
    var lastCheckedAt: Date?
    var lastSyncedAt: Date?
    var pendingChangesCount: Int
    var remoteRevision: Int?
    var localGeneration: Int?
    var lastError: String?
    /// When the server takes requests again, while `state` is `limited`.
    var resumesAt: Date?
    var updatedAt: Date
    var transferItems: [DriveDomainTransferItem]

    init(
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

    init(from decoder: Decoder) throws {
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

    mutating func boundTransferItems() {
        if transferItems.count > Self.maxSerializedTransferItems {
            transferItems = Array(transferItems.prefix(Self.maxSerializedTransferItems))
        }
    }
}

enum DriveDomainDescriptor: Equatable, Hashable, Sendable {
    static let localDomainRawID = "local-drive"
    static let localDisplayName = "On My Mac"
    static let userInfoKindKey = "kind"
    static let userInfoAccountDIDKey = "accountDID"
    static let userInfoSpaceURIKey = "spaceURI"
    static let userInfoGroupDIDKey = "groupDID"

    static func domainRawID(forAccountDID did: String) -> String {
        "account-\(DriveFormat.digest(Data(did.utf8)).prefix(32))"
    }

    static func domainRawID(forTeamSpaceURI spaceURI: String) -> String {
        "team-\(DriveFormat.digest(Data(spaceURI.utf8)).prefix(32))"
    }

    static func displayName(forAccountHandle handle: String, did: String) -> String {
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

    static func displayName(forTeamDrive name: String, groupDID: String) -> String {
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
    #if os(iOS)
    static func unlockedSpace(for did: String, vault: any DriveVaultKeyStore) throws -> String {
        let v3 = try DriveLocator.v3Space(did).uriString()
        let current = try DriveLocator.currentSpace(did).uriString()
        let uri = try vault.vaultState(for: v3) != nil ? v3 : current
        guard try vault.vaultState(for: uri) == .encrypted,
              try vault.recoveryCode(for: uri) != nil else { throw DriveError.vaultLocked }
        return uri
    }
    #endif

    static func makeLocalDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: localDomainRawID),
            displayName: localDisplayName
        )
        domain.supportsSyncingTrash = true
        #if os(macOS)
        domain.userInfo = [userInfoKindKey: "local"]
        #endif
        return domain
    }

    static func makeAccountDomain(did: String, handle: String) -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: domainRawID(forAccountDID: did)),
            displayName: displayName(forAccountHandle: handle, did: did)
        )
        domain.supportsSyncingTrash = true
        #if os(macOS)
        domain.userInfo = [
            userInfoKindKey: "account",
            userInfoAccountDIDKey: did,
        ]
        #endif
        return domain
    }

    static func makeTeamDomain(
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
        #if os(macOS)
        domain.userInfo = [
            userInfoKindKey: "team",
            userInfoSpaceURIKey: spaceURI,
            userInfoGroupDIDKey: groupDID,
            userInfoAccountDIDKey: accountDID,
        ]
        #endif
        return domain
    }
    #endif
}

/// Pure-Foundation canonical deep-link URL builders shared by the File Provider
/// extension, background sync agent, and main app.
enum DriveDeepLink: Sendable {
    static let scheme = "atprotodrive"
    static let fallbackScheme = "blue.catbird.atprotodrive"

    static func openURL() -> URL {
        buildURL(host: "open", path: nil, queryItems: [])
    }

    static func revealURL(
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

    static func conflictsURL(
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

    static func unlockURL(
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

    static func syncURL(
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

    static func reconnectURL(accountDID: String) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("account", accountDID, to: &items)
        return buildURL(host: "reconnect", path: nil, queryItems: items)
    }

    static func settingsURL(tab: String? = nil) -> URL {
        let trimmed = tab?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = trimmed.isEmpty ? nil : "/\(trimmed)"
        return buildURL(host: "settings", path: path, queryItems: [])
    }

    static func finderSyncURL(
        domainID: String? = nil,
        connectAccount: Bool = false
    ) -> URL {
        var items: [URLQueryItem] = []
        appendNonEmpty("domain", domainID, to: &items)
        if connectAccount {
            items.append(URLQueryItem(name: "connect", value: "1"))
        }
        return buildURL(host: "finder-sync", path: nil, queryItems: items)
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

struct DriveSharedConfigStore: Sendable {
    let root: URL
    private static let maxFileBytes = 1024 * 1024

    init(root: URL = DriveSharedContainer.syncStateRootURL()) {
        self.root = root
    }

    private var lockURL: URL { root.appendingPathComponent("config.lock") }
    private var accountsURL: URL { root.appendingPathComponent("accounts.json") }
    private var configURL: URL { root.appendingPathComponent("finder-config.json") }
    private var scheduledBackupConfigURL: URL { root.appendingPathComponent("backup-schedule.json") }
    private var statusDirectory: URL { root.appending(path: "domain-status", directoryHint: .isDirectory) }

    private func statusURL(for domainID: String) -> URL {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        return statusDirectory.appendingPathComponent("\(safe).json")
    }

    private func statusLockURL(for domainID: String) -> URL {
        DriveCrossProcessLock.domainStatusLockURL(forDomainID: domainID, root: root)
    }

    func personalAccount(for domainID: String) -> String? {
        let enabled = loadConfig().enabledAccountDIDs
        let matches = loadAccounts().filter {
            $0.id.hasPrefix("did:") && enabled.contains($0.id)
                && DriveDomainDescriptor.domainRawID(forAccountDID: $0.id) == domainID
        }
        return matches.count == 1 ? matches[0].id : nil
    }

    func loadAccounts() -> [DrivePersistedAccountRecord] {
        guard let data = try? DiskDriveStorage.readBounded(accountsURL, maximum: Self.maxFileBytes),
              let records = try? JSONDecoder().decode([DrivePersistedAccountRecord].self, from: data)
        else { return [] }
        return records
    }

    func saveAccounts(_ accounts: [DrivePersistedAccountRecord]) async throws {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(accounts)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: accountsURL)
        }
    }

    func loadConfig() -> DriveFinderConfig {
        guard let data = try? DiskDriveStorage.readBounded(configURL, maximum: Self.maxFileBytes),
              var config = try? JSONDecoder().decode(DriveFinderConfig.self, from: data)
        else { return DriveFinderConfig() }
        config.sanitize()
        return config
    }

#if DEBUG
    func saveConfig(_ config: DriveFinderConfig) async throws {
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
#endif

    func updateConfig(_ mutate: @Sendable (inout DriveFinderConfig) -> Void) async throws -> DriveFinderConfig {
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

    func loadStatus(for domainID: String) -> DriveDomainSyncStatus? {
        let url = statusURL(for: domainID)
        guard let data = try? DiskDriveStorage.readBounded(url, maximum: Self.maxFileBytes),
              let status = try? JSONDecoder().decode(DriveDomainSyncStatus.self, from: data)
        else { return nil }
        return status
    }

    func loadAllStatuses() -> [String: DriveDomainSyncStatus] {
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

    func saveStatus(_ status: DriveDomainSyncStatus) throws {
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
    func updateStatus(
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

    /// Atomically reads, mutates, and persists the sync status for `domainID` under a
    /// per-domain advisory `flock(2)` when a status file already exists.
    @discardableResult
    func updateExistingStatus(
        for domainID: String,
        _ mutate: (DriveDomainSyncStatus) -> DriveDomainSyncStatus
    ) throws -> DriveDomainSyncStatus? {
        let url = statusURL(for: domainID)
        let lock = statusLockURL(for: domainID)
        return try DriveCrossProcessLock.withSyncLock(at: lock) {
            guard let existing = loadStatus(for: domainID) else { return nil }
            var next = mutate(existing)
            next.boundTransferItems()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(next)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try PrivateFileStorage.writePrivateFile(data, to: url)
            return next
        }
    }

    func removeStatus(for domainID: String) {
        let url = statusURL(for: domainID)
        let lock = statusLockURL(for: domainID)
        try? DriveCrossProcessLock.withSyncLock(at: lock) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func loadScheduledBackupConfig() -> DriveScheduledBackupConfig {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? DiskDriveStorage.readBounded(scheduledBackupConfigURL, maximum: Self.maxFileBytes),
              var config = try? decoder.decode(DriveScheduledBackupConfig.self, from: data)
        else { return DriveScheduledBackupConfig() }
        config.sanitize()
        return config
    }

    func saveScheduledBackupConfig(_ config: DriveScheduledBackupConfig) async throws {
        var sanitized = config
        sanitized.sanitize()
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(sanitized)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try data.write(to: scheduledBackupConfigURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scheduledBackupConfigURL.path)
        }
    }

    @discardableResult
    func updateScheduledBackupConfig(
        _ mutate: @Sendable (inout DriveScheduledBackupConfig) -> Void
    ) async throws -> DriveScheduledBackupConfig {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            var current = loadScheduledBackupConfig()
            mutate(&current)
            current.sanitize()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(current)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try data.write(to: scheduledBackupConfigURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scheduledBackupConfigURL.path)
            return current
        }
    }
}

/// Signal kinds exchanged between `ATProtoDrive.app`, `ATProtoDriveFileProvider.appex`,
/// and `ATProtoDriveSyncAgent` via the private App Group generation ledger.
enum DriveSignalKind: String, Codable, CaseIterable, Hashable, CodingKeyRepresentable, Sendable {
    case driveDidChange
    case syncRequested
    case configDidChange
    case authResolved
}

/// Explicit target scope for a recorded App Group signal.
/// Eliminates wildcard `nil` matching on untrusted session-wide notifications.
enum DriveSignalScope: Codable, Equatable, Hashable, Sendable {
    case domain(String)
    case global

    private enum CodingKeys: String, CodingKey {
        case type
        case domainID
    }

    init(from decoder: Decoder) throws {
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

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .domain(let id):
            try container.encode("domain", forKey: .type)
            try container.encode(id, forKey: .domainID)
        case .global:
            try container.encode("global", forKey: .type)
        }
    }

    func matches(domainID: String) -> Bool {
        switch self {
        case .global:
            return true
        case .domain(let target):
            return target == domainID
        }
    }
}

/// A verified signal entry persisted in the App Group signal ledger.
struct DriveSignalEntry: Codable, Equatable, Hashable, Sendable {
    let generation: UInt64
    let kind: DriveSignalKind
    let scope: DriveSignalScope
    let timestamp: Date
}

/// Persisted App Group signal ledger payload.
struct DriveSignalLedgerState: Codable, Equatable, Sendable {
    var epoch: String
    var generations: [DriveSignalKind: UInt64]
    var recentEvents: [DriveSignalKind: [DriveSignalEntry]]

    init(
        epoch: String = UUID().uuidString,
        generations: [DriveSignalKind: UInt64] = [:],
        recentEvents: [DriveSignalKind: [DriveSignalEntry]] = [:]
    ) {
        self.epoch = epoch
        self.generations = generations
        self.recentEvents = recentEvents
    }

    func generation(for kind: DriveSignalKind) -> UInt64 {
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
final class DriveSignalObserverToken: @unchecked Sendable {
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

    func invalidate() {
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
    func pollNow() {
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

    /// Waits until all queued observer polls and wakeup checks on the observer queue have completed.
    func flush() async {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume()
            }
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
struct DriveSignalLedger: Sendable {
    static let ledgerFilename = "signal-ledger.json"
    static let lockFilename = "signal-ledger.lock"
    static let maxFileBytes = 256 * 1024
    static let maxRecentEventsPerKind = 64
    /// Single opaque, payload-free Darwin notification used strictly as an untrusted hint
    /// to inspect the App Group ledger. Carries no signal kind, domain ID, or userInfo.
    static let darwinWakeupNotificationName = "blue.catbird.atprotodrive.wakeup"

    let root: URL
    let useDarwinWakeup: Bool

    init(
        root: URL = DriveSharedContainer.syncStateRootURL(),
        useDarwinWakeup: Bool? = nil
    ) {
        self.root = root
        if let useDarwinWakeup {
            self.useDarwinWakeup = useDarwinWakeup
        } else {
            let isDefaultRoot = root.standardizedFileURL == DriveSharedContainer.syncStateRootURL().standardizedFileURL
            self.useDarwinWakeup = isDefaultRoot
        }
    }

    var ledgerURL: URL { root.appendingPathComponent(Self.ledgerFilename) }
    var lockURL: URL { root.appendingPathComponent(Self.lockFilename) }

    /// Loads the current signal ledger state, returning `nil` if missing, empty, oversized,
    /// or corrupted so callers recover cleanly without crashing.
    func loadState() -> DriveSignalLedgerState? {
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
    func record(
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
    func observe(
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
actor DriveSignalCoalescer<Item: Hashable & Sendable> {
    private let delay: Duration
    private let handler: @Sendable (Set<Item>) async -> Void
    private var pending: Set<Item> = []
    private var scheduledTask: Task<Void, Never>?
    private var isFlushing = false

    init(
        delay: Duration = .milliseconds(150),
        handler: @escaping @Sendable (Set<Item>) async -> Void
    ) {
        self.delay = delay
        self.handler = handler
    }

    func submit(_ item: Item) {
        pending.insert(item)
        guard scheduledTask == nil, !isFlushing else { return }
        scheduleFlush()
    }

    func cancel() {
        scheduledTask?.cancel()
        scheduledTask = nil
        pending.removeAll()
    }

    var isIdle: Bool {
        pending.isEmpty && scheduledTask == nil && !isFlushing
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
