import CoreServices
import CryptoKit
import Darwin
import Foundation
import os
import PetrelCore
import Testing
@testable import ATProtoDrive
@testable import DriveCore

private actor TransportCallRecorder {
    private(set) var urls: [URL] = []

    func record(_ url: URL) {
        urls.append(url)
    }
}

private final class TwoPartyBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var arrived = 0
    private var bothArrived = false

    func arriveAndWait(timeout: TimeInterval) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        arrived += 1
        if arrived >= 2 {
            bothArrived = true
            condition.broadcast()
            return true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !bothArrived {
            if !condition.wait(until: deadline) {
                return bothArrived
            }
        }
        return true
    }
}

private enum StubBlobProtocolAction: Sendable {
    case redirect(statusCode: Int, location: String)
    case response(statusCode: Int, headers: [String: String], chunks: [Data])
}

private final class StubBlobURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock(
        initialState: (
            routes: [String: StubBlobProtocolAction](),
            recordedRequests: [String: [URLRequest]]()
        )
    )

    static func register(routeKey: String, action: StubBlobProtocolAction) {
        state.withLock { $0.routes[routeKey] = action }
    }

    static func clear(routeKeys: [String]) {
        state.withLock { s in
            for key in routeKeys {
                s.routes.removeValue(forKey: key)
                s.recordedRequests.removeValue(forKey: key)
            }
        }
    }

    static func recordedRequests(for routeKey: String) -> [URLRequest] {
        state.withLock { $0.recordedRequests[routeKey] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let key = url.absoluteString
        let action: StubBlobProtocolAction? = Self.state.withLock { s in
            s.recordedRequests[key, default: []].append(request)
            return s.routes[key]
        }

        guard let action else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        switch action {
        case .redirect(let statusCode, let location):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            guard let nextURL = URL(string: location, relativeTo: url)?.absoluteURL else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            var redirectedRequest = request
            redirectedRequest.url = nextURL
            redirectedRequest.setValue("Bearer leaked-token", forHTTPHeaderField: "Authorization")
            redirectedRequest.setValue("dpop-proof", forHTTPHeaderField: "DPoP")
            redirectedRequest.setValue("sid=leaked", forHTTPHeaderField: "Cookie")
            client?.urlProtocol(self, wasRedirectedTo: redirectedRequest, redirectResponse: response)

        case .response(let statusCode, let headers, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

@Suite("Blob payload service")
struct BlobPayloadServiceTests {
    private static func sha256Hex(_ data: Data) -> String {
        Data(CryptoKit.SHA256.hash(data: data))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    @Test("builds canonical unauthenticated com.atproto.sync.getBlob URL")
    func buildsPublicGetBlobURL() throws {
        let pdsURL = try #require(URL(string: "https://pds.example.com"))
        let url = try BlobPayloadService.buildPublicGetBlobURL(
            did: "did:plc:alice123",
            pdsURL: pdsURL,
            cid: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "https")
        #expect(components.host == "pds.example.com")
        #expect(components.path == "/xrpc/com.atproto.sync.getBlob")
        #expect(components.queryItems == [
            URLQueryItem(name: "did", value: "did:plc:alice123"),
            URLQueryItem(name: "cid", value: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku")
        ])
    }

    @Test("rejects permissioned Space scope before touching transport across all entry points")
    func rejectsSpaceScopeWithoutTransportFallback() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-space-guard")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = TransportCallRecorder()
        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: Data("should-never-fetch".utf8))
        }

        let spaceLocator = BlobLocator.fixtureSpace(
            cid: CID.fromBlob(Data("secret-space-blob".utf8)).string
        )

        await #expect(throws: BlobPayloadError.unsupportedScope) {
            _ = try await service.fetchVerifiedBlob(spaceLocator)
        }
        await #expect(throws: BlobPayloadError.unsupportedScope) {
            _ = try await service.materializePreview(for: spaceLocator, mimeType: "image/png")
        }
        await #expect(throws: BlobPayloadError.unsupportedScope) {
            _ = try await service.downloadBlob(
                spaceLocator,
                to: root.appendingPathComponent("should-not-exist.png")
            )
        }

        #expect(await recorder.urls.isEmpty)
    }

    @Test("verifies valid CIDv1 raw SHA-256 payload and reports exact SHA-256 hex digest")
    func verifiesValidCIDv1Payload() async throws {
        let payload = Data("hello verified atproto blob".utf8)
        let cid = CID.fromBlob(payload).string
        let expectedHex = Self.sha256Hex(payload)

        let recorder = TransportCallRecorder()
        let service = BlobPayloadService { url, onProgress in
            await recorder.record(url)
            onProgress(Int64(payload.count), Int64(payload.count))
            return BlobPayloadResponse(data: payload, contentType: "text/plain; charset=utf-8")
        }

        let locator = BlobLocator.fixturePublic(cid: cid)
        let verified = try await service.fetchVerifiedBlob(locator)

        #expect(verified.data == payload)
        #expect(verified.contentType == "text/plain")
        #expect(verified.verification.cid == cid)
        #expect(verified.verification.sha256Hex == expectedHex)
        #expect(verified.verification.byteCount == Int64(payload.count))
        #expect(verified.verification.state == .hashVerified(sha256: expectedHex))

        let calls = await recorder.urls
        #expect(calls.count == 1)
        #expect(calls[0].path == "/xrpc/com.atproto.sync.getBlob")
    }

    @Test("fails closed on CIDv1 SHA-256 digest mismatch and writes nothing to disk")
    func failsClosedOnDigestMismatch() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-mismatch")
        defer { try? FileManager.default.removeItem(at: root) }

        let expectedData = Data("authentic bytes".utf8)
        let tamperedData = Data("tampered bytes!".utf8)
        let expectedCID = CID.fromBlob(expectedData).string
        let expectedHex = Self.sha256Hex(expectedData)
        let actualHex = Self.sha256Hex(tamperedData)

        let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: tamperedData, contentType: "image/png")
        }

        let locator = BlobLocator.fixturePublic(cid: expectedCID)
        let expectedError = BlobPayloadError.cidDigestMismatch(
            cid: expectedCID,
            expectedSHA256: expectedHex,
            actualSHA256: actualHex
        )

        await #expect(throws: expectedError) {
            _ = try await service.fetchVerifiedBlob(locator)
        }

        let previewURL = try service.previewFileURL(for: locator, mimeType: "image/png")
        await #expect(throws: expectedError) {
            _ = try await service.materializePreview(for: locator, mimeType: "image/png")
        }
        #expect(!FileManager.default.fileExists(atPath: previewURL.path))

        let downloadURL = root.appendingPathComponent("download.png")
        await #expect(throws: expectedError) {
            _ = try await service.downloadBlob(locator, to: downloadURL)
        }
        #expect(!FileManager.default.fileExists(atPath: downloadURL.path))
    }

    @Test("rejects CIDv0, non-raw codecs, and malformed base32 CIDs")
    func rejectsMalformedAndUnsupportedCIDs() throws {
        let sample = Data("sample".utf8)

        #expect(throws: BlobPayloadError.self) {
            _ = try BlobPayloadService.verify(
                data: sample,
                expectedCID: "QmYwAPJzv5CZsnAzt8auVZRnA2P3b8aJ7hT9aQ2bQ3bQ3b"
            )
        }

        let dagCBORCID = CID.fromDAGCBOR(sample).string
        #expect(throws: BlobPayloadError.self) {
            _ = try BlobPayloadService.verify(data: sample, expectedCID: dagCBORCID)
        }

        let validCID = CID.fromBlob(sample).string
        #expect(throws: BlobPayloadError.self) {
            _ = try BlobPayloadService.verify(data: sample, expectedCID: validCID.uppercased())
        }

        #expect(throws: BlobPayloadError.self) {
            _ = try BlobPayloadService.verify(data: sample, expectedCID: "bafkreiINVALID!!!")
        }
    }

    @Test("materializes previews into qualified DID-sanitized temp directories")
    func materializesQualifiedPreviewPaths() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-previews")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let cid = CID.fromBlob(payload).string

        let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: payload, contentType: "image/png")
        }

        let aliceLocator = BlobLocator.fixturePublic(did: "did:plc:alice", cid: cid)
        let bobLocator = BlobLocator.fixturePublic(did: "did:plc:bob", cid: cid)

        let alicePreview = try await service.materializePreview(for: aliceLocator, mimeType: "image/png")
        let bobPreview = try await service.materializePreview(for: bobLocator, mimeType: "image/png")

        #expect(alicePreview.fileURL != bobPreview.fileURL)
        #expect(alicePreview.fileURL.deletingLastPathComponent().lastPathComponent == "did_plc_alice")
        #expect(bobPreview.fileURL.deletingLastPathComponent().lastPathComponent == "did_plc_bob")
        #expect(alicePreview.fileURL.lastPathComponent == "\(cid).png")
        #expect(try Data(contentsOf: alicePreview.fileURL) == payload)
        #expect(try Data(contentsOf: bobPreview.fileURL) == payload)
    }

    @Test("downloads verified bytes atomically to destination URL and emits running/verifying progress")
    func downloadsAtomicallyAndReportsProgress() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-download")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data(repeating: 0x2A, count: 4_096)
        let cid = CID.fromBlob(payload).string
        let destination = root.appendingPathComponent("nested/output.bin")

        let progressEvents = OSAllocatedUnfairLock(initialState: [(TransferState, Int64, Int64?)]())
        let service = BlobPayloadService(previewRootDirectory: root) { _, onProgress in
            onProgress(2_048, 4_096)
            onProgress(4_096, 4_096)
            return BlobPayloadResponse(data: payload, contentType: "application/octet-stream")
        }

        let result = try await service.downloadBlob(
            .fixturePublic(cid: cid),
            to: destination
        ) { state, done, total in
            progressEvents.withLock { $0.append((state, done, total)) }
        }

        #expect(result.destinationURL == destination)
        #expect(result.verification.byteCount == 4_096)
        #expect(try Data(contentsOf: destination) == payload)

        let states = progressEvents.withLock { $0.map(\.0) }
        #expect(states.contains(.running))
        #expect(states.contains(.verifying))
    }

    @Test("flags HTML and SVG as active download-only formats and allows safe raster images inline")
    func activeFormatSafetyPolicy() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-active-formats")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: "text/html"))
        #expect(BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: "text/html; charset=utf-8"))
        #expect(BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: "application/xhtml+xml"))
        #expect(BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: "image/svg+xml"))
        #expect(!BlobPayloadService.isInlinePreviewableImage(mimeType: "image/svg+xml"))

        #expect(!BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: "image/png"))
        #expect(BlobPayloadService.isInlinePreviewableImage(mimeType: "image/png"))
        #expect(BlobPayloadService.isInlinePreviewableImage(mimeType: "image/jpeg"))
        #expect(BlobPayloadService.isInlinePreviewableImage(mimeType: "image/webp"))

        let svgBytes = Data("<svg xmlns='http://www.w3.org/2000/svg'></svg>".utf8)
        let svgCID = CID.fromBlob(svgBytes).string
        let recorder = TransportCallRecorder()
        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: svgBytes, contentType: "image/svg+xml")
        }

        await #expect(throws: BlobPayloadError.activeFormatDownloadOnly(mimeType: "image/svg+xml")) {
            _ = try await service.materializePreview(
                for: .fixturePublic(cid: svgCID),
                mimeType: "image/svg+xml"
            )
        }
        #expect(await recorder.urls.isEmpty)
    }

    @Test(arguments: [
        "http://pds.example.com",
        "http://localhost:2583",
        "https://localhost:2583",
        "https://127.0.0.1",
        "https://[::1]",
        "https://169.254.169.254",
        "https://10.0.0.1",
        "https://192.168.1.1",
        "https://node.local",
        "https://auth.internal",
        "https://mesh.alt",
        "https://router.in-addr.arpa",
        "https://hidden.onion",
        "https://identity.test",
        "https://user:pass@pds.example.com",
        "https://pds.example.com/subpath"
    ])
    func buildPublicGetBlobURLRejectsPlaintextHTTPAndDisallowedHosts(rawPDS: String) throws {
        let pdsURL = try #require(URL(string: rawPDS))
        #expect(throws: BlobPayloadError.invalidPDSURL(pdsURL.absoluteString)) {
            _ = try BlobPayloadService.buildPublicGetBlobURL(
                did: "did:plc:alice123",
                pdsURL: pdsURL,
                cid: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
            )
        }
    }

    @Test("buildPublicGetBlobURL canonicalizes HTTPS origins and allows localhost HTTP only in dev mode")
    func buildPublicGetBlobURLCanonicalizationAndDevLocalhost() throws {
        let upperPDS = try #require(URL(string: "https://PDS.EXAMPLE.COM:443/"))
        let canonical = try BlobPayloadService.buildPublicGetBlobURL(
            did: "did:plc:alice123",
            pdsURL: upperPDS,
            cid: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        )
        #expect(
            canonical.absoluteString
                == "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:alice123&cid=bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        )

        let localhostPDS = try #require(URL(string: "http://localhost:2583/"))
        let devURL = try BlobPayloadService.buildPublicGetBlobURL(
            did: "did:plc:alice123",
            pdsURL: localhostPDS,
            cid: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
            allowLocalhostDevelopment: true
        )
        #expect(
            devURL.absoluteString
                == "http://localhost:2583/xrpc/com.atproto.sync.getBlob?did=did:plc:alice123&cid=bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"
        )
    }

    @Test("live anonymous transport blocks disallowed redirects, enforces hop caps, and strips headers")
    func liveAnonymousTransportRedirectPolicy() async throws {
        let config = AnonymousHTTPTransport.makeEphemeralConfiguration(
            protocolClasses: [StubBlobURLProtocol.self]
        )

        let downgradeSource = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=downgrade"
        let ipSource = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=ipredirect"
        let internalSource = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=internal"
        let hop1 = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=hop1"
        let hop2 = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=hop2"
        let hop3 = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=hop3"
        let hop4 = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=hop4"
        let rebindSource = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=rebind"
        let rebindTarget = "https://rebind.example.com/blob"
        let cleanSource = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=clean"
        let cleanTarget = "https://cdn.example.com/blob-clean"

        let keys = [
            downgradeSource, ipSource, internalSource,
            hop1, hop2, hop3, hop4,
            rebindSource, rebindTarget,
            cleanSource, cleanTarget
        ]
        defer { StubBlobURLProtocol.clear(routeKeys: keys) }

        StubBlobURLProtocol.register(
            routeKey: downgradeSource,
            action: .redirect(statusCode: 302, location: "http://pds.example.com/downgraded")
        )
        StubBlobURLProtocol.register(
            routeKey: ipSource,
            action: .redirect(statusCode: 302, location: "https://127.0.0.1/secret")
        )
        StubBlobURLProtocol.register(
            routeKey: internalSource,
            action: .redirect(statusCode: 302, location: "https://auth.internal/secret")
        )
        StubBlobURLProtocol.register(routeKey: hop1, action: .redirect(statusCode: 302, location: hop2))
        StubBlobURLProtocol.register(routeKey: hop2, action: .redirect(statusCode: 302, location: hop3))
        StubBlobURLProtocol.register(routeKey: hop3, action: .redirect(statusCode: 302, location: hop4))
        StubBlobURLProtocol.register(
            routeKey: hop4,
            action: .response(statusCode: 200, headers: [:], chunks: [Data("ok".utf8)])
        )
        StubBlobURLProtocol.register(
            routeKey: rebindSource,
            action: .redirect(statusCode: 302, location: rebindTarget)
        )
        StubBlobURLProtocol.register(
            routeKey: rebindTarget,
            action: .response(statusCode: 200, headers: [:], chunks: [Data("should-not-load".utf8)])
        )
        StubBlobURLProtocol.register(
            routeKey: cleanSource,
            action: .redirect(statusCode: 302, location: cleanTarget)
        )
        StubBlobURLProtocol.register(
            routeKey: cleanTarget,
            action: .response(
                statusCode: 200,
                headers: ["Content-Type": "application/octet-stream"],
                chunks: [Data("verified-redirect".utf8)]
            )
        )

        let transport = BlobPayloadService.makeLiveAnonymousTransport(
            allowLocalhostDevelopment: false,
            maxBytes: 1024,
            maxRedirectHops: 2,
            dnsResolver: { host in
                if host == "rebind.example.com" {
                    return ["10.0.0.42"]
                }
                return ["93.184.216.34"]
            },
            sessionConfiguration: config
        )

        for blocked in [downgradeSource, ipSource, internalSource, hop1, rebindSource] {
            await #expect(throws: BlobPayloadError.self) {
                _ = try await transport(URL(string: blocked)!) { _, _ in }
            }
        }
        #expect(StubBlobURLProtocol.recordedRequests(for: rebindTarget).isEmpty)

        // Allowed redirect succeeds and sends no Authorization / DPoP / Cookie headers
        let allowed = try await transport(URL(string: cleanSource)!) { _, _ in }
        #expect(allowed.data == Data("verified-redirect".utf8))
        let targetRequests = StubBlobURLProtocol.recordedRequests(for: cleanTarget)
        #expect(targetRequests.count == 1)
        #expect(targetRequests[0].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(targetRequests[0].value(forHTTPHeaderField: "DPoP") == nil)
        #expect(targetRequests[0].value(forHTTPHeaderField: "Cookie") == nil)
    }

    @Test("live anonymous transport streams with progress and aborts oversized Content-Length or streamed bodies")
    func liveAnonymousTransportStreamingAndSizeCap() async throws {
        let config = AnonymousHTTPTransport.makeEphemeralConfiguration(
            protocolClasses: [StubBlobURLProtocol.self]
        )

        let streamingURL = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=streamok"
        let headerCapURL = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=headercap"
        let streamCapURL = "https://pds.example.com/xrpc/com.atproto.sync.getBlob?did=did:plc:a&cid=streamcap"
        let keys = [streamingURL, headerCapURL, streamCapURL]
        defer { StubBlobURLProtocol.clear(routeKeys: keys) }

        let chunk = Data(repeating: 0xAB, count: 40_000)
        let fullPayload = chunk + chunk + chunk // 120_000 bytes
        StubBlobURLProtocol.register(
            routeKey: streamingURL,
            action: .response(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/octet-stream",
                    "Content-Length": "\(fullPayload.count)"
                ],
                chunks: [chunk, chunk, chunk]
            )
        )
        StubBlobURLProtocol.register(
            routeKey: headerCapURL,
            action: .response(
                statusCode: 200,
                headers: ["Content-Length": "4096"],
                chunks: [Data(repeating: 0x01, count: 64)]
            )
        )
        StubBlobURLProtocol.register(
            routeKey: streamCapURL,
            action: .response(
                statusCode: 200,
                headers: [:],
                chunks: [
                    Data(repeating: 0x02, count: 200),
                    Data(repeating: 0x03, count: 200)
                ]
            )
        )

        // Incremental progress during bounded streaming
        let streamTransport = BlobPayloadService.makeLiveAnonymousTransport(
            allowLocalhostDevelopment: false,
            maxBytes: 256_000,
            dnsResolver: { _ in ["93.184.216.34"] },
            sessionConfiguration: config
        )
        let progressEvents = OSAllocatedUnfairLock(initialState: [(Int64, Int64?)]())
        let streamed = try await streamTransport(URL(string: streamingURL)!) { done, total in
            progressEvents.withLock { $0.append((done, total)) }
        }
        #expect(streamed.data == fullPayload)
        let recorded = progressEvents.withLock { $0 }
        #expect(recorded.count >= 3)
        #expect(recorded.last?.0 == Int64(fullPayload.count))
        #expect(recorded.last?.1 == Int64(fullPayload.count))

        // Typed payloadTooLarge error on Content-Length pre-check and on unbounded stream
        let tightTransport = BlobPayloadService.makeLiveAnonymousTransport(
            allowLocalhostDevelopment: false,
            maxBytes: 256,
            dnsResolver: { _ in ["93.184.216.34"] },
            sessionConfiguration: config
        )
        await #expect(throws: BlobPayloadError.payloadTooLarge(maxBytes: 256)) {
            _ = try await tightTransport(URL(string: headerCapURL)!) { _, _ in }
        }
        await #expect(throws: BlobPayloadError.payloadTooLarge(maxBytes: 256)) {
            _ = try await tightTransport(URL(string: streamCapURL)!) { _, _ in }
        }
    }

    @Test("enforces strict safe-preview allowlist and rejects active, archive, binary, and missing MIME types")
    func enforcesStrictSafePreviewAllowlist() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-allowlist")
        defer { try? FileManager.default.removeItem(at: root) }

        let allowlisted: [String] = [
            "image/png",
            "image/jpeg",
            "image/jpg",
            "image/gif",
            "image/webp",
            "image/tiff",
            "image/bmp",
            "image/heic",
            "image/avif",
            "application/pdf",
            "text/plain",
            "text/plain; charset=utf-8",
            "audio/mpeg",
            "audio/wav",
            "audio/ogg",
            "audio/mp4",
            "video/mp4",
            "video/quicktime",
            "video/webm"
        ]
        for mime in allowlisted {
            #expect(BlobPayloadService.isSafePreviewFormat(mimeType: mime))
            #expect(!BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: mime))
            #expect(!BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: mime))
        }

        let rejected: [String?] = [
            "application/x-sh",
            "text/x-shellscript",
            "application/x-apple-diskimage",
            "application/zip",
            "application/octet-stream",
            "text/html",
            "application/xhtml+xml",
            "image/svg+xml",
            "",
            nil
        ]
        for mime in rejected {
            #expect(!BlobPayloadService.isSafePreviewFormat(mimeType: mime))
            #expect(BlobPayloadService.isActiveDownloadOnlyFormat(mimeType: mime))
        }
        #expect(!BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: nil))
        #expect(BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: "application/x-sh"))
        #expect(BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: "application/zip"))

        let scriptBytes = Data("#!/bin/sh\necho pwn\n".utf8)
        let scriptCID = CID.fromBlob(scriptBytes).string
        let recorder = TransportCallRecorder()
        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: scriptBytes, contentType: "application/x-sh")
        }

        for mime in ["application/x-sh", "text/x-shellscript", "application/x-apple-diskimage", "application/zip", "application/octet-stream"] {
            await #expect(throws: BlobPayloadError.activeFormatDownloadOnly(mimeType: mime)) {
                _ = try await service.materializePreview(
                    for: .fixturePublic(cid: scriptCID),
                    mimeType: mime
                )
            }
        }
        #expect(await recorder.urls.isEmpty)
    }

    @Test("rejects MIME mismatches and absent or unsafe HTTP Content-Type headers without writing to disk")
    func rejectsMIMEMismatchAndUnsafeHTTPContentType() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-mime-mismatch")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator.fixturePublic(cid: cid)

        let cases: [(requested: String?, http: String?, expectedRejected: String)] = [
            ("image/png", "application/x-sh", "application/x-sh"),
            ("image/png", "application/octet-stream", "application/octet-stream"),
            ("image/png", nil, "unknown"),
            ("image/png", "application/pdf", "application/pdf"),
            (nil, nil, "unknown"),
            (nil, "application/zip", "application/zip")
        ]

        for testCase in cases {
            let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
                BlobPayloadResponse(data: payload, contentType: testCase.http)
            }
            await #expect(throws: BlobPayloadError.activeFormatDownloadOnly(mimeType: testCase.expectedRejected)) {
                _ = try await service.materializePreview(for: locator, mimeType: testCase.requested)
            }
        }

        let pngPreviewURL = try BlobPayloadService(previewRootDirectory: root).previewFileURL(for: locator, mimeType: "image/png")
        let pdfPreviewURL = try BlobPayloadService(previewRootDirectory: root).previewFileURL(for: locator, mimeType: "application/pdf")
        #expect(!FileManager.default.fileExists(atPath: pngPreviewURL.path))
        #expect(!FileManager.default.fileExists(atPath: pdfPreviewURL.path))

        // Benign JPEG alias (image/jpg vs image/jpeg) is accepted
        let jpegService = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: payload, contentType: "image/jpeg")
        }
        let jpegPreview = try await jpegService.materializePreview(for: locator, mimeType: "image/jpg")
        #expect(jpegPreview.contentType == "image/jpeg")
        #expect(jpegPreview.fileURL.pathExtension == "jpg")
    }

    @Test("maps preview file extensions exclusively from the safe-preview allowlist")
    func mapsSafePreviewExtensionsOnly() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-safe-extensions")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "image/png") == "png")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "image/jpeg") == "jpg")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "application/pdf") == "pdf")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "text/plain; charset=utf-8") == "txt")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "audio/mpeg") == "mp3")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "audio/mp4") == "m4a")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "video/mp4") == "mp4")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "video/quicktime") == "mov")
        #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: "video/webm") == "webm")

        let disallowedTypes: [String?] = [
            "application/x-sh",
            "text/x-shellscript",
            "application/x-apple-diskimage",
            "application/zip",
            "text/html",
            "image/svg+xml",
            "application/octet-stream",
            nil
        ]
        for disallowed in disallowedTypes {
            #expect(BlobPayloadService.safePreviewFileExtension(forMIMEType: disallowed) == nil)
        }

        let service = BlobPayloadService(previewRootDirectory: root)
        let locator = BlobLocator.fixturePublic(cid: "bafkreitestcid")
        let disallowedURL = try service.previewFileURL(for: locator, mimeType: "application/x-sh")
        #expect(disallowedURL.lastPathComponent == "bafkreitestcid")
        #expect(disallowedURL.pathExtension.isEmpty)
    }

    @Test("attaches com.apple.quarantine extended attribute to materialized preview files and fails closed on error")
    func attachesQuarantineAttributeToPreviews() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-quarantine")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("safe plain text preview".utf8)
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator.fixturePublic(cid: cid)

        let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: payload, contentType: "text/plain; charset=utf-8")
        }
        let preview = try await service.materializePreview(for: locator, mimeType: "text/plain")

        let xattrSize = preview.fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)

        var buffer = [UInt8](repeating: 0, count: max(0, xattrSize))
        let bytesRead = preview.fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return buffer.withUnsafeMutableBytes { rawBuffer in
                getxattr(
                    path,
                    BlobPayloadService.quarantineAttributeName,
                    rawBuffer.baseAddress,
                    rawBuffer.count,
                    0,
                    0
                )
            }
        }
        #expect(bytesRead == xattrSize)
        let quarantineValue = String(decoding: buffer.prefix(bytesRead), as: UTF8.self)
        let components = quarantineValue.split(separator: ";", omittingEmptySubsequences: false)
        #expect(components.count >= 3)
        let flags = UInt32(components.first ?? "", radix: 16) ?? 0
        #expect((flags & 0x0081) == 0x0081)
        let resourceValues = try preview.fileURL.resourceValues(forKeys: [.quarantinePropertiesKey])
        let quarantineProps = try #require(resourceValues.quarantineProperties)
        #expect(quarantineProps[kLSQuarantineAgentNameKey as String] as? String == "ATProtoDrive")

        // Fail closed: if quarantine application fails, delete the newly written preview file and throw.
        let failRoot = try FixtureRoot.make(prefix: "blob-payload-quarantine-fail")
        defer { try? FileManager.default.removeItem(at: failRoot) }

        let failingService = BlobPayloadService(
            previewRootDirectory: failRoot,
            applyQuarantine: { url in
                throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected failure")
            },
            transport: { _, _ in
                BlobPayloadResponse(data: payload, contentType: "text/plain")
            }
        )
        let expectedURL = try failingService.previewFileURL(for: locator, mimeType: "text/plain")
        await #expect(throws: BlobPayloadError.quarantineFailed(path: expectedURL.path, reason: "injected failure")) {
            _ = try await failingService.materializePreview(for: locator, mimeType: "text/plain")
        }
        #expect(!FileManager.default.fileExists(atPath: expectedURL.path))
    }

    @Test("reuses verified quarantined preview from disk with zero transport calls and re-downloads on corruption or oversize")
    func reusesVerifiedPreviewFromDiskAndRecoversFromCorruption() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-preview-reuse")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03, 0x04])
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator.fixturePublic(cid: cid)
        let recorder = TransportCallRecorder()

        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: payload, contentType: "image/png")
        }

        // First call downloads and materializes quarantined preview
        let first = try await service.materializePreview(for: locator, mimeType: "image/png")
        #expect(await recorder.urls.count == 1)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: first.fileURL))

        // Second call serves verified quarantined file from disk with zero transport calls
        let second = try await service.materializePreview(for: locator, mimeType: "image/png")
        #expect(second == first)
        #expect(await recorder.urls.count == 1)

        // Calling without an explicit mimeType also reuses the safe on-disk preview
        let third = try await service.materializePreview(for: locator, mimeType: nil)
        #expect(third.fileURL == first.fileURL)
        #expect(third.contentType == "image/png")
        #expect(await recorder.urls.count == 1)

        // Simulate missing quarantine on a verified on-disk preview -> quarantine is re-applied
        // on disk hit with zero transport calls (uses injected checker because macOS App Sandbox
        // automatically quarantines files written inside the test host container).
        let appliedQuarantineURLs = OSAllocatedUnfairLock(initialState: [URL]())
        let reQuarantineTransportRecorder = TransportCallRecorder()
        let reQuarantineService = BlobPayloadService(
            previewRootDirectory: root,
            applyQuarantine: { url in
                appliedQuarantineURLs.withLock { $0.append(url) }
                try BlobPayloadService.applyQuarantineAttribute(to: url)
            },
            hasQuarantine: { _ in false },
            transport: { url, _ in
                await reQuarantineTransportRecorder.record(url)
                return BlobPayloadResponse(data: payload, contentType: "image/png")
            }
        )
        let reQuarantined = try await reQuarantineService.materializePreview(for: locator, mimeType: "image/png")
        #expect(reQuarantined.fileURL == first.fileURL)
        #expect(appliedQuarantineURLs.withLock { $0 } == [first.fileURL])
        #expect(BlobPayloadService.hasQuarantineAttribute(at: reQuarantined.fileURL))
        #expect(await reQuarantineTransportRecorder.urls.isEmpty)

        // Corrupt the on-disk file -> stale file is deleted and re-downloaded from transport
        try Data("corrupted-preview-bytes".utf8).write(to: first.fileURL, options: [.atomic])
        let repaired = try await service.materializePreview(for: locator, mimeType: "image/png")
        #expect(await recorder.urls.count == 2)
        #expect(try Data(contentsOf: repaired.fileURL) == payload)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: repaired.fileURL))

        // Oversized cached file relative to maxBytes is removed and falls through to transport
        await #expect(throws: BlobPayloadError.payloadTooLarge(maxBytes: 4)) {
            _ = try await service.materializePreview(for: locator, mimeType: "image/png", maxBytes: 4)
        }
        #expect(await recorder.urls.count == 3)
        #expect(!FileManager.default.fileExists(atPath: repaired.fileURL.path))

        // Missing quarantine on disk fails closed when quarantine cannot be re-applied
        let restored = try await service.materializePreview(for: locator, mimeType: "image/png")
        #expect(await recorder.urls.count == 4)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: restored.fileURL))
        let failRecorder = TransportCallRecorder()
        let failingQuarantineService = BlobPayloadService(
            previewRootDirectory: root,
            applyQuarantine: { url in
                throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected failure")
            },
            hasQuarantine: { _ in false },
            transport: { url, _ in
                await failRecorder.record(url)
                return BlobPayloadResponse(data: payload, contentType: "image/png")
            }
        )
        await #expect(throws: BlobPayloadError.quarantineFailed(path: restored.fileURL.path, reason: "injected failure")) {
            _ = try await failingQuarantineService.materializePreview(for: locator, mimeType: "image/png")
        }
        #expect(await failRecorder.urls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: restored.fileURL.path))
    }

    @Test("downloadBlob persists com.apple.quarantine with ATProtoDrive agent metadata and fails closed on quarantine failure")
    func downloadBlobQuarantinesAndFailsClosed() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-download-quarantine")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("<html><body>untrusted public download</body></html>".utf8)
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator.fixturePublic(cid: cid)
        let destinationURL = root.appendingPathComponent("download.html", isDirectory: false)

        let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: payload, contentType: "text/html")
        }
        let result = try await service.downloadBlob(locator, to: destinationURL)
        #expect(result.destinationURL == destinationURL)
        #expect(try Data(contentsOf: destinationURL) == payload)

        let xattrSize = destinationURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)
        let resourceValues = try destinationURL.resourceValues(forKeys: [.quarantinePropertiesKey])
        let quarantineProps = try #require(resourceValues.quarantineProperties)
        #expect(quarantineProps[kLSQuarantineAgentNameKey as String] as? String == "ATProtoDrive")

        // Fail closed for a brand-new destination: no file left behind on disk.
        let newTargetURL = root.appendingPathComponent("fail-new.html", isDirectory: false)
        let failingService = BlobPayloadService(
            previewRootDirectory: root,
            applyQuarantine: { url in
                throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected download failure")
            },
            transport: { _, _ in
                BlobPayloadResponse(data: payload, contentType: "text/html")
            }
        )
        do {
            _ = try await failingService.downloadBlob(locator, to: newTargetURL)
            Issue.record("Expected quarantineFailed error for new destination")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected download failure")
        }
        #expect(!FileManager.default.fileExists(atPath: newTargetURL.path))

        // Overwrite safety: if quarantine fails while overwriting an existing file, preserve the existing file.
        let existingTargetURL = root.appendingPathComponent("existing.html", isDirectory: false)
        let originalBytes = Data("original safe content".utf8)
        try originalBytes.write(to: existingTargetURL)
        do {
            _ = try await failingService.downloadBlob(locator, to: existingTargetURL)
            Issue.record("Expected quarantineFailed error for overwrite destination")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected download failure")
        }
        #expect(try Data(contentsOf: existingTargetURL) == originalBytes)
        let remainingEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!remainingEntries.contains { $0.hasSuffix(".tmp") })
    }

    @Test("preserves existing destination file when sibling staging is denied and quarantine fails")
    func preservesExistingFileWhenSiblingStagingDeniedAndQuarantineFails() throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-denied-sibling-staging")
        defer { try? FileManager.default.removeItem(at: root) }

        let existingURL = root.appendingPathComponent("existing.html", isDirectory: false)
        let originalBytes = Data("original user file bytes".utf8)
        let newBytes = Data("<html>untrusted replacement</html>".utf8)
        try originalBytes.write(to: existingURL)

        let deniedSiblingWriter: BlobPayloadService.SiblingStageWriter = { _, _ in
            throw POSIXError(.EPERM)
        }

        // Case 1: Sibling staging is denied, item-replacement staging is available,
        // and quarantine fails -> replacement stage is cleaned up and original bytes stay intact.
        let quarantinedURLs = OSAllocatedUnfairLock(initialState: [URL]())
        let createdReplacementDirs = OSAllocatedUnfairLock(initialState: [URL]())
        do {
            try BlobPayloadService.writeVerifiedDataAtomically(
                newBytes,
                to: existingURL,
                applyQuarantine: { url in
                    quarantinedURLs.withLock { $0.append(url) }
                    throw BlobPayloadError.quarantineFailed(
                        path: url.path,
                        reason: "injected fallback quarantine failure"
                    )
                },
                writeSiblingStage: deniedSiblingWriter,
                createReplacementDirectory: { destinationURL in
                    let dir = try FileManager.default.url(
                        for: .itemReplacementDirectory,
                        in: .userDomainMask,
                        appropriateFor: destinationURL,
                        create: true
                    )
                    createdReplacementDirs.withLock { $0.append(dir) }
                    return dir
                }
            )
            Issue.record("Expected quarantineFailed error when item-replacement quarantine fails")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected fallback quarantine failure")
        }

        // Quarantine was attempted on the staged replacement file, never on the live destination.
        let attempted = quarantinedURLs.withLock { $0 }
        #expect(attempted.count == 1)
        #expect(attempted.first?.standardizedFileURL != existingURL.standardizedFileURL)
        for dir in createdReplacementDirs.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
        #expect(FileManager.default.fileExists(atPath: existingURL.path))
        #expect(try Data(contentsOf: existingURL) == originalBytes)

        // Case 2: Both sibling staging and item-replacement staging are denied while
        // destination already exists -> overwrite is declined before touching the existing file.
        let quarantineCalledWhenNoStaging = OSAllocatedUnfairLock(initialState: false)
        do {
            try BlobPayloadService.writeVerifiedDataAtomically(
                newBytes,
                to: existingURL,
                applyQuarantine: { url in
                    quarantineCalledWhenNoStaging.withLock { $0 = true }
                    throw BlobPayloadError.quarantineFailed(
                        path: url.path,
                        reason: "should not reach direct quarantine"
                    )
                },
                writeSiblingStage: deniedSiblingWriter,
                createReplacementDirectory: { _ in
                    throw CocoaError(.fileWriteNoPermission)
                }
            )
            Issue.record("Expected quarantineFailed error when safe staging is unavailable for overwrite")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(let path, _) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(path == existingURL.path)
        }
        #expect(!quarantineCalledWhenNoStaging.withLock { $0 })
        #expect(FileManager.default.fileExists(atPath: existingURL.path))
        #expect(try Data(contentsOf: existingURL) == originalBytes)

        // Case 3: Both staging paths denied, destination is brand new, and quarantine fails
        // -> fail closed and remove the newly created file.
        let newDestinationURL = root.appendingPathComponent("brand-new.html", isDirectory: false)
        do {
            try BlobPayloadService.writeVerifiedDataAtomically(
                newBytes,
                to: newDestinationURL,
                applyQuarantine: { url in
                    throw BlobPayloadError.quarantineFailed(
                        path: url.path,
                        reason: "injected new-file quarantine failure"
                    )
                },
                writeSiblingStage: deniedSiblingWriter,
                createReplacementDirectory: { _ in
                    throw CocoaError(.fileWriteNoPermission)
                }
            )
            Issue.record("Expected quarantineFailed error for brand-new destination")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected new-file quarantine failure")
        }
        #expect(!FileManager.default.fileExists(atPath: newDestinationURL.path))

        // Case 4: Denied sibling staging succeeds via item-replacement staging when quarantine succeeds.
        try BlobPayloadService.writeVerifiedDataAtomically(
            newBytes,
            to: existingURL,
            applyQuarantine: BlobPayloadService.applyQuarantineAttribute(to:),
            writeSiblingStage: deniedSiblingWriter
        )
        #expect(try Data(contentsOf: existingURL) == newBytes)
        let xattrSize = existingURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)
    }

    @Test("materializeVerifiedPreview rejects active formats and MIME mismatches for record blobs without writing to disk")
    func materializeVerifiedPreviewRejectsUnsafeRecordFormats() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-record-preview-reject")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("<svg onload=alert(1)></svg>".utf8)
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator(
            scope: .permissionedSpace(
                spaceURI: "at:space/did:plc:space1/com.example.drive/main",
                writerDID: "did:plc:bob456",
                accountDID: "did:plc:alice123"
            ),
            cid: cid
        )
        let service = BlobPayloadService(previewRootDirectory: root)

        let unsafeCases: [(declared: String?, verified: String?, requireServer: Bool, expected: String)] = [
            ("text/html", "text/html", true, "text/html"),
            ("image/svg+xml", "image/svg+xml", true, "image/svg+xml"),
            ("application/zip", "application/zip", true, "application/zip"),
            ("application/x-sh", "application/x-sh", true, "application/x-sh"),
            ("application/octet-stream", "application/octet-stream", true, "application/octet-stream"),
            (nil, nil, true, "unknown"),
            (nil, nil, false, "unknown"),
            ("image/png", nil, true, "unknown"),
            ("image/png", "text/html", true, "text/html"),
            ("image/png", "application/pdf", true, "application/pdf"),
            ("text/html", "image/png", true, "text/html")
        ]

        for testCase in unsafeCases {
            await #expect(throws: BlobPayloadError.activeFormatDownloadOnly(mimeType: testCase.expected)) {
                _ = try await service.materializeVerifiedPreview(
                    for: locator,
                    data: payload,
                    declaredMIMEType: testCase.declared,
                    verifiedContentType: testCase.verified,
                    requireVerifiedContentType: testCase.requireServer
                )
            }
        }

        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries.isEmpty)
    }

    @Test("materializeVerifiedPreview materializes allowlisted record previews in 0o700 dir with 0o600 permissions, safe extension, and quarantine")
    func materializeVerifiedPreviewAllowsSafeRecordFormats() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-record-preview-safe")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("safe record preview text".utf8)
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator(
            scope: .permissionedSpace(
                spaceURI: "at:space/did:plc:space1/com.example.drive/main",
                writerDID: "did:plc:bob456",
                accountDID: "did:plc:alice123"
            ),
            cid: cid
        )

        let service = BlobPayloadService(previewRootDirectory: root)
        let preview = try await service.materializeVerifiedPreview(
            for: locator,
            data: payload,
            declaredMIMEType: "text/plain",
            verifiedContentType: "text/plain; charset=utf-8",
            requireVerifiedContentType: true
        )

        #expect(preview.contentType == "text/plain")
        #expect(preview.fileURL.pathExtension == "txt")
        #expect(try Data(contentsOf: preview.fileURL) == payload)

        let parentDir = preview.fileURL.deletingLastPathComponent()
        let dirMode = try FileManager.default.attributesOfItem(atPath: parentDir.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: preview.fileURL.path)[.posixPermissions] as? Int
        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)

        let xattrSize = preview.fileURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)
        let resourceValues = try preview.fileURL.resourceValues(forKeys: [.quarantinePropertiesKey])
        let quarantineProps = try #require(resourceValues.quarantineProperties)
        #expect(quarantineProps[kLSQuarantineAgentNameKey as String] as? String == "ATProtoDrive")

        // Fail closed when quarantine injection fails: no file or per-preview directory remains.
        let failRoot = try FixtureRoot.make(prefix: "blob-payload-record-preview-qfail")
        defer { try? FileManager.default.removeItem(at: failRoot) }
        let failingService = BlobPayloadService(
            previewRootDirectory: failRoot,
            applyQuarantine: { url in
                throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected record preview failure")
            }
        )
        do {
            _ = try await failingService.materializeVerifiedPreview(
                for: locator,
                data: payload,
                declaredMIMEType: "text/plain",
                verifiedContentType: "text/plain",
                requireVerifiedContentType: true
            )
            Issue.record("Expected quarantineFailed error")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected record preview failure")
        }

        // Sweep stale preview directories cleans up root contents.
        BlobPayloadService.sweepStalePreviewDirectories(in: root)
        let afterSweep = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(afterSweep.isEmpty)
    }

    @Test("concurrent BlobPayloadService operations overlap on background I/O executor without actor serialization")
    func concurrentOperationsOverlapWithoutActorSerialization() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-concurrency")
        defer { try? FileManager.default.removeItem(at: root) }

        let payloadA = Data("concurrent-preview-payload".utf8)
        let payloadB = Data("concurrent-download-payload".utf8)
        let cidA = CID.fromBlob(payloadA).string
        let locatorA = BlobLocator.fixturePublic(cid: cidA)
        let destinationB = root.appendingPathComponent("download-b.bin", isDirectory: false)

        // Barrier-synchronized test: materializePreview and writeQuarantinedDownload on the same
        // service instance must enter applyQuarantine concurrently rather than serializing.
        let barrier = TwoPartyBarrier()
        let overlapObserved = OSAllocatedUnfairLock(initialState: [Bool]())
        let service = BlobPayloadService(
            previewRootDirectory: root,
            applyQuarantine: { url in
                let overlapped = barrier.arriveAndWait(timeout: 5.0)
                overlapObserved.withLock { $0.append(overlapped) }
                try BlobPayloadService.applyQuarantineAttribute(to: url)
            },
            transport: { _, _ in
                BlobPayloadResponse(data: payloadA, contentType: "text/plain")
            }
        )

        async let previewTask = service.materializePreview(for: locatorA, mimeType: "text/plain")
        async let downloadTask: Void = service.writeQuarantinedDownload(payloadB, to: destinationB)

        let preview = try await previewTask
        try await downloadTask

        #expect(overlapObserved.withLock { $0 } == [true, true])
        #expect(try Data(contentsOf: preview.fileURL) == payloadA)
        #expect(try Data(contentsOf: destinationB) == payloadB)

        // Also verify fetchVerifiedBlob completes while writeQuarantinedDownload is blocked in disk I/O.
        let (downloadEnteredStream, downloadEnteredContinuation) = AsyncStream<Void>.makeStream()
        let releaseDownload = DispatchSemaphore(value: 0)
        let fetchPayload = Data("concurrent-fetch-payload".utf8)
        let fetchCID = CID.fromBlob(fetchPayload).string
        let fetchLocator = BlobLocator.fixturePublic(cid: fetchCID)
        let blockedDownloadURL = root.appendingPathComponent("blocked-download.bin", isDirectory: false)

        let blockedService = BlobPayloadService(
            previewRootDirectory: root,
            applyQuarantine: { url in
                downloadEnteredContinuation.yield()
                downloadEnteredContinuation.finish()
                _ = releaseDownload.wait(timeout: .now() + 5.0)
                try BlobPayloadService.applyQuarantineAttribute(to: url)
            },
            transport: { _, _ in
                BlobPayloadResponse(data: fetchPayload, contentType: "application/octet-stream")
            }
        )

        let downloadHolder = Task {
            try await blockedService.writeQuarantinedDownload(payloadB, to: blockedDownloadURL)
        }
        defer { releaseDownload.signal() }

        var enteredIterator = downloadEnteredStream.makeAsyncIterator()
        _ = await enteredIterator.next()

        let fetched = try await blockedService.fetchVerifiedBlob(fetchLocator)
        #expect(fetched.data == fetchPayload)

        releaseDownload.signal()
        try await downloadHolder.value
        #expect(try Data(contentsOf: blockedDownloadURL) == payloadB)
    }

    @Test("streaming file verification handles multi-megabyte cached files, maxBytes, symlinks, and corruption recovery")
    func streamingVerificationHandlesMultiMegabyteFilesSymlinksOversizeAndCorruption() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-streaming-verify")
        defer { try? FileManager.default.removeItem(at: root) }

        // 2 MiB + 137 bytes -> spans 32 full 64 KiB chunks plus a partial trailing chunk.
        let payload: Data = {
            let block = Data((0 ..< 4_096).map { UInt8(($0 &* 31) & 0xFF) })
            var data = Data()
            data.reserveCapacity(2 * 1024 * 1024 + 137)
            for _ in 0 ..< 512 {
                data.append(block)
            }
            data.append(contentsOf: (0 ..< 137).map { UInt8($0) })
            return data
        }()
        let cid = CID.fromBlob(payload).string
        let expectedHex = Self.sha256Hex(payload)
        let locator = BlobLocator.fixturePublic(cid: cid)
        let recorder = TransportCallRecorder()

        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: payload, contentType: "application/pdf")
        }

        // Initial fetch materializes the multi-megabyte cached preview.
        let first = try await service.materializePreview(for: locator, mimeType: "application/pdf")
        #expect(await recorder.urls.count == 1)
        #expect(first.verification.byteCount == Int64(payload.count))
        #expect(first.verification.sha256Hex == expectedHex)

        // Cache hit verifies in streaming chunks with zero transport calls.
        let cached = try await service.materializePreview(for: locator, mimeType: "application/pdf")
        #expect(cached == first)
        #expect(await recorder.urls.count == 1)

        // Direct verifyFile checks exact byteCount, maxBytes bound, and O_NOFOLLOW symlink rejection.
        let directVerification = try BlobPayloadService.verifyFile(
            at: first.fileURL,
            expectedCID: cid,
            maxBytes: payload.count
        )
        #expect(directVerification.byteCount == Int64(payload.count))
        #expect(directVerification.sha256Hex == expectedHex)

        #expect(throws: BlobPayloadError.payloadTooLarge(maxBytes: payload.count - 1)) {
            _ = try BlobPayloadService.verifyFile(
                at: first.fileURL,
                expectedCID: cid,
                maxBytes: payload.count - 1
            )
        }

        let standaloneSymlink = root.appendingPathComponent("link.pdf", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: standaloneSymlink, withDestinationURL: first.fileURL)
        do {
            _ = try BlobPayloadService.verifyFile(
                at: standaloneSymlink,
                expectedCID: cid,
                maxBytes: payload.count
            )
            Issue.record("Expected POSIXError.ELOOP when opening a symlink with O_NOFOLLOW")
        } catch let error as POSIXError {
            #expect(error.code == .ELOOP)
        }

        // Replace cached preview with a symlink to a valid external copy -> rejected, symlink removed,
        // external target preserved, and regular quarantined preview re-downloaded.
        let externalTarget = root.appendingPathComponent("external-target.pdf", isDirectory: false)
        try payload.write(to: externalTarget)
        try FileManager.default.removeItem(at: first.fileURL)
        try FileManager.default.createSymbolicLink(at: first.fileURL, withDestinationURL: externalTarget)

        let afterSymlink = try await service.materializePreview(for: locator, mimeType: "application/pdf")
        #expect(await recorder.urls.count == 2)
        #expect(afterSymlink.fileURL == first.fileURL)
        #expect(FileManager.default.fileExists(atPath: externalTarget.path))
        let postSymlinkValues = try afterSymlink.fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        #expect(postSymlinkValues.isSymbolicLink != true)
        #expect(postSymlinkValues.isRegularFile == true)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: afterSymlink.fileURL))

        // Corrupt a byte in the final chunk -> detected by streaming verification, deleted, and re-downloaded.
        var corrupted = payload
        corrupted[corrupted.count - 1] ^= 0xFF
        try corrupted.write(to: afterSymlink.fileURL, options: [.atomic])
        try BlobPayloadService.applyQuarantineAttribute(to: afterSymlink.fileURL)

        let repaired = try await service.materializePreview(for: locator, mimeType: "application/pdf")
        #expect(await recorder.urls.count == 3)
        #expect(try Data(contentsOf: repaired.fileURL) == payload)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: repaired.fileURL))
    }

    @Test("materializePreview with nil mimeType probes allowlisted extensions deterministically without directory enumeration")
    func directProbeCacheLookupResolvesSortedExtensionsWithoutDirectoryEnumeration() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-direct-probe")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("deterministic-direct-probe-preview".utf8)
        let cid = CID.fromBlob(payload).string
        let locator = BlobLocator.fixturePublic(cid: cid)
        let recorder = TransportCallRecorder()

        let service = BlobPayloadService(previewRootDirectory: root) { url, _ in
            await recorder.record(url)
            return BlobPayloadResponse(data: payload, contentType: "image/png")
        }

        let pngURL = try service.previewFileURL(for: locator, mimeType: "image/png")
        let jpgURL = try service.previewFileURL(for: locator, mimeType: "image/jpeg")
        let webpURL = try service.previewFileURL(for: locator, mimeType: "image/webp")
        let didDirectory = pngURL.deletingLastPathComponent()
        try PrivateFileStorage.createPrivateDirectory(at: didDirectory, withIntermediateDirectories: true)

        for url in [webpURL, pngURL, jpgURL] {
            try payload.write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try BlobPayloadService.applyQuarantineAttribute(to: url)
        }

        // Deterministic sorted extension order: "jpg" sorts before "png" and "webp".
        let firstHit = try await service.materializePreview(for: locator, mimeType: nil)
        #expect(firstHit.fileURL == jpgURL)
        #expect(firstHit.contentType == "image/jpeg")
        #expect(await recorder.urls.isEmpty)

        // Restrict DID directory to 0o100 (execute/search only): directory enumeration fails with EACCES,
        // while direct path probing still resolves the cached preview without enumerating entries.
        try FileManager.default.setAttributes([.posixPermissions: 0o100], ofItemAtPath: didDirectory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: didDirectory.path)
        }
        #expect(throws: Error.self) {
            _ = try FileManager.default.contentsOfDirectory(at: didDirectory, includingPropertiesForKeys: nil)
        }

        let noEnumHit = try await service.materializePreview(for: locator, mimeType: nil)
        #expect(noEnumHit.fileURL == jpgURL)
        #expect(noEnumHit.contentType == "image/jpeg")
        #expect(await recorder.urls.isEmpty)

        // Restore directory permissions and verify bare <cid> fallback when allowActiveFormats is true.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: didDirectory.path)
        for url in [webpURL, pngURL, jpgURL] {
            try FileManager.default.removeItem(at: url)
        }
        let bareURL = try service.previewFileURL(for: locator, mimeType: nil)
        try payload.write(to: bareURL, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bareURL.path)
        try BlobPayloadService.applyQuarantineAttribute(to: bareURL)

        let bareHit = try await service.materializePreview(
            for: locator,
            mimeType: nil,
            allowActiveFormats: true
        )
        #expect(bareHit.fileURL == bareURL)
        #expect(bareHit.contentType == nil)
        #expect(await recorder.urls.isEmpty)
    }

    @Test("concurrent materializePreview calls for the same CID write atomically without corruption or leftover temp files")
    func concurrentMaterializePreviewForSameCIDProducesValidQuarantinedFile() async throws {
        let root = try FixtureRoot.make(prefix: "blob-payload-concurrent-same-cid")
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data((0 ..< (256 * 1024)).map { UInt8(($0 &* 17) & 0xFF) })
        let cid = CID.fromBlob(payload).string
        let expectedHex = Self.sha256Hex(payload)
        let locator = BlobLocator.fixturePublic(cid: cid)

        let service = BlobPayloadService(previewRootDirectory: root) { _, _ in
            BlobPayloadResponse(data: payload, contentType: "image/png")
        }

        let results = try await withThrowingTaskGroup(of: BlobPreviewResult.self) { group in
            for _ in 0 ..< 8 {
                group.addTask {
                    try await service.materializePreview(for: locator, mimeType: "image/png")
                }
            }
            var collected: [BlobPreviewResult] = []
            for try await result in group {
                collected.append(result)
            }
            return collected
        }

        #expect(results.count == 8)
        let targetURL = try service.previewFileURL(for: locator, mimeType: "image/png")
        for result in results {
            #expect(result.fileURL == targetURL)
            #expect(result.contentType == "image/png")
            #expect(result.verification.sha256Hex == expectedHex)
            #expect(result.verification.byteCount == Int64(payload.count))
        }

        #expect(try Data(contentsOf: targetURL) == payload)
        let mode = try FileManager.default.attributesOfItem(atPath: targetURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(BlobPayloadService.hasQuarantineAttribute(at: targetURL))

        let entries = try FileManager.default.contentsOfDirectory(
            atPath: targetURL.deletingLastPathComponent().path
        )
        #expect(entries == [targetURL.lastPathComponent])
    }
}
