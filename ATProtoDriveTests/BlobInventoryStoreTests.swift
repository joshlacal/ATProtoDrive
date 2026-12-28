import CoreServices
import Darwin
import Foundation
import PetrelCore
import Testing
@testable import ATProtoDrive

actor InventoryBlobService: PublicBlobServing {
    var pages: [String?: BlobCIDPage]
    var failure: BrowserFailure?
    init(_ pages: [String?: BlobCIDPage]) { self.pages = pages }
    func setFailure(_ failure: BrowserFailure?) { self.failure = failure }
    func listBlobs(in repository: ResolvedRepository, cursor: String?, limit: Int) async throws -> BlobCIDPage {
        if let failure { throw failure }
        return pages[cursor] ?? .init(cids: [])
    }
}

private actor DeferredBlobService: PublicBlobServing {
    private var continuation: CheckedContinuation<BlobCIDPage, any Error>?
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var started = false
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }
    func finish(_ result: Result<BlobCIDPage, any Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
    func listBlobs(in repository: ResolvedRepository, cursor: String?, limit: Int) async throws -> BlobCIDPage {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
}

private actor StoreRecordService: PublicRepositoryServing {
    let row: RecordRow
    init(blobCID: String) {
        row = .fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one",
            json: "{\"image\":{\"$type\":\"blob\",\"ref\":{\"$link\":\"\(blobCID)\"},\"mimeType\":\"image/png\",\"size\":42}}"
        )
    }
    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository { .fixture }
    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        .init(repository: repository, collections: ["app.test.item"])
    }
    func listRecords(in repository: ResolvedRepository, collection: String, cursor: String?, limit: Int, reverse: Bool) async throws -> RepositoryRecordPage {
        .init(records: cursor == nil ? [row] : [], cursor: nil)
    }
    func getRecord(in repository: ResolvedRepository, collection: String, rkey: String, cid: String?) async throws -> RecordRow { row }
}

private actor LateRecordService: PublicRepositoryServing {
    private var calls = 0
    private var firstContinuation: CheckedContinuation<RepositoryRecordPage, Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var firstStarted = false
    let row: RecordRow

    init(blobCID: String) {
        row = .fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one",
            json: "{\"image\":{\"$type\":\"blob\",\"ref\":{\"$link\":\"\(blobCID)\"}}}"
        )
    }
    func waitForFirstRequest() async {
        if firstStarted { return }
        await withCheckedContinuation { startedContinuation = $0 }
    }
    func releaseFirstRequest() {
        firstContinuation?.resume(returning: .init(records: [], cursor: nil))
        firstContinuation = nil
    }
    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository { .fixture }
    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        .init(repository: repository, collections: ["app.test.item"])
    }
    func listRecords(in repository: ResolvedRepository, collection: String, cursor: String?, limit: Int, reverse: Bool) async throws -> RepositoryRecordPage {
        calls += 1
        if calls == 1 {
            firstStarted = true
            startedContinuation?.resume()
            startedContinuation = nil
            return await withCheckedContinuation { firstContinuation = $0 }
        }
        return .init(records: [row], cursor: nil)
    }
    func getRecord(in repository: ResolvedRepository, collection: String, rkey: String, cid: String?) async throws -> RecordRow { row }
}

