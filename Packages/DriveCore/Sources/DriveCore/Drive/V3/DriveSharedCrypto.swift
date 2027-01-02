import CryptoKit
import Foundation
import Petrel
import Security

// MARK: - Sharing Public Key (`blue.catbird.drive.sharingKey/self`)

/// Public half of a user's ATProtoDrive sharing identity published at
/// `blue.catbird.drive.sharingKey/self` in their public repository.
public struct DriveSharingPublicKey: Codable, Hashable, Sendable {
    public static let collection = "blue.catbird.drive.sharingKey"
    public static let recordKey = "self"
    public static let currentVersion = 1
    public static let suiteName = "labyrinth-x25519-mlkem768-ed25519-v1"

    public let version: Int
    public let suite: String
    /// 32-byte X25519 public key.
    public let x25519PublicKey: Data
    /// 1184-byte FIPS 203 ML-KEM-768 encapsulation key.
    public let mlkem768PublicKey: Data
    /// 32-byte Ed25519 verifying key.
    public let ed25519PublicKey: Data

    public init(
        version: Int = Self.currentVersion,
        suite: String = Self.suiteName,
        x25519PublicKey: Data,
        mlkem768PublicKey: Data,
        ed25519PublicKey: Data
    ) throws {
        guard version == Self.currentVersion,
              suite == Self.suiteName,
              x25519PublicKey.count == 32,
              mlkem768PublicKey.count == MLKEM768.encapsulationKeyBytes,
              ed25519PublicKey.count == 32 else {
            throw DriveError.invalidData
        }
        self.version = version
        self.suite = suite
        self.x25519PublicKey = x25519PublicKey
        self.mlkem768PublicKey = mlkem768PublicKey
        self.ed25519PublicKey = ed25519PublicKey
    }

    /// Canonical byte serialization used for safety numbers, pins, and signatures.
    public var canonicalBytes: Data {
        var data = Data("blue.catbird.drive.sharingKey.v1|".utf8)
        data.append(x25519PublicKey)
        data.append(mlkem768PublicKey)
        data.append(ed25519PublicKey)
        return data
    }

    public var fingerprint: String {
        DriveFormat.digest(canonicalBytes)
    }

    public func verify(_ payload: Data, signature: Data) -> Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: ed25519PublicKey) else {
            return false
        }
        return key.isValidSignature(signature, for: payload)
    }

    public func toRecord() -> ATProtocolUnknown {
        ATProtocolUnknown(data: .object([
            "$type": .string(Self.collection),
            "v": .integer(version),
            "suite": .string(suite),
            "x25519": .bytes(Bytes(data: x25519PublicKey)),
            "mlkem768": .bytes(Bytes(data: mlkem768PublicKey)),
            "ed25519": .bytes(Bytes(data: ed25519PublicKey)),
        ]))
    }

    public static func fromRecord(_ value: ATProtocolUnknown) throws -> Self {
        guard case .object(let fields) = try value.toData(),
              fields["$type"]?.stringValue == Self.collection,
              let version = fields["v"]?.intValue,
              let suite = fields["suite"]?.stringValue,
              case .bytes(let x25519) = fields["x25519"],
              case .bytes(let mlkem768) = fields["mlkem768"],
              case .bytes(let ed25519) = fields["ed25519"] else {
            throw DriveError.invalidData
        }
        return try Self(
            version: version,
            suite: suite,
            x25519PublicKey: x25519.data,
            mlkem768PublicKey: mlkem768.data,
            ed25519PublicKey: ed25519.data
        )
    }
}

// MARK: - Hybrid Wrapped Folder Key

/// A 32-byte folder key wrapped for one recipient using hybrid X25519 + ML-KEM-768
/// key encapsulation and Labyrinth v3 AEAD (AES-256-DNDK-GCM).
public struct DriveWrappedFolderKey: Codable, Hashable, Sendable {
    public let recipientDID: String
    /// 32-byte ephemeral X25519 public key.
    public let ephemeralX25519PublicKey: Data
    /// 1088-byte ML-KEM-768 ciphertext.
    public let mlkem768Ciphertext: Data
    /// Labyrinth v3 AEAD ciphertext wrapping the 32-byte folder key.
    public let sealedKey: Data

    public init(
        recipientDID: String,
        ephemeralX25519PublicKey: Data,
        mlkem768Ciphertext: Data,
        sealedKey: Data
    ) {
        self.recipientDID = recipientDID
        self.ephemeralX25519PublicKey = ephemeralX25519PublicKey
        self.mlkem768Ciphertext = mlkem768Ciphertext
        self.sealedKey = sealedKey
    }
}

