import Foundation
import Petrel

// MARK: - Share Deep Links

/// Builds and parses clickable `blue.catbird.atprotodrive` share deep links
/// that route directly to a shared Space in Shared with Me.
public enum DriveShareLink: Sendable {
    public static let scheme = DriveOAuthConfiguration.callbackScheme
    public static let host = "share"
    public static let uriQueryName = "uri"

    /// Returns a clickable deep link URL for an ATProtoDrive shared copy (`blue.catbird.drive.share`).
    public static func url(for ref: SpaceRef) -> URL? {
        guard ref.spaceType == SpaceDriveStorage.shareType else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = [URLQueryItem(name: uriQueryName, value: ref.uriString())]
        return components.url
    }

    /// Parses a `blue.catbird.atprotodrive` share deep link into a validated share `SpaceRef`.
    /// Rejects OAuth callback URLs, wrong schemes, and non-share Space types.
    public static func parse(_ url: URL) -> SpaceRef? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let urlScheme = components.scheme,
              urlScheme.caseInsensitiveCompare(scheme) == .orderedSame
        else {
            return nil
        }

        let lowerHost = (components.host ?? "").lowercased()
        let path = components.path

        // Never intercept OAuth callbacks (`blue.catbird.atprotodrive:/callback?...`).
        if lowerHost.isEmpty && path == DriveOAuthConfiguration.callbackPath {
            return nil
        }

        let isShareRoute = (lowerHost == host) || (lowerHost.isEmpty && path.lowercased() == "/\(host)")
        guard isShareRoute else { return nil }

        if let rawURI = components.queryItems?.first(where: { $0.name == uriQueryName })?.value {
            let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let ref = try? SpaceRef(uriString: LegacySpaceURI.normalized(trimmed)),
                  ref.spaceType == SpaceDriveStorage.shareType
            else {
                return nil
            }
            return ref
        }

        // Support clean path form `blue.catbird.atprotodrive://share/<spaceDID>/<skey>`.
        if lowerHost == host {
            let segments = path.split(separator: "/").map(String.init)
            if segments.count == 2,
               DID.isValidDID(segments[0]),
               !segments[1].isEmpty,
               let ref = try? SpaceRef(spaceDID: segments[0], spaceType: SpaceDriveStorage.shareType, skey: segments[1]) {
                return ref
            }
        }

        return nil
    }

    /// Accepts either a `blue.catbird.atprotodrive://share?...` deep link or a raw
    /// `at:space/...` (or legacy `at://.../space/...`) share Space URI.
    public static func parseAddressOrLink(_ input: String) -> SpaceRef? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), let fromLink = parse(url) {
            return fromLink
        }
        guard let ref = try? SpaceRef(uriString: LegacySpaceURI.normalized(trimmed)),
              ref.spaceType == SpaceDriveStorage.shareType
        else {
            return nil
        }
        return ref
    }
}

// MARK: - DID -> Handle Resolution

/// Resolves ATProto DIDs to declared handles with an in-memory cache.
public actor DriveHandleResolver {
    public static let shared = DriveHandleResolver()

    public typealias Lookup = @Sendable (_ did: String) async throws -> String?

    private let lookup: Lookup
    private var cache: [String: String] = [:]

    public init(lookup: Lookup? = nil) {
        self.lookup = lookup ?? { did in
            let resolver = DIDDocumentPDSResolver()
            let identity = try await resolver.resolvePDS(for: did)
            return identity.declaredHandle
        }
    }

    public func cachedHandle(for did: String) -> String? {
        cache[did]
    }

    public func seed(did: String, handle: String) {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cache[did] = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
    }

    public func resolveHandle(for did: String, forceRefresh: Bool = false) async -> String? {
        if !forceRefresh, let cached = cache[did] {
            return cached
        }
        guard DID.isValidDID(did) else { return nil }
        do {
            if let handle = try await lookup(did) {
                let normalized = handle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !normalized.isEmpty {
                    let clean = normalized.hasPrefix("@") ? String(normalized.dropFirst()) : normalized
                    cache[did] = clean
                    return clean
                }
            }
        } catch {
            // Best-effort resolution; callers fall back to displaying the DID.
        }
        return cache[did]
    }

    public func resolveHandles(for dids: [String], forceRefresh: Bool = false) async -> [String: String] {
        let unique = Array(Set(dids))
        var results: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for did in unique {
                group.addTask {
                    let handle = await self.resolveHandle(for: did, forceRefresh: forceRefresh)
                    return (did, handle)
                }
            }
            for await (did, handle) in group {
                if let handle {
                    results[did] = handle
                }
            }
        }
        return results
    }
}

