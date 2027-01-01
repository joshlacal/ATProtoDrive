//
//  RepoVerifierTests.swift
//  ATProtoDriveTests
//

import CryptoKit
import Foundation
import Petrel
import PetrelCrypto
import SwanSpaces
import Testing
@testable import ATProtoDrive

@Suite("RepoVerifier and Verification Pipeline Tests")
struct RepoVerifierTests {

    // MARK: - Step 1: Known-Good P-256 (ES256) CAR Verification

    @Test("RepoVerifier verifies known-good P-256 (ES256) CAR fixture")
    func testVerifyKnownGoodP256CAR() async throws {
        let fixture = try await TestCARFixtureHelper.makeFixture()

        // Persist fixture to disk
        let fixtureDir = FileManager.default.temporaryDirectory.appendingPathComponent("ATProtoDriveFixtures", isDirectory: true)
        try? FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        let fixtureURL = fixtureDir.appendingPathComponent("space-repo.car")
        try fixture.carData.write(to: fixtureURL)

        let report = try await RepoVerifier.verify(
            carData: fixture.carData,
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: fixture.publicKey.rawRepresentation
        )

        #expect(report.rev == TestCARFixtureHelper.revision)
        guard case let .verified(recordCount) = report.outcome else {
            Issue.record("Expected .verified outcome, got \(report.outcome)")
            return
        }
        #expect(recordCount == 2)
    }

    // MARK: - Step 2: Known-Good secp256k1 (ES256K) CAR Verification

    @Test("RepoVerifier verifies known-good secp256k1 (ES256K) CAR fixture from reference PDS")
    func testVerifyKnownGoodSecp256k1CAR() async throws {
        let fixture = try await TestCARFixtureHelper.makeSecp256k1Fixture()

        let report = try await RepoVerifier.verify(
            carData: fixture.carData,
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: fixture.publicKeyBytes
        )

        #expect(report.rev == TestCARFixtureHelper.revision)
        guard case let .verified(recordCount) = report.outcome else {
            Issue.record("Expected .verified outcome for secp256k1 CAR, got \(report.outcome)")
            return
        }
        #expect(recordCount == 2)
    }

    // MARK: - Step 3: Genuine Commitment Mismatch Reporting (Finding 1)

    @Test("RepoVerifier reports genuine expected and computed LtHash commitments on commitment mismatch")
    func testVerifyCommitmentMismatchReportsGenuineExpectedAndComputedHashes() async throws {
        let fixture = try await TestCARFixtureHelper.makeCommitmentMismatchFixture()

        let report = try await RepoVerifier.verify(
            carData: fixture.carData,
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: fixture.publicKey.rawRepresentation
        )

        #expect(report.rev == TestCARFixtureHelper.revision)
        guard case let .hashMismatch(expected, computed) = report.outcome else {
            Issue.record("Expected .hashMismatch outcome, got \(report.outcome)")
            return
        }
        #expect(expected == fixture.expectedHex)
        #expect(computed == fixture.computedHex)
        #expect(expected != computed)
    }

    // MARK: - Step 4: Malformed archive on Corrupted Record Block

    @Test("RepoVerifier returns malformedArchive after flipping one byte in a record block")
    func testVerifyMalformedCAROnCorruptedRecordBlock() async throws {
        let fixture = try await TestCARFixtureHelper.makeFixture()

        // Corrupt one byte in the trailing record block
        var corruptedCAR = fixture.carData
        let lastIndex = corruptedCAR.index(before: corruptedCAR.endIndex)
        corruptedCAR[lastIndex] ^= 0x01

        let report = try await RepoVerifier.verify(
            carData: corruptedCAR,
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: fixture.publicKey.rawRepresentation
        )

        #expect(report.rev == TestCARFixtureHelper.revision)
        guard case .malformedArchive = report.outcome else {
            Issue.record("Expected .malformedArchive outcome for corrupted record block, got \(report.outcome)")
            return
        }
    }

    // MARK: - Step 5: Signature Invalid with Wrong Key

