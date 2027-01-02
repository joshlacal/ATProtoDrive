//
//  RecordListModelPipelineTests.swift
//  ATProtoDriveTests
//

import CoreServices
import CryptoKit
import Darwin
import DriveCore
import Foundation
@testable import Petrel
import PetrelCrypto
import Testing
@testable import ATProtoDrive

@Suite("RecordListModel Pipeline and Routing Tests")
struct RecordListModelPipelineTests {

    @Test("Dual-path routing: own repo exclusively invokes clientListRecords and clientGetLatestCommit")
    func testOwnRepoRoutingExclusivity() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:alice123/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")

        let clientRecordsCalled = TestCallTracker()
        let clientCommitCalled = TestCallTracker()
        let didResolverCalled = TestCallTracker()
        let credentialGetCalled = TestCallTracker()

        let rec = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "1"),
            cid: try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"),
            value: nil
        )

        let signedCommit = ComAtprotoSpaceDefs.Commit(ver: 1, repo: try DID(didString: "did:plc:alice123"), space: try SpaceRef(uriString: "at:space/did:plc:alice123/com.example.test/shared"), rev: try TID(tidString: "3l3vbfz2zsk22"), data: Bytes(data: Data([1, 2, 3])))

        let (records, commit) = try await RecordListModel.loadRecordsPipeline(
            space: spaceItem,
            repo: ownRepo,
            accountDID: "did:plc:alice123",
            clientListRecords: { _ in
                await clientRecordsCalled.record(cursor: nil)
                return (200, ComAtprotoSpaceListRecords.Output(cursor: nil, records: [rec]))
            },
            clientGetLatestCommit: {
                await clientCommitCalled.record(cursor: nil)
                return (200, ComAtprotoSpaceGetLatestCommit.Output(commit: signedCommit))
            },
            resolveDIDToPDS: { _ in
                await didResolverCalled.record(cursor: nil)
                return URL(string: "https://foreign.pds")!
            },
            credentialGet: { _, _ in
                await credentialGetCalled.record(cursor: nil)
                return (200, Data())
            }
        )

        #expect(records.count == 1)
        #expect(commit.rev == "3l3vbfz2zsk22")
        #expect(commit.hash == Data([1, 2, 3]).base64EncodedString())

        let clientRecCount = await clientRecordsCalled.count
        let clientComCount = await clientCommitCalled.count
        let didResCount = await didResolverCalled.count
        let credGetCount = await credentialGetCalled.count

        #expect(clientRecCount == 1)
        #expect(clientComCount == 1)
        #expect(didResCount == 0)
        #expect(credGetCount == 0)
    }

    @Test("Dual-path routing: foreign repo exclusively invokes resolveDIDToPDS and credentialGet")
    func testForeignRepoRoutingExclusivity() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:alice123/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev2", hash: "hash2")

        let clientRecordsCalled = TestCallTracker()
        let clientCommitCalled = TestCallTracker()
        let didResolverCalled = TestCallTracker()
        let credentialGetCalled = TestCallTracker()

        let fixture = try TestSTARFixtureHelper.makeFixture(
            authorDID: foreignRepo.did, spaceURI: spaceItem.ref.uriString()
        )
        let verified = try SpaceSTAR.verify(archive: fixture.archive, space: fixture.spaceRef, repo: foreignRepo.did)

        let (records, commit) = try await RecordListModel.loadRecordsPipeline(
            space: spaceItem,
            repo: foreignRepo,
            accountDID: "did:plc:alice123",
            clientListRecords: { _ in
                await clientRecordsCalled.record(cursor: nil)
                return (200, nil)
            },
            clientGetLatestCommit: {
                await clientCommitCalled.record(cursor: nil)
                return (200, nil)
            },
            resolveDIDToPDS: { did in
                await didResolverCalled.record(cursor: did)
                return URL(string: "https://bob.pds.example.com")!
            },
            credentialGet: { url, _ in
                await credentialGetCalled.record(cursor: url.absoluteString)
                #expect(url.path == "/xrpc/com.atproto.space.getRepo")
                return (200, fixture.archive)
            }
        )

        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.value != nil })
        #expect(commit.rev == verified.revision)
        #expect(commit.hash == verified.data.base64EncodedString())

        let clientRecCount = await clientRecordsCalled.count
        let clientComCount = await clientCommitCalled.count
        let didResCount = await didResolverCalled.count
        let credGetCount = await credentialGetCalled.count

        #expect(clientRecCount == 0)
        #expect(clientComCount == 0)
        #expect(didResCount == 1)
        #expect(credGetCount == 1) // One authenticated, complete snapshot
    }

    @Test("Model load handles foreign archive non-2xx failure without partial publication")
    @MainActor
    func testForeignCommitRawErrorInModelLoad() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:alice123/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev2", hash: "hash2")

        let errorJSON = """
        {
          "error": "RepoNotFound",
          "message": "Member repo does not exist"
        }
        """.data(using: .utf8)!


        let model = RecordListModel()
        await model.load(
            space: spaceItem,
            repo: foreignRepo,
            accountDID: "did:plc:alice123",
            clientListRecords: { _ in (200, nil) },
            clientGetLatestCommit: { (200, nil) },
            resolveDIDToPDS: { _ in URL(string: "https://bob.pds")! },
            credentialGet: { url, _ in
                #expect(url.path == "/xrpc/com.atproto.space.getRepo")
                return (404, errorJSON)
            }
        )

        #expect(model.commit == nil)
        #expect(model.rows.isEmpty)
        #expect(model.error == "RepoNotFound: Member repo does not exist")
        #expect(model.errorState == .repoNotFound("RepoNotFound: Member repo does not exist"))
    }

    @Test("A tampered foreign archive cannot publish records or a commit")
    @MainActor
    func testForeignArchiveRejectsPartialPublication() async throws {
        let fixture = try TestSTARFixtureHelper.makeFixture(authorDID: "did:plc:bob456")
        let space = try SpaceItem(uriString: fixture.spaceRef.uriString(), accountDID: "did:plc:alice123")
        var corrupt = fixture.archive
        corrupt[corrupt.count - 1] ^= 1
        let response = corrupt
        let model = RecordListModel()
        await model.load(
            space: space,
            repo: RepoEntry(did: "did:plc:bob456", rev: TestCARFixtureHelper.revision, hash: "unused"),
            accountDID: "did:plc:alice123",
            clientListRecords: { _ in Issue.record("Unexpected owner transport"); return (200, nil) },
            clientGetLatestCommit: { Issue.record("Unexpected owner transport"); return (200, nil) },
            resolveDIDToPDS: { _ in URL(string: "https://bob.pds.example.com")! },
            credentialGet: { _, _ in (200, response) }
        )
        #expect(model.rows.isEmpty)
        #expect(model.commit == nil)
        #expect(model.errorState != nil)
    }

    @Test("Model load handles own repo commit thrown error: sets errorState and leaves commit == nil")
    @MainActor
    func testOwnCommitThrownErrorInModelLoad() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:alice123/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")

        let rec = ComAtprotoSpaceListRecords.Record(
            collection: try NSID(nsidString: "app.bsky.feed.post"),
            rkey: try RecordKey(keyString: "1"),
            cid: try CIDString(cidString: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"),
            value: nil
        )

        let model = RecordListModel()
        await model.load(
            space: spaceItem,
            repo: ownRepo,
            accountDID: "did:plc:alice123",
            clientListRecords: { _ in
                (200, ComAtprotoSpaceListRecords.Output(cursor: nil, records: [rec]))
            },
            clientGetLatestCommit: {
                throw ATProtoXRPCError(
                    error: "XRPCError_500",
                    message: "Internal server error during commit fetch",
                    statusCode: 500
                )
            },
            resolveDIDToPDS: { _ in URL(string: "https://foreign.pds")! },
            credentialGet: { _, _ in (200, Data()) }
        )

        #expect(model.commit == nil)
        #expect(model.rows.isEmpty)
        #expect(model.error == "XRPCError_500: Internal server error during commit fetch")
        #expect(model.errorState == .general("XRPCError_500: Internal server error during commit fetch"))
    }

    @Test("RecordRow JSON pretty printing produces exact canonical byte-for-byte formatted JSON")
    func testPrettyJSONDeterministicOutput() throws {
        let postJSON = """
        {
          "z_last": "last",
          "a_first": "first",
          "nested": {
            "c_item": 3,
            "a_item": 1,
            "b_item": 2
          },
          "url": "https://example.com/a/b/c"
        }
        """
        let data = try #require(postJSON.data(using: .utf8))
        let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: data)

        let pretty = RecordListModel.formatPrettyJSON(from: container)

        // Exact expected canonical formatted JSON with 2-space indentation and alphabetical key ordering
        let expectedJSON = """
        {
          "a_first" : "first",
          "nested" : {
            "a_item" : 1,
            "b_item" : 2,
            "c_item" : 3
          },
          "url" : "https://example.com/a/b/c",
          "z_last" : "last"
        }
        """

        #expect(pretty == expectedJSON)

        // Decode back and verify round-trip semantic equality
        let redecoded = try JSONDecoder().decode(ATProtocolUnknown.self, from: pretty.data(using: .utf8)!)
        #expect(redecoded == container)
    }

    @Test("Blob refs extraction handles multiple blob attachments")
    func testBlobRefsMultiple() throws {
        let multiBlobJSON = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Two images",
          "embed": {
            "$type": "app.bsky.embed.images",
            "images": [
              {
                "image": {
                  "$type": "blob",
                  "ref": {
                    "$link": "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
                  },
                  "mimeType": "image/png",
                  "size": 1000
                }
              },
              {
                "image": {
                  "$type": "blob",
                  "ref": {
                    "$link": "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"
                  },
                  "mimeType": "image/jpeg",
                  "size": 2000
                }
              }
            ]
          }
        }
        """
        let data = try #require(multiBlobJSON.data(using: .utf8))
        let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: data)

        let blobs = RecordListModel.extractBlobRefs(from: container)
        #expect(blobs.count == 2)
        #expect(blobs.contains("bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"))
        #expect(blobs.contains("bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm"))
    }

    // MARK: - Task 11: Blob Fetch Dual Routing & Context Menu Helper Tests

    @Test("Dual-path blob routing: own repo exclusively invokes clientGetBlob")
    func testGetBlobOwnRepoRoutingExclusivity() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")
        let expectedData = Data("hello blob data".utf8)
        let targetCID = CID.fromBlob(expectedData).string

        let clientGetBlobCalled = TestCallTracker()
        let didResolverCalled = TestCallTracker()
        let credentialGetCalled = TestCallTracker()

        let fetchedData = try await RecordListModel.getBlobPipeline(
            space: spaceItem,
            repo: ownRepo,
            cid: targetCID,
            accountDID: "did:plc:alice123",
            clientGetBlob: { cid in
                await clientGetBlobCalled.record(cursor: nil)
                #expect(cid == targetCID)
                return (200, expectedData)
            },
            resolveDIDToPDS: { _ in
                await didResolverCalled.record(cursor: nil)
                return URL(string: "https://pds.example.com")!
            },
            credentialGet: { _, _ in
                await credentialGetCalled.record(cursor: nil)
                return (200, Data())
            }
        )

        #expect(fetchedData == expectedData)
        let clientBlobCount = await clientGetBlobCalled.count
        let didResCount = await didResolverCalled.count
        let credGetCount = await credentialGetCalled.count

        #expect(clientBlobCount == 1)
        #expect(didResCount == 0)
        #expect(credGetCount == 0)
    }

    @Test("Dual-path blob routing: foreign repo exclusively invokes resolveDIDToPDS and credentialGet")
    func testGetBlobForeignRepoRoutingExclusivity() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev1", hash: "hash1")
        let expectedData = Data("foreign blob content".utf8)
        let targetCID = CID.fromBlob(expectedData).string

        let clientGetBlobCalled = TestCallTracker()
        let didResolverCalled = TestCallTracker()
        let credentialGetCalled = TestCallTracker()

        let fetchedData = try await RecordListModel.getBlobPipeline(
            space: spaceItem,
            repo: foreignRepo,
            cid: targetCID,
            accountDID: "did:plc:alice123",
            clientGetBlob: { _ in
                await clientGetBlobCalled.record(cursor: nil)
                return (200, Data())
            },
            resolveDIDToPDS: { did in
                await didResolverCalled.record(cursor: nil)
                #expect(did == "did:plc:bob456")
                return URL(string: "https://bob.pds.place")!
            },
            credentialGet: { url, spaceRef in
                await credentialGetCalled.record(cursor: nil)
                #expect(spaceRef == spaceItem.ref)
                #expect(url.host == "bob.pds.place")
                #expect(url.path.contains("/xrpc/com.atproto.space.getBlob"))
                let query = url.query ?? ""
                #expect(query.contains("space=at%3Aspace%2Fdid%3Aplc%3Aspace1%2Fcom.atproto.feed%2Fmain") || query.contains("space=at:space/did:plc:space1/com.atproto.feed/main"))
                #expect(query.contains("repo=did:plc:bob456") || query.contains("repo=did%3Aplc%3Abob456"))
                #expect(query.contains("cid=\(targetCID)"))
                return (200, expectedData)
            }
        )

        #expect(fetchedData == expectedData)
        let clientBlobCount = await clientGetBlobCalled.count
        let didResCount = await didResolverCalled.count
        let credGetCount = await credentialGetCalled.count

        #expect(clientBlobCount == 0)
        #expect(didResCount == 1)
        #expect(credGetCount == 1)
    }

    @Test("makeGetBlobURL constructs valid XRPC query parameters")
    func testMakeGetBlobURL() throws {
        let spaceRef = try SpaceRef(uriString: "at:space/did:plc:space1/com.atproto.feed/main")
        let pdsHost = URL(string: "https://pds.example.com/subpath/")!
        let blobURL = try #require(RecordListModel.makeGetBlobURL(
            pdsHost: pdsHost,
            space: spaceRef,
            repoDID: "did:plc:alice",
            cid: "bafyreih321"
        ))

        #expect(blobURL.scheme == "https")
        #expect(blobURL.host == "pds.example.com")
        #expect(blobURL.path == "/subpath/xrpc/com.atproto.space.getBlob")
        let query = try #require(blobURL.query)
        #expect(query.contains("space="))
        #expect(query.contains("repo=did%3Aplc%3Aalice") || query.contains("repo=did:plc:alice"))
        #expect(query.contains("cid=bafyreih321"))
    }

    @Test("BlobFileHelper derives correct extensions and suggested filenames")
    func testBlobFileHelperExtensions() throws {
        #expect(BlobFileHelper.fileExtension(forMimeType: "image/png") == "png")
        #expect(BlobFileHelper.fileExtension(forMimeType: "image/jpeg") == "jpeg" || BlobFileHelper.fileExtension(forMimeType: "image/jpeg") == "jpg")
        #expect(BlobFileHelper.fileExtension(forMimeType: "application/json") == "json")
        #expect(BlobFileHelper.fileExtension(forMimeType: "application/pdf") == "pdf")
        #expect(BlobFileHelper.fileExtension(forMimeType: "text/plain") == "txt")
        #expect(BlobFileHelper.fileExtension(forMimeType: nil) == nil)
        #expect(BlobFileHelper.fileExtension(forMimeType: "") == nil)

        let filenamePNG = BlobFileHelper.suggestedFilename(cid: "bafy123", mimeType: "image/png")
        #expect(filenamePNG == "bafy123.png")

        let filenameUnknown = BlobFileHelper.suggestedFilename(cid: "bafy123", mimeType: nil)
        #expect(filenameUnknown == "bafy123")
    }

    @Test("BlobFileHelper writes temp file atomically with proper extension")
    func testBlobFileHelperWriteTemp() throws {
        let testData = Data("temporary file content test".utf8)
        let tempURL = try BlobFileHelper.writeTempFile(
            cid: "bafytesttemp123",
            mimeType: "text/plain",
            data: testData
        )
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        #expect(tempURL.lastPathComponent == "bafytesttemp123.txt")
        let readBack = try Data(contentsOf: tempURL)
        #expect(readBack == testData)
    }

    @Test("getBlobPipeline rejects invalid and unsupported CIDs before any network call")
    func testGetBlobPipelineRejectsInvalidAndUnsupportedCIDs() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev1", hash: "hash1")
        let dagCBORCID = CID.fromDAGCBOR(Data("dag-cbor".utf8)).string

        let clientGetBlobCalled = TestCallTracker()
        let didResolverCalled = TestCallTracker()
        let credentialGetCalled = TestCallTracker()

        for repo in [ownRepo, foreignRepo] {
            for badCID in ["../accounts.json", "foo/bar", "not-a-cid", ""] {
                do {
                    _ = try await RecordListModel.getBlobPipeline(
                        space: spaceItem,
                        repo: repo,
                        cid: badCID,
                        accountDID: "did:plc:alice123",
                        clientGetBlob: { _ in
                            await clientGetBlobCalled.record(cursor: nil)
                            return (200, Data("unexpected".utf8))
                        },
                        resolveDIDToPDS: { _ in
                            await didResolverCalled.record(cursor: nil)
                            return URL(string: "https://bob.pds.place")!
                        },
                        credentialGet: { _, _ in
                            await credentialGetCalled.record(cursor: nil)
                            return (200, Data("unexpected".utf8))
                        }
                    )
                    Issue.record("Expected invalidCID error for '\(badCID)'")
                } catch let error as BlobPayloadError {
                    guard case .invalidCID = error else {
                        Issue.record("Expected invalidCID for '\(badCID)', got \(error)")
                        continue
                    }
                }
            }

            do {
                _ = try await RecordListModel.getBlobPipeline(
                    space: spaceItem,
                    repo: repo,
                    cid: dagCBORCID,
                    accountDID: "did:plc:alice123",
                    clientGetBlob: { _ in
                        await clientGetBlobCalled.record(cursor: nil)
                        return (200, Data("unexpected".utf8))
                    },
                    resolveDIDToPDS: { _ in
                        await didResolverCalled.record(cursor: nil)
                        return URL(string: "https://bob.pds.place")!
                    },
                    credentialGet: { _, _ in
                        await credentialGetCalled.record(cursor: nil)
                        return (200, Data("unexpected".utf8))
                    }
                )
                Issue.record("Expected unsupportedCID error for DAG-CBOR CID")
            } catch let error as BlobPayloadError {
                guard case .unsupportedCID = error else {
                    Issue.record("Expected unsupportedCID for DAG-CBOR CID, got \(error)")
                    continue
                }
            }
        }

        #expect(await clientGetBlobCalled.count == 0)
        #expect(await didResolverCalled.count == 0)
        #expect(await credentialGetCalled.count == 0)
    }

    @Test("getBlobPipeline rejects SHA-256 digest mismatches for own and foreign repos")
    func testGetBlobPipelineRejectsDigestMismatch() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev1", hash: "hash1")

        let authenticData = Data("authentic blob bytes".utf8)
        let tamperedData = Data("tampered blob bytes!".utf8)
        let expectedCID = CID.fromBlob(authenticData).string

        for repo in [ownRepo, foreignRepo] {
            do {
                _ = try await RecordListModel.getBlobPipeline(
                    space: spaceItem,
                    repo: repo,
                    cid: expectedCID,
                    accountDID: "did:plc:alice123",
                    clientGetBlob: { _ in (200, tamperedData) },
                    resolveDIDToPDS: { _ in URL(string: "https://bob.pds.place")! },
                    credentialGet: { _, _ in (200, tamperedData) }
                )
                Issue.record("Expected cidDigestMismatch for repo \(repo.did)")
            } catch let error as BlobPayloadError {
                guard case .cidDigestMismatch(let cid, _, _) = error else {
                    Issue.record("Expected cidDigestMismatch for repo \(repo.did), got \(error)")
                    continue
                }
                #expect(cid == expectedCID)
            }
        }
    }

    @Test("BlobFileHelper.suggestedFilename sanitizes path traversal, separators, and NUL bytes")
    func testBlobFileHelperSuggestedFilenameSanitizesTraversal() {
        #expect(BlobFileHelper.suggestedFilename(cid: "../accounts.json", mimeType: "application/json") == "blob.json")
        #expect(BlobFileHelper.suggestedFilename(cid: "foo/bar", mimeType: nil) == "blob")
        #expect(BlobFileHelper.suggestedFilename(cid: "foo\\bar", mimeType: "image/png") == "blob.png")
        #expect(BlobFileHelper.suggestedFilename(cid: "bafy\0evil", mimeType: "text/plain") == "blob.txt")
        #expect(BlobFileHelper.suggestedFilename(cid: "..", mimeType: nil) == "blob")
        #expect(BlobFileHelper.suggestedFilename(cid: ".", mimeType: nil) == "blob")
        #expect(BlobFileHelper.suggestedFilename(cid: "", mimeType: "image/png") == "blob.png")
    }

    @Test("BlobFileHelper.writeTempFile rejects traversal inputs and symlink escapes without writing outside target directory")
    func testBlobFileHelperWriteTempRejectsTraversalAndSymlinkEscape() throws {
        let parentDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("atproto_blob_confinement_\(UUID().uuidString)", isDirectory: true)
        let targetDir = parentDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: parentDir)
        }

        let payload = Data("malicious payload".utf8)
        let traversalCIDs = [
            "../escape",
            "../../accounts.json",
            "foo/bar",
            "foo\\bar",
            "..",
            ".",
            "",
            "bafy\0evil"
        ]

        for badCID in traversalCIDs {
            #expect(throws: BlobFileHelperError.invalidFilenameComponent(badCID)) {
                _ = try BlobFileHelper.writeTempFile(
                    cid: badCID,
                    mimeType: "text/plain",
                    data: payload,
                    directory: targetDir
                )
            }
        }

        #expect(!FileManager.default.fileExists(atPath: parentDir.appendingPathComponent("escape.txt").path))
        #expect(!FileManager.default.fileExists(atPath: parentDir.appendingPathComponent("accounts.json.txt").path))
        let targetContents = try FileManager.default.contentsOfDirectory(atPath: targetDir.path)
        #expect(targetContents.isEmpty)

        // Pre-planted symlink inside targetDir pointing outside targetDir must be rejected
        let outsideFile = parentDir.appendingPathComponent("outside.txt")
        let symlinkInTarget = targetDir.appendingPathComponent("symlinkcid.txt")
        try FileManager.default.createSymbolicLink(at: symlinkInTarget, withDestinationURL: outsideFile)

        do {
            _ = try BlobFileHelper.writeTempFile(
                cid: "symlinkcid",
                mimeType: "text/plain",
                data: payload,
                directory: targetDir
            )
            Issue.record("Expected destinationOutsideDirectory for symlink escape")
        } catch let error as BlobFileHelperError {
            guard case .destinationOutsideDirectory = error else {
                Issue.record("Expected destinationOutsideDirectory, got \(error)")
                return
            }
        }
        #expect(!FileManager.default.fileExists(atPath: outsideFile.path))
    }
    @Test("BlobFileHelper saves blob data atomically and handles security-scoped access")
    func testBlobFileHelperSaveBlobData() throws {
        let testData = Data("verified synthesized blob content bytes".utf8)
        let destinationURL = FileManager.default.temporaryDirectory.appendingPathComponent("atproto_save_blob_test_\(UUID().uuidString).bin")
        defer {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        try BlobFileHelper.saveBlobData(testData, to: destinationURL)
        #expect(FileManager.default.fileExists(atPath: destinationURL.path))
        let readBack = try Data(contentsOf: destinationURL)
        #expect(readBack == testData)
        #expect(readBack.count == 39)
    }

    @Test("RecordMenuDescriptors.recordRowMenu wires exact labels to canonical model fields on isolated pasteboard and enforces delete gating")
    @MainActor
    func testRecordRowMenuDescriptorWiring() throws {
        let blob = BlobRefEntry(
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a",
            mimeType: "image/png",
            size: 12345
        )
        let record = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbfz",
            cid: "bafyreih321cid",
            json: "{\n  \"text\": \"Hello ATProto\"\n}",
            blobEntries: [blob]
        )

        let pasteboard = InMemoryPasteboard()
        var didCallDelete = false

        let menuItems = RecordMenuDescriptors.recordRowMenu(
            for: record,
            isOwnRepo: true,
            hasAccount: true,
            pasteboard: pasteboard,
            onDelete: { didCallDelete = true }
        )

        #expect(menuItems.count == 4)

        // Item 0: Copy at:// URI
        let uriItem = menuItems[0]
        #expect(uriItem.title == "Copy at:// URI")
        #expect(uriItem.systemImage == "link")
        #expect(uriItem.payload?() == record.uri)
        uriItem.action()
        #expect(pasteboard.readString() == record.uri)
        #expect(pasteboard.readString() == "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz")

        // Item 1: Copy CID
        let cidItem = menuItems[1]
        #expect(cidItem.title == "Copy CID")
        #expect(cidItem.systemImage == "doc.on.doc")
        #expect(cidItem.payload?() == record.cid)
        cidItem.action()
        #expect(pasteboard.readString() == record.cid)
        #expect(pasteboard.readString() == "bafyreih321cid")

        // Item 2: Copy JSON
        let jsonItem = menuItems[2]
        #expect(jsonItem.title == "Copy JSON")
        #expect(jsonItem.systemImage == "curlybraces")
        #expect(jsonItem.payload?() == record.json)
        jsonItem.action()
        #expect(pasteboard.readString() == record.json)
        #expect(pasteboard.readString() == "{\n  \"text\": \"Hello ATProto\"\n}")

        // Item 3: Delete Record
        let deleteItem = menuItems[3]
        #expect(deleteItem.title == "Delete Record")
        #expect(deleteItem.systemImage == "trash")
        #expect(deleteItem.isDestructive == true)
        #expect(deleteItem.isDividerBefore == true)
        #expect(deleteItem.isEnabled == true)
        deleteItem.action()
        #expect(didCallDelete == true)

        // Test disabled states for delete item
        let foreignMenu = RecordMenuDescriptors.recordRowMenu(
            for: record,
            isOwnRepo: false,
            hasAccount: true
        )
        #expect(foreignMenu[3].isEnabled == false)

        let noAccountMenu = RecordMenuDescriptors.recordRowMenu(
            for: record,
            isOwnRepo: true,
            hasAccount: false
        )
        #expect(noAccountMenu[3].isEnabled == false)
    }

    @Test("Record actions gating correctly distinguishes own repo vs foreign repo")
    func testRecordActionsGating() {
        func isNewRecordEnabled(hasAccount: Bool, isOwnRepo: Bool) -> Bool {
            hasAccount && isOwnRepo
        }
        func isEditRecordEnabled(hasAccount: Bool, isOwnRepo: Bool, hasSelection: Bool) -> Bool {
            hasAccount && isOwnRepo && hasSelection
        }
        func isDeleteRecordEnabled(hasAccount: Bool, isOwnRepo: Bool, hasSelection: Bool) -> Bool {
            hasAccount && isOwnRepo && hasSelection
        }

        // Own repo with account and selection -> all enabled
        #expect(isNewRecordEnabled(hasAccount: true, isOwnRepo: true) == true)
        #expect(isEditRecordEnabled(hasAccount: true, isOwnRepo: true, hasSelection: true) == true)
        #expect(isDeleteRecordEnabled(hasAccount: true, isOwnRepo: true, hasSelection: true) == true)

        // Foreign repo with account -> New Record, Edit, Delete are all disabled
        #expect(isNewRecordEnabled(hasAccount: true, isOwnRepo: false) == false)
        #expect(isEditRecordEnabled(hasAccount: true, isOwnRepo: false, hasSelection: true) == false)
        #expect(isDeleteRecordEnabled(hasAccount: true, isOwnRepo: false, hasSelection: true) == false)

        // No account -> all disabled
        #expect(isNewRecordEnabled(hasAccount: false, isOwnRepo: true) == false)
        #expect(isEditRecordEnabled(hasAccount: false, isOwnRepo: true, hasSelection: true) == false)
    }
    @Test("RecordMenuDescriptors.blobRefMenu wires Download, QuickLook, and Copy CID with correct gating and isolated pasteboard payload")
    @MainActor
    func testBlobRefMenuDescriptorWiring() throws {
        let blob = BlobRefEntry(
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a",
            mimeType: "image/png",
            size: 12345
        )

        let pasteboard = InMemoryPasteboard()
        var didCallDownload = false
        var didCallQuickLook = false

        let enabledMenu = RecordMenuDescriptors.blobRefMenu(
            for: blob,
            hasAccount: true,
            pasteboard: pasteboard,
            onDownload: { didCallDownload = true },
            onQuickLook: { didCallQuickLook = true }
        )

        #expect(enabledMenu.count == 3)

        // Item 0: Download…
        let downloadItem = enabledMenu[0]
        #expect(downloadItem.title == "Download…")
        #expect(downloadItem.systemImage == "arrow.down.circle")
        #expect(downloadItem.isEnabled == true)
        downloadItem.action()
        #expect(didCallDownload == true)

        // Item 1: Quick Look
        let quickLookItem = enabledMenu[1]
        #expect(quickLookItem.title == "Quick Look")
        #expect(quickLookItem.systemImage == "eye")
        #expect(quickLookItem.isEnabled == true)
        quickLookItem.action()
        #expect(didCallQuickLook == true)

        // Item 2: Copy CID
        let copyCIDItem = enabledMenu[2]
        #expect(copyCIDItem.title == "Copy CID")
        #expect(copyCIDItem.systemImage == "doc.on.doc")
        #expect(copyCIDItem.isDividerBefore == true)
        #expect(copyCIDItem.payload?() == blob.cid)
        copyCIDItem.action()
        #expect(pasteboard.readString() == blob.cid)
        #expect(pasteboard.readString() == "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        // Disabled state when hasAccount == false
        let disabledMenu = RecordMenuDescriptors.blobRefMenu(
            for: blob,
            hasAccount: false
        )
        #expect(disabledMenu[0].isEnabled == false)
        #expect(disabledMenu[1].isEnabled == false)
        #expect(disabledMenu[2].isEnabled == true)
    }

    @Test("RecordMenuDescriptors.spaceRowMenu wires Copy Space Ref and Delete Space on isolated pasteboard")
    @MainActor
    func testSpaceRowMenuDescriptorWiring() throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:space1"
        )

        let pasteboard = InMemoryPasteboard()
        var didCallDeleteSpace = false

        // 1. Owned space with delete closure
        let ownedMenu = RecordMenuDescriptors.spaceRowMenu(
            for: spaceItem,
            pasteboard: pasteboard,
            onDelete: { didCallDeleteSpace = true }
        )
        #expect(ownedMenu.count == 2)
        #expect(ownedMenu[0].title == "Copy Space Ref")
        #expect(ownedMenu[0].payload?() == spaceItem.ref.uriString())
        ownedMenu[0].action()
        #expect(pasteboard.readString() == spaceItem.ref.uriString())
        #expect(pasteboard.readString() == "at:space/did:plc:space1/com.atproto.feed/main")

        #expect(ownedMenu[1].title == "Delete Space…")
        #expect(ownedMenu[1].isDestructive == true)
        #expect(ownedMenu[1].isDividerBefore == true)
        ownedMenu[1].action()
        #expect(didCallDeleteSpace == true)

        // 2. Shared space (not own authority)
        let sharedSpace = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:otheruser"
        )
        let sharedMenu = RecordMenuDescriptors.spaceRowMenu(
            for: sharedSpace,
            pasteboard: pasteboard,
            onDelete: { didCallDeleteSpace = true }
        )
        #expect(sharedMenu.count == 1)
        #expect(sharedMenu[0].title == "Copy Space Ref")

        // 2b. Owned Drive backing Spaces must omit Delete Space…
        let protectedDriveSpaceURIs = [
            "at:space/did:plc:space1/\(SpaceDriveStorage.personalType)/self",
            "at:space/did:plc:space1/\(SpaceDriveStorage.shareType)/shared-1",
            "at:space/did:plc:space1/\(DriveV3GroupHost.teamDriveSpaceType)/team-1",
            "at:space/did:plc:space1/\(DriveSharedFolder.spaceType)/folder-1",
        ]
        for uri in protectedDriveSpaceURIs {
            let driveSpace = try SpaceItem(uriString: uri, accountDID: "did:plc:space1")
            let menu = RecordMenuDescriptors.spaceRowMenu(
                for: driveSpace,
                pasteboard: pasteboard,
                onDelete: { didCallDeleteSpace = true }
            )
            #expect(menu.count == 1)
            #expect(menu[0].title == "Copy Space Ref")
            #expect(!menu.contains { $0.id == "deleteSpace" })
        }

        // 3. Inspector menus
        let record = RecordRow(
            uri: "at:space/did:plc:space1/com.atproto.feed/main/did:plc:alice/app.bsky.feed.post/3l3vbfz",
            collection: "app.bsky.feed.post",
            rkey: "3l3vbfz",
            cid: "bafyreih321cid",
            json: "{\n  \"text\": \"Hello ATProto\"\n}"
        )
        let inspectorCID = RecordMenuDescriptors.recordInspectorCIDMenu(for: record, pasteboard: pasteboard)
        #expect(inspectorCID.count == 1)
        inspectorCID[0].action()
        #expect(pasteboard.readString() == record.cid)

        let inspectorURI = RecordMenuDescriptors.recordInspectorURIMenu(for: record, pasteboard: pasteboard)
        #expect(inspectorURI.count == 1)
        inspectorURI[0].action()
        #expect(pasteboard.readString() == record.uri)

        let inspectorJSON = RecordMenuDescriptors.recordInspectorJSONMenu(for: record, pasteboard: pasteboard)
        #expect(inspectorJSON.count == 1)
        inspectorJSON[0].action()
        #expect(pasteboard.readString() == record.json)
    }
    @Test("extractBlobEntries extracts rich BlobRefEntry metadata including mimeType and size")
    func testExtractBlobEntriesRich() throws {
        let multiBlobJSON = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Rich blob test",
          "embed": {
            "$type": "app.bsky.embed.images",
            "images": [
              {
                "image": {
                  "$type": "blob",
                  "ref": {
                    "$link": "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a"
                  },
                  "mimeType": "image/png",
                  "size": 12345
                }
              }
            ]
          }
        }
        """
        let data = try #require(multiBlobJSON.data(using: .utf8))
        let container = try JSONDecoder().decode(ATProtocolUnknown.self, from: data)

        let entries = RecordListModel.extractBlobEntries(from: container)
        #expect(entries.count == 1)
        #expect(entries[0].cid == "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a")
        #expect(entries[0].mimeType == "image/png")
        #expect(entries[0].size == 12345)
    }

    @Test("extractBlobEntries drops traversal and malformed CIDs while keeping valid CIDs")
    func testExtractBlobEntriesDropsTraversalAndMalformedCIDs() throws {
        let validCID = CID.fromBlob(Data("valid-blob".utf8)).string
        let traversalLinkJSON = """
        {
          "$type": "app.bsky.feed.post",
          "items": [
            {
              "$type": "blob",
              "ref": { "$link": "../../accounts.json" },
              "mimeType": "application/json",
              "size": 20
            }
          ]
        }
        """
        let traversalLinkData = try #require(traversalLinkJSON.data(using: .utf8))
        #expect(throws: Error.self) {
            _ = try JSONDecoder().decode(ATProtocolUnknown.self, from: traversalLinkData)
        }

        let mixedJSON = """
        {
          "$type": "app.bsky.feed.post",
          "items": [
            {
              "$type": "blob",
              "ref": { "$link": "\(validCID)" },
              "mimeType": "image/png",
              "size": 10
            },
            {
              "$type": "blob",
              "ref": "../../accounts.json",
              "mimeType": "application/json",
              "size": 20
            },
            {
              "$type": "blob",
              "ref": "foo/bar",
              "mimeType": "text/plain",
              "size": 30
            },
            {
              "$type": "blob",
              "cid": "not-a-valid-cid!!!",
              "mimeType": "text/plain",
              "size": 40
            }
          ]
        }
        """
        let mixedData = try #require(mixedJSON.data(using: .utf8))
        let mixedContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: mixedData)

        let mixedEntries = RecordListModel.extractBlobEntries(from: mixedContainer)
        #expect(mixedEntries.count == 1)
        #expect(mixedEntries[0].cid == validCID)

        // When all entries are invalid, the JSON fallback path must also drop them.
        let onlyInvalidJSON = """
        {
          "$type": "app.bsky.feed.post",
          "items": [
            {
              "$type": "blob",
              "ref": "../finder-config.json",
              "mimeType": "application/json",
              "size": 12
            },
            {
              "$type": "blob",
              "ref": "foo/bar",
              "mimeType": "text/plain",
              "size": 13
            },
            {
              "$type": "blob",
              "cid": "",
              "mimeType": "text/plain",
              "size": 0
            }
          ]
        }
        """
        let invalidData = try #require(onlyInvalidJSON.data(using: .utf8))
        let invalidContainer = try JSONDecoder().decode(ATProtocolUnknown.self, from: invalidData)

        let invalidEntries = RecordListModel.extractBlobEntries(from: invalidContainer)
        #expect(invalidEntries.isEmpty)
    }
}