// MARK: - Recent Contacts & Recipient Autocomplete

public struct DriveShareContact: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let did: String
    public let handle: String?
    public let displayName: String?
    public let lastUsedAt: Date

    public var id: String { did }

    public var preferredIdentifier: String {
        if let handle, !handle.isEmpty {
            return handle
        }
        return did
    }

    public init(did: String, handle: String? = nil, displayName: String? = nil, lastUsedAt: Date = Date()) {
        self.did = did
        self.handle = handle
        self.displayName = displayName
        self.lastUsedAt = lastUsedAt
    }
}

public enum DriveRecentContactsStore {
    public static let maxStoredContacts = 50

    public static func storageKey(for accountDID: String) -> String {
        "blue.catbird.atprotodrive.recentShareContacts.\(accountDID)"
    }

    public static func load(for accountDID: String, userDefaults: UserDefaults = .standard) -> [DriveShareContact] {
        guard let data = userDefaults.data(forKey: storageKey(for: accountDID)),
              let decoded = try? JSONDecoder().decode([DriveShareContact].self, from: data)
        else {
            return []
        }
        return decoded.sorted { $0.lastUsedAt > $1.lastUsedAt }
    }

    public static func record(
        _ contacts: [DriveShareContact],
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        guard !contacts.isEmpty else { return }
        var byDID: [String: DriveShareContact] = [:]
        for existing in load(for: accountDID, userDefaults: userDefaults) {
            byDID[existing.did] = existing
        }
        for incoming in contacts where DID.isValidDID(incoming.did) && incoming.did != accountDID {
            let prior = byDID[incoming.did]
            let handle = (incoming.handle?.isEmpty == false ? incoming.handle : nil) ?? prior?.handle
            let displayName = (incoming.displayName?.isEmpty == false ? incoming.displayName : nil) ?? prior?.displayName
            byDID[incoming.did] = DriveShareContact(
                did: incoming.did,
                handle: handle,
                displayName: displayName,
                lastUsedAt: max(incoming.lastUsedAt, prior?.lastUsedAt ?? .distantPast)
            )
        }
        let sorted = Array(byDID.values.sorted { $0.lastUsedAt > $1.lastUsedAt }.prefix(maxStoredContacts))
        if let encoded = try? JSONEncoder().encode(sorted) {
            userDefaults.set(encoded, forKey: storageKey(for: accountDID))
        }
    }

    static func record(
        readers: [DriveReaders.Person],
        for accountDID: String,
        now: Date = Date(),
        userDefaults: UserDefaults = .standard
    ) {
        let contacts = readers.map { person in
            let cleaned = person.entered.hasPrefix("@") ? String(person.entered.dropFirst()) : person.entered
            let handle = cleaned.hasPrefix("did:") ? nil : cleaned
            return DriveShareContact(did: person.did, handle: handle, displayName: nil, lastUsedAt: now)
        }
        record(contacts, for: accountDID, userDefaults: userDefaults)
    }

