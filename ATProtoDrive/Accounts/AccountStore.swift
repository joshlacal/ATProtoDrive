//
//  AccountStore.swift
//  ATProtoDrive
//

import Foundation
import Observation
import Petrel
import SwanSpaces

// MARK: - ClientDIDResolver

final class ClientDIDResolver: DIDResolving, @unchecked Sendable {
    private let client: ATProtoClient

    init(client: ATProtoClient) {
        self.client = client
    }

    func resolveHandleToDID(handle: String) async throws -> String {
        try await client.resolveHandleToDID(handle: handle)
    }

    func resolveDIDToPDSURL(did: String) async throws -> URL {
        try await client.resolveDIDToPDSURL(did: did)
    }

    func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
        let pdsURL = try await client.resolveDIDToPDSURL(did: did)
        return (did, pdsURL)
    }
}

// MARK: - AccountStore

@MainActor
@Observable
public final class AccountStore {
    public enum AuthModeType: String, Codable, Sendable {
        case cab
        case publicOAuth
    }

    public struct Account: Identifiable, Sendable {
        public let id: String          // DID
        public let handle: String
        public let client: ATProtoClient
        public let credentials: SpaceCredentialManager
        public let authMode: AuthModeType

        public init(
            id: String,
            handle: String,
            client: ATProtoClient,
            credentials: SpaceCredentialManager,
            authMode: AuthModeType
        ) {
            self.id = id
            self.handle = handle
            self.client = client
            self.credentials = credentials
            self.authMode = authMode
        }

        func canUpload() async -> Bool {
            DriveSharedAuthClient.canUpload(await client.getGrantedScopes(for: id))
        }
    }

    public enum RestoreFailureReason: Equatable, Hashable, Sendable {
        case missingSession
        case didMismatch(expected: String, actual: String)
        case initializationFailed(String)

        public var summaryTitle: String {
            switch self {
            case .missingSession:
                return "Session missing"
            case .didMismatch:
                return "Session mismatch"
            case .initializationFailed:
                return "Couldn’t restore session"
            }
        }

        public var userDescription: String {
            switch self {
            case .missingSession:
                return "The saved sign-in session is no longer in Keychain. Reconnect this account to resume syncing."
            case .didMismatch:
                return "The saved Keychain session did not match this account. Reconnect to verify your identity."
            case .initializationFailed(let detail):
                return detail.isEmpty
                    ? "ATProtoDrive couldn’t load this account’s Keychain session on launch. Retry Restore or Reconnect."
                    : "ATProtoDrive couldn’t load this account’s session on launch: \(detail)"
            }
        }

        public var isPotentiallyTransient: Bool {
            switch self {
            case .initializationFailed:
                return true
            case .missingSession, .didMismatch:
                return false
            }
        }
    }

    public struct DisconnectedAccount: Identifiable, Equatable, Hashable, Sendable {
        public let id: String          // DID
        public let handle: String
        public let authMode: AuthModeType
        public let reason: RestoreFailureReason
        public let failedAt: Date

        public init(
            id: String,
            handle: String,
            authMode: AuthModeType,
            reason: RestoreFailureReason,
            failedAt: Date = Date()
        ) {
            self.id = id
            self.handle = handle
            self.authMode = authMode
            self.reason = reason
            self.failedAt = failedAt
        }
    }

    struct PersistedAccount: Codable, Equatable, Sendable {
        let id: String
        let handle: String
        let authMode: AuthModeType
    }

    struct RestoredSession: Sendable {
        let client: ATProtoClient
        let storedDID: String?
        let storedHandle: String?
    }

    typealias SessionLoader = @Sendable (PersistedAccount, String?) async throws -> RestoredSession
    typealias OAuthFlowStarter = @Sendable (String, String, String) async throws -> (client: ATProtoClient, authURL: URL, state: String, authMode: AuthModeType)
    typealias OAuthCallbackCompleter = @Sendable (ATProtoClient, URL) async throws -> (did: String?, handle: String?)

    public struct OAuthLoginChallenge: Equatable, Sendable {
        public let authorizationURL: URL
        public let state: String