@Suite("Blob inventory store") @MainActor
struct BlobInventoryStoreTests {
    @Test("Quick Look needs a verified local file and only the latest request can present it")
    func quickLookRequests() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("Preview this file".utf8)
        let repo = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repo.scope, cid: CID.fromBlob(bytes).string)
        let other = BlobLocator(scope: repo.scope, cid: "other")
        let store = BlobInventoryStore(
            repository: repo, blobService: InventoryBlobService([nil: .init(cids: [locator.cid, other.cid])]),
            recordService: StoreRecordService(blobCID: locator.cid)
        )
        let session = BrowserSession()
        let source = BrowserSource.openedPublicRepository(did: repo.did)
        session.navigate(to: .init(source: source, components: [.repository(repo.scope)], repositoryDestination: .files))
        await store.reload()
        let item = try #require(store.blob(for: locator))
        let preview = session.publicFilePreview
        let unverified = try #require(preview.begin(item, in: session))
        #expect(!preview.finish(unverified, file: folder.root, in: session, store: store))
        #expect(preview.url == nil)

        let first = try #require(preview.begin(item, in: session))
        #expect(preview.begin(item, in: session) == nil)
        #expect(!preview.dismissIfRequested(for: other))
        #expect(preview.pending == locator)
        session.replaceSelection(with: [.blob(other)])
        preview.reconcile(session, store: store)
        let current = try #require(preview.begin(item, in: session))
        let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: store)
        let local = try await actions.materializePreview(for: locator, mimeType: "text/plain")
        #expect(!preview.finish(first, file: local.fileURL, in: session, store: store))
        #expect(!preview.finish(first, file: nil, in: session, store: store))
        #expect(preview.url == nil)
        #expect(preview.pending == locator)
        #expect(preview.finish(current, file: local.fileURL, in: session, store: store))
        #expect(preview.url == local.fileURL)
        #expect(preview.pending == nil)
        #expect(preview.dismissIfRequested(for: locator))
        #expect(!preview.dismissIfRequested(for: locator))
        #expect(!preview.finish(current, file: local.fileURL, in: session, store: store))
        let cancelled = try #require(preview.begin(item, in: session))
        #expect(preview.dismissIfRequested(for: locator))
        #expect(preview.pending == nil)
        #expect(!preview.finish(cancelled, file: local.fileURL, in: session, store: store))
        #expect(preview.url == nil)
        let remote = try #require(preview.begin(item, in: session))
        #expect(!preview.finish(remote, file: repo.pdsURL, in: session, store: store))
        #expect(preview.url == nil)
    }

    @Test("Space and the inspector share one presentation even if the same row remains selected")
    func inspectorAndTableQuickLook() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let repo = ResolvedRepository.fixture
        let bytes = Data("A verified document".utf8)
        let file = BlobLocator(scope: repo.scope, cid: CID.fromBlob(bytes).string)
        let store = BlobInventoryStore(
            repository: repo, blobService: InventoryBlobService([nil: .init(cids: [file.cid])]),
            recordService: StoreRecordService(blobCID: file.cid)
        )
        let session = BrowserSession(isInspectorPresented: true)
        session.navigate(to: .init(
            source: .openedPublicRepository(did: repo.did),
            components: [.repository(repo.scope)], repositoryDestination: .files
        ))
        await store.reload()
        let item = try #require(store.blob(for: file))
        let preview = session.publicFilePreview
        #expect(preview.beginInspector(item, in: session) == nil)
        session.replaceSelection(with: [.blob(file)])

        // Hold the inspector's result until after the second Space. The
        // download is still verified, but it must not reopen the panel.
        let slow = try #require(preview.beginInspector(item, in: session))
        #expect(preview.pendingInspector == slow)
        #expect(!preview.dismissIfRequested(for: file))
        let space = try #require(preview.begin(item, in: session))
        #expect(preview.pendingInspector == nil)
        #expect(preview.dismissIfRequested(for: file))
        let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: store)
        let result = try await actions.materializePreview(for: file, mimeType: "text/plain")
        #expect(!preview.finish(slow, file: result.fileURL, in: session, store: store))
        #expect(!preview.finish(space, file: nil, in: session, store: store))
        #expect(preview.url == nil)

        // Returning to the original search before completion does not re-arm a request.
        let search = try #require(preview.beginInspector(item, in: session))
        session.searchPublicFiles("verification:verified")
        session.searchPublicFiles("")
        #expect(session.inspectedFile == file)
        #expect(!preview.finish(search, file: result.fileURL, in: session, store: store))
        let closed = try #require(preview.beginInspector(item, in: session))
        session.isInspectorPresented = false
        session.isInspectorPresented = true
        #expect(!preview.finish(closed, file: nil, in: session, store: store))

        let table = try #require(preview.begin(item, in: session))
        let replacing = try #require(preview.beginInspector(item, in: session))
        #expect(preview.finish(replacing, file: result.fileURL, in: session, store: store))
        #expect(!preview.finish(table, file: nil, in: session, store: store))
        #expect(preview.url == result.fileURL)
        #expect(preview.dismissIfRequested(for: file))
        let inline = try #require(preview.beginInspector(item, in: session))
        #expect(preview.finish(inline, file: result.fileURL, in: session, store: store, inline: true))
        #expect(preview.pendingInspector == nil)
        #expect(preview.url == nil)
        let keep = try #require(preview.begin(item, in: session))
        session.isInspectorPresented = false
        #expect(preview.finish(keep, file: result.fileURL, in: session, store: store))
        #expect(preview.url == result.fileURL)
    }

    @Test("A verification filter can hide its own Quick Look row, but search and navigation supersede the preview")
    func quickLookFilteredFile() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("Filtered preview".utf8)
        let repo = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repo.scope, cid: CID.fromBlob(bytes).string)
        let store = BlobInventoryStore(
            repository: repo, blobService: InventoryBlobService([nil: .init(cids: [locator.cid])]),
            recordService: StoreRecordService(blobCID: locator.cid)
        )
        let session = BrowserSession()
        let source = BrowserSource.openedPublicRepository(did: repo.did)
        let root = BrowserPath(source: source, components: [.repository(repo.scope)])
        session.navigate(to: root)
        session.navigate(to: .init(source: source, components: root.components, repositoryDestination: .files))
        await store.reload()
        session.searchPublicFiles("verification:not-verified")
        let preview = session.publicFilePreview
        let item = try #require(store.blob(for: locator))
        let token = try #require(preview.begin(item, in: session))
        let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: store)
        let local = try await actions.materializePreview(for: locator, mimeType: "text/plain")
        session.replaceSelection(with: [])
        #expect(preview.finish(token, file: local.fileURL, in: session, store: store))
        #expect(preview.url == local.fileURL)
        #expect(session.primarySelection == nil)
        #expect(session.publicFileSearch == "verification:not-verified")
        session.searchPublicFiles("")
        preview.reconcile(session, store: store)
        #expect(preview.url == nil)
        let next = try #require(preview.begin(item, in: session))
        session.goBack()
        #expect(!preview.finish(next, file: local.fileURL, in: session, store: store))
        #expect(preview.url == nil)
    }

    @Test("Space does not start a preview for download-only content", arguments: ["image/svg+xml", "text/html", "application/x-sh", "application/zip"])
    func quickLookSkipsDownloadOnly(type: String) {
        let scope = ResolvedRepository.fixture.scope
        let session = BrowserSession()
        session.navigate(to: BrowserPath(
            source: .openedPublicRepository(did: ResolvedRepository.fixture.did),
            components: [.repository(scope)], repositoryDestination: .files
        ))
        let blob = BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "download"), mimeType: type, referenceCount: 1,
            referenceIndexComplete: true, availability: .unknown, verification: .notVerified
        )
        let preview = session.publicFilePreview
        #expect(preview.begin(blob, in: session) == nil)
        #expect(session.primarySelection == nil)
        #expect(preview.pending == nil)
    }

    @Test("A verified preview updates only the matching inventory and outlives a scan and a stale refresh")
    func verifiedPreview() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("photo sample".utf8)
        let locator = BlobLocator(scope: ResolvedRepository.fixture.scope, cid: CID.fromBlob(bytes).string)
        let listing = InventoryBlobService([nil: .init(cids: [locator.cid, "other"], cursor: "next")])
        let store = BlobInventoryStore(repository: .fixture, blobService: listing, recordService: StoreRecordService(blobCID: locator.cid))
        let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: store)
        await store.reload()
        let otherScope = RepositoryScope.publicRepository(
            did: ResolvedRepository.fixture.did, pdsURL: try #require(URL(string: "https://other.invalid"))
        )
        _ = try await actions.materializePreview(for: .init(scope: otherScope, cid: locator.cid), mimeType: nil)
        #expect(store.blob(for: locator)?.verification == .notVerified)
        await listing.setFailure(.offline)
        await store.reload()
        let preview = try await actions.materializePreview(for: locator, mimeType: nil)
        #expect(store.loadState.isStale)
        #expect(store.loadState.snapshot == store.snapshot)
        #expect(store.snapshot.nextCursor == "next")
        #expect(store.verifiedSize(for: locator) == Int64(bytes.count))
        #expect(store.blob(for: locator)?.verification == preview.verification.state)
        let unscanned = BlobTableItem(blob: try #require(store.blob(for: locator)))
        let measured = ByteCountFormatter.string(fromByteCount: Int64(bytes.count), countStyle: .file)
        #expect(unscanned.compactDetails(verifiedSize: store.verifiedSize(for: locator))
            == "Unknown type · \(measured) · Hash Verified")
        #expect(unscanned.declaredSizeLabel == "Unknown")
        let query = SearchQueryParser.parse("verification:not-verified")
        #expect(store.snapshot.blobs.filter { query.matches(blob: $0) }.map(\.locator.cid) == ["other"])
        await listing.setFailure(nil)
        await store.reload()
        await store.scanReferences()
        let selected = try #require(store.blob(for: locator))
        #expect(selected.referenceCount == 1)
        #expect(selected.verificationLabel == "Hash Verified")
        let row = BlobTableItem(blob: selected)
        #expect(row.compactDetails(verifiedSize: store.verifiedSize(for: locator)).contains("\(measured) · Hash Verified"))
        #expect(row.sizeSortValue == 42)
        #expect(row.declaredSizeLabel != measured)
        #expect(selected.declaredSize == 42)
        #expect(store.verifiedSize(for: locator) == Int64(bytes.count))
    }

    @Test("An inspector check keeps the result visible without selecting a hidden row")
    func filteredInspectorCheck() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("sample".utf8)
        let repo = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repo.scope, cid: CID.fromBlob(bytes).string)
        let store = BlobInventoryStore(
            repository: repo, blobService: InventoryBlobService([nil: .init(cids: [locator.cid])]),
            recordService: StoreRecordService(blobCID: locator.cid)
        )
        await store.reload()
        await store.scanReferences()
        let session = BrowserSession(isInspectorPresented: true)
        let source = BrowserSource.openedPublicRepository(did: repo.did)
        let root = BrowserPath(source: source, components: [.repository(repo.scope)])
        let path = BrowserPath(source: source, components: root.components, repositoryDestination: .files)
        session.navigate(to: root)
        session.navigate(to: path)
        let otherTerms = #"mime:"image/png"  kind:file"#
        let search = otherTerms + " verification:not-verified"
        session.searchPublicFiles(search)
        session.replaceSelection(with: [.blob(locator)])
        #expect(!session.retainFilteredInspectorFile(in: store))
        let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: store)
        let check = try #require(session.beginInspectorCheck(for: locator))
        _ = try await actions.materializePreview(for: locator, mimeType: nil)
        // The table observed the new status before the preview returned.
        #expect(session.retainFilteredInspectorFile(in: store))
        session.finishInspectorCheck(check, in: store)
        #expect(session.publicFileSearch == search)
        #expect(session.selectedReferences.isEmpty)
        #expect(session.inspectedFile == locator)
        let verified = try #require(store.blob(for: locator))
        session.revealInspectorFile(verified)
        #expect(session.publicFileSearch == otherTerms)
        #expect(session.primarySelection == .blob(locator))
        #expect(session.filteredInspectorFile == nil)

        session.searchPublicFiles("verification:verified")
        let download = try #require(session.beginInspectorCheck(for: locator))
        let mismatch = BlobFileActions(service: BlobPayloadService { _, _ in
            BlobPayloadResponse(data: Data("wrong".utf8))
        }, inventory: store)
        let url = folder.root.appendingPathComponent("sample")
        do {
            _ = try await mismatch.downloadBlob(locator, to: url)
            Issue.record("Expected a hash mismatch")
        } catch BlobPayloadError.cidDigestMismatch { }
        // The download finished before the table observed the mismatch.
        session.finishInspectorCheck(download, in: store)
        #expect(session.selectedReferences.isEmpty)
        #expect(session.filteredInspectorFile == locator)
        #expect(store.blob(for: locator)?.verificationLabel == "Verification Failed")
        let failed = BlobTableItem(blob: try #require(store.blob(for: locator)))
        #expect(failed.verifiedSizeLabel(Int64(bytes.count)) == nil)
        session.goBack()
        session.goForward()
        #expect(session.publicFileSearch == "verification:verified")
        #expect(session.inspectedFile == nil)
        #expect(session.restorePublicFileSelection(from: store) == nil)

        // Returning to the same file must not revive an earlier request.
        session.searchPublicFiles("verification:failed")
        session.replaceSelection(with: [.blob(locator)])
        let oldSelection = try #require(session.beginInspectorCheck(for: locator))
        session.replaceSelection(with: [])
        session.replaceSelection(with: [.blob(locator)])
        let oldQuery = try #require(session.beginInspectorCheck(for: locator))
        session.searchPublicFiles("")
        session.searchPublicFiles("verification:failed")
        let oldInspector = try #require(session.beginInspectorCheck(for: locator))
        session.isInspectorPresented = false
        session.isInspectorPresented = true
        let oldVisit = try #require(session.beginInspectorCheck(for: locator))
        session.goBack()
        session.goForward()
        #expect(session.restorePublicFileSelection(from: store) == locator.stableID)
        _ = try await actions.materializePreview(for: locator, mimeType: nil)
        for id in [oldSelection, oldQuery, oldInspector, oldVisit] {
            session.finishInspectorCheck(id, in: store)
        }
        #expect(session.filteredInspectorFile == nil)
        #expect(!session.retainFilteredInspectorFile(in: store))
    }

    @Test("An Activity retry revokes a verified download on mismatch even while its page is absent")
    func downloadRetry() async throws {
        actor Response {
            var attempts = 0
            func next(_ bytes: Data) throws -> BlobPayloadResponse {
                attempts += 1
                if !attempts.isMultiple(of: 2) { throw BlobPayloadError.transportError("offline") }
                return BlobPayloadResponse(data: attempts == 2 ? bytes : Data("different".utf8))
            }
        }
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("demo".utf8)
        let locator = BlobLocator(scope: ResolvedRepository.fixture.scope, cid: CID.fromBlob(bytes).string)
        let listing = InventoryBlobService([
            nil: .init(cids: ["first"], cursor: "next"), "next": .init(cids: [locator.cid])
        ])
        let store = BlobInventoryStore(repository: .fixture, blobService: listing, recordService: StoreRecordService(blobCID: locator.cid))
        await store.reload()
        await store.loadMore()
        let response = Response()
        let actions = BlobFileActions(service: BlobPayloadService { _, _ in try await response.next(bytes) }, inventory: store)
        let destination = folder.root.appendingPathComponent("demo.txt")
        let queue = TransferQueue.inMemory()
        let download: TransferOperation = { report in
            try await actions.downloadBlob(locator, to: destination, onProgress: report).destinationURL
        }
        let id = queue.enqueueAndRun(kind: .blobDownload, title: "demo", operation: download)
        await queue.waitForJob(id: id)
        #expect(queue.job(id: id)?.state == .failed)
        #expect(store.blob(for: locator)?.verification == .notVerified)
        queue.retry(jobID: id)
        await queue.waitForJob(id: id)
        #expect(queue.job(id: id)?.state == .completed)
        #expect(store.blob(for: locator)?.verificationLabel == "Hash Verified")
        let second = queue.enqueueAndRun(kind: .blobDownload, title: "demo", operation: download)
        await queue.waitForJob(id: second)
        #expect(queue.job(id: second)?.state == .failed)
        #expect(store.blob(for: locator)?.verificationLabel == "Hash Verified")
        await store.reload()
        #expect(store.blob(for: locator) == nil)
        queue.retry(jobID: second)
        await queue.waitForJob(id: second)
        #expect(queue.job(id: second)?.state == .failed)
        #expect(store.snapshot.blobs.map(\.locator.cid) == ["first"])
        await store.loadMore()
        #expect(store.blob(for: locator)?.verificationLabel == "Verification Failed")
        #expect(store.verifiedSize(for: locator) == nil)
        #expect(try Data(contentsOf: destination) == bytes)
    }

    #if DEBUG
    @Test("A PDF search remains partial until the matching page and its references are loaded")
    func metadataSearch() async throws {
        let records = FixturePublicRepositoryService()
        let repository = try await records.resolve(target: .publicIdentifier("fixture.test"))
        let store = BlobInventoryStore(repository: repository, blobService: FixturePublicBlobService(), recordService: records)
        let query = SearchQueryParser.parse("pdf")
        await store.reload()
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .morePages)
        #expect(BlobBrowserPresentation.surface(blobs: store.snapshot.blobs, query: query) == .noMatches)
        await store.loadMore()
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .needsReferences)
        #expect(BlobBrowserPresentation.surface(blobs: store.snapshot.blobs, query: query).visibleCount == 0)
        await store.scanReferences()
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .complete)
        let surface = BlobBrowserPresentation.surface(blobs: store.snapshot.blobs, query: query)
        #expect(surface.visibleCount == 1)
        guard case .rows(let files) = surface else { return }
        #expect(files.first?.mimeType == "application/pdf")
        #expect(files.first?.compactDetails().contains("application/pdf") == true)
        #expect(files.first?.verifiedSizeLabel(41) == nil)
        #expect(files.first?.referenceSummary == "1 reference")
        #expect(files.first?.blob.verification == .notVerified)
    }
    #endif

    @Test("An empty page with a cursor is not an empty repository, and failed paging remains retryable")
    func emptyFirstPageAndRetry() async {
        let service = InventoryBlobService([
            nil: .init(cids: [], cursor: "next"),
            "next": .init(cids: ["second-page"], cursor: nil)
        ])
        let store = BlobInventoryStore(repository: .fixture, blobService: service,
                                       recordService: ScriptedPublicRepositoryService.successfulFixture())
        await store.reload()
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .morePages)
        await service.setFailure(.offline)
        await store.loadMore()
        #expect(store.canRetryPage)
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .morePages)
        await service.setFailure(nil)
        await store.retryPage()
        #expect(store.snapshot.blobs.map(\.locator.cid) == ["second-page"])
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: false) == .needsReferences)
        await service.setFailure(.offline)
        await store.reload()
        #expect(BlobSearchCoverage(snapshot: store.snapshot, stale: store.loadState.isStale) == .stale)
        #expect(!store.canRetryPage)
    }

    @Test("A fully enumerated empty repository does not need a scan")
    func emptyRepository() {
        let empty = BlobInventorySnapshot(blobEnumerationComplete: true)
        #expect(BlobSearchCoverage(snapshot: empty, stale: false) == .complete)
        #expect(BlobBrowserPresentation.surface(blobs: [], query: .init()) == .emptyInventory)
    }

    @Test("deduplicates pages and keeps enumeration completeness separate")
    func pagination() async {
        let c1 = "bafkreione"
        let c2 = "bafkreitwo"
        let blobs = InventoryBlobService([
            nil: .init(cids: [c1], cursor: "next"),
            "next": .init(cids: [c1, c2], cursor: nil)
        ])
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: ScriptedPublicRepositoryService.successfulFixture()
        )
        await store.reload()
        #expect(store.snapshot.blobEnumerationComplete == false)
        await store.loadMore()
        #expect(store.snapshot.blobs.map(\.locator.cid).sorted() == [c1, c2])
        #expect(store.snapshot.blobEnumerationComplete)
        #expect(store.snapshot.referenceScanComplete == false)
        #expect(store.snapshot.blobs.allSatisfy { $0.availability == .unknown && $0.verification == .notVerified })
    }

    @Test("repeated cursors remain incomplete and expose retry")
    func cursorCycle() async {
        let blobs = InventoryBlobService([
            nil: .init(cids: ["one"], cursor: "a"),
            "a": .init(cids: ["two"], cursor: "b"),
            "b": .init(cids: ["three"], cursor: "a")
        ])
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: ScriptedPublicRepositoryService.successfulFixture()
        )
        await store.reload()
        await store.loadMore()
        await store.loadMore()
        #expect(store.snapshot.blobEnumerationComplete == false)
        #expect(store.canRetryPage)
        #expect(store.appendFailure != nil)
    }

    @Test("A first check survives a refresh while its page is unloaded")
    func firstVerificationAfterReload() async throws {
        enum Check: Sendable { case success, mismatch, cancelled, otherServer }
        let bytes = Data("later page".utf8)
        let repository = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repository.scope, cid: CID.fromBlob(bytes).string)
        let other = RepositoryScope.publicRepository(
            did: repository.did, pdsURL: try #require(URL(string: "https://other.invalid"))
        )
        for check in [Check.success, .mismatch, .cancelled, .otherServer] {
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let listing = InventoryBlobService([
                nil: .init(cids: ["first"], cursor: "next"), "next": .init(cids: [locator.cid])
            ])
            let store = BlobInventoryStore(repository: repository, blobService: listing, recordService: StoreRecordService(blobCID: locator.cid))
            await store.reload()
            await store.loadMore()
            #expect(store.blob(for: locator)?.verification == .notVerified)
            let gate = DeferredBlobService()
            let service = BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
                _ = try await gate.listBlobs(in: repository, cursor: nil, limit: 1)
                return BlobPayloadResponse(
                    data: check == .mismatch ? Data("different".utf8) : bytes,
                    contentType: "text/plain"
                )
            }
            let actions = BlobFileActions(service: service, inventory: store)
            let target = check == .otherServer ? BlobLocator(scope: other, cid: locator.cid) : locator
            let preview = Task { try await actions.materializePreview(for: target, mimeType: nil) }
            await gate.waitUntilStarted()
            await store.reload()
            if check == .cancelled { preview.cancel() }
            await gate.finish(.success(.init(cids: [])))
            let result = await preview.result
            #expect(store.snapshot.blobs.map(\.locator.cid) == ["first"])
            await store.loadMore()
            let row = try #require(store.blob(for: locator))
            switch check {
            case .success:
                let value = try result.get()
                #expect(row.verification == value.verification.state)
                #expect(store.verifiedSize(for: locator) == Int64(bytes.count))
            case .mismatch:
                #expect(row.verificationLabel == "Verification Failed")
                #expect(store.verifiedSize(for: locator) == nil)
            case .cancelled, .otherServer:
                if check == .cancelled {
                    #expect(throws: CancellationError.self) { _ = try result.get() }
                } else {
                    _ = try result.get()
                }
                #expect(row.verification == .notVerified)
                #expect(store.verifiedSize(for: target) == nil)
            }
        }
    }

    @Test("failed refresh retains the last loaded snapshot as stale content")
    func failedRefreshRetainsSnapshot() async {
        let blobs = InventoryBlobService([nil: .init(cids: ["one"], cursor: nil)])
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: ScriptedPublicRepositoryService.successfulFixture()
        )
        await store.reload()
        await blobs.setFailure(.offline)
        await store.reload()
        #expect(store.snapshot.blobs.map(\.locator.cid) == ["one"])
        #expect(store.loadState.isStale)
    }

    @Test("cancelling the first enumeration restores idle instead of publishing an empty load")
    func cancelledInitialReloadRestoresIdle() async {
        let blobs = DeferredBlobService()
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: ScriptedPublicRepositoryService.successfulFixture()
        )
        let load = Task { await store.reload() }
        await blobs.waitUntilStarted()
        load.cancel()
        await blobs.finish(.failure(CancellationError()))
        await load.value
        if case .idle = store.loadState {
            // Expected.
        } else {
            Issue.record("Cancelled initial reload did not restore idle")
        }
        #expect(store.loadState.snapshot == nil)
    }

    @Test("reference completion preserves a failed refresh and its stale snapshot")
    func referenceScanPreservesRefreshFailure() async {
        let referenced = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let blobs = InventoryBlobService([nil: .init(cids: [referenced], cursor: nil)])
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: StoreRecordService(blobCID: referenced)
        )
        await store.reload()
        await blobs.setFailure(.offline)
        await store.reload()
        await store.scanReferences()
        #expect(store.loadState.isStale)
        if case .failed(let previous, let failure) = store.loadState {
            #expect(failure == .offline)
            #expect(previous?.referenceScanComplete == true)
        } else {
            Issue.record("Reference scan erased refresh failure")
        }
    }

    @Test("a scan completed before pagination enriches blobs appended later")
    func scanBeforeAppend() async {
        let referenced = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let blobs = InventoryBlobService([
            nil: .init(cids: ["bafkreione"], cursor: "next"),
            "next": .init(cids: [referenced], cursor: nil)
        ])
        let store = BlobInventoryStore(
            repository: .fixture, blobService: blobs,
            recordService: StoreRecordService(blobCID: referenced)
        )
        await store.reload()
        await store.scanReferences()
        #expect(store.snapshot.blobs.count == 1)
        await store.loadMore()
        let descriptor = store.blob(for: .init(scope: ResolvedRepository.fixture.scope, cid: referenced))
        #expect(descriptor?.mimeType == "image/png")
        #expect(descriptor?.declaredSize == 42)
        #expect(descriptor?.referenceCount == 1)
    }

    @Test("cancelled scan cannot overwrite a restarted scan with a late result")
    func cancelRestartFencesLateResult() async {
        let referenced = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let blobs = InventoryBlobService([nil: .init(cids: [referenced], cursor: nil)])
        let records = LateRecordService(blobCID: referenced)
        let store = BlobInventoryStore(repository: .fixture, blobService: blobs, recordService: records)
        await store.reload()

        let first = Task { await store.scanReferences() }
        await records.waitForFirstRequest()
        store.cancelReferenceScan()
        await store.scanReferences()
        #expect(store.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: referenced)).count == 1)

        await records.releaseFirstRequest()
        await first.value
        #expect(store.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: referenced)).count == 1)
        #expect(store.snapshot.referenceScanComplete)
        #expect(store.isScanningReferences == false)
    }

    @Test("A folder download requires all selected rows in the current public repository")
    func batchSelection() throws {
        let scope = ResolvedRepository.fixture.scope
        let other = RepositoryScope.publicRepository(
            did: ResolvedRepository.fixture.did, pdsURL: try #require(URL(string: "https://another.invalid"))
        )
        let space = RepositoryScope.permissionedSpace(spaceURI: "at:space/test", writerDID: "writer", accountDID: "reader")
        func row(_ scope: RepositoryScope, _ name: String) -> BlobTableItem {
            BlobTableItem(blob: BlobDescriptor(
                locator: BlobLocator(scope: scope, cid: name), referenceCount: 0, referenceIndexComplete: false,
                availability: .unknown, verification: .notVerified
            ))
        }
        let rows = [row(scope, "a"), row(scope, "b")]
        let ids = Set(rows.map(\.id))
        #expect(PublicFileBatch(ids: ids, rows: rows, scope: scope) != nil)
        #expect(PublicFileBatch(ids: [rows[0].id], rows: rows, scope: scope) == nil)
        #expect(PublicFileBatch(ids: ids, rows: [rows[0]], scope: scope) == nil)
        #expect(PublicFileBatch(ids: ids, rows: [rows[0], rows[0]], scope: scope) == nil)
        let mixed = [rows[0], row(other, "b")]
        #expect(PublicFileBatch(ids: Set(mixed.map(\.id)), rows: mixed, scope: scope) == nil)
        let privateRows = [row(space, "a"), row(space, "b")]
        #expect(PublicFileBatch(ids: Set(privateRows.map(\.id)), rows: privateRows, scope: space) == nil)
    }

    @Test("A Save panel choice permits one write and only a completed download exposes its destination")
    func singleDownload() async throws {
        let bytes = Data("verified payload".utf8), original = Data("already here".utf8)
        let repository = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repository.scope, cid: CID.fromBlob(bytes).string)
        for outcome in [TransferState.failed, .cancelled, .completed] {
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let destination = try folder.file("report", bytes: original)
            let gate = DeferredBlobService()
            let actions = BlobFileActions(service: BlobPayloadService { _, _ in
                _ = try await gate.listBlobs(in: repository, cursor: nil, limit: 1)
                return BlobPayloadResponse(data: outcome == .failed ? original : bytes)
            }, inventory: nil)
            let store = TransferStore(fileURL: folder.root.appendingPathComponent("history.json"))
            let queue = TransferQueue(store: store)
            let id = actions.enqueueDownload(locator, title: "report", to: destination, in: queue)
            await gate.waitUntilStarted()
            #expect(queue.job(id: id)?.destinationPath == nil)
            #expect(try store.load(normalizeInFlight: false).first?.destinationPath == nil)
            if outcome == .cancelled { queue.cancel(jobID: id) }
            await gate.finish(.success(.init(cids: [])))
            await queue.waitForJob(id: id)
            let job = try #require(queue.job(id: id))
            #expect(job.state == outcome)
            #expect(job.destinationPath == (outcome == .completed ? destination.path : nil))
            #expect(job.activityDestinationPath == job.destinationPath)
            #expect(!queue.canRetry(jobID: id))
            queue.retry(jobID: id)
            #expect(queue.job(id: id) == job)
            #expect(try Data(contentsOf: destination) == (outcome == .completed ? bytes : original))
        }
    }

    @Test("Cancelling during verification preserves the previously chosen file")
    func cancelBeforeSingleWrite() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let original = Data("old".utf8), bytes = Data("new".utf8)
        let destination = try folder.file("report", bytes: original)
        let locator = BlobLocator(scope: ResolvedRepository.fixture.scope, cid: CID.fromBlob(bytes).string)
        let service = BlobPayloadService { _, _ in BlobPayloadResponse(data: bytes) }
        let download = Task {
            try await service.downloadBlob(locator, to: destination) { state, _, _ in
                if state == .verifying { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await download.value }
        #expect(try Data(contentsOf: destination) == original)
    }

    @Test("Folder downloads stage privately, survive a name collision and discard partial results on failure or cancellation")
    func batchDownload() async throws {
        enum Outcome: Sendable { case success, mismatch, cancelled, stageMoved }
        let first = Data("first file".utf8), second = Data("second file".utf8)
        let a = CID.fromBlob(first).string, b = CID.fromBlob(second).string
        let repository = ResolvedRepository.fixture
        let manager = FileManager.default
        for outcome in [Outcome.success, .mismatch, .cancelled, .stageMoved] {
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let listing = InventoryBlobService([nil: .init(cids: [a, b])])
            let inventory = BlobInventoryStore(repository: repository, blobService: listing, recordService: StoreRecordService(blobCID: a))
            await inventory.reload()
            let rows = inventory.snapshot.blobs.map(BlobTableItem.init)
            let batch = try #require(PublicFileBatch(ids: Set(rows.map(\.id)), rows: rows, scope: repository.scope))
            let gate = DeferredBlobService()
            let actions = BlobFileActions(service: BlobPayloadService { url, _ in
                if url.query?.contains(a) == true { return BlobPayloadResponse(data: first) }
                _ = try await gate.listBlobs(in: repository, cursor: nil, limit: 1)
                return BlobPayloadResponse(data: outcome == .mismatch ? first : second)
            }, inventory: inventory)
            let queue = TransferQueue.inMemory()
            let id = batch.enqueue(in: queue, to: folder.root, using: actions)
            await gate.waitUntilStarted()
            let path = folder.root.appendingPathComponent("Public Files")
            #expect(!manager.fileExists(atPath: path.path))
            #expect(queue.job(id: id)?.destinationPath == nil)
            #expect(inventory.verifiedSize(for: rows[0].blob.locator) == Int64(first.count))
            if outcome == .success {
                try first.write(to: path)
                try manager.createSymbolicLink(atPath: path.path + " (2)", withDestinationPath: path.path)
            } else if outcome == .cancelled {
                queue.cancel(jobID: id)
            } else if outcome == .stageMoved {
                let contents = try manager.contentsOfDirectory(at: folder.root, includingPropertiesForKeys: nil)
                let stage = try #require(contents.first { $0.lastPathComponent.hasPrefix(".ATProtoDrive-") })
                try manager.moveItem(at: stage, to: folder.root.appendingPathComponent("Moved"))
                try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            }
            await gate.finish(.success(.init(cids: [])))
            await queue.waitForJob(id: id)
            let job = try #require(queue.job(id: id))
            #expect(queue.jobs.count == 1 && job.kind == .blobDownload)
            #expect(job.requiredAccountDIDs.isEmpty)
            #expect(!queue.canRetry(jobID: id))
            let entries = try manager.contentsOfDirectory(atPath: folder.root.path)
            let verification = inventory.blob(for: rows[1].blob.locator)?.verificationLabel
            switch outcome {
            case .success:
                let output = try #require(job.destinationURL)
                #expect(job.state == .completed && output.lastPathComponent == "Public Files (3)")
                #expect(entries.count == 3)
                #expect(try Data(contentsOf: path) == first)
                #expect(try manager.destinationOfSymbolicLink(atPath: path.path + " (2)") == path.path)
                #expect(try Data(contentsOf: output.appendingPathComponent(a)) == first)
                #expect(try Data(contentsOf: output.appendingPathComponent(b)) == second)
                #expect(verification == "Hash Verified")
            case .mismatch:
                #expect(job.state == .failed && job.destinationURL == nil)
                #expect(job.errorMessage?.contains("File 2 of 2") == true)
                #expect(entries.isEmpty && verification == "Verification Failed")
            case .stageMoved:
                #expect(job.state == .failed && job.destinationURL == nil)
                #expect(entries.count == 2 && entries.contains("Moved"))
                #expect(entries.contains { $0.hasPrefix(".ATProtoDrive-") })
                #expect(try manager.contentsOfDirectory(atPath: folder.root.appendingPathComponent("Moved").path).isEmpty)
            case .cancelled:
                #expect(job.state == .cancelled && job.destinationURL == nil)
                #expect(entries.isEmpty && verification == "Not Verified")
            }
        }
    }

    @Test("PublicFileBatch persists com.apple.quarantine on every saved file and fails closed on quarantine failure")
    func batchDownloadQuarantinesAndFailsClosed() async throws {
        let first = Data("<html>first</html>".utf8), second = Data("<svg>second</svg>".utf8)
        let a = CID.fromBlob(first).string, b = CID.fromBlob(second).string
        let repository = ResolvedRepository.fixture
        let manager = FileManager.default

        // Success path: every file in the published batch folder has verified com.apple.quarantine + ATProtoDrive agent.
        do {
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let listing = InventoryBlobService([nil: .init(cids: [a, b])])
            let inventory = BlobInventoryStore(repository: repository, blobService: listing, recordService: StoreRecordService(blobCID: a))
            await inventory.reload()
            let rows = inventory.snapshot.blobs.map(BlobTableItem.init)
            let batch = try #require(PublicFileBatch(ids: Set(rows.map(\.id)), rows: rows, scope: repository.scope))
            let actions = BlobFileActions(service: BlobPayloadService { url, _ in
                BlobPayloadResponse(data: url.query?.contains(a) == true ? first : second)
            }, inventory: inventory)
            let queue = TransferQueue.inMemory()
            let id = batch.enqueue(in: queue, to: folder.root, using: actions)
            await queue.waitForJob(id: id)
            let job = try #require(queue.job(id: id))
            let output = try #require(job.destinationURL)
            #expect(job.state == .completed)

            for fileName in [a, b] {
                let fileURL = output.appendingPathComponent(fileName)
                let xattrSize = fileURL.withUnsafeFileSystemRepresentation { path -> Int in
                    guard let path else { return -1 }
                    return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
                }
                #expect(xattrSize > 0)
                let values = try fileURL.resourceValues(forKeys: [.quarantinePropertiesKey])
                let props = try #require(values.quarantineProperties)
                #expect(props[kLSQuarantineAgentNameKey as String] as? String == "ATProtoDrive")
            }
        }

        // Fail-closed path: injected quarantine failure aborts publication and leaves no files or folder on disk.
        do {
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let listing = InventoryBlobService([nil: .init(cids: [a, b])])
            let inventory = BlobInventoryStore(repository: repository, blobService: listing, recordService: StoreRecordService(blobCID: a))
            await inventory.reload()
            let rows = inventory.snapshot.blobs.map(BlobTableItem.init)
            let batch = try #require(PublicFileBatch(ids: Set(rows.map(\.id)), rows: rows, scope: repository.scope))
            let failingService = BlobPayloadService(
                applyQuarantine: { url in
                    throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected batch quarantine failure")
                },
                transport: { url, _ in
                    BlobPayloadResponse(data: url.query?.contains(a) == true ? first : second)
                }
            )
            let actions = BlobFileActions(service: failingService, inventory: inventory)
            let queue = TransferQueue.inMemory()
            let id = batch.enqueue(in: queue, to: folder.root, using: actions)
            await queue.waitForJob(id: id)
            let job = try #require(queue.job(id: id))
            #expect(job.state == .failed)
            #expect(job.destinationURL == nil)
            let entries = try manager.contentsOfDirectory(atPath: folder.root.path)
            #expect(entries.isEmpty)
        }
    }

    @Test("reference scan throttles progress updates and retries cleanly after failure")
    func throttledReferenceProgressAndRetry() async {
        actor MultiPageRecordService: PublicRepositoryServing {
            let collections = ["app.test.first", "app.test.second"]
            var failure: BrowserFailure?
            let blobCID: String

            init(blobCID: String) { self.blobCID = blobCID }
            func setFailure(_ failure: BrowserFailure?) { self.failure = failure }
            func resolve(target: RepositoryTarget) async throws -> ResolvedRepository { .fixture }
            func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
                if let failure { throw failure }
                return .init(repository: repository, collections: collections)
            }
            func listRecords(
                in repository: ResolvedRepository,
                collection: String,
                cursor: String?,
                limit: Int,
                reverse: Bool
            ) async throws -> RepositoryRecordPage {
                if let failure { throw failure }
                let pageIndex = cursor == nil ? 0 : 1
                let rows = (0..<10).map { offset in
                    let rkey = "r\(pageIndex)-\(offset)"
                    return RecordRow.fixture(
                        uri: "at://\(repository.did)/\(collection)/\(rkey)",
                        collection: collection,
                        rkey: rkey,
                        cid: "cid-\(collection)-\(rkey)",
                        json: #"{"image":{"$type":"blob","ref":{"$link":"\#(blobCID)"},"mimeType":"image/png","size":42}}"#
                    )
                }
                return .init(records: rows, cursor: cursor == nil ? "page-2" : nil)
            }
            func getRecord(
                in repository: ResolvedRepository,
                collection: String,
                rkey: String,
                cid: String?
            ) async throws -> RecordRow {
                throw BrowserFailure.notFound(resource: rkey)
            }
        }

        let referenced = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let blobs = InventoryBlobService([nil: .init(cids: [referenced], cursor: nil)])
        let records = MultiPageRecordService(blobCID: referenced)
        let store = BlobInventoryStore(
            repository: .fixture,
            blobService: blobs,
            recordService: records,
            maxConcurrentCollections: 2,
            referenceProgressInterval: .seconds(60)
        )
        await store.reload()

        await records.setFailure(.offline)
        await store.scanReferences()
        #expect(store.referenceFailure == .offline)
        #expect(store.isScanningReferences == false)
        #expect(store.snapshot.referenceScanComplete == false)

        await records.setFailure(nil)
        await store.scanReferences()
        #expect(store.referenceFailure == nil)
        #expect(store.isScanningReferences == false)
        #expect(store.snapshot.referenceScanComplete == true)
        #expect(store.referenceProgress == BlobReferenceScanProgress(
            collectionsScanned: 2,
            recordsScanned: 40,
            referencesFound: 40
        ))
        #expect(store.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: referenced)).count == 40)
    }

    @Test("BlobTableItem caches suggestedFilename and sorts deterministically")
    func cachedSuggestedFilenameSorting() {
        let scope = ResolvedRepository.fixture.scope
        let png = BlobTableItem(blob: BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreib"),
            mimeType: "image/png",
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        ))
        let pdf = BlobTableItem(blob: BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreia"),
            mimeType: "application/pdf",
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        ))
        let unknown = BlobTableItem(blob: BlobDescriptor(
            locator: BlobLocator(scope: scope, cid: "bafkreic"),
            mimeType: nil,
            referenceCount: 0,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        ))

        #expect(png.suggestedFilename == png.blob.suggestedFilename)
        #expect(pdf.suggestedFilename == pdf.blob.suggestedFilename)
        #expect(unknown.suggestedFilename == "bafkreic")

        let sorted = [unknown, png, pdf].sorted(by: BrowserSort(field: "suggested name", ascending: true))
        #expect(sorted.map(\.cid) == ["bafkreia", "bafkreib", "bafkreic"])
    }
}