// MARK: - Foreign archives above Petrel's 10 MiB default (ATPD-1)

/// Serves the mock space host and member PDS on one loopback port. Only that
/// port is intercepted, so no other suite's requests reach this handler.
private final class ForeignArchiveMockURLProtocol: URLProtocol, @unchecked Sendable {
    static let port = 47231
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ newHandler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        defer { lock.unlock() }
        handler = newHandler
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1" && request.url?.port == port
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Resolves every DID to the mock member PDS.
private final class LoopbackDIDResolver: DIDResolving {
    let pds: URL

    init(pds: URL) {
        self.pds = pds
    }

    func resolveHandleToDID(handle: String) async throws -> String {
        throw URLError(.unsupportedURL)
    }

    func resolveDIDToPDSURL(did: String) async throws -> URL {
        pds
    }

    func resolveDIDToHandleAndPDSURL(did: String) async throws -> (String, URL) {
        ("member.test", pds)
    }
}

@Suite("Foreign repo archives above 10 MiB", .serialized)
struct ForeignRepoArchiveLimitTests {
    private static let accountDID = "did:plc:alice123"
    private static let memberDID = "did:plc:bob456"
    private static let rev = "3kbcq3p7ad422"

    /// Records just under 1 MiB each. The default eleven make about 11 MB of
    /// STAR, above Petrel's default 10 MiB response limit; nine stay below it.
    private static func makeLargeArchive(
        space: SpaceRef,
        repo: String = ForeignRepoArchiveLimitTests.memberDID,
        recordCount: Int = 11
    ) throws -> (archive: Data, digest: Data) {
        var digest = SpaceSetHash()
        var frames: [Data] = []
        for index in 0 ..< recordCount {
            let path = "com.example.drive.file/a\(index < 10 ? "0" : "")\(index)"
            let value = try DAGCBOR.encodeValue(["blob": Data(repeating: UInt8(index), count: 1_000_000)])
            digest.add(path: path, cid: CID.fromDAGCBOR(value).string)
            frames.append(Data(path.utf8))
            frames.append(value)
        }
        let metadata = try DAGCBOR.encodeValue([
            "$type": "atproto-space-repo", "ver": 1, "space": space.uriString(),
            "repo": repo, "rev": Self.rev, "data": digest.digest
        ] as [String: Any])
        var archive = Data([0x2a, 0x6c, 1, 0])
        for (index, frame) in ([metadata] + frames).enumerated() {
            if index % 2 == 1 { archive.append(1) }
            var length = frame.count
            repeat {
                let byte = UInt8(length & 0x7f)
                length >>= 7
                archive.append(length > 0 ? byte | 0x80 : byte)
            } while length > 0
            archive.append(frame)
        }
        archive.append(0)
        return (archive, digest.digest)
    }

