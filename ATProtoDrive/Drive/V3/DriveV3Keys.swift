import CryptoKit
import DriveLabyrinth
import Foundation
import Petrel

enum DriveV3Kind: String, Sendable {
    case vault, head, item, content, pin, folderKey

    var collection: String { "blue.catbird.drive.\(rawValue)" }
}

/// The keys of one storage v3 Space, all derived from its random drive key.
struct DriveV3Keys: Sendable {
    let space: String
    private let drive: SymmetricKey
    private let head, item, content, pin, folderKey, name, journal: SymmetricKey

    init(drive: Data, space: String) throws {
        guard drive.count == 32 else { throw DriveError.invalidData }
        self.init(SymmetricKey(data: drive), space: space)
    }

    static func generate(space: String) -> DriveV3Keys {
        DriveV3Keys(SymmetricKey(size: .bits256), space: space)
    }

    fileprivate init(_ drive: SymmetricKey, space: String) {
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: drive, info: Data("blue.catbird.drive.v3|key|\(purpose)".utf8), outputByteCount: 32
            )
        }
        self.space = space
        self.drive = drive
        head = derive("head")
        item = derive("item")
        content = derive("content")
        pin = derive("pin")
        folderKey = derive("folderKey")
        name = derive("name")
        journal = derive("journal")
    }

    /// Returns the raw 32-byte drive key material so legacy epoch-1 Spaces can be non-destructively
    /// upgraded to per-member hybrid key wrapping (`blue.catbird.drive.folderKey/1`).
    func rawDriveKeyData() -> Data {
        drive.withUnsafeBytes { Data($0) }
    }

    /// Derives a deterministic seed from the drive key for a named sharing purpose.
    func deriveSharingSeed(_ purpose: String, byteCount: Int) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: drive,
            info: Data("blue.catbird.drive.v3|sharing|\(purpose)".utf8),
            outputByteCount: byteCount
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Derives this account's Labyrinth sharing identity (X25519 + ML-KEM-768 + Ed25519)
    /// deterministically from the drive key so all of the user's Macs share it.
    func sharingIdentity() throws -> DriveSharingIdentity {
        try DriveSharingIdentity.derive(from: self)
    }

    /// `index` numbers the content records of one version. Every other record uses 0.
    func recordKey(_ kind: DriveV3Kind, id: UUID, index: Int = 0) throws -> String {
        guard kind == .item || kind == .content, index >= 0 else { throw DriveError.invalidData }
        let suffix = index == 0 ? "" : "-\(index)"
        let label = "\(kind.rawValue)|\(id.uuidString.lowercased())\(suffix)"
        return HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: name)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Keyed record identifier for a contact pin (`blue.catbird.drive.pin`).
    func pinRecordKey(for did: String) throws -> String {
        let normalized = did.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { throw DriveError.invalidData }
        let label = "pin|\(normalized)"
        return HMAC<SHA256>.authenticationCode(for: Data(label.utf8), using: name)
            .map { String(format: "%02x", $0) }.joined()
    }

    /// Record key for a numbered folder key (`blue.catbird.drive.folderKey/<n>`).
    static func folderKeyRecordKey(version: Int) throws -> String {
        guard version >= 1 else { throw DriveError.invalidData }
        return String(version)
    }

    func seal(_ plain: Data, _ kind: DriveV3Kind, key: String) throws -> Data {
        try DriveV3Cipher.run(open: false, plain, key: secret(kind), aad: DriveV3Cipher.aad(kind, space: space, key: key))
    }

    func open(_ sealed: Data, _ kind: DriveV3Kind, key: String) throws -> Data {
        try DriveV3Cipher.run(open: true, sealed, key: secret(kind), aad: DriveV3Cipher.aad(kind, space: space, key: key))
    }

    func sealJournal(_ plain: Data, version: UUID) throws -> Data {
        try DriveV3Cipher.run(open: false, plain, key: journal, aad: DriveV3Cipher.journalAAD(space: space, version: version))
    }

    func openJournal(_ sealed: Data, version: UUID) throws -> Data {
        try DriveV3Cipher.run(open: true, sealed, key: journal, aad: DriveV3Cipher.journalAAD(space: space, version: version))
    }

    func vault(recoveryCode: String) throws -> DriveV3Vault {
        let salt = try DriveSpaceCipher.generateSalt()
        let wrapping = try DriveV3Cipher.wrappingKey(recoveryCode: recoveryCode, salt: salt, space: space)
        var plain = drive.withUnsafeBytes { Array($0) }
        defer { DriveV3Cipher.clear(&plain) }
        let sealed = try plain.withUnsafeBytes { plainBytes in
            try DriveV3Cipher.run(open: false, plainBytes, key: wrapping, aad: DriveV3Vault.aad(space))
        }
        return DriveV3Vault(salt: salt, sealed: sealed)
    }

    private func secret(_ kind: DriveV3Kind) throws -> SymmetricKey {
        switch kind {
        case .head: head
        case .item: item
        case .content: content
        case .pin: pin
        case .folderKey: folderKey
        case .vault: throw DriveError.invalidData
        }
    }
}

