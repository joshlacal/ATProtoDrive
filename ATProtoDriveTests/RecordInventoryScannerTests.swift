import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

private actor ProgressRecorder {
    private(set) var values: [BlobReferenceScanProgress] = []
    func record(_ value: BlobReferenceScanProgress) {
        values.append(value)
    }
}

private actor ConcurrentDecodedRecordService: PublicRepositoryServing {
    let collections: [String]
    let pagesByCollection: [String: [String?: RepositoryDecodedRecordPage]]
    private let barrierCount: Int
    private let holdUntilCancelled: Bool

    private(set) var activeRequests = 0
    private(set) var maxActiveRequests = 0
    private(set) var listRecordsCallCount = 0
    private(set) var listDecodedRecordsCallCount = 0

    private var barrierSatisfied = false
    private var barrierWaiters: [CheckedContinuation<Void, any Error>] = []
    private var activeWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(
        collections: [String],
        pagesByCollection: [String: [String?: RepositoryDecodedRecordPage]],
        barrierCount: Int = 0,
        holdUntilCancelled: Bool = false
    ) {
        self.collections = collections
        self.pagesByCollection = pagesByCollection
        self.barrierCount = barrierCount
        self.holdUntilCancelled = holdUntilCancelled
    }

    func waitUntilActive(atLeast target: Int) async {
        if activeRequests >= target { return }
        await withCheckedContinuation { continuation in
            activeWaiters.append((target: target, continuation: continuation))
        }
    }

    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository { .fixture }

    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        .init(repository: repository, collections: collections)
    }

    func listRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryRecordPage {
        listRecordsCallCount += 1
        return .init(records: [], cursor: nil)
    }

    func listDecodedRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryDecodedRecordPage {
        listDecodedRecordsCallCount += 1
        activeRequests += 1
        if activeRequests > maxActiveRequests {
            maxActiveRequests = activeRequests
        }
        notifyActiveWaiters()
        defer { activeRequests -= 1 }

        if holdUntilCancelled {
            try await suspendUntilCancelled()
        } else if barrierCount > 0, !barrierSatisfied, cursor == nil {
            try await waitAtBarrier()
        }

        try Task.checkCancellation()
        return pagesByCollection[collection]?[cursor] ?? .init(records: [], cursor: nil)
    }

    func getRecord(
        in repository: ResolvedRepository,
        collection: String,
        rkey: String,
        cid: String?
    ) async throws -> RecordRow {
        throw BrowserFailure.notFound(resource: rkey)
    }

    private func notifyActiveWaiters() {
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in activeWaiters {
            if activeRequests >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        activeWaiters = remaining
    }

    private func waitAtBarrier() async throws {
        if barrierSatisfied { return }
        if barrierWaiters.count + 1 >= barrierCount {
            barrierSatisfied = true
            let waiters = barrierWaiters
            barrierWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                barrierWaiters.append(continuation)
            }
        } onCancel: {
            Task { await self.cancelAllWaiters(tag: id) }
        }
    }

    private func suspendUntilCancelled() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                barrierWaiters.append(continuation)
            }
        } onCancel: {
            Task { await self.cancelAllWaiters(tag: id) }
        }
    }

    private func cancelAllWaiters(tag _: UUID) {
        let waiters = barrierWaiters
        barrierWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }
    }
}

private actor InventoryRecordService: PublicRepositoryServing {
    var pages: [String?: RepositoryRecordPage]
    var failure: BrowserFailure?
    var failuresByCursor: [String: BrowserFailure] = [:]
    init(pages: [String?: RepositoryRecordPage]) { self.pages = pages }
    func fail(_ value: BrowserFailure?) { failure = value }
    func setPages(_ value: [String?: RepositoryRecordPage]) { pages = value }
    func fail(cursor: String, with failure: BrowserFailure) {
        failuresByCursor[cursor] = failure
    }
    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository { .fixture }
    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        if let failure { throw failure }
        return .init(repository: repository, collections: ["app.test.item"])
    }
    func listRecords(in repository: ResolvedRepository, collection: String, cursor: String?, limit: Int, reverse: Bool) async throws -> RepositoryRecordPage {
        if let failure { throw failure }
        if let cursor, let cursorFailure = failuresByCursor[cursor] {
            throw cursorFailure
        }
        return pages[cursor] ?? .init(records: [], cursor: nil)
    }
    func getRecord(in repository: ResolvedRepository, collection: String, rkey: String, cid: String?) async throws -> RecordRow {
        throw BrowserFailure.notFound(resource: rkey)
    }
}