    private static let authoritySigningKey = P256.Signing.PrivateKey()

    private static func requestBody(_ request: URLRequest) throws -> Data {
        if let body = request.httpBody { return body }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count == 0 { return body }
            guard count > 0, body.count + count <= 8192 else {
                throw URLError(.cannotDecodeContentData)
            }
            body.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func credentialJWT(request: URLRequest, space: SpaceRef) throws -> String {
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let input = try JSONDecoder().decode(
            ComAtprotoSpaceAuthorizeSpaceSync.Input.self,
            from: try requestBody(request)
        )
        let now = Int(Date().timeIntervalSince1970)
        let header = ##"{"alg":"ES256","typ":"atproto-space-credential+jwt","kid":"#atproto"}"##
        let payload = try JSONSerialization.data(withJSONObject: [
            "iss": space.spaceDID, "sub": space.uriString(), "iat": now,
            "exp": now + 600, "jti": UUID().uuidString, "cnf": ["kid": input.credentialKey]
        ])
        let signingInput = "\(base64URL(Data(header.utf8))).\(base64URL(payload))"
        let signature = try P256WireSignature.sign(Data(signingInput.utf8), using: authoritySigningKey)
        return "\(signingInput).\(base64URL(signature))"
    }

    /// Issues a space credential, and answers getRepo with `archive` and a MAC
    /// over the published commit (`digest`), as the member's PDS would.
    private static func makeHandler(
        space: SpaceRef,
        archive: Data,
        digest: Data,
        kemKey: P256.KeyAgreement.PrivateKey
    ) -> @Sendable (URLRequest) throws -> (HTTPURLResponse, Data) {
        { request in
            guard let url = request.url else { throw URLError(.badURL) }
            if url.lastPathComponent == "com.atproto.space.authorizeSpaceSync" {
                let body = try JSONEncoder().encode(["credential": try Self.credentialJWT(request: request, space: space)])
                let headers = ["Content-Type": "application/json"]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, body)
            }
            let marker = #";keyid=""#
            guard url.lastPathComponent == "com.atproto.space.getRepo",
                  let want = request.value(forHTTPHeaderField: "Accept-Signature"),
                  want.hasPrefix("mac="),
                  let keyStart = want.range(of: marker)?.upperBound,
                  let keyEnd = want[keyStart...].firstIndex(of: "\"")
            else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let secret = try SpaceMAC.decapsulate(privateKey: kemKey, keyShare: String(want[keyStart..<keyEnd]))
            let commit = "ver=1, repo=\"\(Self.memberDID)\", space=\"\(space.uriString())\", rev=\"\(Self.rev)\", data=:\(digest.base64EncodedString()):"
            let parameters = want.dropFirst("mac=".count)
            let base = Data("\"atproto-space-commit\";sf: \(commit)\n\"@signature-params\": \(parameters)".utf8)
            let mac = Data(HMAC<SHA256>.authenticationCode(for: base, using: SymmetricKey(data: secret)))
            let headers = [
                "Content-Type": "application/vnd.dasl.star",
                "Atproto-Space-Commit": commit,
                "Signature-Input": want,
                "Signature": "mac=:\(mac.base64EncodedString()):",
            ]
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, archive)
        }
    }