    @Test("RepoVerifier returns signatureInvalid when author signing key does not match commit signature")
    func testVerifySignatureInvalidWithWrongKey() async throws {
        let fixture = try await TestCARFixtureHelper.makeFixture()
        let differentKey = P256.Signing.PrivateKey()

        let report = try await RepoVerifier.verify(
            carData: fixture.carData,
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: differentKey.publicKey.rawRepresentation
        )

        #expect(report.rev == TestCARFixtureHelper.revision)
        #expect(report.outcome == .signatureInvalid)
    }

    // MARK: - Step 6: Malformed archive Handling on Truncated Data

    @Test("RepoVerifier returns malformedArchive on truncated or invalid CAR bytes")
    func testVerifyMalformedCAROnTruncatedData() async throws {
        let fixture = try await TestCARFixtureHelper.makeFixture()
        let truncated = fixture.carData.prefix(20)

        let report = try await RepoVerifier.verify(
            carData: Data(truncated),
            authorDID: TestCARFixtureHelper.authorDID,
            space: fixture.spaceRef,
            authorSigningKey: fixture.publicKey.rawRepresentation
        )

        guard case .malformedArchive = report.outcome else {
            Issue.record("Expected .malformedArchive outcome for truncated CAR data, got \(report.outcome)")
            return
        }
    }

    // MARK: - Step 7: Malformed archive Remains Visible for Requested Repo Rev (Finding 2)

    @Test("SpaceDetailModel keeps malformed CAR report visible for requested repo revision and invalidates on advance")
    @MainActor
    func testMalformedCARReportRemainsVisibleForRequestedRepoRev() {
        let repoDID = "did:plc:alice"
        let initialRev = "3l3vbfz2zsk22"
        let advancedRev = "3l3vbfz2zsk23"

        // Malformed archive report has rev == ""
        let malformedReport = VerificationReport(
            outcome: .malformedArchive("malformedHeader"),
            rev: ""
        )

        let model = SpaceDetailModel(
            verificationReports: [
                repoDID: SpaceDetailModel.StoredVerification(
                    targetRev: initialRev,
                    report: malformedReport
                )
            ]
        )

        let currentRepo = RepoEntry(did: repoDID, rev: initialRev, hash: "hash1")
        let advancedRepo = RepoEntry(did: repoDID, rev: advancedRev, hash: "hash2")

        // 1. Malformed archive failure remains visible for the requested repo
        let visibleReport = model.verificationReport(for: currentRepo)
        #expect(visibleReport != nil)
        #expect(visibleReport?.outcome == .malformedArchive("malformedHeader"))

        // 2. Advanced revision invalidates the report
        #expect(model.verificationReport(for: advancedRepo) == nil)
    }
    // MARK: - Step 8: Wire Revision Mismatch Rejects Verified Badge (Round 3 Finding 2)

    @Test("SpaceDetailModel rejects verified badge when wire revision differs from repo revision")
    @MainActor
    func testWireRevisionMismatchSuppressesVerifiedBadge() {
        let repoDID = "did:plc:alice"
        let requestedRev = "3l3vbfz2zsk22"
        let mismatchedWireRev = "3l3vbfz2zsk20" // Stale or raced CAR response

        // Verified report for wire revision B
        let verifiedReportForOtherRev = VerificationReport(
            outcome: .verified(recordCount: 5),
            rev: mismatchedWireRev
        )

        let model = SpaceDetailModel(
            verificationReports: [
                repoDID: SpaceDetailModel.StoredVerification(
                    targetRev: requestedRev,
                    report: verifiedReportForOtherRev
                )
            ]
        )

        let repo = RepoEntry(did: repoDID, rev: requestedRev, hash: "hash1")

        // Must reject verified badge because wire rev != repo rev
        #expect(model.verificationReport(for: repo) == nil)
    }

    // MARK: - Step 9: Linear-Time Recovery Index Performance (Finding 3)

