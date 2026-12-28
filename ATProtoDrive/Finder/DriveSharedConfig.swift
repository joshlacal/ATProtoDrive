import Foundation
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

/// Cadence for opt-in scheduled encrypted backups executed by `ATProtoDriveSyncAgent`.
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

/// Opt-in scheduled encrypted backup policy shared through the App Group container.
///
/// Security invariant:
/// - Off by default (`isEnabled == false`).
/// - Unattended backups never run unless `recoveryCodeConfirmed == true`.
/// - Never stores the 40-character recovery code; the key lives in the shared Keychain.
struct DriveScheduledBackupConfig: Codable, Equatable, Sendable {
    static let localLibraryID = "local"
    static let minRetentionLimit = 1
    static let maxRetentionLimit = 50

    var isEnabled: Bool = false
    var recoveryCodeConfirmed: Bool = false
    var cadence: DriveBackupCadence = .daily
    var retentionLimit: Int = 5
    var targetLibraryIDs: Set<String> = [DriveScheduledBackupConfig.localLibraryID]
    /// Optional custom destination directory path. When `nil`, snapshots are saved on `DriveBackupShelf`.
    var customDestinationPath: String? = nil
    var lastRunAt: Date? = nil
    var lastError: String? = nil

    init(
        isEnabled: Bool = false,
        recoveryCodeConfirmed: Bool = false,
        cadence: DriveBackupCadence = .daily,
        retentionLimit: Int = 5,
        targetLibraryIDs: Set<String> = [DriveScheduledBackupConfig.localLibraryID],
        customDestinationPath: String? = nil,
        lastRunAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.recoveryCodeConfirmed = recoveryCodeConfirmed
        self.cadence = cadence
        self.retentionLimit = retentionLimit
        self.targetLibraryIDs = targetLibraryIDs
        self.customDestinationPath = customDestinationPath
        self.lastRunAt = lastRunAt
        self.lastError = lastError
        sanitize()
    }

    var clampedRetentionLimit: Int {
        min(max(retentionLimit, Self.minRetentionLimit), Self.maxRetentionLimit)
    }

    var canRunUnattended: Bool {
        isEnabled && recoveryCodeConfirmed && !targetLibraryIDs.isEmpty
    }

    func isDue(now: Date = Date()) -> Bool {
        guard canRunUnattended else { return false }
        guard let lastRunAt else { return true }
        return now.timeIntervalSince(lastRunAt) >= cadence.intervalSeconds
    }

    mutating func sanitize() {
        retentionLimit = clampedRetentionLimit
        if !recoveryCodeConfirmed {
            isEnabled = false
        }
        if let path = customDestinationPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            customDestinationPath = path
        } else {
            customDestinationPath = nil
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
    static func makeLocalDomain() -> NSFileProviderDomain {
        let domain = NSFileProviderDomain(
            identifier: NSFileProviderDomainIdentifier(rawValue: localDomainRawID),
            displayName: localDisplayName
        )
        domain.supportsSyncingTrash = true
        domain.userInfo = [userInfoKindKey: "local"]
        return domain
    }

    static func makeAccountDomain(did: String, handle: String) -> NSFileProviderDomain {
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

    func loadAccounts() -> [DrivePersistedAccountRecord] {
        guard let data = try? DiskDriveStorage.readBounded(accountsURL, maximum: Self.maxFileBytes),
              let records = try? JSONDecoder().decode([DrivePersistedAccountRecord].self, from: data)
        else { return [] }
        return records
    }

    func saveAccounts(_ accounts: [DrivePersistedAccountRecord]) async throws {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(accounts)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try data.write(to: accountsURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: accountsURL.path)
        }
    }

    func loadConfig() -> DriveFinderConfig {
        guard let data = try? DiskDriveStorage.readBounded(configURL, maximum: Self.maxFileBytes),
              var config = try? JSONDecoder().decode(DriveFinderConfig.self, from: data)
        else { return DriveFinderConfig() }
        config.sanitize()
        return config
    }

    func saveConfig(_ config: DriveFinderConfig) async throws {
        var sanitized = config
        sanitized.sanitize()
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(sanitized)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try data.write(to: configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        }
    }

    func updateConfig(_ mutate: @Sendable (inout DriveFinderConfig) -> Void) async throws -> DriveFinderConfig {
        try await DriveCrossProcessLock.withLock(at: lockURL) {
            try DiskDriveStorage.makePrivateDirectory(root)
            var current = loadConfig()
            mutate(&current)
            current.sanitize()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(current)
            guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
            try data.write(to: configURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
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
        try DiskDriveStorage.makePrivateDirectory(statusDirectory)
        var sanitized = status
        sanitized.boundTransferItems()
        let url = statusURL(for: sanitized.domainID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(sanitized)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func removeStatus(for domainID: String) {
        try? FileManager.default.removeItem(at: statusURL(for: domainID))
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

/// Cross-process notifications carrying only sanitized domain identifiers (no tokens, paths, or filenames).
enum DriveDistributedSignals {
    static let driveDidChange = Notification.Name("blue.catbird.atprotodrive.driveDidChange")
    static let syncRequested = Notification.Name("blue.catbird.atprotodrive.syncRequested")
    static let configDidChange = Notification.Name("blue.catbird.atprotodrive.configDidChange")
    static let authResolved = Notification.Name("blue.catbird.atprotodrive.authResolved")

    static func post(_ name: Notification.Name, domainID: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: domainID,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    static func observe(_ name: Notification.Name, handler: @escaping @Sendable (_ domainID: String?) -> Void) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: nil
        ) { notification in
            handler(notification.object as? String)
        }
    }

    static func removeObserver(_ token: NSObjectProtocol) {
        DistributedNotificationCenter.default().removeObserver(token)
    }
}