// MARK: - Sharing Identity (Derived from Drive Key)

/// A user's deterministic sharing identity derived from their v3 personal drive key:
/// - X25519 + ML-KEM-768 hybrid encryption keypair
/// - Ed25519 signing keypair
/// All Macs unlocked with the same drive key derive the exact same sharing identity.
public struct DriveSharingIdentity: Sendable {
    public let publicKey: DriveSharingPublicKey
    private let x25519PrivateKey: Curve25519.KeyAgreement.PrivateKey
    private let mlkem768DecapsulationKey: Data
    private let ed25519PrivateKey: Curve25519.Signing.PrivateKey

    public static func derive(from keys: DriveV3Keys) throws -> Self {
        let signingSeed = keys.deriveSharingSeed("signing", byteCount: 32)
        let x25519Seed = keys.deriveSharingSeed("x25519", byteCount: 32)
        let mlkemSeed = keys.deriveSharingSeed("mlkem768", byteCount: 64)

        let ed25519Private = try Curve25519.Signing.PrivateKey(rawRepresentation: signingSeed)
        let x25519Private = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: x25519Seed)
        let (ek, dk) = try MLKEM768.keyGen(seed: mlkemSeed)

        let pub = try DriveSharingPublicKey(
            x25519PublicKey: x25519Private.publicKey.rawRepresentation,
            mlkem768PublicKey: ek,
            ed25519PublicKey: ed25519Private.publicKey.rawRepresentation
        )
        return Self(
            publicKey: pub,
            x25519PrivateKey: x25519Private,
            mlkem768DecapsulationKey: dk,
            ed25519PrivateKey: ed25519Private
        )
    }

    public func sign(_ payload: Data) throws -> Data {
        try ed25519PrivateKey.signature(for: payload)
    }

    /// Hybrid-wraps a 32-byte folder key for `recipient` using ephemeral X25519 + ML-KEM-768
    /// combined via HKDF-SHA256 into a Labyrinth v3 AEAD wrapping key.
    public static func wrapFolderKey(
        _ folderKey: Data,
        for recipientDID: String,
        recipientKey: DriveSharingPublicKey,
        spaceURI: String,
        keyVersion: Int
    ) throws -> DriveWrappedFolderKey {
        guard folderKey.count == 32, keyVersion >= 1 else { throw DriveError.invalidData }

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let recipientX25519 = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipientKey.x25519PublicKey)
        let x25519Secret = try ephemeral.sharedSecretFromKeyAgreement(with: recipientX25519)

        let (mlkemCiphertext, mlkemSecret) = try MLKEM768.encapsulate(encapsulationKey: recipientKey.mlkem768PublicKey)

        let wrappingKey = deriveHybridWrappingKey(
            x25519Secret: x25519Secret.withUnsafeBytes { Data($0) },
            mlkemSecret: mlkemSecret,
            ephemeralX25519PublicKey: ephemeral.publicKey.rawRepresentation,
            recipientX25519PublicKey: recipientKey.x25519PublicKey,
            mlkemCiphertext: mlkemCiphertext,
            spaceURI: spaceURI,
            keyVersion: keyVersion,
            recipientDID: recipientDID
        )

        let aad = wrapAAD(spaceURI: spaceURI, keyVersion: keyVersion, recipientDID: recipientDID)
        let sealedKey = try DriveV3AEAD.seal(folderKey, key: wrappingKey, aad: aad)

        return DriveWrappedFolderKey(
            recipientDID: recipientDID,
            ephemeralX25519PublicKey: ephemeral.publicKey.rawRepresentation,
            mlkem768Ciphertext: mlkemCiphertext,
            sealedKey: sealedKey
        )
    }

    /// Unwraps a hybrid-encrypted 32-byte folder key using this identity's X25519 + ML-KEM-768 private keys.
    public func unwrapFolderKey(
        _ wrapped: DriveWrappedFolderKey,
        spaceURI: String,
        keyVersion: Int
    ) throws -> Data {
        guard wrapped.ephemeralX25519PublicKey.count == 32,
              wrapped.mlkem768Ciphertext.count == MLKEM768.ciphertextBytes,
              keyVersion >= 1 else {
            throw DriveError.invalidData
        }

        let ephemeralPublic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: wrapped.ephemeralX25519PublicKey)
        let x25519Secret = try x25519PrivateKey.sharedSecretFromKeyAgreement(with: ephemeralPublic)
        let mlkemSecret = try MLKEM768.decapsulate(
            decapsulationKey: mlkem768DecapsulationKey,
            ciphertext: wrapped.mlkem768Ciphertext
        )

        let wrappingKey = Self.deriveHybridWrappingKey(
            x25519Secret: x25519Secret.withUnsafeBytes { Data($0) },
            mlkemSecret: mlkemSecret,
            ephemeralX25519PublicKey: wrapped.ephemeralX25519PublicKey,
            recipientX25519PublicKey: publicKey.x25519PublicKey,
            mlkemCiphertext: wrapped.mlkem768Ciphertext,
            spaceURI: spaceURI,
            keyVersion: keyVersion,
            recipientDID: wrapped.recipientDID
        )

        let aad = Self.wrapAAD(spaceURI: spaceURI, keyVersion: keyVersion, recipientDID: wrapped.recipientDID)
        let folderKey = try DriveV3AEAD.open(wrapped.sealedKey, key: wrappingKey, aad: aad)
        guard folderKey.count == 32 else { throw DriveError.invalidData }
        return folderKey
    }

    private static func deriveHybridWrappingKey(
        x25519Secret: Data,
        mlkemSecret: Data,
        ephemeralX25519PublicKey: Data,
        recipientX25519PublicKey: Data,
        mlkemCiphertext: Data,
        spaceURI: String,
        keyVersion: Int,
        recipientDID: String
    ) -> Data {
        var ikm = Data()
        ikm.append(x25519Secret)
        ikm.append(mlkemSecret)
        ikm.append(ephemeralX25519PublicKey)
        ikm.append(recipientX25519PublicKey)
        ikm.append(Data(SHA256.hash(data: mlkemCiphertext)))

        let info = Data("blue.catbird.drive.v3|folderKeyWrap|\(spaceURI)|\(keyVersion)|\(recipientDID)".utf8)
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            info: info,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    private static func wrapAAD(spaceURI: String, keyVersion: Int, recipientDID: String) -> Data {
        Data("blue.catbird.drive.v3|folderKeyWrap|\(spaceURI)|\(keyVersion)|\(recipientDID)".utf8)
    }
}