    @Test("InMemorySpaceRecoveryIndex performs O(1) insertions and lookups without quadratic slowdown across distinct CIDs")
    func testLinearTimeRecoveryIndexPerformanceWithLargeEntrySet() async throws {
        let entryCount = 3_000

        // Build 3,000 index entries with 3,000 DISTINCT CIDs
        var entries: [SpaceCARRecoveryIndexEntry] = []
        entries.reserveCapacity(entryCount)
        for i in 0 ..< entryCount {
            var cborBytes = Data([0xa1, 0x61, 0x61]) // {"a": i}
            cborBytes.append(contentsOf: withUnsafeBytes(of: UInt32(i).bigEndian) { Array($0) })
            let cid = CID.fromDAGCBOR(cborBytes)
            let path = String(format: "app.bsky.feed.post/%06d", i)
            entries.append(SpaceCARRecoveryIndexEntry(path: path, cid: cid))
        }

        // Test insertion and per-CID consumption time
        let startTime = ContinuousClock.now
        let recoveryIndex = InMemorySpaceRecoveryIndex()
        for entry in entries {
            try await recoveryIndex.insert(entry)
        }

        // Sequentially inspect and consume each of the 3,000 canonical entries.
        for expectedEntry in entries {
            let next = try await recoveryIndex.nextUnconsumedCanonicalEntry()
            #expect(next?.path == expectedEntry.path)
            #expect(next?.cid == expectedEntry.cid)
            #expect(try await recoveryIndex.hasConsumedCID(expectedEntry.cid) == false)
            try await recoveryIndex.consumeEntry(expectedEntry)
            #expect(try await recoveryIndex.hasConsumedCID(expectedEntry.cid) == true)
        }

        let afterConsume = try await recoveryIndex.nextUnconsumedCanonicalEntry()
        #expect(afterConsume == nil)

        let elapsedTime = ContinuousClock.now - startTime
        // 3,000 distinct insertions + 3,000 distinct lookups + 3,000 distinct consumptions
        // In linear time this takes about 0.3 s, or 1 s while other tests run. Quadratic would take over 10 s.
        #expect(elapsedTime < .seconds(5))
    }

    @Test("InMemorySpaceRecoveryIndex uses DAG-CBOR path order and consumes shared-CID paths individually")
    func testRecoveryIndexCanonicalOrderAndSharedCIDConsumption() async throws {
        let sharedCID = CID.fromDAGCBOR(Data([0xa1, 0x61, 0x61, 0x01]))
        let distinctCID = CID.fromDAGCBOR(Data([0xa1, 0x61, 0x62, 0x02]))
        let recoveryIndex = InMemorySpaceRecoveryIndex()
        let longerShared = SpaceCARRecoveryIndexEntry(path: "aa", cid: sharedCID)
        let laterSameLength = SpaceCARRecoveryIndexEntry(path: "z", cid: distinctCID)
        let shorterShared = SpaceCARRecoveryIndexEntry(path: "b", cid: sharedCID)

        try await recoveryIndex.insert(longerShared)
        try await recoveryIndex.insert(laterSameLength)
        try await recoveryIndex.insert(shorterShared)

        #expect(try await recoveryIndex.nextUnconsumedCanonicalEntry() == shorterShared)
        #expect(try await recoveryIndex.hasConsumedCID(sharedCID) == false)
        try await recoveryIndex.consumeEntry(shorterShared)
        #expect(try await recoveryIndex.hasConsumedCID(sharedCID) == true)

        #expect(try await recoveryIndex.nextUnconsumedCanonicalEntry() == laterSameLength)
        await #expect(throws: SpaceCARStreamingError.invalidRecordOrder) {
            try await recoveryIndex.consumeEntry(longerShared)
        }
        try await recoveryIndex.consumeEntry(laterSameLength)

