//
//  RepoVerifier.swift
//  ATProtoDrive
//

import CryptoKit
import Foundation
import Petrel
import PetrelCrypto
import SwanCore
import SwanSpaces

public struct VerificationReport: Sendable, Equatable, CustomStringConvertible {
    public enum Outcome: Sendable, Equatable, CustomStringConvertible {
        case verified(recordCount: Int)
        case signatureInvalid
        case hashMismatch(expected: String, computed: String)
        case malformedArchive(String)

        public var description: String {
            switch self {
            case .verified(let count):
                return "verified(recordCount: \(count))"
            case .signatureInvalid:
                return "signatureInvalid"
            case .hashMismatch(let expected, let computed):
                return "hashMismatch(expected: \(expected), computed: \(computed))"
            case .malformedArchive(let msg):
                return "malformedArchive(\(msg))"
            }
        }
    }

    public let outcome: Outcome
    public let rev: String

    public init(outcome: Outcome, rev: String) {
        self.outcome = outcome
        self.rev = rev
    }

    public var description: String {
        "VerificationReport(outcome: \(outcome), rev: \"\(rev)\")"
    }
}

public enum RepoVerifierError: LocalizedError, Equatable, Sendable {
    case invalidAuthorSigningKey
    case invalidSpaceRef
    case missingVerificationMethod(String)
    case missingAtprotoVerificationMethod(String)
    case didDocumentMismatch(expected: String, actual: String)
    case invalidMultikey(String)
    case invalidCommit(String)
    case invalidCommitSignature

    public var errorDescription: String? {
        switch self {
        case .invalidAuthorSigningKey:
            return "Author signing key could not be parsed as a valid P-256 or secp256k1 public key."
        case .invalidSpaceRef:
            return "Invalid space reference."
        case .missingVerificationMethod(let did):
            return "No suitable #atproto_space or #atproto verification method found in DID document for \(did)."
        case .missingAtprotoVerificationMethod(let did):
            return "No #atproto verification method found in DID document for \(did)."
        case .didDocumentMismatch(let expected, let actual):
            return "DID document id '\(actual)' does not match expected DID '\(expected)'."
        case .invalidMultikey(let key):
            return "Invalid multikey format: \(key)"
        case .invalidCommit(let reason):
            return "Invalid ATProto v3 commit: \(reason)"
        case .invalidCommitSignature:
            return "ATProto v3 commit signature verification failed."
        }
    }
}

public enum AuthorSigningKey: Sendable, Equatable {
    case p256(P256.Signing.PublicKey)
    case secp256k1PublicKey(Data)

    public static func == (lhs: AuthorSigningKey, rhs: AuthorSigningKey) -> Bool {
        switch (lhs, rhs) {
        case let (.p256(l), .p256(r)):
            return l.rawRepresentation == r.rawRepresentation
        case let (.secp256k1PublicKey(l), .secp256k1PublicKey(r)):
            return l == r
        default:
            return false
        }
    }

    public func verify(signature: Data, for signingInput: Data) -> Bool {
        switch self {
        case .p256(let publicKey):
            guard let canonicalSignature = try? P256WireSignature.decodeCanonical(signature) else {
                return false
            }
            return publicKey.isValidSignature(canonicalSignature, for: signingInput)
        case .secp256k1PublicKey(let keyBytes):
            guard Self.isCanonicalLowSSecp256k1Signature(signature) else {
                return false
            }
            guard let key = try? ATProtoPublicKey(curve: .k256, sec1Representation: keyBytes) else {
                return false
            }
            return key.isValidSignature(signature, for: signingInput)
        }
    }

    public func verify(signature: Data, context: SpaceCommitContext) -> Bool {
        guard let signingInput = try? SpaceCommitCodec.contextSigningBytes(context) else {
            return false
        }
        return verify(signature: signature, for: signingInput)
    }

