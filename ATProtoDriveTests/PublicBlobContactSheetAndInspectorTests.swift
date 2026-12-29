import AppKit
import CoreGraphics
import Foundation
import PetrelCore
import Testing
@testable import ATProtoDrive

private actor CountingBlobTransport {
    private(set) var callCount = 0

    func recordCall() {
        callCount += 1
    }
}

@Suite("Public blob contact sheet, toolbar, and inspector")
struct PublicBlobContactSheetAndInspectorTests {
    /// Valid 1x1 opaque blue PNG bytes for deterministic thumbnail decode tests.
    private static let oneByOnePNGData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!

    private static func makeBlob(
        locator: BlobLocator,
        mimeType: String?,
        declaredSize: Int?
    ) -> BlobDescriptor {
        BlobDescriptor(
            locator: locator,
            mimeType: mimeType,
            declaredSize: declaredSize,
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .available,
            verification: .notVerified
        )
    }

    @Test("thumbnail support allows safe public images and blocks active or Space-scoped blobs")
    func thumbnailSupportGuards() {
        let publicPNG = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreipng"),
            mimeType: "image/png",
            declaredSize: 4096
        )
        let publicJPEG = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreijpeg"),
            mimeType: "image/jpeg",
            declaredSize: 120_000
        )
        let publicSVG = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreisvg"),
            mimeType: "image/svg+xml",
            declaredSize: 1024
        )
        let publicHTML = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreihtml"),
            mimeType: "text/html",
            declaredSize: 1024
        )
        let publicPDF = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreipdf"),
            mimeType: "application/pdf",
            declaredSize: 1024
        )
        let oversizedImage = Self.makeBlob(
            locator: .fixturePublic(cid: "bafkreihuge"),
            mimeType: "image/png",
            declaredSize: PublicBlobThumbnailCache.defaultMaximumBytes + 1
        )
        let spacePNG = Self.makeBlob(
            locator: .fixtureSpace(cid: "bafkreispace"),
            mimeType: "image/png",
            declaredSize: 4096
        )

        #expect(PublicBlobThumbnailCache.supportsThumbnail(for: publicPNG))
        #expect(PublicBlobThumbnailCache.supportsThumbnail(for: publicJPEG))
        #expect(!PublicBlobThumbnailCache.supportsThumbnail(for: publicSVG))
        #expect(!PublicBlobThumbnailCache.supportsThumbnail(for: publicHTML))
        #expect(!PublicBlobThumbnailCache.supportsThumbnail(for: publicPDF))
        #expect(!PublicBlobThumbnailCache.supportsThumbnail(for: oversizedImage))
        #expect(!PublicBlobThumbnailCache.supportsThumbnail(for: spacePNG))
    }

    @Test("thumbnail cache verifies CIDv1 payload, decodes image, and caches subsequent lookups")
    func thumbnailCacheFetchesVerifiesAndCaches() async throws {
        let pngData = Self.oneByOnePNGData
        let cid = CID.fromBlob(pngData).string
        let transportCounter = CountingBlobTransport()
        let service = BlobPayloadService { _, _ in
            await transportCounter.recordCall()
            return BlobPayloadResponse(data: pngData, contentType: "image/png")
        }
        let cache = PublicBlobThumbnailCache()
        let blob = Self.makeBlob(
            locator: .fixturePublic(cid: cid),
            mimeType: "image/png",
            declaredSize: pngData.count
        )

        let first = await cache.thumbnail(for: blob, using: service)
        let second = await cache.thumbnail(for: blob, using: service)

        #expect(first != nil)
        #expect(second != nil)
        #expect(first?.width == 1)
        #expect(first?.height == 1)
        #expect(await transportCounter.callCount == 1)
        #expect(await cache.cachedThumbnail(for: blob.locator) != nil)
    }

    @Test("thumbnail cache rejects active HTTP Content-Type even when declared metadata says image/png")
    func thumbnailCacheBlocksActiveHTTPContentType() async {
        let pngData = Self.oneByOnePNGData
        let cid = CID.fromBlob(pngData).string
        let service = BlobPayloadService { _, _ in
            BlobPayloadResponse(data: pngData, contentType: "image/svg+xml")
        }
        let cache = PublicBlobThumbnailCache()
        let blob = Self.makeBlob(
            locator: .fixturePublic(cid: cid),
            mimeType: "image/png",
            declaredSize: pngData.count
        )

        let image = await cache.thumbnail(for: blob, using: service)
        #expect(image == nil)
        #expect(await cache.cachedThumbnail(for: blob.locator) == nil)
    }

    @Test("drag exporter writes verified public blob bytes and blocks permissioned Spaces")
    func dragExporterExportsPublicAndBlocksSpace() async throws {
        let root = try FixtureRoot.make(prefix: "blob-drag-export")
        defer { try? FileManager.default.removeItem(at: root) }

        let pngData = Self.oneByOnePNGData
        let cid = CID.fromBlob(pngData).string
        let transportCounter = CountingBlobTransport()
        let service = BlobPayloadService { _, _ in
            await transportCounter.recordCall()
            return BlobPayloadResponse(data: pngData, contentType: "image/png")
        }

        let publicBlob = Self.makeBlob(
            locator: .fixturePublic(cid: cid),
            mimeType: "image/png",
            declaredSize: pngData.count
        )
        let exportedURL = try await PublicBlobDragExporter.exportVerifiedFile(
            for: publicBlob,
            using: service,
            rootDirectory: root
        )
        #expect(exportedURL.lastPathComponent == "\(cid).png")
        #expect(try Data(contentsOf: exportedURL) == pngData)
        #expect(await transportCounter.callCount == 1)

        let spaceBlob = Self.makeBlob(
            locator: .fixtureSpace(cid: cid),
            mimeType: "image/png",
            declaredSize: pngData.count
        )
        await #expect(throws: BlobPayloadError.unsupportedScope) {
            _ = try await PublicBlobDragExporter.exportVerifiedFile(
                for: spaceBlob,
                using: service,
                rootDirectory: root
            )
        }
        #expect(await transportCounter.callCount == 1)
    }

    @Test("JSONTreeNode parses structured records deterministically with sorted keys and summaries")
    func jsonTreeNodeParsing() throws {
        let raw = #"""
        {
          "zFlag": true,
          "aText": "hello",
          "count": 42,
          "empty": null,
          "items": [1, 2, 3],
          "nested": {
            "inner": "value"
          }
        }
        """#
        let root = try #require(JSONTreeNode.parse(rawJSON: raw))
        #expect(root.isContainer)
        #expect(root.collapsedSummary == "{6 keys}")
        #expect(root.children.map(\.key) == ["aText", "count", "empty", "items", "nested", "zFlag"])

        let items = try #require(root.children.first { $0.key == "items" })
        #expect(items.collapsedSummary == "[3 items]")

        let nested = try #require(root.children.first { $0.key == "nested" })
        #expect(nested.collapsedSummary == "{1 key}")

        let defaults = JSONTreeNode.defaultExpandedIDs(in: root, maxDepth: 1)
        #expect(defaults.contains(root.id))
        #expect(defaults.contains(nested.id))
        #expect(JSONTreeNode.allContainerIDs(in: root) == Set([root.id, items.id, nested.id]))
        #expect(JSONTreeNode.parse(rawJSON: "{not valid json") == nil)
    }

    @Test("openBlob switches to Public Files, selects the referenced CID, and opens the inspector")
    @MainActor
    func openBlobNavigatesAndSelectsCID() async throws {
        let store = PublicRepositoryStore(
            service: FixturePublicRepositoryService(),
            blobService: FixturePublicBlobService()
        )
        let session = BrowserSession()
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())

        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("fixture.test"),
            store: store,
            session: session,
            recents: recents
        )
        let repository = try #require(store.state.snapshot?.repository)
        session.navigate(
            to: BrowserPath(
                source: .account(did: repository.did, destination: .publicRecords),
                components: [.repository(repository.scope), .collection(scope: repository.scope, collection: "app.bsky.feed.post")],
                repositoryDestination: .records
            )
        )
        session.isInspectorPresented = false

        let targetCID = PublicBrowserFixture.blobCIDs[0]
        let opened = await PublicRepositoryOpenCoordinator.openBlob(
            cid: targetCID,
            in: repository.scope,
            store: store,
            session: session
        )
        #expect(opened)

        #expect(session.path?.repositoryDestination == .files)
        #expect(session.selectedSource == .account(did: repository.did, destination: .publicBlobs))
        #expect(session.primarySelection == .blob(BlobLocator(scope: repository.scope, cid: targetCID)))
        #expect(session.isInspectorPresented)
    }

    @Test("thumbnail cache cancels queued waiters before acquiring a fetch slot")
    func thumbnailCacheCancelsQueuedWaiterBeforeAcquiringFetchSlot() async throws {
        let png1 = try Self.makePNGData(width: 16, height: 16, fill: 40)
        let png2 = try Self.makePNGData(width: 18, height: 18, fill: 120)
        let png3 = try Self.makePNGData(width: 20, height: 20, fill: 200)
        let cid1 = CID.fromBlob(png1).string
        let cid2 = CID.fromBlob(png2).string
        let cid3 = CID.fromBlob(png3).string

        let transport = GatedPublicBlobTransport(
            payloads: [cid1: png1, cid2: png2, cid3: png3],
            gatedCIDs: [cid1]
        )
        let service = BlobPayloadService { url, _ in
            try await transport.fetch(url: url)
        }
        let cache = PublicBlobThumbnailCache(maxConcurrentFetches: 1)

        let blob1 = Self.makeBlob(locator: .fixturePublic(cid: cid1), mimeType: "image/png", declaredSize: png1.count)
        let blob2 = Self.makeBlob(locator: .fixturePublic(cid: cid2), mimeType: "image/png", declaredSize: png2.count)
        let blob3 = Self.makeBlob(locator: .fixturePublic(cid: cid3), mimeType: "image/png", declaredSize: png3.count)

        let task1 = Task { await cache.thumbnail(for: blob1, using: service) }
        await transport.waitForStart(cid: cid1)

        // Queued behind blob1 on the single fetch slot.
        let task2 = Task { await cache.thumbnail(for: blob2, using: service) }
        try await Task.sleep(for: .milliseconds(25))
        task2.cancel()
        #expect(await task2.value == nil)

        // Visible blob3 queues and acquires the slot as soon as blob1 releases it.
        let task3 = Task { await cache.thumbnail(for: blob3, using: service) }
        try await Task.sleep(for: .milliseconds(20))

        await transport.release(cid: cid1)

        let image1 = await task1.value
        let image3 = await task3.value
        #expect(image1?.width == 16)
        #expect(image3?.width == 20)

        let started = await transport.startedCIDs
        #expect(started.contains(cid1))
        #expect(started.contains(cid3))
        #expect(!started.contains(cid2))
    }

    @Test("thumbnail cache preserves in-flight fetch until last caller cancels, then cancels fetch")
    func thumbnailCacheReferenceCountedCancellation() async throws {
        let pngA = try Self.makePNGData(width: 24, height: 24, fill: 90)
        let pngB = try Self.makePNGData(width: 28, height: 28, fill: 170)
        let cidA = CID.fromBlob(pngA).string
        let cidB = CID.fromBlob(pngB).string

        let transport = GatedPublicBlobTransport(
            payloads: [cidA: pngA, cidB: pngB],
            gatedCIDs: [cidA, cidB]
        )
        let service = BlobPayloadService { url, _ in
            try await transport.fetch(url: url)
        }
        let cache = PublicBlobThumbnailCache(maxConcurrentFetches: 2)

        let blobA = Self.makeBlob(locator: .fixturePublic(cid: cidA), mimeType: "image/png", declaredSize: pngA.count)
        let blobB = Self.makeBlob(locator: .fixturePublic(cid: cidB), mimeType: "image/png", declaredSize: pngB.count)

        // Part 1: cancelling one of two callers keeps the shared fetch alive for the remaining caller.
        let callerA1 = Task { await cache.thumbnail(for: blobA, using: service) }
        await transport.waitForStart(cid: cidA)
        let callerA2 = Task { await cache.thumbnail(for: blobA, using: service) }
        try await Task.sleep(for: .milliseconds(25))

        callerA1.cancel()
        #expect(await callerA1.value == nil)
        #expect(!(await transport.cancelledCIDs.contains(cidA)))

        await transport.release(cid: cidA)
        let imageA = await callerA2.value
        #expect(imageA?.width == 24)
        #expect(await transport.startedCIDs.filter { $0 == cidA }.count == 1)

        // Part 2: cancelling the final caller cancels the underlying in-flight fetch.
        let callerB1 = Task { await cache.thumbnail(for: blobB, using: service) }
        await transport.waitForStart(cid: cidB)
        let callerB2 = Task { await cache.thumbnail(for: blobB, using: service) }
        try await Task.sleep(for: .milliseconds(25))

        callerB1.cancel()
        callerB2.cancel()

        await transport.waitForCancellation(cid: cidB)
        #expect(await callerB1.value == nil)
        #expect(await callerB2.value == nil)
        #expect(await transport.cancelledCIDs.contains(cidB))
        #expect(await cache.cachedThumbnail(for: blobB.locator) == nil)
    }

    @Test("thumbnail cache clear bumps generation, cancels in-flight work, and rejects stale decode repopulation")
    func thumbnailCacheClearGenerationPreventsStaleRepopulation() async throws {
        let png = try Self.makePNGData(width: 22, height: 22, fill: 150)
        let cid = CID.fromBlob(png).string
        let blob = Self.makeBlob(locator: .fixturePublic(cid: cid), mimeType: "image/png", declaredSize: png.count)

        let service = BlobPayloadService { _, _ in
            BlobPayloadResponse(data: png, contentType: "image/png")
        }

        let decodeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let cache = PublicBlobThumbnailCache(decoder: { data, maxSide in
            decodeStarted.signal()
            _ = allowFinish.wait(timeout: .now() + .seconds(5))
            return PublicBlobThumbnailCache.decodeThumbnail(from: data, maxPixelSize: maxSide)
        })

        let inFlight = Task { await cache.thumbnail(for: blob, using: service) }
        let started = await Self.waitForSemaphore(decodeStarted)
        #expect(started)

        await cache.clear()
        #expect(await inFlight.value == nil)

        allowFinish.signal()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await cache.cachedThumbnail(for: blob.locator) == nil)
    }

    @Test("cachedThumbnail completes immediately without waiting behind an in-progress decode")
    func cachedThumbnailDoesNotWaitBehindInProgressDecode() async throws {
        let pngA = try Self.makePNGData(width: 20, height: 20, fill: 50)
        let pngB = try Self.makePNGData(width: 30, height: 30, fill: 220)
        let cidA = CID.fromBlob(pngA).string
        let cidB = CID.fromBlob(pngB).string

        let service = BlobPayloadService { url, _ in
            let cid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "cid" })?
                .value
            if cid == cidA {
                return BlobPayloadResponse(data: pngA, contentType: "image/png")
            }
            return BlobPayloadResponse(data: pngB, contentType: "image/png")
        }

        let decodeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let cache = PublicBlobThumbnailCache(decoder: { data, maxSide in
            if data == pngB {
                decodeStarted.signal()
                _ = allowFinish.wait(timeout: .now() + .seconds(5))
            }
            return PublicBlobThumbnailCache.decodeThumbnail(from: data, maxPixelSize: maxSide)
        })

        let blobA = Self.makeBlob(locator: .fixturePublic(cid: cidA), mimeType: "image/png", declaredSize: pngA.count)
        let blobB = Self.makeBlob(locator: .fixturePublic(cid: cidB), mimeType: "image/png", declaredSize: pngB.count)

        #expect(await cache.thumbnail(for: blobA, using: service) != nil)

        let slowTask = Task { await cache.thumbnail(for: blobB, using: service) }
        let started = await Self.waitForSemaphore(decodeStarted)
        #expect(started)

        // Must return immediately while blobB is still decoding off-actor.
        let cachedA = await cache.cachedThumbnail(for: blobA.locator)
        #expect(cachedA?.width == 20)

        allowFinish.signal()
        let imageB = await slowTask.value
        #expect(imageB?.width == 30)
    }

    @Test("BlobInspectorView decodes inline preview images off MainActor and enforces bounded downsampling")
    @MainActor
    func blobInspectorDecodesInlinePreviewOffMainActor() async throws {
        let root = try FixtureRoot.make(prefix: "blob-inspector-decode")
        defer { try? FileManager.default.removeItem(at: root) }

        let png = try Self.makePNGData(width: 600, height: 300, fill: 180)
        let fileURL = root.appendingPathComponent("preview.png")
        try png.write(to: fileURL)

        // 1. Existing 600x300 success case respects maxPixelSize.
        let decoded = await BlobInspectorView.decodeInlinePreviewImage(from: fileURL, maxPixelSize: 200)
        #expect(decoded?.width == 200)
        #expect(decoded?.height == 100)

        // 2. Invalid maxPixelSize values are rejected up front without invoking thumbnail decoding.
        let invalidSizeInvoked = LockedFlag()
        let zeroResult = await BlobInspectorView.decodeInlinePreviewImage(
            from: fileURL,
            maxPixelSize: 0,
            thumbnailDecoder: { url, _ in
                invalidSizeInvoked.set()
                return BlobInspectorView.createBoundedThumbnail(from: url, maxPixelSize: 200)
            }
        )
        let negativeResult = await BlobInspectorView.decodeInlinePreviewImage(
            from: fileURL,
            maxPixelSize: -200,
            thumbnailDecoder: { url, _ in
                invalidSizeInvoked.set()
                return BlobInspectorView.createBoundedThumbnail(from: url, maxPixelSize: 200)
            }
        )
        #expect(zeroResult == nil)
        #expect(negativeResult == nil)
        #expect(!invalidSizeInvoked.value)
        #expect(BlobInspectorView.createBoundedThumbnail(from: fileURL, maxPixelSize: 0) == nil)
        #expect(BlobInspectorView.createBoundedThumbnail(from: fileURL, maxPixelSize: -1) == nil)

        // 3. When bounded thumbnail creation fails, decoding fails gracefully without falling back to full resolution.
        let failedThumbnail = await BlobInspectorView.decodeInlinePreviewImage(
            from: fileURL,
            maxPixelSize: 200,
            thumbnailDecoder: { _, _ in nil }
        )
        #expect(failedThumbnail == nil)

        let invalidURL = root.appendingPathComponent("not-an-image.bin")
        try Data("not a valid image".utf8).write(to: invalidURL)
        #expect(await BlobInspectorView.decodeInlinePreviewImage(from: invalidURL, maxPixelSize: 200) == nil)

        // 4. Returned images whose dimensions exceed maxPixelSize are rejected.
        let fullResolutionImage = try #require(
            BlobInspectorView.createBoundedThumbnail(from: fileURL, maxPixelSize: 600)
        )
        #expect(fullResolutionImage.width == 600)
        #expect(fullResolutionImage.height == 300)
        let oversizedRejected = await BlobInspectorView.decodeInlinePreviewImage(
            from: fileURL,
            maxPixelSize: 200,
            thumbnailDecoder: { _, _ in fullResolutionImage }
        )
        #expect(oversizedRejected == nil)

        // 5. Pre-cancelled task returns nil up front without invoking thumbnail decoding.
        let preCancelInvoked = LockedFlag()
        let preCancelStarted = DispatchSemaphore(value: 0)
        let allowPreCancelCheck = DispatchSemaphore(value: 0)
        let preCancelledTask = Task.detached { () -> CGImage? in
            preCancelStarted.signal()
            _ = await Self.waitForSemaphore(allowPreCancelCheck)
            return await BlobInspectorView.decodeInlinePreviewImage(
                from: fileURL,
                maxPixelSize: 200,
                thumbnailDecoder: { url, limit in
                    preCancelInvoked.set()
                    return BlobInspectorView.createBoundedThumbnail(from: url, maxPixelSize: limit)
                }
            )
        }
        let preCancelDidStart = await Self.waitForSemaphore(preCancelStarted)
        #expect(preCancelDidStart)
        preCancelledTask.cancel()
        allowPreCancelCheck.signal()
        #expect(await preCancelledTask.value == nil)
        #expect(!preCancelInvoked.value)

        // 6. Mid-flight cancellation during thumbnail creation runs off MainActor and returns nil without full-res fallback.
        let decodeStarted = DispatchSemaphore(value: 0)
        let allowFinish = DispatchSemaphore(value: 0)
        let ranOffMainThread = LockedFlag()
        let cancelledTask = Task {
            await BlobInspectorView.decodeInlinePreviewImage(
                from: fileURL,
                maxPixelSize: 200,
                thumbnailDecoder: { url, limit in
                    if !Thread.isMainThread {
                        ranOffMainThread.set()
                    }
                    decodeStarted.signal()
                    _ = allowFinish.wait(timeout: .now() + .seconds(5))
                    return BlobInspectorView.createBoundedThumbnail(from: url, maxPixelSize: limit)
                }
            )
        }
        let didStartDecode = await Self.waitForSemaphore(decodeStarted)
        #expect(didStartDecode)
        cancelledTask.cancel()
        allowFinish.signal()
        #expect(await cancelledTask.value == nil)
        #expect(ranOffMainThread.value)
    }

    @Test("PreparedJSONTree precomputes container indexes in one pass and flattens visible rows lazily")
    func preparedJSONTreeIndexesAndFlattensRows() throws {
        let raw = #"""
        {
          "zFlag": true,
          "aText": "hello",
          "items": [1, 2],
          "nested": {
            "deeper": {
              "leaf": 99
            }
          }
        }
        """#
        let prepared = try #require(PreparedJSONTree.parse(rawJSON: raw, defaultMaxDepth: 1))
        #expect(prepared.allContainerIDs == Set(["$", "$.items", "$.nested", "$.nested.deeper"]))
        #expect(prepared.allExpandableChildIDs == Set(["$.items", "$.nested", "$.nested.deeper"]))
        #expect(prepared.defaultExpandedIDs == Set(["$", "$.items", "$.nested"]))
        #expect(prepared.defaultExpandedTopLevelChildIDs == Set(["$.items", "$.nested"]))

        let initialRows = prepared.flattenedVisibleRows(
            expanded: prepared.defaultExpandedIDs,
            unwrapRootContainer: true,
            includeEmptyRoot: true,
            treatEmptyContainersAsExpandable: true
        )
        #expect(initialRows.map(\.id) == [
            "$.aText",
            "$.items",
            "$.items[0]",
            "$.items[1]",
            "$.nested",
            "$.nested.deeper",
            "$.zFlag"
        ])
        #expect(initialRows.first(where: { $0.id == "$.nested.deeper" })?.isExpanded == false)

        var expanded = prepared.defaultExpandedIDs
        expanded.insert("$.nested.deeper")
        let expandedRows = prepared.flattenedVisibleRows(
            expanded: expanded,
            unwrapRootContainer: true,
            includeEmptyRoot: true,
            treatEmptyContainersAsExpandable: true
        )
        #expect(expandedRows.contains(where: { $0.id == "$.nested.deeper.leaf" && $0.depth == 2 }))
    }

    @Test("PreparedJSONTree.prepare respects task cancellation and JSONTreeNode serializes container copy lazily")
    func preparedJSONTreeCancellationAndLazyCopy() async throws {
        let raw = #"{"b":2,"a":{"z":true,"m":[1,"x",null]}}"#

        let cancelledTask = Task {
            await PreparedJSONTree.prepare(rawJSON: raw)
        }
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == nil)

        let prepared = try #require(await PreparedJSONTree.prepare(rawJSON: raw))
        let containerNode = try #require(prepared.root.children.first(where: { $0.key == "a" }))
        let copied = containerNode.serializedCopyString()
        let data = try #require(copied.data(using: .utf8))
        let reparsed = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(reparsed["z"] as? Bool == true)
        #expect((reparsed["m"] as? [Any])?.count == 3)
        let mRange = try #require(copied.range(of: "\"m\""))
        let zRange = try #require(copied.range(of: "\"z\""))
        #expect(mRange.lowerBound < zRange.lowerBound)
    }

    @MainActor
    @Test("RecordInspectorFieldCache skips parsing in raw/tree mode, reuses cache, and drops stale results")
    func recordInspectorFieldCacheRawSkipAndStaleCancellation() async {
        actor InvocationCounter {
            var count = 0
            func increment() { count += 1 }
            func value() -> Int { count }
        }

        let cache = RecordInspectorFieldCache()
        let counter = InvocationCounter()
        let jsonA = #"{"$type":"space.swan.doc","title":"Alpha"}"#
        let jsonB = #"{"$type":"space.swan.doc","title":"Beta"}"#

        // Raw/Tree mode performs zero parses
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: true) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 0)
        #expect(cache.parseCount == 0)
        #expect(cache.fields.isEmpty)

        // Switching to structured fields mode parses once
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: false) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 1)
        #expect(cache.parseCount == 1)
        #expect(cache.fields.contains(where: { $0.key == "title" && $0.value == "Alpha" }))

        // Repeated prepare for the same record reuses cached fields without re-parsing
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: false) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 1)
        #expect(cache.parseCount == 1)

        // Stale slow parse for record A is dropped once record B supersedes it
        let slowTaskA = Task {
            await cache.prepare(recordID: "rec-stale", json: jsonA, showRawJSON: false) { raw in
                try? await Task.sleep(for: .milliseconds(80))
                return RecordInspectorFieldParser.parseFields(from: raw)
            }
        }
        await Task.yield()
        await cache.prepare(recordID: "rec-b", json: jsonB, showRawJSON: false) { raw in
            RecordInspectorFieldParser.parseFields(from: raw)
        }
        await slowTaskA.value

        #expect(cache.cachedKey == RecordInspectorFieldCache.Key(recordID: "rec-b", json: jsonB))
        #expect(cache.fields.contains(where: { $0.key == "title" && $0.value == "Beta" }))
        #expect(!cache.fields.contains(where: { $0.value == "Alpha" }))
    }

    private static func waitForSemaphore(_ semaphore: DispatchSemaphore, seconds: Int = 5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = semaphore.wait(timeout: .now() + .seconds(seconds)) == .success
                continuation.resume(returning: result)
            }
        }
    }

    private static func makePNGData(width: Int, height: Int, fill: UInt8) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let pixels = try #require(rep.bitmapData)
        pixels.update(repeating: fill, count: rep.bytesPerPlane)
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}

private actor GatedPublicBlobTransport {
    private let payloads: [String: Data]
    private var gatedCIDs: Set<String>
    private(set) var startedCIDs: [String] = []
    private(set) var cancelledCIDs: Set<String> = []
    private var startWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var cancelWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var pendingFetches: [String: [UUID: CheckedContinuation<Void, Error>]] = [:]

    init(payloads: [String: Data], gatedCIDs: Set<String>) {
        self.payloads = payloads
        self.gatedCIDs = gatedCIDs
    }

    func fetch(url: URL) async throws -> BlobPayloadResponse {
        let cid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "cid" })?
            .value ?? ""

        startedCIDs.append(cid)
        if let waiters = startWaiters.removeValue(forKey: cid) {
            for waiter in waiters { waiter.resume() }
        }

        if gatedCIDs.contains(cid) {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        recordCancellation(cid: cid)
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if !gatedCIDs.contains(cid) {
                        continuation.resume()
                        return
                    }
                    pendingFetches[cid, default: [:]][id] = continuation
                }
            } onCancel: {
                Task { await self.cancelPendingFetch(cid: cid, id: id) }
            }
        }

        try Task.checkCancellation()
        guard let data = payloads[cid] else {
            throw BlobPayloadError.blobNotFound(cid: cid)
        }
        return BlobPayloadResponse(data: data, contentType: "image/png")
    }

    func waitForStart(cid: String) async {
        if startedCIDs.contains(cid) { return }
        await withCheckedContinuation { continuation in
            startWaiters[cid, default: []].append(continuation)
        }
    }

    func waitForCancellation(cid: String) async {
        if cancelledCIDs.contains(cid) { return }
        await withCheckedContinuation { continuation in
            cancelWaiters[cid, default: []].append(continuation)
        }
    }

    func release(cid: String) {
        gatedCIDs.remove(cid)
        if let pending = pendingFetches.removeValue(forKey: cid) {
            for continuation in pending.values {
                continuation.resume()
            }
        }
    }

    private func cancelPendingFetch(cid: String, id: UUID) {
        if let continuation = pendingFetches[cid]?.removeValue(forKey: id) {
            recordCancellation(cid: cid)
            continuation.resume(throwing: CancellationError())
        }
    }

    private func recordCancellation(cid: String) {
        cancelledCIDs.insert(cid)
        if let waiters = cancelWaiters.removeValue(forKey: cid) {
            for waiter in waiters { waiter.resume() }
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}
