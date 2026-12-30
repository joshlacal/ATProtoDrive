import Foundation
import Petrel

public enum DriveSyncAuthError: LocalizedError, Equatable, Sendable {
    case accountNotFound
    case authenticationRequired

    public var errorDescription: String? {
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
public actor DriveAuthClientCache<Value: Sendable> {
    private struct Entry {
        let value: Value
        let generation: UInt64
    }

    private struct InFlightEntry {
        let task: Task<Value, Error>
        let generation: UInt64
    }

    private var entries: [String: Entry] = [:]
    private var inFlight: [String: InFlightEntry] = [:]
    private var generations: [String: UInt64] = [:]
    private let onEvict: (@Sendable (Value) -> Void)?

    public init(onEvict: (@Sendable (Value) -> Void)? = nil) {
        self.onEvict = onEvict
    }

    public func getOrCreate(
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

    public func getOrCreateWithGeneration(
        for did: String,
        lockURL: URL? = nil,
        lockTimeout: Duration = .seconds(15),
        factory: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, generation: UInt64) {
        if let existing = entries[did] {
            return (existing.value, existing.generation)
        }
        if let active = inFlight[did] {
            let value = try await active.task.value
            return (value, active.generation)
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
        inFlight[did] = InFlightEntry(task: task, generation: startGeneration)
        do {
            let value = try await task.value
            if inFlight[did]?.task == task {
                inFlight[did] = nil
            }
            if generations[did, default: 0] == startGeneration {
                entries[did] = Entry(value: value, generation: startGeneration)
            } else {
                onEvict?(value)
            }
            return (value, startGeneration)
        } catch {
            if inFlight[did]?.task == task {
                inFlight[did] = nil
            }
            throw error
        }
    }

    public func rebuildAfterAuthError(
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

    public func invalidate(for did: String) {
        generations[did, default: 0] &+= 1
        if let removed = entries.removeValue(forKey: did) {
            onEvict?(removed.value)
        }
        inFlight.removeValue(forKey: did)
    }

    public func invalidateAll() {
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
    public func invalidateIfAuthError(_ error: Error, for did: String) -> Bool {
        guard DriveSharedAuthClient.isAuthError(error) else { return false }
        invalidate(for: did)
        return true
    }

    /// Runs `operation` off-actor with a cached value for `did`. If `operation` fails
    /// with an auth or account-change error, coordinates a single rebuild under the
    /// cross-process auth lock and retries `operation` once.
    nonisolated public func withValue<T: Sendable>(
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
public enum DriveSharedAuthClient {
    public struct CachedPersonalStorage: Sendable {
        public let client: ATProtoClient
        public let storage: any DriveCloudStorage
        public let authMode: String

        public init(client: ATProtoClient, storage: any DriveCloudStorage, authMode: String) {
            self.client = client
            self.storage = storage
            self.authMode = authMode
        }
    }

    public static let cabClientId = DriveOAuthConfiguration.cabClientId
    public static let publicClientId = DriveOAuthConfiguration.publicClientId
    public static let cabBackendURL = DriveOAuthConfiguration.cabBackendURL
    public static let redirectUri = DriveOAuthConfiguration.redirectUri
    /// Every sign-in asks for this. Both client metadata documents must list all of it, or servers refuse the sign-in.
    public static let scope = DriveOAuthConfiguration.scope

    /// Whether these granted scopes let Drive upload files.
    public static func canUpload(_ granted: Set<String>) -> Bool {
        ATProtoScopeSet(rawScopes: granted).allowsBlob(.init(mime: "application/octet-stream"))
    }

    private static let storageCache = DriveAuthClientCache<CachedPersonalStorage>(onEvict: { cached in
        cached.storage.invalidateUnlockedCache()
    })

    public static func namespace(for did: String) -> String {
        DriveOAuthConfiguration.namespace(for: did)
    }

    public typealias PinnedClientFactory = @Sendable (DrivePersistedAccountRecord, String) async throws -> (client: ATProtoClient, storedDID: String?)

    /// The account's drive, in whichever format it has. When the server's limit is reached this storage stops
    /// instead of waiting, because its callers hold a lock that other processes need.
    public static func makePersonalStorage(
        for did: String,
        replica: DriveReplica? = nil,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        locksRoot: URL = DriveSharedContainer.locksRootURL(),
        acquireAuthLock: Bool = true,
        clientFactory: PinnedClientFactory? = nil,
        builder: (@Sendable () async throws -> CachedPersonalStorage)? = nil
    ) async throws -> any DriveCloudStorage {
        let lockURL = acquireAuthLock ? DriveCrossProcessLock.authLockURL(forAccountDID: did, locksRoot: locksRoot) : nil
        let cached = try await storageCache.getOrCreate(for: did, lockURL: lockURL) {
            if let builder {
                return try await builder()
            }
            return try await buildPersonalStorage(
                for: did,
                replica: replica,
                configStore: configStore,
                clientFactory: clientFactory
            )
        }
        return cached.storage
    }

    public static func invalidateCachedStorage(for did: String) async {
        await storageCache.invalidate(for: did)
    }

    public static func invalidateAllCachedStorage() async {
        await storageCache.invalidateAll()
    }

    @discardableResult
    public static func invalidateCachedStorageIfAuthError(_ error: Error, for did: String) async -> Bool {
        await storageCache.invalidateIfAuthError(error, for: did)
    }

    private static func makePinnedClient(
        for record: DrivePersistedAccountRecord,
        expectedDID: String,
        clientFactory: PinnedClientFactory?
    ) async throws -> ATProtoClient {
        let client: ATProtoClient
        let storedDID: String?
        do {
            if let clientFactory {
                (client, storedDID) = try await clientFactory(record, expectedDID)
            } else {
                let isCAB = record.authMode == "cab"
                let initialized = try await ATProtoClient(
                    oauthConfig: OAuthConfig(
                        clientId: isCAB ? cabClientId : publicClientId,
                        redirectUri: redirectUri,
                        scope: scope
                    ),
                    namespace: namespace(for: expectedDID),
                    authMode: isCAB ? .cab(backendURL: cabBackendURL) : .publicOAuth,
                    accessGroup: DriveSharedContainer.keychainAccessGroup,
                    accountSelectionMode: .pinned(did: expectedDID)
                )
                let (activeDID, _, _) = await initialized.getActiveAccountInfo()
                client = initialized
                storedDID = activeDID
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DriveSyncAuthError.authenticationRequired
        }
        guard storedDID == expectedDID else {
            throw DriveSyncAuthError.authenticationRequired
        }
        return client
    }

    private static func buildPersonalStorage(
        for did: String,
        replica: DriveReplica?,
        configStore: DriveSharedConfigStore,
        clientFactory: PinnedClientFactory?
    ) async throws -> CachedPersonalStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == did }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let client = try await makePinnedClient(for: record, expectedDID: did, clientFactory: clientFactory)
        let storage: any DriveCloudStorage
        if let replica {
            let location = try await DriveLocator.live(client: client, did: did)
                .locate(hasCurrentCopy: replica.copiesCurrentDrive())
            if location == .current {
                storage = try SpaceDriveStorage.personal(client: client, did: did)
            } else {
                storage = try DriveV3Storage.personal(client: client, did: did, replica: replica, policy: .stop)
            }
        } else {
            storage = try SpaceDriveStorage.personal(client: client, did: did)
        }
        return CachedPersonalStorage(client: client, storage: storage, authMode: record.authMode)
    }

    public static func makeTeamDriveStorage(
        spaceURI: String,
        groupDID: String,
        accountDID: String,
        replica: DriveReplica? = nil,
        configStore: DriveSharedConfigStore = DriveSharedConfigStore(),
        clientFactory: PinnedClientFactory? = nil
    ) async throws -> TeamDriveStorage {
        guard let record = configStore.loadAccounts().first(where: { $0.id == accountDID }) else {
            throw DriveSyncAuthError.accountNotFound
        }
        let ref = try SpaceRef(uriString: spaceURI)
        guard ref.spaceType == DriveV3GroupHost.teamDriveSpaceType, ref.spaceDID == groupDID else {
            throw DriveError.wrongPolicy
        }
        let client = try await makePinnedClient(for: record, expectedDID: accountDID, clientFactory: clientFactory)
        let calls = DriveV3ClientCalls(client: client, did: accountDID)
        return try TeamDriveStorage(space: ref, groupDID: groupDID, calls: calls, replica: replica)
    }

    public static func isAuthError(_ error: Error) -> Bool {
        if let auth = error as? DriveSyncAuthError, auth == .authenticationRequired || auth == .accountNotFound {
            return true
        }
        if let drive = error as? DriveError, [.disconnected, .accountChanged, .uploadPermissionMissing].contains(drive) {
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

    public static func isNetworkUnreachableError(_ error: Error) -> Bool {
        isNetworkUnreachableError(error, depth: 0)
    }

    private static func isNetworkUnreachableError(_ error: Error, depth: Int) -> Bool {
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
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            switch code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed:
                return true
            default:
                break
            }
        }
        if depth < 2, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isNetworkUnreachableError(underlying, depth: depth + 1)
        }
        return false
    }
}