    /// Validates that a 64-byte compact secp256k1 (r || s) signature has canonical low-S:
    /// `0 < r < n` and `0 < s <= floor(n / 2)`.
    static func isCanonicalLowSSecp256k1Signature(_ signature: Data) -> Bool {
        guard signature.count == 64 else { return false }
        let r = Array(signature.prefix(32))
        let s = Array(signature.suffix(32))

        // secp256k1 curve order n
        let orderN: [UInt8] = [
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe,
            0xba, 0xae, 0xdc, 0xe6, 0xaf, 0x48, 0xa0, 0x3b,
            0xbf, 0xd2, 0x5e, 0x8c, 0xd0, 0x36, 0x41, 0x41,
        ]
        // floor(n / 2)
        let halfOrderN: [UInt8] = [
            0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0x5d, 0x57, 0x6e, 0x73, 0x57, 0xa4, 0x50, 0x1d,
            0xdf, 0xe9, 0x2f, 0x46, 0x68, 0x1b, 0x20, 0xa0,
        ]

        guard r.contains(where: { $0 != 0 }), s.contains(where: { $0 != 0 }) else {
            return false
        }
        guard compareBigEndian(r, orderN) < 0 else {
            return false
        }
        return compareBigEndian(s, halfOrderN) <= 0
    }

    private static func compareBigEndian(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
        for index in 0 ..< min(lhs.count, rhs.count) {
            if lhs[index] < rhs[index] { return -1 }
            if lhs[index] > rhs[index] { return 1 }
        }
        return 0
    }
}

public enum RepoVerifier {
    /// Called only after owner OAuth or credential-response MAC authentication.
    public static func verifySTAR(archive: Data, authorDID: String, space: SpaceRef) throws -> VerificationReport {
        let verified = try SpaceSTAR.verify(archive: archive, space: space, repo: authorDID)
        return VerificationReport(outcome: .verified(recordCount: verified.records.count), rev: verified.revision)
    }

    /// Parses public key data in standard P-256 (ES256) or secp256k1 (ES256K) multicodec formats:
    /// - P-256: multicodec prefix `0x80 0x24` (35 bytes), compressed (33 bytes), uncompressed (65 bytes), raw (64 bytes), or DER
    /// - secp256k1: multicodec prefix `0xe7 0x01` (35 bytes), compressed (33 bytes), uncompressed (65 bytes)
    public static func parseSigningKey(from data: Data) throws -> AuthorSigningKey {
        // Multicodec P-256: prefix [0x80, 0x24] + 33 bytes
        if data.count == 35 && data.prefix(2) == Data([0x80, 0x24]) {
            if let key = try? P256.Signing.PublicKey(compressedRepresentation: data.dropFirst(2)) {
                return .p256(key)
            }
        }
        // Multicodec secp256k1: prefix [0xe7, 0x01] + 33 bytes
        if data.count == 35 && data.prefix(2) == Data([0xe7, 0x01]) {
            let point = Data(data.dropFirst(2))
            if (try? ATProtoPublicKey(curve: .k256, sec1Representation: point)) != nil {
                return .secp256k1PublicKey(point)
            }
        }
        // 33-byte compressed key
        if data.count == 33 {
            if let key = try? P256.Signing.PublicKey(compressedRepresentation: data) {
                return .p256(key)
            }
            if (try? ATProtoPublicKey(curve: .k256, sec1Representation: data)) != nil {
                return .secp256k1PublicKey(data)
            }
        }
        // 65-byte uncompressed key (0x04 prefix)
        if data.count == 65 {
            if let key = try? P256.Signing.PublicKey(x963Representation: data) {
                return .p256(key)
            }
            if (try? ATProtoPublicKey(curve: .k256, sec1Representation: data)) != nil {
                return .secp256k1PublicKey(data)
            }
        }
        // 64-byte raw P-256 key
        if data.count == 64, let key = try? P256.Signing.PublicKey(rawRepresentation: data) {
            return .p256(key)
        }
        // DER representation P-256
        if let key = try? P256.Signing.PublicKey(derRepresentation: data) {
            return .p256(key)
        }

        throw RepoVerifierError.invalidAuthorSigningKey
    }