    public static func matching(
        query: String,
        for accountDID: String,
        excluding excludedDIDs: Set<String> = [],
        excludingIdentifiers: Set<String> = [],
        limit: Int = 5,
        userDefaults: UserDefaults = .standard
    ) -> [DriveShareContact] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedQuery = (trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed).lowercased()
        let contacts = load(for: accountDID, userDefaults: userDefaults)
        return contacts.filter { contact in
            guard contact.did != accountDID, !excludedDIDs.contains(contact.did) else { return false }
            let identifierLower = contact.preferredIdentifier.lowercased()
            if excludedIdentifiers.contains(identifierLower) || excludedIdentifiers.contains(contact.did.lowercased()) {
                return false
            }
            guard !normalizedQuery.isEmpty else { return true }
            if contact.did.lowercased().contains(normalizedQuery) { return true }
            if let handle = contact.handle, handle.lowercased().contains(normalizedQuery) { return true }
            if let displayName = contact.displayName, displayName.lowercased().contains(normalizedQuery) { return true }
            return false
        }.prefix(limit).map { $0 }
    }
}

public struct DriveRecipientSuggestion: Identifiable, Equatable, Hashable, Sendable {
    public enum Source: Equatable, Hashable, Sendable {
        case recent
        case network
    }

    public let did: String
    public let handle: String?
    public let displayName: String?
    public let source: Source

    public var id: String { did }

    public var insertionText: String {
        if let handle, !handle.isEmpty { return handle }
        return did
    }

    public var primaryLabel: String {
        if let handle, !handle.isEmpty { return "@\(handle)" }
        return did
    }

    public init(did: String, handle: String? = nil, displayName: String? = nil, source: Source) {
        self.did = did
        self.handle = handle
        self.displayName = displayName
        self.source = source
    }
}

public enum DriveRecipientAutocomplete {
    public typealias RemoteSearch = @Sendable (_ query: String, _ limit: Int) async throws -> [DriveRecipientSuggestion]

    private struct TypeaheadResponse: Decodable {
        struct Actor: Decodable {
            let did: String
            let handle: String
            let displayName: String?
        }
        let actors: [Actor]
    }

