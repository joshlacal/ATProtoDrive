import CryptoKit
import Darwin
import Foundation
import os

/// Resolves a hostname to its IPv4/IPv6 string representations (e.g. `"93.184.216.34"`, `"2606:2800:220:1:248:1893:25c8:1946"`).
public typealias HostIPAddressResolver = @Sendable (_ host: String) async throws -> [String]

/// Policy and streaming errors raised by `AnonymousHTTPTransport`.
public enum AnonymousHTTPTransportError: Error, LocalizedError, Equatable, Sendable {
    case urlRejectedByPolicy(String)
    case redirectRejectedByPolicy(String)
    case redirectDowngradeRejected(from: String, to: String)
    case redirectLimitExceeded(maxHops: Int)
    case dnsResolutionFailed(host: String, reason: String)
    case restrictedIPAddress(host: String, address: String)
    case responseTooLarge(maxBytes: Int)
    case nonHTTPResponse

    public var errorDescription: String? {
        switch self {
        case .urlRejectedByPolicy(let url):
            return "URL rejected by policy: \(url)"
        case .redirectRejectedByPolicy(let url):
            return "Redirect rejected by policy: \(url)"
        case .redirectDowngradeRejected(let from, let to):
            return "HTTPS-to-HTTP redirect downgrade rejected (\(from) -> \(to))"
        case .redirectLimitExceeded(let maxHops):
            return "Redirect limit exceeded (maximum \(maxHops) hops)"
        case .dnsResolutionFailed(let host, let reason):
            return "DNS resolution failed for '\(host)': \(reason)"
        case .restrictedIPAddress(let host, let address):
            return "Host '\(host)' resolved to a restricted IP address (\(address))"
        case .responseTooLarge(let maxBytes):
            return "Response exceeded maximum allowed size of \(maxBytes) bytes"
        case .nonHTTPResponse:
            return "Non-HTTP response received"
        }
    }
}

/// Bounded HTTP response returned by `AnonymousHTTPTransport.fetch`.
public struct AnonymousHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let data: Data
    public let contentType: String?
    public let finalURL: URL?

    public init(
        statusCode: Int,
        data: Data,
        contentType: String? = nil,
        finalURL: URL? = nil
    ) {
        self.statusCode = statusCode
        self.data = data
        self.contentType = contentType
        self.finalURL = finalURL
    }
}

/// Bounded HTTP response whose body was streamed directly to a file on disk
/// while computing its SHA-256 digest incrementally.
public struct AnonymousHTTPFileResponse: Equatable, Sendable {
    public let statusCode: Int
    public let fileURL: URL
    public let byteCount: Int64
    public let sha256Hex: String
    public let contentType: String?
    public let finalURL: URL?

    public init(
        statusCode: Int,
        fileURL: URL,
        byteCount: Int64,
        sha256Hex: String,
        contentType: String? = nil,
        finalURL: URL? = nil
    ) {
        self.statusCode = statusCode
        self.fileURL = fileURL
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.contentType = contentType
        self.finalURL = finalURL
    }
}

private struct UncheckedSendableCompletion<Value>: @unchecked Sendable {
    let call: (Value) -> Void
}

