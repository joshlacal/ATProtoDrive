import Foundation
import Petrel

enum DriveSyncAuthError: LocalizedError, Equatable, Sendable {
    case accountNotFound
    case authenticationRequired

    var errorDescription: String? {
        switch self {
        case .accountNotFound:
            "This account is not connected to ATProtoDrive."
        case .authenticationRequired:
            "Open ATProtoDrive to reconnect this account."
        }
    }
}

/// Per-account cache for authenticated clients and remote storage instances.
/// Coalesces concurrent builds for the same DID and coordinates construction
/// and auth-error rebuilds under `DriveCrossProcessLock.withAuthLock`.
actor DriveAuthClientCache<Value: Sendable> {
    private struct Entry {
        let value: Value
        let generation: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: Task<Value, Error>] = [:]
    private var generations: [String: UInt64] = [:]
    private let onEvict: (@Sendable (Value) -> Void)?

    init(onEvict: (@Sendable (Value) -> Void)? = nil) {
        self.onEvict = onEvict
    }

    func getOrCreate(
        for did: String,
        lockURL: URL? = nil,
        lockTimeout: Duration = .seconds(15),
        factory: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let (value, _) = try await getOrCreateWithGeneration(
            for: did,
            lockURL: lockURL,
            lockTimeout: lockTimeout,
            factory: factory
        )
        return value
    }

    func getOrCreateWithGeneration(
        for did: String,
        lockURL: URL? = nil,
        lockTimeout: Duration = .seconds(15),
        factory: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, generation: UInt64) {
        if let existing = entries[did] {
            return (existing.value, existing.generation)
        }
        if let task = inFlight[did] {
            let value = try await task.value
            return (value, generations[did, default: 0])
        }
        let startGeneration = generations[did, default: 0]
        let task = Task<Value, Error> {
            if let lockURL {
                return try await DriveCrossProcessLock.withAuthLock(at: lockURL, timeout: lockTimeout) {
                    try await factory()
                }
            } else {
                return try await factory()
            }
        }
        inFlight[did] = task
        do {
            let value = try await task.value
            if inFlight[did] == task {
                inFlight[did] = nil
            }
            if generations[did, default: 0] == startGeneration {
                entries[did] = Entry(value: value, generation: startGeneration)
            } else {
                onEvict?(value)
            }
            return (value, generations[did, default: startGeneration])
        } catch {
            if inFlight[did] == task {
                inFlight[did] = nil
            }
            throw error
        }
    }

    func rebuildAfterAuthError(
        for did: String,
        failedGeneration: UInt64,
        lockURL: URL? = nil,
        lockTimeout: Duration = .seconds(15),
        factory: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if generations[did, default: 0] != failedGeneration, let existing = entries[did] {
            return existing.value
        }
        if let lockURL {
            return try await DriveCrossProcessLock.withAuthLock(at: lockURL, timeout: lockTimeout) {
                try await self.performRebuild(for: did, failedGeneration: failedGeneration, factory: factory)
            }
        } else {
            return try await performRebuild(for: did, failedGeneration: failedGeneration, factory: factory)
        }
    }

    private func performRebuild(
        for did: String,
        failedGeneration: UInt64,
        factory: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        if generations[did, default: 0] != failedGeneration, let existing = entries[did] {
            return existing.value
        }
        invalidate(for: did)
        let nextGeneration = generations[did, default: 0]
        let value = try await factory()
        if generations[did, default: 0] == nextGeneration {
            entries[did] = Entry(value: value, generation: nextGeneration)
        } else {
            onEvict?(value)
        }
        return value
    }

    func invalidate(for did: String) {
        generations[did, default: 0] &+= 1
        if let removed = entries.removeValue(forKey: did) {
            onEvict?(removed.value)
        }
        inFlight.removeValue(forKey: did)
    }

    func invalidateAll() {
        for did in Set(entries.keys).union(inFlight.keys).union(generations.keys) {
            generations[did, default: 0] &+= 1
        }
        let evicted = Array(entries.values)
        entries.removeAll()
        inFlight.removeAll()
        for entry in evicted {
            onEvict?(entry.value)
        }
    }

    @discardableResult
    func invalidateIfAuthError(_ error: Error, for did: String) -> Bool {
        guard DriveSharedAuthClient.isAuthError(error) else { return false }
        invalidate(for: did)
        return true
    }

    /// Runs `operation` off-actor with a cached value for `did`. If `operation` fails
    /// with an auth or account-change error, coordinates a single rebuild under the
    /// cross-process auth lock and retries `operation` once.
    nonisolated func withValue<T: Sendable>(
        for did: String,
        lockURL: URL? = nil,
        lockTimeout: Duration = .seconds(15),
        factory: @escaping @Sendable () async throws -> Value,
        operation: @Sendable (Value) async throws -> T
    ) async throws -> T {
        let (value, generation) = try await getOrCreateWithGeneration(
            for: did,
            lockURL: lockURL,
            lockTimeout: lockTimeout,
            factory: factory
        )
        do {
            return try await operation(value)
        } catch {
            guard DriveSharedAuthClient.isAuthError(error) else {
                throw error
            }
            let rebuilt = try await rebuildAfterAuthError(
                for: did,
                failedGeneration: generation,
                lockURL: lockURL,
                lockTimeout: lockTimeout,
                factory: factory
            )
            return try await operation(rebuilt)
        }
    }
}