    /// Verifies a historical permissioned CAR archive. Live Spaces responses use verifySTAR.
    ///
    /// Delegates strictly to `SpaceCARCodec.verifyStreamingRecovery`:
    /// 1. Bounded memory recovery streaming via `SpaceCARRecoveryByteSource`.
    /// 2. Bounded in-memory index staging via `SpaceCARRecoveryIndex` (O(1) lookups).
    /// 3. Validates commit context signature with ES256 (P-256) or ES256K (secp256k1).
    /// 4. Validates DPoP/IKM content binding, DRISL canonical index ordering, and record DAG-CBOR CIDs.
    /// 5. Validates LtHash homomorphic set commitment match.
    public static func verify(
        carData: Data,
        authorDID: String,
        space: SpaceRef,
        authorSigningKey: Data
    ) async throws -> VerificationReport {
        let signingKey = try parseSigningKey(from: authorSigningKey)
        let spaceURI: SpaceURI
        do {
            spaceURI = try SpaceURI(authority: space.spaceDID, spaceType: space.spaceType, skey: space.skey)
        } catch {
            throw RepoVerifierError.invalidSpaceRef
        }

        let byteSource = MemoryCARByteSource(data: carData)
        let recoveryIndex = InMemorySpaceRecoveryIndex()
        let sink = MemoryRecordSink()

        do {
            let result = try await SpaceCARCodec.verifyStreamingRecovery(
                from: byteSource,
                space: spaceURI,
                author: authorDID,
                contextSignatureVerifier: { envelope in
                    signingKey.verify(signature: envelope.contextSignature, context: envelope.context)
                },
                index: recoveryIndex,
                recordSink: sink
            )
            return VerificationReport(
                outcome: .verified(recordCount: result.recordCount),
                rev: result.wireRevision.toString()
            )
        } catch let streamingError as SpaceCARStreamingError {
            let commitBody = await sink.commitBody
            let envelope = commitBody.flatMap { try? SpaceCARCodec.structurallyValidateRecoveryCommit($0, space: spaceURI, author: authorDID) }
            let rev = envelope?.context.rev ?? (extractRevision(from: carData, space: spaceURI, author: authorDID) ?? "")

            switch streamingError {
            case .commitDidNotVerify:
                return VerificationReport(outcome: .signatureInvalid, rev: rev)
            case .commitmentMismatch:
                let expectedCommitment = envelope.map { Hex.encode($0.commitment) }
                    ?? (extractCommitInfo(from: carData, space: spaceURI, author: authorDID).commitment ?? "expected")
                let computedCommitment = await Hex.encode(recoveryIndex.ltHash.commitment)
                return VerificationReport(
                    outcome: .hashMismatch(
                        expected: expectedCommitment,
                        computed: computedCommitment
                    ),
                    rev: rev
                )
            default:
                return VerificationReport(
                    outcome: .malformedArchive(String(describing: streamingError)),
                    rev: rev
                )
            }
        } catch let swanError as SwanError {
            let rev = extractRevision(from: carData, space: spaceURI, author: authorDID) ?? ""
            switch swanError {
            case .unauthorized:
                return VerificationReport(outcome: .signatureInvalid, rev: rev)
            case .malformed(let reason):
                return VerificationReport(outcome: .malformedArchive(reason), rev: rev)
            default:
                return VerificationReport(outcome: .malformedArchive(swanError.localizedDescription), rev: rev)
            }
        } catch {
            let rev = extractRevision(from: carData, space: spaceURI, author: authorDID) ?? ""
            return VerificationReport(outcome: .malformedArchive(error.localizedDescription), rev: rev)
        }
    }

    /// Helper to extract commit revision and commitment from the first CAR frame for reporting on early stream failures.
    private static func extractCommitInfo(from carData: Data, space: SpaceURI, author: String) -> (rev: String?, commitment: String?) {
        guard let reader = try? CARReader(data: carData), reader.roots.count >= 1 else {
            return (nil, nil)
        }
        guard let commitBlock = try? reader.rawBlockData(for: CARReader.cidHex(from: reader.roots[0])) else {
            return (nil, nil)
        }
        guard let envelope = try? SpaceCARCodec.structurallyValidateRecoveryCommit(commitBlock, space: space, author: author) else {
            return (nil, nil)
        }
        return (envelope.context.rev, Hex.encode(envelope.commitment))
    }