/// Shared `URLSessionTaskDelegate` enforcing anonymous redirect policy:
/// - Caps redirect hops (default 5).
/// - Rejects `https` to `http` downgrades.
/// - Validates every redirect target URL via `DIDDocumentPDSResolver.validateFetchURL`.
/// - Strips `Authorization`, `DPoP`, and `Cookie` headers and disables cookies on every hop.
/// - Runs pre-flight DNS IP-range validation before following each redirect hop.
///
/// - Note: **Residual DNS-rebinding TOCTOU limitation:** Because `URLSession` performs its own
///   internal DNS resolution when opening sockets (preserving macOS system proxies, TLS trust
///   evaluation, and HTTP/2/3), pre-flight DNS validation narrows but does not mathematically
///   eliminate a fast-TTL DNS rebinding attack occurring between validation and socket connect.
final class AnonymousHTTPRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct State {
        var redirectCount: Int = 0
        var redirectFailure: Error?
    }

    let allowLocalhostDevelopment: Bool
    let maxRedirectHops: Int
    private let dnsResolver: HostIPAddressResolver
    private let state = OSAllocatedUnfairLock(initialState: State())

    var redirectFailure: Error? {
        state.withLock { $0.redirectFailure }
    }

    var redirectCount: Int {
        state.withLock { $0.redirectCount }
    }

    init(
        allowLocalhostDevelopment: Bool = false,
        maxRedirectHops: Int = AnonymousHTTPTransport.defaultMaxRedirectHops,
        dnsResolver: @escaping HostIPAddressResolver = AnonymousHTTPTransport.systemResolveIPAddresses
    ) {
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.maxRedirectHops = max(0, maxRedirectHops)
        self.dnsResolver = dnsResolver
    }

    private func recordFailure(_ error: Error) {
        state.withLock { state in
            if state.redirectFailure == nil {
                state.redirectFailure = error
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let exceeded = state.withLock { state -> Bool in
            state.redirectCount += 1
            if state.redirectCount > maxRedirectHops {
                if state.redirectFailure == nil {
                    state.redirectFailure = AnonymousHTTPTransportError.redirectLimitExceeded(
                        maxHops: maxRedirectHops
                    )
                }
                return true
            }
            return false
        }
        if exceeded {
            completionHandler(nil)
            task.cancel()
            return
        }

        guard let targetURL = newRequest.url else {
            recordFailure(AnonymousHTTPTransportError.redirectRejectedByPolicy("missing redirect URL"))
            completionHandler(nil)
            task.cancel()
            return
        }

        let sourceScheme = response.url?.scheme?.lowercased()
            ?? task.currentRequest?.url?.scheme?.lowercased()
            ?? task.originalRequest?.url?.scheme?.lowercased()
        let targetScheme = targetURL.scheme?.lowercased()
        if sourceScheme == "https" && targetScheme == "http" {
            recordFailure(
                AnonymousHTTPTransportError.redirectDowngradeRejected(
                    from: response.url?.absoluteString
                        ?? task.currentRequest?.url?.absoluteString
                        ?? "https",
                    to: targetURL.absoluteString
                )
            )
            completionHandler(nil)
            task.cancel()
            return
        }

        guard DIDDocumentPDSResolver.validateFetchURL(
            targetURL,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        ) else {
            recordFailure(AnonymousHTTPTransportError.redirectRejectedByPolicy(targetURL.absoluteString))
            completionHandler(nil)
            task.cancel()
            return
        }

        let sanitized = AnonymousHTTPTransport.sanitizedAnonymousRequest(newRequest)
        if allowLocalhostDevelopment && targetURL.host?.lowercased() == "localhost" {
            completionHandler(sanitized)
            return
        }

        let completionBox = UncheckedSendableCompletion(call: completionHandler)
        let allowLocal = allowLocalhostDevelopment
        let resolver = dnsResolver
        Task { [weak self] in
            do {
                try await AnonymousHTTPTransport.validateResolvedHostIPs(
                    for: targetURL,
                    allowLocalhostDevelopment: allowLocal,
                    dnsResolver: resolver
                )
                completionBox.call(sanitized)
            } catch {
                self?.recordFailure(error)
                completionBox.call(nil)
                task.cancel()
            }
        }
    }
}

/// Shared anonymous, redirect-validated, DNS-guarded, size-capped `URLSession` transport for
/// untrusted public AT Protocol endpoints (DID documents, public blobs, and public repo backups).
///
/// - Note: **Residual DNS-rebinding TOCTOU limitation:** Because `URLSession` performs its own
///   internal DNS resolution when establishing TCP/QUIC sockets (preserving macOS system proxy
///   settings, App Sandbox entitlements, TLS certificate trust evaluation, and HTTP/2/3), the
///   pre-flight DNS resolution guard narrows the attack window against private/internal IP ranges
///   but does not mathematically eliminate a fast-TTL DNS rebinding attack between validation and
///   socket connect.
public enum AnonymousHTTPTransport {
    public static let defaultMaxRedirectHops: Int = 5

    private static let strippedHeaderNames: Set<String> = [
        "authorization",
        "dpop",
        "cookie"
    ]

    /// Returns a copy of `request` with cookies disabled and `Authorization`, `DPoP`, and `Cookie`
    /// headers stripped case-insensitively.
    public static func sanitizedAnonymousRequest(_ request: URLRequest) -> URLRequest {
        var sanitized = request
        sanitized.httpShouldHandleCookies = false
        if let headers = sanitized.allHTTPHeaderFields {
            for key in headers.keys where strippedHeaderNames.contains(key.lowercased()) {
                sanitized.setValue(nil, forHTTPHeaderField: key)
            }
        }
        sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        sanitized.setValue(nil, forHTTPHeaderField: "DPoP")
        sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
        return sanitized
    }

    /// Creates an ephemeral `URLSessionConfiguration` with cookies, caches, and credential storage
    /// disabled while preserving macOS system proxy and TLS trust defaults.
    public static func makeEphemeralConfiguration(
        protocolClasses: [AnyClass]? = nil
    ) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        return configuration
    }

    /// Resolves `host` via Darwin `getaddrinfo` off the Swift cooperative thread pool.
    public static func systemResolveIPAddresses(for host: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM

                var resultList: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(host, nil, &hints, &resultList)
                guard status == 0 else {
                    let message = String(cString: gai_strerror(status))
                    continuation.resume(
                        throwing: AnonymousHTTPTransportError.dnsResolutionFailed(
                            host: host,
                            reason: message
                        )
                    )
                    return
                }
                defer {
                    if let resultList {
                        freeaddrinfo(resultList)
                    }
                }

                var addresses: [String] = []
                var seen = Set<String>()
                var cursor = resultList
                while let info = cursor?.pointee {
                    if let sockaddr = info.ai_addr {
                        switch Int32(sockaddr.pointee.sa_family) {
                        case AF_INET:
                            var addr = sockaddr.withMemoryRebound(
                                to: sockaddr_in.self,
                                capacity: 1
                            ) { $0.pointee.sin_addr }
                            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            if inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                                let ip = String(cString: buffer)
                                if seen.insert(ip).inserted {
                                    addresses.append(ip)
                                }
                            }
                        case AF_INET6:
                            var addr = sockaddr.withMemoryRebound(
                                to: sockaddr_in6.self,
                                capacity: 1
                            ) { $0.pointee.sin6_addr }
                            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                            if inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                                let ip = String(cString: buffer)
                                if seen.insert(ip).inserted {
                                    addresses.append(ip)
                                }
                            }
                        default:
                            break
                        }
                    }
                    cursor = info.ai_next
                }

                continuation.resume(returning: addresses)
            }
        }
    }

    /// Returns `true` if `ipString` parses to a loopback, RFC 1918 private, link-local, CGNAT,
    /// ULA, unspecified, multicast, or reserved IPv4/IPv6 address (including IPv4-mapped IPv6),
    /// or if the string cannot be parsed as a valid IP address (fail closed).
    public static func isRestrictedIPAddress(_ ipString: String) -> Bool {
        let trimmed = ipString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Strip IPv6 zone identifier if present (e.g. "fe80::1%en0").
        let cleaned = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed

        var v4 = in_addr()
        if inet_pton(AF_INET, cleaned, &v4) == 1 {
            return isRestrictedIPv4(UInt32(bigEndian: v4.s_addr))
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, cleaned, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            return isRestrictedIPv6(bytes)
        }

        // Unrecognized address format -> fail closed.
        return true
    }

    private static func isRestrictedIPv4(_ ip: UInt32) -> Bool {
        let b0 = UInt8((ip >> 24) & 0xFF)
        let b1 = UInt8((ip >> 16) & 0xFF)

        if b0 == 0 { return true }                              // 0.0.0.0/8 (unspecified / "this network")
        if b0 == 10 { return true }                             // 10.0.0.0/8 (RFC 1918 private)
        if b0 == 100 && (64 ... 127).contains(b1) { return true } // 100.64.0.0/10 (RFC 6598 CGNAT)
        if b0 == 127 { return true }                            // 127.0.0.0/8 (loopback)
        if b0 == 169 && b1 == 254 { return true }               // 169.254.0.0/16 (RFC 3927 link-local)
        if b0 == 172 && (16 ... 31).contains(b1) { return true } // 172.16.0.0/12 (RFC 1918 private)
        if b0 == 192 && b1 == 168 { return true }               // 192.168.0.0/16 (RFC 1918 private)
        if (224 ... 239).contains(b0) { return true }           // 224.0.0.0/4 (multicast)
        if b0 >= 240 { return true }                            // 240.0.0.0/4 (reserved & broadcast 255.255.255.255)
        return false
    }

    private static func isRestrictedIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return true }

        let allZero = bytes.allSatisfy { $0 == 0 }
        if allZero { return true }                              // ::/128 (unspecified)

        let first15Zero = bytes[0 ..< 15].allSatisfy { $0 == 0 }
        if first15Zero && bytes[15] == 1 { return true }        // ::1/128 (loopback)

        // IPv4-mapped IPv6 (::ffff:0:0/96)
        let first10Zero = bytes[0 ..< 10].allSatisfy { $0 == 0 }
        if first10Zero && bytes[10] == 0xFF && bytes[11] == 0xFF {
            let embeddedIPv4 =
                (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isRestrictedIPv4(embeddedIPv4)
        }

        // NAT64 well-known prefix (64:ff9b::/96)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4 ..< 12].allSatisfy({ $0 == 0 }) {
            let embeddedIPv4 =
                (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isRestrictedIPv4(embeddedIPv4)
        }

        // Deprecated IPv4-compatible IPv6 (::0:0/96, excluding :: and ::1 handled above)
        if bytes[0 ..< 12].allSatisfy({ $0 == 0 }) {
            let embeddedIPv4 =
                (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isRestrictedIPv4(embeddedIPv4)
        }

        if (bytes[0] & 0xFE) == 0xFC { return true }            // fc00::/7 (RFC 4193 ULA)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10 (RFC 4291 link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0xC0 { return true } // fec0::/10 (deprecated site-local)
        if bytes[0] == 0xFF { return true }                     // ff00::/8 (multicast)

        return false
    }

    /// Pre-flight DNS resolution guard: resolves `url.host` and rejects if resolution fails,
    /// yields no addresses, or returns any restricted IP address (unless `allowLocalhostDevelopment`
    /// is `true` for `localhost`).
    ///
    /// - Note: **Residual DNS-rebinding TOCTOU limitation:** `URLSession` performs its own internal
    ///   DNS resolution when opening sockets, so this pre-flight check narrows but does not
    ///   mathematically eliminate a fast-TTL DNS rebinding attack between validation and connect.
    public static func validateResolvedHostIPs(
        for url: URL,
        allowLocalhostDevelopment: Bool = false,
        dnsResolver: @escaping HostIPAddressResolver = systemResolveIPAddresses
    ) async throws {
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            throw AnonymousHTTPTransportError.urlRejectedByPolicy(url.absoluteString)
        }

        if allowLocalhostDevelopment && host == "localhost" {
            return
        }

        let addresses: [String]
        do {
            addresses = try await dnsResolver(host)
        } catch let error as AnonymousHTTPTransportError {
            throw error
        } catch {
            throw AnonymousHTTPTransportError.dnsResolutionFailed(
                host: host,
                reason: error.localizedDescription
            )
        }

        guard !addresses.isEmpty else {
            throw AnonymousHTTPTransportError.dnsResolutionFailed(
                host: host,
                reason: "No IP addresses resolved"
            )
        }

        for address in addresses {
            if isRestrictedIPAddress(address) {
                throw AnonymousHTTPTransportError.restrictedIPAddress(host: host, address: address)
            }
        }
    }
}

private final class AnonymousHTTPMultiplexingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskEntry {
        let initialURL: URL
        let maxBytes: Int
        let redirectDelegate: AnonymousHTTPRedirectDelegate
        let onProgress: (@Sendable (Int64, Int64?) -> Void)?
        var buffer = Data()
        var httpResponse: HTTPURLResponse?
        var expectedLength: Int64?
        var lastReportedBytes: Int64 = -1
        var continuation: CheckedContinuation<AnonymousHTTPResponse, Error>?
        var task: URLSessionDataTask?
        var didFinish = false
    }

    private let tasks = OSAllocatedUnfairLock(initialState: [Int: TaskEntry]())

    var activeTaskCount: Int {
        tasks.withLock { $0.count }
    }

    func register(
        task: URLSessionDataTask,
        initialURL: URL,
        maxBytes: Int,
        redirectDelegate: AnonymousHTTPRedirectDelegate,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) {
        let entry = TaskEntry(
            initialURL: initialURL,
            maxBytes: max(0, maxBytes),
            redirectDelegate: redirectDelegate,
            onProgress: onProgress,
            task: task
        )
        tasks.withLock { $0[task.taskIdentifier] = entry }
    }

    /// Attaches `continuation` and resumes the underlying task atomically.
    /// Returns `true` if the task was already cancelled/finished before attachment.
    func attachContinuationAndResume(
        _ continuation: CheckedContinuation<AnonymousHTTPResponse, Error>,
        for taskID: Int
    ) -> Bool {
        tasks.withLock { map in
            guard var entry = map[taskID], !entry.didFinish else {
                map.removeValue(forKey: taskID)
                return true
            }
            entry.continuation = continuation
            let taskToResume = entry.task
            map[taskID] = entry
            taskToResume?.resume()
            return false
        }
    }

    func cancel(taskID: Int) {
        let (taskToCancel, contToResume): (
            URLSessionDataTask?,
            CheckedContinuation<AnonymousHTTPResponse, Error>?
        ) = tasks.withLock { map in
            guard var entry = map.removeValue(forKey: taskID), !entry.didFinish else {
                return (nil, nil)
            }
            entry.didFinish = true
            return (entry.task, entry.continuation)
        }
        taskToCancel?.cancel()
        contToResume?.resume(throwing: CancellationError())
    }

    private func finish(taskID: Int, with result: Result<AnonymousHTTPResponse, Error>) {
        let cont: CheckedContinuation<AnonymousHTTPResponse, Error>? = tasks.withLock { map in
            guard var entry = map.removeValue(forKey: taskID), !entry.didFinish else {
                return nil
            }
            entry.didFinish = true
            return entry.continuation
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let redirectDelegate: AnonymousHTTPRedirectDelegate? = tasks.withLock { map in
            guard let entry = map[task.taskIdentifier], !entry.didFinish else { return nil }
            return entry.redirectDelegate
        }
        guard let redirectDelegate else {
            completionHandler(nil)
            return
        }
        redirectDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let taskID = dataTask.taskIdentifier
        let policy: (
            initialURL: URL,
            maxBytes: Int,
            redirectDelegate: AnonymousHTTPRedirectDelegate,
            onProgress: (@Sendable (Int64, Int64?) -> Void)?
        )? = tasks.withLock { map in
            guard let entry = map[taskID], !entry.didFinish else { return nil }
            return (entry.initialURL, entry.maxBytes, entry.redirectDelegate, entry.onProgress)
        }
        guard let policy else {
            completionHandler(.cancel)
            return
        }

        if let redirectError = policy.redirectDelegate.redirectFailure {
            completionHandler(.cancel)
            finish(taskID: taskID, with: .failure(redirectError))
            return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(taskID: taskID, with: .failure(AnonymousHTTPTransportError.nonHTTPResponse))
            return
        }

        if (300 ... 399).contains(httpResponse.statusCode) {
            completionHandler(.cancel)
            finish(taskID: taskID, with: .failure(AnonymousHTTPTransportError.redirectRejectedByPolicy(
                httpResponse.url?.absoluteString ?? policy.initialURL.absoluteString
            )))
            return
        }

        let expectedLength: Int64? = {
            if response.expectedContentLength > 0 {
                return response.expectedContentLength
            }
            if let header = httpResponse.value(forHTTPHeaderField: "Content-Length"),
               let parsed = Int64(header.trimmingCharacters(in: .whitespaces)),
               parsed > 0 {
                return parsed
            }
            return nil
        }()

        if let expectedLength, expectedLength > Int64(policy.maxBytes) {
            completionHandler(.cancel)
            finish(taskID: taskID, with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: policy.maxBytes)))
            return
        }

        let shouldReportExpected: Bool = tasks.withLock { map in
            guard var entry = map[taskID], !entry.didFinish else { return false }
            entry.httpResponse = httpResponse
            entry.expectedLength = expectedLength
            if let expectedLength, expectedLength <= Int64(entry.maxBytes) {
                entry.buffer.reserveCapacity(min(Int(expectedLength), 1024 * 1024))
            }
            let report = expectedLength != nil
            if report {
                entry.lastReportedBytes = 0
            }
            map[taskID] = entry
            return report
        }

        if shouldReportExpected {
            policy.onProgress?(0, expectedLength)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let taskID = dataTask.taskIdentifier
        let outcome: (
            exceeded: Bool,
            maxBytes: Int,
            count: Int64,
            expected: Int64?,
            onProgress: (@Sendable (Int64, Int64?) -> Void)?,
            finished: Bool
        ) = tasks.withLock { map in
            guard var entry = map[taskID], !entry.didFinish else {
                return (false, 0, 0, nil, nil, true)
            }
            if entry.buffer.count + data.count > entry.maxBytes {
                return (true, entry.maxBytes, Int64(entry.buffer.count + data.count), entry.expectedLength, entry.onProgress, false)
            }
            entry.buffer.append(data)
            let count = Int64(entry.buffer.count)
            entry.lastReportedBytes = count
            map[taskID] = entry
            return (false, entry.maxBytes, count, entry.expectedLength, entry.onProgress, false)
        }
        guard !outcome.finished else { return }
        if outcome.exceeded {
            dataTask.cancel()
            finish(taskID: taskID, with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: outcome.maxBytes)))
            return
        }
        outcome.onProgress?(outcome.count, outcome.expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        guard let entry = tasks.withLock({ map -> TaskEntry? in
            guard var removed = map.removeValue(forKey: taskID), !removed.didFinish else {
                return nil
            }
            removed.didFinish = true
            return removed
        }) else {
            return
        }

        if let redirectError = entry.redirectDelegate.redirectFailure {
            entry.continuation?.resume(throwing: redirectError)
            return
        }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                entry.continuation?.resume(throwing: CancellationError())
            } else {
                entry.continuation?.resume(throwing: error)
            }
            return
        }

        guard let httpResponse = entry.httpResponse else {
            entry.continuation?.resume(throwing: AnonymousHTTPTransportError.nonHTTPResponse)
            return
        }

        let total = Int64(entry.buffer.count)
        if total != entry.lastReportedBytes || total == 0 {
            entry.onProgress?(total, entry.expectedLength ?? total)
        }

        entry.continuation?.resume(returning: AnonymousHTTPResponse(
            statusCode: httpResponse.statusCode,
            data: entry.buffer,
            contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
            finalURL: httpResponse.url
        ))
    }
}