// MARK: - Safety Numbers

/// Symmetric 60-digit safety number (12 groups of 5 digits) for out-of-band comparison
/// between two accounts to defend against a host lying about a contact's first-seen key.
public struct DriveSafetyNumber: Equatable, Hashable, Sendable {
    public let digits: String
    public let groups: [String]

    public init(digits: String, groups: [String]) {
        self.digits = digits
        self.groups = groups
    }

    public var formatted: String { groups.joined(separator: " ") }

    /// Computes a symmetric safety number from both participants' DIDs and sharing public keys.
    /// Order-independent: `compute(A, B) == compute(B, A)`.
    public static func compute(
        localDID: String,
        localKey: DriveSharingPublicKey,
        remoteDID: String,
        remoteKey: DriveSharingPublicKey
    ) -> Self {
        let localPart = fingerprintPart(did: localDID, key: localKey)
        let remotePart = fingerprintPart(did: remoteDID, key: remoteKey)
        let ordered = [localPart, remotePart].sorted()
        let combined = ordered[0] + ordered[1]
        let groups = stride(from: 0, to: combined.count, by: 5).map { offset -> String in
            let start = combined.index(combined.startIndex, offsetBy: offset)
            let end = combined.index(start, offsetBy: min(5, combined.count - offset))
            return String(combined[start..<end])
        }
        return Self(digits: combined, groups: groups)
    }