    private static func extractRevision(from carData: Data, space: SpaceURI, author: String) -> String? {
        extractCommitInfo(from: carData, space: space, author: author).rev
    }
}

// MARK: - Strict DID Document Key Extraction & ATProto v3 Commit Verification

extension RepoVerifier {
    public struct ResolvedAtprotoSigningKey: Sendable, Equatable {
        public let signingKey: AuthorSigningKey
        public let publicKeyMultibase: String
        public let rawMulticodecBytes: Data

        public init(
            signingKey: AuthorSigningKey,
            publicKeyMultibase: String,
            rawMulticodecBytes: Data
        ) {
            self.signingKey = signingKey
            self.publicKeyMultibase = publicKeyMultibase
            self.rawMulticodecBytes = rawMulticodecBytes
        }
    }

    /// Extracts the public signing key bytes from a DIDDocument.
    /// Requires an exact `#atproto_space` or `#atproto` method belonging to `doc.id`; no other fallback.
    public static func extractSigningKey(from doc: DIDDocument) throws -> Data {
        let method = doc.verificationMethod.first {
            $0.id == "#atproto_space" || $0.id == "\(doc.id)#atproto_space"
        } ?? doc.verificationMethod.first {
            $0.id == "#atproto" || $0.id == "\(doc.id)#atproto"
        }

        guard let method = method else {
            throw RepoVerifierError.missingVerificationMethod(doc.id)
        }

        return try decodePublicKeyMultibase(method.publicKeyMultibase)
    }

    /// Strictly extracts the `#atproto` signing key for public ATProto repository commits.
    /// Requires `doc.id == expectedDID` and matches ONLY `#atproto` or `<expectedDID>#atproto`
    /// (never `#atproto_space` or arbitrary verification methods).
    public static func extractAtprotoSigningKey(
        from doc: DIDDocument,
        expectedDID: String
    ) throws -> ResolvedAtprotoSigningKey {
        guard doc.id == expectedDID else {
            throw RepoVerifierError.didDocumentMismatch(expected: expectedDID, actual: doc.id)
        }

        guard let method = doc.verificationMethod.first(where: {
            $0.id == "#atproto" || $0.id == "\(expectedDID)#atproto"
        }) else {
            throw RepoVerifierError.missingAtprotoVerificationMethod(expectedDID)
        }

        let decoded = try decodePublicKeyMultibase(method.publicKeyMultibase)
        let signingKey = try parseSigningKey(from: decoded)
        let normalizedMultibase = method.publicKeyMultibase.hasPrefix("did:key:")
            ? String(method.publicKeyMultibase.dropFirst("did:key:".count))
            : method.publicKeyMultibase
        return ResolvedAtprotoSigningKey(
            signingKey: signingKey,
            publicKeyMultibase: normalizedMultibase,
            rawMulticodecBytes: decoded
        )
    }

    /// Deterministically DAG-CBOR-encodes an ATProto v3 unsigned commit object
    /// (`did`, `version == 3`, `data`, `rev`, optional `prev`, omitting `sig`).
    public static func encodeUnsignedV3Commit(
        did: String,
        data: CID,
        rev: String,
        prev: CID?,
        includeNullPrev: Bool
    ) -> Data {
        var pairs: [(String, Data)] = [
            ("did", CanonicalCommitCBOR.text(did)),
            ("version", CanonicalCommitCBOR.uint(3)),
            ("data", CanonicalCommitCBOR.link(data)),
            ("rev", CanonicalCommitCBOR.text(rev)),
        ]
        if let prev {
            pairs.append(("prev", CanonicalCommitCBOR.link(prev)))
        } else if includeNullPrev {
            pairs.append(("prev", CanonicalCommitCBOR.null()))
        }
        return CanonicalCommitCBOR.map(pairs)
    }

