import Foundation
import Petrel

/// Lightweight shared pool of anonymous `ATProtoClient` instances keyed by canonical PDS
/// origin URL, bounded with LRU eviction plus a dedicated client slot for default handle
/// resolution (`ATProtoClient.defaultBaseURL`).
///
/// Security invariant: Clients created by this pool are strictly unauthenticated (`.none` auth
/// mode) and never share sessions, cookies, or OAuth/DPoP credentials with authenticated accounts.
public actor PublicATProtoClientPool {
    public typealias ClientFactory = @Sendable (URL) async -> ATProtoClient

    /// Default maximum number of cached PDS origin clients before LRU eviction.
    public static let defaultMaxOrigins: Int = 16

    /// Shared pool used by `PublicRepositoryService.Operations.live` and
    /// `PublicBlobService.Operations.live`.
    public static let shared = PublicATProtoClientPool()

    private struct Entry {
        let client: ATProtoClient
        var lastAccessedSequence: UInt64
    }

    private let maxOrigins: Int
    private let allowLocalhostDevelopment: Bool
    private let makeClient: ClientFactory
    private var defaultHandleClient: ATProtoClient?
    private var inFlightDefaultHandleTask: Task<ATProtoClient, Never>?
    private var entries: [URL: Entry] = [:]
    private var inFlightOriginTasks: [URL: Task<ATProtoClient, Never>] = [:]
    private var accessSequence: UInt64 = 0
    private var poolGeneration: UInt64 = 0

    var cachedOriginCount: Int {
        entries.count
    }

    public init(
        maxOrigins: Int = PublicATProtoClientPool.defaultMaxOrigins,
        allowLocalhostDevelopment: Bool = false,
        makeClient: @escaping ClientFactory = { baseURL in
            await ATProtoClient(baseURL: baseURL)
        }
    ) {
        self.maxOrigins = max(1, maxOrigins)
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.makeClient = makeClient
    }

    /// Canonicalizes a PDS origin URL (lowercase scheme/host, default port stripped, no
    /// trailing slash/path/query/fragment) so equivalent URLs map to the same pooled client.
    public static func canonicalOriginKey(
        for url: URL,
        allowLocalhostDevelopment: Bool = false
    ) -> URL {
        if let canonical = try? DIDDocumentPDSResolver.canonicalPDSOrigin(
            from: url,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        ) {
            return canonical
        }

        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return url
        }

        components.scheme = scheme
        components.host = host
        if (scheme == "https" && components.port == 443) || (scheme == "http" && components.port == 80) {
            components.port = nil
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    /// Returns the pooled anonymous `ATProtoClient` for default handle resolution
    /// (`ATProtoClient.defaultBaseURL`).
    public func defaultHandleResolutionClient() async -> ATProtoClient {
        if let defaultHandleClient {
            return defaultHandleClient
        }
        if let existingTask = inFlightDefaultHandleTask {
            return await existingTask.value
        }

        let generation = poolGeneration
        let baseURL = ATProtoClient.defaultBaseURL
        let factory = makeClient
        let task = Task<ATProtoClient, Never> {
            await factory(baseURL)
        }
        inFlightDefaultHandleTask = task
        defer {
            if inFlightDefaultHandleTask == task {
                inFlightDefaultHandleTask = nil
            }
        }

        let client = await task.value
        if poolGeneration == generation && inFlightDefaultHandleTask == task {
            defaultHandleClient = client
        }
        return client
    }

    /// Returns a pooled anonymous `ATProtoClient` for the canonical origin of `baseURL`,
    /// creating one on demand and evicting the least-recently-used origin when the pool
    /// exceeds `maxOrigins`.
    public func client(for baseURL: URL) async -> ATProtoClient {
        let key = Self.canonicalOriginKey(
            for: baseURL,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )

        if var entry = entries[key] {
            accessSequence &+= 1
            entry.lastAccessedSequence = accessSequence
            entries[key] = entry
            return entry.client
        }

        if let existingTask = inFlightOriginTasks[key] {
            return await existingTask.value
        }

        let generation = poolGeneration
        let factory = makeClient
        let task = Task<ATProtoClient, Never> {
            await factory(key)
        }
        inFlightOriginTasks[key] = task
        defer {
            if inFlightOriginTasks[key] == task {
                inFlightOriginTasks.removeValue(forKey: key)
            }
        }

        let client = await task.value
        if poolGeneration == generation && inFlightOriginTasks[key] == task {
            accessSequence &+= 1
            entries[key] = Entry(client: client, lastAccessedSequence: accessSequence)
            evictIfNeeded()
        }
        return client
    }

    func containsOrigin(_ url: URL) -> Bool {
        let key = Self.canonicalOriginKey(
            for: url,
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
        return entries[key] != nil
    }

    public func clear() {
        poolGeneration &+= 1
        defaultHandleClient = nil
        inFlightDefaultHandleTask = nil
        entries.removeAll()
        inFlightOriginTasks.removeAll()
    }

    private func evictIfNeeded() {
        while entries.count > maxOrigins {
            guard let oldestKey = entries.min(by: {
                $0.value.lastAccessedSequence < $1.value.lastAccessedSequence
            })?.key else {
                break
            }
            entries.removeValue(forKey: oldestKey)
        }
    }
}