    private static func fingerprintPart(did: String, key: DriveSharingPublicKey) -> String {
        var seed = Data("blue.catbird.drive.safetyNumber.v1|".utf8)
        seed.append(Data(did.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        seed.append(0)
        seed.append(key.canonicalBytes)

        var digest = Data(SHA256.hash(data: seed))
        // 30 digits = 6 groups of 5 digits from 30 bytes (6 chunks of 5 bytes modulo 100_000).
        var result = ""
        for chunkIndex in 0..<6 {
            let base = chunkIndex * 5
            var value: UInt64 = 0
            for i in 0..<5 {
                value = (value << 8) | UInt64(digest[base + i])
            }
            result += String(format: "%05llu", value % 100_000)
            if chunkIndex == 5 {
                digest = Data(SHA256.hash(data: digest))
            }
        }
        return result
    }
}

// MARK: - Contact Key Pinning (`blue.catbird.drive.pin`)

/// A contact's first-seen (or explicitly re-confirmed) sharing key stored in the owner's
/// encrypted drive as a `blue.catbird.drive.pin` record covered by the drive's state digest.
public struct DriveContactPin: Codable, Equatable, Hashable, Sendable {
    public let did: String
    public let publicKey: DriveSharingPublicKey
    public let firstSeenAt: Date
    public var verifiedAt: Date?

    public init(did: String, publicKey: DriveSharingPublicKey, firstSeenAt: Date, verifiedAt: Date? = nil) {
        self.did = did
        self.publicKey = publicKey
        self.firstSeenAt = firstSeenAt
        self.verifiedAt = verifiedAt
    }

    public func seal(with keys: DriveV3Keys) throws -> DriveV3Sealed {
        let rkey = try keys.pinRecordKey(for: did)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let plain = try encoder.encode(self)
        let sealed = try keys.seal(plain, .pin, key: rkey)
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(DriveV3Kind.pin.collection),
            "v": .integer(3),
            "key": .integer(1),
            "sealed": .bytes(Bytes(data: sealed)),
        ]))
        return DriveV3Sealed(key: rkey, record: record, hash: Data(SHA256.hash(data: sealed)))
    }

    public static func open(_ record: ATProtocolUnknown, key: String, with keys: DriveV3Keys) throws -> (pin: Self, hash: Data) {
        guard case .object(let fields) = try? record.toData(),
              fields["$type"]?.stringValue == DriveV3Kind.pin.collection,
              fields["v"]?.intValue == 3,
              fields["key"]?.intValue == 1,
              case .bytes(let sealed) = fields["sealed"] else {
            throw DriveError.invalidData
        }
        let plain = try keys.open(sealed.data, .pin, key: key)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let pin = try decoder.decode(Self.self, from: plain)
        guard try keys.pinRecordKey(for: pin.did) == key else { throw DriveError.invalidData }
        return (pin, Data(SHA256.hash(data: sealed.data)))
    }
}

/// Manages TOFU contact key pinning and contributes pin hashes to the state digest.
public struct DrivePinStore: Equatable, Sendable {
    public enum VerificationResult: Equatable, Sendable {
        case newlyPinned(DriveContactPin)
        case matched(DriveContactPin)
        case keyChanged(existing: DriveContactPin, observed: DriveSharingPublicKey)
    }

    public private(set) var pins: [String: DriveContactPin] = [:]
    public private(set) var sealedHashes: [String: Data] = [:]

    public init(pins: [String: DriveContactPin] = [:], sealedHashes: [String: Data] = [:]) {
        self.pins = pins
        self.sealedHashes = sealedHashes
    }

    /// Checks an observed public key against the pin store.
    /// - First sight: pins the key automatically.
    /// - Match: returns `.matched`.
    /// - Mismatch: returns `.keyChanged` so callers block sharing until confirmed.
    public mutating func evaluate(
        did: String,
        observedKey: DriveSharingPublicKey,
        keys: DriveV3Keys,
        now: Date = Date()
    ) throws -> (result: VerificationResult, sealedRecord: DriveV3Sealed?) {
        let normalized = did.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = pins[normalized] {
            if existing.publicKey == observedKey {
                return (.matched(existing), nil)
            }
            return (.keyChanged(existing: existing, observed: observedKey), nil)
        }
        let pin = DriveContactPin(did: normalized, publicKey: observedKey, firstSeenAt: now, verifiedAt: nil)
        let sealed = try pin.seal(with: keys)
        pins[normalized] = pin
        sealedHashes[Self.digestKey(for: sealed.key)] = sealed.hash
        return (.newlyPinned(pin), sealed)
    }

    /// Explicitly accepts a changed sharing key for `did` after user confirmation.
    public mutating func confirmChangedKey(
        for did: String,
        newKey: DriveSharingPublicKey,
        keys: DriveV3Keys,
        verified: Bool = false,
        now: Date = Date()
    ) throws -> DriveV3Sealed {
        let normalized = did.trimmingCharacters(in: .whitespacesAndNewlines)
        let pin = DriveContactPin(
            did: normalized,
            publicKey: newKey,
            firstSeenAt: now,
            verifiedAt: verified ? now : nil
        )
        let sealed = try pin.seal(with: keys)
        pins[normalized] = pin
        sealedHashes[Self.digestKey(for: sealed.key)] = sealed.hash
        return sealed
    }

    /// Marks an existing pinned key as safety-number verified.
    public mutating func markVerified(for did: String, keys: DriveV3Keys, now: Date = Date()) throws -> DriveV3Sealed {
        let normalized = did.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var existing = pins[normalized] else { throw DriveError.missing }
        existing.verifiedAt = now
        let sealed = try existing.seal(with: keys)
        pins[normalized] = existing
        sealedHashes[Self.digestKey(for: sealed.key)] = sealed.hash
        return sealed
    }

