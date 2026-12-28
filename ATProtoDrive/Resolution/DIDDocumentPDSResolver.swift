import Foundation
import Petrel

public typealias DIDDocumentFetch = @Sendable (URL) async throws -> (
    statusCode: Int,
    data: Data?
)

public struct ResolvedPDSIdentity: Hashable, Sendable {
    public let did: String
    public let pdsURL: URL
    public let declaredHandle: String?

    public init(did: String, pdsURL: URL, declaredHandle: String? = nil) {
        self.did = did
        self.pdsURL = pdsURL
        self.declaredHandle = declaredHandle
    }
}

public protocol DIDDocumentPDSResolving: Sendable {
    func resolvePDS(for did: String) async throws -> ResolvedPDSIdentity
    func validatePDSIdentity(
        from document: DIDDocument,
        expectedDID: String
    ) async throws -> ResolvedPDSIdentity
}

typealias DIDFetchRedirectDelegate = AnonymousHTTPRedirectDelegate

public actor DIDDocumentPDSResolver: DIDDocumentPDSResolving {
    public static func validateHost(
        _ host: String,
        allowLocalhostDevelopment: Bool = false
    ) -> Bool {
        let lowercased = host.lowercased()
        if lowercased == "localhost" {
            return allowLocalhostDevelopment
        }

        if lowercased.hasPrefix(".") || lowercased.hasSuffix(".") {
            return false
        }

        let labels = lowercased.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else {
            return false
        }

        let validHostnameChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else {
                return false
            }
            guard !label.hasPrefix("-"), !label.hasSuffix("-") else {
                return false
            }
            guard label.unicodeScalars.allSatisfy({ validHostnameChars.contains($0) }) else {
                return false
            }
        }

        let tld = String(labels.last!)
        let validTLDChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz")
        guard tld.count >= 2, tld.unicodeScalars.allSatisfy({ validTLDChars.contains($0) }) else {
            return false
        }

        // Disallowed top-level domains (TLDs) per AT Protocol DID specification and RFCs:
        // - .local (RFC 6762 - multicast DNS / local network)
        // - .internal (private / internal networks)
        // - .alt (RFC 9476 - alternative resolution)
        // - .arpa (RFC 3172 - infrastructure)
        // - .onion (RFC 7686 - Tor hidden services)
        // - .test (RFC 2606 / 6761 - reserved for testing; rejected unless allowLocalhostDevelopment is true)
        let disallowedTLDs: Set<String> = [
            "local",
            "internal",
            "alt",
            "arpa",
            "onion"
        ]
        if disallowedTLDs.contains(tld) {
            return false
        }
        if tld == "test" && !allowLocalhostDevelopment {
            return false
        }

        return true
    }

    public static func validateFetchURL(
        _ url: URL,
        allowLocalhostDevelopment: Bool = false
    ) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty,
              url.user == nil,
              url.password == nil
        else {
            return false
        }

        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let encodedHost = components.percentEncodedHost,
           encodedHost.contains("%") {
            return false
        }

        guard validateHost(host, allowLocalhostDevelopment: allowLocalhostDevelopment) else {
            return false
        }

        if scheme == "https" {
            return true
        } else if scheme == "http" {
            return allowLocalhostDevelopment && host == "localhost"
        }

        return false
    }

    public static func makeLiveFetch(
        allowLocalhostDevelopment: Bool = false,
        dnsResolver: @escaping HostIPAddressResolver = AnonymousHTTPTransport.systemResolveIPAddresses,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) -> DIDDocumentFetch {
        return { url in
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.timeoutInterval = 30

            do {
                let response = try await AnonymousHTTPTransport.fetch(
                    request: request,
                    maxBytes: 1024 * 1024, // 1 MiB limit enforced while streaming
                    allowLocalhostDevelopment: allowLocalhostDevelopment,
                    dnsResolver: dnsResolver,
                    sessionConfiguration: sessionConfiguration
                )
                return (response.statusCode, response.data)
            } catch let failure as BrowserFailure {
                throw failure
            } catch let transportError as AnonymousHTTPTransportError {
                switch transportError {
                case .urlRejectedByPolicy:
                    throw BrowserFailure.transport("URL rejected by policy")
                case .redirectRejectedByPolicy, .redirectDowngradeRejected, .redirectLimitExceeded:
                    throw BrowserFailure.transport("Redirect rejected by policy")
                case .responseTooLarge:
                    throw BrowserFailure.transport("DID document exceeded 1 MiB limit")
                case .nonHTTPResponse:
                    throw BrowserFailure.transport("Invalid HTTP response")
                case .dnsResolutionFailed, .restrictedIPAddress:
                    throw BrowserFailure.transport(transportError.localizedDescription)
                }
            } catch {
                throw BrowserFailure.normalize(error)
            }
        }
    }

    public static let liveFetch: DIDDocumentFetch = makeLiveFetch(allowLocalhostDevelopment: false)

    /// Default TTL (5 minutes) for validated DID documents cached in memory.
    public static let defaultCacheTTL: TimeInterval = 5 * 60

    /// Default upper bound on cached DID documents before LRU eviction.
    public static let defaultMaxCacheEntries: Int = 256

    /// Shared resolver instance used by public repository and backup flows to share
    /// the short-lived DID document cache and in-flight request coalescing.
    public static let shared = DIDDocumentPDSResolver()

    private struct CacheEntry {
        let document: DIDDocument
        let expiresAt: Date
        var lastAccessedSequence: UInt64
    }

    private let fetchDocument: DIDDocumentFetch
    private let allowLocalhostDevelopment: Bool
    private let cacheTTL: TimeInterval
    private let maxCacheEntries: Int
    private let now: @Sendable () -> Date
    private var documentCache: [String: CacheEntry] = [:]
    private var inFlightDocumentTasks: [String: Task<DIDDocument, Error>] = [:]
    private var accessSequence: UInt64 = 0
    private var cacheGeneration: UInt64 = 0

    var cachedDocumentCount: Int {
        documentCache.count
    }

    public init(
        fetchDocument: DIDDocumentFetch? = nil,
        allowLocalhostDevelopment: Bool = false,
        cacheTTL: TimeInterval = DIDDocumentPDSResolver.defaultCacheTTL,
        maxCacheEntries: Int = DIDDocumentPDSResolver.defaultMaxCacheEntries,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.fetchDocument = fetchDocument ?? Self.makeLiveFetch(allowLocalhostDevelopment: allowLocalhostDevelopment)
        self.cacheTTL = max(0, cacheTTL)
        self.maxCacheEntries = max(0, maxCacheEntries)
        self.now = now
    }

    public func clearCache() {
        cacheGeneration &+= 1
        documentCache.removeAll()
        inFlightDocumentTasks.removeAll()
    }

    public static func documentURL(
        for did: String,
        allowLocalhostDevelopment: Bool = false
    ) throws -> URL {
        guard !did.isEmpty else {
            throw BrowserFailure.invalidIdentifier(did)
        }

        if did.hasPrefix("did:plc:") {
            let plcId = String(did.dropFirst("did:plc:".count))
            guard plcId.count == 24 else {
                throw BrowserFailure.invalidIdentifier(did)
            }
            let base32Alphabet = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz234567")
            guard plcId.unicodeScalars.allSatisfy({ base32Alphabet.contains($0) }) else {
                throw BrowserFailure.invalidIdentifier(did)
            }
            guard let url = URL(string: "https://plc.directory/\(did)") else {
                throw BrowserFailure.invalidIdentifier(did)
            }
            return url
        }

        if did.hasPrefix("did:web:") {
            let methodSpecific = String(did.dropFirst("did:web:".count))
            guard !methodSpecific.isEmpty else {
                throw BrowserFailure.invalidIdentifier(did)
            }
            // AT Protocol rejects every path-form did:web (colons in method-specific part)
            if methodSpecific.contains(":") {
                throw BrowserFailure.invalidIdentifier(did)
            }

            guard let decoded = methodSpecific.removingPercentEncoding else {
                throw BrowserFailure.invalidIdentifier(did)
            }

            // Reject paths, queries, fragments, userInfo
            if decoded.contains("/") || decoded.contains("?") || decoded.contains("#") || decoded.contains("@") {
                throw BrowserFailure.invalidIdentifier(did)
            }

            if decoded.hasPrefix("localhost:") || decoded == "localhost" {
                guard allowLocalhostDevelopment else {
                    throw BrowserFailure.invalidIdentifier(did)
                }
                if decoded.hasPrefix("localhost:") {
                    let portString = String(decoded.dropFirst("localhost:".count))
                    guard let port = Int(portString), port > 0, port <= 65535 else {
                        throw BrowserFailure.invalidIdentifier(did)
                    }
                }
                guard let url = URL(string: "http://\(decoded)/.well-known/did.json") else {
                    throw BrowserFailure.invalidIdentifier(did)
                }
                return url
            } else {
                // Non-localhost cannot contain encoded port
                if decoded.contains(":") {
                    throw BrowserFailure.invalidIdentifier(did)
                }

                // Domain and TLD validation
                guard validateHost(decoded, allowLocalhostDevelopment: allowLocalhostDevelopment) else {
                    throw BrowserFailure.invalidIdentifier(did)
                }

                guard let url = URL(string: "https://\(decoded)/.well-known/did.json") else {
                    throw BrowserFailure.invalidIdentifier(did)
                }
                return url
            }
        }

        throw BrowserFailure.invalidIdentifier(did)
    }

    public static func canonicalPDSOrigin(
        from endpoint: String,
        allowLocalhostDevelopment: Bool = false
    ) throws -> URL {
        guard let components = URLComponents(string: endpoint) else {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        guard let scheme = components.scheme?.lowercased() else {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        // Host must exist and MUST NOT contain percent-encoding (reject percent-encoded host characters outright)
        guard let encodedHost = components.percentEncodedHost?.lowercased(),
              !encodedHost.isEmpty,
              !encodedHost.contains("%")
        else {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        // Scheme & host security validation
        if scheme == "http" {
            guard allowLocalhostDevelopment, encodedHost == "localhost" else {
                throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
            }
        } else if scheme == "https" {
            guard validateHost(encodedHost, allowLocalhostDevelopment: allowLocalhostDevelopment) else {
                throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
            }
        } else {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        // No userInfo, query, fragment
        if components.user != nil || components.password != nil ||
           components.percentEncodedUser != nil || components.percentEncodedPassword != nil ||
           components.query != nil || components.percentEncodedQuery != nil ||
           components.fragment != nil || components.percentEncodedFragment != nil {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        // No non-root path
        let path = components.percentEncodedPath
        if !path.isEmpty && path != "/" {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        // Canonicalize origin (lowercase scheme/host, drop default ports, normalize trailing slash)
        let originString: String
        if let port = components.port {
            guard (1 ... 65535).contains(port) else {
                throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
            }
            if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
                originString = "\(scheme)://\(encodedHost)"
            } else {
                originString = "\(scheme)://\(encodedHost):\(port)"
            }
        } else {
            originString = "\(scheme)://\(encodedHost)"
        }

        guard let canonicalURL = URL(string: originString) else {
            throw BrowserFailure.invalidDIDDocument("PDS endpoint must be an allowed origin")
        }

        return canonicalURL
    }

    public static func canonicalPDSOrigin(
        from url: URL,
        allowLocalhostDevelopment: Bool = false
    ) throws -> URL {
        try canonicalPDSOrigin(from: url.absoluteString, allowLocalhostDevelopment: allowLocalhostDevelopment)
    }

    public static func validatedIdentity(
        from document: DIDDocument,
        expectedDID: String,
        allowLocalhostDevelopment: Bool = false
    ) throws -> ResolvedPDSIdentity {
        guard document.id == expectedDID else {
            throw BrowserFailure.identityMismatch(expected: expectedDID, actual: document.id)
        }

        // Find the first service whose resolved ID is exactly expectedDID + "#atproto_pds" (or relative "#atproto_pds")
        // and whose type is exactly "AtprotoPersonalDataServer"
        guard let pdsService = document.service.first(where: { service in
            let idMatches = service.id == "#atproto_pds" || service.id == "\(expectedDID)#atproto_pds"
            let typeMatches = service.type == "AtprotoPersonalDataServer"
            return idMatches && typeMatches
        }) else {
            throw BrowserFailure.invalidDIDDocument("Missing #atproto_pds service")
        }

        let canonicalPDSURL = try canonicalPDSOrigin(
            from: pdsService.serviceEndpoint,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )

        var declaredHandle: String? = nil
        for entry in document.alsoKnownAs {
            if entry.hasPrefix("at://") {
                let candidate = String(entry.dropFirst("at://".count))
                if (try? Handle(handleString: candidate)) != nil {
                    declaredHandle = candidate
                    break
                }
            }
        }

        return ResolvedPDSIdentity(
            did: expectedDID,
            pdsURL: canonicalPDSURL,
            declaredHandle: declaredHandle
        )
    }

    public func validatePDSIdentity(
        from document: DIDDocument,
        expectedDID: String
    ) async throws -> ResolvedPDSIdentity {
        try Self.validatedIdentity(
            from: document,
            expectedDID: expectedDID,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
    }

    private func cachedDocument(for did: String) -> DIDDocument? {
        guard var entry = documentCache[did] else { return nil }
        let currentTime = now()
        guard currentTime < entry.expiresAt else {
            documentCache.removeValue(forKey: did)
            return nil
        }
        accessSequence &+= 1
        entry.lastAccessedSequence = accessSequence
        documentCache[did] = entry
        return entry.document
    }

    private func storeInCache(_ document: DIDDocument, for did: String) {
        guard cacheTTL > 0, maxCacheEntries > 0 else { return }
        let currentTime = now()
        documentCache = documentCache.filter { $0.value.expiresAt > currentTime }
        accessSequence &+= 1
        documentCache[did] = CacheEntry(
            document: document,
            expiresAt: currentTime.addingTimeInterval(cacheTTL),
            lastAccessedSequence: accessSequence
        )
        while documentCache.count > maxCacheEntries {
            guard let oldestKey = documentCache.min(by: {
                $0.value.lastAccessedSequence < $1.value.lastAccessedSequence
            })?.key else {
                break
            }
            documentCache.removeValue(forKey: oldestKey)
        }
    }

    public func resolveDIDDocument(for did: String) async throws -> DIDDocument {
        let url = try Self.documentURL(for: did, allowLocalhostDevelopment: allowLocalhostDevelopment)

        if let cached = cachedDocument(for: did) {
            return cached
        }

        if let existingTask = inFlightDocumentTasks[did] {
            try Task.checkCancellation()
            return try await existingTask.value
        }

        let generation = cacheGeneration
        let fetchDocument = self.fetchDocument
        let task = Task<DIDDocument, Error> {
            let (statusCode, data) = try await fetchDocument(url)

            guard (200 ... 299).contains(statusCode) else {
                throw BrowserFailure.http(endpoint: url.absoluteString, statusCode: statusCode)
            }

            guard let data, !data.isEmpty else {
                throw BrowserFailure.decodeFailure(endpoint: url.absoluteString, statusCode: statusCode)
            }

            let document: DIDDocument
            do {
                document = try JSONDecoder().decode(DIDDocument.self, from: data)
            } catch {
                throw BrowserFailure.decodeFailure(endpoint: url.absoluteString, statusCode: statusCode)
            }

            guard document.id == did else {
                throw BrowserFailure.identityMismatch(expected: did, actual: document.id)
            }

            return document
        }

        inFlightDocumentTasks[did] = task
        defer {
            if inFlightDocumentTasks[did] == task {
                inFlightDocumentTasks.removeValue(forKey: did)
            }
        }

        let document = try await task.value
        if cacheGeneration == generation && inFlightDocumentTasks[did] == task {
            storeInCache(document, for: did)
        }
        return document
    }

    public func resolvePDS(for did: String) async throws -> ResolvedPDSIdentity {
        let document = try await resolveDIDDocument(for: did)
        return try Self.validatedIdentity(
            from: document,
            expectedDID: did,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
    }
}
