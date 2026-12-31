import Foundation
import os
import Testing
import Petrel
@testable import ATProtoDrive

private let fixtureDID = "did:plc:4hqjfn7m6n5hno3doamuhgef"

private actor DIDTestSignalGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !isOpen else { return }
        isOpen = true
        let continuations = waiters
        waiters.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private enum StubPooledRouteAction: Sendable {
    case response(statusCode: Int, headers: [String: String], chunks: [Data])
    case redirect(statusCode: Int, location: String)
    case hang
}

private final class StubPooledTransportURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock(
        initialState: [String: StubPooledRouteAction]()
    )

    static func register(url: String, action: StubPooledRouteAction) {
        state.withLock { $0[url] = action }
    }

    static func clear(urls: [String]) {
        state.withLock { map in
            for url in urls {
                map.removeValue(forKey: url)
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let action = Self.state.withLock({ $0[url.absoluteString] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        switch action {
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
            var redirected = request
            redirected.url = nextURL
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
        case .hang:
            break
        }
    }

    override func stopLoading() {}
}

@Suite("DID document PDS resolver")
struct DIDDocumentPDSResolverTests {
    @Test(arguments: [
        ("did:plc:4hqjfn7m6n5hno3doamuhgef", "https://plc.directory/did:plc:4hqjfn7m6n5hno3doamuhgef"),
        ("did:web:identity.example", "https://identity.example/.well-known/did.json"),
        ("did:web:sub.domain.example.com", "https://sub.domain.example.com/.well-known/did.json")
    ])
    func constructsATProtoResolutionURLs(did: String, expectedURL: String) throws {
        #expect(try DIDDocumentPDSResolver.documentURL(for: did).absoluteString == expectedURL)
    }

    @Test(arguments: [
        "did:web:identity.example:users:alice",
        "did:web:identity.example%3A8443",
        "did:web:localhost%3A2582",
        "did:web:localhost",
        "did:key:z6MkpTHR8VNsBxYAAWHut2Geadd9jSwuBV8xRoAnwWsdvktH",
        "did:ion:12345",
        "did:plc:short",
        "did:plc:4hqjfn7m6n5hno3doamuhgef!@#",
        "did:web:bad/path",
        "did:web:user@host.com",
        ""
    ])
    func rejectsPathsNonLocalPortsAndProductionLocalhost(did: String) {
        #expect(throws: BrowserFailure.self) {
            _ = try DIDDocumentPDSResolver.documentURL(for: did)
        }
    }

    @Test(arguments: [
        "did:web:node.local",
        "did:web:auth.internal",
        "did:web:mesh.alt",
        "did:web:router.in-addr.arpa",
        "did:web:hidden.onion",
        "did:web:identity.test",
        "did:web:singlename",
        "did:web:bad..domain",
        "did:web:example.",
        "did:web:.example.com",
        "did:web:-example.com",
        "did:web:example-.com"
    ])
    func rejectsDisallowedTLDsAndMalformedDomains(did: String) {
        #expect(throws: BrowserFailure.self) {
            _ = try DIDDocumentPDSResolver.documentURL(for: did, allowLocalhostDevelopment: false)
        }
    }

    @Test("dot-test TLD is allowed in localhost-development mode")
    func dotTestTLDInDevelopmentMode() throws {
        let url = try DIDDocumentPDSResolver.documentURL(
            for: "did:web:identity.test",
            allowLocalhostDevelopment: true
        )
        #expect(url.absoluteString == "https://identity.test/.well-known/did.json")
    }

    @Test("localhost encoded ports require explicit development policy")
    func localhostDevelopmentResolution() throws {
        let url = try DIDDocumentPDSResolver.documentURL(
            for: "did:web:localhost%3A2582",
            allowLocalhostDevelopment: true
        )
        #expect(url.absoluteString == "http://localhost:2582/.well-known/did.json")

        let bareLocalhost = try DIDDocumentPDSResolver.documentURL(
            for: "did:web:localhost",
            allowLocalhostDevelopment: true
        )
        #expect(bareLocalhost.absoluteString == "http://localhost/.well-known/did.json")
    }

    @Test("a document needs no handle to resolve its secure PDS")
    func noHandleRequired() async throws {
        let resolver = DIDDocumentPDSResolver(fetchDocument: { url in
            #expect(url.absoluteString.contains("plc.directory"))
            return (200, Data(##"{"id":"did:plc:4hqjfn7m6n5hno3doamuhgef","service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://alice.example"}]}"##.utf8))
        })
        let result = try await resolver.resolvePDS(for: fixtureDID)
        #expect(result.did == fixtureDID)
        #expect(result.pdsURL == URL(string: "https://alice.example")!)
        #expect(result.declaredHandle == nil)
    }

    @Test("document with alsoKnownAs handle extracts valid handle")
    func handleExtraction() async throws {
        let resolver = DIDDocumentPDSResolver(fetchDocument: { _ in
            return (200, Data(##"{"id":"did:plc:4hqjfn7m6n5hno3doamuhgef","alsoKnownAs":["invalid-entry","at://alice.test","at://second.test"],"service":[{"id":"#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://alice.example"}]}"##.utf8))
        })
        let result = try await resolver.resolvePDS(for: fixtureDID)
        #expect(result.declaredHandle == "alice.test")
    }

    @Test("identity mismatch and wrong service are rejected")
    func rejectsUntrustedDocuments() async throws {
        func encoded(_ document: DIDDocument) throws -> Data {
            try JSONEncoder().encode(document)
        }

        let wrongID = try encoded(.init(
            id: "did:plc:z72i7hdynmk6r22z27h6tvur",
            service: [.init(
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: "https://alice.example"
            )]
        ))
        let wrongIDResolver = DIDDocumentPDSResolver(fetchDocument: { _ in (200, wrongID) })
        await #expect(throws: BrowserFailure.identityMismatch(
            expected: fixtureDID,
            actual: "did:plc:z72i7hdynmk6r22z27h6tvur"
        )) {
            _ = try await wrongIDResolver.resolvePDS(for: fixtureDID)
        }

        let spaceHostOnly = try encoded(.init(
            id: fixtureDID,
            service: [.init(
                id: "#atproto_space_host",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: "https://space.example"
            )]
        ))
        let spaceHostResolver = DIDDocumentPDSResolver(fetchDocument: { _ in (200, spaceHostOnly) })
        await #expect(throws: BrowserFailure.invalidDIDDocument("Missing #atproto_pds service")) {
            _ = try await spaceHostResolver.resolvePDS(for: fixtureDID)
        }
    }

    @Test("fully qualified service id is accepted")
    func fullyQualifiedServiceID() async throws {
        let resolver = DIDDocumentPDSResolver(fetchDocument: { _ in
            return (200, Data(##"{"id":"did:plc:4hqjfn7m6n5hno3doamuhgef","service":[{"id":"did:plc:4hqjfn7m6n5hno3doamuhgef#atproto_pds","type":"AtprotoPersonalDataServer","serviceEndpoint":"https://alice.example"}]}"##.utf8))
        })
        let result = try await resolver.resolvePDS(for: fixtureDID)
        #expect(result.pdsURL == URL(string: "https://alice.example")!)
    }

    @Test(arguments: [
        "http://alice.example",
        "https://alice.example/xrpc",
        "https://alice.example?token=secret",
        "https://alice.example#fragment",
        "https://user:password@alice.example",
        "http://localhost:2583",
        "https://alice.example%2Fevil",
        "https://alice.example%3A8443",
        "https://alice.example%23fragment",
        "https://%61lice.example"
    ])
    func rejectsNonOriginOrProductionHTTPPDSEndpoints(endpoint: String) throws {
        let document = DIDDocument(
            id: fixtureDID,
            service: [.init(
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: endpoint
            )]
        )
        #expect(throws: BrowserFailure.invalidDIDDocument(
            "PDS endpoint must be an allowed origin"
        )) {
            _ = try DIDDocumentPDSResolver.validatedIdentity(
                from: document,
                expectedDID: fixtureDID
            )
        }
    }

    @Test("localhost HTTP PDS origin requires explicit development policy")
    func localhostDevelopmentPDS() throws {
        let document = DIDDocument(
            id: fixtureDID,
            service: [.init(
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: "http://localhost:2583"
            )]
        )
        let identity = try DIDDocumentPDSResolver.validatedIdentity(
            from: document,
            expectedDID: fixtureDID,
            allowLocalhostDevelopment: true
        )
        #expect(identity.pdsURL.absoluteString == "http://localhost:2583")
    }

    @Test("canonicalizes origin dropping default ports and trailing slash")
    func canonicalizesOrigin() throws {
        let document = DIDDocument(
            id: fixtureDID,
            service: [.init(
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: "https://ALICE.EXAMPLE:443/"
            )]
        )
        let identity = try DIDDocumentPDSResolver.validatedIdentity(
            from: document,
            expectedDID: fixtureDID
        )
        #expect(identity.pdsURL.absoluteString == "https://alice.example")

        // Direct canonicalPDSOrigin tests
        let withSlash = try DIDDocumentPDSResolver.canonicalPDSOrigin(from: "https://alice.example/")
        let withoutSlash = try DIDDocumentPDSResolver.canonicalPDSOrigin(from: "https://alice.example")
        #expect(withSlash == withoutSlash)
        #expect(withSlash.absoluteString == "https://alice.example")

        let nonDefaultPort = try DIDDocumentPDSResolver.canonicalPDSOrigin(from: "https://alice.example:8443/")
        #expect(nonDefaultPort.absoluteString == "https://alice.example:8443")

        let devLocalhost = try DIDDocumentPDSResolver.canonicalPDSOrigin(
            from: "http://localhost:2583/",
            allowLocalhostDevelopment: true
        )
        #expect(devLocalhost.absoluteString == "http://localhost:2583")
    }

    @Test("validateFetchURL enforces HTTPS, host policy, and localhost development policy")
    func fetchURLValidation() {
        #expect(DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://plc.directory/did:plc:123")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "http://plc.directory/did:plc:123")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://localhost/.well-known/did.json")!, allowLocalhostDevelopment: false))
        #expect(DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://localhost/.well-known/did.json")!, allowLocalhostDevelopment: true))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "http://localhost:2582/.well-known/did.json")!, allowLocalhostDevelopment: false))
        #expect(DIDDocumentPDSResolver.validateFetchURL(URL(string: "http://localhost:2582/.well-known/did.json")!, allowLocalhostDevelopment: true))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://user:pass@plc.directory/did")!))

        // Redirect hop URLs must respect the shared host policy and reject blocked TLDs/bare IPs
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://node.local/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://auth.internal/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://mesh.alt/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://router.in-addr.arpa/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://hidden.onion/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://identity.test/did.json")!, allowLocalhostDevelopment: false))
        #expect(DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://identity.test/did.json")!, allowLocalhostDevelopment: true))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://192.168.1.1/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://127.0.0.1/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://singlename/did.json")!))
        #expect(!DIDDocumentPDSResolver.validateFetchURL(URL(string: "https://bad..domain.com/did.json")!))
    }

    @Test("validateHost checks label structure, disallowed TLDs, and bare IPs")
    func validateHostPolicy() {
        #expect(DIDDocumentPDSResolver.validateHost("plc.directory"))
        #expect(DIDDocumentPDSResolver.validateHost("identity.example"))
        #expect(DIDDocumentPDSResolver.validateHost("sub.domain.example.com"))
        #expect(!DIDDocumentPDSResolver.validateHost("localhost", allowLocalhostDevelopment: false))
        #expect(DIDDocumentPDSResolver.validateHost("localhost", allowLocalhostDevelopment: true))
        #expect(!DIDDocumentPDSResolver.validateHost("auth.internal"))
        #expect(!DIDDocumentPDSResolver.validateHost("node.local"))
        #expect(!DIDDocumentPDSResolver.validateHost("hidden.onion"))
        #expect(!DIDDocumentPDSResolver.validateHost("mesh.alt"))
        #expect(!DIDDocumentPDSResolver.validateHost("router.in-addr.arpa"))
        #expect(!DIDDocumentPDSResolver.validateHost("identity.test", allowLocalhostDevelopment: false))
        #expect(DIDDocumentPDSResolver.validateHost("identity.test", allowLocalhostDevelopment: true))
        #expect(!DIDDocumentPDSResolver.validateHost("192.168.1.1"))
        #expect(!DIDDocumentPDSResolver.validateHost("127.0.0.1"))
        #expect(!DIDDocumentPDSResolver.validateHost("singlename"))
        #expect(!DIDDocumentPDSResolver.validateHost("bad..domain.com"))
    }

    @Test("dev-mode resolver derives default fetch from allowLocalhostDevelopment")
    func devModeDefaultFetchDerivation() async {
        let resolver = DIDDocumentPDSResolver(allowLocalhostDevelopment: true)
        let localhostDID = "did:web:localhost%3A2582"

        do {
            _ = try await resolver.resolvePDS(for: localhostDID)
        } catch let failure as BrowserFailure {
            if case .transport(let message) = failure {
                #expect(message != "URL rejected by policy")
            }
        } catch {}
    }

    @Test("DIDFetchRedirectDelegate refuses invalid redirect targets")
    func redirectDelegateValidation() async {
        let prodDelegate = DIDFetchRedirectDelegate(allowLocalhostDevelopment: false)
        let session = URLSession.shared
        let dummyTask = session.dataTask(with: URL(string: "https://plc.directory")!)
        let dummyResponse = HTTPURLResponse(
            url: URL(string: "https://plc.directory")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!

        // Reject HTTP redirect target in production
        let insecureRequest = URLRequest(url: URL(string: "http://evil.com/did.json")!)
        await withCheckedContinuation { continuation in
            prodDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: dummyResponse,
                newRequest: insecureRequest
            ) { request in
                #expect(request == nil)
                #expect(prodDelegate.redirectFailure != nil)
                continuation.resume()
            }
        }

        // Reject redirect target to disallowed TLD (.internal)
        let internalRequest = URLRequest(url: URL(string: "https://auth.internal/did.json")!)
        await withCheckedContinuation { continuation in
            prodDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: dummyResponse,
                newRequest: internalRequest
            ) { request in
                #expect(request == nil)
                #expect(prodDelegate.redirectFailure != nil)
                continuation.resume()
            }
        }

        // Reject redirect target to bare IP address
        let ipRequest = URLRequest(url: URL(string: "https://192.168.1.1/did.json")!)
        await withCheckedContinuation { continuation in
            prodDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: dummyResponse,
                newRequest: ipRequest
            ) { request in
                #expect(request == nil)
                #expect(prodDelegate.redirectFailure != nil)
                continuation.resume()
            }
        }

        // Allow HTTPS redirect target (using mock public DNS resolver so offline test does not hit live DNS)
        let secureRequest = URLRequest(url: URL(string: "https://redirected.example/.well-known/did.json")!)
        let devDelegate = DIDFetchRedirectDelegate(
            allowLocalhostDevelopment: true,
            dnsResolver: { _ in ["93.184.216.34"] }
        )
        await withCheckedContinuation { continuation in
            devDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: dummyResponse,
                newRequest: secureRequest
            ) { request in
                #expect(request != nil)
                #expect(devDelegate.redirectFailure == nil)
                continuation.resume()
            }
        }
    }

    @Test(arguments: [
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
        "https://singlename",
        "https://bad..domain.com",
        "https://-example.com",
        "https://example-.com"
    ])
    func canonicalPDSOriginRejectsIPLiteralsAndDisallowedHosts(endpoint: String) {
        #expect(throws: BrowserFailure.invalidDIDDocument(
            "PDS endpoint must be an allowed origin"
        )) {
            _ = try DIDDocumentPDSResolver.canonicalPDSOrigin(
                from: endpoint,
                allowLocalhostDevelopment: false
            )
        }

        let document = DIDDocument(
            id: fixtureDID,
            service: [.init(
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: endpoint
            )]
        )
        #expect(throws: BrowserFailure.invalidDIDDocument(
            "PDS endpoint must be an allowed origin"
        )) {
            _ = try DIDDocumentPDSResolver.validatedIdentity(
                from: document,
                expectedDID: fixtureDID,
                allowLocalhostDevelopment: false
            )
        }
    }

    @Test("canonicalPDSOrigin allows dot-test in development mode only")
    func canonicalPDSOriginDotTestDevelopmentMode() throws {
        let devURL = try DIDDocumentPDSResolver.canonicalPDSOrigin(
            from: "https://identity.test/",
            allowLocalhostDevelopment: true
        )
        #expect(devURL.absoluteString == "https://identity.test")
    }

    @Test("redirect delegate rejects HTTPS-to-HTTP downgrades, hop limits, restricted DNS, and strips sensitive headers")
    func redirectDelegateHardening() async {
        let session = URLSession.shared
        let dummyTask = session.dataTask(with: URL(string: "https://plc.directory")!)
        let httpsResponse = HTTPURLResponse(
            url: URL(string: "https://plc.directory")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: nil
        )!

        // Reject HTTPS -> HTTP downgrade even when allowLocalhostDevelopment is true
        let downgradeDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: true,
            dnsResolver: { _ in ["93.184.216.34"] }
        )
        let downgradeRequest = URLRequest(url: URL(string: "http://localhost:2582/.well-known/did.json")!)
        await withCheckedContinuation { continuation in
            downgradeDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: httpsResponse,
                newRequest: downgradeRequest
            ) { request in
                #expect(request == nil)
                #expect(downgradeDelegate.redirectFailure is AnonymousHTTPTransportError)
                continuation.resume()
            }
        }

        // Strip Authorization, DPoP, and Cookie headers on allowed redirects
        let headerDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: false,
            dnsResolver: { _ in ["93.184.216.34"] }
        )
        var noisyRequest = URLRequest(url: URL(string: "https://redirected.example/.well-known/did.json")!)
        noisyRequest.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        noisyRequest.setValue("proof-token", forHTTPHeaderField: "DPoP")
        noisyRequest.setValue("session=abc", forHTTPHeaderField: "Cookie")
        noisyRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        noisyRequest.httpShouldHandleCookies = true

        await withCheckedContinuation { continuation in
            headerDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: httpsResponse,
                newRequest: noisyRequest
            ) { request in
                #expect(request != nil)
                #expect(request?.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(request?.value(forHTTPHeaderField: "DPoP") == nil)
                #expect(request?.value(forHTTPHeaderField: "Cookie") == nil)
                #expect(request?.value(forHTTPHeaderField: "Accept") == "application/json")
                #expect(request?.httpShouldHandleCookies == false)
                continuation.resume()
            }
        }

        // Enforce maximum redirect hop cap
        let hopDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: false,
            maxRedirectHops: 2,
            dnsResolver: { _ in ["93.184.216.34"] }
        )
        let validTarget = URLRequest(url: URL(string: "https://redirected.example/.well-known/did.json")!)
        for hop in 1 ... 3 {
            await withCheckedContinuation { continuation in
                hopDelegate.urlSession(
                    session,
                    task: dummyTask,
                    willPerformHTTPRedirection: httpsResponse,
                    newRequest: validTarget
                ) { request in
                    if hop <= 2 {
                        #expect(request != nil)
                    } else {
                        #expect(request == nil)
                        #expect(
                            (hopDelegate.redirectFailure as? AnonymousHTTPTransportError)
                                == .redirectLimitExceeded(maxHops: 2)
                        )
                    }
                    continuation.resume()
                }
            }
        }

        // Reject redirect whose target hostname resolves to a private/loopback IP
        let rebindDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: false,
            dnsResolver: { _ in ["169.254.169.254"] }
        )
        await withCheckedContinuation { continuation in
            rebindDelegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: httpsResponse,
                newRequest: validTarget
            ) { request in
                #expect(request == nil)
                #expect(
                    (rebindDelegate.redirectFailure as? AnonymousHTTPTransportError)
                        == .restrictedIPAddress(host: "redirected.example", address: "169.254.169.254")
                )
                continuation.resume()
            }
        }
    }

    @Test(arguments: [
        "127.0.0.1",
        "127.255.255.254",
        "10.0.0.1",
        "172.16.0.1",
        "172.31.255.254",
        "192.168.1.1",
        "169.254.169.254",
        "100.64.0.1",
        "100.127.255.254",
        "0.0.0.0",
        "224.0.0.1",
        "255.255.255.255",
        "::1",
        "::",
        "fc00::1",
        "fd12:3456:789a::1",
        "fe80::1",
        "fe80::1%en0",
        "ff02::1",
        "::ffff:127.0.0.1",
        "::ffff:169.254.169.254",
        "::ffff:10.0.0.1",
        "::ffff:192.168.1.10",
        "not-an-ip"
    ])
    func restrictedIPAddressesAreDetected(address: String) {
        #expect(AnonymousHTTPTransport.isRestrictedIPAddress(address))
    }

    @Test(arguments: [
        "93.184.216.34",
        "1.1.1.1",
        "8.8.8.8",
        "172.32.0.1",
        "100.128.0.1",
        "2606:2800:220:1:248:1893:25c8:1946",
        "::ffff:93.184.216.34"
    ])
    func publicIPAddressesAreAllowed(address: String) {
        #expect(!AnonymousHTTPTransport.isRestrictedIPAddress(address))
    }

    @Test("pre-flight DNS guard rejects restricted IPs and empty results, and allows localhost only in dev mode")
    func preflightDNSGuardPolicy() async throws {
        let targetURL = URL(string: "https://pds.example.com/.well-known/did.json")!

        // Public IP passes
        try await AnonymousHTTPTransport.validateResolvedHostIPs(
            for: targetURL,
            allowLocalhostDevelopment: false,
            dnsResolver: { _ in ["93.184.216.34", "2606:2800:220:1:248:1893:25c8:1946"] }
        )

        // Mixed public + private IP fails closed
        await #expect(throws: AnonymousHTTPTransportError.restrictedIPAddress(
            host: "pds.example.com",
            address: "10.0.0.5"
        )) {
            try await AnonymousHTTPTransport.validateResolvedHostIPs(
                for: targetURL,
                allowLocalhostDevelopment: false,
                dnsResolver: { _ in ["93.184.216.34", "10.0.0.5"] }
            )
        }

        // Empty resolution fails closed
        await #expect(throws: AnonymousHTTPTransportError.dnsResolutionFailed(
            host: "pds.example.com",
            reason: "No IP addresses resolved"
        )) {
            try await AnonymousHTTPTransport.validateResolvedHostIPs(
                for: targetURL,
                allowLocalhostDevelopment: false,
                dnsResolver: { _ in [] }
            )
        }

        // Localhost allowed strictly when allowLocalhostDevelopment is true
        let localhostURL = URL(string: "http://localhost:2582/.well-known/did.json")!
        try await AnonymousHTTPTransport.validateResolvedHostIPs(
            for: localhostURL,
            allowLocalhostDevelopment: true,
            dnsResolver: { _ in ["127.0.0.1"] }
        )

        // makeLiveFetch rejects hostname resolving to loopback before network I/O
        let liveFetch = DIDDocumentPDSResolver.makeLiveFetch(
            allowLocalhostDevelopment: false,
            dnsResolver: { _ in ["127.0.0.1"] }
        )
        await #expect(throws: BrowserFailure.self) {
            _ = try await liveFetch(targetURL)
        }
    }

    @Test(arguments: [199, 300, 401, 404, 429, 503])
    func fetchDocumentStatusErrors(statusCode: Int) async {
        let resolver = DIDDocumentPDSResolver(fetchDocument: { _ in
            (statusCode, Data())
        })
        await #expect(throws: BrowserFailure.http(
            endpoint: "https://plc.directory/\(fixtureDID)",
            statusCode: statusCode
        )) {
            _ = try await resolver.resolvePDS(for: fixtureDID)
        }
    }

    @Test("fetch document decode failure on empty or malformed data")
    func fetchDocumentDecodeFailure() async {
        let emptyResolver = DIDDocumentPDSResolver(fetchDocument: { _ in
            (200, Data())
        })
        await #expect(throws: BrowserFailure.decodeFailure(
            endpoint: "https://plc.directory/\(fixtureDID)",
            statusCode: 200
        )) {
            _ = try await emptyResolver.resolvePDS(for: fixtureDID)
        }

        let malformedResolver = DIDDocumentPDSResolver(fetchDocument: { _ in
            (200, Data("not json".utf8))
        })
        await #expect(throws: BrowserFailure.decodeFailure(
            endpoint: "https://plc.directory/\(fixtureDID)",
            statusCode: 200
        )) {
            _ = try await malformedResolver.resolvePDS(for: fixtureDID)
        }
    }

    // MARK: - DID Caching & Coalescing Tests

    private static func makeDIDDocumentJSON(
        did: String,
        pdsEndpoint: String = "https://pds.example.com"
    ) -> Data {
        let json = """
        {
          "id": "\(did)",
          "alsoKnownAs": ["at://alice.example"],
          "service": [
            {
              "id": "#atproto_pds",
              "type": "AtprotoPersonalDataServer",
              "serviceEndpoint": "\(pdsEndpoint)"
            }
          ]
        }
        """
        return Data(json.utf8)
    }

    @Test("caches validated DID documents within TTL, evicts on expiration and LRU overflow, and does not cache failures")
    func didDocumentCacheTTLLRUAndFailureHandling() async throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)
        let shouldFail = OSAllocatedUnfairLock(initialState: false)

        let didA = "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"
        let didB = "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb"
        let didC = "did:plc:cccccccccccccccccccccccc"

        let resolver = DIDDocumentPDSResolver(
            fetchDocument: { url in
                fetchCount.withLock { $0 += 1 }
                if shouldFail.withLock({ $0 }) {
                    return (503, Data())
                }
                let did = url.lastPathComponent
                return (200, Self.makeDIDDocumentJSON(did: did))
            },
            cacheTTL: 300,
            maxCacheEntries: 2,
            now: { clock.withLock { $0 } }
        )

        // First lookup fetches over the network; second within TTL hits cache
        let first = try await resolver.resolvePDS(for: didA)
        let second = try await resolver.resolvePDS(for: didA)
        #expect(first == second)
        #expect(fetchCount.withLock { $0 } == 1)

        // Advance clock past TTL -> entry expires and re-fetches
        clock.withLock { $0 = $0.addingTimeInterval(301) }
        _ = try await resolver.resolvePDS(for: didA)
        #expect(fetchCount.withLock { $0 } == 2)

        // Populate B, touch A so B is least-recently-used, then add C -> B is evicted
        _ = try await resolver.resolvePDS(for: didB)
        #expect(fetchCount.withLock { $0 } == 3)
        _ = try await resolver.resolvePDS(for: didA) // cache hit, bumps A recency
        #expect(fetchCount.withLock { $0 } == 3)
        _ = try await resolver.resolvePDS(for: didC) // evicts B
        #expect(fetchCount.withLock { $0 } == 4)
        #expect(await resolver.cachedDocumentCount == 2)

        // A and C remain cached; B requires a fresh fetch
        _ = try await resolver.resolvePDS(for: didA)
        _ = try await resolver.resolvePDS(for: didC)
        #expect(fetchCount.withLock { $0 } == 4)
        _ = try await resolver.resolvePDS(for: didB)
        #expect(fetchCount.withLock { $0 } == 5)

        // Failed fetches are never cached
        await resolver.clearCache()
        shouldFail.withLock { $0 = true }
        await #expect(throws: BrowserFailure.http(
            endpoint: "https://plc.directory/\(didA)",
            statusCode: 503
        )) {
            _ = try await resolver.resolvePDS(for: didA)
        }
        #expect(fetchCount.withLock { $0 } == 6)
        #expect(await resolver.cachedDocumentCount == 0)

        shouldFail.withLock { $0 = false }
        let recovered = try await resolver.resolvePDS(for: didA)
        #expect(recovered.did == didA)
        #expect(fetchCount.withLock { $0 } == 7)
    }

    @Test("coalesces concurrent in-flight DID document lookups into a single network fetch")
    func coalescesConcurrentDIDLookups() async throws {
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)
        let resolver = DIDDocumentPDSResolver(
            fetchDocument: { url in
                fetchCount.withLock { $0 += 1 }
                try await Task.sleep(nanoseconds: 50_000_000)
                return (200, Self.makeDIDDocumentJSON(did: url.lastPathComponent))
            },
            cacheTTL: 300,
            maxCacheEntries: 16
        )

        async let first = resolver.resolvePDS(for: fixtureDID)
        async let second = resolver.resolvePDS(for: fixtureDID)
        async let third = resolver.resolvePDS(for: fixtureDID)

        let results = try await [first, second, third]
        #expect(results.allSatisfy { $0.did == fixtureDID })
        #expect(fetchCount.withLock { $0 } == 1)
    }

    @Test("clearCache detaches in-flight lookups and prevents stale completions from repopulating the cache")
    func clearCacheDetachesInFlightLookupAndFencesStalePublication() async throws {
        let firstStarted = DIDTestSignalGate()
        let releaseFirst = DIDTestSignalGate()
        let thirdStarted = DIDTestSignalGate()
        let releaseThird = DIDTestSignalGate()
        let fetchCount = OSAllocatedUnfairLock(initialState: 0)

        let resolver = DIDDocumentPDSResolver(
            fetchDocument: { url in
                let attempt = fetchCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                let did = url.lastPathComponent
                switch attempt {
                case 1:
                    await firstStarted.signal()
                    await releaseFirst.wait()
                    return (200, Self.makeDIDDocumentJSON(did: did, pdsEndpoint: "https://old-pds.example.com"))
                case 2:
                    return (200, Self.makeDIDDocumentJSON(did: did, pdsEndpoint: "https://fresh-pds.example.com"))
                case 3:
                    await thirdStarted.signal()
                    await releaseThird.wait()
                    return (200, Self.makeDIDDocumentJSON(did: did, pdsEndpoint: "https://stale-after-clear.example.com"))
                default:
                    return (200, Self.makeDIDDocumentJSON(did: did, pdsEndpoint: "https://post-clear-fresh.example.com"))
                }
            },
            cacheTTL: 300,
            maxCacheEntries: 16
        )

        // Start a lookup and wait until it is in flight, then clear the cache.
        let oldLookup = Task { try await resolver.resolvePDS(for: fixtureDID) }
        await firstStarted.wait()

        await resolver.clearCache()

        // First lookup after clear must fetch fresh data instead of reusing the pre-clear task.
        let freshResult = try await resolver.resolvePDS(for: fixtureDID)
        #expect(freshResult.pdsURL == URL(string: "https://fresh-pds.example.com")!)
        #expect(fetchCount.withLock { $0 } == 2)

        // Allow the old lookup to complete last; it must not overwrite the fresh cached document.
        await releaseFirst.signal()
        let oldResult = try await oldLookup.value
        #expect(oldResult.pdsURL == URL(string: "https://old-pds.example.com")!)

        let cachedAfterOldCompletes = try await resolver.resolvePDS(for: fixtureDID)
        #expect(cachedAfterOldCompletes.pdsURL == URL(string: "https://fresh-pds.example.com")!)
        #expect(fetchCount.withLock { $0 } == 2)

        // If an old pre-clear lookup finishes before the next request starts, the cleared cache stays empty.
        await resolver.clearCache()
        let staleBeforeEmpty = Task { try await resolver.resolvePDS(for: fixtureDID) }
        await thirdStarted.wait()

        await resolver.clearCache()
        await releaseThird.signal()
        let staleResult = try await staleBeforeEmpty.value
        #expect(staleResult.pdsURL == URL(string: "https://stale-after-clear.example.com")!)
        #expect(await resolver.cachedDocumentCount == 0)

        let postClearFresh = try await resolver.resolvePDS(for: fixtureDID)
        #expect(postClearFresh.pdsURL == URL(string: "https://post-clear-fresh.example.com")!)
        #expect(fetchCount.withLock { $0 } == 4)
    }

    // MARK: - Pooled AnonymousHTTPTransport Tests

    @Test("shared pooled anonymous session stays strictly ephemeral and enforces independent per-task policies without leaking entries")
    func pooledAnonymousTransportReusesSessionAndEnforcesPolicies() async throws {
        // Verify the default shared pooled session configuration remains strictly ephemeral
        let sharedSessionA = AnonymousHTTPTransport.sharedPooledSession.urlSession
        let sharedSessionB = AnonymousHTTPTransport.sharedPooledSession.urlSession
        #expect(sharedSessionA === sharedSessionB)
        #expect(sharedSessionA.configuration.httpShouldSetCookies == false)
        #expect(sharedSessionA.configuration.httpCookieAcceptPolicy == .never)
        #expect(sharedSessionA.configuration.httpCookieStorage == nil)
        #expect(sharedSessionA.configuration.urlCredentialStorage == nil)
        #expect(sharedSessionA.configuration.urlCache == nil)
        #expect(sharedSessionA.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)

        let stubConfig = AnonymousHTTPTransport.makeEphemeralConfiguration(
            protocolClasses: [StubPooledTransportURLProtocol.self]
        )
        let pooled = AnonymousHTTPPooledSession(configuration: stubConfig)
        defer { pooled.invalidateAndCancel() }

        let okURL = "https://pooled.example.com/ok"
        let hop1URL = "https://pooled.example.com/hop1"
        let hop2URL = "https://pooled.example.com/hop2"
        let finalURL = "https://pooled.example.com/final"
        let hangURL = "https://pooled.example.com/hang"
        let allURLs = [okURL, hop1URL, hop2URL, finalURL, hangURL]
        defer { StubPooledTransportURLProtocol.clear(urls: allURLs) }

        let payload = Data(repeating: 0x42, count: 64)
        StubPooledTransportURLProtocol.register(
            url: okURL,
            action: .response(
                statusCode: 200,
                headers: ["Content-Type": "application/octet-stream"],
                chunks: [payload.prefix(32), payload.suffix(32)]
            )
        )
        StubPooledTransportURLProtocol.register(url: hop1URL, action: .redirect(statusCode: 302, location: hop2URL))
        StubPooledTransportURLProtocol.register(url: hop2URL, action: .redirect(statusCode: 302, location: finalURL))
        StubPooledTransportURLProtocol.register(
            url: finalURL,
            action: .response(statusCode: 200, headers: [:], chunks: [Data("done".utf8)])
        )
        StubPooledTransportURLProtocol.register(url: hangURL, action: .hang)

        let publicDNS: HostIPAddressResolver = { _ in ["93.184.216.34"] }

        // Independent maxBytes policies on the same pooled URLSession
        let first = try await AnonymousHTTPTransport.fetch(
            request: URLRequest(url: URL(string: okURL)!),
            maxBytes: 128,
            dnsResolver: publicDNS,
            pooledSession: pooled
        )
        #expect(first.data == payload)

        await #expect(throws: AnonymousHTTPTransportError.responseTooLarge(maxBytes: 16)) {
            _ = try await AnonymousHTTPTransport.fetch(
                request: URLRequest(url: URL(string: okURL)!),
                maxBytes: 16,
                dnsResolver: publicDNS,
                pooledSession: pooled
            )
        }

        // Independent redirect hop caps on the same pooled URLSession
        let allowedRedirect = try await AnonymousHTTPTransport.fetch(
            request: URLRequest(url: URL(string: hop1URL)!),
            maxBytes: 128,
            maxRedirectHops: 2,
            dnsResolver: publicDNS,
            pooledSession: pooled
        )
        #expect(allowedRedirect.data == Data("done".utf8))

        await #expect(throws: AnonymousHTTPTransportError.redirectLimitExceeded(maxHops: 1)) {
            _ = try await AnonymousHTTPTransport.fetch(
                request: URLRequest(url: URL(string: hop1URL)!),
                maxBytes: 128,
                maxRedirectHops: 1,
                dnsResolver: publicDNS,
                pooledSession: pooled
            )
        }

        // Cancellation cleans up task state without leaking entries
        let hangingTask = Task {
            try await AnonymousHTTPTransport.fetch(
                request: URLRequest(url: URL(string: hangURL)!),
                maxBytes: 128,
                dnsResolver: publicDNS,
                pooledSession: pooled
            )
        }
        let started = await waitUntil(timeout: .seconds(5)) {
            pooled.activeTaskCount > 0
        }
        #expect(started)
        hangingTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await hangingTask.value
        }

        #expect(pooled.activeTaskCount == 0)
    }
}
