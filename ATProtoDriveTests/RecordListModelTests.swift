//
//  RecordListModelTests.swift
//  ATProtoDriveTests
//

import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

private actor RecordLoadGate {
    private var loadStarted = false
    private var released = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markLoadStartedAndWaitForRelease() async {
        loadStarted = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        guard !released else { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilLoadStarted() async {
        guard !loadStarted else { return }
        await withCheckedContinuation { continuation in
            startedWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

@Suite("RecordListModel and RecordRow Tests")
struct RecordListModelTests {

    // MARK: - RecordRow and Model State Tests

    @Test("RecordRow properties, Identifiable, and Hashable conformance")
    func testRecordRowProperties() {
        let row1 = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbfz",
            cid: "bafyreih321",
            json: "{\n  \"text\": \"Hello World\"\n}",
            blobRefs: ["bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"]
        )
        let row2 = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbfz",
            cid: "bafyreih321",
            json: "{\n  \"text\": \"Hello World\"\n}",
            blobRefs: ["bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"]
        )
        let row3 = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:bob/app.bsky.feed.post/3l3vbf9",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbf9",
            cid: "bafyreih999",
            json: "{}",
            blobRefs: []
        )

        #expect(row1.id == row1.uri)
        #expect(row1.collection == "app.bsky.feed.post")
        #expect(row1.rkey == "3l3vbfz")
        #expect(row1.cid == "bafyreih321")
        #expect(row1.blobRefs == ["bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"])
        #expect(row1 == row2)
        #expect(row1.hashValue == row2.hashValue)
        #expect(row1 != row3)
    }

    @Test("RecordListModel initial state and sorting")
    @MainActor
    func testRecordListModelSorting() {
        let rowA = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.like/1",
            collection: "app.bsky.feed.like",
            rkey: "1",
            cid: "cid1",
            json: "{}"
        )
        let rowB = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/2",
            collection: "app.bsky.feed.post",
            rkey: "2",
            cid: "cid2",
            json: "{}"
        )
        let rowC = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/1",
            collection: "app.bsky.feed.post",
            rkey: "1",
            cid: "cid3",
            json: "{}"
        )

        let model = RecordListModel(rows: [rowB, rowA, rowC])
        #expect(model.rows.count == 3)
        #expect(model.rows[0].collection == "app.bsky.feed.like")
        #expect(model.rows[1].collection == "app.bsky.feed.post" && model.rows[1].rkey == "1")
        #expect(model.rows[2].collection == "app.bsky.feed.post" && model.rows[2].rkey == "2")

        // Change sort order to reverse collection
        model.sortOrder = [KeyPathComparator(\.collection, order: .reverse)]
        #expect(model.rows[0].collection == "app.bsky.feed.post")
        #expect(model.rows[2].collection == "app.bsky.feed.like")
    }

    // MARK: - Pretty JSON formatting

    @Test("formatPrettyJSON outputs formatted JSON with sorted keys and no escaping slashes")
    func testFormatPrettyJSON() throws {
        let jsonString = """
        {
          "text": "https://example.com/test",
          "nested": {
            "zebra": 1,
            "apple": 2
          }
        }
        """
        let data = try #require(jsonString.data(using: .utf8))
        let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: data)

        let pretty = RecordListModel.formatPrettyJSON(from: container)
        #expect(pretty.contains("https://example.com/test")) // without escaping slashes
        #expect(pretty.contains("\"text\""))
        #expect(pretty.contains("\"nested\""))

        // Nil container yields empty JSON object
        #expect(RecordListModel.formatPrettyJSON(from: nil) == "{}")
    }

    // MARK: - Blob extraction

    @Test("extractBlobRefs finds blob references in standard atproto blob shapes")
    func testExtractBlobRefs() throws {
        let jsonString = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Post with image",
          "embed": {
            "$type": "app.bsky.embed.images",
            "images": [
              {
                "alt": "Photo",
                "image": {
                  "$type": "blob",
                  "ref": {
                    "$link": "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
                  },
                  "mimeType": "image/jpeg",
                  "size": 123456
                }
              }
            ]
          }
        }
        """
        let data = try #require(jsonString.data(using: .utf8))
        let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: data)

        let blobs = RecordListModel.extractBlobRefs(from: container)
        #expect(blobs.count == 1)
        #expect(blobs.first == "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")

        // Value with no blobs returns empty array
        let emptyContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: "{\"text\":\"no blobs\"}".data(using: .utf8)!)
        #expect(RecordListModel.extractBlobRefs(from: emptyContainer).isEmpty)
    }

    // MARK: - makeRecordURI and mapRecordRow Tests

    @Test("makeRecordURI formats space record URI in the normative at:space/ form correctly")
    func testMakeRecordURI() throws {
        let ref = try SpaceRef(uriString: "at:space/did:plc:authority123/com.atproto.feed/main")
        let uri = RecordListModel.makeRecordURI(
            space: ref,
            repoDID: "did:plc:author456",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbfz"
        )
        // Proposal 0016 canonical format: at:space/{spaceDid}/{spaceType}/{skey}/{authorDid}/{collection}/{rkey}
        #expect(uri == "at:space/did:plc:authority123/com.atproto.feed/main/did:plc:author456/app.bsky.feed.post/3l3vbfz")
    }

    @Test("mapRecordRow maps ComAtprotoSpaceListRecords.Record to UI RecordRow with canonical URI")
    func testMapRecordRow() throws {
        let ref = try SpaceRef(uriString: "at:space/did:plc:authority123/com.atproto.feed/main")
        let valData = "{\"text\":\"Hello\",\"createdAt\":\"2026-08-21T00:00:00Z\"}".data(using: .utf8)!
        let valContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: valData)

        let record = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "3l3vbfz"),
            cid: try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"),
            value: valContainer
        )

        let row = RecordListModel.mapRecordRow(from: record, space: ref, repoDID: "did:plc:author456")
        #expect(row.uri == "at:space/did:plc:authority123/com.atproto.feed/main/did:plc:author456/app.bsky.feed.post/3l3vbfz")
        #expect(row.collection == "app.bsky.feed.post")
        #expect(row.rkey == "3l3vbfz")
        #expect(row.cid == "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        #expect(row.json.contains("\"text\""))
        #expect(row.json.contains("Hello"))
        #expect(row.blobRefs.isEmpty)
    }

    // MARK: - makeListRecordsURL Tests

    @Test("makeListRecordsURL constructs full URL with query parameters")
    func testMakeListRecordsURL() throws {
        let pdsHost = URL(string: "https://pds.example.com")!
        let ref = try SpaceRef(uriString: "at:space/did:plc:authority123/com.atproto.feed/main")

        let url = try #require(RecordListModel.makeListRecordsURL(
            pdsHost: pdsHost,
            space: ref,
            repoDID: "did:plc:author456",
            collection: "app.bsky.feed.post",
            cursor: "cur123",
            limit: 50
        ))

        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.scheme == "https")
        #expect(comps.host == "pds.example.com")
        #expect(comps.path == "/xrpc/com.atproto.space.listRecords")

        let queryMap = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(queryMap["space"] == ref.uriString())
        #expect(queryMap["repo"] == "did:plc:author456")
        #expect(queryMap["collection"] == "app.bsky.feed.post")
        #expect(queryMap["cursor"] == "cur123")
        #expect(queryMap["limit"] == "50")
    }

    @Test("makeGetLatestCommitURL constructs full URL")
    func testMakeGetLatestCommitURL() throws {
        let pdsHost = URL(string: "https://pds.example.com")!
        let ref = try SpaceRef(uriString: "at:space/did:plc:authority123/com.atproto.feed/main")

        let url = try #require(RecordListModel.makeGetLatestCommitURL(
            pdsHost: pdsHost,
            space: ref,
            repoDID: "did:plc:author456"
        ))

        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.path == "/xrpc/com.atproto.space.getLatestCommit")
        let queryMap = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(queryMap["space"] == ref.uriString())
        #expect(queryMap["repo"] == "did:plc:author456")
    }

    // MARK: - Pagination and Error Tests

    @Test("fetchAllRecords accumulates across pages with cursor")
    func testFetchAllRecordsPagination() async throws {
        let tracker = TestCallTracker()

        let rec1 = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "1"),
            cid: try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"),
            value: nil
        )
        let rec2 = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "2"),
            cid: try CIDString(cidString: "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"),
            value: nil
        )
        let rec3 = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.like"),
            rkey: try RecordKey(keyString: "3"),
            cid: try CIDString(cidString: "bafyreid7qjxf7f4pszgnjj6x7v7dcxpehbxvqfxvlazmnhp26g5qbgzxqe"),
            value: nil
        )

        let out1 = ComAtprotoSpaceListRecords.Output(cursor: "cursor_page2", records: [rec1, rec2])
        let out2 = ComAtprotoSpaceListRecords.Output(cursor: nil, records: [rec3])

        let data1 = try JSONEncoder().encode(out1)
        let data2 = try JSONEncoder().encode(out2)

        let records = try await RecordListModel.fetchAllRecords { cursor in
            await tracker.record(cursor: cursor)
            if cursor == nil {
                return (200, data1)
            } else if cursor == "cursor_page2" {
                return (200, data2)
            } else {
                return (400, Data())
            }
        }

        #expect(records.count == 3)
        #expect(records[0].rkey.description == "1")
        #expect(records[1].rkey.description == "2")
        #expect(records[2].rkey.description == "3")
        let count = await tracker.count
        #expect(count == 2)
    }

    @Test("fetchAllRecords protects against duplicate cursor cycle loops")
    func testFetchAllRecordsCursorCycleProtection() async throws {
        let tracker = TestCallTracker()

        let rec1 = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "1"),
            cid: try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"),
            value: nil
        )
        let out = ComAtprotoSpaceListRecords.Output(cursor: "loop_cursor", records: [rec1])
        let data = try JSONEncoder().encode(out)

        let records = try await RecordListModel.fetchAllRecords { cursor in
            await tracker.record(cursor: cursor)
            return (200, data)
        }

        #expect(records.count == 2) // page 0 (cursor nil) + page 1 (cursor "loop_cursor"), then detected duplicate and stops
        let count = await tracker.count
        #expect(count == 2)
    }

    @Test("fetchAllRecords parses and preserves exact raw error code, message, and classification")
    func testFetchAllRecordsErrorPropagation() async throws {
        let errorJSON = """
        {
          "error": "RepoNotFound",
          "message": "Repository did:plc:123 not found in space"
        }
        """.data(using: .utf8)!

        do {
            _ = try await RecordListModel.fetchAllRecords { _ in
                (404, errorJSON)
            }
            Issue.record("Expected fetchAllRecords to throw")
        } catch let xrpc as ATProtoXRPCError {
            #expect(xrpc.error == "RepoNotFound")
            #expect(xrpc.message == "Repository did:plc:123 not found in space")
            #expect(xrpc.statusCode == 404)
            #expect(xrpc.errorDescription == "RepoNotFound: Repository did:plc:123 not found in space")

            let state = RecordListModel.classifyError(xrpc)
            #expect(state == .repoNotFound("RepoNotFound: Repository did:plc:123 not found in space"))
        } catch {
            Issue.record("Expected ATProtoXRPCError, got \(error)")
        }
    }

    // MARK: - Error Classification Tests

    @Test("classifyError categorizes RepoNotFound, Tombstone, Reconsent, TokenRejected, AuthorizationRefused, and General")
    func testClassifyError() {
        let repoErr = ATProtoXRPCError(error: "RepoNotFound", message: "Not found", statusCode: 404)
        let state1 = RecordListModel.classifyError(repoErr)
        #expect(state1 == .repoNotFound("RepoNotFound: Not found"))

        let spaceErr = ATProtoXRPCError(error: "SpaceNotFound", message: "Deleted", statusCode: 404)
        let state2 = RecordListModel.classifyError(spaceErr)
        #expect(state2 == .general("SpaceNotFound: Deleted"))

        let deleted = ATProtoXRPCError(error: "SpaceDeleted", message: "Deleted", statusCode: 400)
        #expect(RecordListModel.classifyError(deleted) == .tombstone("SpaceDeleted: Deleted"))
        let unrelated = ATProtoXRPCError(error: "ServerError", message: "Space was deleted upstream", statusCode: 500)
        #expect(RecordListModel.classifyError(unrelated) == .general("ServerError: Space was deleted upstream"))

        let tokenErr = ATProtoXRPCError(error: "InvalidDelegationToken", message: "Token rejected", statusCode: 401)
        let stateToken = RecordListModel.classifyError(tokenErr)
        #expect(stateToken == .tokenRejected("InvalidDelegationToken: Token rejected"))

        let authRefusedErr = ATProtoXRPCError(error: "UserNotAuthorized", message: "Access denied", statusCode: 403)
        let stateAuthRefused = RecordListModel.classifyError(authRefusedErr)
        #expect(stateAuthRefused == .authorizationRefused("UserNotAuthorized: Access denied"))

        let authErr = ATProtoXRPCError(error: "MissingScope", message: "Scope required", statusCode: 403)
        let state3 = RecordListModel.classifyError(authErr)
        #expect(state3 == .reconsentNeeded("MissingScope: Scope required"))

        let genericErr = ATProtoXRPCError(error: "Unknown", message: "Internal server error", statusCode: 500)
        let state4 = RecordListModel.classifyError(genericErr)
        #expect(state4 == .general("Unknown: Internal server error"))
    }

    // MARK: - Blob Fallback Gating & Incremental Mutation Tests

    @Test("extractBlobEntries skips JSON fallback for blob-free and valid blob records, and uses fallback when toData throws")
    func testExtractBlobEntriesJSONFallbackGating() throws {
        struct SyntheticToDataFailure: Error {}

        let blobFreeData = try #require("{\"text\":\"no blobs here\",\"count\":42}".data(using: .utf8))
        let blobFreeContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: blobFreeData)

        var fallbackCount = 0
        let emptyEntries = RecordListModel.extractBlobEntries(
            from: blobFreeContainer,
            toData: { try $0.toData() },
            onJSONFallback: { fallbackCount += 1 }
        )
        #expect(emptyEntries.isEmpty)
        #expect(fallbackCount == 0)

        let validCID = "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
        let blobJSON = """
        {
          "$type": "app.bsky.feed.post",
          "embed": {
            "image": {
              "$type": "blob",
              "ref": { "$link": "\(validCID)" },
              "mimeType": "image/jpeg",
              "size": 1024
            }
          }
        }
        """
        let blobContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: Data(blobJSON.utf8))

        let normalEntries = RecordListModel.extractBlobEntries(
            from: blobContainer,
            toData: { try $0.toData() },
            onJSONFallback: { fallbackCount += 1 }
        )
        #expect(normalEntries.count == 1)
        #expect(normalEntries.first?.cid == validCID)
        #expect(fallbackCount == 0)

        let fallbackEntries = RecordListModel.extractBlobEntries(
            from: blobContainer,
            toData: { _ in throw SyntheticToDataFailure() },
            onJSONFallback: { fallbackCount += 1 }
        )
        #expect(fallbackEntries.count == 1)
        #expect(fallbackEntries.first?.cid == validCID)
        #expect(fallbackEntries.first?.mimeType == "image/jpeg")
        #expect(fallbackEntries.first?.size == 1024)
        #expect(fallbackCount == 1)
    }

    @MainActor
    @Test("createRecord, putRecord, and deleteRecord update rows incrementally in sorted order without full reload")
    func testIncrementalMutationsPreserveSortedRows() async throws {
        let accountDID = "did:plc:alice123"
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: accountDID, handle: "alice.test", client: client, credentials: creds, authMode: .cab)

        let spaceItem = try SpaceItem(
            uriString: "at:space/\(accountDID)/space.swan.drive/self",
            accountDID: accountDID
        )
        let repo = RepoEntry(did: accountDID, rev: "rev1", hash: "hash1")
        let model = RecordListModel()

        let cid1 = try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        let cid2 = try CIDString(cidString: "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm")
        let cid3 = try CIDString(cidString: "bafyreid7qjxf7f4pszgnjj6x7v7dcxpehbxvqfxvlazmnhp26g5qbgzxqe")

        let initialPostB = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "b"),
            cid: cid1,
            value: try RecordListModel.validateRecordJSON("{\"text\":\"Post B\"}", collection: "app.bsky.feed.post")
        )
        let initialLikeZ = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.like"),
            rkey: try RecordKey(keyString: "z"),
            cid: cid2,
            value: try RecordListModel.validateRecordJSON("{\"subject\":\"Like Z\"}", collection: "app.bsky.feed.like")
        )
        let commitRev1 = "3l3vbfz2zsk22"
        let commitRev2 = "3l3vbfz2zsk23"
        let commitRev3 = "3l3vbfz2zsk24"
        let commitRev4 = "3l3vbfz2zsk25"
        let commitRevs = [commitRev1, commitRev2, commitRev3, commitRev4]
        let repoDIDObj = try DID(didString: accountDID)
        let commits: [ComAtprotoSpaceDefs.Commit] = try commitRevs.enumerated().map { index, rev in
            ComAtprotoSpaceDefs.Commit(
                ver: 1,
                repo: repoDIDObj,
                space: spaceItem.ref,
                rev: try TID(tidString: rev),
                data: Bytes(data: Data([UInt8(index + 1), 2, 3]))
            )
        }

        let listTracker = TestCallTracker()
        let commitTracker = TestCallTracker()
        let listRecords: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?) = { cursor in
            await listTracker.record(cursor: cursor)
            return (200, ComAtprotoSpaceListRecords.Output(cursor: nil, records: [initialPostB, initialLikeZ]))
        }
        let getCommit: @Sendable () async throws -> (responseCode: Int, output: ComAtprotoSpaceGetLatestCommit.Output?) = {
            let callIndex = await commitTracker.count
            await commitTracker.record(cursor: nil)
            let commit = commits[min(callIndex, commits.count - 1)]
            return (200, ComAtprotoSpaceGetLatestCommit.Output(commit: commit))
        }

        await model.load(
            space: spaceItem,
            repo: repo,
            account: account,
            clientListRecords: listRecords,
            clientGetLatestCommit: getCommit
        )
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.like/z",
            "app.bsky.feed.post/b"
        ])
        #expect(model.commit?.rev == commitRev1)
        #expect(await listTracker.count == 1)
        #expect(await commitTracker.count == 1)

        // Create inserts in sorted position without re-listing, and refreshes commit
        let createdURI = try ATProtocolURI(uriString: "at://\(accountDID)/app.bsky.feed.post/a")
        _ = try await model.createRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: "a",
            jsonText: "{\"text\":\"Post A\"}",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceCreateRecord.Output(uri: createdURI, cid: cid2)) },
            clientListRecords: listRecords,
            clientGetLatestCommit: getCommit
        )
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.like/z",
            "app.bsky.feed.post/a",
            "app.bsky.feed.post/b"
        ])
        #expect(model.rows[1].cid == cid2.description)
        #expect(model.rows[1].json.contains("Post A"))
        #expect(model.commit?.rev == commitRev2)
        #expect(await listTracker.count == 1)
        #expect(await commitTracker.count == 2)

        // Put replaces row in place and preserves sorted order without re-listing, and refreshes commit
        _ = try await model.putRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: "a",
            jsonText: "{\"text\":\"Post A Updated\"}",
            account: account,
            transport: { _ in (200, ComAtprotoSpacePutRecord.Output(uri: createdURI, cid: cid3)) },
            clientListRecords: listRecords,
            clientGetLatestCommit: getCommit
        )
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.like/z",
            "app.bsky.feed.post/a",
            "app.bsky.feed.post/b"
        ])
        #expect(model.rows[1].cid == cid3.description)
        #expect(model.rows[1].json.contains("Post A Updated"))
        #expect(model.commit?.rev == commitRev3)
        #expect(await listTracker.count == 1)
        #expect(await commitTracker.count == 3)

        // Delete removes target row without re-listing, and refreshes commit
        _ = try await model.deleteRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: "b",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceDeleteRecord.Output()) },
            clientListRecords: listRecords,
            clientGetLatestCommit: getCommit
        )
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.like/z",
            "app.bsky.feed.post/a"
        ])
        #expect(model.commit?.rev == commitRev4)
        #expect(await listTracker.count == 1)
        #expect(await commitTracker.count == 4)

        // If commit refresh fails during an incremental mutation, stale commit is invalidated to nil
        _ = try await model.deleteRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.like",
            rkey: "z",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceDeleteRecord.Output()) },
            clientListRecords: listRecords,
            clientGetLatestCommit: { (500, nil) }
        )
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.post/a"
        ])
        #expect(model.commit == nil)
        #expect(await listTracker.count == 1)
    }

    @MainActor
    @Test("Pre-mutation load returning after successful writes preserves mutations and does not restore stale commit")
    func testPreMutationLoadReturningAfterWritesPreservesMutationsAndCommit() async throws {
        let accountDID = "did:plc:alice123"
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: accountDID, handle: "alice.test", client: client, credentials: creds, authMode: .cab)

        let spaceItem = try SpaceItem(
            uriString: "at:space/\(accountDID)/space.swan.drive/self",
            accountDID: accountDID
        )
        let repo = RepoEntry(did: accountDID, rev: "rev1", hash: "hash1")
        let model = RecordListModel()

        let cid1 = try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        let cid2 = try CIDString(cidString: "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm")
        let cid3 = try CIDString(cidString: "bafyreid7qjxf7f4pszgnjj6x7v7dcxpehbxvqfxvlazmnhp26g5qbgzxqe")

        let stalePostB = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "b"),
            cid: cid1,
            value: try RecordListModel.validateRecordJSON("{\"text\":\"Post B Stale\"}", collection: "app.bsky.feed.post")
        )
        let staleLikeZ = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.like"),
            rkey: try RecordKey(keyString: "z"),
            cid: cid2,
            value: try RecordListModel.validateRecordJSON("{\"subject\":\"Like Z Stale\"}", collection: "app.bsky.feed.like")
        )

        let repoDIDObj = try DID(didString: accountDID)
        let staleCommit = ComAtprotoSpaceDefs.Commit(
            ver: 1,
            repo: repoDIDObj,
            space: spaceItem.ref,
            rev: try TID(tidString: "3l3vbfz2zsk22"),
            data: Bytes(data: Data([1, 1, 1]))
        )
        let postWriteCommit = ComAtprotoSpaceDefs.Commit(
            ver: 1,
            repo: repoDIDObj,
            space: spaceItem.ref,
            rev: try TID(tidString: "3l3vbfz2zsk25"),
            data: Bytes(data: Data([5, 5, 5]))
        )

        let gate = RecordLoadGate()
        let listTracker = TestCallTracker()
        let listRecords: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, output: ComAtprotoSpaceListRecords.Output?) = { cursor in
            await listTracker.record(cursor: cursor)
            await gate.markLoadStartedAndWaitForRelease()
            return (200, ComAtprotoSpaceListRecords.Output(cursor: nil, records: [stalePostB, staleLikeZ]))
        }

        // Start a pre-mutation load that suspends until released
        let inFlightLoad = Task {
            await model.load(
                space: spaceItem,
                repo: repo,
                account: account,
                clientListRecords: listRecords,
                clientGetLatestCommit: { (200, ComAtprotoSpaceGetLatestCommit.Output(commit: staleCommit)) }
            )
        }
        await gate.waitUntilLoadStarted()

        // Perform create, update, and delete while the pre-mutation load is still in flight
        let createdURI = try ATProtocolURI(uriString: "at://\(accountDID)/app.bsky.feed.post/a")
        let updatedURI = try ATProtocolURI(uriString: "at://\(accountDID)/app.bsky.feed.post/b")

        _ = try await model.createRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: "a",
            jsonText: "{\"text\":\"Post A Created\"}",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceCreateRecord.Output(uri: createdURI, cid: cid2)) },
            clientListRecords: listRecords,
            clientGetLatestCommit: { (200, ComAtprotoSpaceGetLatestCommit.Output(commit: postWriteCommit)) }
        )

        _ = try await model.putRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: "b",
            jsonText: "{\"text\":\"Post B Updated\"}",
            account: account,
            transport: { _ in (200, ComAtprotoSpacePutRecord.Output(uri: updatedURI, cid: cid3)) },
            clientListRecords: listRecords,
            clientGetLatestCommit: { (200, ComAtprotoSpaceGetLatestCommit.Output(commit: postWriteCommit)) }
        )

        _ = try await model.deleteRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.like",
            rkey: "z",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceDeleteRecord.Output()) },
            clientListRecords: listRecords,
            clientGetLatestCommit: { (200, ComAtprotoSpaceGetLatestCommit.Output(commit: postWriteCommit)) }
        )

        // Now allow the pre-mutation load to complete after all writes have succeeded
        await gate.release()
        await inFlightLoad.value

        #expect(model.isLoading == false)
        #expect(await listTracker.count == 1)
        #expect(model.rows.map { "\($0.collection)/\($0.rkey)" } == [
            "app.bsky.feed.post/a",
            "app.bsky.feed.post/b"
        ])
        #expect(model.rows[0].cid == cid2.description)
        #expect(model.rows[0].json.contains("Post A Created"))
        #expect(model.rows[1].cid == cid3.description)
        #expect(model.rows[1].json.contains("Post B Updated"))
        #expect(model.commit?.rev == "3l3vbfz2zsk25")
    }

    @MainActor
    @Test("createRecord falls back to full load when response URI omits record key")
    func testCreateRecordFallsBackToLoadWhenRKeyMissing() async throws {
        let accountDID = "did:plc:alice123"
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: accountDID, handle: "alice.test", client: client, credentials: creds, authMode: .cab)

        let spaceItem = try SpaceItem(
            uriString: "at:space/\(accountDID)/space.swan.drive/self",
            accountDID: accountDID
        )
        let repo = RepoEntry(did: accountDID, rev: "rev1", hash: "hash1")
        let model = RecordListModel()

        let cid = try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        let incompleteURI = try ATProtocolURI(uriString: "at://\(accountDID)/app.bsky.feed.post")
        let fallbackRecord = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "servergen1"),
            cid: cid,
            value: try RecordListModel.validateRecordJSON("{\"text\":\"From Fallback\"}", collection: "app.bsky.feed.post")
        )
        let signedCommit = ComAtprotoSpaceDefs.Commit(
            ver: 1,
            repo: try DID(didString: accountDID),
            space: spaceItem.ref,
            rev: try TID(tidString: "3l3vbfz2zsk22"),
            data: Bytes(data: Data([1]))
        )

        let listTracker = TestCallTracker()
        let commitTracker = TestCallTracker()

        _ = try await model.createRecord(
            space: spaceItem,
            repo: repo,
            collection: "app.bsky.feed.post",
            rkey: nil,
            jsonText: "{\"text\":\"From Fallback\"}",
            account: account,
            transport: { _ in (200, ComAtprotoSpaceCreateRecord.Output(uri: incompleteURI, cid: cid)) },
            clientListRecords: { cursor in
                await listTracker.record(cursor: cursor)
                return (200, ComAtprotoSpaceListRecords.Output(cursor: nil, records: [fallbackRecord]))
            },
            clientGetLatestCommit: {
                await commitTracker.record(cursor: nil)
                return (200, ComAtprotoSpaceGetLatestCommit.Output(commit: signedCommit))
            }
        )

        #expect(await listTracker.count == 1)
        #expect(await commitTracker.count == 1)
        #expect(model.rows.count == 1)
        #expect(model.rows.first?.rkey == "servergen1")
    }
}

extension RecordListModel {
    /// Extracts blob references (CIDs / links) from a JSON string or value container where `$type` or type indicates blob.
    nonisolated static func extractBlobRefs(from container: ATProtocolUnknown?) -> [String] {
        extractBlobEntries(from: container).map(\.cid)
    }

    /// Builds the full XRPC URL for `com.atproto.space.listRecords` on a member's PDS host.
    nonisolated static func makeListRecordsURL(
        pdsHost: URL,
        space: SpaceRef,
        repoDID: String,
        collection: String? = nil,
        cursor: String? = nil,
        limit: Int? = nil
    ) -> URL? {
        guard var components = URLComponents(url: pdsHost, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        path += "/xrpc/com.atproto.space.listRecords"
        components.path = path

        var queryItems = [
            URLQueryItem(name: "space", value: space.uriString()),
            URLQueryItem(name: "repo", value: repoDID)
        ]

        if let collection, !collection.isEmpty {
            queryItems.append(URLQueryItem(name: "collection", value: collection))
        }
        if let cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if let limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(limit)))
        }

        components.queryItems = queryItems
        return components.url
    }

    /// Builds the full XRPC URL for `com.atproto.space.getLatestCommit` on a member's PDS host.
    nonisolated static func makeGetLatestCommitURL(
        pdsHost: URL,
        space: SpaceRef,
        repoDID: String
    ) -> URL? {
        guard var components = URLComponents(url: pdsHost, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var path = components.path
        if path.hasSuffix("/") {
            path.removeLast()
        }
        path += "/xrpc/com.atproto.space.getLatestCommit"
        components.path = path

        components.queryItems = [
            URLQueryItem(name: "space", value: space.uriString()),
            URLQueryItem(name: "repo", value: repoDID)
        ]

        return components.url
    }

    /// Pure pagination helper: repeatedly invokes `fetchPage` following `output.cursor` until nil,
    /// decoding `ComAtprotoSpaceListRecords.Output` and protecting against duplicate-cursor loops.
    nonisolated static func fetchAllRecords(
        fetchPage: @Sendable (_ cursor: String?) async throws -> (responseCode: Int, data: Data)
    ) async throws -> [ComAtprotoSpaceListRecords.Record] {
        var allRecords: [ComAtprotoSpaceListRecords.Record] = []
        var nextCursor: String?
        var seenCursors = Set<String>()

        while true {
            let (statusCode, data) = try await fetchPage(nextCursor)

            guard (200...299).contains(statusCode) else {
                if let genericError = ATProtoErrorParser.parseGeneric(data: data, statusCode: statusCode) {
                    throw genericError
                }
                throw ATProtoXRPCError(
                    error: "XRPCError_\(statusCode)",
                    message: "HTTP \(statusCode)",
                    statusCode: statusCode
                )
            }

            let output = try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: data)
            allRecords.append(contentsOf: output.records)

            guard let cursor = output.cursor, !cursor.isEmpty else {
                break
            }

            if seenCursors.contains(cursor) {
                break
            }
            seenCursors.insert(cursor)
            nextCursor = cursor
        }

        return allRecords
    }
}
