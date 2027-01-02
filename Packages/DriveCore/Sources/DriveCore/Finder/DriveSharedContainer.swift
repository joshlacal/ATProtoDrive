import Foundation
import Security

/// Resolves the App Group container and Keychain access group shared by
/// `ATProtoDrive.app`, `ATProtoDriveFileProvider.appex`, and `ATProtoDriveSyncAgent`.
public enum DriveSharedContainer {
    public static let fallbackAppGroupIdentifier = "44U2ZPNQPK.blue.catbird.atprotodrive"
    public static let syncAgentPlistName = "blue.catbird.atprotodrive.syncagent.plist"

    #if os(iOS)
    public static func mobileGroups(app: String?, keychain: String?) -> (app: String, keychain: String)? {
        guard let app, let keychain,
              app.hasPrefix("group."), app.count > 6,
              let prefix = keychain.split(separator: ".", omittingEmptySubsequences: false).first,
              prefix.count == 10, prefix.allSatisfy({ $0.isUppercase || $0.isNumber }),
              keychain.count > 11, keychain.contains("."), !keychain.hasSuffix("."),
              !app.contains(".."), !keychain.contains(".."),
              [app, keychain].allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || ".-".contains($0) } })
        else { return nil }
        return (app, keychain)
    }

    private static var groups: (app: String, keychain: String)? {
        mobileGroups(app: Bundle.main.object(forInfoDictionaryKey: "ATProtoDriveAppGroup") as? String,
                     keychain: Bundle.main.object(forInfoDictionaryKey: "ATProtoDriveKeychainGroup") as? String)
    }

    public static var mobileRoot: URL? {
        guard let groups,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groups.app)
        else { return nil }
        // A read-only probe distinguishes an empty shared group from missing access.
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
            kSecAttrService: "blue.catbird.atprotodrive.access-check", kSecAttrAccessGroup: groups.keychain,
            kSecReturnAttributes: true]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecItemNotFound else { return nil }
        return container.appending(path: "ATProtoDrive", directoryHint: .isDirectory)
    }

    public static var appGroupIdentifier: String { groups?.app ?? "" }
    // Never pass nil to Keychain on iOS. nil would select the process's private group.
    public static var keychainAccessGroup: String? { groups?.keychain ?? "invalid.unconfigured" }
    #else
    public static var appGroupIdentifier: String {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "ATProtoDriveAppGroup") as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("$(") {
                return trimmed
            }
        }
        return fallbackAppGroupIdentifier
    }

    public static var keychainAccessGroup: String? {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil),
              let groups = value as? [String],
              let first = groups.first,
              !first.isEmpty,
              !first.contains("$(")
        else {
            return nil
        }
        return first
    }

    #endif

    public static func isTestingEnvironment() -> Bool {
        #if DEBUG
        return isTestingEnvironment(environment: ProcessInfo.processInfo.environment)
        #else
        return false
        #endif
    }

    public static func isTestingEnvironment(environment: [String: String]) -> Bool {
        #if DEBUG
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
        #else
        _ = environment
        return false
        #endif
    }

    public static func isFixtureEnvironment() -> Bool {
        #if DEBUG
        return isFixtureEnvironment(environment: ProcessInfo.processInfo.environment)
        #else
        return false
        #endif
    }

    public static func isTestingOrFixtureEnvironment() -> Bool {
        #if DEBUG
        return isTestingOrFixtureEnvironment(environment: ProcessInfo.processInfo.environment)
        #else
        return false
        #endif
    }

    public static func isTestingOrFixtureEnvironment(environment: [String: String]) -> Bool {
        #if DEBUG
        if isTestingEnvironment(environment: environment) {
            return true
        }
        return isFixtureEnvironment(environment: environment)
        #else
        _ = environment
        return false
        #endif
    }

    public static func isFixtureEnvironment(environment: [String: String]) -> Bool {
        #if DEBUG
        return environment["ATPROTODRIVE_FIXTURE_MODE"] == "public-browser"
            || environment["ATPROTODRIVE_FIXTURE_MODE"] == "drive"
        #else
        _ = environment
        return false
        #endif
    }

    public static func sharedRootURL() -> URL {
        #if os(iOS)
        // Nonthrowing legacy constructors need an inert path. The host and provider
        // also check availability before accepting any operation.
        return mobileRoot ?? URL(fileURLWithPath: "/dev/null/ATProtoDrive")
        #else
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return container.appending(path: "ATProtoDrive", directoryHint: .isDirectory)
        }
        return URL.applicationSupportDirectory.appending(path: "ATProtoDrive", directoryHint: .isDirectory)
        #endif
    }

    public static func libraryRootURL() -> URL {
        sharedRootURL().appending(path: "Library", directoryHint: .isDirectory)
    }

    public static func offlineRootURL() -> URL {
        libraryRootURL().appending(path: "Offline", directoryHint: .isDirectory)
    }

    public static func syncStateRootURL() -> URL {
        sharedRootURL().appending(path: "SyncState", directoryHint: .isDirectory)
    }

    public static func locksRootURL() -> URL {
        sharedRootURL().appending(path: "Locks", directoryHint: .isDirectory)
    }

    public static func legacyLibraryRootURL() -> URL {
        URL.applicationSupportDirectory.appending(path: "ATProtoDrive/Library", directoryHint: .isDirectory)
    }

    /// Migrates an existing pre-App-Group local library into the shared container once.
    /// Safe to call repeatedly: never overwrites an existing shared library.
    public static func migrateLegacyLibraryIfNeeded() {
        guard !isTestingOrFixtureEnvironment() else { return }
        let legacy = legacyLibraryRootURL().standardizedFileURL
        let shared = libraryRootURL().standardizedFileURL
        migrateLegacyLibrary(from: legacy, to: shared, lockRoot: locksRootURL())
    }

    public static func migrateLegacyLibrary(from legacy: URL, to shared: URL, lockRoot: URL) {
        let fm = FileManager.default
        guard legacy.standardizedFileURL != shared.standardizedFileURL else { return }
        guard fm.fileExists(atPath: legacy.path) else { return }

        let markers = ["catalog.json", "Offline", "Encrypted Backups", "Objects"]
        let hasLegacyData = markers.contains { fm.fileExists(atPath: legacy.appendingPathComponent($0).path) }
        guard hasLegacyData else { return }

        let sharedHasData = markers.contains { fm.fileExists(atPath: shared.appendingPathComponent($0).path) }
        if sharedHasData { return }

        do {
            try DiskDriveStorage.makePrivateDirectory(lockRoot)
            try DiskDriveStorage.makePrivateDirectory(shared.deletingLastPathComponent())
            let lockURL = lockRoot.appendingPathComponent("migration.lock")
            let fd = open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return }
            defer { close(fd) }
            while flock(fd, LOCK_EX) != 0 {
                if errno == EINTR { continue }
                return
            }
            defer { flock(fd, LOCK_UN) }

            let stillEmpty = !markers.contains { fm.fileExists(atPath: shared.appendingPathComponent($0).path) }
            guard stillEmpty else { return }

            if fm.fileExists(atPath: shared.path) {
                try copyDirectoryContents(from: legacy, to: shared, fileManager: fm)
            } else {
                do {
                    try fm.moveItem(at: legacy, to: shared)
                } catch {
                    try DiskDriveStorage.makePrivateDirectory(shared)
                    try copyDirectoryContents(from: legacy, to: shared, fileManager: fm)
                }
            }
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shared.path)
        } catch {
            // Preserve the legacy directory untouched on any failure so no data is lost.
        }
    }

    private static func copyDirectoryContents(from source: URL, to destination: URL, fileManager fm: FileManager) throws {
        let stage = destination.deletingLastPathComponent()
            .appendingPathComponent(".migrate-\(UUID().uuidString)", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(stage)
        defer { try? fm.removeItem(at: stage) }
        let items = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        for item in items {
            try fm.copyItem(at: item, to: stage.appendingPathComponent(item.lastPathComponent))
        }
        for item in items {
            let dest = destination.appendingPathComponent(item.lastPathComponent)
            if !fm.fileExists(atPath: dest.path) {
                try fm.moveItem(at: stage.appendingPathComponent(item.lastPathComponent), to: dest)
            }
        }
    }
}
