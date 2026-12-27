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
        let query = SearchQueryParser.parse("verification:not-verified")
        #expect(store.snapshot.blobs.filter { query.matches(blob: $0) }.map(\.locator.cid) == ["other"])
        await listing.setFailure(nil)
        await store.reload()
        await store.scanReferences()
        let selected = try #require(store.blob(for: locator))
        #expect(selected.referenceCount == 1)
        #expect(selected.verificationLabel == "Hash Verified")
        #expect(BlobTableItem(blob: selected).compactDetails.contains("Hash Verified"))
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
            BlobPayloadResponse(data: bytes)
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
        #expect(files.first?.compactDetails.contains("application/pdf") == true)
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
                return BlobPayloadResponse(data: check == .mismatch ? Data("different".utf8) : bytes)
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
}
