//
//  SpaceListModel.swift
//  ATProtoDrive
//

import Foundation
import Observation
import OSLog
import Petrel

private let spacesListLogger = Logger(subsystem: "blue.catbird.atprotodrive", category: "Spaces")

public struct SpaceItem: Identifiable, Hashable, Sendable {
    public var id: String { "\(accountDID):\(ref.uriString())" }
    public let ref: SpaceRef           // at:space/authority/type/skey
    public let accountDID: String
    public let authorityDID: String
    public let spaceType: String
    public let skey: String
    public let isOwnAuthority: Bool    // authority == account DID
    public let repoRev: String?
    public let repoDataHash: String?
    public let spaceRev: String?

    public init(
        ref: SpaceRef,
        accountDID: String,
        repoRev: String? = nil,
        repoDataHash: String? = nil,
        spaceRev: String? = nil
    ) {
        self.ref = ref
        self.accountDID = accountDID
        self.authorityDID = ref.spaceDID
        self.spaceType = ref.spaceType
        self.skey = ref.skey
        self.isOwnAuthority = (ref.spaceDID == accountDID)
        self.repoRev = repoRev
        self.repoDataHash = repoDataHash
        self.spaceRev = spaceRev
    }

    public init(
        uriString: String,
        accountDID: String,
        repoRev: String? = nil,
        repoDataHash: String? = nil,
        spaceRev: String? = nil
    ) throws {
        let ref = try SpaceRef(uriString: uriString)
        self.init(
            ref: ref,
            accountDID: accountDID,
            repoRev: repoRev,
            repoDataHash: repoDataHash,
            spaceRev: spaceRev
        )
    }

    /// Own writer repository entry synthesized from `listSpaces` metadata when present.
    public var ownRepoEntry: RepoEntry? {
        guard let repoRev, !repoRev.isEmpty else { return nil }
        return RepoEntry(did: accountDID, rev: repoRev, hash: repoDataHash ?? "")
    }
}
/// Lenient reading of space URIs from the Spaces alpha, which used
/// `at://{spaceDid}/space/{spaceType}/{skey}[/...]`. `SpaceRef` accepts only the
/// current `at:space/{spaceDid}/...` form; this rewrites saved or pasted
/// alpha-form values before they are parsed, so nothing is sent in the old form.
/// Mirrors `fromLegacySpaceUri` in `@atproto/syntax`.
///
/// TODO: remove before beta.
public enum LegacySpaceURI {
    public static let spaceURIPrefix = "at:space/"

    /// `uri` in the current form when it is an alpha-form space URI
    /// (`at://X/space/...` becomes `at:space/X/...`), otherwise nil.
    public static func fromLegacySpaceUri(_ uri: String) -> String? {
        guard uri.hasPrefix("at://") else { return nil }
        let rest = uri.dropFirst("at://".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let authority = rest[..<slash]
        let path = rest[rest.index(after: slash)...]
        guard !authority.isEmpty,
              !authority.contains(where: { $0 == "?" || $0 == "#" || $0.isWhitespace }),
              path.hasPrefix("space/")
        else { return nil }
        return "\(spaceURIPrefix)\(authority)/\(path.dropFirst("space/".count))"
    }

    /// `uri` converted when it is an alpha-form space URI, unchanged otherwise.
    public static func normalized(_ uri: String) -> String {
        fromLegacySpaceUri(uri) ?? uri
    }
}

public enum OpenSpaceError: LocalizedError, Equatable, Sendable {
    case emptyURI
    case invalidURI(String)
    case credentialFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyURI:
            return "Space URI cannot be empty."
        case .invalidURI(let msg):
            return "Invalid space URI: \(msg)"
        case .credentialFailed(let msg):
            return "Failed to obtain credential for space: \(msg)"
        }
    }
}


@MainActor
@Observable
public final class SpaceListModel {
    public private(set) var spaces: [SpaceItem] = []
    public private(set) var error: String?
    public private(set) var isLoading: Bool = false
    private var loadGeneration: Int = 0

    public init(spaces: [SpaceItem] = [], error: String? = nil) {
        self.spaces = spaces
        self.error = error
    }
    // MARK: - Custom Space Persistence Helpers

    nonisolated public static func customSpacesKey(for accountDID: String) -> String {
        "blue.catbird.atprotodrive.customSpaces.\(accountDID)"
    }

    /// Space URIs saved during the Spaces alpha (`at://{did}/space/...`) are
    /// rewritten to the `at:space/` form and saved back the first time they are read.
    nonisolated public static func loadCustomSpaceURIs(for accountDID: String, userDefaults: UserDefaults = .standard) -> [String] {
        let stored = userDefaults.stringArray(forKey: customSpacesKey(for: accountDID)) ?? []
        var uris: [String] = []
        for uri in stored.map(LegacySpaceURI.normalized) where !uris.contains(uri) {
            uris.append(uri)
        }
        if uris != stored {
            saveCustomSpaceURIs(uris, for: accountDID, userDefaults: userDefaults)
        }
        return uris
    }

