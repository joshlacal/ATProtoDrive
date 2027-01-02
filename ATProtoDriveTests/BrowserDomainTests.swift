import DriveCore
import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("Browser domain")
struct BrowserDomainTests {
    @Test("public and permissioned resources cannot share an unqualified identity")
    func qualifiedResourceIdentity() {
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let publicScope = RepositoryScope.publicRepository(
            did: did,
            pdsURL: URL(string: "https://pds.example")!
        )
        let spaceScope = RepositoryScope.permissionedSpace(
            spaceURI: "at:space/did:plc:z72i7hdynmk6r22z27h6tvur/place.swan.drive/main",
            writerDID: did,
            accountDID: did
        )
        let cid = "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"
        #expect(BlobLocator(scope: publicScope, cid: cid).stableID !=
                BlobLocator(scope: spaceScope, cid: cid).stableID)
        #expect(publicScope.accessClassification == .publicRepository(did: did))
    }

    @MainActor
    @Test("browser sessions isolate windows")
    func windowIsolation() {
        let first = BrowserSession()
        let second = BrowserSession()
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let pdsURL = URL(string: "https://alice.example")!
        let scope = RepositoryScope.publicRepository(
            did: did,
            pdsURL: pdsURL
        )
        let locator = RecordLocator(
            scope: scope,
            uri: "at://\(did)/app.test.item/first",
            collection: "app.test.item",
            rkey: "first",
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        )
        let source = BrowserSource.openedPublicRepository(did: did)
        first.selectSource(source)
        first.navigate(to: BrowserPath(source: source, components: [.repository(scope)]))
        first.replaceSelection(with: [.record(locator)])
        #expect(second.selectedSource == nil)
        #expect(second.selectedItemIDs.isEmpty)
        #expect(first.primarySelection == .record(locator))
    }

    @Test("failed load retains its previous snapshot")
    func staleSnapshot() {
        let state = LoadState<[String]>.failed(
            previous: ["visible"],
            failure: .offline
        )
        #expect(state.snapshot == ["visible"])
        #expect(state.isStale)
    }

    @Test("error normalization owns offline mapping and redacts source detail")
    func normalizedFailureIsSafe() {
        #expect(BrowserFailure.normalize(URLError(.notConnectedToInternet)) == .offline)
        let source = NSError(
            domain: "fixture",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "https://pds.example/x?token=secret record body"]
        )
        guard case .transport(let summary) = BrowserFailure.normalize(source) else {
            Issue.record("Expected a redacted transport failure")
            return
        }
        #expect(!summary.contains("token"))
        #expect(!summary.contains("record body"))
    }

    @MainActor
    @Test("multi-element selection resolves primarySelection deterministically via lexicographically smallest ID")
    func deterministicPrimarySelection() {
        let session = BrowserSession()
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let scope = RepositoryScope.publicRepository(
            did: did,
            pdsURL: URL(string: "https://alice.example")!
        )
        let locatorA = RecordLocator(
            scope: scope,
            uri: "at://\(did)/app.test.item/a",
            collection: "app.test.item",
            rkey: "a",
            cid: "bafyreia"
        )
        let locatorB = RecordLocator(
            scope: scope,
            uri: "at://\(did)/app.test.item/b",
            collection: "app.test.item",
            rkey: "b",
            cid: "bafyreib"
        )
        let locatorZ = RecordLocator(
            scope: scope,
            uri: "at://\(did)/app.test.item/z",
            collection: "app.test.item",
            rkey: "z",
            cid: "bafyreiz"
        )

        let refA = ResourceReference.record(locatorA)
        let refB = ResourceReference.record(locatorB)
        let refZ = ResourceReference.record(locatorZ)

        session.replaceSelection(with: [refZ, refB, refA])

        let expectedID = [refA.stableID, refB.stableID, refZ.stableID].min()!
        #expect(session.primarySelectionID == expectedID)
        #expect(session.primarySelection == refA)
        #expect(session.primarySelection?.stableID == expectedID)
    }

    @MainActor
    @Test("rememberOpenedRepository deduplicates by summary ID only across different source accounts")
    func rememberOpenedRepositorySourceAccountIsolation() {
        let session = BrowserSession()
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let pdsURL = URL(string: "https://alice.example")!

        let anonymousSummary = OpenedRepositorySummary(
            did: did,
            pdsURL: pdsURL,
            sourceAccountDID: nil
        )
        let accountSummary = OpenedRepositorySummary(
            did: did,
            pdsURL: pdsURL,
            sourceAccountDID: "did:plc:viewer123"
        )

        session.rememberOpenedRepository(anonymousSummary)
        session.rememberOpenedRepository(accountSummary)

        #expect(session.openedPublicRepositories.count == 2)
        #expect(session.openedPublicRepositories[0].id == accountSummary.id)
        #expect(session.openedPublicRepositories[1].id == anonymousSummary.id)

        session.rememberOpenedRepository(anonymousSummary)
        #expect(session.openedPublicRepositories.count == 2)
        #expect(session.openedPublicRepositories[0].id == anonymousSummary.id)
        #expect(session.openedPublicRepositories[1].id == accountSummary.id)
    }

    @MainActor
    @Test("selectSource clears path, history, and selection only when source changes")
    func selectSourceResetsStateOnChange() {
        let session = BrowserSession()
        let didA = "did:plc:alice"
        let didB = "did:plc:bob"
        let sourceA = BrowserSource.openedPublicRepository(did: didA)
        let sourceB = BrowserSource.openedPublicRepository(did: didB)
        let scopeA = RepositoryScope.publicRepository(did: didA, pdsURL: URL(string: "https://alice.example")!)
        let locatorA = RecordLocator(
            scope: scopeA,
            uri: "at://\(didA)/app.test/1",
            collection: "app.test",
            rkey: "1",
            cid: "bafytest"
        )
        let refA = ResourceReference.record(locatorA)

        session.selectSource(sourceA)
        session.navigate(to: BrowserPath(source: sourceA, components: [.repository(scopeA)]))
        session.replaceSelection(with: [refA])

        #expect(session.selectedSource == sourceA)
        #expect(session.path != nil)
        #expect(!session.history.isEmpty)
        #expect(!session.selectedItemIDs.isEmpty)

        // Re-selecting same source does NOT clear
        session.selectSource(sourceA)
        #expect(session.selectedSource == sourceA)
        #expect(session.path != nil)
        #expect(!session.history.isEmpty)
        #expect(!session.selectedItemIDs.isEmpty)

        // Selecting new source clears path, history, and selection
        session.selectSource(sourceB)
        #expect(session.selectedSource == sourceB)
        #expect(session.path == nil)
        #expect(session.history.isEmpty)
        #expect(session.historyIndex == nil)
        #expect(session.selectedItemIDs.isEmpty)
        #expect(session.selectedReferences.isEmpty)
    }

    @MainActor
    @Test("select source A, navigate, deselect, reselect A leaves path and history intact")
    func deselectAndReselectSourcePreservesPathAndHistory() {
        let session = BrowserSession()
        let didA = "did:plc:alice"
        let sourceA = BrowserSource.openedPublicRepository(did: didA)
        let scopeA = RepositoryScope.publicRepository(did: didA, pdsURL: URL(string: "https://alice.example")!)
        let pathA = BrowserPath(source: sourceA, components: [.repository(scopeA)])
        let locatorA = RecordLocator(
            scope: scopeA,
            uri: "at://\(didA)/app.test/1",
            collection: "app.test",
            rkey: "1",
            cid: "bafytest"
        )
        let refA = ResourceReference.record(locatorA)

        // 1. Select source A, navigate to pathA, set selection
        session.selectSource(sourceA)
        session.navigate(to: pathA)
        session.replaceSelection(with: [refA])

        #expect(session.selectedSource == sourceA)
        #expect(session.path == pathA)
        #expect(session.history == [pathA])
        #expect(session.historyIndex == 0)
        #expect(session.selectedReferences[refA.stableID] == refA)

        // 2. Deselect (nil) — only selectedSource is blanked, path/history/selection remain intact
        session.selectSource(nil)
        #expect(session.selectedSource == nil)
        #expect(session.path == pathA)
        #expect(session.history == [pathA])
        #expect(session.historyIndex == 0)
        #expect(session.selectedReferences[refA.stableID] == refA)

        // 3. Reselect A — path, history, and selection remain intact
        session.selectSource(sourceA)
        #expect(session.selectedSource == sourceA)
        #expect(session.path == pathA)
        #expect(session.history == [pathA])
        #expect(session.historyIndex == 0)
        #expect(session.selectedReferences[refA.stableID] == refA)
    }

    @Test("BrowserFailure provides calm titles, actionable hints, retry/auth semantics, and URL redaction")
    func browserFailurePresentationAndRedaction() {
        let retryDate = Date(timeIntervalSince1970: 1_790_000_000)
        let rateLimited = BrowserFailure.rateLimited(retryAfter: retryDate)
        #expect(rateLimited.displayTitle == "Server Asked to Slow Down")
        #expect(rateLimited.isRetryable)
        #expect(!rateLimited.requiresReauthentication)
        #expect(rateLimited.recoverySuggestion != nil)
        // Must format retry time cleanly rather than dumping raw Date description (+0000).
        #expect(rateLimited.errorDescription?.contains("+0000") == false)

        let httpAuth = BrowserFailure.http(
            endpoint: "https://user:pass@pds.example/xrpc/com.atproto.sync.getRepo?token=supersecret#frag",
            statusCode: 401
        )
        #expect(httpAuth.displayTitle == "Account Reconnection Needed")
        #expect(httpAuth.requiresReauthentication)
        #expect(httpAuth.isPermissionFailure)
        #expect(!httpAuth.isRetryable)
        let authDescription = httpAuth.errorDescription ?? ""
        #expect(authDescription.contains("HTTP 401"))
        #expect(authDescription.contains("pds.example"))
        #expect(!authDescription.contains("supersecret"))
        #expect(!authDescription.contains("user:pass"))
        #expect(!authDescription.contains("frag"))

        let httpQuota = BrowserFailure.http(endpoint: "https://pds.example/xrpc/upload", statusCode: 507)
        #expect(httpQuota.isQuotaFailure)
        #expect(httpQuota.displayTitle == "Storage Limit Reached")
        #expect(!httpQuota.isRetryable)

        let httpTransient = BrowserFailure.http(endpoint: "https://pds.example/xrpc/list", statusCode: 503)
        #expect(httpTransient.isRetryable)
        #expect(httpTransient.displayTitle == "Server Temporarily Unavailable")

        let http429 = BrowserFailure.http(endpoint: "https://pds.example/xrpc/list", statusCode: 429)
        #expect(http429.isRetryable)
        #expect(http429.displayTitle == "Server Asked to Slow Down")

        let httpForbidden = BrowserFailure.http(endpoint: "https://pds.example/xrpc/space", statusCode: 403)
        #expect(httpForbidden.isPermissionFailure)
        #expect(!httpForbidden.requiresReauthentication)
        #expect(httpForbidden.displayTitle == "Permission Denied")
    }

    @Test("BrowserFailure.normalize maps network, POSIX, Drive, and auth errors accurately")
    func browserFailureNormalizationMatrix() {
        #expect(BrowserFailure.normalize(URLError(.networkConnectionLost)) == .offline)
        #expect(BrowserFailure.normalize(URLError(.dataNotAllowed)) == .offline)
        #expect(BrowserFailure.normalize(URLError(.userAuthenticationRequired)) == .authorizationRefused)
        #expect(BrowserFailure.normalize(URLError(.timedOut)) == .transport("Request timed out"))
        #expect(BrowserFailure.normalize(URLError(.cannotFindHost)) == .transport("Server unreachable"))
        #expect(BrowserFailure.normalize(URLError(.secureConnectionFailed)) == .transport("Secure connection failed"))

        #expect(BrowserFailure.normalize(POSIXError(.ENETUNREACH)) == .offline)
        #expect(BrowserFailure.normalize(POSIXError(.ETIMEDOUT)) == .transport("Request timed out"))

        let resumeAt = Date(timeIntervalSince1970: 1_790_000_500)
        #expect(BrowserFailure.normalize(DriveError.offline) == .offline)
        #expect(BrowserFailure.normalize(DriveError.paused(until: resumeAt)) == .rateLimited(retryAfter: resumeAt))
        #expect(BrowserFailure.normalize(DriveError.disconnected) == .authorizationRefused)
        #expect(BrowserFailure.normalize(DriveError.uploadPermissionMissing) == .authorizationRefused)
        #expect(BrowserFailure.normalize(DriveError.missing) == .notFound(resource: "item"))

        let locked = BrowserFailure.normalize(DriveError.vaultLocked)
        #expect(locked.displayTitle == "Vault Locked")
        #expect(locked.recoverySuggestion?.contains("40-character") == true)

        let full = BrowserFailure.normalize(DriveError.storageFull)
        #expect(full.isQuotaFailure)
        #expect(full.displayTitle == "Storage Limit Reached")

        #expect(BrowserFailure.normalize(DriveSyncAuthError.authenticationRequired) == .authorizationRefused)
        #expect(BrowserFailure.normalize(DriveSyncAuthError.accountNotFound) == .authorizationRefused)
    }

    @Test("LoadState exposes loading, loaded, failure, map, and Equatable helpers")
    func loadStateErgonomics() {
        let idle = LoadState<Int>.idle
        #expect(!idle.isLoading)
        #expect(!idle.isLoaded)
        #expect(!idle.hasSnapshot)
        #expect(idle.failure == nil)
        #expect(idle.map(String.init) == .idle)

        let loading = LoadState<Int>.loading(previous: 7)
        #expect(loading.isLoading)
        #expect(!loading.isLoaded)
        #expect(loading.hasSnapshot)
        #expect(loading.snapshot == 7)
        #expect(loading.map { $0 * 2 } == .loading(previous: 14))

        let loaded = LoadState<Int>.loaded(42)
        #expect(loaded.isLoaded)
        #expect(!loaded.isLoading)
        #expect(!loaded.isStale)
        #expect(loaded.map { "#\($0)" } == .loaded("#42"))

        let failed = LoadState<Int>.failed(previous: 5, failure: .offline)
        #expect(failed.isStale)
        #expect(failed.failure == .offline)
        #expect(failed.map { $0 + 1 } == .failed(previous: 6, failure: .offline))
    }

    @Test("SearchQuery matches Unicode/diacritics and wildcard MIME types")
    func searchQueryUnicodeAndWildcardMIME() {
        #expect(SearchQuery(text: "   ").isEmpty)
        #expect(!SearchQuery(text: "", tokens: [.source("public")]).isEmpty)

        let repo = ResolvedRepository.fixture
        let accentedRecord = RecordRow.fixture(
            uri: "at://\(repo.did)/app.bsky.feed.post/cafe",
            collection: "app.bsky.feed.post",
            rkey: "cafe",
            json: #"{"text":"Morning at Café Résumé"}"#
        )
        let plainQuery = SearchQuery(text: "cafe resume")
        #expect(plainQuery.matches(record: accentedRecord))
        let nfdQuery = SearchQuery(text: "CAFE\u{301}")
        #expect(nfdQuery.matches(record: accentedRecord))

        let item = PublicRecordItem(record: accentedRecord, repository: repo)
        #expect(plainQuery.matches(item: item))
        #expect(nfdQuery.matches(item: item))

        let scope = repo.scope
        let pngBlob = BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreipngexample"),
            mimeType: "image/png",
            declaredSize: 128,
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .available,
            verification: .hashVerified(sha256: "0000000000000000000000000000000000000000000000000000000000000000")
        )
        let textBlob = BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreitextexample"),
            mimeType: "text/plain; charset=utf-8",
            declaredSize: 64,
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .available,
            verification: .notVerified
        )
        let unknownBlob = BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreinilmime"),
            mimeType: nil,
            declaredSize: 16,
            referenceCount: 0,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        )

        #expect(SearchQuery(tokens: [.mimeType("image/*")]).matches(blob: pngBlob))
        #expect(!SearchQuery(tokens: [.mimeType("image/*")]).matches(blob: textBlob))
        #expect(SearchQuery(tokens: [.mimeType("text/plain")]).matches(blob: textBlob))
        #expect(SearchQuery(tokens: [.mimeType("*/*")]).matches(blob: pngBlob))
        #expect(!SearchQuery(tokens: [.mimeType("*/*")]).matches(blob: unknownBlob))
    }

    @Test("AccountDiagnosticsSnapshot surfaces calm readiness summary and actionable guidance")
    func accountDiagnosticsReadinessAndGuidance() {
        let ready = AccountDiagnosticsSnapshot(
            did: "did:plc:alice",
            handle: "alice.example",
            authMode: .cab,
            resolvedPDSURL: URL(string: "https://alice.example"),
            declaredHandle: "alice.example",
            hasSpaceKEMKey: true,
            hasSpaceHostService: true,
            spaceHostURL: URL(string: "https://spaces.alice.example"),
            requestedScopes: ["atproto", "blob:application/octet-stream"],
            grantedScopes: ["atproto", "blob:application/octet-stream"],
            status: .connected
        )
        #expect(ready.readinessSummary.contains("Ready"))
        #expect(ready.actionableGuidance == nil)

        let missingScope = AccountDiagnosticsSnapshot(
            did: "did:plc:alice",
            handle: "alice.example",
            authMode: .cab,
            resolvedPDSURL: URL(string: "https://alice.example"),
            declaredHandle: "alice.example",
            hasSpaceKEMKey: true,
            hasSpaceHostService: true,
            spaceHostURL: URL(string: "https://spaces.alice.example"),
            requestedScopes: ["atproto", "blob:application/octet-stream"],
            grantedScopes: ["atproto"],
            status: .connected
        )
        #expect(missingScope.scopeDiff.hasMissingGrants)
        #expect(missingScope.actionableGuidance?.contains("Reconnect Account") == true)

        let noSpaces = AccountDiagnosticsSnapshot(
            did: "did:plc:alice",
            handle: "alice.example",
            authMode: .publicOAuth,
            resolvedPDSURL: URL(string: "https://alice.example"),
            declaredHandle: "alice.example",
            hasSpaceKEMKey: false,
            hasSpaceHostService: false,
            spaceHostURL: nil,
            requestedScopes: ["atproto"],
            status: .connectedNoSpaces
        )
        #expect(noSpaces.actionableGuidance?.contains("#atproto_kem") == true)
        #expect(noSpaces.actionableGuidance?.contains("#atproto_space_host") == true)
    }

    @MainActor
    @Test("AccountStatusModel.probeAll executes endpoint probes concurrently and cleans up probing state")
    func accountStatusProbeAllRunsConcurrently() async throws {
        let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let client = await ATProtoClient(baseURL: URL(string: "https://pds.example")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: did,
            handle: "alice.example",
            client: client,
            credentials: credentials,
            authMode: .cab
        )

        let doc = DIDDocument(
            id: did,
            service: [
                Service(id: "#atproto_pds", type: "AtprotoPersonalDataServer", serviceEndpoint: "https://pds.example"),
                Service(id: "#atproto_space_host", type: "AtprotoSpaceHost", serviceEndpoint: "https://space.example"),
            ]
        )
        let payload = try JSONEncoder().encode(doc)

        actor ConcurrencyTracker {
            private var inFlight = 0
            private(set) var maxInFlight = 0
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func enterAndWaitForPeer() async {
                inFlight += 1
                if inFlight > maxInFlight { maxInFlight = inFlight }
                if inFlight >= 2 {
                    let pending = waiters
                    waiters.removeAll()
                    pending.forEach { $0.resume() }
                } else {
                    await withCheckedContinuation { cont in
                        waiters.append(cont)
                    }
                }
            }

            func leave() {
                inFlight -= 1
            }
        }

        let tracker = ConcurrencyTracker()
        let model = AccountStatusModel(
            fetchDocument: { _ in (200, payload) },
            sessionInspector: { _ in AccountSessionDiagnosticInfo(activeDID: did) },
            probeEndpoint: { _ in
                await tracker.enterAndWaitForPeer()
                defer { Task { await tracker.leave() } }
                return 200
            }
        )

        await model.probeAll(for: account)

        #expect(await tracker.maxInFlight >= 2)
        #expect(!model.isProbingAny(for: did))
        #expect(model.probeResult(for: did, target: .pds)?.isHealthy == true)
        #expect(model.probeResult(for: did, target: .spaceHost)?.isHealthy == true)
        #expect(model.probeResult(for: did, target: .kem)?.outcome.statusSummary == "Not Published")
    }

    @MainActor
    @Test("fallbackSourceAfterAccountRemoval selects connected account, then disconnected account, then localDrive")
    func fallbackSourceAfterAccountRemovalMatrix() {
        let aliceDID = "did:plc:alice"
        let bobDID = "did:plc:bob"
        let carolDID = "did:plc:carol"

        // 1. Another connected account exists -> falls back to next connected account's Drive.
        #expect(
            BrowserSession.fallbackSourceAfterAccountRemoval(
                removedDID: aliceDID,
                remainingAccountDIDs: [bobDID],
                remainingDisconnectedDIDs: [carolDID]
            ) == .account(did: bobDID, destination: .drive)
        )

        // Even if the removed DID is still present in the snapshot array, it is never re-selected.
        #expect(
            BrowserSession.fallbackSourceAfterAccountRemoval(
                removedDID: aliceDID,
                remainingAccountDIDs: [aliceDID, bobDID],
                remainingDisconnectedDIDs: []
            ) == .account(did: bobDID, destination: .drive)
        )

        // 2. Only disconnected accounts remain -> falls back to first disconnected account's Server & Account.
        #expect(
            BrowserSession.fallbackSourceAfterAccountRemoval(
                removedDID: aliceDID,
                remainingAccountDIDs: [],
                remainingDisconnectedDIDs: [carolDID]
            ) == .account(did: carolDID, destination: .serverAndAccount)
        )

        // 3. Last account removed -> falls back to On My Mac (.global(.localDrive)).
        #expect(
            BrowserSession.fallbackSourceAfterAccountRemoval(
                removedDID: aliceDID,
                remainingAccountDIDs: [],
                remainingDisconnectedDIDs: []
            ) == .global(.localDrive)
        )
    }

    @MainActor
    @Test("reconcileSelectedSourceAfterAccountRemoval updates only when selected account is removed and bypasses navigation guards")
    func reconcileSelectedSourceAfterAccountRemovalPreservesOtherSelectionAndBypassesGuards() {
        let aliceDID = "did:plc:alice"
        let bobDID = "did:plc:bob"
        let carolDID = "did:plc:carol"

        // Removing a non-selected account preserves session.selectedSource.
        let session = BrowserSession(selectedSource: .account(did: bobDID, destination: .drive))
        let changedForUnrelated = session.reconcileSelectedSourceAfterAccountRemoval(
            removedDID: aliceDID,
            remainingAccountDIDs: [bobDID],
            remainingDisconnectedDIDs: []
        )
        #expect(!changedForUnrelated)
        #expect(session.selectedSource == .account(did: bobDID, destination: .drive))

        // Removing the selected connected account falls back to another connected account's Drive.
        let changedToConnected = session.reconcileSelectedSourceAfterAccountRemoval(
            removedDID: bobDID,
            remainingAccountDIDs: [aliceDID],
            remainingDisconnectedDIDs: [carolDID]
        )
        #expect(changedToConnected)
        #expect(session.selectedSource == .account(did: aliceDID, destination: .drive))

        // Removing the selected account when only disconnected accounts remain falls back to .serverAndAccount.
        let changedToDisconnected = session.reconcileSelectedSourceAfterAccountRemoval(
            removedDID: aliceDID,
            remainingAccountDIDs: [],
            remainingDisconnectedDIDs: [carolDID]
        )
        #expect(changedToDisconnected)
        #expect(session.selectedSource == .account(did: carolDID, destination: .serverAndAccount))

        // Removing the last account (even when a navigation guard denies normal transitions) falls back to .localDrive.
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: UUID()) { _ in false }
        let changedToLocal = session.reconcileSelectedSourceAfterAccountRemoval(
            remainingAccountDIDs: [],
            remainingDisconnectedDIDs: []
        )
        #expect(changedToLocal)
        #expect(session.selectedSource == .global(.localDrive))
    }
}