/// Long-lived anonymous ephemeral `URLSession` backed by a multiplexing `URLSessionDataDelegate`
/// so consecutive and concurrent requests reuse TCP/TLS connections while enforcing independent
/// per-task redirect, DNS, size, progress, and cancellation policies.
final class AnonymousHTTPPooledSession: @unchecked Sendable {
    let urlSession: URLSession
    private let delegate: AnonymousHTTPMultiplexingDelegate

    var activeTaskCount: Int {
        delegate.activeTaskCount
    }

    init(configuration: URLSessionConfiguration) {
        let delegate = AnonymousHTTPMultiplexingDelegate()
        self.delegate = delegate
        self.urlSession = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: nil
        )
    }

    func start(
        request: URLRequest,
        initialURL: URL,
        maxBytes: Int,
        redirectDelegate: AnonymousHTTPRedirectDelegate,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) async throws -> AnonymousHTTPResponse {
        let task = urlSession.dataTask(with: request)
        let taskID = task.taskIdentifier
        delegate.register(
            task: task,
            initialURL: initialURL,
            maxBytes: maxBytes,
            redirectDelegate: redirectDelegate,
            onProgress: onProgress
        )

        onProgress?(0, nil)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let cancelledAlready = delegate.attachContinuationAndResume(cont, for: taskID)
                if cancelledAlready {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            delegate.cancel(taskID: taskID)
        }
    }

    func finishTasksAndInvalidate() {
        urlSession.finishTasksAndInvalidate()
    }

    func invalidateAndCancel() {
        urlSession.invalidateAndCancel()
    }
}