    nonisolated public static func saveCustomSpaceURIs(_ uris: [String], for accountDID: String, userDefaults: UserDefaults = .standard) {
        userDefaults.set(uris, forKey: customSpacesKey(for: accountDID))
    }


    /// Pure pagination helper: repeatedly invokes `fetchPage` following `output.cursor` until nil,
    /// accumulating all `SpaceItem` instances across pages and protecting against duplicate-cursor loops.
    public static func fetchAllSpaces(
        accountDID: String,
        fetchPage: (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?)
    ) async throws -> [SpaceItem] {
        var accumulated: [SpaceItem] = []
        var currentCursor: String? = nil
        var seenCursors = Set<String>()

        repeat {
            let (responseCode, output) = try await fetchPage(currentCursor)
            guard (200...299).contains(responseCode) else {
                throw ATProtoXRPCError(error: "HTTP \(responseCode)", message: nil, statusCode: responseCode)
            }
            guard let output else {
                throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body (HTTP \(responseCode))", statusCode: responseCode)
            }

            let pageItems = output.spaces.map { view in
                SpaceItem(
                    ref: view.space,
                    accountDID: accountDID,
                    repoRev: view.repoRev?.description,
                    repoDataHash: view.data?.data.base64EncodedString(),
                    spaceRev: view.spaceRev?.description
                )
            }
            accumulated.append(contentsOf: pageItems)

            if let nextCursor = output.cursor, !nextCursor.isEmpty, !seenCursors.contains(nextCursor) {
                seenCursors.insert(nextCursor)
                currentCursor = nextCursor
            } else {
                currentCursor = nil
            }
        } while currentCursor != nil

        return accumulated
    }

    public func load(account: AccountStore.Account) async {
        await syncShareBookmarksFromRemote(
            accountDID: account.id,
            bookmarkStore: DriveShareBookmarkStore.live(account: account)
        )
        await load(accountDID: account.id) { cursor in
            let (responseCode, output) = try await account.client.com.atproto.space.listSpaces(
                input: ComAtprotoSpaceListSpaces.Parameters(cursor: cursor)
            )
            return (responseCode, output)
        }
    }

