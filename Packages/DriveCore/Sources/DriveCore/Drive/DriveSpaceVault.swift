import Darwin
import CDriveLabyrinth
import Foundation
import Petrel
import Security

/// Mutable UTF-8 secret byte buffer that explicitly zeroes its backing storage via
/// `atd_labyrinth_clear` upon `clear()` or `deinit`. Uses a reader-writer lock so
/// concurrent block encrypt/decrypt operations never serialize on a single mutex.
public final class ZeroizableSecretBuffer: @unchecked Sendable {
    public typealias Clearer = @Sendable (UnsafeMutablePointer<UInt8>?, Int) -> Void

    private let rwlock: UnsafeMutablePointer<pthread_rwlock_t>
    private var bytes: [UInt8]
    private var cleared = false
    private let clearer: Clearer

    public static func defaultClear(_ ptr: UnsafeMutablePointer<UInt8>?, _ count: Int) {
        atd_labyrinth_clear(ptr, count)
    }

    public init(
        _ bytes: [UInt8],
        clearer: @escaping Clearer = { ptr, count in
            ZeroizableSecretBuffer.defaultClear(ptr, count)
        }
    ) {
        self.rwlock = .allocate(capacity: 1)
        self.rwlock.initialize(to: pthread_rwlock_t())
        pthread_rwlock_init(self.rwlock, nil)
        self.bytes = bytes
        self.clearer = clearer
    }

    public convenience init(
        normalizing recoveryCode: String,
        clearer: @escaping Clearer = { ptr, count in
            ZeroizableSecretBuffer.defaultClear(ptr, count)
        }
    ) {
        self.init(Array(DriveSpaceCipher.normalizeCode(recoveryCode).utf8), clearer: clearer)
    }

    deinit {
        clear()
        pthread_rwlock_destroy(rwlock)
        rwlock.deinitialize(count: 1)
        rwlock.deallocate()
    }

    public var isCleared: Bool {
        pthread_rwlock_rdlock(rwlock)
        defer { pthread_rwlock_unlock(rwlock) }
        return cleared
    }

    public var byteCount: Int {
        pthread_rwlock_rdlock(rwlock)
        defer { pthread_rwlock_unlock(rwlock) }
        return cleared ? 0 : bytes.count
    }

    /// Exposes the underlying backing storage so unit tests can verify in-place zeroization.
    public var rawBytesForTesting: [UInt8] {
        pthread_rwlock_rdlock(rwlock)
        defer { pthread_rwlock_unlock(rwlock) }
        return bytes
    }

    public func withBytes<T>(_ body: (UnsafeBufferPointer<UInt8>) throws -> T) throws -> T {
        pthread_rwlock_rdlock(rwlock)
        defer { pthread_rwlock_unlock(rwlock) }
        guard !cleared, !bytes.isEmpty else {
            throw DriveError.vaultLocked
        }
        return try bytes.withUnsafeBufferPointer { buffer in
            try body(buffer)
        }
    }

    public func clear() {
        pthread_rwlock_wrlock(rwlock)
        defer { pthread_rwlock_unlock(rwlock) }
        guard !cleared else { return }
        cleared = true
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytes.withUnsafeMutableBufferPointer { buffer in
            clearer(buffer.baseAddress, count)
        }
    }
}

/// Metadata stored at `blue.catbird.drive.vault/self` inside an end-to-end encrypted Space.
/// Contains only a random 16-byte salt and a Labyrinth DNDK-GCM verifier ciphertext.
public struct DriveSpaceVaultDescriptor: Equatable, Sendable {
    public static let collection = "blue.catbird.drive.vault"
    public static let recordKey = "self"
    public static let formatVersion = 2
    public static let suiteName = "labyrinth-dndk-gcm-v1"

    public let salt: Data
    public let verifier: Data

    public var saltHex: String {
        salt.map { String(format: "%02x", $0) }.joined()
    }

    public init(salt: Data, verifier: Data) throws {
        guard salt.count == DriveSpaceCipher.saltLength, verifier.count > DriveSpaceCipher.overhead else {
            throw DriveError.invalidData
        }
        self.salt = salt
        self.verifier = verifier
    }

    public func toRecord() -> ATProtocolUnknown {
        ATProtocolUnknown(data: .object([
            "$type": .string(Self.collection),
            "format": .integer(Self.formatVersion),
            "suite": .string(Self.suiteName),
            "salt": .bytes(Bytes(data: salt)),
            "verifier": .bytes(Bytes(data: verifier)),
        ]))
    }