        public init(authorizationURL: URL, state: String) {
            self.authorizationURL = authorizationURL
            self.state = state
        }
    }

    private struct PendingLogin: Sendable {
        let client: ATProtoClient
        let did: String
        let requestedHandle: String
        let authMode: AuthModeType
        let stateToken: String
        let createdAt: Date
    }

    nonisolated public static let cabClientId = DriveOAuthConfiguration.cabClientId
    nonisolated public static let publicClientId = DriveOAuthConfiguration.publicClientId
    nonisolated public static let cabBackendURL = DriveOAuthConfiguration.cabBackendURL
    nonisolated public static let redirectUri = DriveOAuthConfiguration.redirectUri
    nonisolated public static let scope = DriveOAuthConfiguration.scope
    nonisolated public static let pendingLoginTTL: TimeInterval = DriveOAuthConfiguration.pendingLoginTTL

    private static let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
    private let userDefaults: UserDefaults
    private let now: @Sendable () -> Date
    private let vaultStore: (any DriveVaultKeyStore)?
    private let sharedConfigStore: DriveSharedConfigStore?
    private let sessionLoader: SessionLoader?
    private let oauthFlowStarter: OAuthFlowStarter?
    private let oauthCallbackCompleter: OAuthCallbackCompleter?

    public private(set) var accounts: [Account] = []
    public private(set) var disconnectedAccounts: [DisconnectedAccount] = []
    public private(set) var spaceModels: [String: SpaceListModel] = [:]

    public func spaceModel(for accountID: String) -> SpaceListModel {
        if let existing = spaceModels[accountID] {
            return existing
        }
        let model = SpaceListModel()
        spaceModels[accountID] = model
        return model
    }

    public var activeAccountID: String?
    public var onAccountRemoved: (@MainActor (String) async -> Void)?
    public var onAccountAuthenticated: (@MainActor (String) async -> Void)?

    public func account(for did: String) -> Account? {
        accounts.first(where: { $0.id == did })
    }

    public func disconnectedAccount(for did: String) -> DisconnectedAccount? {
        disconnectedAccounts.first(where: { $0.id == did })
    }

    /// False for an account that signed in before Drive asked to upload. Reconnecting adds the permission.
    func canUpload(_ did: String) async -> Bool {
        guard let account = account(for: did) else { return false }
        return await account.canUpload()
    }

    /// Resolves the specific owning account for a given space item.
    /// If the owning account is not present in `accounts`, returns `nil` (never falls back to another account).
    nonisolated public static func resolveDetailAccount(for space: SpaceItem, in accounts: [Account]) -> Account? {
        accounts.first(where: { $0.id == space.accountDID })
    }


    public var activeAccount: Account? {
        if let activeAccountID, let account = accounts.first(where: { $0.id == activeAccountID }) {
            return account
        }
        return accounts.first
    }
    private var pendingLogins: [String: PendingLogin] = [:]


    public init(
        userDefaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.vaultStore = nil
        self.sharedConfigStore = nil
        self.sessionLoader = nil
        self.oauthFlowStarter = nil
        self.oauthCallbackCompleter = nil
    }

    init(
        userDefaults: UserDefaults = .standard,
        vaultStore: any DriveVaultKeyStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.vaultStore = vaultStore
        self.sharedConfigStore = nil
        self.sessionLoader = nil
        self.oauthFlowStarter = nil
        self.oauthCallbackCompleter = nil
    }

    private init(
        userDefaults: UserDefaults,
        vaultStore: (any DriveVaultKeyStore)?,
        sharedConfigStore: DriveSharedConfigStore?,
        sessionLoader: SessionLoader?,
        oauthFlowStarter: OAuthFlowStarter?,
        oauthCallbackCompleter: OAuthCallbackCompleter?,
        now: @escaping @Sendable () -> Date
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.vaultStore = vaultStore
        self.sharedConfigStore = sharedConfigStore
        self.sessionLoader = sessionLoader
        self.oauthFlowStarter = oauthFlowStarter
        self.oauthCallbackCompleter = oauthCallbackCompleter
    }