    /// Returns the active fragment after the last comma (trimmed, without leading `@`)
    /// and the set of already-entered tokens preceding it.
    public static func activeQuery(in input: String) -> (query: String, committedTokens: Set<String>) {
        let parts = input.split(separator: ",", omittingEmptySubsequences: false)
        guard let last = parts.last else { return ("", []) }
        let committed = Set(parts.dropLast().compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let clean = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
            return clean.isEmpty ? nil : clean.lowercased()
        })
        let trimmedLast = last.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = trimmedLast.hasPrefix("@") ? String(trimmedLast.dropFirst()) : trimmedLast
        return (query, committed)
    }

    /// Replaces the trailing token after the last comma with the selected suggestion.
    public static func applying(_ suggestion: DriveRecipientSuggestion, to input: String) -> String {
        if let commaIndex = input.lastIndex(of: ",") {
            let prefix = input[...commaIndex]
            return "\(prefix) \(suggestion.insertionText), "
        }
        return "\(suggestion.insertionText), "
    }

    /// Combines local recent contacts and remote ATProto typeahead matches,
    /// preserving recent contacts first and deduplicating by DID.
    public static func mergeSuggestions(
        recent: [DriveShareContact],
        remote: [DriveRecipientSuggestion],
        ownerDID: String,
        excludedDIDs: Set<String> = [],
        committedTokens: Set<String> = [],
        limit: Int = 8
    ) -> [DriveRecipientSuggestion] {
        var result: [DriveRecipientSuggestion] = []
        var seenDIDs: Set<String> = [ownerDID]
        seenDIDs.formUnion(excludedDIDs)

        func isCommitted(did: String, handle: String?) -> Bool {
            if committedTokens.contains(did.lowercased()) { return true }
            if let handle, committedTokens.contains(handle.lowercased()) { return true }
            return false
        }

        for contact in recent {
            guard result.count < limit else { break }
            guard !seenDIDs.contains(contact.did), !isCommitted(did: contact.did, handle: contact.handle) else { continue }
            seenDIDs.insert(contact.did)
            result.append(DriveRecipientSuggestion(
                did: contact.did,
                handle: contact.handle,
                displayName: contact.displayName,
                source: .recent
            ))
        }

        for candidate in remote {
            guard result.count < limit else { break }
            guard DID.isValidDID(candidate.did),
                  !seenDIDs.contains(candidate.did),
                  !isCommitted(did: candidate.did, handle: candidate.handle)
            else { continue }
            seenDIDs.insert(candidate.did)
            result.append(candidate)
        }

        return result
    }

    /// Searches ATProto public AppView `app.bsky.actor.searchActorsTypeahead` for handles matching `query`.
    public static func searchATProtoTypeahead(query: String, limit: Int = 8) async throws -> [DriveRecipientSuggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !trimmed.hasPrefix("did:") else { return [] }
        guard var components = URLComponents(string: "https://public.api.bsky.app/xrpc/app.bsky.actor.searchActorsTypeahead") else {
            return []
        }
        components.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "limit", value: String(max(1, min(limit, 20)))),
        ]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.timeoutInterval = 8

        let response = try await AnonymousHTTPTransport.fetch(
            request: request,
            maxBytes: 256 * 1024,
            allowLocalhostDevelopment: false
        )
        guard (200...299).contains(response.statusCode) else { return [] }
        let decoded = try JSONDecoder().decode(TypeaheadResponse.self, from: response.data)
        return decoded.actors.compactMap { actor in
            guard DID.isValidDID(actor.did) else { return nil }
            return DriveRecipientSuggestion(
                did: actor.did,
                handle: actor.handle,
                displayName: actor.displayName,
                source: .network
            )
        }
    }

    /// Produces combined autocomplete suggestions from recent contacts, ATProto typeahead,
    /// and (when the query looks like a domain handle) direct handle resolution fallback.
    public static func suggest(
        for input: String,
        accountDID: String,
        excludedDIDs: Set<String> = [],
        limit: Int = 8,
        userDefaults: UserDefaults = .standard,
        remoteSearch: RemoteSearch = searchATProtoTypeahead,
        resolveHandle: (@Sendable (String) async throws -> String)? = nil
    ) async -> [DriveRecipientSuggestion] {
        let (query, committed) = activeQuery(in: input)
        let recent = DriveRecentContactsStore.matching(
            query: query,
            for: accountDID,
            excluding: excludedDIDs,
            excludingIdentifiers: committed,
            limit: limit,
            userDefaults: userDefaults
        )

        guard query.count >= 2 else {
            return mergeSuggestions(
                recent: recent,
                remote: [],
                ownerDID: accountDID,
                excludedDIDs: excludedDIDs,
                committedTokens: committed,
                limit: limit
            )
        }

        var remote: [DriveRecipientSuggestion] = []
        if !Task.isCancelled {
            if let found = try? await remoteSearch(query, limit) {
                remote.append(contentsOf: found)
            }
        }

        // If the query looks like a full domain handle and wasn't returned by typeahead,
        // offer a direct handle resolution suggestion.
        if !Task.isCancelled,
           query.contains("."),
           !query.hasPrefix("did:"),
           !remote.contains(where: { $0.handle?.lowercased() == query.lowercased() }),
           let resolveHandle,
           let resolvedDID = try? await resolveHandle(query),
           DID.isValidDID(resolvedDID) {
            remote.append(DriveRecipientSuggestion(
                did: resolvedDID,
                handle: query,
                displayName: nil,
                source: .network
            ))
        }

        return mergeSuggestions(
            recent: recent,
            remote: remote,
            ownerDID: accountDID,
            excludedDIDs: excludedDIDs,
            committedTokens: committed,
            limit: limit
        )
    }
}

// MARK: - Synced Share Bookmarks (Personal Space + Local Cache Fallback)

/// Syncs saved incoming `blue.catbird.drive.share` bookmarks in the user's personal Space
/// (`blue.catbird.drive.bookmarks` / `self`), keeping `UserDefaults` as an offline cache.
public struct DriveShareBookmarkStore: Sendable {
    public static let collection = "blue.catbird.drive.bookmarks"
    public static let recordKey = "self"
    public static let fallbackSpaceType = "blue.catbird.drive.bookmarks"
    public static let formatVersion = 1

