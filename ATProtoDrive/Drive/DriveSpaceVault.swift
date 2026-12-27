import DriveLabyrinth
import Foundation
import Petrel
import Security

/// Metadata stored at `blue.catbird.drive.vault/self` inside an end-to-end encrypted Space.
/// Contains only a random 16-byte salt and a Labyrinth DNDK-GCM verifier ciphertext.
struct DriveSpaceVaultDescriptor: Equatable, Sendable {
    static let collection = "blue.catbird.drive.vault"
    static let recordKey = "self"
    static let formatVersion = 2
    static let suiteName = "labyrinth-dndk-gcm-v1"

    let salt: Data
    let verifier: Data

    var saltHex: String {
        salt.map { String(format: "%02x", $0) }.joined()
    }

    init(salt: Data, verifier: Data) throws {
        guard salt.count == DriveSpaceCipher.saltLength, verifier.count > DriveSpaceCipher.overhead else {
            throw DriveError.invalidData
        }
        self.salt = salt
        self.verifier = verifier
    }

    func toRecord() -> ATProtocolUnknown {
        ATProtocolUnknown(data: .object([
            "$type": .string(Self.collection),
            "format": .integer(Self.formatVersion),
            "suite": .string(Self.suiteName),
            "salt": .bytes(Bytes(data: salt)),
            "verifier": .bytes(Bytes(data: verifier)),
        ]))
    }

