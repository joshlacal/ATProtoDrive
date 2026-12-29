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
        // Verify sortedKeys formatting places "m" before "z"
        let mRange = try #require(copied.range(of: "\"m\""))
        let zRange = try #require(copied.range(of: "\"z\""))
        #expect(mRange.lowerBound < zRange.lowerBound)
    }
}