    /// Validates an ATProto v3 root commit map (`did`, `version == 3`, `data`, `rev`, optional `prev`, `sig`)
    /// and verifies its cryptographic signature against `signingKey`.
    public static func verifyPublicV3Commit(
        _ commitBlock: [String: Any],
        expectedDID: String,
        signingKey: AuthorSigningKey
    ) throws -> (did: String, rev: String, dataCID: CID) {
        guard let commitDID = commitBlock["did"] as? String else {
            throw RepoVerifierError.invalidCommit("Root commit block is missing its 'did' field.")
        }
        guard commitDID == expectedDID else {
            throw RepoVerifierError.invalidCommit(
                "Commit DID '\(commitDID)' does not match expected DID '\(expectedDID)'."
            )
        }

        guard let version = extractExactInteger(commitBlock["version"]), version == 3 else {
            throw RepoVerifierError.invalidCommit("Root commit block must have integer version == 3.")
        }

        guard let dataCID = commitBlock["data"] as? CID else {
            throw RepoVerifierError.invalidCommit("Root commit block is missing its 'data' MST root CID.")
        }

        guard let rev = commitBlock["rev"] as? String, !rev.isEmpty else {
            throw RepoVerifierError.invalidCommit("Root commit block is missing its 'rev' field.")
        }

        let prevCID: CID?
        let includeNullPrev: Bool
        if let rawPrev = commitBlock["prev"] {
            if rawPrev is NSNull {
                prevCID = nil
                includeNullPrev = true
            } else if let cid = rawPrev as? CID {
                prevCID = cid
                includeNullPrev = false
            } else {
                throw RepoVerifierError.invalidCommit("Root commit block has an invalid 'prev' field.")
            }
        } else {
            prevCID = nil
            includeNullPrev = false
        }

        guard let signature = commitBlock["sig"] as? Data, !signature.isEmpty else {
            throw RepoVerifierError.invalidCommit("Root commit block is missing its 'sig' cryptographic signature.")
        }

        let unsignedBytes = encodeUnsignedV3Commit(
            did: commitDID,
            data: dataCID,
            rev: rev,
            prev: prevCID,
            includeNullPrev: includeNullPrev
        )

        guard signingKey.verify(signature: signature, for: unsignedBytes) else {
            throw RepoVerifierError.invalidCommitSignature
        }

        return (did: commitDID, rev: rev, dataCID: dataCID)
    }

    /// Extracts an exact integer from a decoded DAG-CBOR value without accidentally bridging `Bool`.
    static func extractExactInteger(_ value: Any?) -> Int64? {
        guard let value else { return nil }
        if value is Bool { return nil }
        switch value {
        case let int as Int:
            return Int64(int)
        case let int64 as Int64:
            return int64
        case let uint64 as UInt64:
            return uint64 <= UInt64(Int64.max) ? Int64(uint64) : nil
        case let uint as UInt:
            return uint <= UInt(Int64.max) ? Int64(uint) : nil
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            let int64Val = number.int64Value
            if number.doubleValue == Double(int64Val) {
                return int64Val
            }
            return nil
        default:
            return nil
        }
    }

    /// Decodes a multibase public key string (e.g. `did:key:z...` or `z...`).
    public static func decodePublicKeyMultibase(_ multibase: String) throws -> Data {
        let clean = multibase.hasPrefix("did:key:") ? String(multibase.dropFirst("did:key:".count)) : multibase
        guard clean.hasPrefix("z") else {
            throw RepoVerifierError.invalidMultikey(multibase)
        }
        let encoded = String(clean.dropFirst())
        let decoded = try Base58BTC.decode(encoded)
        guard Base58BTC.encode(decoded) == encoded else {
            throw RepoVerifierError.invalidMultikey(multibase)
        }
        return decoded
    }
}

private enum CanonicalCommitCBOR {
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

    static func null() -> Data {
        Data([0xf6])
    }

    static func link(_ cid: CID) -> Data {
        header(major: 6, argument: 42) + bytes(Data([0x00]) + cid.bytes)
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
        return sorted.reduce(header(major: 5, argument: UInt64(sorted.count))) {
            $0 + text($1.0) + $1.1
        }
    }
}

// MARK: - Streaming Recovery Byte Source, Sink & Keyed Index

