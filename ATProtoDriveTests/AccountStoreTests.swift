//
//  AccountStoreTests.swift
//  ATProtoDriveTests
//

import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("AccountStore Tests")
struct AccountStoreTests {
    @Test("Namespace derivation is isolated per DID")
    func testNamespaceDerivation() {
        let did1 = "did:plc:abc"
        let did2 = "did:plc:xyz"

        #expect(AccountStore.namespace(for: did1) == "atprotodrive.did:plc:abc")
        #expect(AccountStore.namespace(for: did2) == "atprotodrive.did:plc:xyz")
        #expect(AccountStore.namespace(for: did1) != AccountStore.namespace(for: did2))
    }

    @Test("OAuth constants match protocol requirements and live hosted client metadata")
    func testOAuthConstants() throws {
        #expect(AccountStore.cabClientId == DriveOAuthConfiguration.cabClientId)
        #expect(AccountStore.publicClientId == DriveOAuthConfiguration.publicClientId)
        #expect(AccountStore.cabBackendURL == DriveOAuthConfiguration.cabBackendURL)
        #expect(AccountStore.redirectUri == DriveOAuthConfiguration.redirectUri)
        #expect(AccountStore.scope == DriveOAuthConfiguration.scope)

        #expect(DriveSharedAuthClient.cabClientId == DriveOAuthConfiguration.cabClientId)
        #expect(DriveSharedAuthClient.publicClientId == DriveOAuthConfiguration.publicClientId)
        #expect(DriveSharedAuthClient.cabBackendURL == DriveOAuthConfiguration.cabBackendURL)
        #expect(DriveSharedAuthClient.redirectUri == DriveOAuthConfiguration.redirectUri)
        #expect(DriveSharedAuthClient.scope == DriveOAuthConfiguration.scope)

        #expect(DriveOAuthConfiguration.cabClientId == "https://atprotodrive.catbird.blue/oauth-client-metadata.json")
        #expect(DriveOAuthConfiguration.publicClientId == "https://atprotodrive.catbird.blue/public-client-metadata.json")
        #expect(DriveOAuthConfiguration.cabBackendURL == URL(string: "https://atprotodrive.catbird.blue")!)
        #expect(DriveOAuthConfiguration.redirectUri == "blue.catbird.atprotodrive:/callback")

        let expectedSpaceScope = "space:*?authority=*&collection=*&manage=create&manage=update&manage=delete"
        let expectedBlobScope = "blob:application/octet-stream"
        let expectedScope = "atproto \(expectedSpaceScope) \(expectedBlobScope)"

        #expect(DriveOAuthConfiguration.requestedScopes == ["atproto", expectedSpaceScope, expectedBlobScope])
        #expect(DriveOAuthConfiguration.requestedScopes.joined(separator: " ") == DriveOAuthConfiguration.scope)
        #expect(AccountStore.scope == expectedScope)
        #expect(DriveSharedAuthClient.scope == expectedScope)
        #expect(DriveSharedAuthClient.canUpload(Set(DriveOAuthConfiguration.requestedScopes)))

        // Private-use URI scheme redirect URI for discoverable client metadata must be the FQDN reversed
        let cabHost = try #require(URL(string: AccountStore.cabClientId)?.host)
        let publicHost = try #require(URL(string: AccountStore.publicClientId)?.host)
        let expectedScheme = cabHost.split(separator: ".").reversed().joined(separator: ".")
        let publicExpectedScheme = publicHost.split(separator: ".").reversed().joined(separator: ".")

        let redirectURL = try #require(URL(string: AccountStore.redirectUri))
        let redirectScheme = try #require(redirectURL.scheme)

        #expect(redirectScheme == expectedScheme)
        #expect(redirectScheme == publicExpectedScheme)
        #expect(redirectScheme == DriveOAuthConfiguration.callbackScheme)
    }