    public struct Transport: Sendable {
        public let getSpace: @Sendable (_ space: SpaceRef) async throws -> ComAtprotoSpaceGetSpace.Output?
        public let createPersonalSpace: @Sendable (_ space: SpaceRef) async throws -> Void
        public let getRecord: @Sendable (_ space: SpaceRef, _ collection: String, _ rkey: String) async throws -> ATProtocolUnknown?
        public let putRecord: @Sendable (_ space: SpaceRef, _ collection: String, _ rkey: String, _ record: ATProtocolUnknown) async throws -> Void

        public init(
            getSpace: @escaping @Sendable (_ space: SpaceRef) async throws -> ComAtprotoSpaceGetSpace.Output?,
            createPersonalSpace: @escaping @Sendable (_ space: SpaceRef) async throws -> Void,
            getRecord: @escaping @Sendable (_ space: SpaceRef, _ collection: String, _ rkey: String) async throws -> ATProtocolUnknown?,
            putRecord: @escaping @Sendable (_ space: SpaceRef, _ collection: String, _ rkey: String, _ record: ATProtocolUnknown) async throws -> Void
        ) {
            self.getSpace = getSpace
            self.createPersonalSpace = createPersonalSpace
            self.getRecord = getRecord
            self.putRecord = putRecord
        }
    }

    public let accountDID: String
    private let transport: Transport

    public init(accountDID: String, transport: Transport) {
        self.accountDID = accountDID
        self.transport = transport
    }

    public static func live(account: AccountStore.Account) -> Self {
        let did = account.id
        let client = account.client
        return Self(
            accountDID: did,
            transport: Transport(
                getSpace: { space in
                    do {
                        let (status, output) = try await client.com.atproto.space.getSpace(input: .init(space: space))
                        guard (200...299).contains(status), let output else { return nil }
                        return output
                    } catch let typed as ATProtoError<ComAtprotoSpaceGetSpace.Error> where typed.error == .spaceNotFound {
                        return nil
                    } catch let xrpc as ATProtoXRPCError where xrpc.error == "SpaceNotFound" {
                        return nil
                    }
                },
                createPersonalSpace: { space in
                    let input = try SpaceDetailModel.makeCreateSpaceInput(
                        spaceType: space.spaceType,
                        skey: space.skey,
                        policy: .personal
                    )
                    let (status, _) = try await client.com.atproto.space.createSpace(input: input)
                    guard (200...299).contains(status) else {
                        throw ATProtoXRPCError(error: "CreateSpaceFailed", message: "HTTP \(status)", statusCode: status)
                    }
                },
                getRecord: { space, collection, rkey in
                    do {
                        let params = try ComAtprotoSpaceGetRecord.Parameters(
                            space: space,
                            repo: DID(didString: did),
                            collection: NSID(nsidString: collection),
                            rkey: RecordKey(keyString: rkey)
                        )
                        let (status, output) = try await client.com.atproto.space.getRecord(input: params)
                        guard (200...299).contains(status), let output else { return nil }
                        return output.value
                    } catch let error as any DriveV3ServerError
                        where ["RecordNotFound", "RepoNotFound", "SpaceNotFound"].contains(error.name) {
                        return nil
                    }
                },
                putRecord: { space, collection, rkey, record in
                    let input = try ComAtprotoSpacePutRecord.Input(
                        space: space,
                        repo: DID(didString: did),
                        collection: NSID(nsidString: collection),
                        rkey: RecordKey(keyString: rkey),
                        validate: false,
                        record: record
                    )
                    let (status, _) = try await client.com.atproto.space.putRecord(input: input)
                    guard (200...299).contains(status) else {
                        throw ATProtoXRPCError(error: "PutRecordFailed", message: "HTTP \(status)", statusCode: status)
                    }
                }
            )
        )
    }

    public static func candidatePersonalSpaces(for did: String) throws -> [SpaceRef] {
        [
            try DriveLocator.v3Space(did),
            try DriveLocator.currentSpace(did),
            try SpaceRef(spaceDID: did, spaceType: fallbackSpaceType, skey: recordKey),
        ]
    }

    public static func isShareURI(_ uri: String) -> Bool {
        guard let ref = try? SpaceRef(uriString: LegacySpaceURI.normalized(uri)) else { return false }
        return ref.spaceType == SpaceDriveStorage.shareType
    }