private final class AnonymousHTTPDataSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var buffer = Data()
        var httpResponse: HTTPURLResponse?
        var expectedLength: Int64?
        var lastReportedBytes: Int64 = -1
        var continuation: CheckedContinuation<AnonymousHTTPResponse, Error>?
        var activeTask: URLSessionDataTask?
        var didFinish = false
    }

    private let initialURL: URL
    private let maxBytes: Int
    private let redirectDelegate: AnonymousHTTPRedirectDelegate
    private let onProgress: (@Sendable (Int64, Int64?) -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        initialURL: URL,
        maxBytes: Int,
        redirectDelegate: AnonymousHTTPRedirectDelegate,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) {
        self.initialURL = initialURL
        self.maxBytes = max(0, maxBytes)
        self.redirectDelegate = redirectDelegate
        self.onProgress = onProgress
    }

    func start(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> AnonymousHTTPResponse {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        var completedNormally = false
        defer {
            if completedNormally {
                session.finishTasksAndInvalidate()
            } else {
                session.invalidateAndCancel()
            }
        }

        onProgress?(0, nil)
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let cancelledAlready: Bool = state.withLock { s in
                    if s.didFinish {
                        return true
                    }
                    s.continuation = cont
                    let task = session.dataTask(with: request)
                    s.activeTask = task
                    task.resume()
                    return false
                }
                if cancelledAlready {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let (taskToCancel, contToResume): (
                URLSessionDataTask?,
                CheckedContinuation<AnonymousHTTPResponse, Error>?
            ) = self.state.withLock { s in
                guard !s.didFinish else { return (nil, nil) }
                s.didFinish = true
                let task = s.activeTask
                s.activeTask = nil
                let cont = s.continuation
                s.continuation = nil
                return (task, cont)
            }
            taskToCancel?.cancel()
            contToResume?.resume(throwing: CancellationError())
        }
        completedNormally = true
        return response
    }

    private func finish(with result: Result<AnonymousHTTPResponse, Error>) {
        let cont: CheckedContinuation<AnonymousHTTPResponse, Error>? = state.withLock { s in
            guard !s.didFinish else { return nil }
            s.didFinish = true
            s.activeTask = nil
            let c = s.continuation
            s.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let redirectError = redirectDelegate.redirectFailure {
            completionHandler(.cancel)
            finish(with: .failure(redirectError))
            return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.nonHTTPResponse))
            return
        }

        if (300 ... 399).contains(httpResponse.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.redirectRejectedByPolicy(
                httpResponse.url?.absoluteString ?? initialURL.absoluteString
            )))
            return
        }

        let expectedLength: Int64? = {
            if response.expectedContentLength > 0 {
                return response.expectedContentLength
            }
            if let header = httpResponse.value(forHTTPHeaderField: "Content-Length"),
               let parsed = Int64(header.trimmingCharacters(in: .whitespaces)),
               parsed > 0 {
                return parsed
            }
            return nil
        }()

        if let expectedLength, expectedLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: maxBytes)))
            return
        }

        let shouldReportExpected: Bool = state.withLock { s in
            guard !s.didFinish else { return false }
            s.httpResponse = httpResponse
            s.expectedLength = expectedLength
            if let expectedLength, expectedLength <= Int64(maxBytes) {
                s.buffer.reserveCapacity(min(Int(expectedLength), 1024 * 1024))
            }
            if expectedLength != nil {
                s.lastReportedBytes = 0
                return true
            }
            return false
        }

        if shouldReportExpected {
            onProgress?(0, expectedLength)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let outcome: (exceeded: Bool, count: Int64, expected: Int64?, finished: Bool) = state.withLock { s in
            guard !s.didFinish else { return (false, 0, nil, true) }
            if s.buffer.count + data.count > maxBytes {
                return (true, Int64(s.buffer.count + data.count), s.expectedLength, false)
            }
            s.buffer.append(data)
            let count = Int64(s.buffer.count)
            s.lastReportedBytes = count
            return (false, count, s.expectedLength, false)
        }
        guard !outcome.finished else { return }
        if outcome.exceeded {
            dataTask.cancel()
            finish(with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: maxBytes)))
            return
        }
        onProgress?(outcome.count, outcome.expected)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let redirectError = redirectDelegate.redirectFailure {
            finish(with: .failure(redirectError))
            return
        }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
            return
        }

        let snapshot: (
            response: HTTPURLResponse?,
            data: Data,
            expected: Int64?,
            lastReported: Int64,
            finished: Bool
        ) = state.withLock { s in
            guard !s.didFinish else { return (nil, Data(), nil, -1, true) }
            return (s.httpResponse, s.buffer, s.expectedLength, s.lastReportedBytes, false)
        }
        guard !snapshot.finished else { return }

        guard let httpResponse = snapshot.response else {
            finish(with: .failure(AnonymousHTTPTransportError.nonHTTPResponse))
            return
        }

        let total = Int64(snapshot.data.count)
        if total != snapshot.lastReported || total == 0 {
            onProgress?(total, snapshot.expected ?? total)
        }

        finish(with: .success(AnonymousHTTPResponse(
            statusCode: httpResponse.statusCode,
            data: snapshot.data,
            contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
            finalURL: httpResponse.url
        )))
    }
}

