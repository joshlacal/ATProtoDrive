//
//  BackupServiceTests.swift
//  ATProtoDriveTests
//

import CryptoKit
import Darwin
import Foundation
import os
import Petrel
import PetrelCrypto
import Testing
@testable import ATProtoDrive
@testable import DriveCore

// MARK: - Minimal Deterministic Public CAR v1 Builder for Offline Tests

private enum BackupTestCBOR {
    static func header(major: UInt8, argument: UInt64) -> Data {
        let prefix = major << 5
        var result = Data()
        switch argument {
        case 0 ..< 24:
            result.append(prefix | UInt8(argument))
        case 24 ... UInt64(UInt8.max):
            result.append(prefix | 24)
            result.append(UInt8(argument))
        case (UInt64(UInt8.max) + 1) ... UInt64(UInt16.max):
            result.append(prefix | 25)
            var value = UInt16(argument).bigEndian
            result.append(Data(bytes: &value, count: MemoryLayout<UInt16>.size))
        case (UInt64(UInt16.max) + 1) ... UInt64(UInt32.max):
            result.append(prefix | 26)
            var value = UInt32(argument).bigEndian
            result.append(Data(bytes: &value, count: MemoryLayout<UInt32>.size))
        default:
            result.append(prefix | 27)
            var value = argument.bigEndian
            result.append(Data(bytes: &value, count: MemoryLayout<UInt64>.size))
        }
        return result
    }

    static func uint(_ value: UInt64) -> Data {
        header(major: 0, argument: value)
    }

    static func bytes(_ value: Data) -> Data {
        header(major: 2, argument: UInt64(value.count)) + value
    }

    static func text(_ value: String) -> Data {
        let utf8 = Data(value.utf8)
        return header(major: 3, argument: UInt64(utf8.count)) + utf8
    }

    static func array(_ items: [Data]) -> Data {
        items.reduce(header(major: 4, argument: UInt64(items.count))) { $0 + $1 }
    }

    static func map(_ pairs: [(String, Data)]) -> Data {
        let sorted = pairs.sorted { a, b in
            let aBytes = a.0.utf8
            let bBytes = b.0.utf8
            if aBytes.count != bBytes.count {
                return aBytes.count < bBytes.count
            }
            return aBytes.lexicographicallyPrecedes(bBytes)
        }
        return sorted.reduce(header(major: 5, argument: UInt64(sorted.count))) { $0 + text($1.0) + $1.1 }
    }

    static func link(_ cid: CID) -> Data {
        header(major: 6, argument: 42) + bytes(Data([0x00]) + cid.bytes)
    }

    static func null() -> Data {
        Data([0xf6])
    }
}

private enum BackupTestBase58BTC {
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

private struct BackupTestPublicCARBuilder {
    private var blocks: [(cid: CID, payload: Data)] = []

    static func varint(_ value: Int) -> Data {
        var remaining = UInt64(value)
        var result = Data()
        repeat {
            var byte = UInt8(remaining & 0x7F)
            remaining >>= 7
            if remaining != 0 { byte |= 0x80 }
            result.append(byte)
        } while remaining != 0
        return result
    }

    mutating func add(_ payload: Data) -> CID {
        let cid = CID.fromDAGCBOR(payload)
        blocks.append((cid, payload))
        return cid
    }

    func archive(root: CID) -> Data {
        let header = BackupTestCBOR.map([
            ("roots", BackupTestCBOR.array([BackupTestCBOR.link(root)])),
            ("version", BackupTestCBOR.uint(1)),
        ])
        var result = Self.varint(header.count) + header
        for block in blocks {
            let framed = block.cid.bytes + block.payload
            result += Self.varint(framed.count) + framed
        }
        return result
    }

    enum CommitSigningMode {
        case p256
        case secp256k1
        case unsigned
        case tamperedSignature
    }

    static func makeSamplePublicCAR(
        did: String = "did:plc:ewvi7nxzyoun6zhxrhs64oiz",
        rev: String = "3l3vbfz2zsk22",
        signingMode: CommitSigningMode = .p256
    ) throws -> (
        carData: Data,
        commitCID: CID,
        profileCID: CID,
        postCID: CID,
        resolvedSigningKey: RepoVerifier.ResolvedAtprotoSigningKey
    ) {
        var builder = BackupTestPublicCARBuilder()

        let profileCID = builder.add(BackupTestCBOR.map([
            ("$type", BackupTestCBOR.text("app.bsky.actor.profile")),
            ("displayName", BackupTestCBOR.text("Alice Backup Test")),
        ]))

        let postCID = builder.add(BackupTestCBOR.map([
            ("$type", BackupTestCBOR.text("app.bsky.feed.post")),
            ("text", BackupTestCBOR.text("Offline backup verification post")),
            ("createdAt", BackupTestCBOR.text("2026-08-23T12:00:00.000Z")),
        ]))

        // Strictly sorted MST keys: "app.bsky.actor.profile/self" < "app.bsky.feed.post/3kpost1"
        let entry1 = BackupTestCBOR.map([
            ("p", BackupTestCBOR.uint(0)),
            ("k", BackupTestCBOR.bytes(Data("app.bsky.actor.profile/self".utf8))),
            ("v", BackupTestCBOR.link(profileCID)),
        ])
        let entry2 = BackupTestCBOR.map([
            ("p", BackupTestCBOR.uint(0)),
            ("k", BackupTestCBOR.bytes(Data("app.bsky.feed.post/3kpost1".utf8))),
            ("v", BackupTestCBOR.link(postCID)),
        ])

        let rootMSTCID = builder.add(BackupTestCBOR.map([
            ("e", BackupTestCBOR.array([entry1, entry2])),
        ]))

        let unsignedPairs: [(String, Data)] = [
            ("did", BackupTestCBOR.text(did)),
            ("version", BackupTestCBOR.uint(3)),
            ("data", BackupTestCBOR.link(rootMSTCID)),
            ("rev", BackupTestCBOR.text(rev)),
            ("prev", BackupTestCBOR.null()),
        ]
        let unsignedCommitBytes = BackupTestCBOR.map(unsignedPairs)

        let resolvedSigningKey: RepoVerifier.ResolvedAtprotoSigningKey
        var commitPairs = unsignedPairs

        switch signingMode {
        case .p256:
            let privateKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
            let rawMulticodec = Data([0x80, 0x24]) + privateKey.publicKey.compressedRepresentation
            let multibase = "z" + BackupTestBase58BTC.encode(rawMulticodec)
            let sig = try P256WireSignature.sign(unsignedCommitBytes, using: privateKey)
            commitPairs.append(("sig", BackupTestCBOR.bytes(sig)))
            resolvedSigningKey = RepoVerifier.ResolvedAtprotoSigningKey(
                signingKey: .p256(privateKey.publicKey),
                publicKeyMultibase: multibase,
                rawMulticodecBytes: rawMulticodec
            )

        case .secp256k1:
            let secpKey = try K256Keypair(rawRepresentation: Data(repeating: 0x22, count: 32))
            let rawMulticodec = Data([0xe7, 0x01]) + secpKey.publicKey.compressedRepresentation
            let multibase = "z" + BackupTestBase58BTC.encode(rawMulticodec)
            let sig = try secpKey.sign(unsignedCommitBytes)
            commitPairs.append(("sig", BackupTestCBOR.bytes(sig)))
            resolvedSigningKey = RepoVerifier.ResolvedAtprotoSigningKey(
                signingKey: .secp256k1PublicKey(secpKey.publicKey.compressedRepresentation),
                publicKeyMultibase: multibase,
                rawMulticodecBytes: rawMulticodec
            )

        case .unsigned:
            let privateKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
            let rawMulticodec = Data([0x80, 0x24]) + privateKey.publicKey.compressedRepresentation
            let multibase = "z" + BackupTestBase58BTC.encode(rawMulticodec)
            resolvedSigningKey = RepoVerifier.ResolvedAtprotoSigningKey(
                signingKey: .p256(privateKey.publicKey),
                publicKeyMultibase: multibase,
                rawMulticodecBytes: rawMulticodec
            )

        case .tamperedSignature:
            let privateKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
            let rawMulticodec = Data([0x80, 0x24]) + privateKey.publicKey.compressedRepresentation
            let multibase = "z" + BackupTestBase58BTC.encode(rawMulticodec)
            var sig = try P256WireSignature.sign(unsignedCommitBytes, using: privateKey)
            sig[0] ^= 0xff
            commitPairs.append(("sig", BackupTestCBOR.bytes(sig)))
            resolvedSigningKey = RepoVerifier.ResolvedAtprotoSigningKey(
                signingKey: .p256(privateKey.publicKey),
                publicKeyMultibase: multibase,
                rawMulticodecBytes: rawMulticodec
            )
        }

        let commitCID = builder.add(BackupTestCBOR.map(commitPairs))

        return (
            carData: builder.archive(root: commitCID),
            commitCID: commitCID,
            profileCID: profileCID,
            postCID: postCID,
            resolvedSigningKey: resolvedSigningKey
        )
    }
}

private func makeIsolatedTempDirectory(prefix: String = "ATProtoDriveBackupTests") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private enum StubBackupProtocolAction: Sendable {
    case response(statusCode: Int, headers: [String: String], chunks: [Data])
    case hangBeforeResponse(onStarted: @Sendable () -> Void)
    case hangAfterFirstChunk(statusCode: Int, headers: [String: String], firstChunk: Data, onChunkDelivered: @Sendable () -> Void)
}

private final class StubBackupURLProtocol: URLProtocol, @unchecked Sendable {
    private static let state = OSAllocatedUnfairLock(
        initialState: [String: StubBackupProtocolAction]()
    )