    public static func encodeRecord(uris: [String], updatedAt: Date = Date()) -> ATProtocolUnknown {
        let normalized = canonicalShareURIs(uris)
        let timestamp = Date.ISO8601FormatStyle().format(updatedAt)
        return ATProtocolUnknown(data: .object([
            "$type": .string(collection),
            "version": .integer(formatVersion),
            "uris": .array(normalized.map { .string($0) }),
            "updatedAt": .string(timestamp),
        ]))
    }

    public static func decodeRecord(_ record: ATProtocolUnknown) throws -> [String] {
        guard case .object(let fields) = try record.toData(),
              fields["$type"]?.stringValue == collection,
              case .array(let rawURIs) = fields["uris"]
        else {
            throw DriveError.invalidData
        }
        let strings = rawURIs.compactMap(\.stringValue)
        return canonicalShareURIs(strings)
    }

    /// Deduplicates and normalizes valid `blue.catbird.drive.share` URIs while preserving order.
    public static func canonicalShareURIs(_ uris: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for raw in uris {
            let normalized = LegacySpaceURI.normalized(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            guard let ref = try? SpaceRef(uriString: normalized),
                  ref.spaceType == SpaceDriveStorage.shareType
            else { continue }
            let canonical = ref.uriString()
            if seen.insert(canonical).inserted {
                result.append(canonical)
            }
        }
        return result
    }

    /// Merges remote share bookmarks with local custom Space URIs.
    /// Non-share custom Spaces (used by `SpacesBrowserView`) are always preserved.
    /// When `remoteShareURIs` is `nil` (no remote record yet or unreachable), local share URIs are preserved.
    public static func merge(localCustomURIs: [String], remoteShareURIs: [String]?) -> [String] {
        guard let remoteShareURIs else { return localCustomURIs }
        let nonShareLocal = localCustomURIs.filter { !isShareURI($0) }
        var merged = nonShareLocal
        var seen = Set(nonShareLocal)
        for uri in canonicalShareURIs(remoteShareURIs) where seen.insert(uri).inserted {
            merged.append(uri)
        }
        return merged
    }

    /// Locates the first existing personal Space (with verified `.personal` policy).
    /// When `createIfMissing` is true and no personal Space exists yet, creates the fallback
    /// personal bookmarks Space (`blue.catbird.drive.bookmarks/self`) with `.personal` policy.
    private func resolvePersonalSpace(createIfMissing: Bool) async throws -> SpaceRef? {
        let candidates = try Self.candidatePersonalSpaces(for: accountDID)
        for candidate in candidates {
            if let output = try await transport.getSpace(candidate) {
                guard output.space == candidate, case .comAtprotoPersonalspacePolicy = output.policy else {
                    continue
                }
                return candidate
            }
        }
        guard createIfMissing, let fallback = candidates.last else { return nil }
        try await transport.createPersonalSpace(fallback)
        guard let verified = try await transport.getSpace(fallback),
              verified.space == fallback,
              case .comAtprotoPersonalspacePolicy = verified.policy
        else {
            throw DriveError.wrongPolicy
        }
        return fallback
    }

    /// Reads the synced share bookmark list from the user's personal Space.
    /// Returns `nil` when no bookmark record has been written yet.
    public func fetchShareURIs() async throws -> [String]? {
        guard let space = try await resolvePersonalSpace(createIfMissing: false) else { return nil }
        guard let record = try await transport.getRecord(space, Self.collection, Self.recordKey) else { return nil }
        return try Self.decodeRecord(record)
    }

    /// Writes the full list of saved share bookmark URIs to the user's personal Space.
    public func saveShareURIs(_ uris: [String], updatedAt: Date = Date()) async throws {
        guard let space = try await resolvePersonalSpace(createIfMissing: true) else {
            throw DriveError.notConfigured
        }
        let record = Self.encodeRecord(uris: uris, updatedAt: updatedAt)
        try await transport.putRecord(space, Self.collection, Self.recordKey, record)
    }
}