    static func makeForTesting(
        userDefaults: UserDefaults = .standard,
        vaultStore: (any DriveVaultKeyStore)? = nil,
        sharedConfigStore: DriveSharedConfigStore? = nil,
        sessionLoader: SessionLoader? = nil,
        oauthFlowStarter: OAuthFlowStarter? = nil,
        oauthCallbackCompleter: OAuthCallbackCompleter? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> AccountStore {
        AccountStore(
            userDefaults: userDefaults,
            vaultStore: vaultStore,
            sharedConfigStore: sharedConfigStore,
            sessionLoader: sessionLoader,
            oauthFlowStarter: oauthFlowStarter,
            oauthCallbackCompleter: oauthCallbackCompleter,
            now: now
        )
    }

    nonisolated public static func namespace(for did: String) -> String {
        DriveOAuthConfiguration.namespace(for: did)
    }

    private static func resolveDID(for handle: String) async throws -> String {
        if handle.starts(with: "did:") {
            return handle
        }
        let resolverClient = try await ATProtoClient(
            oauthConfig: OAuthConfig(
                clientId: publicClientId,
                redirectUri: redirectUri,
                scope: scope
            ),
            namespace: "atprotodrive.resolver",
            authMode: .publicOAuth
        )
        return try await resolverClient.resolveHandleToDID(handle: handle)
    }


    /// Begin OAuth for a handle; returns the validated HTTPS authorization URL to open.
    public func beginLogin(handle: String) async throws -> URL {
        try await beginLoginChallenge(handle: handle).authorizationURL
    }

    /// Begin OAuth for a handle; returns both the validated HTTPS authorization URL and state token.
    public func beginLoginChallenge(handle: String) async throws -> OAuthLoginChallenge {
        let trimmedHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        let did = try await Self.resolveDID(for: trimmedHandle)
        return try await beginLogin(
            identifier: trimmedHandle,
            expectedDID: did,
            requestedHandle: trimmedHandle
        )
    }

    /// Begin OAuth re-authentication for an existing connected account's exact DID
    /// without disturbing any other connected accounts.
    public func reconnectAccount(did: String) async throws -> URL {
        try await reconnectAccountChallenge(did: did).authorizationURL
    }

    /// Begin OAuth re-authentication for an existing connected or disconnected account's exact DID;
    /// returns both the validated HTTPS authorization URL and state token.
    public func reconnectAccountChallenge(did: String) async throws -> OAuthLoginChallenge {
        let targetID: String
        let targetHandle: String
        if let account = account(for: did) {
            targetID = account.id
            targetHandle = account.handle
        } else if let disconnected = disconnectedAccount(for: did) {
            targetID = disconnected.id
            targetHandle = disconnected.handle
        } else {
            throw AuthError.noActiveAccount
        }
        return try await beginLogin(
            identifier: targetID,
            expectedDID: targetID,
            requestedHandle: targetHandle
        )
    }

    /// Runs the complete interactive OAuth sign-in flow using `ASWebAuthenticationSession`.
    public func signIn(
        handle: String,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws {
        let challenge = try await beginLoginChallenge(handle: handle)
        try await completeInteractiveLogin(challenge: challenge, using: presenter)
    }

    /// Runs the complete interactive OAuth reconnection flow for an existing DID using `ASWebAuthenticationSession`.
    public func reconnect(
        did: String,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws {
        let challenge = try await reconnectAccountChallenge(did: did)
        try await completeInteractiveLogin(challenge: challenge, using: presenter)
    }

    /// Presents an already-started OAuth challenge via `presenter` and completes token exchange.
    /// Removes the corresponding `PendingLogin` entry immediately if validation, presentation,
    /// cancellation, or callback handling fails.
    public func completeInteractiveLogin(
        challenge: OAuthLoginChallenge,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws {
        let validURL: URL
        do {
            validURL = try DriveOAuthConfiguration.validateAuthorizationURL(challenge.authorizationURL)
        } catch {
            cancelPendingLogin(state: challenge.state)
            throw error
        }

        let callbackURL: URL
        do {
            callbackURL = try await presenter.authenticate(
                url: validURL,
                callbackScheme: DriveOAuthConfiguration.callbackScheme
            )
        } catch {
            cancelPendingLogin(state: challenge.state)
            throw error
        }

        do {
            try await handleCallback(callbackURL)
        } catch {
            cancelPendingLogin(state: challenge.state)
            throw error
        }
    }

    /// Removes a pending login entry immediately (for example, when the user cancels sign-in).
    public func cancelPendingLogin(state: String) {
        pendingLogins.removeValue(forKey: state)
    }

    /// Removes all pending login entries whose age meets or exceeds `pendingLoginTTL`.
    @discardableResult
    public func pruneExpiredPendingLogins() -> Int {
        pruneExpiredPendingLogins(referenceDate: now())
    }

    @discardableResult
    private func pruneExpiredPendingLogins(referenceDate: Date) -> Int {
        let before = pendingLogins.count
        pendingLogins = pendingLogins.filter { !isExpired($0.value, referenceDate: referenceDate) }
        return before - pendingLogins.count
    }

    private func isExpired(_ pending: PendingLogin, referenceDate: Date) -> Bool {
        referenceDate.timeIntervalSince(pending.createdAt) >= Self.pendingLoginTTL
    }

    private var sharedAccessGroup: String? {
        guard userDefaults === UserDefaults.standard, !DriveSharedContainer.isTestingOrFixtureEnvironment() else {
            return nil
        }
        return DriveSharedContainer.keychainAccessGroup
    }

    private func beginLogin(
        identifier: String,
        expectedDID did: String,
        requestedHandle: String
    ) async throws -> OAuthLoginChallenge {
        pruneExpiredPendingLogins()

        if let oauthFlowStarter {
            let started = try await oauthFlowStarter(identifier, did, requestedHandle)
            let validatedURL = try DriveOAuthConfiguration.validateAuthorizationURL(started.authURL)
            pendingLogins[started.state] = PendingLogin(
                client: started.client,
                did: did,
                requestedHandle: requestedHandle,
                authMode: started.authMode,
                stateToken: started.state,
                createdAt: now()
            )
            return OAuthLoginChallenge(authorizationURL: validatedURL, state: started.state)
        }

        let ns = Self.namespace(for: did)
        let accessGroup = sharedAccessGroup

        // Attempt 1: CAB OAuth flow
        do {
            let cabClient = try await ATProtoClient(
                oauthConfig: OAuthConfig(
                    clientId: Self.cabClientId,
                    redirectUri: Self.redirectUri,
                    scope: Self.scope
                ),
                namespace: ns,
                authMode: .cab(backendURL: Self.cabBackendURL),
                accessGroup: accessGroup
            )

            let (authURL, state) = try await cabClient.startOAuthFlowWithState(identifier: identifier)
            let validatedURL = try DriveOAuthConfiguration.validateAuthorizationURL(authURL)
            pendingLogins[state] = PendingLogin(
                client: cabClient,
                did: did,
                requestedHandle: requestedHandle,
                authMode: .cab,
                stateToken: state,
                createdAt: now()
            )
            return OAuthLoginChallenge(authorizationURL: validatedURL, state: state)
        } catch AuthError.nativeClientNoneAuthRequired {
            // Attempt 2: Public OAuth fallback (triggered ONLY on native/none client-metadata rejection)
            let publicClient = try await ATProtoClient(
                oauthConfig: OAuthConfig(
                    clientId: Self.publicClientId,
                    redirectUri: Self.redirectUri,
                    scope: Self.scope
                ),
                namespace: ns,
                authMode: .publicOAuth,
                accessGroup: accessGroup
            )

            let (authURL, state) = try await publicClient.startOAuthFlowWithState(identifier: identifier)
            let validatedURL = try DriveOAuthConfiguration.validateAuthorizationURL(authURL)
            pendingLogins[state] = PendingLogin(
                client: publicClient,
                did: did,
                requestedHandle: requestedHandle,
                authMode: .publicOAuth,
                stateToken: state,
                createdAt: now()
            )
            return OAuthLoginChallenge(authorizationURL: validatedURL, state: state)
        }
    }


    /// Complete OAuth from an `ASWebAuthenticationSession` callback URL.
    public func handleCallback(_ url: URL) async throws {
        let referenceDate = now()
        let state = try DriveOAuthConfiguration.validateCallbackURL(url)

        if let existing = pendingLogins[state], isExpired(existing, referenceDate: referenceDate) {
            pruneExpiredPendingLogins(referenceDate: referenceDate)
            throw DriveOAuthError.expiredPendingLogin
        }

        pruneExpiredPendingLogins(referenceDate: referenceDate)

        guard let pending = pendingLogins.removeValue(forKey: state) else {
            throw DriveOAuthError.unknownPendingLogin
        }

        try await completeLogin(pending: pending, url: url)
    }

    private func completeLogin(pending: PendingLogin, url: URL) async throws {
        let storedDID: String?
        let storedHandle: String?
        if let oauthCallbackCompleter {
            (storedDID, storedHandle) = try await oauthCallbackCompleter(pending.client, url)
        } else {
            try await pending.client.handleOAuthCallback(url: url)
            let (activeDID, activeHandle, _) = await pending.client.getActiveAccountInfo()
            storedDID = activeDID
            storedHandle = activeHandle
        }
        guard let did = storedDID ?? (pending.did.isEmpty ? nil : pending.did) else {
            throw AuthError.noActiveAccount
        }

        // If authorization server returned a different DID than pre-resolved and keychained, clean up and fail fast
        if !pending.did.isEmpty && did != pending.did {
            try? await pending.client.logout()
            throw AuthError.authorizationFailed
        }

        let resolvedHandle = storedHandle ?? pending.requestedHandle
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: pending.client))
        let credentials = SpaceCredentialManager(client: pending.client, resolver: resolver)

        let account = Account(
            id: did,
            handle: resolvedHandle,
            client: pending.client,
            credentials: credentials,
            authMode: pending.authMode
        )

        disconnectedAccounts.removeAll { $0.id == did }
        accounts.removeAll { $0.id == did }
        accounts.append(account)
        if activeAccountID == nil {
            activeAccountID = did
        }

        await savePersistedAccounts()
        await onAccountAuthenticated?(did)
    }

    private enum RestoreAttemptResult {
        case connected(Account)
        case disconnected(DisconnectedAccount)
    }

    private func attemptRestore(_ item: PersistedAccount) async -> RestoreAttemptResult {
        let accessGroup = sharedAccessGroup
        do {
            let session: RestoredSession
            if let sessionLoader {
                session = try await sessionLoader(item, accessGroup)
            } else {
                let ns = Self.namespace(for: item.id)
                let authMode: AuthMode = (item.authMode == .cab)
                    ? .cab(backendURL: Self.cabBackendURL)
                    : .publicOAuth
                let clientId = (item.authMode == .cab) ? Self.cabClientId : Self.publicClientId
                let client = try await ATProtoClient(
                    oauthConfig: OAuthConfig(
                        clientId: clientId,
                        redirectUri: Self.redirectUri,
                        scope: Self.scope
                    ),
                    namespace: ns,
                    authMode: authMode,
                    accessGroup: accessGroup
                )
                let (storedDID, storedHandle, _) = await client.getActiveAccountInfo()
                session = RestoredSession(client: client, storedDID: storedDID, storedHandle: storedHandle)
            }

            guard let activeDID = session.storedDID else {
                return .disconnected(DisconnectedAccount(
                    id: item.id,
                    handle: item.handle,
                    authMode: item.authMode,
                    reason: .missingSession,
                    failedAt: now()
                ))
            }

            guard activeDID == item.id else {
                return .disconnected(DisconnectedAccount(
                    id: item.id,
                    handle: item.handle,
                    authMode: item.authMode,
                    reason: .didMismatch(expected: item.id, actual: activeDID),
                    failedAt: now()
                ))
            }

            let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: session.client))
            let credentials = SpaceCredentialManager(client: session.client, resolver: resolver)

            let account = Account(
                id: item.id,
                handle: session.storedHandle ?? item.handle,
                client: session.client,
                credentials: credentials,
                authMode: item.authMode
            )
            return .connected(account)
        } catch {
            return .disconnected(DisconnectedAccount(
                id: item.id,
                handle: item.handle,
                authMode: item.authMode,
                reason: .initializationFailed(error.localizedDescription),
                failedAt: now()
            ))
        }
    }