    /// Namespaced key used when folding pin hashes into `DriveV3Codec.stateDigest`.
    public static func digestKey(for rkey: String) -> String { "pin|\(rkey)" }
}

// MARK: - FIPS 203 ML-KEM-768 (Pure Swift, Zero External Dependencies)

/// Self-contained FIPS 203 ML-KEM-768 implementation (k = 3, n = 256, q = 3329, eta1 = 2, eta2 = 2, du = 10, dv = 4).
public enum MLKEM768 {
    public static let n = 256
    public static let k = 3
    public static let q = 3329
    public static let eta1 = 2
    public static let eta2 = 2
    public static let du = 10
    public static let dv = 4

    public static let encapsulationKeyBytes = 384 * k + 32 // 1184
    public static let decapsulationKeyBytes = 768 * k + 96 // 2400
    public static let ciphertextBytes = 32 * (du * k + dv) // 1088
    public static let sharedSecretBytes = 32

    private static let zetas: [Int] = (0..<128).map { modPow(17, bitRev7($0), q) }
    private static let gammas: [Int] = (0..<128).map { modPow(17, 2 * bitRev7($0) + 1, q) }
    private static let inv128 = 3303 // 128^(-1) mod 3329

    /// Deterministic ML-KEM-768 KeyGen from a 64-byte `(d || z)` seed (FIPS 203 Algorithm 16).
    public static func keyGen(seed: Data) throws -> (encapsulationKey: Data, decapsulationKey: Data) {
        guard seed.count == 64 else { throw DriveError.invalidData }
        let d = Data(seed.prefix(32))
        let z = Data(seed.suffix(32))

        // K-PKE.KeyGen(d)
        var dWithK = d
        dWithK.append(UInt8(k))
        let g = Keccak.sha3_512(dWithK)
        let rho = Data(g.prefix(32))
        let sigma = Data(g.suffix(32))

        var aHat = Array(repeating: Array(repeating: [Int](repeating: 0, count: n), count: k), count: k)
        for i in 0..<k {
            for j in 0..<k {
                aHat[i][j] = sampleNTT(rho: rho, j: UInt8(j), i: UInt8(i))
            }
        }

        var s = [[Int]]()
        var e = [[Int]]()
        var counter: UInt8 = 0
        for _ in 0..<k {
            s.append(samplePolyCBD(eta: eta1, bytes: prf(eta: eta1, seed: sigma, b: counter)))
            counter &+= 1
        }
        for _ in 0..<k {
            e.append(samplePolyCBD(eta: eta1, bytes: prf(eta: eta1, seed: sigma, b: counter)))
            counter &+= 1
        }

        let sHat = s.map(ntt)
        let eHat = e.map(ntt)

        var tHat = [[Int]]()
        for i in 0..<k {
            var acc = eHat[i]
            for j in 0..<k {
                acc = polyAdd(acc, multiplyNTTs(aHat[i][j], sHat[j]))
            }
            tHat.append(acc)
        }

        var ekPKE = Data()
        for i in 0..<k { ekPKE.append(byteEncode(tHat[i], d: 12)) }
        ekPKE.append(rho)

        var dkPKE = Data()
        for i in 0..<k { dkPKE.append(byteEncode(sHat[i], d: 12)) }

        var dk = Data()
        dk.append(dkPKE)
        dk.append(ekPKE)
        dk.append(Keccak.sha3_256(ekPKE))
        dk.append(z)

        return (ekPKE, dk)
    }

    /// ML-KEM-768 Encaps (FIPS 203 Algorithm 17).
    public static func encapsulate(encapsulationKey ek: Data, randomM: Data? = nil) throws -> (ciphertext: Data, sharedSecret: Data) {
        guard ek.count == encapsulationKeyBytes else { throw DriveError.invalidData }
        let m: Data
        if let randomM {
            guard randomM.count == 32 else { throw DriveError.invalidData }
            m = randomM
        } else {
            var buf = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, buf.count, &buf) == errSecSuccess else {
                throw DriveError.cannotWrite
            }
            m = Data(buf)
        }