        #expect(try await recoveryIndex.nextUnconsumedCanonicalEntry() == longerShared)
        try await recoveryIndex.consumeEntry(longerShared)
        #expect(try await recoveryIndex.nextUnconsumedCanonicalEntry() == nil)
    }

    // MARK: - Public Key Format Support (P-256 and secp256k1)

    @Test("RepoVerifier parses P-256 and secp256k1 public keys in all standard representations")
    func testPublicKeyParsing() throws {
        let p256PrivateKey = P256.Signing.PrivateKey()
        let p256PublicKey = p256PrivateKey.publicKey

        let rawP256 = p256PublicKey.rawRepresentation
        let compressedP256 = p256PublicKey.compressedRepresentation
        let x963P256 = p256PublicKey.x963Representation
        let derP256 = p256PublicKey.derRepresentation
        let multicodecP256 = Data([0x80, 0x24]) + compressedP256

        let secpKey = try K256Keypair(rawRepresentation: Data(repeating: 2, count: 32))
        let multicodecSecp = Data([0xe7, 0x01]) + secpKey.publicKey.compressedRepresentation

        let parsedRaw = try RepoVerifier.parseSigningKey(from: rawP256)
        let parsedCompressed = try RepoVerifier.parseSigningKey(from: compressedP256)
        let parsedX963 = try RepoVerifier.parseSigningKey(from: x963P256)
        let parsedDER = try RepoVerifier.parseSigningKey(from: derP256)
        let parsedMulticodecP256 = try RepoVerifier.parseSigningKey(from: multicodecP256)
        let parsedMulticodecSecp = try RepoVerifier.parseSigningKey(from: multicodecSecp)

        #expect(parsedRaw == .p256(p256PublicKey))
        #expect(parsedCompressed == .p256(p256PublicKey))
        #expect(parsedX963 == .p256(p256PublicKey))
        #expect(parsedDER == .p256(p256PublicKey))
        #expect(parsedMulticodecP256 == .p256(p256PublicKey))
        #expect(parsedMulticodecSecp == .secp256k1PublicKey(secpKey.publicKey.compressedRepresentation))

        // Invalid key bytes throw RepoVerifierError.invalidAuthorSigningKey
        #expect(throws: RepoVerifierError.self) {
            try RepoVerifier.parseSigningKey(from: Data([0x00, 0x01, 0x02]))
        }
    }

    // MARK: - Strict DID Document Key Extraction

    @Test("RepoVerifier extracts signing key from DIDDocument with exact #atproto_space or #atproto match")
    func testExtractSigningKeyFromDIDDoc() throws {
        let privateKey = try P256.Signing.PrivateKey(rawRepresentation: TestCARFixtureHelper.privateKeyRaw)
        let publicKey = privateKey.publicKey
        let rawMultikey = "z" + Base58BTCEncoder.encode(Data([0x80, 0x24]) + publicKey.compressedRepresentation)
        let didKeyFormat = "did:key:" + rawMultikey

        // 1. Exact #atproto_space succeeds
        let docWithSpaceKey = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "\(TestCARFixtureHelper.authorDID)#atproto_space",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: rawMultikey
                )
            ],
            service: []
        )

        let extractedKeyData = try RepoVerifier.extractSigningKey(from: docWithSpaceKey)
        let parsedKey = try RepoVerifier.parseSigningKey(from: extractedKeyData)
        #expect(parsedKey == .p256(publicKey))

        // 2. Exact #atproto succeeds
        let docWithAtprotoKey = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "#atproto",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: didKeyFormat
                )
            ],
            service: []
        )

        let extractedAtprotoKey = try RepoVerifier.extractSigningKey(from: docWithAtprotoKey)
        let parsedAtprotoKey = try RepoVerifier.parseSigningKey(from: extractedAtprotoKey)
        #expect(parsedAtprotoKey == .p256(publicKey))

        // 3. Document with only unrelated keys FAILS (Finding 3)
        let docWithUnrelatedKey = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "\(TestCARFixtureHelper.authorDID)#unrelated_key",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: rawMultikey
                ),
                VerificationMethod(
                    id: "#other_oauth_key",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: rawMultikey
                )
            ],
            service: []
        )

        #expect(throws: RepoVerifierError.self) {
            try RepoVerifier.extractSigningKey(from: docWithUnrelatedKey)
        }
    }

    // MARK: - Spaces authority DID resolution

    @Test("SpaceHostResolver rejects path-based did:web for Spaces authorities")
    func testPathBasedDidWebResolution() throws {
        let pathDID = "did:web:example.com:users:alice"
        #expect(throws: SpaceHostResolutionError.invalidDID(pathDID)) {
            try SpaceHostResolver.didDocumentURL(for: pathDID)
        }

        // Bare did:web: did:web:example.com -> https://example.com/.well-known/did.json
        let bareDID = "did:web:example.com"
        let bareURL = try SpaceHostResolver.didDocumentURL(for: bareDID)
        #expect(bareURL.absoluteString == "https://example.com/.well-known/did.json")

        // PLC DID: did:plc:12345 -> https://plc.directory/did:plc:12345
        let plcDID = "did:plc:12345"
        let plcURL = try SpaceHostResolver.didDocumentURL(for: plcDID)
        #expect(plcURL.absoluteString == "https://plc.directory/did:plc:12345")
    }

    // MARK: - Dual Routing Exclusivity for getRepo Fetch

    @Test("verifyRepoPipeline dual-routing routes own repo to clientGetRepo and foreign repo to credentialGet")
    func testDualRoutingExclusivityForGetRepoFetch() async throws {
        let fixture = try TestSTARFixtureHelper.makeFixture()
        let ownDID = "did:plc:alice"
        let foreignDID = "did:plc:bob"
        let spaceItem = SpaceItem(
            ref: fixture.spaceRef,
            accountDID: ownDID
        )

        let ownRepo = RepoEntry(did: ownDID, rev: TestCARFixtureHelper.revision, hash: "dummyHash")
        let foreignRepo = RepoEntry(did: foreignDID, rev: TestCARFixtureHelper.revision, hash: "dummyHash")

        actor CallCounts {
            var clientGetRepoCount = 0
            var foreignGetCount = 0
            var resolvePDSSCount = 0

            func incClient() { clientGetRepoCount += 1 }
            func incForeign() { foreignGetCount += 1 }
            func incPDS() { resolvePDSSCount += 1 }
        }

        let tracker = CallCounts()

        // 1. Own Repo Test: must call clientGetRepo exclusively
        let ownReport = try await SpaceDetailModel.verifyRepoPipeline(
            space: spaceItem,
            repo: ownRepo,
            accountDID: ownDID,
            clientGetRepo: { space, repoDID in
                await tracker.incClient()
                return (200, ComAtprotoSpaceGetRepo.Output(data: fixture.archive))
            },
            resolveDIDToPDS: { did in
                await tracker.incPDS()
                return URL(string: "https://pds.example.com")!
            },
            credentialGet: { url, space in
                await tracker.incForeign()
                return (200, fixture.archive)
            }
        )

        let clientCountAfterOwn = await tracker.clientGetRepoCount
        let foreignCountAfterOwn = await tracker.foreignGetCount
        let pdsCountAfterOwn = await tracker.resolvePDSSCount

        #expect(clientCountAfterOwn == 1)
        #expect(foreignCountAfterOwn == 0)
        #expect(pdsCountAfterOwn == 0)
        #expect(ownReport.outcome == VerificationReport.Outcome.verified(recordCount: 2))

        // 2. Foreign Repo Test: must call resolveDIDToPDS + credentialGet exclusively
        let foreignFixture = try TestSTARFixtureHelper.makeFixture(authorDID: foreignDID)
        let foreignReport = try await SpaceDetailModel.verifyRepoPipeline(
            space: spaceItem,
            repo: foreignRepo,
            accountDID: ownDID,
            clientGetRepo: { space, repoDID in
                await tracker.incClient()
                return (200, ComAtprotoSpaceGetRepo.Output(data: foreignFixture.archive))
            },
            resolveDIDToPDS: { did in
                await tracker.incPDS()
                return URL(string: "https://pds.example.com")!
            },
            credentialGet: { url, space in
                await tracker.incForeign()
                return (200, foreignFixture.archive)
            }
        )

        let clientCountAfterForeign = await tracker.clientGetRepoCount
        let foreignCountAfterForeign = await tracker.foreignGetCount
        let pdsCountAfterForeign = await tracker.resolvePDSSCount

        #expect(clientCountAfterForeign == 1) // Unchanged
        #expect(foreignCountAfterForeign == 1)
        #expect(pdsCountAfterForeign == 1)
        #expect(foreignReport.outcome == VerificationReport.Outcome.verified(recordCount: 2))
    }

    // MARK: - Strict #atproto Key Extraction & ATProto v3 Commit Verification

    @Test("RepoVerifier.extractAtprotoSigningKey requires exact #atproto match and matching DID document id")
    func testExtractAtprotoSigningKeyStrictSelection() throws {
        let p256Key = try P256.Signing.PrivateKey(rawRepresentation: TestCARFixtureHelper.privateKeyRaw)
        let p256Multikey = "z" + Base58BTCEncoder.encode(Data([0x80, 0x24]) + p256Key.publicKey.compressedRepresentation)

        let secpKey = try K256Keypair(rawRepresentation: TestCARFixtureHelper.secp256k1PrivateRaw)
        let secpMultikey = "did:key:z" + Base58BTCEncoder.encode(Data([0xe7, 0x01]) + secpKey.publicKey.compressedRepresentation)

        // 1. Exact #atproto (P-256) succeeds
        let docP256 = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "\(TestCARFixtureHelper.authorDID)#atproto",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: p256Multikey
                )
            ],
            service: []
        )
        let resolvedP256 = try RepoVerifier.extractAtprotoSigningKey(from: docP256, expectedDID: TestCARFixtureHelper.authorDID)
        #expect(resolvedP256.signingKey == .p256(p256Key.publicKey))
        #expect(resolvedP256.publicKeyMultibase == p256Multikey)

        // 2. Relative #atproto with did:key: prefix (secp256k1) succeeds
        let docSecp = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "#atproto",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: secpMultikey
                )
            ],
            service: []
        )
        let resolvedSecp = try RepoVerifier.extractAtprotoSigningKey(from: docSecp, expectedDID: TestCARFixtureHelper.authorDID)
        #expect(resolvedSecp.signingKey == .secp256k1PublicKey(secpKey.publicKey.compressedRepresentation))
        #expect(!resolvedSecp.publicKeyMultibase.hasPrefix("did:key:"))

        // 3. Document with only #atproto_space MUST fail for public #atproto key extraction
        let docSpaceOnly = DIDDocument(
            context: ["https://www.w3.org/ns/did/v1"],
            id: TestCARFixtureHelper.authorDID,
            alsoKnownAs: [],
            verificationMethod: [
                VerificationMethod(
                    id: "\(TestCARFixtureHelper.authorDID)#atproto_space",
                    type: "Multikey",
                    controller: TestCARFixtureHelper.authorDID,
                    publicKeyMultibase: p256Multikey
                )
            ],
            service: []
        )
        #expect(throws: RepoVerifierError.missingAtprotoVerificationMethod(TestCARFixtureHelper.authorDID)) {
            try RepoVerifier.extractAtprotoSigningKey(from: docSpaceOnly, expectedDID: TestCARFixtureHelper.authorDID)
        }

        // 4. DID document with mismatched id MUST fail
        #expect(throws: RepoVerifierError.didDocumentMismatch(expected: "did:plc:other", actual: TestCARFixtureHelper.authorDID)) {
            try RepoVerifier.extractAtprotoSigningKey(from: docP256, expectedDID: "did:plc:other")
        }
    }

    @Test("RepoVerifier verifies valid P-256 and secp256k1 ATProto v3 commits and rejects tampered, wrong-key, wrong-version, and high-S signatures")
    func testVerifyPublicV3CommitSignatures() throws {
        let did = TestCARFixtureHelper.authorDID
        let rev = TestCARFixtureHelper.revision
        let dataCID = CID.fromDAGCBOR(Data([0xa1, 0x61, 0x65, 0x80]))
        let prevCID = CID.fromDAGCBOR(Data([0xa1, 0x61, 0x61, 0x01]))

        let p256Private = try P256.Signing.PrivateKey(rawRepresentation: TestCARFixtureHelper.privateKeyRaw)
        let p256AuthorKey = AuthorSigningKey.p256(p256Private.publicKey)

        // 1. Valid P-256 commit with prev: NSNull()
        let unsignedWithNullPrev = RepoVerifier.encodeUnsignedV3Commit(
            did: did,
            data: dataCID,
            rev: rev,
            prev: nil,
            includeNullPrev: true
        )
        let p256Sig = try P256WireSignature.sign(unsignedWithNullPrev, using: p256Private)
        let validP256Commit: [String: Any] = [
            "did": did,
            "version": 3,
            "data": dataCID,
            "rev": rev,
            "prev": NSNull(),
            "sig": p256Sig,
        ]
        let verifiedP256 = try RepoVerifier.verifyPublicV3Commit(
            validP256Commit,
            expectedDID: did,
            signingKey: p256AuthorKey
        )
        #expect(verifiedP256.did == did)
        #expect(verifiedP256.rev == rev)
        #expect(verifiedP256.dataCID == dataCID)

        // 2. Valid P-256 commit with prev: CID
        let unsignedWithPrevCID = RepoVerifier.encodeUnsignedV3Commit(
            did: did,
            data: dataCID,
            rev: rev,
            prev: prevCID,
            includeNullPrev: false
        )
        let prevSig = try P256WireSignature.sign(unsignedWithPrevCID, using: p256Private)
        let validPrevCommit: [String: Any] = [
            "did": did,
            "version": 3,
            "data": dataCID,
            "rev": rev,
            "prev": prevCID,
            "sig": prevSig,
        ]
        _ = try RepoVerifier.verifyPublicV3Commit(validPrevCommit, expectedDID: did, signingKey: p256AuthorKey)

        // 3. Valid secp256k1 commit
        let secpPrivate = try K256Keypair(rawRepresentation: TestCARFixtureHelper.secp256k1PrivateRaw)
        let secpAuthorKey = AuthorSigningKey.secp256k1PublicKey(secpPrivate.publicKey.compressedRepresentation)
        let secpSig = try secpPrivate.sign(unsignedWithNullPrev)
        let validSecpCommit: [String: Any] = [
            "did": did,
            "version": 3,
            "data": dataCID,
            "rev": rev,
            "prev": NSNull(),
            "sig": secpSig,
        ]
        let verifiedSecp = try RepoVerifier.verifyPublicV3Commit(
            validSecpCommit,
            expectedDID: did,
            signingKey: secpAuthorKey
        )
        #expect(verifiedSecp.rev == rev)

        // 4. Tampered signature fails
        var tamperedSig = p256Sig
        tamperedSig[0] ^= 0xff
        var tamperedCommit = validP256Commit
        tamperedCommit["sig"] = tamperedSig
        #expect(throws: RepoVerifierError.invalidCommitSignature) {
            try RepoVerifier.verifyPublicV3Commit(tamperedCommit, expectedDID: did, signingKey: p256AuthorKey)
        }

        // 5. Wrong signing key fails
        let wrongKey = AuthorSigningKey.p256(P256.Signing.PrivateKey().publicKey)
        #expect(throws: RepoVerifierError.invalidCommitSignature) {
            try RepoVerifier.verifyPublicV3Commit(validP256Commit, expectedDID: did, signingKey: wrongKey)
        }

        // 6. Missing sig fails
        var unsignedCommit = validP256Commit
        unsignedCommit.removeValue(forKey: "sig")
        #expect(throws: RepoVerifierError.self) {
            try RepoVerifier.verifyPublicV3Commit(unsignedCommit, expectedDID: did, signingKey: p256AuthorKey)
        }

        // 7. Wrong version fails (version == 2 or Bool)
        var wrongVersionCommit = validP256Commit
        wrongVersionCommit["version"] = 2
        #expect(throws: RepoVerifierError.self) {
            try RepoVerifier.verifyPublicV3Commit(wrongVersionCommit, expectedDID: did, signingKey: p256AuthorKey)
        }

        // 8. Non-canonical high-S secp256k1 signature (s' = n - s) is rejected
        let secpOrderN: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
            0xba, 0xae, 0xdc, 0xe6, 0xaf, 0x48, 0xa0, 0x3b,
            0xbf, 0xd2, 0x5e, 0x8c, 0xd0, 0x36, 0x41, 0x41,
        ]
        let highSSecpSig = Data(secpSig.prefix(32)) + subtractBigEndian(secpOrderN, Array(secpSig.suffix(32)))
        var highSSecpCommit = validSecpCommit
        highSSecpCommit["sig"] = highSSecpSig
        #expect(throws: RepoVerifierError.invalidCommitSignature) {
            try RepoVerifier.verifyPublicV3Commit(highSSecpCommit, expectedDID: did, signingKey: secpAuthorKey)
        }

        // 9. Non-canonical high-S P-256 signature (s' = n - s) is rejected
        let p256OrderN: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xbc, 0xe6, 0xfa, 0xad, 0xa7, 0x17, 0x9e, 0x84,
            0xf3, 0xb9, 0xca, 0xc2, 0xfc, 0x63, 0x25, 0x51,
        ]
        let highSP256Sig = Data(p256Sig.prefix(32)) + subtractBigEndian(p256OrderN, Array(p256Sig.suffix(32)))
        var highSP256Commit = validP256Commit
        highSP256Commit["sig"] = highSP256Sig
        #expect(throws: RepoVerifierError.invalidCommitSignature) {
            try RepoVerifier.verifyPublicV3Commit(highSP256Commit, expectedDID: did, signingKey: p256AuthorKey)
        }
    }

    private func subtractBigEndian(_ a: [UInt8], _ b: [UInt8]) -> Data {
        var result = [UInt8](repeating: 0, count: a.count)
        var borrow = 0
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            let diff = Int(a[i]) - Int(b[i]) - borrow
            if diff < 0 {
                result[i] = UInt8(diff + 256)
                borrow = 1
            } else {
                result[i] = UInt8(diff)
                borrow = 0
            }
        }
        return Data(result)
    }
}

