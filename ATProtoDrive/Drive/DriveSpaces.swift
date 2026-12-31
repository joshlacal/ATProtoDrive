import Foundation
import Petrel

/// No public repository requests or ambient active-account fallback are used by Drive.
struct DriveSpaces: Sendable {
    let account: AccountStore.Account

    private func checkAccount() async throws {
        try Task.checkCancellation()
        let (did, _, _) = await account.client.getActiveAccountInfo()
        guard did == account.id else { throw DriveError.accountChanged }
    }

    func personal() throws -> SpaceDriveStorage {
        try storage(for: DriveLocator.currentSpace(account.id),
                    access: .personal, vaultStore: KeychainDriveVaultKeyStore())
    }

    /// Makes the Space for a new storage v3 drive, then the drive in it.
    func createPersonal(_ drive: DriveV3Storage, recoveryCode: String) async throws {
        let ref = try DriveLocator.v3Space(account.id)
        guard drive.spaceURI == ref.uriString() else { throw DriveError.accountChanged }
        let creation = DriveCreation(
            locator: .live(client: account.client, did: account.id),
            canUpload: { await account.canUpload() },
            createSpace: { _ = try await create(type: ref.spaceType, key: ref.skey, policy: .personal) }
        )
        try await creation.create(drive, recoveryCode: recoveryCode)
    }

    func openShare(_ address: String) throws -> SpaceDriveStorage {
        let ref = try SpaceRef(uriString: address.trimmingCharacters(in: .whitespacesAndNewlines))
        guard ref.spaceType == SpaceDriveStorage.shareType else { throw DriveError.wrongPolicy }
        return try storage(for: ref, access: .reader)
    }

    func resolveReaders(_ input: String) async throws -> DriveReaders {
        try await checkAccount()
        return try await DriveReaders.resolve(input, owner: account.id) { handle in
            try await checkAccount()
            return try await account.client.resolveHandleToDID(handle: handle)
        }
    }

    func resolveReadersDetailed(_ input: String, existingDIDs: Set<String> = []) async throws -> DriveReaderResolution {
        try await checkAccount()
        return try await DriveReaders.resolveDetailed(input, owner: account.id, existingDIDs: existingDIDs) { handle in
            try await checkAccount()
            return try await account.client.resolveHandleToDID(handle: handle)
        }
    }

    func shareSummary(for ref: SpaceRef) async throws -> DriveShareSummary {
        let storage = try openShare(ref.uriString())
        let catalog = try await storage.load()
        return DriveShareSummary(catalog: catalog, fallbackKey: ref.skey)
    }

    func addReaders(_ readers: DriveReaders, to ref: SpaceRef) async throws -> [SpaceMemberEntry] {
        let access = try access(to: ref)
        return try await access.addReaders(readers) { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.putMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        }
    }

    /// Permanently deletes an owned outgoing shared copy (`blue.catbird.drive.share`).
    /// Strictly refuses personal Drive Spaces, Team Drives, encrypted shared folders, and foreign Spaces.
    func deleteShare(_ ref: SpaceRef) async throws {
        try await checkAccount()
        try await DriveShareAccess.deleteShare(ref: ref, owner: account.id) { input in
            try await checkAccount()
            return try await account.client.com.atproto.space.deleteSpace(input: input)
        }
    }

    /// Publish the selected current versions to an empty restricted Space,
    /// confirm the catalog, and only then grant the reviewed recipients access.
    func share(selection: Set<UUID>, catalog: DriveCatalog, from source: any DriveStorage,
               with readers: DriveReaders, progress: @escaping DriveProgress = { _, _ in }) async throws -> SpaceRef {
        guard readers.owner == account.id else { throw DriveError.accountChanged }
        let subset = try catalog.projection(of: selection)
        let ref = try await create(type: SpaceDriveStorage.shareType, key: UUID().uuidString.lowercased(), policy: .memberList)
        let target = try storage(for: ref, access: .outgoing)
        let access = try access(to: ref)
        _ = try await access.publish(subset, from: source, to: target, readers: readers, progress: progress) { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.putMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        }
        return ref
    }