        var mHashEk = m
        mHashEk.append(Keccak.sha3_256(ek))
        let kr = Keccak.sha3_512(mHashEk)
        let sharedSecret = Data(kr.prefix(32))
        let r = Data(kr.suffix(32))
        let ciphertext = try kpkeEncrypt(ek: ek, m: m, r: r)
        return (ciphertext, sharedSecret)
    }

    /// ML-KEM-768 Decaps with implicit rejection (FIPS 203 Algorithm 18).
    public static func decapsulate(decapsulationKey dk: Data, ciphertext c: Data) throws -> Data {
        guard dk.count == decapsulationKeyBytes, c.count == ciphertextBytes else {
            throw DriveError.invalidData
        }
        let dkPKE = Data(dk.prefix(384 * k))
        let ekPKE = Data(dk.dropFirst(384 * k).prefix(384 * k + 32))
        let h = Data(dk.dropFirst(768 * k + 32).prefix(32))
        let z = Data(dk.suffix(32))

        let mPrime = kpkeDecrypt(dkPKE: dkPKE, c: c)
        var mPrimeH = mPrime
        mPrimeH.append(h)
        let krPrime = Keccak.sha3_512(mPrimeH)
        let kPrime = Data(krPrime.prefix(32))
        let rPrime = Data(krPrime.suffix(32))

        var zC = z
        zC.append(c)
        let kBar = Keccak.shake256(zC, outputLength: 32)

        let cPrime = try kpkeEncrypt(ek: ekPKE, m: mPrime, r: rPrime)
        return constantTimeEqual(c, cPrime) ? kPrime : kBar
    }

    // MARK: K-PKE Primitives

    private static func kpkeEncrypt(ek: Data, m: Data, r: Data) throws -> Data {
        var tHat = [[Int]]()
        for i in 0..<k {
            let chunk = Data(ek.dropFirst(i * 384).prefix(384))
            let poly = byteDecode(chunk, d: 12)
            guard poly.allSatisfy({ $0 < q }) else { throw DriveError.invalidData }
            tHat.append(poly)
        }
        let rho = Data(ek.suffix(32))

        var aHatT = Array(repeating: Array(repeating: [Int](repeating: 0, count: n), count: k), count: k)
        for i in 0..<k {
            for j in 0..<k {
                // Transpose A: A^T[i][j] = A[j][i]
                aHatT[i][j] = sampleNTT(rho: rho, j: UInt8(i), i: UInt8(j))
            }
        }

        var y = [[Int]]()
        var e1 = [[Int]]()
        var counter: UInt8 = 0
        for _ in 0..<k {
            y.append(samplePolyCBD(eta: eta1, bytes: prf(eta: eta1, seed: r, b: counter)))
            counter &+= 1
        }
        for _ in 0..<k {
            e1.append(samplePolyCBD(eta: eta2, bytes: prf(eta: eta2, seed: r, b: counter)))
            counter &+= 1
        }
        let e2 = samplePolyCBD(eta: eta2, bytes: prf(eta: eta2, seed: r, b: counter))

        let yHat = y.map(ntt)

        var u = [[Int]]()
        for i in 0..<k {
            var acc = [Int](repeating: 0, count: n)
            for j in 0..<k {
                acc = polyAdd(acc, multiplyNTTs(aHatT[i][j], yHat[j]))
            }
            u.append(polyAdd(invNTT(acc), e1[i]))
        }

        let mu = byteDecode(m, d: 1).map { decompress($0, d: 1) }
        var vHat = [Int](repeating: 0, count: n)
        for i in 0..<k {
            vHat = polyAdd(vHat, multiplyNTTs(tHat[i], yHat[i]))
        }
        let v = polyAdd(polyAdd(invNTT(vHat), e2), mu)

        var c1 = Data()
        for i in 0..<k {
            c1.append(byteEncode(u[i].map { compress($0, d: du) }, d: du))
        }
        let c2 = byteEncode(v.map { compress($0, d: dv) }, d: dv)
        return c1 + c2
    }

    private static func kpkeDecrypt(dkPKE: Data, c: Data) -> Data {
        let c1Len = 32 * du * k
        let c1 = Data(c.prefix(c1Len))
        let c2 = Data(c.dropFirst(c1Len))

        var u = [[Int]]()
        for i in 0..<k {
            let chunk = Data(c1.dropFirst(i * 32 * du).prefix(32 * du))
            u.append(byteDecode(chunk, d: du).map { decompress($0, d: du) })
        }
        let v = byteDecode(c2, d: dv).map { decompress($0, d: dv) }

        var sHat = [[Int]]()
        for i in 0..<k {
            let chunk = Data(dkPKE.dropFirst(i * 384).prefix(384))
            sHat.append(byteDecode(chunk, d: 12))
        }

        var dotHat = [Int](repeating: 0, count: n)
        for i in 0..<k {
            dotHat = polyAdd(dotHat, multiplyNTTs(sHat[i], ntt(u[i])))
        }
        let w = polySub(v, invNTT(dotHat))
        return byteEncode(w.map { compress($0, d: 1) }, d: 1)
    }

    // MARK: Polynomial & NTT Arithmetic

    private static func modQ(_ x: Int) -> Int {
        let r = x % q
        return r < 0 ? r + q : r
    }

    private static func modPow(_ base: Int, _ exp: Int, _ mod: Int) -> Int {
        var result = 1, b = base % mod, e = exp
        while e > 0 {
            if e & 1 == 1 { result = (result * b) % mod }
            b = (b * b) % mod
            e >>= 1
        }
        return result
    }

    private static func bitRev7(_ x: Int) -> Int {
        var v = x, r = 0
        for _ in 0..<7 {
            r = (r << 1) | (v & 1)
            v >>= 1
        }
        return r
    }

    private static func polyAdd(_ a: [Int], _ b: [Int]) -> [Int] {
        (0..<n).map { modQ(a[$0] + b[$0]) }
    }

    private static func polySub(_ a: [Int], _ b: [Int]) -> [Int] {
        (0..<n).map { modQ(a[$0] - b[$0]) }
    }

    private static func ntt(_ f: [Int]) -> [Int] {
        var a = f
        var i = 1
        var len = 128
        while len >= 2 {
            var start = 0
            while start < n {
                let zeta = zetas[i]
                i += 1
                for j in start..<(start + len) {
                    let t = (zeta * a[j + len]) % q
                    a[j + len] = modQ(a[j] - t)
                    a[j] = modQ(a[j] + t)
                }
                start += 2 * len
            }
            len >>= 1
        }
        return a
    }

    private static func invNTT(_ f: [Int]) -> [Int] {
        var a = f
        var i = 127
        var len = 2
        while len <= 128 {
            var start = 0
            while start < n {
                let zeta = zetas[i]
                i -= 1
                for j in start..<(start + len) {
                    let t = a[j]
                    a[j] = modQ(t + a[j + len])
                    a[j + len] = (zeta * modQ(a[j + len] - t)) % q
                }
                start += 2 * len
            }
            len <<= 1
        }
        for j in 0..<n {
            a[j] = (a[j] * inv128) % q
        }
        return a
    }

    private static func multiplyNTTs(_ f: [Int], _ g: [Int]) -> [Int] {
        var h = [Int](repeating: 0, count: n)
        for i in 0..<128 {
            let a0 = f[2 * i], a1 = f[2 * i + 1]
            let b0 = g[2 * i], b1 = g[2 * i + 1]
            let gamma = gammas[i]
            h[2 * i] = modQ(a0 * b0 + ((a1 * b1) % q) * gamma)
            h[2 * i + 1] = modQ(a0 * b1 + a1 * b0)
        }
        return h
    }

    private static func compress(_ x: Int, d: Int) -> Int {
        let shift = 1 << d
        return (((x * shift) + (q / 2)) / q) & (shift - 1)
    }

    private static func decompress(_ y: Int, d: Int) -> Int {
        let shift = 1 << d
        return ((y * q) + (shift / 2)) >> d
    }

    private static func byteEncode(_ f: [Int], d: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: 32 * d)
        var bitPos = 0
        for coeff in f {
            var val = coeff
            for _ in 0..<d {
                if (val & 1) != 0 {
                    bytes[bitPos >> 3] |= UInt8(1 << (bitPos & 7))
                }
                val >>= 1
                bitPos += 1
            }
        }
        return Data(bytes)
    }

    private static func byteDecode(_ data: Data, d: Int) -> [Int] {
        let bytes = Array(data)
        var f = [Int](repeating: 0, count: n)
        var bitPos = 0
        let mod = d == 12 ? q : (1 << d)
        for i in 0..<n {
            var val = 0
            for b in 0..<d {
                let bit = Int((bytes[bitPos >> 3] >> (bitPos & 7)) & 1)
                val |= (bit << b)
                bitPos += 1
            }
            f[i] = val % mod
        }
        return f
    }

    private static func prf(eta: Int, seed: Data, b: UInt8) -> Data {
        var input = seed
        input.append(b)
        return Keccak.shake256(input, outputLength: 64 * eta)
    }

    private static func samplePolyCBD(eta: Int, bytes: Data) -> [Int] {
        let b = Array(bytes)
        var f = [Int](repeating: 0, count: n)
        for i in 0..<n {
            var x = 0, y = 0
            for j in 0..<eta {
                let xBit = 2 * i * eta + j
                let yBit = 2 * i * eta + eta + j
                x += Int((b[xBit >> 3] >> (xBit & 7)) & 1)
                y += Int((b[yBit >> 3] >> (yBit & 7)) & 1)
            }
            f[i] = modQ(x - y)
        }
        return f
    }

    private static func sampleNTT(rho: Data, j: UInt8, i: UInt8) -> [Int] {
        var seed = rho
        seed.append(j)
        seed.append(i)
        let stream = Array(Keccak.shake128(seed, outputLength: 840))
        var aHat = [Int](repeating: 0, count: n)
        var count = 0
        var offset = 0
        while count < n && offset + 2 < stream.count {
            let d1 = Int(stream[offset]) | ((Int(stream[offset + 1]) & 0x0F) << 8)
            let d2 = (Int(stream[offset + 1]) >> 4) | (Int(stream[offset + 2]) << 4)
            if d1 < q {
                aHat[count] = d1
                count += 1
            }
            if d2 < q && count < n {
                aHat[count] = d2
                count += 1
            }
            offset += 3
        }
        return aHat
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }
}