// Helper for test Base58BTC multikey encoding
private enum Base58BTCEncoder {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)

    static func encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var digits = [UInt8](repeating: 0, count: data.count * 138 / 100 + 1)
        var digitLength = 1
        for byte in data {
            var carry = Int(byte)
            for index in 0 ..< digitLength {
                carry += Int(digits[index]) << 8
                digits[index] = UInt8(carry % 58)
                carry /= 58
            }
            while carry > 0 {
                digits[digitLength] = UInt8(carry % 58)
                digitLength += 1
                carry /= 58
            }
        }
        let leadingZeros = data.prefix { $0 == 0 }.count
        var output = [UInt8](repeating: alphabet[0], count: leadingZeros)
        output.append(contentsOf: digits[..<digitLength].reversed().map { alphabet[Int($0)] })
        return String(decoding: output, as: UTF8.self)
    }
}

extension RepoVerifier {
    /// Extracts the public signing key bytes from a DIDDocument.
    /// Requires an exact `#atproto_space` or `#atproto` method belonging to `doc.id`; no other fallback.
    static func extractSigningKey(from doc: DIDDocument) throws -> Data {
        let method = doc.verificationMethod.first {
            $0.id == "#atproto_space" || $0.id == "\(doc.id)#atproto_space"
        } ?? doc.verificationMethod.first {
            $0.id == "#atproto" || $0.id == "\(doc.id)#atproto"
        }

        guard let method else {
            throw RepoVerifierError.missingVerificationMethod(doc.id)
        }

        return try decodePublicKeyMultibase(method.publicKeyMultibase)
    }
}
