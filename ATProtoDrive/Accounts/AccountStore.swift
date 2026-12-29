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

    struct PersistedAccount: Codable, Equatable, Sendable {
        let id: String
        let handle: String
        let authMode: AuthModeType
    }

    public struct ReconnectRequiredAccount: Identifiable, Hashable, Sendable {
        public let id: String
        public let handle: String
        public let authMode: AuthModeType
        public let reason: String

        public init(
            id: String,
            handle: String,
            authMode: AuthModeType,
            reason: String
        ) {
            self.id = id
            self.handle = handle
            self.authMode = authMode
            self.reason = reason
        }
    }

    public enum OAuthAttemptState: Equatable, Sendable {
        case idle
        case awaitingCallback(targetDID: String?, startedAt: Date, authorizationURL: URL, state: String)
        case succeeded(accountDID: String)
        case failed(targetDID: String?, message: String)
    }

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
    nonisolated public static let defaultMaxConcurrentRestores: Int = DriveBackgroundSyncRunner.defaultMaxConcurrentAccounts

    private static let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
    private let userDefaults: UserDefaults
    private let now: @Sendable () -> Date
    private let vaultStore: (any DriveVaultKeyStore)?
    @ObservationIgnored private var mutationSequence: UInt64 = 0
    @ObservationIgnored private var accountMutationVersion: [String: UInt64] = [:]
    @ObservationIgnored private var activeRestoreGeneration: UInt64 = 0
    @ObservationIgnored private var pendingRestoreAccounts: [PersistedAccount] = []

    public private(set) var accounts: [Account] = []
    public private(set) var reconnectRequiredAccounts: [ReconnectRequiredAccount] = []
    public private(set) var oauthAttemptState: OAuthAttemptState = .idle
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

    public func reconnectRequiredAccount(for did: String) -> ReconnectRequiredAccount? {
        reconnectRequiredAccounts.first(where: { $0.id == did })
    }

    public func isAwaitingOAuth(for did: String) -> Bool {
        if case .awaitingCallback(let targetDID, _, _, _) = oauthAttemptState {
            return targetDID == did
        }
        return false
    }

    public func resetOAuthAttemptState() {
        switch oauthAttemptState {
        case .idle, .succeeded, .failed:
            oauthAttemptState = .idle
        case .awaitingCallback:
            break
        }
    }

    public func cancelActiveOAuthAttempt() {
        if case .awaitingCallback(_, _, _, let state) = oauthAttemptState {
            pendingLogins.removeValue(forKey: state)
        }
        oauthAttemptState = .idle
    }

    nonisolated public static func normalizeHandle(_ rawHandle: String) -> String {
        let trimmed = rawHandle.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutLeadingAt = trimmed.drop(while: { $0 == "@" })
        return String(withoutLeadingAt).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated public static func userFacingErrorMessage(for error: any Error) -> String {
        if let oauthError = error as? DriveOAuthError {
            return oauthError.errorDescription ?? oauthError.localizedDescription
        }
        if error is CancellationError {
            return DriveOAuthError.userCancelled.errorDescription ?? "Sign-in was canceled."
        }
        if let authError = error as? AuthError {
            switch authError {
            case .authorizationFailed:
                return "Authorization failed or the signed-in account DID did not match the requested account. Please try again."
            case .noActiveAccount:
                return "No active account was returned by the authentication session. Please try again."
            default:
                return authError.localizedDescription
            }
        }
        return error.localizedDescription
    }

    private var activeOAuthTargetDID: String? {
        if case .awaitingCallback(let targetDID, _, _, _) = oauthAttemptState {
            return targetDID
        }
        return nil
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
    }

    init(
        userDefaults: UserDefaults = .standard,
        vaultStore: any DriveVaultKeyStore,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.userDefaults = userDefaults
        self.now = now
        self.vaultStore = vaultStore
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
        let normalizedHandle = Self.normalizeHandle(handle)
        let did = try await Self.resolveDID(for: normalizedHandle)
        return try await beginLogin(
            identifier: normalizedHandle,
            expectedDID: did,
            requestedHandle: normalizedHandle
        )
    }

    /// Begin OAuth re-authentication for an existing connected or reconnect-required account's exact DID
    /// without disturbing any other connected accounts.
    public func reconnectAccount(did: String) async throws -> URL {
        try await reconnectAccountChallenge(did: did).authorizationURL
    }

    /// Begin OAuth re-authentication for an existing connected or reconnect-required account's exact DID;
    /// returns both the validated HTTPS authorization URL and state token.
    public func reconnectAccountChallenge(did: String) async throws -> OAuthLoginChallenge {
        if let account = account(for: did) {
            return try await beginLogin(
                identifier: account.id,
                expectedDID: account.id,
                requestedHandle: account.handle
            )
        }
        if let reconnectAccount = reconnectRequiredAccount(for: did) {
            return try await beginLogin(
                identifier: reconnectAccount.id,
                expectedDID: reconnectAccount.id,
                requestedHandle: reconnectAccount.handle
            )
        }
        throw AuthError.noActiveAccount
    }

    /// Runs the complete interactive OAuth sign-in flow using `ASWebAuthenticationSession`.
    @discardableResult
    public func signIn(
        handle: String,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws -> Account {
        let challenge: OAuthLoginChallenge
        do {
            challenge = try await beginLoginChallenge(handle: handle)
        } catch {
            oauthAttemptState = .failed(targetDID: nil, message: Self.userFacingErrorMessage(for: error))
            throw error
        }
        return try await completeInteractiveLogin(challenge: challenge, using: presenter)
    }

    /// Runs the complete interactive OAuth reconnection flow for an existing DID using `ASWebAuthenticationSession`.
    public func reconnect(
        did: String,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws {
        let challenge: OAuthLoginChallenge
        do {
            challenge = try await reconnectAccountChallenge(did: did)
        } catch {
            oauthAttemptState = .failed(targetDID: did, message: Self.userFacingErrorMessage(for: error))
            throw error
        }
        try await completeInteractiveLogin(challenge: challenge, using: presenter)
    }

    /// Presents an already-started OAuth challenge via `presenter` and completes token exchange.
    /// Removes the corresponding `PendingLogin` entry immediately if validation, presentation,
    /// cancellation, or callback handling fails.
    @discardableResult
    public func completeInteractiveLogin(
        challenge: OAuthLoginChallenge,
        using presenter: any OAuthSessionPresenting = ASWebAuthenticationSessionCoordinator.shared
    ) async throws -> Account {
        let targetDID = pendingLogins[challenge.state]?.did ?? activeOAuthTargetDID
        let validURL: URL
        do {
            validURL = try DriveOAuthConfiguration.validateAuthorizationURL(challenge.authorizationURL)
        } catch {
            cancelPendingLogin(state: challenge.state)
            oauthAttemptState = .failed(targetDID: targetDID, message: Self.userFacingErrorMessage(for: error))
            throw error
        }

        let callbackURL: URL
        do {
            callbackURL = try await presenter.authenticate(
                url: validURL,
                callbackScheme: DriveOAuthConfiguration.callbackScheme
            )
        } catch {
            // If the callback already completed via .onOpenURL (e.g. after Reopen Browser), treat it as succeeded.
            if case .succeeded(let succeededDID) = oauthAttemptState,
               targetDID == nil || succeededDID == targetDID,
               let account = account(for: succeededDID) {
                return account
            }
            cancelPendingLogin(state: challenge.state)
            oauthAttemptState = .failed(targetDID: targetDID, message: Self.userFacingErrorMessage(for: error))
            throw error
        }

        do {
            return try await handleCallback(callbackURL)
        } catch {
            cancelPendingLogin(state: challenge.state)
            if case .failed = oauthAttemptState {
                // handleCallback already recorded the failure message.
            } else {
                oauthAttemptState = .failed(targetDID: targetDID, message: Self.userFacingErrorMessage(for: error))
            }
            throw error
        }
    }

    /// Removes a pending login entry immediately (for example, when the user cancels sign-in).
    public func cancelPendingLogin(state: String) {
        pendingLogins.removeValue(forKey: state)
        if case .awaitingCallback(_, _, _, let activeState) = oauthAttemptState, activeState == state {
            oauthAttemptState = .idle
        }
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
            let createdAt = now()
            pendingLogins[state] = PendingLogin(
                client: cabClient,
                did: did,
                requestedHandle: requestedHandle,
                authMode: .cab,
                stateToken: state,
                createdAt: createdAt
            )
            oauthAttemptState = .awaitingCallback(
                targetDID: did,
                startedAt: createdAt,
                authorizationURL: validatedURL,
                state: state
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
            let createdAt = now()
            pendingLogins[state] = PendingLogin(
                client: publicClient,
                did: did,
                requestedHandle: requestedHandle,
                authMode: .publicOAuth,
                stateToken: state,
                createdAt: createdAt
            )
            oauthAttemptState = .awaitingCallback(
                targetDID: did,
                startedAt: createdAt,
                authorizationURL: validatedURL,
                state: state
            )
            return OAuthLoginChallenge(authorizationURL: validatedURL, state: state)
        }
    }


    /// Complete OAuth from an `ASWebAuthenticationSession` or custom-scheme callback URL.
    @discardableResult
    public func handleCallback(_ url: URL) async throws -> Account {
        let referenceDate = now()
        let fallbackTargetDID = activeOAuthTargetDID

        let state: String
        do {
            state = try DriveOAuthConfiguration.validateCallbackURL(url)
        } catch {
            oauthAttemptState = .failed(targetDID: fallbackTargetDID, message: Self.userFacingErrorMessage(for: error))
            throw error
        }

        if let existing = pendingLogins[state], isExpired(existing, referenceDate: referenceDate) {
            pruneExpiredPendingLogins(referenceDate: referenceDate)
            let error = DriveOAuthError.expiredPendingLogin
            oauthAttemptState = .failed(targetDID: existing.did, message: Self.userFacingErrorMessage(for: error))
            throw error
        }

        pruneExpiredPendingLogins(referenceDate: referenceDate)

        guard let pending = pendingLogins.removeValue(forKey: state) else {
            let error = DriveOAuthError.unknownPendingLogin
            oauthAttemptState = .failed(targetDID: fallbackTargetDID, message: Self.userFacingErrorMessage(for: error))
            throw error
        }

        if let callbackError = DriveOAuthConfiguration.callbackError(from: url) {
            oauthAttemptState = .failed(targetDID: pending.did, message: Self.userFacingErrorMessage(for: callbackError))
            throw callbackError
        }

        do {
            return try await completeLogin(pending: pending, url: url)
        } catch {
            oauthAttemptState = .failed(targetDID: pending.did, message: Self.userFacingErrorMessage(for: error))
            throw error
        }
    }

    private func completeLogin(pending: PendingLogin, url: URL) async throws -> Account {
        try await pending.client.handleOAuthCallback(url: url)
        let (storedDID, storedHandle, _) = await pending.client.getActiveAccountInfo()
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

        applyAuthenticatedAccount(account)
        oauthAttemptState = .succeeded(accountDID: did)
        await onAccountAuthenticated?(did)
        return account
    }

    private func recordAccountMutation(for did: String) {
        mutationSequence &+= 1
        accountMutationVersion[did] = mutationSequence
    }

    private func applyAuthenticatedAccount(_ account: Account) {
        recordAccountMutation(for: account.id)
        pendingRestoreAccounts.removeAll { $0.id == account.id }
        reconnectRequiredAccounts.removeAll { $0.id == account.id }
        accounts.removeAll { $0.id == account.id }
        accounts.append(account)
        if activeAccountID == nil {
            activeAccountID = account.id
        }
        savePersistedAccounts()
    }

    enum RestoreAccountOutcome: Sendable {
        case restored(Account)
        case reconnectRequired(reason: String)
    }

    /// Restore persisted sessions on launch (namespace per DID: "atprotodrive.<did>").
    public func restore() async {
        if DriveSharedContainer.isTestingEnvironment() {
            return
        }
        #if DEBUG
        if ProcessInfo.processInfo.environment["ATPROTODRIVE_FIXTURE_MODE"] == "public-browser" {
            return
        }
        #endif
        let accessGroup = sharedAccessGroup
        await restorePersistedAccounts { item in
            let ns = Self.namespace(for: item.id)
            let authMode: AuthMode = (item.authMode == .cab)
                ? .cab(backendURL: Self.cabBackendURL)
                : .publicOAuth
            let clientId = (item.authMode == .cab) ? Self.cabClientId : Self.publicClientId

            do {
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
                guard let activeDID = storedDID else {
                    return .reconnectRequired(reason: "Saved session expired or could not be read from Keychain. Reconnect to continue.")
                }
                guard activeDID == item.id else {
                    return .reconnectRequired(reason: "Stored session DID did not match this saved account. Reconnect to verify your identity.")
                }

                let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
                let credentials = SpaceCredentialManager(client: client, resolver: resolver)

                let account = Account(
                    id: item.id,
                    handle: storedHandle ?? item.handle,
                    client: client,
                    credentials: credentials,
                    authMode: item.authMode
                )
                return .restored(account)
            } catch {
                return .reconnectRequired(reason: "Session restore failed: \(error.localizedDescription)")
            }
        }
    }

    private struct RestoreTaskResult: Sendable {
        let index: Int
        let item: PersistedAccount
        let outcome: RestoreAccountOutcome
    }

    private func restorePersistedAccounts(
        maxConcurrentRestores: Int = AccountStore.defaultMaxConcurrentRestores,
        using restorer: @escaping @Sendable (PersistedAccount) async -> RestoreAccountOutcome
    ) async {
        guard let data = userDefaults.data(forKey: Self.userDefaultsKey),
              let persistedList = try? JSONDecoder().decode([PersistedAccount].self, from: data) else {
            return
        }

        var seenIDs = Set<String>()
        let uniquePersistedList = persistedList.filter { seenIDs.insert($0.id).inserted }

        activeRestoreGeneration &+= 1
        let restoreGeneration = activeRestoreGeneration
        let snapshotStartVersion = mutationSequence
        pendingRestoreAccounts = uniquePersistedList

        let limit = max(1, maxConcurrentRestores)
        var collectedResults: [RestoreTaskResult] = []
        collectedResults.reserveCapacity(uniquePersistedList.count)

        if !uniquePersistedList.isEmpty {
            await withTaskGroup(of: RestoreTaskResult.self) { group in
                var nextIndex = 0

                func enqueueNext(into group: inout TaskGroup<RestoreTaskResult>) {
                    guard nextIndex < uniquePersistedList.count, !Task.isCancelled else { return }
                    let index = nextIndex
                    let item = uniquePersistedList[index]
                    nextIndex += 1
                    group.addTask {
                        let outcome = await restorer(item)
                        return RestoreTaskResult(index: index, item: item, outcome: outcome)
                    }
                }

                for _ in 0..<min(limit, uniquePersistedList.count) {
                    enqueueNext(into: &group)
                }

                while let result = await group.next() {
                    collectedResults.append(result)
                    enqueueNext(into: &group)
                }
            }
        }

        guard activeRestoreGeneration == restoreGeneration else {
            return
        }

        for result in collectedResults.sorted(by: { $0.index < $1.index }) {
            let item = result.item
            pendingRestoreAccounts.removeAll { $0.id == item.id }

            if (accountMutationVersion[item.id] ?? 0) > snapshotStartVersion {
                continue
            }

            switch result.outcome {
            case .restored(let account):
                if (accountMutationVersion[account.id] ?? 0) > snapshotStartVersion {
                    continue
                }
                pendingRestoreAccounts.removeAll { $0.id == account.id }
                reconnectRequiredAccounts.removeAll { $0.id == item.id || $0.id == account.id }
                accounts.removeAll { $0.id == item.id || $0.id == account.id }
                accounts.append(account)
            case .reconnectRequired(let reason):
                accounts.removeAll { $0.id == item.id }
                reconnectRequiredAccounts.removeAll { $0.id == item.id }
                reconnectRequiredAccounts.append(
                    ReconnectRequiredAccount(
                        id: item.id,
                        handle: item.handle,
                        authMode: item.authMode,
                        reason: reason
                    )
                )
            }
        }

        // Preserve unprocessed accounts that were never enqueued due to cancellation,
        // while dropping entries explicitly removed or otherwise mutated since restore began.
        pendingRestoreAccounts.removeAll { (accountMutationVersion[$0.id] ?? 0) > snapshotStartVersion }
        if activeAccountID == nil || !accounts.contains(where: { $0.id == activeAccountID }) {
            activeAccountID = accounts.first?.id
        }
        savePersistedAccounts()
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
        recordAccountMutation(for: id)
        pendingRestoreAccounts.removeAll { $0.id == id }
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
        recordAccountMutation(for: id)
        pendingRestoreAccounts.removeAll { $0.id == id }
        accounts.removeAll { $0.id == id }
        reconnectRequiredAccounts.removeAll { $0.id == id }
        spaceModels.removeValue(forKey: id)
        if case .awaitingCallback(let targetDID, _, _, _) = oauthAttemptState, targetDID == id {
            oauthAttemptState = .idle
        }
        if activeAccountID == id {
            activeAccountID = accounts.first?.id
        }
        userDefaults.removeObject(forKey: SpaceListModel.customSpacesKey(for: id))
        if let resolvedVaultStore = resolvedVaultStoreForRemoval() {
            if accounts.isEmpty && reconnectRequiredAccounts.isEmpty && pendingRestoreAccounts.isEmpty {
                try? resolvedVaultStore.removeAllRecoveryCodes()
            } else {
                var remainingSpaceURIs = Set<String>()
                for remaining in accounts {
                    remainingSpaceURIs.formUnion(spaceURIs(for: remaining.id))
                }
                for remaining in reconnectRequiredAccounts {
                    remainingSpaceURIs.formUnion(spaceURIs(for: remaining.id))
                }
                for remaining in pendingRestoreAccounts {
                    remainingSpaceURIs.formUnion(spaceURIs(for: remaining.id))
                }
                let exclusiveSpaceURIs = removedSpaceURIs.subtracting(remainingSpaceURIs)
                for uri in exclusiveSpaceURIs {
                    try? resolvedVaultStore.removeRecoveryCode(for: uri)
                }
            }
        }
        savePersistedAccounts()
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

    private func savePersistedAccounts() {
        var seen = Set<String>()
        var list: [PersistedAccount] = []
        for account in accounts where seen.insert(account.id).inserted {
            list.append(PersistedAccount(id: account.id, handle: account.handle, authMode: account.authMode))
        }
        for reconnectAccount in reconnectRequiredAccounts where seen.insert(reconnectAccount.id).inserted {
            list.append(PersistedAccount(id: reconnectAccount.id, handle: reconnectAccount.handle, authMode: reconnectAccount.authMode))
        }
        for pendingAccount in pendingRestoreAccounts where seen.insert(pendingAccount.id).inserted {
            list.append(pendingAccount)
        }
        if let data = try? JSONEncoder().encode(list) {
            userDefaults.set(data, forKey: Self.userDefaultsKey)
        }
        if userDefaults === UserDefaults.standard && !DriveSharedContainer.isTestingOrFixtureEnvironment() {
            let mirrored = list.map {
                DrivePersistedAccountRecord(
                    id: $0.id,
                    handle: $0.handle,
                    authMode: $0.authMode == .cab ? "cab" : "publicOAuth"
                )
            }
            Task {
                try? await DriveSharedConfigStore().saveAccounts(mirrored)
            }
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
        recordAccountMutation(for: account.id)
        pendingRestoreAccounts.removeAll { $0.id == account.id }
        reconnectRequiredAccounts.removeAll { $0.id == account.id }
        accounts.removeAll { $0.id == account.id }
        accounts.append(account)
    }

    func applyAuthenticatedAccountForTesting(_ account: Account) {
        applyAuthenticatedAccount(account)
        oauthAttemptState = .succeeded(accountDID: account.id)
    }

    func setAccountsForTesting(_ list: [Account]) {
        for existing in accounts {
            recordAccountMutation(for: existing.id)
        }
        for account in list {
            recordAccountMutation(for: account.id)
            pendingRestoreAccounts.removeAll { $0.id == account.id }
        }
        accounts = list
    }

    func setReconnectRequiredAccountsForTesting(_ list: [ReconnectRequiredAccount]) {
        for existing in reconnectRequiredAccounts {
            recordAccountMutation(for: existing.id)
        }
        for account in list {
            recordAccountMutation(for: account.id)
            pendingRestoreAccounts.removeAll { $0.id == account.id }
        }
        reconnectRequiredAccounts = list
    }

    func setOAuthAttemptStateForTesting(_ state: OAuthAttemptState) {
        oauthAttemptState = state
    }

    func restoreForTesting(
        maxConcurrentRestores: Int = AccountStore.defaultMaxConcurrentRestores,
        using restorer: @escaping @Sendable (PersistedAccount) async -> RestoreAccountOutcome
    ) async {
        await restorePersistedAccounts(
            maxConcurrentRestores: maxConcurrentRestores,
            using: restorer
        )
    }

    func setSpaceModelForTesting(_ model: SpaceListModel, for accountID: String) {
        spaceModels[accountID] = model
    }
#endif
}