    @Test("validateAuthorizationURL accepts HTTPS with non-empty host and rejects unsafe schemes")
    func testValidateAuthorizationURL() throws {
        let validLowercase = try #require(URL(string: "https://bsky.social/oauth/authorize?state=abc"))
        let validUppercase = try #require(URL(string: "HTTPS://auth.example.com/authorize?state=xyz"))
        #expect(try DriveOAuthConfiguration.validateAuthorizationURL(validLowercase) == validLowercase)
        #expect(try DriveOAuthConfiguration.validateAuthorizationURL(validUppercase) == validUppercase)

        let rejectedURLs: [URL] = [
            try #require(URL(string: "http://bsky.social/oauth/authorize?state=abc")),
            try #require(URL(string: "file:///Applications/Calculator.app")),
            try #require(URL(string: "javascript:alert(1)")),
            try #require(URL(string: "https:///missing-host")),
            try #require(URL(string: "blue.catbird.atprotodrive:/callback?state=abc")),
        ]

        for badURL in rejectedURLs {
            #expect(throws: DriveOAuthError.invalidAuthorizationURL) {
                try DriveOAuthConfiguration.validateAuthorizationURL(badURL)
            }
        }
    }

    @Test func bothSignInPathsAskForTheSameScope() {
        let wanted = DriveOAuthConfiguration.scope
        #expect(AccountStore.scope == wanted)
        #expect(DriveSharedAuthClient.scope == wanted)
    }

    @Test func grantsDecideWhetherDriveCanUpload() {
        let asked = Set(AccountStore.scope.split(separator: " ").map(String.init))
        #expect(DriveSharedAuthClient.canUpload(asked))
        #expect(DriveSharedAuthClient.canUpload(["atproto", "blob:*/*"]))
        #expect(!DriveSharedAuthClient.canUpload(asked.filter { !$0.hasPrefix("blob:") }))
        #expect(!DriveSharedAuthClient.canUpload(["atproto", "blob:image/*"]))
        // Sessions from before Petrel kept the grants.
        #expect(!DriveSharedAuthClient.canUpload([]))
    }

    @MainActor @Test func anUnknownAccountCannotUpload() async {
        #expect(await !AccountStore().canUpload("did:plc:nobody"))
    }

    @MainActor
    @Test("AccountStore initial state")
    func testInitialState() {
        let store = AccountStore()
        #expect(store.accounts.isEmpty)
        #expect(store.activeAccountID == nil)
        #expect(store.activeAccount == nil)
    }
    @MainActor
    @Test("account(for:) resolves the proper account by DID regardless of activeAccountID")
    func testAccountLookupByDID() async {
        let store = AccountStore()
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let accountA = AccountStore.Account(id: "did:plc:alice", handle: "alice.bsky.social", client: dummyClient, credentials: creds, authMode: .cab)
        let accountB = AccountStore.Account(id: "did:plc:bob", handle: "bob.bsky.social", client: dummyClient, credentials: creds, authMode: .cab)

        store.setAccountsForTesting([accountA, accountB])
        store.activeAccountID = accountA.id

        #expect(store.activeAccount?.id == "did:plc:alice")
        #expect(store.account(for: "did:plc:bob")?.id == "did:plc:bob")
        #expect(store.account(for: "did:plc:bob")?.handle == "bob.bsky.social")
        #expect(store.account(for: "did:plc:nonexistent") == nil)
    }
    @Test("resolveDetailAccount returns owning account when present, nil (never fallback) when absent")
    func testResolveDetailAccount() async throws {
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let accountAlice = AccountStore.Account(id: "did:plc:alice", handle: "alice.bsky.social", client: dummyClient, credentials: creds, authMode: .cab)
        let accountBob = AccountStore.Account(id: "did:plc:bob", handle: "bob.bsky.social", client: dummyClient, credentials: creds, authMode: .cab)
        let accounts = [accountAlice, accountBob]

        let spaceAlice = SpaceItem(
            ref: try SpaceRef(uriString: "at:space/did:plc:alice/com.atproto.simplespace/my-space"),
            accountDID: "did:plc:alice"
        )
        let spaceBob = SpaceItem(
            ref: try SpaceRef(uriString: "at:space/did:plc:bob/com.atproto.simplespace/shared-space"),
            accountDID: "did:plc:bob"
        )
        let spaceCharlie = SpaceItem(
            ref: try SpaceRef(uriString: "at:space/did:plc:charlie/com.atproto.simplespace/orphaned-space"),
            accountDID: "did:plc:charlie"
        )

        // Owning account present -> returns matching account
        let resolvedAlice = AccountStore.resolveDetailAccount(for: spaceAlice, in: accounts)
        #expect(resolvedAlice?.id == "did:plc:alice")

        let resolvedBob = AccountStore.resolveDetailAccount(for: spaceBob, in: accounts)
        #expect(resolvedBob?.id == "did:plc:bob")

        // Owning account absent -> returns nil (NEVER falls back to first/active account)
        let resolvedCharlie = AccountStore.resolveDetailAccount(for: spaceCharlie, in: accounts)
        #expect(resolvedCharlie == nil)

        let resolvedEmpty = AccountStore.resolveDetailAccount(for: spaceAlice, in: [])
        #expect(resolvedEmpty == nil)
    }



    @MainActor
    @Test("AccountStore remove updates accounts and activeAccountID")
    func testRemoveAccount() async throws {
        let suiteName = "AccountStoreTests.remove.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AccountStore(userDefaults: defaults)
        await store.remove("did:plc:nonexistent")
        #expect(store.accounts.isEmpty)
        #expect(store.activeAccountID == nil)
    }

    @MainActor
    @Test("handleCallback rejects wrong scheme, wrong path, missing or unknown state while preserving valid pending entries")
    func testHandleCallbackPreservesPendingLoginsOnInvalidState() async throws {
        let store = AccountStore()
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let legitimateState = "legitimate_state_token_123"

        // Arrange: Register a legitimate pending login flow
        store.registerPendingLoginForTesting(
            state: legitimateState,
            client: dummyClient,
            did: "did:plc:testuser",
            handle: "testuser.bsky.social",
            authMode: .cab
        )

        #expect(store.pendingLoginCount == 1)
        #expect(store.hasPendingLogin(for: legitimateState))

        // Act & Assert 1: Wrong scheme
        let wrongSchemeURL = URL(string: "https://atprotodrive.catbird.blue/callback?code=testcode&state=\(legitimateState)")!
        await #expect(throws: DriveOAuthError.invalidCallbackScheme) {
            try await store.handleCallback(wrongSchemeURL)
        }
        #expect(store.hasPendingLogin(for: legitimateState))

        // Act & Assert 2: Wrong path or unexpected host
        let wrongPathURL = URL(string: "blue.catbird.atprotodrive:/other?code=testcode&state=\(legitimateState)")!
        await #expect(throws: DriveOAuthError.invalidCallbackPath) {
            try await store.handleCallback(wrongPathURL)
        }
        let unexpectedHostURL = URL(string: "blue.catbird.atprotodrive://evil.example/callback?code=testcode&state=\(legitimateState)")!
        await #expect(throws: DriveOAuthError.invalidCallbackPath) {
            try await store.handleCallback(unexpectedHostURL)
        }
        #expect(store.hasPendingLogin(for: legitimateState))

        // Act & Assert 3: Missing or empty state parameter in callback
        let noStateURL = URL(string: "blue.catbird.atprotodrive:/callback?code=testcode")!
        await #expect(throws: DriveOAuthError.missingCallbackState) {
            try await store.handleCallback(noStateURL)
        }
        let emptyStateURL = URL(string: "blue.catbird.atprotodrive:/callback?code=testcode&state=")!
        await #expect(throws: DriveOAuthError.missingCallbackState) {
            try await store.handleCallback(emptyStateURL)
        }
        #expect(store.hasPendingLogin(for: legitimateState))
        #expect(store.pendingLoginCount == 1)

        // Act & Assert 4: Unknown / mismatched state parameter in callback
        let unknownStateURL = URL(string: "blue.catbird.atprotodrive:/callback?code=testcode&state=unknown_unrelated_state")!
        await #expect(throws: DriveOAuthError.unknownPendingLogin) {
            try await store.handleCallback(unknownStateURL)
        }

        #expect(store.hasPendingLogin(for: legitimateState))
        #expect(store.pendingLoginCount == 1)
        #expect(store.accounts.isEmpty)
    }

    @MainActor
    @Test("handleCallback rejects expired pending logins and prunes them without disturbing unexpired entries")
    func testPendingLoginTTLExpirationAndPruning() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        final class ClockBox: @unchecked Sendable {
            var current: Date
            init(_ date: Date) { self.current = date }
        }
        let clock = ClockBox(baseDate)
        let store = AccountStore(now: { clock.current })
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)

        let expiredState = "expired_state_token"
        let freshState = "fresh_state_token"

        store.registerPendingLoginForTesting(
            state: expiredState,
            client: dummyClient,
            did: "did:plc:expired",
            handle: "expired.bsky.social",
            authMode: .cab,
            createdAt: baseDate
        )
        store.registerPendingLoginForTesting(
            state: freshState,
            client: dummyClient,
            did: "did:plc:fresh",
            handle: "fresh.bsky.social",
            authMode: .publicOAuth,
            createdAt: baseDate.addingTimeInterval(AccountStore.pendingLoginTTL / 2)
        )

        // Advance past TTL for expiredState, while freshState remains unexpired
        clock.current = baseDate.addingTimeInterval(AccountStore.pendingLoginTTL + 1)

        let expiredCallback = URL(string: "blue.catbird.atprotodrive:/callback?code=abc&state=\(expiredState)")!
        await #expect(throws: DriveOAuthError.expiredPendingLogin) {
            try await store.handleCallback(expiredCallback)
        }

        #expect(!store.hasPendingLogin(for: expiredState))
        #expect(store.hasPendingLogin(for: freshState))
        #expect(store.pendingLoginCount == 1)

        // Advance past TTL for freshState and verify explicit pruning clears it
        clock.current = baseDate.addingTimeInterval(AccountStore.pendingLoginTTL * 2)
        let prunedCount = store.pruneExpiredPendingLogins()
        #expect(prunedCount == 1)
        #expect(store.pendingLoginCount == 0)
    }

    @MainActor
    @Test("completeInteractiveLogin rejects non-HTTPS authorization URLs before launching session and cleans up pending state")
    func testCompleteInteractiveLoginRejectsNonHTTPSBeforeLaunch() async throws {
        @MainActor
        final class RecordingPresenter: OAuthSessionPresenting {
            var callCount = 0
            func authenticate(url: URL, callbackScheme: String) async throws -> URL {
                callCount += 1
                return URL(string: "\(callbackScheme):/callback?state=unexpected")!
            }
        }

        let store = AccountStore()
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let presenter = RecordingPresenter()
        let state = "unsafe_url_state"

        store.registerPendingLoginForTesting(
            state: state,
            client: dummyClient,
            did: "did:plc:unsafe",
            handle: "unsafe.example",
            authMode: .cab
        )

        let challenge = AccountStore.OAuthLoginChallenge(
            authorizationURL: URL(string: "http://insecure.example/oauth/authorize?state=\(state)")!,
            state: state
        )

        await #expect(throws: DriveOAuthError.invalidAuthorizationURL) {
            try await store.completeInteractiveLogin(challenge: challenge, using: presenter)
        }

        #expect(presenter.callCount == 0)
        #expect(!store.hasPendingLogin(for: state))
    }

    @MainActor
    @Test("Canceling ASWebAuthenticationSession removes only the canceled pending login")
    func testCompleteInteractiveLoginCancellationRemovesPendingLogin() async throws {
        @MainActor
        final class CancelingPresenter: OAuthSessionPresenting {
            var receivedScheme: String?
            func authenticate(url: URL, callbackScheme: String) async throws -> URL {
                receivedScheme = callbackScheme
                throw DriveOAuthError.userCancelled
            }
        }

        let store = AccountStore()
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let presenter = CancelingPresenter()
        let canceledState = "canceled_state"
        let otherState = "other_valid_state"

        store.registerPendingLoginForTesting(
            state: canceledState,
            client: dummyClient,
            did: "did:plc:canceled",
            handle: "canceled.example",
            authMode: .cab
        )
        store.registerPendingLoginForTesting(
            state: otherState,
            client: dummyClient,
            did: "did:plc:other",
            handle: "other.example",
            authMode: .publicOAuth
        )

        let challenge = AccountStore.OAuthLoginChallenge(
            authorizationURL: URL(string: "https://auth.example/oauth/authorize?state=\(canceledState)")!,
            state: canceledState
        )

        await #expect(throws: DriveOAuthError.userCancelled) {
            try await store.completeInteractiveLogin(challenge: challenge, using: presenter)
        }

        #expect(presenter.receivedScheme == DriveOAuthConfiguration.callbackScheme)
        #expect(!store.hasPendingLogin(for: canceledState))
        #expect(store.hasPendingLogin(for: otherState))
        #expect(store.pendingLoginCount == 1)
    }

    @MainActor
    @Test("Live Spaces alpha consent requires a signed test host and explicit opt-in",
          .enabled(if: ProcessInfo.processInfo.environment["ATPROTODRIVE_RUN_LIVE_OAUTH"] == "1"))
    func testLiveLoginSpacesAlpha() async throws {
        let store = AccountStore()
        let authURL = try await store.beginLogin(handle: "josh.spaces-alpha.bsky.network")
        #expect(authURL.host?.contains("bsky") == true || authURL.host?.contains("spaces-alpha") == true || authURL.host?.contains("swan") == true)
        let components = URLComponents(url: authURL, resolvingAgainstBaseURL: false)
        let clientIdItem = components?.queryItems?.first(where: { $0.name == "client_id" })
        #expect(clientIdItem?.value == AccountStore.publicClientId || clientIdItem?.value == AccountStore.cabClientId)
    }

    @MainActor
    @Test("restore discards persisted accounts if stored DID mismatches persisted entry")
    func testRestoreValidatesActiveDID() async throws {
        let suiteName = "AccountStoreTests.restore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let mismatchedAccounts = [
            AccountStore.PersistedAccount(id: "did:plc:alice_persisted", handle: "alice.test", authMode: .publicOAuth)
        ]
        if let data = try? JSONEncoder().encode(mismatchedAccounts) {
            defaults.set(data, forKey: userDefaultsKey)
        }

        let store = AccountStore(userDefaults: defaults)
        await store.restore()

        // Since no actual keychain session exists for did:plc:alice_persisted, client.getActiveAccountInfo() storedDID is nil or mismatch -> accounts is empty
        #expect(store.accounts.isEmpty)
        #expect(store.activeAccountID == nil)
    }

    @MainActor
    @Test("remove(_:) deletes exclusive personal, loaded, and custom Space recovery codes while keeping shared Spaces and preserving vault state and marks")
    func testRemoveAccountCleansUpExclusiveSpacesAndPreservesSharedAndNonSecretState() async throws {
        let suiteName = "AccountStoreTests.multiSpaceCleanup.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let vaultStore = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
        let markStore = KeychainDriveV3MarkStore(accessGroup: accessGroup, backend: backend)
        let store = AccountStore(userDefaults: defaults, vaultStore: vaultStore)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let aliceDID = "did:plc:alice"
        let bobDID = "did:plc:bob"
        let alice = AccountStore.Account(id: aliceDID, handle: "alice.test", client: dummyClient, credentials: creds, authMode: .cab)
        let bob = AccountStore.Account(id: bobDID, handle: "bob.test", client: dummyClient, credentials: creds, authMode: .cab)
        store.setAccountsForTesting([alice, bob])
        store.activeAccountID = aliceDID

        let alicePersonalRef = try DriveLocator.currentSpace(aliceDID)
        let aliceV3PersonalRef = try DriveLocator.v3Space(aliceDID)
        let bobPersonalRef = try DriveLocator.currentSpace(bobDID)
        let bobV3PersonalRef = try DriveLocator.v3Space(bobDID)
        let aliceOnlyTeamRef = try SpaceRef(spaceDID: "did:plc:team-a", spaceType: "blue.catbird.drive.team", skey: "alpha")
        let aliceOnlyCustomRef = try SpaceRef(spaceDID: "did:plc:team-b", spaceType: "blue.catbird.drive.team", skey: "beta")
        let sharedTeamRef = try SpaceRef(spaceDID: "did:plc:team-shared", spaceType: "blue.catbird.drive.team", skey: "shared")
        let sharedCustomRef = try SpaceRef(spaceDID: "did:plc:team-custom", spaceType: "blue.catbird.drive.team", skey: "custom-shared")

        store.setSpaceModelForTesting(
            SpaceListModel(spaces: [
                SpaceItem(ref: aliceOnlyTeamRef, accountDID: aliceDID),
                SpaceItem(ref: sharedTeamRef, accountDID: aliceDID),
            ]),
            for: aliceDID
        )
        store.setSpaceModelForTesting(
            SpaceListModel(spaces: [
                SpaceItem(ref: sharedTeamRef, accountDID: bobDID),
            ]),
            for: bobDID
        )
        SpaceListModel.saveCustomSpaceURIs([aliceOnlyCustomRef.uriString(), sharedCustomRef.uriString()], for: aliceDID, userDefaults: defaults)
        SpaceListModel.saveCustomSpaceURIs([sharedCustomRef.uriString()], for: bobDID, userDefaults: defaults)

        let code = try DriveSpaceCipher.generateRecoveryCode()
        let allURIs = [
            alicePersonalRef.uriString(),
            aliceV3PersonalRef.uriString(),
            bobPersonalRef.uriString(),
            bobV3PersonalRef.uriString(),
            aliceOnlyTeamRef.uriString(),
            aliceOnlyCustomRef.uriString(),
            sharedTeamRef.uriString(),
            sharedCustomRef.uriString(),
        ]
        for uri in allURIs {
            try vaultStore.setRecoveryCode(code, for: uri)
            backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: uri, accessGroup: accessGroup, data: Data(code.utf8))
            try vaultStore.setVaultState(.encrypted, for: uri)
            try markStore.setMark(DriveV3Mark(sequence: 2, digest: Data([1, 2])), for: uri)
        }

        // Remove Alice while Bob remains signed in.
        await store.remove(aliceDID)

        // Exclusive Alice spaces are deleted from both Data Protection and legacy Keychains.
        for uri in [alicePersonalRef.uriString(), aliceV3PersonalRef.uriString(), aliceOnlyTeamRef.uriString(), aliceOnlyCustomRef.uriString()] {
            #expect(try vaultStore.recoveryCode(for: uri) == nil)
            #expect(backend.legacyItem(service: KeychainDriveVaultKeyStore.service, account: uri, accessGroup: accessGroup) == nil)
        }

        // Bob's personal Spaces and shared Spaces still referenced by Bob remain intact.
        for uri in [bobPersonalRef.uriString(), bobV3PersonalRef.uriString(), sharedTeamRef.uriString(), sharedCustomRef.uriString()] {
            #expect(try vaultStore.recoveryCode(for: uri) == code)
        }

        // Non-secret vault state and V3 anti-rollback marks are preserved for all Spaces.
        for uri in allURIs {
            #expect(try vaultStore.vaultState(for: uri) == .encrypted)
            #expect(try markStore.mark(for: uri)?.sequence == 2)
        }

        // Seed an extra orphaned recovery code, then remove the final account (Bob).
        let orphanedURI = "at:space/did:plc:orphan/blue.catbird.drive.team/old"
        try vaultStore.setRecoveryCode(code, for: orphanedURI)
        backend.seedLegacy(service: KeychainDriveVaultKeyStore.service, account: orphanedURI, accessGroup: accessGroup, data: Data(code.utf8))

        await store.remove(bobDID)

        // All recovery codes are purged from both Keychains when the final account is removed.
        for uri in allURIs + [orphanedURI] {
            #expect(try vaultStore.recoveryCode(for: uri) == nil)
            #expect(backend.legacyItem(service: KeychainDriveVaultKeyStore.service, account: uri, accessGroup: accessGroup) == nil)
        }
        #expect(backend.legacyItemCount == 0)

        // Non-secret vault state and V3 anti-rollback marks are still preserved after last-account removal.
        for uri in allURIs {
            #expect(try vaultStore.vaultState(for: uri) == .encrypted)
            #expect(try markStore.mark(for: uri)?.sequence == 2)
        }
    }

    @MainActor
    @Test("restore preserves accounts that fail init, lack a session, or mismatch DID in disconnectedAccounts and manifests")
    func testRestorePreservesFailedAccountsInDisconnectedStateAndManifest() async throws {
        struct TransientInitError: LocalizedError, Sendable {
            var errorDescription: String? { "Keychain temporarily unavailable" }
        }

        let suiteName = "AccountStoreTests.restorePreserves.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let sharedConfigStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))

        let aliceDID = "did:plc:alice_init_fail"
        let bobDID = "did:plc:bob_missing_session"
        let carolDID = "did:plc:carol_mismatch"
        let persisted = [
            AccountStore.PersistedAccount(id: aliceDID, handle: "alice.test", authMode: .cab),
            AccountStore.PersistedAccount(id: bobDID, handle: "bob.test", authMode: .publicOAuth),
            AccountStore.PersistedAccount(id: carolDID, handle: "carol.test", authMode: .cab),
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: "blue.catbird.atprotodrive.accounts")

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let store = AccountStore.makeForTesting(
            userDefaults: defaults,
            sharedConfigStore: sharedConfigStore,
            sessionLoader: { entry, _ in
                switch entry.id {
                case aliceDID:
                    throw TransientInitError()
                case bobDID:
                    return AccountStore.RestoredSession(client: dummyClient, storedDID: nil, storedHandle: nil)
                case carolDID:
                    return AccountStore.RestoredSession(client: dummyClient, storedDID: "did:plc:other", storedHandle: "other.test")
                default:
                    return AccountStore.RestoredSession(client: dummyClient, storedDID: entry.id, storedHandle: entry.handle)
                }
            }
        )

        await store.restore()

        #expect(store.accounts.isEmpty)
        #expect(store.activeAccountID == nil)
        #expect(store.disconnectedAccounts.count == 3)

        let aliceDisconnected = try #require(store.disconnectedAccount(for: aliceDID))
        #expect(aliceDisconnected.handle == "alice.test")
        #expect(aliceDisconnected.authMode == .cab)
        #expect(aliceDisconnected.reason.isPotentiallyTransient == true)
        if case .initializationFailed(let message) = aliceDisconnected.reason {
            #expect(message.contains("Keychain temporarily unavailable"))
        } else {
            Issue.record("Expected initializationFailed for Alice, got \(aliceDisconnected.reason)")
        }

        let bobDisconnected = try #require(store.disconnectedAccount(for: bobDID))
        #expect(bobDisconnected.reason == .missingSession)
        #expect(bobDisconnected.reason.isPotentiallyTransient == false)

        let carolDisconnected = try #require(store.disconnectedAccount(for: carolDID))
        #expect(carolDisconnected.reason == .didMismatch(expected: carolDID, actual: "did:plc:other"))
        #expect(carolDisconnected.reason.isPotentiallyTransient == false)

        // UserDefaults and shared manifest both preserve all three disconnected accounts.
        let savedDefaultsData = try #require(defaults.data(forKey: "blue.catbird.atprotodrive.accounts"))
        let savedDefaults = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedDefaultsData)
        #expect(Set(savedDefaults.map(\.id)) == Set([aliceDID, bobDID, carolDID]))

        let savedManifest = sharedConfigStore.loadAccounts()
        #expect(Set(savedManifest.map(\.id)) == Set([aliceDID, bobDID, carolDID]))
    }

    @MainActor
    @Test("retryRestore promotes a transiently disconnected account without interactive OAuth")
    func testRetryRestorePromotesTransientlyDisconnectedAccount() async throws {
        struct TransientError: LocalizedError, Sendable {
            var errorDescription: String? { "Transient Keychain error" }
        }
        actor RestoreToggle {
            var shouldSucceed = false
            func enableSuccess() { shouldSucceed = true }
            func isSuccessEnabled() -> Bool { shouldSucceed }
        }

        let suiteName = "AccountStoreTests.retryRestore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let sharedConfigStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))

        let aliceDID = "did:plc:alice_transient"
        defaults.set(
            try JSONEncoder().encode([AccountStore.PersistedAccount(id: aliceDID, handle: "alice.test", authMode: .cab)]),
            forKey: "blue.catbird.atprotodrive.accounts"
        )

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let toggle = RestoreToggle()
        let store = AccountStore.makeForTesting(
            userDefaults: defaults,
            sharedConfigStore: sharedConfigStore,
            sessionLoader: { entry, _ in
                if await toggle.isSuccessEnabled() {
                    return AccountStore.RestoredSession(client: dummyClient, storedDID: entry.id, storedHandle: "alice.recovered")
                }
                throw TransientError()
            }
        )

        var authenticatedDIDs: [String] = []
        store.onAccountAuthenticated = { did in
            authenticatedDIDs.append(did)
        }

        await store.restore()
        #expect(store.accounts.isEmpty)
        #expect(store.disconnectedAccounts.map(\.id) == [aliceDID])

        // Still failing -> stays disconnected and returns false.
        #expect(await store.retryRestore(did: aliceDID) == false)
        #expect(store.disconnectedAccounts.map(\.id) == [aliceDID])
        #expect(authenticatedDIDs.isEmpty)

        // Unknown DID returns false.
        #expect(await store.retryRestore(did: "did:plc:unknown") == false)

        // Transient failure clears -> promotes into connected accounts and notifies callback.
        await toggle.enableSuccess()
        #expect(await store.retryRestore(did: aliceDID) == true)
        #expect(store.disconnectedAccounts.isEmpty)
        #expect(store.accounts.map(\.id) == [aliceDID])
        #expect(store.accounts.first?.handle == "alice.recovered")
        #expect(store.activeAccountID == aliceDID)
        #expect(authenticatedDIDs == [aliceDID])
        #expect(sharedConfigStore.loadAccounts().first?.handle == "alice.recovered")
    }

    @MainActor
    @Test("reconnect promotes a disconnected account pinned to its exact DID and preserves it on cancellation")
    func testReconnectDisconnectedAccountPromotesAndHandlesCancellation() async throws {
        @MainActor
        final class ScriptedPresenter: OAuthSessionPresenting {
            let result: Result<URL, Error>
            init(result: Result<URL, Error>) { self.result = result }
            func authenticate(url: URL, callbackScheme: String) async throws -> URL {
                try result.get()
            }
        }
        actor FlowRecorder {
            private(set) var startedDIDs: [String] = []
            func record(_ did: String) { startedDIDs.append(did) }
        }

        let suiteName = "AccountStoreTests.reconnectDisconnected.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let sharedConfigStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))

        let aliceDID = "did:plc:alice_disconnected"
        defaults.set(
            try JSONEncoder().encode([AccountStore.PersistedAccount(id: aliceDID, handle: "alice.test", authMode: .cab)]),
            forKey: "blue.catbird.atprotodrive.accounts"
        )

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let recorder = FlowRecorder()
        let stateToken = "reconnect_state_token"
        let store = AccountStore.makeForTesting(
            userDefaults: defaults,
            sharedConfigStore: sharedConfigStore,
            sessionLoader: { _, _ in
                AccountStore.RestoredSession(client: dummyClient, storedDID: nil, storedHandle: nil)
            },
            oauthFlowStarter: { _, did, _ in
                await recorder.record(did)
                return (
                    client: dummyClient,
                    authURL: URL(string: "https://auth.example/oauth/authorize?state=\(stateToken)")!,
                    state: stateToken,
                    authMode: .cab
                )
            },
            oauthCallbackCompleter: { _, _ in
                (did: aliceDID, handle: "alice.reconnected")
            }
        )

        var authenticatedDIDs: [String] = []
        store.onAccountAuthenticated = { did in
            authenticatedDIDs.append(did)
        }

        await store.restore()
        #expect(store.disconnectedAccounts.map(\.id) == [aliceDID])

        // Cancellation preserves the disconnected account and cleans up pending login state.
        let cancelingPresenter = ScriptedPresenter(result: .failure(DriveOAuthError.userCancelled))
        await #expect(throws: DriveOAuthError.userCancelled) {
            try await store.reconnect(did: aliceDID, using: cancelingPresenter)
        }
        #expect(store.disconnectedAccounts.map(\.id) == [aliceDID])
        #expect(store.accounts.isEmpty)
        #expect(store.pendingLoginCount == 0)

        // Successful reconnect promotes the disconnected account into accounts.
        let callbackURL = URL(string: "blue.catbird.atprotodrive:/callback?code=abc&state=\(stateToken)")!
        let successPresenter = ScriptedPresenter(result: .success(callbackURL))
        try await store.reconnect(did: aliceDID, using: successPresenter)

        #expect(await recorder.startedDIDs == [aliceDID, aliceDID])
        #expect(store.disconnectedAccounts.isEmpty)
        #expect(store.accounts.map(\.id) == [aliceDID])
        #expect(store.accounts.first?.handle == "alice.reconnected")
        #expect(store.activeAccountID == aliceDID)
        #expect(authenticatedDIDs == [aliceDID])
        #expect(sharedConfigStore.loadAccounts().first?.handle == "alice.reconnected")
    }

    @MainActor
    @Test("remove(_:) removes a disconnected account, notifies onAccountRemoved, and preserves other disconnected vault keys")
    func testRemoveDisconnectedAccountCleansStateAndPreservesRemainingVaultKeys() async throws {
        let suiteName = "AccountStoreTests.removeDisconnected.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = try DriveTestDirectory()
        defer { dir.cleanUp() }
        let sharedConfigStore = DriveSharedConfigStore(root: dir.root.appendingPathComponent("SyncState"))

        let backend = MockDriveKeychainBackend()
        let accessGroup = "44U2ZPNQPK.blue.catbird.atprotodrive"
        let vaultStore = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)

        let aliceDID = "did:plc:alice_disc_remove"
        let bobDID = "did:plc:bob_disc_keep"
        defaults.set(
            try JSONEncoder().encode([
                AccountStore.PersistedAccount(id: aliceDID, handle: "alice.test", authMode: .cab),
                AccountStore.PersistedAccount(id: bobDID, handle: "bob.test", authMode: .publicOAuth),
            ]),
            forKey: "blue.catbird.atprotodrive.accounts"
        )

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let store = AccountStore.makeForTesting(
            userDefaults: defaults,
            vaultStore: vaultStore,
            sharedConfigStore: sharedConfigStore,
            sessionLoader: { _, _ in
                AccountStore.RestoredSession(client: dummyClient, storedDID: nil, storedHandle: nil)
            }
        )

        var removedDIDs: [String] = []
        store.onAccountRemoved = { did in
            removedDIDs.append(did)
        }

        await store.restore()
        #expect(Set(store.disconnectedAccounts.map(\.id)) == Set([aliceDID, bobDID]))

        let code = try DriveSpaceCipher.generateRecoveryCode()
        let aliceSpaceURI = try DriveLocator.v3Space(aliceDID).uriString()
        let bobSpaceURI = try DriveLocator.v3Space(bobDID).uriString()
        try vaultStore.setRecoveryCode(code, for: aliceSpaceURI)
        try vaultStore.setRecoveryCode(code, for: bobSpaceURI)

        await store.remove(aliceDID)

        #expect(removedDIDs == [aliceDID])
        #expect(store.disconnectedAccounts.map(\.id) == [bobDID])
        #expect(sharedConfigStore.loadAccounts().map(\.id) == [bobDID])
        #expect(try vaultStore.recoveryCode(for: aliceSpaceURI) == nil)
        #expect(try vaultStore.recoveryCode(for: bobSpaceURI) == code)
    }
}