    /// Restore persisted sessions on launch (namespace per DID: "atprotodrive.<did>").
    /// Accounts that fail initialization or DID verification are preserved in `disconnectedAccounts`
    /// and never erased from `UserDefaults` or `DriveSharedConfigStore`.
    public func restore() async {
        if sessionLoader == nil {
            if DriveSharedContainer.isTestingEnvironment() {
                return
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["ATPROTODRIVE_FIXTURE_MODE"] == "public-browser" {
                return
            }
            #endif
        }
        guard let data = userDefaults.data(forKey: Self.userDefaultsKey),
              let persistedList = try? JSONDecoder().decode([PersistedAccount].self, from: data) else {
            return
        }

        var restored: [Account] = []
        var disconnected: [DisconnectedAccount] = []
        var seen = Set<String>()

        for item in persistedList where seen.insert(item.id).inserted {
            switch await attemptRestore(item) {
            case .connected(let account):
                restored.append(account)
            case .disconnected(let failed):
                disconnected.append(failed)
            }
        }

        accounts = restored
        disconnectedAccounts = disconnected
        if activeAccountID == nil || !accounts.contains(where: { $0.id == activeAccountID }) {
            activeAccountID = accounts.first?.id
        }
        await savePersistedAccounts()
    }

    /// Retries restoring an existing Keychain session for a disconnected account without
    /// launching an interactive OAuth sign-in flow.
    @discardableResult
    public func retryRestore(did: String) async -> Bool {
        if account(for: did) != nil {
            return true
        }
        guard let disconnected = disconnectedAccount(for: did) else {
            return false
        }
        let item = PersistedAccount(
            id: disconnected.id,
            handle: disconnected.handle,
            authMode: disconnected.authMode
        )
        switch await attemptRestore(item) {
        case .connected(let restoredAccount):
            disconnectedAccounts.removeAll { $0.id == did }
            accounts.removeAll { $0.id == did }
            accounts.append(restoredAccount)
            if activeAccountID == nil {
                activeAccountID = did
            }
            await savePersistedAccounts()
            await onAccountAuthenticated?(did)
            return true
        case .disconnected(let updatedFailure):
            if let index = disconnectedAccounts.firstIndex(where: { $0.id == did }) {
                disconnectedAccounts[index] = updatedFailure
            } else {
                disconnectedAccounts.append(updatedFailure)
            }
            await savePersistedAccounts()
            return false
        }
    }

    /// Remove an account only after parking and cancellation-fencing every exact-account transfer.
    public func removeAccountSafely(
        did: String,
        parkTransfers: @MainActor (Set<String>) async -> Void
    ) async {
        await parkTransfers(Set([did]))
        await remove(did)
    }

    public func remove(_ id: String) async {
        pendingLogins = pendingLogins.filter { $0.value.did != id }
        let removedSpaceURIs = spaceURIs(for: id)
        if let account = accounts.first(where: { $0.id == id }) {
            if let model = spaceModels[id] {
                for space in model.spaces {
                    await account.credentials.invalidate(space.ref)
                }
            }
            try? await account.client.logout()
        }
        accounts.removeAll { $0.id == id }
        disconnectedAccounts.removeAll { $0.id == id }
        spaceModels.removeValue(forKey: id)
        if activeAccountID == id {
            activeAccountID = accounts.first?.id
        }
        userDefaults.removeObject(forKey: SpaceListModel.customSpacesKey(for: id))
        if let resolvedVaultStore = resolvedVaultStoreForRemoval() {
            if accounts.isEmpty && disconnectedAccounts.isEmpty {
                try? resolvedVaultStore.removeAllRecoveryCodes()
            } else {
                var remainingSpaceURIs = Set<String>()
                for remaining in accounts {
                    remainingSpaceURIs.formUnion(spaceURIs(for: remaining.id))
                }
                for remaining in disconnectedAccounts {
                    remainingSpaceURIs.formUnion(spaceURIs(for: remaining.id))
                }
                let exclusiveSpaceURIs = removedSpaceURIs.subtracting(remainingSpaceURIs)
                for uri in exclusiveSpaceURIs {
                    try? resolvedVaultStore.removeRecoveryCode(for: uri)
                }
            }
        }
        await savePersistedAccounts()
        await onAccountRemoved?(id)
    }

    private func resolvedVaultStoreForRemoval() -> (any DriveVaultKeyStore)? {
        if let vaultStore {
            return vaultStore
        }
        guard userDefaults === UserDefaults.standard && !DriveSharedContainer.isTestingOrFixtureEnvironment() else {
            return nil
        }
        return KeychainDriveVaultKeyStore()
    }

    private func spaceURIs(for accountID: String) -> Set<String> {
        var uris = Set<String>()
        if let personalRef = try? DriveLocator.currentSpace(accountID) {
            uris.insert(personalRef.uriString())
        }
        if let v3PersonalRef = try? DriveLocator.v3Space(accountID) {
            uris.insert(v3PersonalRef.uriString())
        }
        if let model = spaceModels[accountID] {
            for space in model.spaces {
                uris.insert(space.ref.uriString())
            }
        }
        for uri in SpaceListModel.loadCustomSpaceURIs(for: accountID, userDefaults: userDefaults) {
            if let ref = try? SpaceRef(uriString: uri) {
                uris.insert(ref.uriString())
            } else if !uri.isEmpty {
                uris.insert(uri)
            }
        }
        return uris
    }

    private func allPersistedAccounts() -> [PersistedAccount] {
        var seen = Set<String>()
        var result: [PersistedAccount] = []
        result.reserveCapacity(accounts.count + disconnectedAccounts.count)
        for account in accounts where seen.insert(account.id).inserted {
            result.append(PersistedAccount(id: account.id, handle: account.handle, authMode: account.authMode))
        }
        for disconnected in disconnectedAccounts where seen.insert(disconnected.id).inserted {
            result.append(PersistedAccount(id: disconnected.id, handle: disconnected.handle, authMode: disconnected.authMode))
        }
        return result
    }

    private func savePersistedAccounts() async {
        let list = allPersistedAccounts()
        if let data = try? JSONEncoder().encode(list) {
            userDefaults.set(data, forKey: Self.userDefaultsKey)
        }
        let targetConfigStore: DriveSharedConfigStore?
        if let sharedConfigStore {
            targetConfigStore = sharedConfigStore
        } else if userDefaults === UserDefaults.standard && !DriveSharedContainer.isTestingOrFixtureEnvironment() {
            targetConfigStore = DriveSharedConfigStore()
        } else {
            targetConfigStore = nil
        }
        if let targetConfigStore {
            let mirrored = list.map {
                DrivePersistedAccountRecord(
                    id: $0.id,
                    handle: $0.handle,
                    authMode: $0.authMode == .cab ? "cab" : "publicOAuth"
                )
            }
            try? await targetConfigStore.saveAccounts(mirrored)
        }
    }

#if DEBUG
    var pendingLoginCount: Int {
        pendingLogins.count
    }

    var firstPendingStateToken: String? {
        pendingLogins.keys.first
    }

    func hasPendingLogin(for state: String) -> Bool {
        pendingLogins[state] != nil
    }

    func registerPendingLoginForTesting(
        state: String,
        client: ATProtoClient,
        did: String,
        handle: String,
        authMode: AuthModeType,
        createdAt: Date? = nil
    ) {
        pendingLogins[state] = PendingLogin(
            client: client,
            did: did,
            requestedHandle: handle,
            authMode: authMode,
            stateToken: state,
            createdAt: createdAt ?? now()
        )
    }

    func addAccountForTesting(_ account: Account) {
        accounts.append(account)
    }

    func setAccountsForTesting(_ list: [Account]) {
        accounts = list
    }

    func setDisconnectedAccountsForTesting(_ list: [DisconnectedAccount]) {
        disconnectedAccounts = list
    }

    func setSpaceModelForTesting(_ model: SpaceListModel, for accountID: String) {
        spaceModels[accountID] = model
    }
#endif
}