@Suite("Public record inventory scan")
struct RecordInventoryScannerTests {
    @Test("scans all pages and preserves occurrence pointers")
    func scanAllPages() async throws {
        let blob = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let service = InventoryRecordService(pages: [
            nil: .init(records: [.fixture(
                uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one",
                json: #"{"image":{"$type":"blob","ref":{"$link":"bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"}}}"#
            )], cursor: "two"),
            "two": .init(records: [], cursor: nil)
        ])
        let index = BlobReferenceIndex()
        let receipt = try await PublicRecordInventoryScanner(service: service).scan(
            repository: .fixture, index: index, progress: { _ in }
        )
        #expect(receipt.recordsScanned == 1)
        #expect(receipt.referencesFound == 1)
        let refs = await index.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: blob))
        #expect(refs.map(\.jsonPointer) == ["/image"])
    }

    @Test("failed rescan never replaces the previous complete index")
    func failedRescanIsAtomic() async throws {
        let blob = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let row = RecordRow.fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one",
            json: #"{"image":{"$type":"blob","ref":{"$link":"bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"}}}"#
        )
        let service = InventoryRecordService(pages: [
            nil: .init(records: [row], cursor: nil)
        ])
        let index = BlobReferenceIndex()
        _ = try await PublicRecordInventoryScanner(service: service).scan(
            repository: .fixture, index: index, progress: { _ in }
        )
        await service.fail(.offline)
        await #expect(throws: BrowserFailure.offline) {
            try await PublicRecordInventoryScanner(service: service).scan(
                repository: .fixture, index: index, progress: { _ in }
            )
        }
        let refs = await index.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: blob))
        #expect(refs.count == 1)
    }

    @Test("rejects a repeated record cursor instead of publishing an incomplete scan")
    func cursorCycleIsRejected() async {
        let service = InventoryRecordService(pages: [
            nil: .init(records: [], cursor: "cycle"),
            "cycle": .init(records: [], cursor: "cycle")
        ])
        let index = BlobReferenceIndex()

        await #expect(throws: BrowserFailure.transport(
            "Record pagination cursor cycle in app.test.item"
        )) {
            try await PublicRecordInventoryScanner(service: service).scan(
                repository: .fixture, index: index, progress: { _ in }
            )
        }
        #expect(await index.references(in: ResolvedRepository.fixture.scope).isEmpty)
    }

    @Test("failure after partial staging preserves the previous complete index")
    func partialStagingFailureIsAtomic() async throws {
        let oldBlob = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let stagedBlob = "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"
        let oldRow = RecordRow.fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/old",
            rkey: "old",
            json: #"{"image":{"$type":"blob","ref":{"$link":"bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"}}}"#
        )
        let stagedRow = RecordRow.fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/staged",
            rkey: "staged",
            json: #"{"image":{"$type":"blob","ref":{"$link":"bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"}}}"#
        )
        let service = InventoryRecordService(pages: [
            nil: .init(records: [oldRow], cursor: nil)
        ])
        let index = BlobReferenceIndex()
        let scanner = PublicRecordInventoryScanner(service: service)
        _ = try await scanner.scan(repository: .fixture, index: index, progress: { _ in })

        await service.setPages([
            nil: .init(records: [stagedRow], cursor: "fail-after-staging")
        ])
        await service.fail(cursor: "fail-after-staging", with: .offline)
        await #expect(throws: BrowserFailure.offline) {
            try await scanner.scan(repository: .fixture, index: index, progress: { _ in })
        }

        let oldRefs = await index.references(to: .init(
            scope: ResolvedRepository.fixture.scope, cid: oldBlob
        ))
        let stagedRefs = await index.references(to: .init(
            scope: ResolvedRepository.fixture.scope, cid: stagedBlob
        ))
        #expect(oldRefs.count == 1)
        #expect(stagedRefs.isEmpty)
    }

    @Test("scans multiple collections concurrently within bounded limit using decoded records")
    func boundedConcurrentCollections() async throws {
        let collections = (0..<6).map { "app.test.collection\($0)" }
        var pagesByCollection: [String: [String?: RepositoryDecodedRecordPage]] = [:]
        var expectedCIDs: [String] = []
        for (idx, collection) in collections.enumerated() {
            let blobCID = "bafkreiconcurrent\(idx)"
            expectedCIDs.append(blobCID)
            let value = ATProtocolUnknown.data(.object([
                "image": .object([
                    "$type": .string("blob"),
                    "ref": .object(["$link": .string(blobCID)]),
                    "mimeType": .string("image/png"),
                    "size": .integer(100 + idx)
                ])
            ]))
            let record = PublicDecodedRecord(
                uri: "at://\(ResolvedRepository.fixture.did)/\(collection)/r1",
                collection: collection,
                rkey: "r1",
                cid: "bafyreirecord\(idx)",
                value: value,
                origin: .publicRepository(did: ResolvedRepository.fixture.did)
            )
            pagesByCollection[collection] = [nil: .init(records: [record], cursor: nil)]
        }

        let service = ConcurrentDecodedRecordService(
            collections: collections,
            pagesByCollection: pagesByCollection,
            barrierCount: 3
        )
        let index = BlobReferenceIndex()
        let scanner = PublicRecordInventoryScanner(
            service: service,
            maxConcurrentCollections: 3,
            progressInterval: .zero
        )
        let receipt = try await scanner.scan(repository: .fixture, index: index, progress: { _ in })

        #expect(await service.maxActiveRequests == 3)
        #expect(await service.listRecordsCallCount == 0)
        #expect(await service.listDecodedRecordsCallCount == 6)
        #expect(receipt.collectionsScanned == 6)
        #expect(receipt.recordsScanned == 6)
        #expect(receipt.referencesFound == 6)
        for cid in expectedCIDs {
            let refs = await index.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: cid))
            #expect(refs.count == 1)
        }
    }

    @Test("cancellation stops active concurrent collection workers and preserves existing index")
    func cancellationStopsActiveWorkersAtomically() async throws {
        let existingBlob = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let seedService = InventoryRecordService(pages: [
            nil: .init(records: [.fixture(
                uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/existing",
                rkey: "existing",
                json: #"{"image":{"$type":"blob","ref":{"$link":"bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"}}}"#
            )], cursor: nil)
        ])
        let index = BlobReferenceIndex()
        _ = try await PublicRecordInventoryScanner(service: seedService).scan(
            repository: .fixture, index: index, progress: { _ in }
        )

        let collections = ["app.test.c1", "app.test.c2", "app.test.c3", "app.test.c4"]
        let hangingService = ConcurrentDecodedRecordService(
            collections: collections,
            pagesByCollection: [:],
            holdUntilCancelled: true
        )
        let scanner = PublicRecordInventoryScanner(
            service: hangingService,
            maxConcurrentCollections: 3
        )
        let scanTask = Task {
            try await scanner.scan(repository: .fixture, index: index, progress: { _ in })
        }

        await hangingService.waitUntilActive(atLeast: 3)
        scanTask.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await scanTask.value
        }

        let preserved = await index.references(to: .init(scope: ResolvedRepository.fixture.scope, cid: existingBlob))
        #expect(preserved.count == 1)
    }

    @Test("throttled progress coalesces emissions across pages and delivers final totals")
    func throttledProgressDelivery() async throws {
        let collection = "app.test.bulk"
        func makePage(pageIndex: Int, nextCursor: String?) -> RepositoryDecodedRecordPage {
            let records = (0..<25).map { offset in
                let rkey = "p\(pageIndex)-r\(offset)"
                let blobCID = "bafkreibulk\(pageIndex)x\(offset)"
                let value = ATProtocolUnknown.data(.object([
                    "file": .object([
                        "$type": .string("blob"),
                        "ref": .object(["$link": .string(blobCID)])
                    ])
                ]))
                return PublicDecodedRecord(
                    uri: "at://\(ResolvedRepository.fixture.did)/\(collection)/\(rkey)",
                    collection: collection,
                    rkey: rkey,
                    cid: "cid-\(rkey)",
                    value: value,
                    origin: .publicRepository(did: ResolvedRepository.fixture.did)
                )
            }
            return .init(records: records, cursor: nextCursor)
        }

        let service = ConcurrentDecodedRecordService(
            collections: [collection],
            pagesByCollection: [
                collection: [
                    nil: makePage(pageIndex: 0, nextCursor: "page-1"),
                    "page-1": makePage(pageIndex: 1, nextCursor: "page-2"),
                    "page-2": makePage(pageIndex: 2, nextCursor: nil)
                ]
            ]
        )
        let recorder = ProgressRecorder()
        let index = BlobReferenceIndex()
        let scanner = PublicRecordInventoryScanner(
            service: service,
            maxConcurrentCollections: 2,
            progressInterval: .seconds(60)
        )
        let receipt = try await scanner.scan(repository: .fixture, index: index) { progress in
            await recorder.record(progress)
        }

        let updates = await recorder.values
        #expect(receipt.collectionsScanned == 1)
        #expect(receipt.recordsScanned == 75)
        #expect(receipt.referencesFound == 75)
        #expect(updates.count <= 2)
        #expect(updates.last == BlobReferenceScanProgress(
            collectionsScanned: 1,
            recordsScanned: 75,
            referencesFound: 75
        ))
        for pair in zip(updates, updates.dropFirst()) {
            #expect(pair.0.recordsScanned <= pair.1.recordsScanned)
            #expect(pair.0.referencesFound <= pair.1.referencesFound)
            #expect(pair.0.collectionsScanned <= pair.1.collectionsScanned)
        }
    }
}