/// Bounded in-memory pull source conforming to SwanSpaces' `SpaceCARRecoveryByteSource`.
actor MemoryCARByteSource: SpaceCARRecoveryByteSource {
    private let data: Data
    private var offset: Int = 0

    init(data: Data) {
        self.data = data
    }

    func read(maximumBytes: Int) async throws -> Data? {
        guard offset < data.count else { return nil }
        let count = min(maximumBytes, data.count - offset)
        let chunk = data.subdata(in: offset ..< (offset + count))
        offset += count
        return chunk
    }
}

/// Sink to capture commit block from stream for error classification.
actor MemoryRecordSink: SpaceCARRecoveryRecordSink {
    var commitCID: CID?
    var commitBody: Data?

    func receiveRoots(commit: CID, index: CID) async throws {}

    func receiveCommit(cid: CID, body: Data) async throws {
        self.commitCID = cid
        self.commitBody = body
    }

    func beginRecord(cid: CID, byteCount: Int) async throws {}
    func appendRecordChunk(cid: CID, chunkIndex: Int, bytes: Data) async throws {}
    func completeRecord(cid: CID, byteCount: Int, chunkCount: Int) async throws {}
}

/// Linear-time in-memory DRISL index conforming to SwanSpaces' `SpaceCARRecoveryIndex`.
///
/// Uses O(1) keyed lookups for insertions and consumed-CID checks, plus a forward cursor
/// over a lazily sorted path list to ensure high performance even for 100,000+ records.
actor InMemorySpaceRecoveryIndex: SpaceCARRecoveryIndex {
    private var seenPaths = Set<String>()
    private var entriesByPath: [String: SpaceCARRecoveryIndexEntry] = [:]
    private var consumedPaths = Set<String>()
    private var consumedCIDs = Set<CID>()
    private var sortedPaths: [String]? = nil
    private var cursor: Int = 0
    private(set) var ltHash = LtHash()

    func insert(_ entry: SpaceCARRecoveryIndexEntry) throws {
        guard seenPaths.insert(entry.path).inserted else {
            throw SpaceCARStreamingError.duplicateIndexEntry
        }
        entriesByPath[entry.path] = entry
        ltHash.add(element: "\(entry.path)/\(entry.cid.string)")
        sortedPaths = nil
    }

    func nextUnconsumedCanonicalEntry() -> SpaceCARRecoveryIndexEntry? {
        if sortedPaths == nil {
            sortedPaths = entriesByPath.keys.sorted(by: SpaceCARCodec.canonicalRecordPathPrecedes)
            cursor = 0
        }
        guard let sorted = sortedPaths else { return nil }
        while cursor < sorted.count {
            let path = sorted[cursor]
            if !consumedPaths.contains(path) {
                return entriesByPath[path]
            }
            cursor += 1
        }
        return nil
    }

    func hasConsumedCID(_ cid: CID) -> Bool {
        consumedCIDs.contains(cid)
    }

    func consumeEntry(_ entry: SpaceCARRecoveryIndexEntry) throws {
        guard nextUnconsumedCanonicalEntry() == entry,
              consumedPaths.insert(entry.path).inserted
        else {
            throw SpaceCARStreamingError.invalidRecordOrder
        }
        consumedCIDs.insert(entry.cid)
        cursor += 1
    }
}

// MARK: - Base58BTC Implementation

private enum Base58BTC {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz".utf8)
    private static let lookup: [UInt8: Int] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, $0.offset) })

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

    static func decode(_ value: String) throws -> Data {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 256 else {
            throw RepoVerifierError.invalidMultikey(value)
        }
        var output = [UInt8](repeating: 0, count: bytes.count * 733 / 1_000 + 1)
        var outputLength = 1
        for byte in bytes {
            guard let digit = lookup[byte] else {
                throw RepoVerifierError.invalidMultikey(value)
            }
            var carry = digit
            for index in 0 ..< outputLength {
                carry += Int(output[index]) * 58
                output[index] = UInt8(carry & 0xff)
                carry >>= 8
            }
            while carry > 0 {
                output[outputLength] = UInt8(carry & 0xff)
                outputLength += 1
                carry >>= 8
            }
        }
        let leadingZeros = bytes.prefix { $0 == alphabet[0] }.count
        return Data(repeating: 0, count: leadingZeros) + Data(output[..<outputLength].reversed())
    }
}