/// Constructs and caches pinned `ATProtoClient` + `SpaceDriveStorage` instances inside
/// the File Provider extension and background sync agent using the shared Keychain access group.
enum DriveSharedAuthClient {
    struct CachedPersonalStorage: Sendable {
        let client: ATProtoClient
        let storage: SpaceDriveStorage
        let authMode: String
    }

    static let cabClientId = "https://atprotodrive.catbird.blue/oauth-client-metadata.json"
    static let publicClientId = "https://atprotodrive.catbird.blue/public-client-metadata.json"
    static let cabBackendURL = URL(string: "https://atprotodrive.catbird.blue")!
    static let redirectUri = "blue.catbird.atprotodrive:/callback"
    static let scope = "atproto space:*?authority=*&collection=*&manage=create&manage=update&manage=delete"

    private static let storageCache = DriveAuthClientCache<CachedPersonalStorage>(onEvict: { cached in
        cached.storage.invalidateUnlockedCache()
    })

    static func namespace(for did: String) -> String {
        "atprotodrive.\(did)"
    }

    static func makePersonalStorage(
        for did: String,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        acquireAuthLock: Bool = true
    ) async throws -> SpaceDriveStorage {
        let lockURL = acquireAuthLock ? DriveCrossProcessLock.authLockURL(forAccountDID: did, locksRoot: locksRoot) : nil
        let cached = try await storageCache.getOrCreate(for: did, lockURL: lockURL) {
            try await buildPersonalStorage(for: did, configStore: configStore)
        }
        return cached.storage
    }

    static func invalidateCachedStorage(for did: String) async {
        await storageCache.invalidate(for: did)
    }

    static func invalidateAllCachedStorage() async {
        await storageCache.invalidateAll()
    }

    @discardableResult
    static func invalidateCachedStorageIfAuthError(_ error: Error, for did: String) async -> Bool {
        await storageCache.invalidateIfAuthError(error, for: did)
    }

    private static func buildPersonalStorage(
        for did: String,
        configStore: DriveSharedConfigStore
    ) async throws -> CachedPersonalStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == did }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let isCAB = record.authMode == "cab"
        let client = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: isCAB ? cabClientId : publicClientId,
                redirectUri: redirectUri,
                scope: scope
            ),
            namespace: namespace(for: did),
            authMode: isCAB ? .cab(backendURL: cabBackendURL) : .publicOAuth,
            accessGroup: DriveSharedContainer.keychainAccessGroup,
            accountSelectionMode: .pinned(did: did)
        )
        let (storedDID, _, _) = await client.getActiveAccountInfo()
        guard storedDID == did else {
            throw DriveSyncAuthError.authenticationRequired
        }
        let storage = try SpaceDriveStorage.personal(client: client, did: did)
        return CachedPersonalStorage(client: client, storage: storage, authMode: record.authMode)
    }

    static func makeTeamDriveStorage(
        spaceURI: String,
        groupDID: String,
        accountDID: String,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore()
    ) async throws -> TeamDriveStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == accountDID }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let ref = try SpaceRef(uriString: spaceURI)
        guard ref.spaceType == DriveV3GroupHost.teamDriveSpaceType, ref.spaceDID == groupDID else {
            throw DriveError.wrongPolicy
        }
        let isCAB = record.authMode == "cab"
        let client = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: isCAB ? cabClientId : publicClientId,
                redirectUri: redirectUri,
                scope: scope
            ),
            namespace: namespace(for: accountDID),
            authMode: isCAB ? .cab(backendURL: cabBackendURL) : .publicOAuth,
            accessGroup: DriveSharedContainer.keychainAccessGroup,
            accountSelectionMode: .pinned(did: accountDID)
        )
        let (storedDID, _, _) = await client.getActiveAccountInfo()
        guard storedDID == accountDID else {
            throw DriveSyncAuthError.authenticationRequired
        }
        let calls = DriveV3ClientCalls(client: client, expectedDID: accountDID)
        return try TeamDriveStorage(space: ref, groupDID: groupDID, calls: calls)
    }

    static func isAuthError(_ error: Error) -> Bool {
        if let auth = error as? DriveSyncAuthError, auth == .authenticationRequired || auth == .accountNotFound {
            return true
        }
        if let drive = error as? DriveError, drive == .disconnected || drive == .accountChanged {
            return true
        }
        if let petrelAuth = error as? AuthError {
            switch petrelAuth {
            case .noActiveAccount, .tokenRefreshFailed, .invalidCredentials, .authorizationFailed:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func isNetworkUnreachableError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENETDOWN, .ENETUNREACH, .ENETRESET, .ECONNABORTED, .ECONNRESET, .ETIMEDOUT, .EHOSTDOWN, .EHOSTUNREACH:
                return true
            default:
                return false
            }
        }
        return false
    }
}