    /// Best-effort sync of saved incoming share bookmarks from the account's personal Space
    /// into the local `UserDefaults` cache. Never throws or clears local cache when offline.
    public func syncShareBookmarksFromRemote(
        accountDID: String,
        bookmarkStore: DriveShareBookmarkStore,
        userDefaults: UserDefaults = .standard
    ) async {
        let localURIs = Self.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        do {
            let remoteShareURIs = try await bookmarkStore.fetchShareURIs()
            if let remoteShareURIs {
                let merged = DriveShareBookmarkStore.merge(
                    localCustomURIs: localURIs,
                    remoteShareURIs: remoteShareURIs
                )
                if merged != localURIs {
                    Self.saveCustomSpaceURIs(merged, for: accountDID, userDefaults: userDefaults)
                }
            } else {
                // First sync for an account with existing local share bookmarks: seed personal Space.
                let localShares = DriveShareBookmarkStore.canonicalShareURIs(localURIs)
                if !localShares.isEmpty {
                    try? await bookmarkStore.saveShareURIs(localShares)
                }
            }
        } catch {
            // Keep local cache intact when the personal Space is temporarily unreachable.
            spacesListLogger.debug("Share bookmark sync fell back to local cache: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Pushes the account's current local share bookmarks to its personal Space (best-effort).
    public func pushShareBookmarksToRemote(
        accountDID: String,
        bookmarkStore: DriveShareBookmarkStore,
        userDefaults: UserDefaults = .standard
    ) async {
        let localURIs = Self.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        let shareURIs = DriveShareBookmarkStore.canonicalShareURIs(localURIs)
        do {
            try await bookmarkStore.saveShareURIs(shareURIs)
        } catch {
            spacesListLogger.debug("Share bookmark push deferred (local cache preserved): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Saves an incoming share address locally and syncs the updated bookmark list to the user's personal Space.
    @discardableResult
    public func saveShareBookmark(
        uriString: String,
        account: AccountStore.Account,
        credentialTransport: (@Sendable (SpaceRef) async throws -> Void)? = nil,
        bookmarkStore: DriveShareBookmarkStore? = nil,
        userDefaults: UserDefaults = .standard
    ) async throws -> SpaceItem {
        let item = try await openSpace(
            uriString: uriString,
            accountDID: account.id,
            credentialTransport: credentialTransport ?? { ref in
                _ = try await account.credentials.credential(for: ref)
            },
            listSpacesTransport: nil,
            userDefaults: userDefaults
        )
        let store = bookmarkStore ?? DriveShareBookmarkStore.live(account: account)
        await pushShareBookmarksToRemote(accountDID: account.id, bookmarkStore: store, userDefaults: userDefaults)
        return item
    }

    /// Removes a saved incoming share address locally and syncs the updated bookmark list to the user's personal Space.
    public func forgetShareBookmark(
        _ space: SpaceItem,
        account: AccountStore.Account,
        bookmarkStore: DriveShareBookmarkStore? = nil,
        userDefaults: UserDefaults = .standard
    ) async {
        removeCustomSpace(space, accountDID: account.id, userDefaults: userDefaults)
        let store = bookmarkStore ?? DriveShareBookmarkStore.live(account: account)
        await pushShareBookmarksToRemote(accountDID: account.id, bookmarkStore: store, userDefaults: userDefaults)
    }

    public func load(
        accountDID: String,
        fetchPage: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?)
    ) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        error = nil
        defer {
            if loadGeneration == generation {
                isLoading = false
            }
        }

        let customURIs = Self.loadCustomSpaceURIs(for: accountDID)
        let persistedItems = customURIs.compactMap { uri -> SpaceItem? in
            guard let ref = try? SpaceRef(uriString: uri) else { return nil }
            return SpaceItem(ref: ref, accountDID: accountDID)
        }

        do {
            let fetchedSpaces = try await Self.fetchAllSpaces(accountDID: accountDID, fetchPage: fetchPage)
            guard !Task.isCancelled, loadGeneration == generation else { return }
            var merged = fetchedSpaces
            var existingURIs = Set(fetchedSpaces.map { $0.ref.uriString() })
            for item in persistedItems {
                if !existingURIs.contains(item.ref.uriString()) {
                    merged.append(item)
                    existingURIs.insert(item.ref.uriString())
                }
            }
            self.spaces = merged
            self.error = nil
            spacesListLogger.info("Loaded \(fetchedSpaces.count, privacy: .public) spaces from server (total displayed: \(merged.count, privacy: .public))")
        } catch is CancellationError {
            return
        } catch {
            if (error as? URLError)?.code == .cancelled || Task.isCancelled || loadGeneration != generation {
                return
            }
            var merged = self.spaces
            var existingURIs = Set(merged.map { $0.ref.uriString() })
            for item in persistedItems {
                if !existingURIs.contains(item.ref.uriString()) {
                    merged.append(item)
                    existingURIs.insert(item.ref.uriString())
                }
            }
            self.spaces = merged.isEmpty ? persistedItems : merged
            self.error = error.localizedDescription
            spacesListLogger.error("Failed to load spaces: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Mutation & Reload Actions

    @discardableResult
    public func createSpace(
        spaceType: String,
        skey: String?,
        policy: SpacePolicyOption,
        account: AccountStore.Account,
        transport: (@Sendable (_ input: ComAtprotoSpaceCreateSpace.Input) async throws -> (responseCode: Int, data: ComAtprotoSpaceCreateSpace.Output?))? = nil,
        listSpacesTransport: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?))? = nil
    ) async throws -> SpaceRef {
        let input = try SpaceDetailModel.makeCreateSpaceInput(spaceType: spaceType, skey: skey, policy: policy)
        let execute = transport ?? { input in
            try await account.client.com.atproto.space.createSpace(input: input)
        }
        let (responseCode, output) = try await execute(input)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "CreateSpaceFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        guard let output else {
            throw ATProtoXRPCError(error: "EmptyResponse", message: "No response body from createSpace", statusCode: responseCode)
        }

        // Persist the newly created space URI so it appears even before creating a repo in it
        var customURIs = Self.loadCustomSpaceURIs(for: account.id)
        if !customURIs.contains(output.space.uriString()) {
            customURIs.append(output.space.uriString())
            Self.saveCustomSpaceURIs(customURIs, for: account.id)
        }

        let listTransport = listSpacesTransport ?? { cursor in
            let (responseCode, data) = try await account.client.com.atproto.space.listSpaces(
                input: ComAtprotoSpaceListSpaces.Parameters(cursor: cursor)
            )
            return (responseCode: responseCode, output: data)
        }
        await load(accountDID: account.id, fetchPage: listTransport)
        return output.space
    }

    public func deleteSpace(
        space: SpaceItem,
        account: AccountStore.Account,
        transport: (@Sendable (_ input: ComAtprotoSpaceDeleteSpace.Input) async throws -> Int)? = nil,
        listSpacesTransport: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?))? = nil
    ) async throws {
        let input = ComAtprotoSpaceDeleteSpace.Input(space: space.ref)
        let execute = transport ?? { input in
            try await account.client.com.atproto.space.deleteSpace(input: input)
        }
        let responseCode = try await execute(input)
        guard (200...299).contains(responseCode) else {
            throw ATProtoXRPCError(error: "DeleteSpaceFailed", message: "Failed with HTTP \(responseCode)", statusCode: responseCode)
        }
        var customURIs = Self.loadCustomSpaceURIs(for: account.id)
        if customURIs.contains(space.ref.uriString()) {
            customURIs.removeAll { $0 == space.ref.uriString() }
            Self.saveCustomSpaceURIs(customURIs, for: account.id)
        }


        let listTransport = listSpacesTransport ?? { cursor in
            let (responseCode, data) = try await account.client.com.atproto.space.listSpaces(
                input: ComAtprotoSpaceListSpaces.Parameters(cursor: cursor)
            )
            return (responseCode: responseCode, output: data)
        }
        await load(accountDID: account.id, fetchPage: listTransport)
    }

    public func isCustomSpace(_ space: SpaceItem, accountDID: String, userDefaults: UserDefaults = .standard) -> Bool {
        Self.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults).contains(space.ref.uriString())
    }

    public func removeCustomSpace(_ space: SpaceItem, accountDID: String, userDefaults: UserDefaults = .standard) {
        var customURIs = Self.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        customURIs.removeAll { $0 == space.ref.uriString() }
        Self.saveCustomSpaceURIs(customURIs, for: accountDID, userDefaults: userDefaults)
        spaces.removeAll { $0.id == space.id }
    }

    // MARK: - Open Space by Reference

    @discardableResult
    public func openSpace(
        uriString: String,
        account: AccountStore.Account,
        credentialTransport: (@Sendable (SpaceRef) async throws -> Void)? = nil,
        listSpacesTransport: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?))? = nil
    ) async throws -> SpaceItem {
        let item = try await openSpace(
            uriString: uriString,
            accountDID: account.id,
            credentialTransport: credentialTransport ?? { ref in
                _ = try await account.credentials.credential(for: ref)
            },
            listSpacesTransport: listSpacesTransport ?? { cursor in
                let (responseCode, data) = try await account.client.com.atproto.space.listSpaces(
                    input: ComAtprotoSpaceListSpaces.Parameters(cursor: cursor)
                )
                return (responseCode: responseCode, output: data)
            }
        )
        if item.spaceType == SpaceDriveStorage.shareType {
            await pushShareBookmarksToRemote(
                accountDID: account.id,
                bookmarkStore: DriveShareBookmarkStore.live(account: account)
            )
        }
        return item
    }

    @discardableResult
    public func openSpace(
        uriString: String,
        accountDID: String,
        credentialTransport: (@Sendable (SpaceRef) async throws -> Void)? = nil,
        listSpacesTransport: (@Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListSpaces.Output?))? = nil,
        userDefaults: UserDefaults = .standard
    ) async throws -> SpaceItem {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenSpaceError.emptyURI
        }

        // Step 1: Validate space URI locally before any network call. A pasted
        // alpha-form URI (`at://{did}/space/...`) is converted to `at:space/` first.
        let spaceRef: SpaceRef
        do {
            spaceRef = try SpaceRef(uriString: LegacySpaceURI.normalized(trimmed))
        } catch {
            throw OpenSpaceError.invalidURI(error.localizedDescription)
        }

        // Step 2: Validate/obtain space credential
        if let credentialTransport {
            do {
                try await credentialTransport(spaceRef)
            } catch {
                throw OpenSpaceError.credentialFailed(error.localizedDescription)
            }
        }

        // Step 3: Persist URI across launches for this account
        var customURIs = Self.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults)
        if !customURIs.contains(spaceRef.uriString()) {
            customURIs.append(spaceRef.uriString())
            Self.saveCustomSpaceURIs(customURIs, for: accountDID, userDefaults: userDefaults)
        }

        // Step 4: Reload space list or update state
        if let listSpacesTransport {
            await load(accountDID: accountDID, fetchPage: listSpacesTransport)
        } else {
            if !spaces.contains(where: { $0.ref.uriString() == spaceRef.uriString() }) {
                let newItem = SpaceItem(ref: spaceRef, accountDID: accountDID)
                spaces.append(newItem)
            }
        }

        guard let found = spaces.first(where: { $0.ref.uriString() == spaceRef.uriString() }) else {
            let item = SpaceItem(ref: spaceRef, accountDID: accountDID)
            spaces.append(item)
            return item
        }
        return found
    }
}