private final class AnonymousHTTPFileSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var fileHandle: FileHandle?
        var createdFile = false
        var hasher = SHA256()
        var bytesWritten: Int64 = 0
        var httpResponse: HTTPURLResponse?
        var expectedLength: Int64?
        var lastReportedBytes: Int64 = -1
        var continuation: CheckedContinuation<AnonymousHTTPFileResponse, Error>?
        var activeTask: URLSessionDataTask?
        var didFinish = false
    }

    private let initialURL: URL
    private let destinationURL: URL
    private let maxBytes: Int
    private let redirectDelegate: AnonymousHTTPRedirectDelegate
    private let onProgress: (@Sendable (Int64, Int64?) -> Void)?
    private let lock = NSLock()
    private var state = State()

    init(
        initialURL: URL,
        destinationURL: URL,
        maxBytes: Int,
        redirectDelegate: AnonymousHTTPRedirectDelegate,
        onProgress: (@Sendable (Int64, Int64?) -> Void)?
    ) {
        self.initialURL = initialURL
        self.destinationURL = destinationURL
        self.maxBytes = max(0, maxBytes)
        self.redirectDelegate = redirectDelegate
        self.onProgress = onProgress
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func closeAndRemoveFileLocked() {
        if let handle = state.fileHandle {
            try? handle.close()
            state.fileHandle = nil
        }
        if state.createdFile {
            try? FileManager.default.removeItem(at: destinationURL)
            state.createdFile = false
        }
    }

    func start(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> AnonymousHTTPFileResponse {
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        var completedNormally = false
        defer {
            if completedNormally {
                session.finishTasksAndInvalidate()
            } else {
                session.invalidateAndCancel()
            }
        }

        onProgress?(0, nil)
        let response = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let cancelledAlready: Bool = withLock {
                    if state.didFinish {
                        return true
                    }
                    state.continuation = cont
                    let task = session.dataTask(with: request)
                    state.activeTask = task
                    task.resume()
                    return false
                }
                if cancelledAlready {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let (taskToCancel, contToResume): (
                URLSessionDataTask?,
                CheckedContinuation<AnonymousHTTPFileResponse, Error>?
            ) = self.withLock {
                guard !self.state.didFinish else { return (nil, nil) }
                self.state.didFinish = true
                self.closeAndRemoveFileLocked()
                let task = self.state.activeTask
                self.state.activeTask = nil
                let cont = self.state.continuation
                self.state.continuation = nil
                return (task, cont)
            }
            taskToCancel?.cancel()
            contToResume?.resume(throwing: CancellationError())
        }
        completedNormally = true
        return response
    }

    private func finish(with result: Result<AnonymousHTTPFileResponse, Error>) {
        let cont: CheckedContinuation<AnonymousHTTPFileResponse, Error>? = withLock {
            guard !state.didFinish else { return nil }
            state.didFinish = true
            state.activeTask = nil
            if case .failure = result {
                closeAndRemoveFileLocked()
            } else if let handle = state.fileHandle {
                try? handle.close()
                state.fileHandle = nil
            }
            let c = state.continuation
            state.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDelegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: newRequest,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let redirectError = redirectDelegate.redirectFailure {
            completionHandler(.cancel)
            finish(with: .failure(redirectError))
            return
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.nonHTTPResponse))
            return
        }

        if (300 ... 399).contains(httpResponse.statusCode) {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.redirectRejectedByPolicy(
                httpResponse.url?.absoluteString ?? initialURL.absoluteString
            )))
            return
        }

        let expectedLength: Int64? = {
            if response.expectedContentLength > 0 {
                return response.expectedContentLength
            }
            if let header = httpResponse.value(forHTTPHeaderField: "Content-Length"),
               let parsed = Int64(header.trimmingCharacters(in: .whitespaces)),
               parsed > 0 {
                return parsed
            }
            return nil
        }()

        if let expectedLength, expectedLength > Int64(maxBytes) {
            completionHandler(.cancel)
            finish(with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: maxBytes)))
            return
        }

        enum OpenOutcome {
            case alreadyFinished
            case opened(shouldReportExpected: Bool)
            case failed(Error)
        }

        let openOutcome: OpenOutcome = withLock {
            guard !state.didFinish else { return .alreadyFinished }
            let fd = open(destinationURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else {
                let err = errno
                return .failed(POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO))
            }
            state.fileHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            state.createdFile = true
            state.httpResponse = httpResponse
            state.expectedLength = expectedLength
            if expectedLength != nil {
                state.lastReportedBytes = 0
                return .opened(shouldReportExpected: true)
            }
            return .opened(shouldReportExpected: false)
        }

        switch openOutcome {
        case .alreadyFinished:
            completionHandler(.cancel)
        case .failed(let error):
            completionHandler(.cancel)
            finish(with: .failure(error))
        case .opened(let shouldReportExpected):
            if shouldReportExpected {
                onProgress?(0, expectedLength)
            }
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        enum ChunkOutcome {
            case finished
            case exceeded
            case writeFailed(Error)
            case written(count: Int64, expected: Int64?)
        }

        let outcome: ChunkOutcome = withLock {
            guard !state.didFinish else { return .finished }
            if state.bytesWritten + Int64(data.count) > Int64(maxBytes) {
                return .exceeded
            }
            guard let handle = state.fileHandle else {
                return .writeFailed(CocoaError(.fileWriteUnknown))
            }
            do {
                try handle.write(contentsOf: data)
            } catch {
                return .writeFailed(error)
            }
            state.hasher.update(data: data)
            state.bytesWritten += Int64(data.count)
            state.lastReportedBytes = state.bytesWritten
            return .written(count: state.bytesWritten, expected: state.expectedLength)
        }

        switch outcome {
        case .finished:
            return
        case .exceeded:
            dataTask.cancel()
            finish(with: .failure(AnonymousHTTPTransportError.responseTooLarge(maxBytes: maxBytes)))
        case .writeFailed(let error):
            dataTask.cancel()
            finish(with: .failure(error))
        case .written(let count, let expected):
            onProgress?(count, expected)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let redirectError = redirectDelegate.redirectFailure {
            finish(with: .failure(redirectError))
            return
        }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                finish(with: .failure(CancellationError()))
            } else {
                finish(with: .failure(error))
            }
            return
        }

        enum CompletionSnapshot {
            case finished
            case missingResponse
            case closeFailed(Error)
            case ready(
                response: HTTPURLResponse,
                byteCount: Int64,
                sha256Hex: String,
                expected: Int64?,
                lastReported: Int64
            )
        }

        let snapshot: CompletionSnapshot = withLock {
            guard !state.didFinish else { return .finished }
            guard let httpResponse = state.httpResponse else {
                return .missingResponse
            }
            if let handle = state.fileHandle {
                do {
                    try handle.close()
                } catch {
                    state.fileHandle = nil
                    return .closeFailed(error)
                }
                state.fileHandle = nil
            }
            let digest = state.hasher.finalize()
            let sha256Hex = digest.map { String(format: "%02x", $0) }.joined()
            return .ready(
                response: httpResponse,
                byteCount: state.bytesWritten,
                sha256Hex: sha256Hex,
                expected: state.expectedLength,
                lastReported: state.lastReportedBytes
            )
        }

        switch snapshot {
        case .finished:
            return
        case .missingResponse:
            finish(with: .failure(AnonymousHTTPTransportError.nonHTTPResponse))
        case .closeFailed(let error):
            finish(with: .failure(error))
        case .ready(let httpResponse, let byteCount, let sha256Hex, let expected, let lastReported):
            if byteCount != lastReported || byteCount == 0 {
                onProgress?(byteCount, expected ?? byteCount)
            }
            finish(with: .success(AnonymousHTTPFileResponse(
                statusCode: httpResponse.statusCode,
                fileURL: destinationURL,
                byteCount: byteCount,
                sha256Hex: sha256Hex,
                contentType: httpResponse.value(forHTTPHeaderField: "Content-Type"),
                finalURL: httpResponse.url
            )))
        }
    }
}

