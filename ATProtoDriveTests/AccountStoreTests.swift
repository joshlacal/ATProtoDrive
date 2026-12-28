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

    @Test("OAuth constants match protocol requirements and exclude wildcard Space mutation grants")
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

        let expectedLibraryScope =
            "space:blue.catbird.drive.library?authority=*&collection=blue.catbird.drive.vault&collection=blue.catbird.drive.revision&collection=blue.catbird.drive.block&manage=create&manage=update&manage=delete"
        let expectedShareScope =
            "space:blue.catbird.drive.share?authority=*&collection=blue.catbird.drive.vault&collection=blue.catbird.drive.revision&collection=blue.catbird.drive.block&manage=create&manage=update&manage=delete"
        let expectedBlobScope = "blob:application/octet-stream"

        #expect(DriveOAuthConfiguration.requestedScopes == ["atproto", expectedLibraryScope, expectedShareScope, expectedBlobScope])
        #expect(AccountStore.scope == "atproto \(expectedLibraryScope) \(expectedShareScope) \(expectedBlobScope)")
        #expect(!AccountStore.scope.contains("space:*?authority=*&collection=*"))
        #expect(!DriveSharedAuthClient.scope.contains("space:*?authority=*&collection=*"))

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
}