// MARK: - Keccak-f[1600] (SHA3-256, SHA3-512, SHAKE128, SHAKE256)

private enum Keccak {
    private static let roundConstants: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]

    private static let rotationOffsets: [Int] = [
        0, 1, 62, 28, 27, 36, 44, 6, 55, 20, 3, 10, 43,
        25, 39, 41, 45, 15, 21, 8, 18, 2, 61, 56, 14,
    ]

    static func sha3_256(_ data: Data) -> Data {
        sponge(data, rate: 136, domain: 0x06, outputLength: 32)
    }

    static func sha3_512(_ data: Data) -> Data {
        sponge(data, rate: 72, domain: 0x06, outputLength: 64)
    }

    static func shake128(_ data: Data, outputLength: Int) -> Data {
        sponge(data, rate: 168, domain: 0x1F, outputLength: outputLength)
    }

    static func shake256(_ data: Data, outputLength: Int) -> Data {
        sponge(data, rate: 136, domain: 0x1F, outputLength: outputLength)
    }

    private static func sponge(_ input: Data, rate: Int, domain: UInt8, outputLength: Int) -> Data {
        var state = [UInt64](repeating: 0, count: 25)
        var bytes = Array(input)
        bytes.append(domain)
        while bytes.count % rate != 0 { bytes.append(0) }
        bytes[bytes.count - 1] |= 0x80

        for blockStart in stride(from: 0, to: bytes.count, by: rate) {
            for lane in 0..<(rate / 8) {
                let offset = blockStart + lane * 8
                var word: UInt64 = 0
                for b in 0..<8 { word |= UInt64(bytes[offset + b]) << (8 * b) }
                state[lane] ^= word
            }
            permute(&state)
        }

        var output = [UInt8]()
        output.reserveCapacity(outputLength)
        while output.count < outputLength {
            for lane in 0..<(rate / 8) {
                var word = state[lane]
                for _ in 0..<8 {
                    if output.count == outputLength { break }
                    output.append(UInt8(word & 0xFF))
                    word >>= 8
                }
            }
            if output.count < outputLength { permute(&state) }
        }
        return Data(output)
    }

    private static func permute(_ state: inout [UInt64]) {
        var b = [UInt64](repeating: 0, count: 25)
        var c = [UInt64](repeating: 0, count: 5)
        var d = [UInt64](repeating: 0, count: 5)

        for rc in roundConstants {
            // Theta
            for x in 0..<5 {
                c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20]
            }
            for x in 0..<5 {
                d[x] = c[(x + 4) % 5] ^ rotl64(c[(x + 1) % 5], 1)
            }
            for i in 0..<25 { state[i] ^= d[i % 5] }

            // Rho and Pi
            for x in 0..<5 {
                for y in 0..<5 {
                    let idx = x + 5 * y
                    let newX = y
                    let newY = (2 * x + 3 * y) % 5
                    b[newX + 5 * newY] = rotl64(state[idx], rotationOffsets[idx])
                }
            }

            // Chi
            for y in 0..<5 {
                let row = 5 * y
                for x in 0..<5 {
                    state[row + x] = b[row + x] ^ (~b[row + ((x + 1) % 5)] & b[row + ((x + 2) % 5)])
                }
            }

            // Iota
            state[0] ^= rc
        }
    }

    private static func rotl64(_ x: UInt64, _ n: Int) -> UInt64 {
        n == 0 ? x : (x << n) | (x >> (64 - n))
    }
}
