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

    @Test("normalizeHandle trims whitespace and strips leading @ characters")
    func testNormalizeHandle() {
        #expect(AccountStore.normalizeHandle("alice.bsky.social") == "alice.bsky.social")
        #expect(AccountStore.normalizeHandle("@alice.bsky.social") == "alice.bsky.social")
        #expect(AccountStore.normalizeHandle("  @@alice.bsky.social  \n") == "alice.bsky.social")
        #expect(AccountStore.normalizeHandle("  did:plc:abc123  ") == "did:plc:abc123")
        #expect(AccountStore.normalizeHandle(" @ ") == "")
    }

    @MainActor
    @Test("handleCallback records observable OAuth attempt failure for browser cancellation, server error, and expired state")
    func testOAuthAttemptStateRecordsCallbackFailuresAndCancellationCleanup() async throws {
        let store = AccountStore()
        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)

        // 1. Browser access_denied callback clears pending login and records failure in oauthAttemptState
        let cancelState = "cancel_callback_state"
        store.registerPendingLoginForTesting(
            state: cancelState,
            client: dummyClient,
            did: "did:plc:alice",
            handle: "alice.bsky.social",
            authMode: .cab
        )
        let cancelURL = URL(string: "blue.catbird.atprotodrive:/callback?error=access_denied&state=\(cancelState)")!
        await #expect(throws: DriveOAuthError.userCancelled) {
            try await store.handleCallback(cancelURL)
        }
        #expect(!store.hasPendingLogin(for: cancelState))
        if case .failed(let targetDID, let message) = store.oauthAttemptState {
            #expect(targetDID == "did:plc:alice")
            #expect(!message.isEmpty)
        } else {
            Issue.record("Expected failed oauthAttemptState after access_denied callback")
        }

        // 2. Server error callback records error description
        let errorState = "server_error_state"
        store.registerPendingLoginForTesting(
            state: errorState,
            client: dummyClient,
            did: "did:plc:bob",
            handle: "bob.bsky.social",
            authMode: .publicOAuth
        )
        let serverErrorURL = URL(string: "blue.catbird.atprotodrive:/callback?error=server_error&error_description=Temporary%20outage&state=\(errorState)")!
        await #expect(throws: DriveOAuthError.authorizationError(code: "server_error", description: "Temporary outage")) {
            try await store.handleCallback(serverErrorURL)
        }
        if case .failed(let targetDID, let message) = store.oauthAttemptState {
            #expect(targetDID == "did:plc:bob")
            #expect(message.contains("Temporary outage"))
        } else {
            Issue.record("Expected failed oauthAttemptState after server_error callback")
        }

        // 3. Canceling active OAuth attempt removes pending login token and resets state to .idle
        let activeState = "active_attempt_state"
        let authURL = URL(string: "https://bsky.social/oauth/authorize?state=\(activeState)")!
        store.registerPendingLoginForTesting(
            state: activeState,
            client: dummyClient,
            did: "did:plc:carol",
            handle: "carol.bsky.social",
            authMode: .cab
        )
        store.setOAuthAttemptStateForTesting(
            .awaitingCallback(targetDID: "did:plc:carol", startedAt: Date(), authorizationURL: authURL, state: activeState)
        )
        #expect(store.isAwaitingOAuth(for: "did:plc:carol"))
        store.cancelActiveOAuthAttempt()
        #expect(!store.hasPendingLogin(for: activeState))
        #expect(store.oauthAttemptState == .idle)
    }

    @MainActor
    @Test("launch restore failure preserves persisted accounts in UserDefaults as reconnect-required entries")
    func testRestoreFailurePreservesPersistedAccountsAsReconnectRequired() async throws {
        let suiteName = "AccountStoreTests.restoreReconnectRequired.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = [
            AccountStore.PersistedAccount(id: "did:plc:alice", handle: "alice.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:bob", handle: "bob.bsky.social", authMode: .publicOAuth)
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let store = AccountStore(userDefaults: defaults)
        await store.restoreForTesting { item in
            if item.id == "did:plc:alice" {
                return .reconnectRequired(reason: "Keychain session expired")
            }
            return .restored(
                AccountStore.Account(
                    id: item.id,
                    handle: item.handle,
                    client: dummyClient,
                    credentials: creds,
                    authMode: item.authMode
                )
            )
        }

        // Bob is restored as active; Alice is preserved as reconnect-required (not dropped).
        #expect(store.accounts.map(\.id) == ["did:plc:bob"])
        #expect(store.reconnectRequiredAccounts.count == 1)
        #expect(store.reconnectRequiredAccounts.first?.id == "did:plc:alice")
        #expect(store.reconnectRequiredAccounts.first?.handle == "alice.bsky.social")
        #expect(store.reconnectRequiredAccounts.first?.reason == "Keychain session expired")

        // UserDefaults still contains both accounts so transient restore failures never delete saved accounts.
        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(Set(savedAccounts.map(\.id)) == Set(["did:plc:alice", "did:plc:bob"]))

        // Removing the reconnect-required account cleans it up from both memory and UserDefaults.
        await store.remove("did:plc:alice")
        #expect(store.reconnectRequiredAccounts.isEmpty)
        let updatedData = try #require(defaults.data(forKey: userDefaultsKey))
        let updatedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: updatedData)
        #expect(updatedAccounts.map(\.id) == ["did:plc:bob"])
    }

    @MainActor
    @Test("delayed launch restore ignores stale outcomes and preserves newer reconnect, addition, and removal")
    func testDelayedRestorePreservesConcurrentReconnectAdditionAndRemoval() async throws {
        actor RestoreGate {
            private var entered = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func arriveAndWait() async {
                entered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !released {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        releaseContinuation = continuation
                    }
                }
            }

            func waitUntilArrived() async {
                if !entered {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        enteredContinuation = continuation
                    }
                }
            }

            func release() {
                released = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let suiteName = "AccountStoreTests.delayedRestore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = [
            AccountStore.PersistedAccount(id: "did:plc:eve", handle: "eve.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:alice", handle: "alice.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:bob", handle: "bob.bsky.social", authMode: .publicOAuth),
            AccountStore.PersistedAccount(id: "did:plc:dave", handle: "dave.bsky.social", authMode: .cab),
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let store = AccountStore(userDefaults: defaults)
        let gate = RestoreGate()

        let restoreTask = Task { @MainActor in
            await store.restoreForTesting { item in
                switch item.id {
                case "did:plc:eve":
                    // Fails before the delayed account suspends; Eve will then be reconnected mid-restore.
                    return .reconnectRequired(reason: "Initial restore failure")
                case "did:plc:alice":
                    await gate.arriveAndWait()
                    // Stale failure arriving after Alice has already reconnected.
                    return .reconnectRequired(reason: "Stale launch restore failure")
                case "did:plc:bob":
                    // Stale restore arriving after Bob was removed mid-restore.
                    return .restored(
                        AccountStore.Account(
                            id: item.id,
                            handle: item.handle,
                            client: dummyClient,
                            credentials: creds,
                            authMode: item.authMode
                        )
                    )
                default:
                    // Unmodified account still records its restore outcome.
                    return .reconnectRequired(reason: "Keychain session expired")
                }
            }
        }

        await gate.waitUntilArrived()

        // 1. Reconnect Alice while launch restore is still awaiting Alice's stale result.
        let reconnectedAlice = AccountStore.Account(
            id: "did:plc:alice",
            handle: "alice.reconnected.bsky.social",
            client: dummyClient,
            credentials: creds,
            authMode: .cab
        )
        store.applyAuthenticatedAccountForTesting(reconnectedAlice)

        // 2. Reconnect Eve after Eve failed earlier in the same restore pass.
        let reconnectedEve = AccountStore.Account(
            id: "did:plc:eve",
            handle: "eve.reconnected.bsky.social",
            client: dummyClient,
            credentials: creds,
            authMode: .cab
        )
        store.applyAuthenticatedAccountForTesting(reconnectedEve)

        // 3. Add a brand-new account (Carol) while launch restore is still in flight.
        let addedCarol = AccountStore.Account(
            id: "did:plc:carol",
            handle: "carol.bsky.social",
            client: dummyClient,
            credentials: creds,
            authMode: .publicOAuth
        )
        store.applyAuthenticatedAccountForTesting(addedCarol)

        // 4. Remove Bob before Bob's stale restore result arrives.
        await store.remove("did:plc:bob")

        await gate.release()
        await restoreTask.value

        // Newer reconnects for Alice and Eve survive; neither is overwritten by stale failures.
        #expect(store.account(for: "did:plc:alice")?.handle == "alice.reconnected.bsky.social")
        #expect(store.reconnectRequiredAccount(for: "did:plc:alice") == nil)
        #expect(store.account(for: "did:plc:eve")?.handle == "eve.reconnected.bsky.social")
        #expect(store.reconnectRequiredAccount(for: "did:plc:eve") == nil)

        // Newly added Carol survives in memory and persistence.
        #expect(store.account(for: "did:plc:carol")?.handle == "carol.bsky.social")

        // Removed Bob is not resurrected by the stale restore result.
        #expect(store.account(for: "did:plc:bob") == nil)
        #expect(store.reconnectRequiredAccount(for: "did:plc:bob") == nil)

        // Unmodified Dave's restore result is still applied.
        #expect(store.reconnectRequiredAccounts.map(\.id) == ["did:plc:dave"])
        #expect(store.reconnectRequiredAccount(for: "did:plc:dave")?.reason == "Keychain session expired")
        #expect(store.accounts.map(\.id) == ["did:plc:alice", "did:plc:eve", "did:plc:carol"])
        #expect(store.activeAccountID == "did:plc:alice")

        // Persisted accounts retain Alice, Eve, Carol, and Dave, and exclude removed Bob.
        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(Set(savedAccounts.map(\.id)) == Set(["did:plc:alice", "did:plc:eve", "did:plc:carol", "did:plc:dave"]))
        #expect(savedAccounts.first(where: { $0.id == "did:plc:alice" })?.handle == "alice.reconnected.bsky.social")
        #expect(savedAccounts.first(where: { $0.id == "did:plc:eve" })?.handle == "eve.reconnected.bsky.social")
    }

    @MainActor
    @Test("restore runs concurrently up to cap of 4, preserves persisted order, and isolates per-account failures")
    func testRestoreConcurrentlyBoundedPreservingOrderAndIsolatingFailures() async throws {
        actor RestoreConcurrencyTracker {
            private var activeCount = 0
            private(set) var peakConcurrent = 0
            private var arrivedFirstWave = 0
            private var firstWaveWaiters: [CheckedContinuation<Void, Never>] = []

            func enterAndAwaitWave(targetWaveSize: Int) async {
                activeCount += 1
                if activeCount > peakConcurrent {
                    peakConcurrent = activeCount
                }
                if arrivedFirstWave < targetWaveSize {
                    arrivedFirstWave += 1
                    if arrivedFirstWave >= targetWaveSize {
                        let waiters = firstWaveWaiters
                        firstWaveWaiters.removeAll()
                        for waiter in waiters {
                            waiter.resume()
                        }
                    } else {
                        await withTaskGroup(of: Void.self) { group in
                            group.addTask {
                                await withCheckedContinuation { continuation in
                                    Task { await self.addWaiter(continuation) }
                                }
                            }
                            group.addTask {
                                try? await Task.sleep(for: .seconds(2))
                            }
                            await group.next()
                            group.cancelAll()
                            await self.releaseWaiters()
                        }
                    }
                }
            }

            func leave() {
                activeCount -= 1
            }

            private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
                if arrivedFirstWave >= AccountStore.defaultMaxConcurrentRestores {
                    continuation.resume()
                } else {
                    firstWaveWaiters.append(continuation)
                }
            }

            private func releaseWaiters() {
                let waiters = firstWaveWaiters
                firstWaveWaiters.removeAll()
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }

        #expect(AccountStore.defaultMaxConcurrentRestores == 4)

        let suiteName = "AccountStoreTests.boundedConcurrentRestore.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = (1...6).map { index in
            AccountStore.PersistedAccount(
                id: "did:plc:acct\(index)",
                handle: "acct\(index).test",
                authMode: index.isMultiple(of: 2) ? .publicOAuth : .cab
            )
        }
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)
        let tracker = RestoreConcurrencyTracker()

        let store = AccountStore(userDefaults: defaults)
        await store.restoreForTesting { item in
            await tracker.enterAndAwaitWave(targetWaveSize: AccountStore.defaultMaxConcurrentRestores)

            // Finish earlier accounts more slowly so completion order is reversed relative to persisted order.
            if let suffix = item.id.last?.wholeNumberValue {
                let delayMs = max(0, (7 - suffix) * 15)
                try? await Task.sleep(for: .milliseconds(delayMs))
            }

            await tracker.leave()

            if item.id == "did:plc:acct2" {
                return .reconnectRequired(reason: "Expired session")
            }

            return .restored(
                AccountStore.Account(
                    id: item.id,
                    handle: item.handle,
                    client: dummyClient,
                    credentials: creds,
                    authMode: item.authMode
                )
            )
        }

        let peak = await tracker.peakConcurrent
        #expect(peak >= 2)
        #expect(peak <= AccountStore.defaultMaxConcurrentRestores)

        // Restored accounts must match the original persistedList order, skipping the failed account.
        #expect(store.accounts.map(\.id) == [
            "did:plc:acct1",
            "did:plc:acct3",
            "did:plc:acct4",
            "did:plc:acct5",
            "did:plc:acct6",
        ])
        #expect(store.activeAccountID == "did:plc:acct1")
        #expect(store.reconnectRequiredAccounts.map(\.id) == ["did:plc:acct2"])
        #expect(store.reconnectRequiredAccount(for: "did:plc:acct2")?.reason == "Expired session")

        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(Set(savedAccounts.map(\.id)) == Set(persisted.map(\.id)))
    }

    @MainActor
    @Test("cancellation while first restorer is suspended preserves unprocessed accounts in UserDefaults for next launch")
    func testRestoreCancellationWhileFirstRestorerSuspendedPreservesUnprocessedAccounts() async throws {
        actor RestoreGate {
            private var entered = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func arriveAndWait() async {
                entered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !released {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        releaseContinuation = continuation
                    }
                }
            }

            func waitUntilArrived() async {
                if !entered {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        enteredContinuation = continuation
                    }
                }
            }

            func release() {
                released = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        actor StartedTracker {
            private var ids: [String] = []

            func record(_ id: String) {
                ids.append(id)
            }

            func snapshot() -> [String] {
                ids
            }
        }

        let suiteName = "AccountStoreTests.restoreCancelMidFlight.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = [
            AccountStore.PersistedAccount(id: "did:plc:alice", handle: "alice.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:bob", handle: "bob.bsky.social", authMode: .publicOAuth),
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let store = AccountStore(userDefaults: defaults)
        let gate = RestoreGate()
        let tracker = StartedTracker()

        let restoreTask = Task { @MainActor in
            await store.restoreForTesting(maxConcurrentRestores: 1) { item in
                await tracker.record(item.id)
                if item.id == "did:plc:alice" {
                    await gate.arriveAndWait()
                }
                return .restored(
                    AccountStore.Account(
                        id: item.id,
                        handle: item.handle,
                        client: dummyClient,
                        credentials: creds,
                        authMode: item.authMode
                    )
                )
            }
        }

        await gate.waitUntilArrived()
        restoreTask.cancel()
        await gate.release()
        await restoreTask.value

        // Cancellation stopped enqueueing the second account while the first was suspended.
        #expect(await tracker.snapshot() == ["did:plc:alice"])
        #expect(store.accounts.map(\.id) == ["did:plc:alice"])
        #expect(store.activeAccountID == "did:plc:alice")
        #expect(store.reconnectRequiredAccounts.isEmpty)

        // Both persisted accounts survive in UserDefaults so the unprocessed account is never dropped.
        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(savedAccounts.map(\.id) == ["did:plc:alice", "did:plc:bob"])
        #expect(savedAccounts.map(\.handle) == ["alice.bsky.social", "bob.bsky.social"])
        #expect(savedAccounts.map(\.authMode) == [.cab, .publicOAuth])

        // Next launch restores the full account list from the same UserDefaults suite.
        let nextLaunchStore = AccountStore(userDefaults: defaults)
        await nextLaunchStore.restoreForTesting { item in
            .restored(
                AccountStore.Account(
                    id: item.id,
                    handle: item.handle,
                    client: dummyClient,
                    credentials: creds,
                    authMode: item.authMode
                )
            )
        }
        #expect(nextLaunchStore.accounts.map(\.id) == ["did:plc:alice", "did:plc:bob"])
        #expect(nextLaunchStore.activeAccountID == "did:plc:alice")
    }

    @MainActor
    @Test("cancellation before first enqueue preserves the entire persisted account list for next launch")
    func testRestoreCancellationBeforeFirstEnqueuePreservesAllPersistedAccounts() async throws {
        actor PreCancelGate {
            private var entered = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func arriveAndWait() async {
                entered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !released {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        releaseContinuation = continuation
                    }
                }
            }

            func waitUntilArrived() async {
                if !entered {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        enteredContinuation = continuation
                    }
                }
            }

            func release() {
                released = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        actor StartedTracker {
            private var ids: [String] = []

            func record(_ id: String) {
                ids.append(id)
            }

            func snapshot() -> [String] {
                ids
            }
        }

        let suiteName = "AccountStoreTests.restoreCancelBeforeEnqueue.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = [
            AccountStore.PersistedAccount(id: "did:plc:alice", handle: "alice.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:bob", handle: "bob.bsky.social", authMode: .publicOAuth),
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let store = AccountStore(userDefaults: defaults)
        let gate = PreCancelGate()
        let tracker = StartedTracker()

        let restoreTask = Task { @MainActor in
            await gate.arriveAndWait()
            await store.restoreForTesting(maxConcurrentRestores: 1) { item in
                await tracker.record(item.id)
                return .restored(
                    AccountStore.Account(
                        id: item.id,
                        handle: item.handle,
                        client: dummyClient,
                        credentials: creds,
                        authMode: item.authMode
                    )
                )
            }
        }

        await gate.waitUntilArrived()
        restoreTask.cancel()
        await gate.release()
        await restoreTask.value

        // Pre-cancelled task never enqueues any account and must not wipe UserDefaults.
        #expect(await tracker.snapshot().isEmpty)
        #expect(store.accounts.isEmpty)
        #expect(store.reconnectRequiredAccounts.isEmpty)
        #expect(store.activeAccountID == nil)

        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(savedAccounts.map(\.id) == ["did:plc:alice", "did:plc:bob"])
        #expect(savedAccounts.map(\.handle) == ["alice.bsky.social", "bob.bsky.social"])
        #expect(savedAccounts.map(\.authMode) == [.cab, .publicOAuth])

        // Next launch restores the full account list from the same UserDefaults suite.
        let nextLaunchStore = AccountStore(userDefaults: defaults)
        await nextLaunchStore.restoreForTesting { item in
            .restored(
                AccountStore.Account(
                    id: item.id,
                    handle: item.handle,
                    client: dummyClient,
                    credentials: creds,
                    authMode: item.authMode
                )
            )
        }
        #expect(nextLaunchStore.accounts.map(\.id) == ["did:plc:alice", "did:plc:bob"])
        #expect(nextLaunchStore.activeAccountID == "did:plc:alice")
    }

    @MainActor
    @Test("cancelled restore preserves unprocessed accounts while still honoring explicit removals")
    func testRestoreCancellationHonorsExplicitRemovalWhilePreservingUnprocessedAccounts() async throws {
        actor RestoreGate {
            private var entered = false
            private var enteredContinuation: CheckedContinuation<Void, Never>?
            private var released = false
            private var releaseContinuation: CheckedContinuation<Void, Never>?

            func arriveAndWait() async {
                entered = true
                enteredContinuation?.resume()
                enteredContinuation = nil
                if !released {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        releaseContinuation = continuation
                    }
                }
            }

            func waitUntilArrived() async {
                if !entered {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        enteredContinuation = continuation
                    }
                }
            }

            func release() {
                released = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let suiteName = "AccountStoreTests.restoreCancelWithRemoval.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let userDefaultsKey = "blue.catbird.atprotodrive.accounts"
        let persisted = [
            AccountStore.PersistedAccount(id: "did:plc:alice", handle: "alice.bsky.social", authMode: .cab),
            AccountStore.PersistedAccount(id: "did:plc:bob", handle: "bob.bsky.social", authMode: .publicOAuth),
            AccountStore.PersistedAccount(id: "did:plc:carol", handle: "carol.bsky.social", authMode: .cab),
        ]
        defaults.set(try JSONEncoder().encode(persisted), forKey: userDefaultsKey)

        let dummyClient = await ATProtoClient(baseURL: URL(string: "https://bsky.social")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: dummyClient))
        let creds = SpaceCredentialManager(client: dummyClient, resolver: resolver)

        let store = AccountStore(userDefaults: defaults)
        let gate = RestoreGate()

        let restoreTask = Task { @MainActor in
            await store.restoreForTesting(maxConcurrentRestores: 1) { item in
                if item.id == "did:plc:alice" {
                    await gate.arriveAndWait()
                }
                return .restored(
                    AccountStore.Account(
                        id: item.id,
                        handle: item.handle,
                        client: dummyClient,
                        credentials: creds,
                        authMode: item.authMode
                    )
                )
            }
        }

        await gate.waitUntilArrived()
        // Explicitly remove Bob while Alice is suspended, then cancel before Carol is enqueued.
        await store.remove("did:plc:bob")
        restoreTask.cancel()
        await gate.release()
        await restoreTask.value

        #expect(store.accounts.map(\.id) == ["did:plc:alice"])
        #expect(store.account(for: "did:plc:bob") == nil)

        // Explicitly removed Bob stays deleted, while restored Alice and unprocessed Carol survive.
        let savedData = try #require(defaults.data(forKey: userDefaultsKey))
        let savedAccounts = try JSONDecoder().decode([AccountStore.PersistedAccount].self, from: savedData)
        #expect(savedAccounts.map(\.id) == ["did:plc:alice", "did:plc:carol"])

        // Next launch restores Alice and Carol without resurrecting Bob.
        let nextLaunchStore = AccountStore(userDefaults: defaults)
        await nextLaunchStore.restoreForTesting { item in
            .restored(
                AccountStore.Account(
                    id: item.id,
                    handle: item.handle,
                    client: dummyClient,
                    credentials: creds,
                    authMode: item.authMode
                )
            )
        }
        #expect(nextLaunchStore.accounts.map(\.id) == ["did:plc:alice", "did:plc:carol"])
    }

    @MainActor
    @Test("startup tasks run BackupStore.reload() and RecentRepositoryStore.restore() concurrently without waiting on account restore")
    func testStartupTasksRunIndependentStoresConcurrently() async throws {
        actor StartupBarrier {
            private var backupsFinished = false
            private var recentsFinished = false
            private var accountsFinished = false
            private var backupsFinishedBeforeAccounts = false
            private var recentsFinishedBeforeAccounts = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func markBackupsFinished() {
                backupsFinished = true
                backupsFinishedBeforeAccounts = !accountsFinished
                resumeIfReady()
            }

            func markRecentsFinished() {
                recentsFinished = true
                recentsFinishedBeforeAccounts = !accountsFinished
                resumeIfReady()
            }

            func waitForIndependentStoresOrTimeout() async {
                if backupsFinished && recentsFinished {
                    return
                }
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        await withCheckedContinuation { continuation in
                            Task { await self.addWaiter(continuation) }
                        }
                    }
                    group.addTask {
                        try? await Task.sleep(for: .seconds(2))
                    }
                    await group.next()
                    group.cancelAll()
                    await self.releaseWaiters()
                }
            }

            func markAccountsFinished() {
                accountsFinished = true
            }

            func snapshot() -> (backupsFirst: Bool, recentsFirst: Bool) {
                (backupsFinishedBeforeAccounts, recentsFinishedBeforeAccounts)
            }

            private func addWaiter(_ continuation: CheckedContinuation<Void, Never>) {
                if backupsFinished && recentsFinished {
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                }
            }

            private func resumeIfReady() {
                guard backupsFinished && recentsFinished else { return }
                releaseWaiters()
            }

            private func releaseWaiters() {
                let pending = waiters
                waiters.removeAll()
                for waiter in pending {
                    waiter.resume()
                }
            }
        }

        let barrier = StartupBarrier()
        let tempBackupsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive-StartupTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBackupsDir) }

        let backupStore = BackupStore(
            rootDirectory: tempBackupsDir,
            listPackagesOperation: { _, _ in [] }
        )

        let persistence = MemoryRecentRepositoryPersistence()
        let seedRecents = RecentRepositoryStore(persistence: persistence)
        await seedRecents.remember(
            OpenedRepositorySummary(
                did: "did:plc:recent1",
                handle: "recent.test",
                pdsURL: URL(string: "https://bsky.social")!,
                sourceAccountDID: nil,
                lastOpenedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        let recentStore = RecentRepositoryStore(persistence: persistence)

        await ATProtoDriveApp.runStartupTasks(
            runLiveStores: true,
            restoreAccountsAndFinder: {
                await barrier.waitForIndependentStoresOrTimeout()
                await barrier.markAccountsFinished()
            },
            reloadBackups: {
                await backupStore.reload()
                await barrier.markBackupsFinished()
            },
            restoreRecentRepositories: {
                await recentStore.restore()
                await barrier.markRecentsFinished()
            }
        )

        let result = await barrier.snapshot()
        #expect(result.backupsFirst)
        #expect(result.recentsFirst)
        #expect(recentStore.entries.map(\.did) == ["did:plc:recent1"])
        #expect(!backupStore.isLoading)

        // In fixture/testing mode (runLiveStores == false), only recentRepositoryStore.restore() runs.
        @MainActor
        final class StartupFlags {
            var liveAccountBranchRan = false
            var liveBackupBranchRan = false
            var fixtureRecentsBranchRan = false
        }
        let flags = StartupFlags()
        await ATProtoDriveApp.runStartupTasks(
            runLiveStores: false,
            restoreAccountsAndFinder: { flags.liveAccountBranchRan = true },
            reloadBackups: { flags.liveBackupBranchRan = true },
            restoreRecentRepositories: { flags.fixtureRecentsBranchRan = true }
        )
        #expect(!flags.liveAccountBranchRan)
        #expect(!flags.liveBackupBranchRan)
        #expect(flags.fixtureRecentsBranchRan)
    }
}
