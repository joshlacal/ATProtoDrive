import FileProvider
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
    @Test("XRPC errors preserve HTTP status code and error identifier while redacting URLs and tokens")
    func xrpcErrorsPreserveStatusAndIdentifier() {
        let xrpc = ATProtoXRPCError(
            error: "UpstreamTimeout",
            message: "Backend timed out calling https://pds.example/xrpc?token=supersecret",
            statusCode: 504
        )
        guard case .transport(let normalized) = BrowserFailure.normalize(xrpc) else {
            Issue.record("Expected transport failure preserving XRPC metadata")
            return
        }
        #expect(normalized.contains("504"))
        #expect(normalized.contains("UpstreamTimeout"))
        #expect(normalized.contains("Backend timed out"))
        #expect(!normalized.contains("supersecret"))
        #expect(!normalized.contains("ATProtoXRPCError"))

        let described = DriveBrowser.describe(xrpc)
        #expect(described.contains("504"))
        #expect(described.contains("UpstreamTimeout"))
        #expect(described != DriveError.unsupportedServer.localizedDescription)
        #expect(!described.contains("supersecret"))
    }

    @MainActor
    @Test("unrelated local errors return their description or neutral fallback while preserving status and quota handling")
    func unrelatedLocalErrorsUseNeutralFallback() {
        struct LocalFailure: LocalizedError {
            let errorDescription: String?
        }
        struct OpaqueFailure: Error {}

        let localMessage = DriveBrowser.describe(
            LocalFailure(errorDescription: "  Local cache index could not be opened.  ")
        )
        #expect(localMessage == "Local cache index could not be opened.")
        #expect(localMessage != DriveError.unsupportedServer.localizedDescription)
        #expect(!localMessage.contains("#atproto_space_host"))

        let nilLocalized = DriveBrowser.describe(LocalFailure(errorDescription: nil))
        #expect(nilLocalized == DriveBrowser.genericFallbackDescription)
        #expect(!nilLocalized.contains("#atproto_space_host"))

        let blankLocalized = DriveBrowser.describe(LocalFailure(errorDescription: "  \n\t "))
        #expect(blankLocalized == DriveBrowser.genericFallbackDescription)
        #expect(!blankLocalized.contains("#atproto_space_host"))

        let opaqueMessage = DriveBrowser.describe(OpaqueFailure())
        #expect(opaqueMessage == DriveBrowser.genericFallbackDescription)
        #expect(!opaqueMessage.contains("#atproto_space_host"))

        let posixError = POSIXError(.EACCES)
        #expect(DriveBrowser.describe(posixError) == posixError.localizedDescription)

        let finderError = NSFileProviderError(.notAuthenticated)
        #expect(DriveBrowser.describe(finderError) == finderError.localizedDescription)

        #expect(DriveBrowser.describe(DriveSyncAuthError.authenticationRequired) == DriveSyncAuthError.authenticationRequired.localizedDescription)
        #expect(DriveBrowser.describe(DriveError.storageFull) == DriveError.storageFull.localizedDescription)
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
}