    func access(to ref: SpaceRef) throws -> DriveShareAccess {
        let drive = try storage(for: ref, access: .outgoing)
        return try DriveShareAccess(ref: ref, owner: account.id, validate: { try await drive.checkPolicy() }, list: { input in
            try await checkAccount()
            let (status, output) = try await account.client.com.atproto.memberspace.listMembers(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
            return output
        }, remove: { input in
            try await checkAccount()
            let status = try await account.client.com.atproto.memberspace.removeMembers(input: input)
            guard (200...299).contains(status) else { throw DriveError.unsupportedServer }
        })
    }

    private func create(type: String, key: String, policy: SpacePolicyOption) async throws -> SpaceRef {
        try await checkAccount()
        let input = try SpaceDetailModel.makeCreateSpaceInput(spaceType: type, skey: key, policy: policy)
        let (status, output) = try await account.client.com.atproto.space.createSpace(input: input)
        guard (200...299).contains(status), let ref = output?.space,
              ref.spaceDID == account.id, ref.spaceType == type, ref.skey == key else { throw DriveError.wrongPolicy }
        return ref
    }

    private func storage(
        for ref: SpaceRef,
        access: SpaceDriveStorage.Access,
        vaultStore: any DriveVaultKeyStore = InMemoryDriveVaultKeyStore()
    ) throws -> SpaceDriveStorage {
        let owned = ref.spaceDID == account.id
        guard access == .reader || owned else { throw DriveError.readOnly }
        let policy: @Sendable () async throws -> SpacePolicySummary = {
            try await checkAccount()
            guard owned else { throw DriveError.readOnly }
            do {
                let (status, output) = try await account.client.com.atproto.space.getSpace(input: .init(space: ref))
                guard (200...299).contains(status), let output, output.space == ref else { throw DriveError.wrongPolicy }
                return SpaceDetailModel.summarizePolicy(output.policy)
            } catch let typed as ATProtoError<ComAtprotoSpaceGetSpace.Error> where typed.error == .spaceNotFound {
                throw DriveError.notConfigured
            } catch let xrpc as ATProtoXRPCError where xrpc.error == "SpaceNotFound" {
                throw DriveError.notConfigured
            }
        }
        let getLatestCommit: (@Sendable (ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output)?
        let listRepoOps: (@Sendable (ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output)?
        if owned {
            getLatestCommit = { input in
                try await checkAccount()
                let (status, output) = try await account.client.com.atproto.space.getLatestCommit(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            }
            listRepoOps = { input in
                try await checkAccount()
                let (status, output) = try await account.client.com.atproto.space.listRepoOps(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            }
        } else {
            getLatestCommit = nil
            listRepoOps = nil
        }
        return try SpaceDriveStorage.make(ref: ref, access: access, vaultStore: vaultStore, policy: policy, list: { input in
            try await checkAccount()
            if !owned { return try await foreignRead("listRecords", query: input.asQueryItems(), space: ref) }
            do {
                let (status, output) = try await account.client.com.atproto.space.listRecords(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            } catch let typed as ATProtoError<ComAtprotoSpaceListRecords.Error> where typed.error == .repoNotFound && input.cursor == nil {
                return .init(records: [])
            } catch let xrpc as ATProtoXRPCError where xrpc.error == "RepoNotFound" && input.cursor == nil {
                return .init(records: [])
            }
        }, get: { input in
            try await checkAccount()
            if !owned { return try await foreignRead("getRecord", query: input.asQueryItems(), space: ref) }
            let (status, output) = try await account.client.com.atproto.space.getRecord(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.invalidBlock }
            return output
        }, create: { input in
            try await checkAccount()
            guard access != .reader, owned else { throw DriveError.readOnly }
            let (status, output) = try await account.client.com.atproto.space.createRecord(input: input)
            guard (200...299).contains(status), let output else { throw DriveError.invalidData }
            return output
        }, getLatestCommit: getLatestCommit, listRepoOps: listRepoOps)
    }

    /// Petrel signs Space requests and checks the response MAC on getRecord.
    private func foreignRead<T: Decodable>(_ method: String, query: [URLQueryItem], space: SpaceRef) async throws -> T {
        try await checkAccount()
        let host = try await account.client.resolveDIDToPDSURL(did: space.spaceDID)
        let path = host.appendingPathComponent("xrpc/com.atproto.space.\(method)")
        guard var parts = URLComponents(url: path, resolvingAgainstBaseURL: false) else { throw DriveError.unsupportedServer }
        parts.queryItems = query
        guard let url = parts.url else { throw DriveError.unsupportedServer }
        let (bytes, response) = try await account.credentials.get(url: url, space: space, audience: space.spaceDID)
        guard (200...299).contains(response.statusCode) else { throw DriveError.unsupportedServer }
        return try JSONDecoder().decode(T.self, from: bytes)
    }
}

// MARK: - Share Summary & Reader Management

struct DriveShareSummary: Equatable, Sendable {
    let title: String
    let itemCount: Int
    let createdAt: Date?

    init(title: String, itemCount: Int, createdAt: Date?) {
        self.title = title
        self.itemCount = itemCount
        self.createdAt = createdAt
    }

    init(catalog: DriveCatalog, fallbackKey: String, createdAt: Date? = nil) {
        let activeItems = catalog.items.values.filter { $0.trashedAt == nil }
        let roots = activeItems
            .filter { $0.parent == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let fallback = "Copy · \(fallbackKey.prefix(8))"
        switch roots.count {
        case 0:
            self.title = fallback
        case 1:
            self.title = roots[0].name
        case 2:
            self.title = "\(roots[0].name), \(roots[1].name)"
        default:
            self.title = "\(roots[0].name) + \(roots.count - 1) more"
        }
        self.itemCount = activeItems.count
        self.createdAt = createdAt ?? activeItems.map(\.created).max() ?? activeItems.map(\.modified).max()
    }

    var itemCountLabel: String {
        itemCount == 1 ? "1 item" : "\(itemCount) items"
    }

    var metadataLine: String {
        if let createdAt {
            return "\(itemCountLabel) · \(createdAt.formatted(date: .abbreviated, time: .shortened))"
        }
        return itemCountLabel
    }
}

extension DriveShareAccess {
    /// Grants read-only access to additional readers on an existing outgoing share,
    /// verifying `publicRead == false` policy and confirming the full paginated
    /// membership list on readback before reporting success.
    func addReaders(
        _ readers: DriveReaders,
        put: @Sendable (ComAtprotoMemberspacePutMembers.Input) async throws -> Void
    ) async throws -> [SpaceMemberEntry] {
        guard readers.owner == ref.spaceDID else { throw DriveError.accountChanged }
        let before = try await members()
        let existingIDs = Set(before.map(\.did))
        let newPeople = readers.people.filter { !existingIDs.contains($0.did) }
        guard !newPeople.isEmpty else { return before }
        let grants = try newPeople.map { person in
            try ComAtprotoMemberspaceDefs.Member(did: DID(didString: person.did), read: true, write: false)
        }
        try Task.checkCancellation()
        do {
            try await put(.init(space: ref, members: grants))
        } catch {
            try Task.checkCancellation()
            // Resolve an ambiguous result via full paginated readback without retrying the grant.
        }
        do {
            let current = try await members()
            let currentByDID = Dictionary(
                current.map { ($0.did, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let addedDIDs = Set(newPeople.map(\.did))
            guard addedDIDs.allSatisfy({ did in
                guard let entry = currentByDID[did] else { return false }
                return entry.read && !entry.write
            }) else {
                throw DriveError.unconfirmedShare
            }
            guard before.allSatisfy({ prior in
                currentByDID[prior.did] == prior
            }) else {
                throw DriveError.unconfirmedShare
            }
            let expectedDIDs = existingIDs.union(addedDIDs)
            guard Set(currentByDID.keys) == expectedDIDs else {
                throw DriveError.unconfirmedShare
            }
            return current
        } catch {
            try Task.checkCancellation()
            throw DriveError.unconfirmedShare
        }
    }

    /// Deletes an owned outgoing shared copy (`blue.catbird.drive.share`) after verifying
    /// ownership and Space type pre-network. Refuses all other Space types and foreign Spaces.
    static func deleteShare(
        ref: SpaceRef,
        owner: String,
        delete: @Sendable (ComAtprotoSpaceDeleteSpace.Input) async throws -> Int
    ) async throws {
        guard ref.spaceDID == owner, ref.spaceType == SpaceDriveStorage.shareType else {
            throw DriveError.readOnly
        }
        try Task.checkCancellation()
        let status = try await delete(.init(space: ref))
        guard (200...299).contains(status) else {
            throw ATProtoXRPCError(
                error: "DeleteSpaceFailed",
                message: "Failed with HTTP \(status)",
                statusCode: status
            )
        }
    }
}

struct DriveReaderEntryIssue: Identifiable, Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        case ownAccount
        case alreadyHasAccess
        case duplicate(firstEntered: String)
        case invalidIdentifier
        case lookupFailed(String)

        var message: String {
            switch self {
            case .ownAccount:
                return "Your own account cannot be added as a reader."
            case .alreadyHasAccess:
                return "Already has access to this copy."
            case .duplicate(let first):
                return "Duplicate of \(first)."
            case .invalidIdentifier:
                return "Not a valid handle or DID."
            case .lookupFailed(let detail):
                return detail.isEmpty ? "Could not resolve handle." : "Could not resolve handle (\(detail))."
            }
        }
    }

    let id: Int
    let entered: String
    let reason: Reason
}

struct DriveReaderResolution: Equatable, Sendable {
    let owner: String
    let resolved: [DriveReaders.Person]
    let issues: [DriveReaderEntryIssue]
    let batchIssue: String?
    let readers: DriveReaders?

    init(
        owner: String,
        resolved: [DriveReaders.Person],
        issues: [DriveReaderEntryIssue],
        batchIssue: String?,
        readers: DriveReaders? = nil
    ) {
        self.owner = owner
        self.resolved = resolved
        self.issues = issues
        self.batchIssue = batchIssue
        self.readers = readers
    }

    var isValid: Bool {
        batchIssue == nil && issues.isEmpty && !resolved.isEmpty && readers != nil
    }
}

extension DriveReaders {
    /// Evaluates every recipient entry and reports specific per-entry issues
    /// (invalid handle/DID, lookup failure, duplicate, own account, or already-granted reader)
    /// instead of failing the entire batch with a single generic error.
    static func resolveDetailed(
        _ input: String,
        owner: String,
        existingDIDs: Set<String> = [],
        using lookup: @Sendable (String) async throws -> String
    ) async throws -> DriveReaderResolution {
        let names = input.split { $0 == "," || $0.isWhitespace }
        if names.isEmpty {
            return DriveReaderResolution(
                owner: owner,
                resolved: [],
                issues: [],
                batchIssue: "Enter at least one handle or DID."
            )
        }
        if names.count > 100 {
            return DriveReaderResolution(
                owner: owner,
                resolved: [],
                issues: [],
                batchIssue: "Choose up to 100 recipients at a time (entered \(names.count))."
            )
        }

        var people: [Person] = []
        var issues: [DriveReaderEntryIssue] = []
        var seen: [String: String] = [:]

        for (index, rawName) in names.enumerated() {
            try Task.checkCancellation()
            let entered = String(rawName)
            let identifier = entered.hasPrefix("@") ? String(entered.dropFirst()) : entered
            guard !identifier.isEmpty else {
                issues.append(DriveReaderEntryIssue(id: index, entered: entered, reason: .invalidIdentifier))
                continue
            }

            let did: String
            if identifier.hasPrefix("did:") {
                did = identifier
            } else {
                do {
                    did = try await lookup(identifier)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    issues.append(DriveReaderEntryIssue(
                        id: index,
                        entered: entered,
                        reason: .lookupFailed(error.localizedDescription)
                    ))
                    continue
                }
            }

            guard DID.isValidDID(did) else {
                issues.append(DriveReaderEntryIssue(id: index, entered: entered, reason: .invalidIdentifier))
                continue
            }
            if did == owner {
                issues.append(DriveReaderEntryIssue(id: index, entered: entered, reason: .ownAccount))
                continue
            }
            if existingDIDs.contains(did) {
                issues.append(DriveReaderEntryIssue(id: index, entered: entered, reason: .alreadyHasAccess))
                continue
            }
            if let firstEntered = seen[did] {
                issues.append(DriveReaderEntryIssue(id: index, entered: entered, reason: .duplicate(firstEntered: firstEntered)))
                continue
            }

            seen[did] = entered
            people.append(Person(entered: entered, did: did))
        }

        let validatedReaders: DriveReaders?
        if issues.isEmpty, !people.isEmpty {
            let resolvedByIdentifier = Dictionary(
                people.map { person -> (String, String) in
                    let clean = person.entered.hasPrefix("@") ? String(person.entered.dropFirst()) : person.entered
                    return (clean, person.did)
                },
                uniquingKeysWith: { first, _ in first }
            )
            let canonicalInput = people.map(\.entered).joined(separator: ",")
            validatedReaders = try await DriveReaders.resolve(canonicalInput, owner: owner) { identifier in
                guard let did = resolvedByIdentifier[identifier] else { throw DriveError.invalidReaders }
                return did
            }
        } else {
            validatedReaders = nil
        }

        return DriveReaderResolution(
            owner: owner,
            resolved: people,
            issues: issues,
            batchIssue: nil,
            readers: validatedReaders
        )
    }
}

// MARK: - Share Deep Links

/// Builds and parses clickable `blue.catbird.atprotodrive` (and `atprotodrive`) share deep links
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

    /// Parses a `blue.catbird.atprotodrive` or `atprotodrive` share deep link into a validated
    /// share `SpaceRef`. Rejects OAuth callback URLs, wrong schemes, and non-share Space types.
    public static func parse(_ url: URL) -> SpaceRef? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let urlScheme = components.scheme,
              DriveDeepLinkRoute.isSupportedScheme(urlScheme)
        else {
            return nil
        }

        let lowerHost = (components.host ?? "").lowercased()
        let path = components.path

        // Never intercept OAuth callbacks (`blue.catbird.atprotodrive:/callback?...`).
        if lowerHost == "callback" || (lowerHost.isEmpty && path.lowercased() == DriveOAuthConfiguration.callbackPath.lowercased()) {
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

    /// Accepts either a share deep link (`blue.catbird.atprotodrive://share?...` / `atprotodrive://share?...`)
    /// or a raw `at:space/...` (or legacy `at://.../space/...`) share Space URI.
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

    /// Accepts either a read-only shared copy (`blue.catbird.drive.share`) or a Mode 1 encrypted
    /// shared folder (`blue.catbird.drive.folder`) as a deep link or Space URI.
    public static func parseSharedSpace(_ input: String) -> SpaceRef? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let shareRef = parseAddressOrLink(trimmed) {
            return shareRef
        }
        if let url = URL(string: trimmed),
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let urlScheme = components.scheme,
           DriveDeepLinkRoute.isSupportedScheme(urlScheme),
           let rawURI = components.queryItems?.first(where: { $0.name == uriQueryName })?.value {
            let normalized = LegacySpaceURI.normalized(rawURI.trimmingCharacters(in: .whitespacesAndNewlines))
            if let ref = try? SpaceRef(uriString: normalized),
               ref.spaceType == DriveSharedFolder.spaceType || ref.spaceType == SpaceDriveStorage.shareType {
                return ref
            }
        }
        guard let ref = try? SpaceRef(uriString: LegacySpaceURI.normalized(trimmed)),
              ref.spaceType == DriveSharedFolder.spaceType || ref.spaceType == SpaceDriveStorage.shareType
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
            let identity = try await DIDDocumentPDSResolver.shared.resolvePDS(for: did)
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
        try? await DriveBlockRunner.run(
            unique,
            maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
            operation: { did in
                let handle = await self.resolveHandle(for: did, forceRefresh: forceRefresh)
                return (did, handle)
            },
            onComplete: { pair in
                if let handle = pair.1 {
                    results[pair.0] = handle
                }
            }
        )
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
            if excludingIdentifiers.contains(identifierLower) || excludingIdentifiers.contains(contact.did.lowercased()) {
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