/// Versioned drive keys for a Space. Personal and legacy drives hold a single epoch-1 key;
/// Team Shared Drives with per-member key wrapping hold epochs `1...activeVersion`, sealing
/// new writes under `activeVersion` while retaining earlier epochs to decrypt historical records.
struct DriveV3KeyRing: Sendable {
    let activeVersion: Int
    let activeKeys: DriveV3Keys
    let keysByVersion: [Int: DriveV3Keys]
    private let isStrictSingleKey: Bool

    init(single keys: DriveV3Keys, version: Int = 1, strictSingleKey: Bool = true) {
        self.activeVersion = version
        self.activeKeys = keys
        self.keysByVersion = [version: keys]
        self.isStrictSingleKey = strictSingleKey
    }

    init(activeVersion: Int, keysByVersion: [Int: DriveV3Keys]) throws {
        guard activeVersion >= 1, let active = keysByVersion[activeVersion] else {
            throw DriveError.invalidData
        }
        self.activeVersion = activeVersion
        self.activeKeys = active
        self.keysByVersion = keysByVersion
        self.isStrictSingleKey = false
    }

    func keys(for version: Int) -> DriveV3Keys? {
        keysByVersion[version]
    }

    func missingEpochError(for version: Int) -> DriveError {
        if !isStrictSingleKey && version > activeVersion {
            return .vaultLocked
        }
        return .invalidData
    }

    /// Finds the existing record key for `id` in `hashes` across all known key epochs,
    /// preferring the active epoch first.
    func existingItemRecordKey(for id: UUID, in hashes: [String: Data]) -> String? {
        if let activeKey = try? activeKeys.recordKey(.item, id: id), hashes[activeKey] != nil {
            return activeKey
        }
        for version in keysByVersion.keys.sorted(by: >) where version != activeVersion {
            guard let epochKeys = keysByVersion[version],
                  let key = try? epochKeys.recordKey(.item, id: id),
                  hashes[key] != nil else { continue }
            return key
        }
        return nil
    }
}

/// Resolves a versioned `DriveV3KeyRing` from per-member wrapped `blue.catbird.drive.folderKey/<n>`
/// records stored in a shared Space.
protocol DriveV3MemberKeyProvider: Sendable {
    /// Returns a `DriveV3KeyRing` when `folderKey` records exist and can be unwrapped for the
    /// signed-in member, returns `nil` when the Space has no `folderKey` records (legacy static
    /// recovery-code drive), or throws `DriveError.vaultLocked` when `folderKey` records exist
    /// and the member cannot unwrap the latest epoch.
    func resolveKeyRing(space: String, host: any DriveV3Host) async throws -> DriveV3KeyRing?
}

