import Foundation
import Petrel

/// A Storage v3 host for a Team/Org Shared Drive governed by an Atmosphere Group (`org.atgrp.policy`).
///
/// Security & E2EE boundary:
/// - `space.spaceDID` MUST equal the Atmosphere Group DID (authority).
/// - All authorized group members act via delegated group OAuth (`Session.member`) against the shared
///   group repository (`repo == groupDID`) inside the Space, so every member discovers and syncs the
///   same Labyrinth vault, head sequence, items, and blobs while local persistence keyed by `space`
///   maps 1:1 to that single shared repository.
/// - `checkPolicy()` **fails closed**: it rejects any policy other than a valid private `org.atgrp.policy`
///   (`publicRead == false`) with at least one active role grant.
/// - All file metadata, directory trees, and file part blobs are encrypted client-side with Labyrinth
///   (`DriveV3Keys` / `DriveV3Vault` / `DriveV3Part`) before leaving the Mac; the group host only enforces
///   Space access policy and stores ciphertext.
public struct DriveV3GroupHost: DriveV3Host {
    public static let teamDriveSpaceType = "blue.catbird.drive.team"
    private static let pageSize = 1000

    public let calls: any DriveV3Calls
    public let space: SpaceRef
    public let groupDID: String
    private let repo: DID

    /// Creates a group-backed Storage v3 host targeting the shared group repository (`repo == groupDID`).
    /// - Parameters:
    ///   - calls: Transport implementing Storage v3 Space XRPC calls (authenticated as `groupDID` via a
    ///     delegated Atmosphere Group session).
    ///   - groupDID: The Atmosphere Group DID that owns the Space authority and shared group repository.
    ///   - space: The Space reference whose authority (`spaceDID`) must equal `groupDID`.
    public init(
        calls: any DriveV3Calls,
        groupDID: String,
        space: SpaceRef
    ) throws {
        guard space.spaceDID == groupDID else { throw DriveError.wrongPolicy }
        let validatedGroupDID = try DID(didString: groupDID)
        self.calls = calls
        self.space = space
        self.groupDID = groupDID
        self.repo = validatedGroupDID
    }

    /// Verifies that the Space still exists at `space`, is governed by `org.atgrp.policy`,
    /// is strictly private (`publicRead == false`), and declares at least one role grant.
    /// Any personal, member-list, managed, public-read, malformed, or unrecognized policy fails closed.
    public func checkPolicy() async throws {
        do {
            let found = try await calls.getSpace(.init(space: space))
            guard found.space == space else { throw DriveError.wrongPolicy }
            let summary = SpacePolicyHelper.summarizePolicy(found.policy)
            guard case let .group(publicRead, _, grants) = summary,
                  !publicRead,
                  !grants.isEmpty,
                  grants.contains(where: { $0.read || $0.write || !$0.permissions.isEmpty })
            else {
                throw DriveError.wrongPolicy
            }
        } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {
            throw DriveError.notConfigured
        }
    }

    public func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        let collection = try NSID(nsidString: kind.collection)
        var found: [DriveV3Listed] = [], seen: Set<String> = [], cursor: String?, limit = Self.pageSize
        while true {
            do {
                let page = try await calls.listRecords(.init(
                    space: space, repo: repo, collection: collection, limit: limit,
                    cursor: cursor, excludeValues: !values
                ))
                guard page.records.allSatisfy({ $0.collection == collection && (!values || $0.value != nil) }) else {
                    throw DriveError.invalidData
                }
                found += page.records.map { .init(key: $0.rkey.description, record: values ? $0.value : nil) }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" && cursor == nil {
                return []
            } catch NetworkError.responseLimitExceeded where limit > 1 {
                limit /= 2
                continue
            }
            guard let cursor else { return found }
            guard seen.insert(cursor).inserted else { throw DriveError.invalidData }
        }
    }

    public func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        do {
            let found = try await calls.getRecord(.init(
                space: space, repo: repo, collection: NSID(nsidString: kind.collection), rkey: RecordKey(keyString: key)
            ))
            let expected = try space.recordURI(authorDID: repo.didString(), collection: kind.collection, recordKey: key)
            guard found.uri == expected else { throw DriveError.invalidData }
            return found.value
        } catch let error as any DriveV3ServerError where ["RecordNotFound", "RepoNotFound"].contains(error.name) {
            return nil
        }
    }

    public func changes(since rev: String) async throws -> Set<String>? {
        guard let since = try? TID(tidString: rev) else { return nil }
        var keys: Set<String> = [], seen: Set<String> = [], cursor: String?
        repeat {
            do {
                let page = try await calls.listRepoOps(.init(
                    space: space, repo: repo, since: since, limit: Self.pageSize, cursor: cursor, excludeValues: true
                ))
                for entry in page.ops where entry.collection.description == DriveV3Kind.item.collection {
                    keys.insert(entry.rkey.description)
                }
                cursor = page.cursor
            } catch let error as any DriveV3ServerError where error.isRefusal {
                return nil
            }
            if let cursor, !seen.insert(cursor).inserted { return nil }
        } while cursor != nil
        return keys
    }

    public func latestRev() async throws -> String? {
        do {
            return try await calls.getLatestCommit(.init(space: space, repo: repo)).commit.rev.description
        } catch let error as any DriveV3ServerError where error.name == "RepoNotFound" {
            return nil
        }
    }

    public func apply(_ writes: [DriveV3Write]) async throws {
        try await calls.applyWrites(DriveV3Wire.input(writes, space: space, repo: repo))
    }

    public func upload(_ bytes: Data) async throws -> Blob {
        do {
            let blob = try await calls.uploadBlob(bytes).blob
            guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
            return blob
        } catch let error as any DriveV3ServerError where error.name == "AccountBlobQuotaExceeded" {
            throw DriveError.storageFull
        } catch let error as any DriveV3ServerError where error.statusCode == 413 || error.name == "BlobTooLarge" {
            throw DriveError.tooLarge
        }
    }

    public func download(_ cid: String) async throws -> Data {
        do {
            let bytes = try await calls.getBlob(.init(space: space, repo: repo, cid: CIDString(cidString: cid)))
            guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
            return bytes
        } catch let error as any DriveV3ServerError where error.name == "BlobNotFound" {
            throw DriveError.invalidBlock
        }
    }
}