    @Test("Production foreign browse and verify accept a MAC-verified archive above 10 MiB, and a tampered one publishes nothing")
    @MainActor
    func largeForeignArchiveIsBrowsableOnlyAfterVerification() async throws {
        let host = try #require(URL(string: "http://127.0.0.1:\(ForeignArchiveMockURLProtocol.port)"))
        let spaceItem = try SpaceItem(
            uriString: "at:space/\(Self.accountDID)/com.example.drive/self",
            accountDID: Self.accountDID
        )
        let repo = RepoEntry(did: Self.memberDID, rev: Self.rev, hash: "unused")
        let (archive, digest) = try Self.makeLargeArchive(space: spaceItem.ref)
        #expect(archive.count > 10 * 1_048_576)

        let kemKey = P256.KeyAgreement.PrivateKey()
        let kemDIDKey = try P256DIDKey(
            publicKey: P256.Signing.PublicKey(compressedRepresentation: kemKey.publicKey.compressedRepresentation)
        ).value

        let client = await ATProtoClient(baseURL: host, didResolver: LoopbackDIDResolver(pds: host))
        // Like AccountStore, pass no URLSession: Petrel then builds its hardened
        // session with the default 10 MiB response limit.
        NetworkService.setNetworkTestProtocolClasses([ForeignArchiveMockURLProtocol.self])
        let credentials = SpaceCredentialManager(
            client: client,
            authorityHostProvider: { _ in host },
            delegationTokenProvider: { _ in "mock-delegation-token" },
            authorKEMKeyProvider: { _, _ in kemDIDKey },
            authoritySigningKeyProvider: { _, _ in .p256(Self.authoritySigningKey.publicKey) }
        )
        NetworkService.setNetworkTestProtocolClasses(nil)
        let account = AccountStore.Account(
            id: Self.accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .cab
        )
        defer { ForeignArchiveMockURLProtocol.setHandler(nil) }

        ForeignArchiveMockURLProtocol.setHandler(
            Self.makeHandler(space: spaceItem.ref, archive: archive, digest: digest, kemKey: kemKey)
        )
        let model = RecordListModel()
        await model.load(space: spaceItem, repo: repo, account: account)
        #expect(model.errorState == nil, "unexpected error: \(model.error ?? "nil")")
        #expect(model.rows.count == 11)
        #expect(model.commit?.rev == Self.rev)
        #expect(model.commit?.hash == digest.base64EncodedString())

        let report = try await SpaceDetailModel().verifyRepo(repo: repo, space: spaceItem, account: account)
        #expect(report.outcome == .verified(recordCount: 11))
        #expect(report.rev == Self.rev)

        // The same large archive with one record byte changed no longer matches
        // the MAC'd commit, so nothing from it is shown.
        var tampered = archive
        tampered[tampered.count - 2] ^= 1
        ForeignArchiveMockURLProtocol.setHandler(
            Self.makeHandler(space: spaceItem.ref, archive: tampered, digest: digest, kemKey: kemKey)
        )
        await model.load(space: spaceItem, repo: repo, account: account)
        #expect(model.rows.isEmpty)
        #expect(model.commit == nil)
        #expect(model.errorState != nil)
    }