/// The drive key, encrypted with a key derived from the recovery code.
struct DriveV3Vault: Equatable, Sendable {
    static let recordKey = "self"

    let salt: Data, sealed: Data

    fileprivate static func aad(_ space: String) -> Data {
        DriveV3Cipher.aad(.vault, space: space, key: recordKey)
    }

    func open(space: String, recoveryCode: String) throws -> DriveV3Keys {
        let wrapping = try DriveV3Cipher.wrappingKey(recoveryCode: recoveryCode, salt: salt, space: space)
        guard var drive = try? DriveV3Cipher.runBytes(open: true, sealed, key: wrapping, aad: Self.aad(space)) else {
            throw DriveError.invalidCode
        }
        defer { DriveV3Cipher.clear(&drive) }
        guard drive.count == 32 else { throw DriveError.invalidData }
        return DriveV3Keys(SymmetricKey(data: drive), space: space)
    }

    func toRecord() -> ATProtocolUnknown {
        ATProtocolUnknown(data: .object([
            "$type": .string(DriveV3Kind.vault.collection),
            "v": .integer(3),
            "salt": .bytes(Bytes(data: salt)),
            "sealed": .bytes(Bytes(data: sealed)),
        ]))
    }

    static func fromRecord(_ value: ATProtocolUnknown) throws -> Self {
        guard case .object(let fields) = try value.toData(),
              fields["$type"]?.stringValue == DriveV3Kind.vault.collection,
              fields["v"]?.intValue == 3,
              case .bytes(let salt) = fields["salt"], salt.data.count == DriveSpaceCipher.saltLength,
              case .bytes(let sealed) = fields["sealed"], sealed.data.count == 32 + DriveSpaceCipher.overhead
        else { throw DriveError.invalidData }
        return Self(salt: salt.data, sealed: sealed.data)
    }
}

/// A run of blocks stored as one blob. Its encryption names no Space or account, so it can move between them.
enum DriveV3Part {
    static func seal(_ plain: Data, key: Data) throws -> Data {
        try run(open: false, plain, key: key)
    }

    static func open(_ sealed: Data, key: Data) throws -> Data {
        try run(open: true, sealed, key: key)
    }

    private static func run(open: Bool, _ input: Data, key: Data) throws -> Data {
        guard key.count == 32 else { throw DriveError.invalidData }
        var rawKey = Array(key)
        defer { DriveV3Cipher.clear(&rawKey) }
        return try rawKey.withUnsafeBytes { keyBytes in
            try DriveV3Cipher.run(open: open, input, key: keyBytes, aad: DriveV3Cipher.partAAD)
        }
    }
}

/// Direct Labyrinth v3 AEAD (AES-256-DNDK-GCM) with a caller-supplied 32-byte key and AAD.
enum DriveV3AEAD {
    static func seal(_ plain: Data, key: Data, aad: Data) throws -> Data {
        try run(open: false, plain, key: key, aad: aad)
    }

    static func open(_ sealed: Data, key: Data, aad: Data) throws -> Data {
        try run(open: true, sealed, key: key, aad: aad)
    }

    private static func run(open: Bool, _ input: Data, key: Data, aad: Data) throws -> Data {
        guard key.count == 32 else { throw DriveError.invalidData }
        var rawKey = Array(key)
        defer { DriveV3Cipher.clear(&rawKey) }
        return try rawKey.withUnsafeBytes { keyBytes in
            try DriveV3Cipher.run(open: open, input, key: keyBytes, aad: aad)
        }
    }
}

private enum DriveV3Cipher {
    static let maximumPlain = 4 << 20
    static let partAAD = Data("blue.catbird.drive.v3|part".utf8)