extension AnonymousHTTPTransport {
    /// Shared, long-lived anonymous ephemeral `URLSession` used for default fetches
    /// (`sessionConfiguration == nil`) so consecutive requests reuse TCP/TLS connections.
    static let sharedPooledSession = AnonymousHTTPPooledSession(
        configuration: makeEphemeralConfiguration()
    )

    /// Performs a policy-validated, DNS-guarded, redirect-constrained, size-bounded chunked
    /// streaming anonymous HTTP fetch using `URLSessionDataDelegate`.
    ///
    /// When `sessionConfiguration` is `nil`, executes on `sharedPooledSession` to reuse
    /// ephemeral TCP/TLS connections across requests while isolating per-task state. When a
    /// custom `sessionConfiguration` is supplied (such as test `URLProtocol` stubs), uses an
    /// isolated per-request `URLSession` that is invalidated upon completion.
    public static func fetch(
        request: URLRequest,
        maxBytes: Int,
        allowLocalhostDevelopment: Bool = false,
        maxRedirectHops: Int = defaultMaxRedirectHops,
        dnsResolver: @escaping HostIPAddressResolver = systemResolveIPAddresses,
        sessionConfiguration: URLSessionConfiguration? = nil,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> AnonymousHTTPResponse {
        if let sessionConfiguration {
            guard let url = request.url,
                  DIDDocumentPDSResolver.validateFetchURL(
                      url,
                      allowLocalhostDevelopment: allowLocalhostDevelopment
                  )
            else {
                throw AnonymousHTTPTransportError.urlRejectedByPolicy(
                    request.url?.absoluteString ?? "missing URL"
                )
            }

            try await validateResolvedHostIPs(
                for: url,
                allowLocalhostDevelopment: allowLocalhostDevelopment,
                dnsResolver: dnsResolver
            )
            try Task.checkCancellation()

            let sanitizedRequest = sanitizedAnonymousRequest(request)
            let redirectDelegate = AnonymousHTTPRedirectDelegate(
                allowLocalhostDevelopment: allowLocalhostDevelopment,
                maxRedirectHops: maxRedirectHops,
                dnsResolver: dnsResolver
            )
            let dataSession = AnonymousHTTPDataSession(
                initialURL: url,
                maxBytes: maxBytes,
                redirectDelegate: redirectDelegate,
                onProgress: onProgress
            )
            return try await dataSession.start(
                request: sanitizedRequest,
                configuration: sessionConfiguration
            )
        }

        return try await fetch(
            request: request,
            maxBytes: maxBytes,
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            maxRedirectHops: maxRedirectHops,
            dnsResolver: dnsResolver,
            pooledSession: sharedPooledSession,
            onProgress: onProgress
        )
    }

    static func fetch(
        request: URLRequest,
        maxBytes: Int,
        allowLocalhostDevelopment: Bool = false,
        maxRedirectHops: Int = defaultMaxRedirectHops,
        dnsResolver: @escaping HostIPAddressResolver = systemResolveIPAddresses,
        pooledSession: AnonymousHTTPPooledSession,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> AnonymousHTTPResponse {
        guard let url = request.url,
              DIDDocumentPDSResolver.validateFetchURL(
                  url,
                  allowLocalhostDevelopment: allowLocalhostDevelopment
              )
        else {
            throw AnonymousHTTPTransportError.urlRejectedByPolicy(
                request.url?.absoluteString ?? "missing URL"
            )
        }

        try await validateResolvedHostIPs(
            for: url,
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            dnsResolver: dnsResolver
        )
        try Task.checkCancellation()

        let sanitizedRequest = sanitizedAnonymousRequest(request)
        let redirectDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            maxRedirectHops: maxRedirectHops,
            dnsResolver: dnsResolver
        )
        return try await pooledSession.start(
            request: sanitizedRequest,
            initialURL: url,
            maxBytes: maxBytes,
            redirectDelegate: redirectDelegate,
            onProgress: onProgress
        )
    }

    /// Performs a policy-validated, DNS-guarded, redirect-constrained, size-bounded anonymous
    /// HTTP download that streams incoming chunks directly to `destinationURL` on disk while
    /// computing the SHA-256 digest incrementally. Automatically removes any partial file it
    /// created at `destinationURL` on cancellation, size-limit errors, or transport/write failures
    /// without removing a pre-existing file.
    public static func downloadToFile(
        request: URLRequest,
        destinationURL: URL,
        maxBytes: Int,
        allowLocalhostDevelopment: Bool = false,
        maxRedirectHops: Int = defaultMaxRedirectHops,
        dnsResolver: @escaping HostIPAddressResolver = systemResolveIPAddresses,
        sessionConfiguration: URLSessionConfiguration? = nil,
        onProgress: (@Sendable (Int64, Int64?) -> Void)? = nil
    ) async throws -> AnonymousHTTPFileResponse {
        guard destinationURL.isFileURL else {
            throw AnonymousHTTPTransportError.urlRejectedByPolicy(destinationURL.absoluteString)
        }
        guard let url = request.url,
              DIDDocumentPDSResolver.validateFetchURL(
                  url,
                  allowLocalhostDevelopment: allowLocalhostDevelopment
              )
        else {
            throw AnonymousHTTPTransportError.urlRejectedByPolicy(
                request.url?.absoluteString ?? "missing URL"
            )
        }

        try await validateResolvedHostIPs(
            for: url,
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            dnsResolver: dnsResolver
        )
        try Task.checkCancellation()

        let sanitizedRequest = sanitizedAnonymousRequest(request)
        let configuration = sessionConfiguration ?? makeEphemeralConfiguration()
        let redirectDelegate = AnonymousHTTPRedirectDelegate(
            allowLocalhostDevelopment: allowLocalhostDevelopment,
            maxRedirectHops: maxRedirectHops,
            dnsResolver: dnsResolver
        )
        let fileSession = AnonymousHTTPFileSession(
            initialURL: url,
            destinationURL: destinationURL,
            maxBytes: maxBytes,
            redirectDelegate: redirectDelegate,
            onProgress: onProgress
        )
        return try await fileSession.start(
            request: sanitizedRequest,
            configuration: configuration
        )
    }
}