    static func register(routeKey: String, action: StubBackupProtocolAction) {
        state.withLock { $0[routeKey] = action }
    }

    static func clear(routeKeys: [String]) {
        state.withLock { routes in
            for key in routeKeys {
                routes.removeValue(forKey: key)
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let action = Self.state.withLock { $0[url.absoluteString] }
        guard let action else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        switch action {
        case .response(let statusCode, let headers, let chunks):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)

        case .hangBeforeResponse(let onStarted):
            onStarted()
            // Intentionally leave request open before response headers until cancelled via stopLoading().

        case .hangAfterFirstChunk(let statusCode, let headers, let firstChunk, let onChunkDelivered):
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: firstChunk)
            onChunkDelivered()
            // Intentionally leave request open until cancelled via stopLoading().
        }
    }

    override func stopLoading() {}
}

// MARK: - Tests

@Suite("Backup Service and Store Tests")
struct BackupServiceTests {
    private static let aliceDID = "did:plc:ewvi7nxzyoun6zhxrhs64oiz"
    private static let bobDID = "did:plc:z72i7hdynmk6r22z27h6tvur"

    @Test("Encrypted public and Space archives recover offline with a fresh package ID and regenerated records")
    func encryptedPackages() async throws {
        let directory = try DriveTestDirectory()
        defer { directory.cleanUp() }
        let did = Self.aliceDID
        let pds = try #require(URL(string: "https://writer.pds.example"))
        let sample = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: did, rev: "3l3vbfz2zsk22")
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in sample.carData },
            resolveAtprotoSigningKey: { _ in sample.resolvedSigningKey }
        ))
        let publicPackage = try await service.createPublicBackup(did: did, pdsURL: pds, rootDirectory: directory.root)
        let fixture = try TestSTARFixtureHelper.makeFixture(authorDID: did, spaceURI: "at:space/\(did)/app.bsky.bookmarks/shared")
        let spacePackage = try await service.createSpaceBackup(
            space: SpaceItem(ref: fixture.spaceRef, accountDID: did),
            repo: RepoEntry(did: did, rev: TestCARFixtureHelper.revision, hash: ""),
            accountDID: did, fallbackOwnPDSURL: pds, rootDirectory: directory.root,
            clientGetRepo: { _, _ in (200, fixture.archive) },
            resolveDIDToPDS: { _ in throw DriveError.unsupportedServer },
            credentialGet: { _, _ in throw DriveError.unsupportedServer }
        )
        for package in [publicPackage, spacePackage] {
            let code = try LabyrinthFrames.generateCode()
            let url = try await DriveArchive.export(.repository(package, service), code: code, to: directory.root)
            #expect(try Data(contentsOf: url).range(of: Data(did.utf8)) == nil)
            let result = try await DriveArchive.restore(url, code: code, to: directory.disk, repositories: directory.root)
            guard case .repository(let restored) = result else { Issue.record("Expected repository package"); return }
            #expect(restored.id != package.id)
            #expect(restored.manifest.carSHA256 == package.manifest.carSHA256)
            #expect(restored.manifest.accessClassification == package.manifest.accessClassification)
            #expect(try await service.verifyPackage(at: restored.packageURL).isValid)
            #expect(try service.loadRecords(at: restored.packageURL) == service.loadRecords(at: package.packageURL))
        }
    }

    @Test("Public getRepo URL builder targets exact unauthenticated sync endpoint")
    func testMakePublicGetRepoURL() throws {
        let pdsURL = try #require(URL(string: "https://pds.example.com/"))
        let url = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: Self.aliceDID)
        #expect(url.absoluteString == "https://pds.example.com/xrpc/com.atproto.sync.getRepo?did=\(Self.aliceDID)")
    }

    @Test("Atomic public backup creates .atprotodrivebackup package, manifest round-trips, and passes verification")
    func testPublicBackupAtomicCreationAndManifestRoundTrip() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID, rev: "3l3vbfz2zsk22")

        actor ProgressRecorder {
            var updates: [(Int64, Int64?)] = []
            func record(_ completed: Int64, _ total: Int64?) { updates.append((completed, total)) }
        }
        let recorder = ProgressRecorder()

        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { requestedPDS, requestedDID, progress in
                #expect(requestedPDS == pdsURL)
                #expect(requestedDID == Self.aliceDID)
                progress?(Int64(fixture.carData.count / 2), Int64(fixture.carData.count))
                return fixture.carData
            },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await service.createPublicBackup(
            did: Self.aliceDID,
            handle: "alice.bsky.social",
            pdsURL: pdsURL,
            rootDirectory: rootDir,
            progressHandler: { completed, total in
                Task { await recorder.record(completed, total) }
            }
        )

        #expect(summary.packageURL.pathExtension == "atprotodrivebackup")
        #expect(FileManager.default.fileExists(atPath: summary.packageURL.path))

        // No temporary .staging-* directories may remain after atomic move
        let rootChildren = try FileManager.default.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: nil,
            options: []
        )
        #expect(rootChildren.allSatisfy { !$0.lastPathComponent.hasPrefix(".staging-") })
        #expect(rootChildren.count == 1)

        // Expected files exist inside package
        let carURL = summary.packageURL.appendingPathComponent("repo.car")
        let indexURL = summary.packageURL.appendingPathComponent("records-index.json")
        let manifestURL = summary.packageURL.appendingPathComponent("manifest.json")
        #expect(FileManager.default.fileExists(atPath: carURL.path))
        #expect(FileManager.default.fileExists(atPath: indexURL.path))
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))

        // Manifest JSON round-trip
        let loadedManifest = try service.loadManifest(at: summary.packageURL)
        #expect(loadedManifest.schemaVersion == 1)
        #expect(loadedManifest.backupID == summary.manifest.backupID)
        #expect(loadedManifest.accessClassification == .publicRepository(did: Self.aliceDID))
        #expect(loadedManifest.did == Self.aliceDID)
        #expect(loadedManifest.handle == "alice.bsky.social")
        #expect(loadedManifest.pdsURL == pdsURL)
        #expect(loadedManifest.spaceURI == nil)
        #expect(loadedManifest.commitRev == "3l3vbfz2zsk22")
        #expect(loadedManifest.commitCID == fixture.commitCID.string)
        #expect(loadedManifest.carFilename == "repo.car")
        #expect(loadedManifest.carSHA256 == BackupCoding.sha256Hex(of: fixture.carData))
        #expect(loadedManifest.carByteCount == Int64(fixture.carData.count))
        #expect(loadedManifest.recordCount == 2)
        #expect(loadedManifest.collectionCounts == [
            "app.bsky.actor.profile": 1,
            "app.bsky.feed.post": 1,
        ])
        #expect(loadedManifest.verified == true)
        #expect(loadedManifest.verificationTier == .cryptographicallyVerified)
        #expect(loadedManifest.verifiedSigningKeyMultibase == fixture.resolvedSigningKey.publicKeyMultibase)

        // Independent package verification succeeds
        let report = try await service.verifyPackage(at: summary.packageURL)
        #expect(report.isValid == true)
        #expect(report.tier == .cryptographicallyVerified)
        #expect(report.carSHA256Matches == true)
        #expect(report.manifestValid == true)
        #expect(report.recordCount == 2)
        #expect(report.commitRev == "3l3vbfz2zsk22")
        #expect(report.verifiedSigningKeyMultibase == fixture.resolvedSigningKey.publicKeyMultibase)
        #expect(report.issues.isEmpty)
    }

    @Test("Tampering with 1 byte of repo.car fails verifyPackage")
    func testTamperDetectionOnCARByteFlip() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // Modify a single byte in repo.car
        let carURL = summary.packageURL.appendingPathComponent("repo.car")
        var tampered = try Data(contentsOf: carURL)
        let lastIndex = tampered.index(before: tampered.endIndex)
        tampered[lastIndex] ^= 0x01
        try tampered.write(to: carURL, options: .atomic)

        let report = try await service.verifyPackage(at: summary.packageURL)
        #expect(report.isValid == false)
        #expect(report.carSHA256Matches == false)
        #expect(report.manifestValid == true)
        #expect(!report.issues.isEmpty)
    }

    @Test("Unsupported manifest schemaVersion and tampered records-index.json fail verifyPackage")
    func testManifestSchemaAndRecordsIndexTamperDetection() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // 1. Tamper records-index.json by dropping one record
        let indexURL = summary.packageURL.appendingPathComponent("records-index.json")
        let records = try service.loadRecords(at: summary.packageURL)
        let truncatedData = try BackupCoding.makeEncoder().encode(Array(records.prefix(1)))
        try truncatedData.write(to: indexURL, options: .atomic)

        let indexReport = try await service.verifyPackage(at: summary.packageURL)
        #expect(indexReport.isValid == false)
        #expect(indexReport.carSHA256Matches == true)
        #expect(indexReport.recordCount == 1)
        #expect(!indexReport.issues.isEmpty)

        // 2. Restore index and tamper manifest schemaVersion to 99
        let restoredData = try BackupCoding.makeEncoder().encode(records)
        try restoredData.write(to: indexURL, options: .atomic)

        let badManifest = BackupManifest(
            schemaVersion: 99,
            backupID: summary.manifest.backupID,
            createdAt: summary.manifest.createdAt,
            accessClassification: summary.manifest.accessClassification,
            did: summary.manifest.did,
            handle: summary.manifest.handle,
            pdsURL: summary.manifest.pdsURL,
            spaceURI: summary.manifest.spaceURI,
            commitRev: summary.manifest.commitRev,
            commitCID: summary.manifest.commitCID,
            carFilename: summary.manifest.carFilename,
            carSHA256: summary.manifest.carSHA256,
            carByteCount: summary.manifest.carByteCount,
            recordCount: summary.manifest.recordCount,
            collectionCounts: summary.manifest.collectionCounts,
            verified: summary.manifest.verified,
            verificationSummary: summary.manifest.verificationSummary
        )
        let manifestURL = summary.packageURL.appendingPathComponent("manifest.json")
        try BackupCoding.makeEncoder().encode(badManifest).write(to: manifestURL, options: .atomic)

        let schemaReport = try await service.verifyPackage(at: summary.packageURL)
        #expect(schemaReport.isValid == false)
        #expect(schemaReport.manifestValid == false)
        #expect(!schemaReport.issues.isEmpty)
    }

    @Test("Public CAR commit DID mismatch fails closed and cleans up staging directory")
    func testPublicBackupRejectsCommitDIDMismatch() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        // CAR claims bobDID while caller requests aliceDID
        let mismatchedFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.bobDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in mismatchedFixture.carData },
            resolveAtprotoSigningKey: { _ in mismatchedFixture.resolvedSigningKey }
        ))

        await #expect(throws: BackupError.self) {
            _ = try await service.createPublicBackup(
                did: Self.aliceDID,
                pdsURL: pdsURL,
                rootDirectory: rootDir
            )
        }

        let remaining = try FileManager.default.contentsOfDirectory(
            at: rootDir,
            includingPropertiesForKeys: nil,
            options: []
        )
        #expect(remaining.isEmpty)
    }

    @Test("Offline record loading and LocalBackupBrowserView filtering require zero network calls")
    func testOfflineRecordLoadingAndFiltering() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let createService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await createService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // Separate service whose network transport always throws — proves 100% offline read
        let offlineService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in
                throw BackupError.verificationFailed("Network must not be called for offline browsing")
            }
        ))

        let loadedRecords = try offlineService.loadRecords(at: summary.packageURL)
        #expect(loadedRecords.count == 2)
        #expect(Set(loadedRecords.map(\.id)) == [
            "app.bsky.actor.profile/self",
            "app.bsky.feed.post/3kpost1",
        ])

        let post = try #require(loadedRecords.first(where: { $0.collection == "app.bsky.feed.post" }))
        #expect(post.cid == fixture.postCID.string)
        #expect(post.prettyJSON.contains("Offline backup verification post"))

        let filteredByCollection = LocalBackupBrowserView.filterRecords(
            loadedRecords,
            collection: "app.bsky.feed.post",
            query: ""
        )
        #expect(filteredByCollection.map(\.id) == ["app.bsky.feed.post/3kpost1"])

        let filteredByJSON = LocalBackupBrowserView.filterRecords(
            loadedRecords,
            collection: nil,
            query: "Alice Backup Test"
        )
        #expect(filteredByJSON.map(\.id) == ["app.bsky.actor.profile/self"])
    }

    @Test("Space STAR backup routes own vs foreign writers exclusively without falling back to public sync and verifies archive")
    func testSpaceSTARBackupOwnAndForeignRoutingAndVerification() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let ownDID = Self.aliceDID
        let foreignDID = Self.bobDID
        let spaceURI = "at:space/\(ownDID)/app.bsky.bookmarks/shared"
        let ownFixture = try TestSTARFixtureHelper.makeFixture(authorDID: ownDID, spaceURI: spaceURI)
        let foreignFixture = try TestSTARFixtureHelper.makeFixture(authorDID: foreignDID, spaceURI: spaceURI)

        let spaceItem = SpaceItem(ref: ownFixture.spaceRef, accountDID: ownDID)
        let ownRepo = RepoEntry(did: ownDID, rev: TestCARFixtureHelper.revision, hash: "")
        let foreignRepo = RepoEntry(did: foreignDID, rev: TestCARFixtureHelper.revision, hash: "")

        actor CallTracker {
            var publicSyncCalls = 0
            var clientGetRepoCalls = 0
            var credentialGetCalls = 0
            var credentialURLs: [URL] = []

            func recordPublicSync() { publicSyncCalls += 1 }
            func recordClientGetRepo() { clientGetRepoCalls += 1 }
            func recordCredentialGet(_ url: URL) {
                credentialGetCalls += 1
                credentialURLs.append(url)
            }
        }
        let tracker = CallTracker()

        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in
                await tracker.recordPublicSync()
                throw BackupError.verificationFailed("Space backup must NEVER fall back to public sync")
            }
        ))

        let writerPDS = try #require(URL(string: "https://writer.pds.example"))

        // 1. Own writer repo backup
        let ownSummary = try await service.createSpaceBackup(
            space: spaceItem,
            repo: ownRepo,
            accountDID: ownDID,
            fallbackOwnPDSURL: writerPDS,
            rootDirectory: rootDir,
            clientGetRepo: { _, _ in
                await tracker.recordClientGetRepo()
                return (200, ownFixture.archive)
            },
            resolveDIDToPDS: { _ in writerPDS },
            credentialGet: { url, _ in
                await tracker.recordCredentialGet(url)
                return (200, ownFixture.archive)
            }
        )

        #expect(await tracker.publicSyncCalls == 0)
        #expect(await tracker.clientGetRepoCalls == 1)
        #expect(await tracker.credentialGetCalls == 0)
        #expect(ownSummary.manifest.isSpaceBackup == true)
        #expect(ownSummary.manifest.spaceURI == spaceURI)
        #expect(ownSummary.manifest.accessClassification == .permissionedSpace(spaceURI: spaceURI, writerDID: ownDID))
        #expect(ownSummary.manifest.commitRev == TestCARFixtureHelper.revision)
        #expect(ownSummary.manifest.recordCount == 2)

        let ownVerifyReport = try await service.verifyPackage(at: ownSummary.packageURL)
        #expect(ownVerifyReport.isValid == true)
        #expect(ownVerifyReport.carSHA256Matches == true)
        #expect(ownVerifyReport.manifestValid == true)
        #expect(ownVerifyReport.recordCount == 2)

        let ownRecords = try service.loadRecords(at: ownSummary.packageURL)
        #expect(ownRecords.count == 2)
        #expect(ownRecords.contains(where: { $0.id == "app.bsky.feed.post/one" && $0.prettyJSON.contains("hello") }))

        // 2. Foreign writer repo backup
        let foreignSummary = try await service.createSpaceBackup(
            space: spaceItem,
            repo: foreignRepo,
            accountDID: ownDID,
            rootDirectory: rootDir,
            clientGetRepo: { _, _ in
                await tracker.recordClientGetRepo()
                return (200, foreignFixture.archive)
            },
            resolveDIDToPDS: { _ in writerPDS },
            credentialGet: { url, _ in
                await tracker.recordCredentialGet(url)
                return (200, foreignFixture.archive)
            }
        )

        #expect(await tracker.publicSyncCalls == 0)
        #expect(await tracker.clientGetRepoCalls == 1)
        #expect(await tracker.credentialGetCalls == 1)
        let fetchedURL = try #require(await tracker.credentialURLs.first)
        #expect(fetchedURL.path == "/xrpc/com.atproto.space.getRepo")

        #expect(BackupStore.package(foreignSummary, matchesAccountDID: ownDID))
        #expect(BackupStore.package(foreignSummary, matchesAccountDID: foreignDID))
        #expect(!BackupStore.package(foreignSummary, matchesAccountDID: ownDID + "extra"))

        let foreignVerifyReport = try await service.verifyPackage(at: foreignSummary.packageURL)
        #expect(foreignVerifyReport.isValid == true)
        #expect(foreignVerifyReport.recordCount == 2)

        // 3. Tampering with 1 byte of the Space STAR repo.car fails verification
        let spaceCARURL = foreignSummary.packageURL.appendingPathComponent("repo.car")
        var tamperedSpaceBytes = try Data(contentsOf: spaceCARURL)
        let lastByte = tamperedSpaceBytes.index(before: tamperedSpaceBytes.endIndex)
        tamperedSpaceBytes[lastByte] ^= 0x01
        try tamperedSpaceBytes.write(to: spaceCARURL, options: .atomic)

        let tamperedSpaceReport = try await service.verifyPackage(at: foreignSummary.packageURL)
        #expect(tamperedSpaceReport.isValid == false)
        #expect(tamperedSpaceReport.carSHA256Matches == false)
        #expect(!tamperedSpaceReport.issues.isEmpty)
    }

    @Test("BackupStore reload, verify, export copy, and move-to-Trash update state cleanly")
    @MainActor
    func testBackupStoreLifecycleExportAndMoveToTrash() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveBackupStoreTests")
        let exportDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveBackupExportTests")
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: exportDir)
        }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let store = BackupStore(rootDirectory: rootDir, service: service)
        await store.reload()
        #expect(store.packages.isEmpty)
        #expect(store.isLoading == false)

        let created = try await store.createPublicBackup(
            did: Self.aliceDID,
            handle: "alice.bsky.social",
            pdsURL: pdsURL
        )
        #expect(store.packages.count == 1)
        #expect(store.packages(forAccountDID: Self.aliceDID).count == 1)
        #expect(store.otherPackages(excludingAccountDID: Self.aliceDID).isEmpty)

        // Verify via store
        let report = try await store.verify(package: created)
        #expect(report.isValid == true)
        #expect(store.verificationReports[created.id]?.isValid == true)

        // Load offline records via store
        let records = try await store.loadRecords(for: created)
        #expect(records.count == 2)

        // Export copy to another folder and verify copy integrity
        let exportedURL = exportDir.appendingPathComponent(created.packageURL.lastPathComponent, isDirectory: true)
        let copied = try await store.export(package: created, to: exportedURL)
        let copiedReport = try await service.verifyPackage(at: copied)
        #expect(copiedReport.isValid == true)

        // Move to Trash via store
        try await store.trash(package: created)
        #expect(store.packages.isEmpty)
        #expect(store.verificationReports[created.id] == nil)
        #expect(!FileManager.default.fileExists(atPath: created.packageURL.path))

        // Fresh store reload against the same directory confirms package is gone
        let reloadedStore = BackupStore(rootDirectory: rootDir, service: service)
        await reloadedStore.reload()
        #expect(reloadedStore.packages.isEmpty)
        #expect(reloadedStore.isLoading == false)
    }

    @Test("Private Space backups enforce 0o700 directories, 0o600 files, and isExcludedFromBackup")
    func testPrivateSpaceBackupEnforcesPrivateStorage() throws {
        let parentDir = try makeIsolatedTempDirectory(prefix: "ATProtoDrivePrivateBackupTests")
        defer { try? FileManager.default.removeItem(at: parentDir) }
        let rootDir = parentDir.appendingPathComponent("PrivateBackups", isDirectory: true)

        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let snapshot = try BackupService.Operations().verifyPublicCAR(fixture.carData, Self.aliceDID)
        let service = BackupService()
        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let spaceURI = "at:space/\(Self.aliceDID)/blue.catbird.drive.library/main"

        let summary = try service.writePackageAtomically(
            carData: fixture.carData,
            snapshot: snapshot,
            accessClassification: .permissionedSpace(spaceURI: spaceURI, writerDID: Self.aliceDID),
            did: Self.aliceDID,
            handle: nil,
            pdsURL: pdsURL,
            spaceURI: spaceURI,
            sanitizedBaseName: "space-main",
            rootDirectory: rootDir
        )

        let fm = FileManager.default
        let packageDir = summary.packageURL
        let carURL = packageDir.appendingPathComponent(BackupManifest.defaultCARFilename)
        let recordsURL = packageDir.appendingPathComponent(BackupManifest.recordsIndexFilename)
        let manifestURL = packageDir.appendingPathComponent(BackupManifest.manifestFilename)

        for directory in [rootDir, packageDir] {
            let mode = try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
            let excluded = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            #expect(mode == 0o700)
            #expect(excluded == true)
        }

        for file in [carURL, recordsURL, manifestURL] {
            let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            let excluded = try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
            #expect(mode == 0o600)
            #expect(excluded == true)
        }
    }

    // MARK: - Commit Signature Verification, Offline Tier & Legacy Manifests

    @Test("createPublicBackup succeeds with secp256k1 (ES256K) signed v3 commit and verifies online")
    func testCreatePublicBackupSecp256k1SignedCommit() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(
            did: Self.aliceDID,
            signingMode: .secp256k1
        )
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )
        #expect(summary.manifest.verified == true)
        #expect(summary.manifest.verificationTier == .cryptographicallyVerified)
        #expect(summary.manifest.verifiedSigningKeyMultibase == fixture.resolvedSigningKey.publicKeyMultibase)

        let report = try await service.verifyPackage(at: summary.packageURL)
        #expect(report.isValid == true)
        #expect(report.tier == .cryptographicallyVerified)
        #expect(report.isCryptographicallyVerified == true)
    }

    @Test("createPublicBackup fails closed on unsigned, tampered-signature, wrong-key, or unresolvable CAR")
    func testCreatePublicBackupFailsClosedOnInvalidSignatures() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))

        // 1. Unsigned CAR
        let unsignedFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(
            did: Self.aliceDID,
            signingMode: .unsigned
        )
        let unsignedService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in unsignedFixture.carData },
            resolveAtprotoSigningKey: { _ in unsignedFixture.resolvedSigningKey }
        ))
        await #expect(throws: BackupError.self) {
            _ = try await unsignedService.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL, rootDirectory: rootDir)
        }

        // 2. Tampered signature CAR
        let tamperedFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(
            did: Self.aliceDID,
            signingMode: .tamperedSignature
        )
        let tamperedService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in tamperedFixture.carData },
            resolveAtprotoSigningKey: { _ in tamperedFixture.resolvedSigningKey }
        ))
        await #expect(throws: BackupError.self) {
            _ = try await tamperedService.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL, rootDirectory: rootDir)
        }

        // 3. Validly signed CAR verified against wrong #atproto key
        let validFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID, signingMode: .p256)
        let otherKey = P256.Signing.PrivateKey()
        let otherRaw = Data([0x80, 0x24]) + otherKey.publicKey.compressedRepresentation
        let wrongResolvedKey = RepoVerifier.ResolvedAtprotoSigningKey(
            signingKey: .p256(otherKey.publicKey),
            publicKeyMultibase: "z" + BackupTestBase58BTC.encode(otherRaw),
            rawMulticodecBytes: otherRaw
        )
        let wrongKeyService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in validFixture.carData },
            resolveAtprotoSigningKey: { _ in wrongResolvedKey }
        ))
        await #expect(throws: BackupError.self) {
            _ = try await wrongKeyService.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL, rootDirectory: rootDir)
        }

        // 4. DID resolution failure
        let failingResolverService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in validFixture.carData },
            resolveAtprotoSigningKey: { _ in throw RepoVerifierError.missingAtprotoVerificationMethod(Self.aliceDID) }
        ))
        await #expect(throws: BackupError.self) {
            _ = try await failingResolverService.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL, rootDirectory: rootDir)
        }

        // No published or staging artifacts may remain
        let remaining = try FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil, options: [])
        #expect(remaining.isEmpty)
    }

    @Test("Online verifyPackage rejects forged commit even when SHA-256 and MST match, and fails closed on DID error; offline mode reports structurallyVerifiedOffline")
    func testOnlineVsOfflineVerifyPackageTiers() async throws {
        let rootDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let validFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID, signingMode: .p256)
        let createService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in validFixture.carData },
            resolveAtprotoSigningKey: { _ in validFixture.resolvedSigningKey }
        ))
        let summary = try await createService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // 1. Online verification with a different/rotated key fails even though SHA-256 and MST match
        let otherKey = P256.Signing.PrivateKey()
        let otherRaw = Data([0x80, 0x24]) + otherKey.publicKey.compressedRepresentation
        let wrongResolvedKey = RepoVerifier.ResolvedAtprotoSigningKey(
            signingKey: .p256(otherKey.publicKey),
            publicKeyMultibase: "z" + BackupTestBase58BTC.encode(otherRaw),
            rawMulticodecBytes: otherRaw
        )
        let wrongKeyService = BackupService(operations: .init(
            resolveAtprotoSigningKey: { _ in wrongResolvedKey }
        ))
        let wrongKeyReport = try await wrongKeyService.verifyPackage(at: summary.packageURL, policy: .onlineCryptographic)
        #expect(wrongKeyReport.isValid == false)
        #expect(wrongKeyReport.tier == .failed)
        #expect(wrongKeyReport.carSHA256Matches == true)
        #expect(!wrongKeyReport.issues.isEmpty)

        // 2. Online verification when DID resolution fails MUST NOT silently downgrade
        let unreachableDIDService = BackupService(operations: .init(
            resolveAtprotoSigningKey: { _ in throw BrowserFailure.transport("Offline") }
        ))
        let unreachableReport = try await unreachableDIDService.verifyPackage(at: summary.packageURL)
        #expect(unreachableReport.isValid == false)
        #expect(unreachableReport.tier == .failed)
        #expect(unreachableReport.isCryptographicallyVerified == false)

        // 3. Explicit offline structural-only verification requires zero network calls and reports structurallyVerifiedOffline
        actor ResolverCounter {
            var calls = 0
            func increment() { calls += 1 }
        }
        let counter = ResolverCounter()
        let offlineService = BackupService(operations: .init(
            resolveAtprotoSigningKey: { _ in
                await counter.increment()
                throw BrowserFailure.transport("Network must not be called in offline mode")
            }
        ))
        let offlineReport = try await offlineService.verifyPackage(
            at: summary.packageURL,
            policy: .offlineStructuralOnly
        )
        #expect(await counter.calls == 0)
        #expect(offlineReport.isValid == true)
        #expect(offlineReport.tier == .structurallyVerifiedOffline)
        #expect(offlineReport.isStructurallyVerifiedOffline == true)
        #expect(offlineReport.isCryptographicallyVerified == false)
        #expect(offlineReport.carSHA256Matches == true)
        #expect(offlineReport.issues.isEmpty)
        #expect(!offlineReport.notices.isEmpty)
    }

    @Test("Legacy schemaVersion 1 manifest without verificationTier decodes cleanly and is treated as unverified")
    func testLegacyManifestBackwardsCompatibility() throws {
        let legacyJSON = """
        {
          "accessClassification": {
            "publicRepository": {
              "did": "\(Self.aliceDID)"
            }
          },
          "backupID": "11111111-2222-3333-4444-555555555555",
          "carByteCount": 1234,
          "carFilename": "repo.car",
          "carSHA256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "collectionCounts": {
            "app.bsky.feed.post": 1
          },
          "commitCID": "bafyreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
          "commitRev": "3l3vbfz2zsk22",
          "createdAt": "2026-08-23T12:00:00Z",
          "did": "\(Self.aliceDID)",
          "pdsURL": "https://alice.pds.example",
          "recordCount": 1,
          "schemaVersion": 1,
          "verificationSummary": "Verified CAR v1",
          "verified": true
        }
        """
        let manifest = try BackupCoding.makeDecoder().decode(BackupManifest.self, from: Data(legacyJSON.utf8))
        #expect(manifest.schemaVersion == 1)
        #expect(manifest.verified == true)
        #expect(manifest.verificationTier == nil)
        #expect(manifest.verifiedSigningKeyMultibase == nil)
        #expect(manifest.effectiveVerificationTier == nil)
        #expect(manifest.isCryptographicallyVerifiedInManifest == false)
    }

    // MARK: - O_NOFOLLOW Symlink, FIFO & Oversized File Hardening

    @Test("Symlinks at package root or inside package are rejected by listPackages, loadManifest, loadRecords, verifyPackage, and copyPackage")
    func testSymlinkRejectionAcrossPackageOperations() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveSymlinkTests")
        let exportDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveSymlinkExportTests")
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: exportDir)
        }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let realPackage = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // 1. Symlinked package root directory
        let symlinkRootURL = rootDir.appendingPathComponent("linked.\(BackupManifest.packageExtension)", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRootURL, withDestinationURL: realPackage.packageURL)

        let listed = try service.listPackages(in: rootDir)
        #expect(listed.count == 1)
        #expect(listed.first?.packageURL.resolvingSymlinksInPath() == realPackage.packageURL.resolvingSymlinksInPath())

        #expect(throws: BackupError.self) {
            _ = try service.loadManifest(at: symlinkRootURL)
        }
        #expect(throws: BackupError.self) {
            _ = try service.loadRecords(at: symlinkRootURL)
        }
        await #expect(throws: BackupError.self) {
            _ = try await service.verifyPackage(at: symlinkRootURL)
        }
        #expect(throws: BackupError.self) {
            _ = try service.copyPackage(from: symlinkRootURL, to: exportDir.appendingPathComponent("out1.atprotodrivebackup"))
        }

        // 2. Replace repo.car inside a real package with a symlink to an external secret file
        let secretFile = exportDir.appendingPathComponent("secret.txt")
        try Data("top-secret".utf8).write(to: secretFile)
        let carURL = realPackage.packageURL.appendingPathComponent("repo.car")
        try FileManager.default.removeItem(at: carURL)
        try FileManager.default.createSymbolicLink(at: carURL, withDestinationURL: secretFile)

        let carSymlinkReport = try await service.verifyPackage(at: realPackage.packageURL, policy: .offlineStructuralOnly)
        #expect(carSymlinkReport.isValid == false)
        #expect(carSymlinkReport.tier == .failed)
        #expect(throws: BackupError.self) {
            _ = try service.copyPackage(from: realPackage.packageURL, to: exportDir.appendingPathComponent("out2.atprotodrivebackup"))
        }

        // 3. Replace records-index.json with a symlink
        let indexURL = realPackage.packageURL.appendingPathComponent("records-index.json")
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createSymbolicLink(at: indexURL, withDestinationURL: secretFile)
        #expect(throws: BackupError.self) {
            _ = try service.loadRecords(at: realPackage.packageURL)
        }

        // 4. Replace manifest.json with a symlink
        let manifestURL = realPackage.packageURL.appendingPathComponent("manifest.json")
        try FileManager.default.removeItem(at: manifestURL)
        try FileManager.default.createSymbolicLink(at: manifestURL, withDestinationURL: secretFile)
        #expect(throws: BackupError.self) {
            _ = try service.loadManifest(at: realPackage.packageURL)
        }
        #expect(try service.listPackages(in: rootDir).isEmpty)
    }

    @Test("FIFO special files inside a backup package fail safely without hanging")
    func testFIFORejectionWithoutHanging() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveFIFOTests")
        let exportDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveFIFOExportTests")
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: exportDir)
        }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let package = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // Replace repo.car with a FIFO named pipe (O_NONBLOCK + fstat S_IFREG must reject immediately)
        let carURL = package.packageURL.appendingPathComponent("repo.car")
        try FileManager.default.removeItem(at: carURL)
        let fifoResult = mkfifo(carURL.path, 0o600)
        #expect(fifoResult == 0)

        let report = try await service.verifyPackage(at: package.packageURL, policy: .offlineStructuralOnly)
        #expect(report.isValid == false)
        #expect(report.tier == .failed)

        #expect(throws: BackupError.self) {
            _ = try service.copyPackage(from: package.packageURL, to: exportDir.appendingPathComponent("fifo-out.atprotodrivebackup"))
        }
    }

    @Test("Oversized manifest, records index, and archive files are rejected cleanly")
    func testOversizedFileRejection() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveSizeTests")
        let exportDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveSizeExportTests")
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: exportDir)
        }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let createService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))
        let package = try await createService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // Strict file limits smaller than the sample package files
        let tightLimits = BackupService.FileLimits(
            maximumManifestBytes: 64,
            maximumRecordsIndexBytes: 32,
            maximumArchiveBytes: 32
        )
        let boundedService = BackupService(
            operations: createService.operations,
            fileLimits: tightLimits
        )

        #expect(try boundedService.listPackages(in: rootDir).isEmpty)
        #expect(throws: BackupError.archiveTooLarge(maxBytes: 64)) {
            _ = try boundedService.loadManifest(at: package.packageURL)
        }
        #expect(throws: BackupError.archiveTooLarge(maxBytes: 32)) {
            _ = try boundedService.loadRecords(at: package.packageURL)
        }
        let manifestOversizedReport = try await boundedService.verifyPackage(at: package.packageURL, policy: .offlineStructuralOnly)
        #expect(manifestOversizedReport.isValid == false)
        #expect(manifestOversizedReport.tier == .failed)

        #expect(throws: BackupError.self) {
            _ = try boundedService.copyPackage(from: package.packageURL, to: exportDir.appendingPathComponent("oversized.atprotodrivebackup"))
        }

        // Also test default 1 MiB cap on manifest.json directly
        let manifestURL = package.packageURL.appendingPathComponent("manifest.json")
        try Data(repeating: 0x20, count: BackupService.defaultMaximumManifestBytes + 1).write(to: manifestURL)
        #expect(throws: BackupError.archiveTooLarge(maxBytes: BackupService.defaultMaximumManifestBytes)) {
            _ = try createService.loadManifest(at: package.packageURL)
        }
    }

    @Test("JSONTreeNode parses nested objects, arrays, and primitives with stable expandable IDs")
    func jsonTreeNodeParsesNestedStructures() throws {
        let json = """
        {
          "$type": "app.bsky.feed.post",
          "text": "Hello offline vault",
          "count": 42,
          "pinned": true,
          "reply": null,
          "facets": [
            { "index": { "byteStart": 0, "byteEnd": 5 } }
          ]
        }
        """
        let roots = BackupJSONTreeNode.parse(jsonString: json)
        #expect(roots.map(\.key) == ["$type", "count", "facets", "pinned", "reply", "text"])

        let byKey = Dictionary(uniqueKeysWithValues: roots.compactMap { node in
            node.key.map { ($0, node) }
        })
        #expect(byKey["$type"]?.kind == .string("app.bsky.feed.post"))
        #expect(byKey["$type"]?.copyValue == "app.bsky.feed.post")
        #expect(byKey["count"]?.kind == .number("42"))
        #expect(byKey["pinned"]?.kind == .bool(true))
        #expect(byKey["reply"]?.kind == .null)
        #expect(byKey["facets"]?.kind == .array(count: 1))

        let expandable = BackupJSONTreeNode.allExpandableIDs(in: roots)
        #expect(expandable.contains("$.facets"))
        #expect(expandable.contains("$.facets[0]"))
        #expect(expandable.contains("$.facets[0].index"))
        #expect(!expandable.contains("$.text"))
    }

    // MARK: - Streaming Download Cleanup, Chunked Hashing, Lightweight Verification & Cooperative Cancellation

    @Test("Streaming public CAR download writes chunks to disk with incremental SHA-256 and cleans up on limit, HTTP error, or cancel")
    func testStreamingPublicCARDownloadAndCleanup() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveStreamDownloadTests")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdsURL = try #require(URL(string: "https://stream.pds.example"))
        let config = AnonymousHTTPTransport.makeEphemeralConfiguration(
            protocolClasses: [StubBackupURLProtocol.self]
        )
        let publicDNS: HostIPAddressResolver = { _ in ["93.184.216.34"] }

        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let fullCAR = fixture.carData
        let midpoint = fullCAR.count / 2
        let chunk1 = fullCAR.prefix(midpoint)
        let chunk2 = fullCAR.suffix(from: midpoint)

        let successURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: Self.aliceDID).absoluteString
        let overLimitDID = "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"
        let overLimitURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: overLimitDID).absoluteString
        let httpErrorDID = "did:plc:bbbbbbbbbbbbbbbbbbbbbbbb"
        let httpErrorURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: httpErrorDID).absoluteString
        let cancelDID = "did:plc:cccccccccccccccccccccccc"
        let cancelURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: cancelDID).absoluteString

        defer {
            StubBackupURLProtocol.clear(routeKeys: [successURL, overLimitURL, httpErrorURL, cancelURL])
        }

        // 1. Multi-chunk success: streams directly to disk and computes exact SHA-256
        StubBackupURLProtocol.register(
            routeKey: successURL,
            action: .response(
                statusCode: 200,
                headers: ["Content-Type": "application/vnd.ipld.car"],
                chunks: [Data(chunk1), Data(chunk2)]
            )
        )

        let destSuccess = tempDir.appendingPathComponent("success.car.tmp")
        let downloaded = try await BackupService.liveDownloadPublicRepoCAR(
            pdsURL: pdsURL,
            did: Self.aliceDID,
            destinationURL: destSuccess,
            maxBytes: fullCAR.count + 64,
            dnsResolver: publicDNS,
            sessionConfiguration: config,
            progress: nil
        )
        #expect(downloaded.fileURL == destSuccess)
        #expect(downloaded.byteCount == Int64(fullCAR.count))
        #expect(downloaded.sha256Hex == BackupCoding.sha256Hex(of: fullCAR))
        #expect(try Data(contentsOf: destSuccess) == fullCAR)

        // 2. Exceeding byte limit mid-stream fails with archiveTooLarge and removes temp file
        StubBackupURLProtocol.register(
            routeKey: overLimitURL,
            action: .response(
                statusCode: 200,
                headers: ["Content-Type": "application/vnd.ipld.car"],
                chunks: [Data(repeating: 0xAA, count: 64), Data(repeating: 0xBB, count: 64)]
            )
        )
        let destOverLimit = tempDir.appendingPathComponent("overlimit.car.tmp")
        await #expect(throws: BackupError.archiveTooLarge(maxBytes: 100)) {
            _ = try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: overLimitDID,
                destinationURL: destOverLimit,
                maxBytes: 100,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: destOverLimit.path))

        // 3. Non-2xx HTTP status removes temp file and surfaces BackupError.httpError
        StubBackupURLProtocol.register(
            routeKey: httpErrorURL,
            action: .response(
                statusCode: 404,
                headers: ["Content-Type": "application/json"],
                chunks: [Data("{\"error\":\"RepoNotFound\",\"message\":\"Not found\"}".utf8)]
            )
        )
        let destHTTPError = tempDir.appendingPathComponent("httperror.car.tmp")
        await #expect(throws: BackupError.self) {
            _ = try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: httpErrorDID,
                destinationURL: destHTTPError,
                maxBytes: 1024,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: destHTTPError.path))

        // 4. Canceling an in-flight download propagates CancellationError and removes temp file
        let (firstChunkStream, firstChunkContinuation) = AsyncStream<Void>.makeStream()
        StubBackupURLProtocol.register(
            routeKey: cancelURL,
            action: .hangAfterFirstChunk(
                statusCode: 200,
                headers: ["Content-Type": "application/vnd.ipld.car"],
                firstChunk: Data(repeating: 0xCC, count: 32),
                onChunkDelivered: {
                    firstChunkContinuation.yield(())
                    firstChunkContinuation.finish()
                }
            )
        )
        let destCancel = tempDir.appendingPathComponent("cancel.car.tmp")
        let downloadTask = Task {
            try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: cancelDID,
                destinationURL: destCancel,
                maxBytes: 1024,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
        }
        for await _ in firstChunkStream {
            break
        }
        downloadTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await downloadTask.value
        }
        #expect(!FileManager.default.fileExists(atPath: destCancel.path))
    }

    @Test("Streaming public CAR download preserves pre-existing destination files on rejection or cancellation")
    func testStreamingPublicCARDownloadPreservesPreExistingDestination() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "ATProtoDrivePreserveDestinationTests")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdsURL = try #require(URL(string: "https://preserve.pds.example"))
        let config = AnonymousHTTPTransport.makeEphemeralConfiguration(
            protocolClasses: [StubBackupURLProtocol.self]
        )
        let publicDNS: HostIPAddressResolver = { _ in ["93.184.216.34"] }
        let sentinelData = Data("pre-existing-destination-contents-must-not-change".utf8)

        let rejectedDNSDID = "did:plc:dddddddddddddddddddddddd"
        let oversizedHeaderDID = "did:plc:eeeeeeeeeeeeeeeeeeeeeeee"
        let collisionDID = "did:plc:ffffffffffffffffffffffff"
        let cancelBeforeCreateDID = "did:plc:gggggggggggggggggggggggg"

        let oversizedHeaderURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: oversizedHeaderDID).absoluteString
        let collisionURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: collisionDID).absoluteString
        let cancelBeforeCreateURL = try BackupService.makePublicGetRepoURL(pdsURL: pdsURL, did: cancelBeforeCreateDID).absoluteString

        defer {
            StubBackupURLProtocol.clear(routeKeys: [oversizedHeaderURL, collisionURL, cancelBeforeCreateURL])
        }

        // 1. Pre-flight DNS/restricted-IP rejection leaves pre-existing destination untouched
        let existingDNSURL = tempDir.appendingPathComponent("existing-dns.car")
        try sentinelData.write(to: existingDNSURL)
        await #expect(throws: BackupError.self) {
            _ = try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: rejectedDNSDID,
                destinationURL: existingDNSURL,
                maxBytes: 1024,
                dnsResolver: { _ in ["127.0.0.1"] },
                sessionConfiguration: config,
                progress: nil
            )
        }
        #expect(FileManager.default.fileExists(atPath: existingDNSURL.path))
        #expect(try Data(contentsOf: existingDNSURL) == sentinelData)

        // 2. Response rejected via Content-Length > maxBytes before opening destination preserves existing file
        StubBackupURLProtocol.register(
            routeKey: oversizedHeaderURL,
            action: .response(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/vnd.ipld.car",
                    "Content-Length": "4096",
                ],
                chunks: [Data(repeating: 0x11, count: 64)]
            )
        )
        let existingOversizedURL = tempDir.appendingPathComponent("existing-oversized.car")
        try sentinelData.write(to: existingOversizedURL)
        await #expect(throws: BackupError.archiveTooLarge(maxBytes: 100)) {
            _ = try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: oversizedHeaderDID,
                destinationURL: existingOversizedURL,
                maxBytes: 100,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
        }
        #expect(FileManager.default.fileExists(atPath: existingOversizedURL.path))
        #expect(try Data(contentsOf: existingOversizedURL) == sentinelData)

        // 3. Destination collision (O_CREAT | O_EXCL -> EEXIST) preserves existing file
        StubBackupURLProtocol.register(
            routeKey: collisionURL,
            action: .response(
                statusCode: 200,
                headers: ["Content-Type": "application/vnd.ipld.car"],
                chunks: [Data(repeating: 0x22, count: 32)]
            )
        )
        let existingCollisionURL = tempDir.appendingPathComponent("existing-collision.car")
        try sentinelData.write(to: existingCollisionURL)
        do {
            _ = try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: collisionDID,
                destinationURL: existingCollisionURL,
                maxBytes: 1024,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
            Issue.record("Expected POSIXError(.EEXIST) when destination already exists")
        } catch let posixError as POSIXError {
            #expect(posixError.code == .EEXIST)
        }
        #expect(FileManager.default.fileExists(atPath: existingCollisionURL.path))
        #expect(try Data(contentsOf: existingCollisionURL) == sentinelData)

        // 4. Cancellation before file creation preserves pre-existing destination
        let (requestStartedStream, requestStartedContinuation) = AsyncStream<Void>.makeStream()
        StubBackupURLProtocol.register(
            routeKey: cancelBeforeCreateURL,
            action: .hangBeforeResponse(onStarted: {
                requestStartedContinuation.yield(())
                requestStartedContinuation.finish()
            })
        )
        let existingCancelledURL = tempDir.appendingPathComponent("existing-cancelled.car")
        try sentinelData.write(to: existingCancelledURL)

        let cancelledTask = Task {
            try await BackupService.liveDownloadPublicRepoCAR(
                pdsURL: pdsURL,
                did: cancelBeforeCreateDID,
                destinationURL: existingCancelledURL,
                maxBytes: 1024,
                dnsResolver: publicDNS,
                sessionConfiguration: config,
                progress: nil
            )
        }
        for await _ in requestStartedStream {
            break
        }
        cancelledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
        #expect(FileManager.default.fileExists(atPath: existingCancelledURL.path))
        #expect(try Data(contentsOf: existingCancelledURL) == sentinelData)
    }

    @Test("createPublicBackup moves staged download file into final package and cleans up on failure")
    func testCreatePublicBackupMovesStagedFileAndCleansUp() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveStagedMoveTests")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)

        let service = BackupService(operations: .init(
            downloadPublicRepoCAR: { _, _, destinationURL, progress in
                try BackupService.writeStagedDownloadFile(fixture.carData, to: destinationURL)
                let sha256 = BackupCoding.sha256Hex(of: fixture.carData)
                progress?(Int64(fixture.carData.count), Int64(fixture.carData.count))
                return DownloadedPublicCARFile(
                    fileURL: destinationURL,
                    byteCount: Int64(fixture.carData.count),
                    sha256Hex: sha256
                )
            },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let summary = try await service.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        let children = try FileManager.default.contentsOfDirectory(at: rootDir, includingPropertiesForKeys: nil, options: [])
        #expect(children.count == 1)
        #expect(children.first?.lastPathComponent == summary.packageURL.lastPathComponent)
        #expect(children.allSatisfy { !$0.lastPathComponent.hasPrefix(".download-") && !$0.lastPathComponent.hasPrefix(".staging-") })

        let report = try await service.verifyPackage(at: summary.packageURL)
        #expect(report.isValid == true)
        #expect(report.carSHA256Matches == true)
    }

    @Test("Chunked hashBoundedRegularFile matches full SHA-256 and enforces size, symlink, and cancellation guards")
    func testChunkedHashBoundedRegularFile() async throws {
        let tempDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveChunkedHashTests")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data((0 ..< 4096).map { UInt8($0 & 0xFF) })
        let fileURL = tempDir.appendingPathComponent("sample.car")
        try payload.write(to: fileURL)

        // Small chunk size forces many chunk iterations and cooperative yields
        let digest = try await BackupService.hashBoundedRegularFile(
            fileURL,
            maximumBytes: payload.count,
            chunkSize: 137
        )
        #expect(digest.byteCount == Int64(payload.count))
        #expect(digest.sha256Hex == BackupCoding.sha256Hex(of: payload))

        // Exceeding maximumBytes fails with archiveTooLarge
        await #expect(throws: BackupError.archiveTooLarge(maxBytes: payload.count - 1)) {
            _ = try await BackupService.hashBoundedRegularFile(
                fileURL,
                maximumBytes: payload.count - 1,
                chunkSize: 137
            )
        }

        // Symlink is rejected via O_NOFOLLOW
        let symlinkURL = tempDir.appendingPathComponent("link.car")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: fileURL)
        await #expect(throws: BackupError.self) {
            _ = try await BackupService.hashBoundedRegularFile(
                symlinkURL,
                maximumBytes: payload.count,
                chunkSize: 137
            )
        }

        // Pre-canceled task propagates CancellationError
        let canceledTask = Task {
            try await BackupService.hashBoundedRegularFile(
                fileURL,
                maximumBytes: payload.count,
                chunkSize: 16
            )
        }
        canceledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await canceledTask.value
        }
    }

    @Test("verifyPackage uses lightweight metadata verification without invoking pretty JSON record extraction")
    func testVerifyPackageSkipsPrettyJSONFormatting() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveLightweightVerifyTests")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let publicFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let spaceURI = "at:space/\(Self.aliceDID)/app.bsky.bookmarks/shared"
        let spaceFixture = try TestSTARFixtureHelper.makeFixture(authorDID: Self.aliceDID, spaceURI: spaceURI)

        let createService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in publicFixture.carData },
            resolveAtprotoSigningKey: { _ in publicFixture.resolvedSigningKey }
        ))
        let publicPackage = try await createService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )
        let spacePackage = try await createService.createSpaceBackup(
            space: SpaceItem(ref: spaceFixture.spaceRef, accountDID: Self.aliceDID),
            repo: RepoEntry(did: Self.aliceDID, rev: TestCARFixtureHelper.revision, hash: ""),
            accountDID: Self.aliceDID,
            fallbackOwnPDSURL: pdsURL,
            rootDirectory: rootDir,
            clientGetRepo: { _, _ in (200, spaceFixture.archive) },
            resolveDIDToPDS: { _ in pdsURL },
            credentialGet: { _, _ in throw DriveError.unsupportedServer }
        )

        // Verification service whose full pretty-JSON extractors ALWAYS fail if called
        let lightweightOnlyService = BackupService(operations: .init(
            resolveAtprotoSigningKey: { _ in publicFixture.resolvedSigningKey },
            verifyPublicCAR: { _, _ in
                Issue.record("Full verifyPublicCAR (pretty JSON) must not be called by verifyPackage")
                throw BackupError.verificationFailed("Unexpected full public CAR extraction")
            },
            verifySignedPublicCAR: { _, _, _ in
                Issue.record("Full verifySignedPublicCAR (pretty JSON) must not be called by verifyPackage")
                throw BackupError.verificationFailed("Unexpected full signed public CAR extraction")
            },
            verifySpaceArchive: { _, _, _ in
                Issue.record("Full verifySpaceArchive (pretty JSON) must not be called by verifyPackage")
                throw BackupError.verificationFailed("Unexpected full Space STAR extraction")
            }
        ))

        let onlineReport = try await lightweightOnlyService.verifyPackage(
            at: publicPackage.packageURL,
            policy: .onlineCryptographic
        )
        #expect(onlineReport.isValid == true)
        #expect(onlineReport.tier == .cryptographicallyVerified)
        #expect(onlineReport.carSHA256Matches == true)
        #expect(onlineReport.recordCount == 2)
        #expect(onlineReport.issues.isEmpty)

        let offlineReport = try await lightweightOnlyService.verifyPackage(
            at: publicPackage.packageURL,
            policy: .offlineStructuralOnly
        )
        #expect(offlineReport.isValid == true)
        #expect(offlineReport.tier == .structurallyVerifiedOffline)
        #expect(offlineReport.carSHA256Matches == true)
        #expect(offlineReport.recordCount == 2)
        #expect(offlineReport.issues.isEmpty)

        let spaceReport = try await lightweightOnlyService.verifyPackage(at: spacePackage.packageURL)
        #expect(spaceReport.isValid == true)
        #expect(spaceReport.tier == .cryptographicallyVerified)
        #expect(spaceReport.carSHA256Matches == true)
        #expect(spaceReport.recordCount == 2)
        #expect(spaceReport.issues.isEmpty)

        // Direct lightweight metadata verifier checks
        let publicMeta = try BackupService.verifySignedPublicCARMetadata(
            data: publicFixture.carData,
            expectedDID: Self.aliceDID,
            signingKey: publicFixture.resolvedSigningKey
        )
        #expect(publicMeta.recordCount == 2)
        #expect(publicMeta.commitCID == publicFixture.commitCID.string)
        #expect(publicMeta.collectionCounts == [
            "app.bsky.actor.profile": 1,
            "app.bsky.feed.post": 1,
        ])

        let spaceMeta = try BackupService.verifySpaceSTARMetadata(
            data: spaceFixture.archive,
            space: spaceFixture.spaceRef,
            repoDID: Self.aliceDID
        )
        #expect(spaceMeta.recordCount == 2)
        #expect(spaceMeta.commitRev == TestCARFixtureHelper.revision)
    }

    @Test("Canceling verifyPackage stops promptly and propagates CancellationError")
    func testVerifyPackageCooperativeCancellation() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveCancelVerifyTests")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let createService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))
        let package = try await createService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        // 1. Pre-canceled task propagates CancellationError immediately
        let preCanceledTask = Task {
            try await createService.verifyPackage(at: package.packageURL, policy: .offlineStructuralOnly)
        }
        preCanceledTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await preCanceledTask.value
        }

        // 2. Mid-flight cancellation during online verification propagates CancellationError (not swallowed as report issue)
        let (resolverEnteredStream, resolverEnteredContinuation) = AsyncStream<Void>.makeStream()
        let suspendingService = BackupService(operations: .init(
            resolveAtprotoSigningKey: { _ in
                resolverEnteredContinuation.yield(())
                resolverEnteredContinuation.finish()
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return fixture.resolvedSigningKey
            }
        ))

        let verifyTask = Task {
            try await suspendingService.verifyPackage(at: package.packageURL, policy: .onlineCryptographic)
        }
        for await _ in resolverEnteredStream {
            break
        }
        verifyTask.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await verifyTask.value
        }
    }

    // MARK: - Async Offloading, Cancellation & Browser Cache Parity

    @Test("BackupStore async reload, loadRecords, export, and trash handle overlapping reloads and errors cleanly")
    @MainActor
    func testBackupStoreAsyncConcurrencyAndErrors() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveAsyncStoreTests")
        let exportDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveAsyncExportTests")
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: exportDir)
        }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let fixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID)
        let service = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in fixture.carData },
            resolveAtprotoSigningKey: { _ in fixture.resolvedSigningKey }
        ))

        let store = BackupStore(rootDirectory: rootDir, service: service)
        let created = try await store.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL)

        // Overlapping reloads converge cleanly with isLoading == false and consistent packages
        async let firstReload: Void = store.reload()
        async let secondReload: Void = store.reload()
        _ = await (firstReload, secondReload)
        #expect(store.isLoading == false)
        #expect(store.packages.map(\.id) == [created.id])
        #expect(store.error == nil)

        // Async export copies package off MainActor and verifies cleanly
        let exportURL = exportDir.appendingPathComponent("async-copy.\(BackupManifest.packageExtension)", isDirectory: true)
        let copied = try await store.export(package: created, to: exportURL)
        #expect(copied == exportURL)
        #expect(try await service.verifyPackage(at: copied).isValid)

        // Async trash removes package and updates published state
        try await store.trash(package: created)
        #expect(store.packages.isEmpty)
        #expect(store.error == nil)

        // Trashing an already-missing package surfaces BackupError and sets store.error
        await #expect(throws: BackupError.self) {
            try await store.trash(package: created)
        }
        #expect(store.error != nil)

        // Loading records from a missing package throws BackupError
        await #expect(throws: BackupError.self) {
            _ = try await store.loadRecords(for: created)
        }
    }

    @Test("Delayed pre-trash reload finishing after trash does not restore the trashed package or leave isLoading stuck")
    @MainActor
    func testBackupStoreDelayedPreTrashReloadDoesNotRestoreTrashedPackage() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveDelayedReloadTrashTests")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let aliceFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID, rev: "3l3vbfz2zsk22")
        let bobFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.bobDID, rev: "3l3vbfz2zsk99")

        let aliceService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in aliceFixture.carData },
            resolveAtprotoSigningKey: { _ in aliceFixture.resolvedSigningKey }
        ))
        let bobService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in bobFixture.carData },
            resolveAtprotoSigningKey: { _ in bobFixture.resolvedSigningKey }
        ))

        let packageToTrash = try await aliceService.createPublicBackup(
            did: Self.aliceDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )
        let remainingPackage = try await bobService.createPublicBackup(
            did: Self.bobDID,
            pdsURL: pdsURL,
            rootDirectory: rootDir
        )

        actor ReloadGate {
            private var shouldPauseNextReload = false
            private var snapshotCaptured = false
            private var snapshotWaiters: [CheckedContinuation<Void, Never>] = []
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var isReleased = false

            func armNextReload() {
                shouldPauseNextReload = true
                snapshotCaptured = false
                isReleased = false
            }

            func pauseIfArmed() async {
                guard shouldPauseNextReload else { return }
                shouldPauseNextReload = false
                snapshotCaptured = true
                for waiter in snapshotWaiters {
                    waiter.resume()
                }
                snapshotWaiters.removeAll()

                if isReleased { return }
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }

            func waitUntilSnapshotCaptured() async {
                if snapshotCaptured { return }
                await withCheckedContinuation { continuation in
                    snapshotWaiters.append(continuation)
                }
            }

            func release() {
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let gate = ReloadGate()
        defer { Task { await gate.release() } }

        let store = BackupStore(
            rootDirectory: rootDir,
            service: aliceService,
            listPackagesOperation: { service, directory in
                let snapshot = try await Task.detached(priority: .userInitiated) {
                    try service.listPackages(in: directory)
                }.value
                await gate.pauseIfArmed()
                return snapshot
            }
        )

        // Initial reload populates both packages cleanly
        await store.reload()
        #expect(Set(store.packages.map(\.id)) == [packageToTrash.id, remainingPackage.id])
        #expect(store.isLoading == false)

        // Populate a verification report for the package we are about to trash
        let report = try await store.verify(package: packageToTrash)
        #expect(report.isValid == true)
        #expect(store.verificationReports[packageToTrash.id] != nil)

        // Start a reload that captures the pre-trash directory listing (both packages) and pauses before returning
        await gate.armNextReload()
        let delayedReload = Task {
            await store.reload()
        }
        await gate.waitUntilSnapshotCaptured()
        #expect(store.isLoading == true)

        // Trash the package while the pre-trash reload is paused in flight
        try await store.trash(package: packageToTrash)
        #expect(store.packages.map(\.id) == [remainingPackage.id])
        #expect(store.verificationReports[packageToTrash.id] == nil)
        #expect(store.isLoading == false)
        #expect(store.error == nil)
        #expect(!FileManager.default.fileExists(atPath: packageToTrash.packageURL.path))

        // Release the delayed pre-trash listing so it finishes AFTER trash has completed
        await gate.release()
        await delayedReload.value

        // Stale pre-trash listing must NOT re-insert the trashed package or leave isLoading stuck
        #expect(store.packages.map(\.id) == [remainingPackage.id])
        #expect(store.verificationReports[packageToTrash.id] == nil)
        #expect(store.isLoading == false)
        #expect(store.error == nil)

        // A subsequent fresh reload still works normally
        await store.reload()
        #expect(store.packages.map(\.id) == [remainingPackage.id])
        #expect(store.isLoading == false)
        #expect(store.error == nil)
    }

    @Test("Rapid package switches cancel stale loadRecords tasks without corrupting newer loads")
    @MainActor
    func testBackupStoreLoadRecordsCancellationDuringRapidPackageSwitches() async throws {
        let rootDir = try makeIsolatedTempDirectory(prefix: "ATProtoDriveCancelSwitchTests")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let pdsURL = try #require(URL(string: "https://alice.pds.example"))
        let aliceFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.aliceDID, rev: "3l3vbfz2zsk22")
        let bobFixture = try BackupTestPublicCARBuilder.makeSamplePublicCAR(did: Self.bobDID, rev: "3l3vbfz2zsk99")

        let aliceService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in aliceFixture.carData },
            resolveAtprotoSigningKey: { _ in aliceFixture.resolvedSigningKey }
        ))
        let bobService = BackupService(operations: .init(
            fetchPublicRepoCAR: { _, _, _ in bobFixture.carData },
            resolveAtprotoSigningKey: { _ in bobFixture.resolvedSigningKey }
        ))

        let packageA = try await aliceService.createPublicBackup(did: Self.aliceDID, pdsURL: pdsURL, rootDirectory: rootDir)
        let packageB = try await bobService.createPublicBackup(did: Self.bobDID, pdsURL: pdsURL, rootDirectory: rootDir)

        let store = BackupStore(rootDirectory: rootDir, service: aliceService)
        await store.reload()
        #expect(store.packages.count == 2)

        // Cancel a load task immediately (simulating rapid switch from packageA to packageB)
        let cancelledTask = Task {
            try await store.loadRecords(for: packageA)
        }
        cancelledTask.cancel()

        let activeTask = Task {
            try await store.loadRecords(for: packageB)
        }

        do {
            _ = try await cancelledTask.value
        } catch is CancellationError {
            // Expected when cancelled before completion
        }

        let activeRecords = try await activeTask.value
        #expect(activeRecords.count == 2)
        #expect(Set(activeRecords.map(\.id)) == [
            "app.bsky.actor.profile/self",
            "app.bsky.feed.post/3kpost1",
        ])

        // Cancelled reload does not leave store stuck loading or with an error
        let cancelledReload = Task {
            await store.reload()
        }
        cancelledReload.cancel()
        await cancelledReload.value
        #expect(store.isLoading == false)
        #expect(store.error == nil)
    }

    @Test("LocalBackupBrowserView cached collection entries, O(1) lookup, and filterAndSortRecords match filterRecords parity")
    @MainActor
    func testLocalBackupBrowserViewFilterSortAndCacheParity() {
        let records: [BackupRecordEntry] = [
            BackupRecordEntry(
                collection: "app.bsky.feed.post",
                rkey: "3kpost2",
                cid: "bafyreizpost2",
                prettyJSON: #"{"text":"Beta offline note","tags":["swift"]}"#
            ),
            BackupRecordEntry(
                collection: "app.bsky.actor.profile",
                rkey: "self",
                cid: "bafyreiaprofile",
                prettyJSON: #"{"displayName":"Alice Archive"}"#
            ),
            BackupRecordEntry(
                collection: "app.bsky.feed.post",
                rkey: "3kpost1",
                cid: "bafyreiapost1",
                prettyJSON: #"{"text":"Alpha offline note","tags":["atproto"]}"#
            ),
            BackupRecordEntry(
                collection: "app.bsky.graph.follow",
                rkey: "3kfollow1",
                cid: "bafyreimfollow1",
                prettyJSON: #"{"subject":"did:plc:bob"}"#
            ),
        ]

        // 1. Collection grouping and sorted counts
        let collections = LocalBackupBrowserView.buildCollectionEntries(from: records)
        #expect(collections == [
            LocalBackupBrowserView.CollectionEntry(nsid: "app.bsky.actor.profile", count: 1),
            LocalBackupBrowserView.CollectionEntry(nsid: "app.bsky.feed.post", count: 2),
            LocalBackupBrowserView.CollectionEntry(nsid: "app.bsky.graph.follow", count: 1),
        ])

        // 2. O(1) lookup dictionary resolves every record by id
        let byID = LocalBackupBrowserView.buildRecordsByID(from: records)
        #expect(byID.count == records.count)
        for record in records {
            #expect(byID[record.id] == record)
        }

        // 3. Exact parity between filterAndSortRecords and filterRecords + sorted(using:)
        let sortVariants: [[KeyPathComparator<BackupRecordEntry>]] = [
            [KeyPathComparator(\.collection, order: .forward), KeyPathComparator(\.rkey, order: .forward)],
            [KeyPathComparator(\.collection, order: .reverse), KeyPathComparator(\.rkey, order: .reverse)],
            [KeyPathComparator(\.rkey, order: .forward)],
            [KeyPathComparator(\.cid, order: .reverse)],
        ]
        let collectionFilters: [String?] = [nil, "app.bsky.feed.post", "app.bsky.actor.profile"]
        let queries = ["", "  ", "offline note", "bafyreimfollow1", "3kpost1", "ALICE ARCHIVE"]

        for comparators in sortVariants {
            let descriptors = LocalBackupBrowserView.sortDescriptors(from: comparators)
            for collection in collectionFilters {
                for query in queries {
                    let expected = LocalBackupBrowserView.filterRecords(
                        records,
                        collection: collection,
                        query: query
                    ).sorted(using: comparators)

                    let actual = LocalBackupBrowserView.filterAndSortRecords(
                        records,
                        collection: collection,
                        query: query,
                        sortDescriptors: descriptors
                    )
                    #expect(actual == expected)
                }
            }
        }
    }
}