    static func clear(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) }
    }

    static func aad(_ kind: DriveV3Kind, space: String, key: String) -> Data {
        Data("blue.catbird.drive.v3|\(kind.rawValue)|\(space)|\(key)".utf8)
    }

    static func journalAAD(space: String, version: UUID) -> Data {
        Data("blue.catbird.drive.v3|journal|\(space)|\(version.uuidString.lowercased())".utf8)
    }

    static func wrappingKey(recoveryCode: String, salt: Data, space: String) throws -> SymmetricKey {
        var code = Array(DriveSpaceCipher.normalizeCode(recoveryCode).utf8)
        var output = [UInt8](repeating: 0, count: 32)
        defer {
            clear(&code)
            clear(&output)
        }
        guard (1...256).contains(code.count) else { throw DriveError.invalidCode }
        let uri = Array(space.utf8), salt = Array(salt), codeLength = code.count
        let written = atd_labyrinth_v3_wrapping_key(
            &code, codeLength, salt, salt.count, uri, uri.count, &output, output.count
        )
        guard written == 32 else { throw DriveError.invalidCode }
        return SymmetricKey(data: output)
    }

    static func run(open: Bool, _ input: Data, key: SymmetricKey, aad: Data) throws -> Data {
        try input.withUnsafeBytes { inputBytes in
            try key.withUnsafeBytes { keyBytes in
                try run(open: open, inputBytes, key: keyBytes, aad: aad)
            }
        }
    }

    static func run(open: Bool, _ input: UnsafeRawBufferPointer, key: SymmetricKey, aad: Data) throws -> Data {
        try key.withUnsafeBytes { keyBytes in
            try run(open: open, input, key: keyBytes, aad: aad)
        }
    }

    static func run(open: Bool, _ input: Data, key: UnsafeRawBufferPointer, aad: Data) throws -> Data {
        try input.withUnsafeBytes { inputBytes in
            try run(open: open, inputBytes, key: key, aad: aad)
        }
    }

    static func run(open: Bool, _ input: UnsafeRawBufferPointer, key: UnsafeRawBufferPointer, aad: Data) throws -> Data {
        let expected = input.count + (open ? -DriveSpaceCipher.overhead : DriveSpaceCipher.overhead)
        guard key.count == 32, expected > 0, (open ? expected : input.count) <= maximumPlain else {
            throw DriveError.invalidData
        }
        var output = Data(count: expected)
        let written = output.withUnsafeMutableBytes { out in
            aad.withUnsafeBytes { aad in
                atd_labyrinth_v3_aead(
                    open,
                    key.bindMemory(to: UInt8.self).baseAddress, key.count,
                    aad.bindMemory(to: UInt8.self).baseAddress, aad.count,
                    input.bindMemory(to: UInt8.self).baseAddress, input.count,
                    out.bindMemory(to: UInt8.self).baseAddress, out.count
                )
            }
        }
        guard written == expected else { throw DriveError.invalidData }
        return output
    }

    static func runBytes(open: Bool, _ input: Data, key: SymmetricKey, aad: Data) throws -> [UInt8] {
        let expected = input.count + (open ? -DriveSpaceCipher.overhead : DriveSpaceCipher.overhead)
        guard expected > 0, (open ? expected : input.count) <= maximumPlain else { throw DriveError.invalidData }
        var output = [UInt8](repeating: 0, count: expected)
        let written = output.withUnsafeMutableBufferPointer { out in
            key.withUnsafeBytes { key in
                aad.withUnsafeBytes { aad in
                    input.withUnsafeBytes { input in
                        atd_labyrinth_v3_aead(
                            open,
                            key.bindMemory(to: UInt8.self).baseAddress, key.count,
                            aad.bindMemory(to: UInt8.self).baseAddress, aad.count,
                            input.bindMemory(to: UInt8.self).baseAddress, input.count,
                            out.baseAddress, out.count
                        )
                    }
                }
            }
        }
        guard written == expected else {
            clear(&output)
            throw DriveError.invalidData
        }
        return output
    }
}