    public static func fromRecord(_ value: ATProtocolUnknown) throws -> Self {
        guard case .object(let fields) = try value.toData(),
              fields["$type"]?.stringValue == collection,
              fields["format"]?.intValue == formatVersion,
              fields["suite"]?.stringValue == suiteName,
              case .bytes(let saltBytes) = fields["salt"],
              case .bytes(let verifierBytes) = fields["verifier"]
        else { throw DriveError.invalidData }
        return try Self(salt: saltBytes.data, verifier: verifierBytes.data)
    }
}

/// Transparent Labyrinth v1.1 (AES-256-DNDK-GCM + HKDF-SHA256 + HMAC-SHA256 record keys)
/// wrapper for live encrypted AT Protocol Spaces.
public enum DriveSpaceCipher {
    public static let saltLength = 16
    public static let overhead = 73
    public static let maximumPayload = 1 << 20
    public static let verifierPrefix = "ATD-VAULT-V2|"

    public static func normalizeCode(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func generateRecoveryCode() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 49)
        defer { bytes.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        guard atd_labyrinth_generate(&bytes, 49) == 49,
              let code = String(bytes: bytes, encoding: .utf8) else { throw DriveError.invalidCode }
        return code
    }

    public static func generateSalt() throws -> Data {
        var salt = [UInt8](repeating: 0, count: saltLength)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
            throw DriveError.cannotWrite
        }
        return Data(salt)
    }

    public static func vaultAAD(spaceURI: String, saltHex: String) -> Data {
        Data("blue.catbird.drive.space.v2|vault|\(spaceURI)|\(saltHex)".utf8)
    }

    public static func blockAAD(spaceURI: String, saltHex: String, remoteKey: String) -> Data {
        Data("blue.catbird.drive.space.v2|block|\(spaceURI)|\(saltHex)|\(remoteKey)".utf8)
    }

    public static func indexAAD(spaceURI: String, saltHex: String, revision: Int, chunkIndex: Int, remoteKey: String) -> Data {
        Data("blue.catbird.drive.space.v2|index|\(spaceURI)|\(saltHex)|\(revision)|\(chunkIndex)|\(remoteKey)".utf8)
    }

    /// Session-scoped live Space keys derived once from a recovery code, salt, and Space URI.
    /// Zeroizes and frees the underlying Rust key material synchronously on `clear()` or `deinit`.
    /// Uses a reader-writer lock so concurrent block encrypt/decrypt operations never serialize
    /// on a single mutex while `clear()` safely waits for in-flight FFI calls before freeing.
    public final class Session: @unchecked Sendable {
        private let rwlock: UnsafeMutablePointer<pthread_rwlock_t>
        private var raw: OpaquePointer?
        public let descriptor: DriveSpaceVaultDescriptor
        public let spaceURI: String
        private let saltHex: String

        public convenience init(recoveryCode: String, descriptor: DriveSpaceVaultDescriptor, spaceURI: String) throws {
            let secret = ZeroizableSecretBuffer(normalizing: recoveryCode)
            defer { secret.clear() }
            try self.init(recoveryCode: secret, descriptor: descriptor, spaceURI: spaceURI)
        }

        public init(recoveryCode: ZeroizableSecretBuffer, descriptor: DriveSpaceVaultDescriptor, spaceURI: String) throws {
            guard descriptor.salt.count == DriveSpaceCipher.saltLength,
                  (1...1024).contains(spaceURI.utf8.count)
            else { throw DriveError.invalidCode }

            let uriBytes = Array(spaceURI.utf8)
            let pointer: OpaquePointer? = try recoveryCode.withBytes { secretBytes in
                guard (1...256).contains(secretBytes.count) else {
                    throw DriveError.invalidCode
                }
                return descriptor.salt.withUnsafeBytes { saltPtr in
                    atd_labyrinth_space_session_new(
                        secretBytes.baseAddress, secretBytes.count,
                        saltPtr.bindMemory(to: UInt8.self).baseAddress, saltPtr.count,
                        uriBytes, uriBytes.count
                    )
                }
            }
            guard let pointer else { throw DriveError.invalidCode }
            self.rwlock = .allocate(capacity: 1)
            self.rwlock.initialize(to: pthread_rwlock_t())
            pthread_rwlock_init(self.rwlock, nil)
            self.raw = pointer
            self.descriptor = descriptor
            self.spaceURI = spaceURI
            self.saltHex = descriptor.saltHex
        }

        deinit {
            clear()
            pthread_rwlock_destroy(rwlock)
            rwlock.deinitialize(count: 1)
            rwlock.deallocate()
        }

        public var isCleared: Bool {
            pthread_rwlock_rdlock(rwlock)
            defer { pthread_rwlock_unlock(rwlock) }
            return raw == nil
        }

        public func clear() {
            pthread_rwlock_wrlock(rwlock)
            defer { pthread_rwlock_unlock(rwlock) }
            guard let pointer = raw else { return }
            raw = nil
            atd_labyrinth_space_session_free(pointer)
        }

        public func verify() throws {
            let expected = Data((DriveSpaceCipher.verifierPrefix + spaceURI).utf8)
            let aad = DriveSpaceCipher.vaultAAD(spaceURI: spaceURI, saltHex: saltHex)
            let plain = try aead(open: true, aad: aad, input: descriptor.verifier)
            guard plain == expected else { throw DriveError.invalidCode }
        }

        public func remoteBlockKey(plainDigest: String) throws -> String {
            guard DriveFormat.isDigest(plainDigest) else { throw DriveError.invalidBlock }
            return try deriveRKey(label: Data("block|\(plainDigest)".utf8))
        }

        public func remoteIndexKey(revision: Int, chunkIndex: Int, plainChunkDigest: String) throws -> String {
            guard DriveFormat.isDigest(plainChunkDigest) else { throw DriveError.invalidData }
            return try deriveRKey(label: Data("index|\(revision)|\(chunkIndex)|\(plainChunkDigest)".utf8))
        }

        public func sealBlock(_ plain: Data, remoteKey: String) throws -> Data {
            try aead(
                open: false,
                aad: DriveSpaceCipher.blockAAD(spaceURI: spaceURI, saltHex: saltHex, remoteKey: remoteKey),
                input: plain
            )
        }

        public func openBlock(_ sealed: Data, remoteKey: String) throws -> Data {
            try aead(
                open: true,
                aad: DriveSpaceCipher.blockAAD(spaceURI: spaceURI, saltHex: saltHex, remoteKey: remoteKey),
                input: sealed
            )
        }

        public func sealIndexChunk(_ plain: Data, revision: Int, chunkIndex: Int, remoteKey: String) throws -> Data {
            try aead(
                open: false,
                aad: DriveSpaceCipher.indexAAD(
                    spaceURI: spaceURI, saltHex: saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey
                ),
                input: plain
            )
        }

        public func openIndexChunk(_ sealed: Data, revision: Int, chunkIndex: Int, remoteKey: String) throws -> Data {
            try aead(
                open: true,
                aad: DriveSpaceCipher.indexAAD(
                    spaceURI: spaceURI, saltHex: saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey
                ),
                input: sealed
            )
        }

        private func deriveRKey(label: Data) throws -> String {
            guard (1...1024).contains(label.count) else { throw DriveError.invalidCode }
            pthread_rwlock_rdlock(rwlock)
            defer { pthread_rwlock_unlock(rwlock) }
            guard let raw else { throw DriveError.vaultLocked }
            var out = [UInt8](repeating: 0, count: 64)
            let written = label.withUnsafeBytes { labelPtr in
                atd_labyrinth_space_session_rkey(
                    raw,
                    labelPtr.bindMemory(to: UInt8.self).baseAddress, labelPtr.count,
                    &out, out.count
                )
            }
            guard written == 64,
                  let key = String(bytes: out, encoding: .utf8) else { throw DriveError.invalidCode }
            return key
        }

        private func aead(open: Bool, aad: Data, input: Data) throws -> Data {
            let expected = input.count + (open ? -DriveSpaceCipher.overhead : DriveSpaceCipher.overhead)
            guard (1...2048).contains(aad.count),
                  expected > 0,
                  expected <= DriveSpaceCipher.maximumPayload + DriveSpaceCipher.overhead
            else { throw open ? DriveError.invalidCode : DriveError.invalidData }

            pthread_rwlock_rdlock(rwlock)
            defer { pthread_rwlock_unlock(rwlock) }
            guard let raw else { throw DriveError.vaultLocked }

            var output = Data(count: expected)
            let written = output.withUnsafeMutableBytes { outPtr in
                aad.withUnsafeBytes { aadPtr in
                    input.withUnsafeBytes { inPtr in
                        atd_labyrinth_space_session_aead(
                            raw,
                            open,
                            aadPtr.bindMemory(to: UInt8.self).baseAddress, aadPtr.count,
                            inPtr.bindMemory(to: UInt8.self).baseAddress, inPtr.count,
                            outPtr.bindMemory(to: UInt8.self).baseAddress, outPtr.count
                        )
                    }
                }
            }
            guard written == expected else { throw DriveError.invalidCode }
            return output
        }
    }

    public static func makeDescriptor(spaceURI: String, recoveryCode: String) throws -> DriveSpaceVaultDescriptor {
        let normalized = normalizeCode(recoveryCode)
        let salt = try generateSalt()
        let saltHex = salt.map { String(format: "%02x", $0) }.joined()
        let plain = Data((verifierPrefix + spaceURI).utf8)
        let aad = vaultAAD(spaceURI: spaceURI, saltHex: saltHex)
        let verifier = try aead(open: false, recoveryCode: normalized, salt: salt, spaceURI: spaceURI, aad: aad, input: plain)
        return try DriveSpaceVaultDescriptor(salt: salt, verifier: verifier)
    }

    public static func verify(descriptor: DriveSpaceVaultDescriptor, spaceURI: String, recoveryCode: String) throws {
        let normalized = normalizeCode(recoveryCode)
        let expected = Data((verifierPrefix + spaceURI).utf8)
        let aad = vaultAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex)
        let plain = try aead(
            open: true,
            recoveryCode: normalized,
            salt: descriptor.salt,
            spaceURI: spaceURI,
            aad: aad,
            input: descriptor.verifier
        )
        guard plain == expected else { throw DriveError.invalidCode }
    }

    public static func verify(
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws {
        let expected = Data((verifierPrefix + spaceURI).utf8)
        let aad = vaultAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex)
        let plain = try recoveryCode.withBytes { secret in
            try aead(
                open: true,
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                aad: aad,
                input: descriptor.verifier
            )
        }
        guard plain == expected else { throw DriveError.invalidCode }
    }

    public static func remoteBlockKey(
        plainDigest: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> String {
        guard DriveFormat.isDigest(plainDigest) else { throw DriveError.invalidBlock }
        return try deriveRKey(
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            label: Data("block|\(plainDigest)".utf8)
        )
    }

    public static func remoteBlockKey(
        plainDigest: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> String {
        guard DriveFormat.isDigest(plainDigest) else { throw DriveError.invalidBlock }
        return try recoveryCode.withBytes { secret in
            try deriveRKey(
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                label: Data("block|\(plainDigest)".utf8)
            )
        }
    }

    public static func remoteIndexKey(
        revision: Int,
        chunkIndex: Int,
        plainChunkDigest: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> String {
        guard DriveFormat.isDigest(plainChunkDigest) else { throw DriveError.invalidData }
        return try deriveRKey(
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            label: Data("index|\(revision)|\(chunkIndex)|\(plainChunkDigest)".utf8)
        )
    }

    public static func remoteIndexKey(
        revision: Int,
        chunkIndex: Int,
        plainChunkDigest: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> String {
        guard DriveFormat.isDigest(plainChunkDigest) else { throw DriveError.invalidData }
        return try recoveryCode.withBytes { secret in
            try deriveRKey(
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                label: Data("index|\(revision)|\(chunkIndex)|\(plainChunkDigest)".utf8)
            )
        }
    }

    public static func sealBlock(
        _ plain: Data,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> Data {
        try aead(
            open: false,
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            aad: blockAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, remoteKey: remoteKey),
            input: plain
        )
    }

    public static func sealBlock(
        _ plain: Data,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> Data {
        try recoveryCode.withBytes { secret in
            try aead(
                open: false,
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                aad: blockAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, remoteKey: remoteKey),
                input: plain
            )
        }
    }

    public static func openBlock(
        _ sealed: Data,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> Data {
        try aead(
            open: true,
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            aad: blockAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, remoteKey: remoteKey),
            input: sealed
        )
    }

    public static func openBlock(
        _ sealed: Data,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> Data {
        try recoveryCode.withBytes { secret in
            try aead(
                open: true,
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                aad: blockAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, remoteKey: remoteKey),
                input: sealed
            )
        }
    }

    public static func sealIndexChunk(
        _ plain: Data,
        revision: Int,
        chunkIndex: Int,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> Data {
        try aead(
            open: false,
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            aad: indexAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey),
            input: plain
        )
    }

    public static func sealIndexChunk(
        _ plain: Data,
        revision: Int,
        chunkIndex: Int,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> Data {
        try recoveryCode.withBytes { secret in
            try aead(
                open: false,
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                aad: indexAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey),
                input: plain
            )
        }
    }

    public static func openIndexChunk(
        _ sealed: Data,
        revision: Int,
        chunkIndex: Int,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: String
    ) throws -> Data {
        try aead(
            open: true,
            recoveryCode: normalizeCode(recoveryCode),
            salt: descriptor.salt,
            spaceURI: spaceURI,
            aad: indexAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey),
            input: sealed
        )
    }

    public static func openIndexChunk(
        _ sealed: Data,
        revision: Int,
        chunkIndex: Int,
        remoteKey: String,
        descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        recoveryCode: ZeroizableSecretBuffer
    ) throws -> Data {
        try recoveryCode.withBytes { secret in
            try aead(
                open: true,
                secretBytes: secret,
                salt: descriptor.salt,
                spaceURI: spaceURI,
                aad: indexAAD(spaceURI: spaceURI, saltHex: descriptor.saltHex, revision: revision, chunkIndex: chunkIndex, remoteKey: remoteKey),
                input: sealed
            )
        }
    }

    private static func deriveRKey(recoveryCode: String, salt: Data, spaceURI: String, label: Data) throws -> String {
        var secret = Array(recoveryCode.utf8)
        defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        return try secret.withUnsafeBufferPointer { secretPtr in
            try deriveRKey(secretBytes: secretPtr, salt: salt, spaceURI: spaceURI, label: label)
        }
    }

    private static func deriveRKey(
        secretBytes: UnsafeBufferPointer<UInt8>,
        salt: Data,
        spaceURI: String,
        label: Data
    ) throws -> String {
        guard (1...256).contains(secretBytes.count),
              salt.count == saltLength,
              (1...1024).contains(spaceURI.utf8.count),
              (1...1024).contains(label.count)
        else { throw DriveError.invalidCode }

        var out = [UInt8](repeating: 0, count: 64)
        let uriBytes = Array(spaceURI.utf8)
        let written = salt.withUnsafeBytes { saltPtr in
            label.withUnsafeBytes { labelPtr in
                atd_labyrinth_space_rkey(
                    secretBytes.baseAddress, secretBytes.count,
                    saltPtr.bindMemory(to: UInt8.self).baseAddress, saltPtr.count,
                    uriBytes, uriBytes.count,
                    labelPtr.bindMemory(to: UInt8.self).baseAddress, labelPtr.count,
                    &out, out.count
                )
            }
        }
        guard written == 64,
              let key = String(bytes: out, encoding: .utf8) else { throw DriveError.invalidCode }
        return key
    }

    private static func aead(
        open: Bool,
        recoveryCode: String,
        salt: Data,
        spaceURI: String,
        aad: Data,
        input: Data
    ) throws -> Data {
        var secret = Array(recoveryCode.utf8)
        defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        return try secret.withUnsafeBufferPointer { secretPtr in
            try aead(open: open, secretBytes: secretPtr, salt: salt, spaceURI: spaceURI, aad: aad, input: input)
        }
    }

    private static func aead(
        open: Bool,
        secretBytes: UnsafeBufferPointer<UInt8>,
        salt: Data,
        spaceURI: String,
        aad: Data,
        input: Data
    ) throws -> Data {
        let expected = input.count + (open ? -overhead : overhead)
        guard (1...256).contains(secretBytes.count) else { throw DriveError.invalidCode }
        guard salt.count == saltLength,
              (1...1024).contains(spaceURI.utf8.count),
              (1...2048).contains(aad.count),
              expected > 0,
              expected <= maximumPayload + overhead
        else { throw open ? DriveError.invalidCode : DriveError.invalidData }

        let uriBytes = Array(spaceURI.utf8)
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { outPtr in
            salt.withUnsafeBytes { saltPtr in
                aad.withUnsafeBytes { aadPtr in
                    input.withUnsafeBytes { inPtr in
                        atd_labyrinth_space_aead(
                            open,
                            secretBytes.baseAddress, secretBytes.count,
                            saltPtr.bindMemory(to: UInt8.self).baseAddress, saltPtr.count,
                            uriBytes, uriBytes.count,
                            aadPtr.bindMemory(to: UInt8.self).baseAddress, aadPtr.count,
                            inPtr.bindMemory(to: UInt8.self).baseAddress, inPtr.count,
                            outPtr.bindMemory(to: UInt8.self).baseAddress, outPtr.count
                        )
                    }
                }
            }
        }
        guard written == expected else { throw DriveError.invalidCode }
        return output
    }
}

/// Persists Labyrinth recovery codes keyed by Space URI so the main app, File Provider
/// extension, and background sync agent share unlock state safely.
/// What this Mac already knows about a Space, independent of what its host reports.
/// It holds no secret and outlives the recovery code, so locking a drive or removing
/// the account cannot make a hidden `vault/self` look like an unencrypted Space.
public enum DriveVaultState: String, Sendable {
    /// `vault/self` may be stored, but the first encrypted revision is unconfirmed.
    case upgrading
    /// A recovery key rotation is in progress; both old and new codes stay staged until `revision + 1` commits.
    case rotating
    case encrypted
}

/// Crash-safe Keychain staging payload persisted during format 2 recovery key rotation.
/// Keeps the previous descriptor (so an interrupted rotation can still decrypt the
/// pre-rotation head after `vault/self` has been updated) alongside the new descriptor
/// and new recovery code until `revision + 1` commits.
public struct DriveVaultRotationStage: Codable, Equatable, Sendable {
    public let previousSalt: Data
    public let previousVerifier: Data
    public let newRecoveryCode: String
    public let newSalt: Data
    public let newVerifier: Data
    public let sourceRevision: Int

    public init(
        previousSalt: Data,
        previousVerifier: Data,
        newRecoveryCode: String,
        newSalt: Data,
        newVerifier: Data,
        sourceRevision: Int
    ) {
        self.previousSalt = previousSalt
        self.previousVerifier = previousVerifier
        self.newRecoveryCode = newRecoveryCode
        self.newSalt = newSalt
        self.newVerifier = newVerifier
        self.sourceRevision = sourceRevision
    }

    public var previousDescriptor: DriveSpaceVaultDescriptor? {
        try? DriveSpaceVaultDescriptor(salt: previousSalt, verifier: previousVerifier)
    }

    public var newDescriptor: DriveSpaceVaultDescriptor? {
        try? DriveSpaceVaultDescriptor(salt: newSalt, verifier: newVerifier)
    }
}

public enum DriveKeychainError: LocalizedError, Equatable, Sendable {
    case locked(OSStatus)
    case authenticationFailed(OSStatus)
    case entitlementMissing(OSStatus)
    case invalidPayload
    case unexpectedStatus(OSStatus)

    public static func from(status: OSStatus) -> Self {
        switch status {
        case errSecInteractionNotAllowed:
            return .locked(status)
        case errSecAuthFailed, errSecUserCanceled:
            return .authenticationFailed(status)
        case errSecMissingEntitlement:
            return .entitlementMissing(status)
        default:
            return .unexpectedStatus(status)
        }
    }

    public var status: OSStatus? {
        switch self {
        case .locked(let code), .authenticationFailed(let code), .entitlementMissing(let code), .unexpectedStatus(let code):
            return code
        case .invalidPayload:
            return nil
        }
    }

    public var errorDescription: String? {
        switch self {
        case .locked:
            return "Keychain is locked. Unlock your Mac’s Keychain and try again."
        case .authenticationFailed:
            return "Keychain authentication failed. Allow access to the ATProtoDrive Keychain item and try again."
        case .entitlementMissing:
            return "Keychain access group entitlement is unavailable for this build. Check app signing and try again."
        case .invalidPayload:
            return "The stored Keychain item could not be decoded."
        case .unexpectedStatus(let status):
            return "Keychain access failed (OSStatus \(status))."
        }
    }
}

public protocol DriveKeychainBackend: Sendable {
    func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?)
    func add(_ attributes: [String: Any]) -> OSStatus
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

public struct SystemDriveKeychainBackend: DriveKeychainBackend {
    public init() {}
    public func copyMatching(_ query: [String: Any]) -> (OSStatus, Any?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    public func add(_ attributes: [String: Any]) -> OSStatus {
        SecItemAdd(attributes as CFDictionary, nil)
    }

    public func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    public func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

public protocol DriveVaultKeyStore: Sendable {
    /// Throws when the answer is unknown. Callers must not read that as "unencrypted".
    func vaultState(for spaceURI: String) throws -> DriveVaultState?
    func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws
    /// Returns `nil` only when no recovery code is stored. Throws on Keychain access or decoding errors.
    func recoveryCode(for spaceURI: String) throws -> String?
    func setRecoveryCode(_ code: String, for spaceURI: String) throws
    func removeRecoveryCode(for spaceURI: String) throws
    /// Removes all stored recovery codes (`vault.v2`) while preserving non-secret vault state and anti-rollback marks.
    func removeAllRecoveryCodes() throws
    /// Reads an in-progress rotation stage if one was persisted before a crash or interruption.
    func rotationStage(for spaceURI: String) throws -> DriveVaultRotationStage?
    /// Stages or clears a rotation payload in Keychain.
    func setRotationStage(_ stage: DriveVaultRotationStage?, for spaceURI: String) throws
}

extension DriveVaultKeyStore {
    public func rotationStage(for spaceURI: String) throws -> DriveVaultRotationStage? { nil }
    public func setRotationStage(_ stage: DriveVaultRotationStage?, for spaceURI: String) throws {}

    /// Fail-closed check before reading any local plaintext cache or replica.
    /// Throws `DriveError.vaultLocked` when this Mac knows the Space is encrypted
    /// (or upgrading/rotating) and has no recovery code in Keychain, or propagates
    /// `DriveKeychainError` when Keychain state or recovery code cannot be read.
    public func requireNotLocked(for spaceURI: String) throws {
        guard !spaceURI.isEmpty else { return }
        let state = try vaultState(for: spaceURI)
        if state == .encrypted || state == .upgrading || state == .rotating {
            guard try recoveryCode(for: spaceURI) != nil else {
                throw DriveError.vaultLocked
            }
        }
    }
}

public struct KeychainDriveVaultKeyStore: DriveVaultKeyStore {
    public static let service = "blue.catbird.atprotodrive.vault.v2"
    public static let stateService = "blue.catbird.atprotodrive.vault-state.v2"
    public static let rotationService = "blue.catbird.atprotodrive.vault-rotation.v2"
    private static let maximumLegacyBulkDeleteIterations = 10_000

    public let accessGroup: String?
    private let backend: any DriveKeychainBackend

    public init(
        accessGroup: String? = DriveSharedContainer.keychainAccessGroup,
        backend: any DriveKeychainBackend = SystemDriveKeychainBackend()
    ) {
        self.accessGroup = accessGroup
        self.backend = backend
    }

    private func baseQuery(
        for spaceURI: String?,
        service: String = Self.service,
        dataProtection: Bool = true
    ) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let spaceURI {
            query[kSecAttrAccount as String] = spaceURI
        }
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        #if os(macOS)
        // Always say which Keychain. Without this key macOS searches both, so deleting a legacy copy
        // would also delete the Data Protection item that was just saved.
        query[kSecUseDataProtectionKeychain as String] = dataProtection
        #endif
        return query
    }

    public func recoveryCode(for spaceURI: String) throws -> String? {
        guard let data = try data(for: spaceURI, service: Self.service) else { return nil }
        guard let raw = String(data: data, encoding: .utf8) else {
            throw DriveKeychainError.invalidPayload
        }
        let code = DriveSpaceCipher.normalizeCode(raw)
        guard !code.isEmpty else {
            throw DriveKeychainError.invalidPayload
        }
        return code
    }

    public func setRecoveryCode(_ code: String, for spaceURI: String) throws {
        let normalized = DriveSpaceCipher.normalizeCode(code)
        guard !normalized.isEmpty else { throw DriveError.invalidCode }
        try save(Data(normalized.utf8), query: baseQuery(for: spaceURI, dataProtection: true))
        #if os(macOS)
        try? deleteSingle(baseQuery(for: spaceURI, service: Self.service, dataProtection: false))
        #endif
        // A code that was not kept would only be missed at the next launch.
        guard try recoveryCode(for: spaceURI) == normalized else {
            throw DriveKeychainError.unexpectedStatus(errSecItemNotFound)
        }
    }

    public func removeRecoveryCode(for spaceURI: String) throws {
        var firstError: Error?
        do {
            try deleteFromBothStores(spaceURI: spaceURI, service: Self.service)
        } catch {
            firstError = error
        }
        do {
            try deleteFromBothStores(spaceURI: spaceURI, service: Self.rotationService)
        } catch {
            if firstError == nil { firstError = error }
        }
        if let firstError { throw firstError }
    }

    public func removeAllRecoveryCodes() throws {
        var firstError: Error?
        do {
            try deleteAllFromBothStores(service: Self.service)
        } catch {
            firstError = error
        }
        do {
            try deleteAllFromBothStores(service: Self.rotationService)
        } catch {
            if firstError == nil { firstError = error }
        }
        if let firstError { throw firstError }
    }

    public func rotationStage(for spaceURI: String) throws -> DriveVaultRotationStage? {
        guard let data = try data(for: spaceURI, service: Self.rotationService) else { return nil }
        do {
            return try JSONDecoder().decode(DriveVaultRotationStage.self, from: data)
        } catch {
            throw DriveKeychainError.invalidPayload
        }
    }

    public func setRotationStage(_ stage: DriveVaultRotationStage?, for spaceURI: String) throws {
        let encoded = try stage.map { try JSONEncoder().encode($0) }
        try setData(encoded, for: spaceURI, service: Self.rotationService)
    }

    public func vaultState(for spaceURI: String) throws -> DriveVaultState? {
        guard let data = try data(for: spaceURI, service: Self.stateService) else { return nil }
        guard let raw = String(data: data, encoding: .utf8),
              let state = DriveVaultState(rawValue: raw) else {
            throw DriveKeychainError.invalidPayload
        }
        return state
    }

    public func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws {
        try setData(state.map { Data($0.rawValue.utf8) }, for: spaceURI, service: Self.stateService)
    }

    /// Nil only when nothing is stored in either Data Protection or legacy Keychain. Any other failure throws.
    /// Lazily promotes legacy Keychain items to the Data Protection Keychain using write-before-delete.
    public func data(for spaceURI: String, service: String) throws -> Data? {
        var dpQuery = baseQuery(for: spaceURI, service: service, dataProtection: true)
        dpQuery[kSecReturnData as String] = true
        dpQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        let (dpStatus, dpResult) = backend.copyMatching(dpQuery)
        if dpStatus == errSecSuccess {
            guard let data = dpResult as? Data else { throw DriveKeychainError.invalidPayload }
            return data
        }
        if dpStatus != errSecItemNotFound {
            throw DriveKeychainError.from(status: dpStatus)
        }

        #if os(macOS)
        // Fallback to legacy file-based Keychain only when absent from Data Protection Keychain.
        var legacyQuery = baseQuery(for: spaceURI, service: service, dataProtection: false)
        legacyQuery[kSecReturnData as String] = true
        legacyQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        let (legacyStatus, legacyResult) = backend.copyMatching(legacyQuery)
        if legacyStatus == errSecItemNotFound { return nil }
        guard legacyStatus == errSecSuccess else {
            throw DriveKeychainError.from(status: legacyStatus)
        }
        guard let data = legacyResult as? Data else {
            throw DriveKeychainError.invalidPayload
        }

        // Write-before-delete promotion: preserve the legacy item if writing to Data Protection fails.
        try save(data, query: baseQuery(for: spaceURI, service: service, dataProtection: true))
        try? deleteSingle(baseQuery(for: spaceURI, service: service, dataProtection: false))
        return data
        #else
        return nil
        #endif
    }

    public func setData(_ data: Data?, for spaceURI: String, service: String) throws {
        guard let data else {
            try deleteFromBothStores(spaceURI: spaceURI, service: service)
            return
        }
        try save(data, query: baseQuery(for: spaceURI, service: service, dataProtection: true))
        #if os(macOS)
        try? deleteSingle(baseQuery(for: spaceURI, service: service, dataProtection: false))
        #endif
    }

    private static var accessibility: CFString {
        #if os(iOS)
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #else
        kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
    }

    /// Update in place so a failed write cannot destroy the only stored copy.
    private func save(_ data: Data, query: [String: Any]) throws {
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.accessibility,
        ]
        var status = backend.update(query, attributes: values)
        if status == errSecItemNotFound {
            status = backend.add(query.merging(values) { $1 })
        }
        guard status == errSecSuccess else { throw DriveKeychainError.from(status: status) }
    }

    private func deleteFromBothStores(spaceURI: String, service: String) throws {
        var firstError: Error?
        do {
            try deleteSingle(baseQuery(for: spaceURI, service: service, dataProtection: true))
        } catch {
            firstError = error
        }
        #if os(macOS)
        do {
            try deleteSingle(baseQuery(for: spaceURI, service: service, dataProtection: false))
        } catch {
            if firstError == nil { firstError = error }
        }
        #endif
        if let firstError { throw firstError }
    }

    private func deleteAllFromBothStores(service: String) throws {
        var firstError: Error?
        do {
            try deleteSingle(baseQuery(for: nil, service: service, dataProtection: true))
        } catch {
            firstError = error
        }
        #if os(macOS)
        do {
            let legacyQuery = baseQuery(for: nil, service: service, dataProtection: false)
            // Legacy file-based macOS Keychain deletes one matching item per SecItemDelete call.
            for _ in 0..<Self.maximumLegacyBulkDeleteIterations {
                let status = backend.delete(legacyQuery)
                if status == errSecItemNotFound { break }
                guard status == errSecSuccess else {
                    throw DriveKeychainError.from(status: status)
                }
            }
        } catch {
            if firstError == nil { firstError = error }
        }
        #endif
        if let firstError { throw firstError }
    }

    private func deleteSingle(_ query: [String: Any]) throws {
        let status = backend.delete(query)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DriveKeychainError.from(status: status)
        }
    }
}

public final class InMemoryDriveVaultKeyStore: DriveVaultKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var states: [String: DriveVaultState] = [:]
    private var rotationStages: [String: DriveVaultRotationStage] = [:]
    private var recoveryCodeError: Error?

    public init() {}

    public func setRecoveryCodeErrorForTesting(_ error: Error?) {
        lock.withLock { recoveryCodeError = error }
    }

    public func vaultState(for spaceURI: String) throws -> DriveVaultState? {
        lock.withLock { states[spaceURI] }
    }

    public func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws {
        lock.withLock { states[spaceURI] = state }
    }

    public func recoveryCode(for spaceURI: String) throws -> String? {
        try lock.withLock {
            if let recoveryCodeError { throw recoveryCodeError }
            return storage[spaceURI]
        }
    }

    public func setRecoveryCode(_ code: String, for spaceURI: String) throws {
        let normalized = DriveSpaceCipher.normalizeCode(code)
        guard !normalized.isEmpty else { throw DriveError.invalidCode }
        lock.withLock {
            storage[spaceURI] = normalized
        }
    }

    public func removeRecoveryCode(for spaceURI: String) throws {
        lock.withLock {
            storage.removeValue(forKey: spaceURI)
            rotationStages.removeValue(forKey: spaceURI)
        }
    }

    public func removeAllRecoveryCodes() throws {
        lock.withLock {
            storage.removeAll()
            rotationStages.removeAll()
        }
    }

    public func rotationStage(for spaceURI: String) throws -> DriveVaultRotationStage? {
        lock.withLock { rotationStages[spaceURI] }
    }

    public func setRotationStage(_ stage: DriveVaultRotationStage?, for spaceURI: String) throws {
        lock.withLock { rotationStages[spaceURI] = stage }
    }
}