    static func fromRecord(_ value: ATProtocolUnknown) throws -> Self {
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
enum DriveSpaceCipher {
    static let saltLength = 16
    static let overhead = 73
    static let maximumPayload = 1 << 20
    static let verifierPrefix = "ATD-VAULT-V2|"

    static func normalizeCode(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func generateRecoveryCode() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 49)
        defer { bytes.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        guard atd_labyrinth_generate(&bytes, 49) == 49 else { throw DriveError.invalidCode }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func generateSalt() throws -> Data {
        var salt = [UInt8](repeating: 0, count: saltLength)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
            throw DriveError.cannotWrite
        }
        return Data(salt)
    }

    static func vaultAAD(spaceURI: String, saltHex: String) -> Data {
        Data("blue.catbird.drive.space.v2|vault|\(spaceURI)|\(saltHex)".utf8)
    }

    static func blockAAD(spaceURI: String, saltHex: String, remoteKey: String) -> Data {
        Data("blue.catbird.drive.space.v2|block|\(spaceURI)|\(saltHex)|\(remoteKey)".utf8)
    }

    static func indexAAD(spaceURI: String, saltHex: String, revision: Int, chunkIndex: Int, remoteKey: String) -> Data {
        Data("blue.catbird.drive.space.v2|index|\(spaceURI)|\(saltHex)|\(revision)|\(chunkIndex)|\(remoteKey)".utf8)
    }

    static func makeDescriptor(spaceURI: String, recoveryCode: String) throws -> DriveSpaceVaultDescriptor {
        let normalized = normalizeCode(recoveryCode)
        let salt = try generateSalt()
        let saltHex = salt.map { String(format: "%02x", $0) }.joined()
        let plain = Data((verifierPrefix + spaceURI).utf8)
        let aad = vaultAAD(spaceURI: spaceURI, saltHex: saltHex)
        let verifier = try aead(open: false, recoveryCode: normalized, salt: salt, spaceURI: spaceURI, aad: aad, input: plain)
        return try DriveSpaceVaultDescriptor(salt: salt, verifier: verifier)
    }

    static func verify(descriptor: DriveSpaceVaultDescriptor, spaceURI: String, recoveryCode: String) throws {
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

    static func remoteBlockKey(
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

    static func remoteIndexKey(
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

    static func sealBlock(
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

    static func openBlock(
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

    static func sealIndexChunk(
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

    static func openIndexChunk(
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

    private static func deriveRKey(recoveryCode: String, salt: Data, spaceURI: String, label: Data) throws -> String {
        guard (1...256).contains(recoveryCode.utf8.count),
              salt.count == saltLength,
              (1...1024).contains(spaceURI.utf8.count),
              (1...1024).contains(label.count)
        else { throw DriveError.invalidCode }

        var secret = Array(recoveryCode.utf8)
        defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        let secretLen = secret.count
        var out = [UInt8](repeating: 0, count: 64)
        let uriBytes = Array(spaceURI.utf8)
        let written = salt.withUnsafeBytes { saltPtr in
            label.withUnsafeBytes { labelPtr in
                atd_labyrinth_space_rkey(
                    &secret, secretLen,
                    saltPtr.bindMemory(to: UInt8.self).baseAddress, saltPtr.count,
                    uriBytes, uriBytes.count,
                    labelPtr.bindMemory(to: UInt8.self).baseAddress, labelPtr.count,
                    &out, out.count
                )
            }
        }
        guard written == 64 else { throw DriveError.invalidCode }
        return String(decoding: out, as: UTF8.self)
    }

    private static func aead(
        open: Bool,
        recoveryCode: String,
        salt: Data,
        spaceURI: String,
        aad: Data,
        input: Data
    ) throws -> Data {
        let expected = input.count + (open ? -overhead : overhead)
        guard (1...256).contains(recoveryCode.utf8.count) else { throw DriveError.invalidCode }
        guard salt.count == saltLength,
              (1...1024).contains(spaceURI.utf8.count),
              (1...2048).contains(aad.count),
              expected > 0,
              expected <= maximumPayload + overhead
        else { throw open ? DriveError.invalidCode : DriveError.invalidData }

        var secret = Array(recoveryCode.utf8)
        defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        let secretLen = secret.count
        let uriBytes = Array(spaceURI.utf8)
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { outPtr in
            salt.withUnsafeBytes { saltPtr in
                aad.withUnsafeBytes { aadPtr in
                    input.withUnsafeBytes { inPtr in
                        atd_labyrinth_space_aead(
                            open,
                            &secret, secretLen,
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
enum DriveVaultState: String, Sendable {
    /// `vault/self` may be stored, but the first encrypted revision is unconfirmed.
    case upgrading
    case encrypted
}

protocol DriveVaultKeyStore: Sendable {
    /// Throws when the answer is unknown. Callers must not read that as "unencrypted".
    func vaultState(for spaceURI: String) throws -> DriveVaultState?
    func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws
    func recoveryCode(for spaceURI: String) -> String?
    func setRecoveryCode(_ code: String, for spaceURI: String) throws
    func removeRecoveryCode(for spaceURI: String) throws
}

extension DriveVaultKeyStore {
    /// Fail-closed check before reading any local plaintext cache or replica.
    /// Throws `DriveError.vaultLocked` when this Mac knows the Space is encrypted
    /// (or upgrading) and has no recovery code in Keychain, or when Keychain state
    /// cannot be read.
    func requireNotLocked(for spaceURI: String) throws {
        guard !spaceURI.isEmpty else { return }
        let state = try vaultState(for: spaceURI)
        if state == .encrypted || state == .upgrading {
            guard recoveryCode(for: spaceURI) != nil else {
                throw DriveError.vaultLocked
            }
        }
    }
}

struct KeychainDriveVaultKeyStore: DriveVaultKeyStore {
    static let service = "blue.catbird.atprotodrive.vault.v2"
    static let stateService = "blue.catbird.atprotodrive.vault-state.v2"
    let accessGroup: String?

    init(accessGroup: String? = DriveSharedContainer.keychainAccessGroup) {
        self.accessGroup = accessGroup
    }

    private func baseQuery(for spaceURI: String, service: String = Self.service) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: spaceURI,
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    func recoveryCode(for spaceURI: String) -> String? {
        var query = baseQuery(for: spaceURI)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        let code = DriveSpaceCipher.normalizeCode(String(decoding: data, as: UTF8.self))
        return code.isEmpty ? nil : code
    }

    func setRecoveryCode(_ code: String, for spaceURI: String) throws {
        let normalized = DriveSpaceCipher.normalizeCode(code)
        guard !normalized.isEmpty else { throw DriveError.invalidCode }
        try save(Data(normalized.utf8), query: baseQuery(for: spaceURI))
    }

    func removeRecoveryCode(for spaceURI: String) throws {
        try delete(baseQuery(for: spaceURI))
    }

    func vaultState(for spaceURI: String) throws -> DriveVaultState? {
        guard let data = try data(for: spaceURI, service: Self.stateService) else { return nil }
        guard let state = DriveVaultState(rawValue: String(decoding: data, as: UTF8.self)) else {
            throw DriveError.vaultLocked
        }
        return state
    }

    func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws {
        try setData(state.map { Data($0.rawValue.utf8) }, for: spaceURI, service: Self.stateService)
    }

    /// Nil only when nothing is stored. Any other failure throws.
    func data(for spaceURI: String, service: String) throws -> Data? {
        var query = baseQuery(for: spaceURI, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw DriveError.vaultLocked }
        return data
    }

    func setData(_ data: Data?, for spaceURI: String, service: String) throws {
        let query = baseQuery(for: spaceURI, service: service)
        guard let data else { return try delete(query) }
        try save(data, query: query)
    }

    /// Update in place so a failed write cannot destroy the only stored copy.
    private func save(_ data: Data, query: [String: Any]) throws {
        let values: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw DriveError.cannotWrite }
    }

    private func delete(_ query: [String: Any]) throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DriveError.cannotWrite
        }
    }
}

final class InMemoryDriveVaultKeyStore: DriveVaultKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var states: [String: DriveVaultState] = [:]

    func vaultState(for spaceURI: String) throws -> DriveVaultState? {
        lock.withLock { states[spaceURI] }
    }

    func setVaultState(_ state: DriveVaultState?, for spaceURI: String) throws {
        lock.withLock { states[spaceURI] = state }
    }

    func recoveryCode(for spaceURI: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[spaceURI]
    }

    func setRecoveryCode(_ code: String, for spaceURI: String) throws {
        let normalized = DriveSpaceCipher.normalizeCode(code)
        guard !normalized.isEmpty else { throw DriveError.invalidCode }
        lock.lock()
        storage[spaceURI] = normalized
        lock.unlock()
    }

    func removeRecoveryCode(for spaceURI: String) throws {
        lock.lock()
        storage.removeValue(forKey: spaceURI)
        lock.unlock()
    }
}
