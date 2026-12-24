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

struct DriveFinderConfig: Codable, Equatable, Sendable {
    var enabledAccountDIDs: Set<String> = []
    var accountHandles: [String: String] = [:]
    var localDriveEnabled: Bool = false
    var backgroundSyncEnabled: Bool = true
    var showMenuBarExtra: Bool = true
    var syncPaused: Bool = false
    var pollIntervalSeconds: Int = 60

    var clampedPollIntervalSeconds: Int {
        min(max(pollIntervalSeconds, 15), 3600)
    }

    mutating func sanitize() {
        pollIntervalSeconds = clampedPollIntervalSeconds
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
        updatedAt: Date = Date()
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
    }
}

enum DriveDomainDescriptor: Equatable, Hashable, Sendable {
    static let localDomainRawID = "local-drive"
    static let localDisplayName = "On My Mac"
    static let userInfoKindKey = "kind"
    static let userInfoAccountDIDKey = "accountDID"

    static func domainRawID(forAccountDID did: String) -> String {
        "account-\(DriveFormat.digest(Data(did.utf8)).prefix(32))"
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
        let url = statusURL(for: status.domainID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(status)
        guard data.count <= Self.maxFileBytes else { throw DriveError.tooLarge }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func removeStatus(for domainID: String) {
        try? FileManager.default.removeItem(at: statusURL(for: domainID))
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