    // MARK: AD-1: own-repo verify and Space blobs above 10 MiB

    /// Answers the reads whose response limit ATProtoDrive raises per call: the
    /// owner's OAuth getRepo (sent without a MAC request), getBlob from either
    /// transport, and the credential exchange a foreign getBlob needs.
    private static func makeLargeReadHandler(
        space: SpaceRef,
        archive: Data,
        blob: Data
    ) -> @Sendable (URLRequest) throws -> (HTTPURLResponse, Data) {
        { request in
            guard let url = request.url else { throw URLError(.badURL) }
            let octetStream = ["Content-Type": "application/octet-stream"]
            switch url.lastPathComponent {
            case "com.atproto.space.authorizeSpaceSync":
                let body = try JSONEncoder().encode(["credential": try Self.credentialJWT(request: request, space: space)])
                let headers = ["Content-Type": "application/json"]
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!, body)
            case "com.atproto.space.getRepo" where request.value(forHTTPHeaderField: "Accept-Signature") == nil:
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/vnd.dasl.star"])!, archive)
            case "com.atproto.space.getBlob":
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: octetStream)!, blob)
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
    }

    /// An account built as AccountStore builds it, with Petrel's default
    /// sessions for both the OAuth client and the credential transport. Both
    /// are routed to the loopback mock.
    @MainActor
    private static func makeLoopbackAccount(host: URL) async -> AccountStore.Account {
        NetworkService.setNetworkTestProtocolClasses([ForeignArchiveMockURLProtocol.self])
        defer { NetworkService.setNetworkTestProtocolClasses(nil) }
        let client = await ATProtoClient(baseURL: host, didResolver: LoopbackDIDResolver(pds: host))
        let credentials = SpaceCredentialManager(
            client: client,
            authorityHostProvider: { _ in host },
            delegationTokenProvider: { _ in "mock-delegation-token" },
            authoritySigningKeyProvider: { _, _ in .p256(Self.authoritySigningKey.publicKey) }
        )
        return AccountStore.Account(
            id: Self.accountDID,
            handle: "alice.test",
            client: client,
            credentials: credentials,
            authMode: .cab
        )
    }

    private static func isResponseLimitExceeded(_ error: Error) -> Bool {
        guard let error = error as? NetworkError, case .responseLimitExceeded = error else {
            return false
        }
        return true
    }

    @Test("AD-1: own-repo verification over OAuth accepts an archive above 10 MiB")
    @MainActor
    func ownRepoVerificationAcceptsArchiveAbovePetrelDefault() async throws {
        let host = try #require(URL(string: "http://127.0.0.1:\(ForeignArchiveMockURLProtocol.port)"))
        let spaceItem = try SpaceItem(
            uriString: "at:space/\(Self.accountDID)/com.example.drive/self",
            accountDID: Self.accountDID
        )
        let ownRepo = RepoEntry(did: Self.accountDID, rev: Self.rev, hash: "unused")
        let account = await Self.makeLoopbackAccount(host: host)
        defer { ForeignArchiveMockURLProtocol.setHandler(nil) }

        // Control: the same OAuth route verifies an own archive below 10 MiB.
        let (small, _) = try Self.makeLargeArchive(space: spaceItem.ref, repo: Self.accountDID, recordCount: 9)
        #expect(small.count < 10 * 1_048_576)
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: small, blob: Data()))
        let report = try await SpaceDetailModel().verifyRepo(repo: ownRepo, space: spaceItem, account: account)
        #expect(report.outcome == .verified(recordCount: 9))

        // Above 10 MiB, verifyRepo raises the generated call's response limit
        // to SpaceSTAR.defaultMaximumArchiveBytes and the archive verifies.
        let (large, _) = try Self.makeLargeArchive(space: spaceItem.ref, repo: Self.accountDID)
        #expect(large.count > 10 * 1_048_576)
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: large, blob: Data()))
        let largeReport = try await SpaceDetailModel().verifyRepo(repo: ownRepo, space: spaceItem, account: account)
        #expect(largeReport.outcome == .verified(recordCount: 11))
        #expect(largeReport.rev == Self.rev)
    }

    @Test("AD-1: own and foreign Space blob downloads accept blobs above 10 MiB")
    @MainActor
    func spaceBlobDownloadsAcceptBlobsAbovePetrelDefault() async throws {
        let host = try #require(URL(string: "http://127.0.0.1:\(ForeignArchiveMockURLProtocol.port)"))
        let spaceItem = try SpaceItem(
            uriString: "at:space/\(Self.accountDID)/com.example.drive/self",
            accountDID: Self.accountDID
        )
        let account = await Self.makeLoopbackAccount(host: host)
        defer { ForeignArchiveMockURLProtocol.setHandler(nil) }
        let small = Data(repeating: 0x5a, count: 9 * 1_048_576)
        let large = Data(repeating: 0x5a, count: 11 * 1_048_576)
        let smallCID = CID.fromBlob(small).string
        let largeCID = CID.fromBlob(large).string
        let model = RecordListModel()

        // Own repo: the generated OAuth getBlob, run under a raised response limit.
        let ownRepo = RepoEntry(did: Self.accountDID, rev: Self.rev, hash: "unused")
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: Data(), blob: small))
        #expect(try await model.getBlob(space: spaceItem, repo: ownRepo, cid: smallCID, account: account) == small)
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: Data(), blob: large))
        #expect(try await model.getBlob(space: spaceItem, repo: ownRepo, cid: largeCID, account: account) == large)

        // The raised limit covers only getBlob's own call: the same generated
        // request outside it still stops at the client's 10 MiB default.
        do {
            _ = try await account.client.com.atproto.space.getBlob(input: ComAtprotoSpaceGetBlob.Parameters(
                space: spaceItem.ref,
                repo: DID(didString: Self.accountDID),
                cid: CIDString(cidString: largeCID)
            ))
            Issue.record("Expected the client's default limit to refuse the blob outside getBlob")
        } catch {
            #expect(Self.isResponseLimitExceeded(error), "unexpected error \(error)")
        }

        // Foreign repo: SpaceCredentialManager.get with maximumBlobBytes.
        let memberRepo = RepoEntry(did: Self.memberDID, rev: Self.rev, hash: "unused")
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: Data(), blob: small))
        #expect(try await model.getBlob(space: spaceItem, repo: memberRepo, cid: smallCID, account: account) == small)
        ForeignArchiveMockURLProtocol.setHandler(Self.makeLargeReadHandler(space: spaceItem.ref, archive: Data(), blob: large))
        #expect(try await model.getBlob(space: spaceItem, repo: memberRepo, cid: largeCID, account: account) == large)
    }

    @Test("SecurePasteboard marks recovery code copies concealed+transient and auto-clears only when changeCount matches")
    func testSecurePasteboardRecoveryCodeCopyFlows() {
        final class CapturedScheduler: @unchecked Sendable {
            private let lock = NSLock()
            private var scheduled: [(delay: TimeInterval, action: @Sendable () -> Void)] = []

            var entries: [(delay: TimeInterval, action: @Sendable () -> Void)] {
                lock.withLock { scheduled }
            }

            func schedule(_ delay: TimeInterval, _ action: @escaping @Sendable () -> Void) {
                lock.withLock { scheduled.append((delay, action)) }
            }

            func runLast() {
                let action = lock.withLock { scheduled.last?.action }
                action?()
            }
        }

        let recoveryCode = "ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ12-3456-7890-ABCD"
        let copyFlows: [(String, (String, any PasteboardWriting, SecurePasteboard.Scheduler) -> Int?)] = [
            ("PasteboardHelper.copySecret", { code, pb, sched in
                PasteboardHelper.copySecret(code, pasteboard: pb, schedule: sched)
            }),
            ("SecurePasteboard.copySecret", { code, pb, sched in
                SecurePasteboard.copySecret(code, pasteboard: pb, schedule: sched)
            }),
        ]

        for (_, copyAction) in copyFlows {
            let pasteboard = InMemoryPasteboard()
            let scheduler = CapturedScheduler()

            // 1. Copy marks concealed + transient, schedules 60s clear, and clears when unchanged.
            let generation = copyAction(recoveryCode, pasteboard, { delay, action in
                scheduler.schedule(delay, action)
            })
            #expect(generation != nil)
            #expect(pasteboard.readString() == recoveryCode)
            #expect(pasteboard.markerTypes.contains(SecurePasteboard.concealedType))
            #expect(pasteboard.markerTypes.contains(SecurePasteboard.transientType))
            #expect(scheduler.entries.count == 1)
            #expect(scheduler.entries.first?.delay == 60)

            scheduler.runLast()
            #expect(pasteboard.readString() == nil)
            #expect(pasteboard.markerTypes.isEmpty)

            // 2. If another copy overwrites the clipboard before expiry, scheduled clear is skipped.
            let secondGen = copyAction(recoveryCode, pasteboard, { delay, action in
                scheduler.schedule(delay, action)
            })
            #expect(secondGen != nil)
            #expect(PasteboardHelper.copyString("at://did:plc:alice/app.bsky.feed.post/1", pasteboard: pasteboard))
            #expect(pasteboard.markerTypes.isEmpty)

            scheduler.runLast()
            #expect(pasteboard.readString() == "at://did:plc:alice/app.bsky.feed.post/1")
        }
    }

    @Test("PasteboardHelper.changeCount tracks copyString, copySecret, and clearIfUnchanged mutations")
    func testPasteboardHelperChangeCountTracksClipboardMutations() {
        final class ScheduledActionBox: @unchecked Sendable {
            private let lock = NSLock()
            private var action: (@Sendable () -> Void)?

            func store(_ block: @escaping @Sendable () -> Void) {
                lock.withLock { action = block }
            }

            func run() {
                let block = lock.withLock { action }
                block?()
            }
        }

        let pasteboard = InMemoryPasteboard()
        let scheduled = ScheduledActionBox()

        #expect(PasteboardHelper.changeCount(pasteboard: pasteboard) == 0)

        #expect(PasteboardHelper.copyString("at://did:plc:alice/app.bsky.feed.post/1", pasteboard: pasteboard))
        let afterPlainCopy = PasteboardHelper.changeCount(pasteboard: pasteboard)
        #expect(afterPlainCopy == 1)

        let secretGeneration = PasteboardHelper.copySecret(
            "ABCD-EFGH-IJKL-MNOP-QRST-UVWX-YZ12-3456-7890-ABCD",
            pasteboard: pasteboard,
            schedule: { _, action in
                scheduled.store(action)
            }
        )
        #expect(secretGeneration == 2)
        #expect(PasteboardHelper.changeCount(pasteboard: pasteboard) == 2)

        // Failed writes do not advance changeCount.
        pasteboard.failNextWrite = true
        #expect(!PasteboardHelper.copyString("should-not-write", pasteboard: pasteboard))
        #expect(PasteboardHelper.changeCount(pasteboard: pasteboard) == 2)

        // Stale clearIfUnchanged does not advance changeCount.
        #expect(!pasteboard.clearIfUnchanged(expectedChangeCount: afterPlainCopy))
        #expect(PasteboardHelper.changeCount(pasteboard: pasteboard) == 2)

        // Matching clearIfUnchanged via scheduled auto-clear advances changeCount.
        scheduled.run()
        #expect(PasteboardHelper.changeCount(pasteboard: pasteboard) == 3)
        #expect(PasteboardHelper.readString(pasteboard: pasteboard) == nil)
    }

    @Test("BlobFileHelper.writeTempFile enforces 0o700 directory, 0o600 file, and isExcludedFromBackup")
    func testBlobFileHelperWriteTempFilePrivateStorage() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveBlobTempPrivate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("private blob preview payload".utf8)
        let fileURL = try BlobFileHelper.writeTempFile(
            cid: "bafyprivatetemp123",
            mimeType: "text/plain",
            data: payload,
            directory: dir
        )

        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        let dirExcluded = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let fileExcluded = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup

        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        #expect(dirExcluded == true)
        #expect(fileExcluded == true)
        #expect(try Data(contentsOf: fileURL) == payload)
    }

    @Test("getBlobWithMetadataPipeline propagates normalized HTTP Content-Type for own and foreign repos")
    func testGetBlobWithMetadataPipelinePropagatesContentType() async throws {
        let spaceItem = try SpaceItem(
            uriString: "at:space/did:plc:space1/com.atproto.feed/main",
            accountDID: "did:plc:alice123"
        )
        let ownRepo = RepoEntry(did: "did:plc:alice123", rev: "rev1", hash: "hash1")
        let foreignRepo = RepoEntry(did: "did:plc:bob456", rev: "rev1", hash: "hash1")
        let payload = Data("verified blob with content type".utf8)
        let cid = CID.fromBlob(payload).string

        let ownResult = try await RecordListModel.getBlobWithMetadataPipeline(
            space: spaceItem,
            repo: ownRepo,
            cid: cid,
            accountDID: "did:plc:alice123",
            clientGetBlob: { _ in (200, payload, "TEXT/PLAIN; charset=utf-8") },
            resolveDIDToPDS: { _ in URL(string: "https://unused.example")! },
            credentialGet: { _, _ in (200, Data(), nil) }
        )
        #expect(ownResult.data == payload)
        #expect(ownResult.contentType == "text/plain")
        #expect(ownResult.verification.cid == cid)

        let foreignResult = try await RecordListModel.getBlobWithMetadataPipeline(
            space: spaceItem,
            repo: foreignRepo,
            cid: cid,
            accountDID: "did:plc:alice123",
            clientGetBlob: { _ in (200, nil, nil) },
            resolveDIDToPDS: { _ in URL(string: "https://bob.pds.place")! },
            credentialGet: { _, _ in (200, payload, "Image/PNG; charset=binary") }
        )
        #expect(foreignResult.data == payload)
        #expect(foreignResult.contentType == "image/png")
        #expect(foreignResult.verification.cid == cid)
    }

    @Test("BlobFileHelper.saveBlobData and writeQuarantinedDownload persist com.apple.quarantine and fail closed")
    func testRecordBlobDownloadQuarantinesAndFailsClosed() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveRecordDownloadQuarantine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("<html>record blob download</html>".utf8)
        let destinationURL = dir.appendingPathComponent("record.html", isDirectory: false)
        try BlobFileHelper.saveBlobData(payload, to: destinationURL)

        let xattrSize = destinationURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)
        let values = try destinationURL.resourceValues(forKeys: [.quarantinePropertiesKey])
        let props = try #require(values.quarantineProperties)
        #expect(props[kLSQuarantineAgentNameKey as String] as? String == "ATProtoDrive")

        let failDestination = dir.appendingPathComponent("fail-record.html", isDirectory: false)
        let failingService = BlobPayloadService(
            applyQuarantine: { url in
                throw BlobPayloadError.quarantineFailed(path: url.path, reason: "injected record download failure")
            }
        )
        do {
            try await failingService.writeQuarantinedDownload(payload, to: failDestination)
            Issue.record("Expected quarantineFailed error")
        } catch let error as BlobPayloadError {
            guard case .quarantineFailed(_, let reason) = error else {
                Issue.record("Expected quarantineFailed, got \(error)")
                return
            }
            #expect(reason == "injected record download failure")
        }
        #expect(!FileManager.default.fileExists(atPath: failDestination.path))
    }

    @Test("BlobFileHelper.writeTempFile rejects active formats and attaches quarantine to allowlisted formats")
    func testBlobFileHelperWriteTempEnforcesAllowlistAndQuarantine() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveBlobTempAllowlist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let payload = Data("<script>alert(1)</script>".utf8)
        for unsafeMIME in ["text/html", "image/svg+xml", "application/zip", "application/x-sh", "application/octet-stream", nil] as [String?] {
            #expect(throws: BlobPayloadError.activeFormatDownloadOnly(mimeType: unsafeMIME ?? "unknown")) {
                _ = try BlobFileHelper.writeTempFile(
                    cid: "bafyactive123",
                    mimeType: unsafeMIME,
                    data: payload,
                    directory: dir
                )
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

        let safeURL = try BlobFileHelper.writeTempFile(
            cid: "bafysafe123",
            mimeType: "text/plain",
            data: Data("safe text".utf8),
            directory: dir
        )
        let xattrSize = safeURL.withUnsafeFileSystemRepresentation { path -> Int in
            guard let path else { return -1 }
            return getxattr(path, BlobPayloadService.quarantineAttributeName, nil, 0, 0, 0)
        }
        #expect(xattrSize > 0)
    }

    @Test("RecordMenuDescriptors.blobRefMenu disables Quick Look for known download-only formats while keeping Download enabled")
    @MainActor
    func testBlobRefMenuDisablesQuickLookForDownloadOnlyFormats() {
        for unsafeMIME in ["text/html", "image/svg+xml", "application/zip", "application/x-sh", "application/octet-stream"] {
            let blob = BlobRefEntry(cid: "bafyreitestdownloadonly", mimeType: unsafeMIME, size: 128)
            let menu = RecordMenuDescriptors.blobRefMenu(for: blob, hasAccount: true)
            #expect(menu[0].id == "downloadBlob")
            #expect(menu[0].isEnabled == true)
            #expect(menu[1].id == "quickLookBlob")
            #expect(menu[1].isEnabled == false)
        }
    }

    @Test("RecordPreviewLifecycle deterministically deletes materialized preview files on dismissal, replacement, and teardown")
    @MainActor
    func testRecordPreviewLifecycleDeterministicCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDriveRecordPreviewLifecycle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let service = BlobPayloadService(previewRootDirectory: root)
        let firstData = Data("first preview".utf8)
        let secondData = Data("second preview".utf8)
        let thirdData = Data("third preview".utf8)
        let scope = RepositoryScope.permissionedSpace(
            spaceURI: "at:space/did:plc:space1/com.example.drive/main",
            writerDID: "did:plc:bob456",
            accountDID: "did:plc:alice123"
        )

        let first = try await service.materializeVerifiedPreview(
            for: BlobLocator(scope: scope, cid: CID.fromBlob(firstData).string),
            data: firstData,
            declaredMIMEType: "text/plain",
            verifiedContentType: "text/plain"
        )
        let second = try await service.materializeVerifiedPreview(
            for: BlobLocator(scope: scope, cid: CID.fromBlob(secondData).string),
            data: secondData,
            declaredMIMEType: "text/plain",
            verifiedContentType: "text/plain"
        )
        let third = try await service.materializeVerifiedPreview(
            for: BlobLocator(scope: scope, cid: CID.fromBlob(thirdData).string),
            data: thirdData,
            declaredMIMEType: "text/plain",
            verifiedContentType: "text/plain"
        )

        let lifecycle = RecordPreviewLifecycle()

        // 1. Replacement deletes the first preview file.
        lifecycle.activate(first.fileURL)
        #expect(FileManager.default.fileExists(atPath: first.fileURL.path))
        lifecycle.activate(second.fileURL)
        #expect(!FileManager.default.fileExists(atPath: first.fileURL.path))
        #expect(FileManager.default.fileExists(atPath: second.fileURL.path))
        #expect(lifecycle.activePreviewURL == second.fileURL)

        // 2. Quick Look dismissal (quickLookURL -> nil) deletes the active preview file.
        lifecycle.handleQuickLookURLChange(nil)
        #expect(!FileManager.default.fileExists(atPath: second.fileURL.path))
        #expect(lifecycle.activePreviewURL == nil)

        // 3. Record change / view teardown cleanup deletes the active preview file.
        lifecycle.activate(third.fileURL)
        #expect(FileManager.default.fileExists(atPath: third.fileURL.path))
        lifecycle.cleanup()
        #expect(!FileManager.default.fileExists(atPath: third.fileURL.path))
        #expect(lifecycle.activePreviewURL == nil)
    }
}
