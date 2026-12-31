import CommonCrypto
import CryptoKit
import Foundation
import Petrel
import UniformTypeIdentifiers

// MARK: - Errors

public enum DrivePublicLinkError: LocalizedError, Equatable, Sendable {
    case invalidLink
    case expired(Date)
    case unavailable
    case passwordRequired
    case incorrectPassword
    case corruptedContent
    case unsupportedVersion
    case policyViolation
    case emptyPassword

    public var errorDescription: String? {
        switch self {
        case .invalidLink:
            return "This share link is invalid or incomplete."
        case .expired(let date):
            return "This share link expired on \(date.formatted(date: .abbreviated, time: .shortened))."
        case .unavailable:
            return "This share link is no longer available. It may have been revoked or deleted by the sender."
        case .passwordRequired:
            return "Enter the password to decrypt this shared link."
        case .incorrectPassword:
            return "Incorrect password. Check the password with the sender and try again."
        case .corruptedContent:
            return "The encrypted files could not be verified. The link or server data may be damaged."
        case .unsupportedVersion:
            return "This share link uses a newer format that this version of ATProtoDrive cannot open."
        case .policyViolation:
            return "The server did not apply the required public read-only policy for this link Space."
        case .emptyPassword:
            return "Enter a password or turn off password protection before creating the link."
        }
    }
}

// MARK: - Expiration Presets

public enum DrivePublicLinkExpiration: Hashable, Sendable {
    case hours24
    case days7
    case days30
    case never
    case custom(Date)

    public enum Preset: String, CaseIterable, Identifiable, Sendable {
        case hours24 = "24 Hours"
        case days7 = "7 Days"
        case days30 = "30 Days"
        case never = "Never"
        case custom = "Custom"

        public var id: String { rawValue }
    }

    public static let standardPresets: [Preset] = [.hours24, .days7, .days30, .never]

    public func expirationDate(from now: Date = Date()) -> Date? {
        switch self {
        case .hours24:
            return now.addingTimeInterval(24 * 60 * 60)
        case .days7:
            return now.addingTimeInterval(7 * 24 * 60 * 60)
        case .days30:
            return now.addingTimeInterval(30 * 24 * 60 * 60)
        case .never:
            return nil
        case .custom(let date):
            return date
        }
    }

    public func subtitle(from now: Date = Date()) -> String {
        guard let date = expirationDate(from: now) else {
            return "Link does not expire"
        }
        return "Expires \(Self.formatDate(date))"
    }

    public static func formatDate(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    public static func remainingDescription(until expiresAt: Date?, now: Date = Date()) -> String {
        guard let expiresAt else {
            return "Never expires"
        }
        let remaining = expiresAt.timeIntervalSince(now)
        if remaining <= 0 {
            return "Expired"
        }
        let totalMinutes = Int(remaining / 60)
        if totalMinutes < 60 {
            let mins = max(1, totalMinutes)
            return "Expires in \(mins)m"
        }
        let totalHours = totalMinutes / 60
        if totalHours < 24 {
            let mins = totalMinutes % 60
            return mins > 0 ? "Expires in \(totalHours)h \(mins)m" : "Expires in \(totalHours)h"
        }
        let days = totalHours / 24
        let hours = totalHours % 24
        return hours > 0 ? "Expires in \(days)d \(hours)h" : "Expires in \(days)d"
    }
}

// MARK: - Encrypted Manifest Schema

public struct DrivePublicLinkManifestBlock: Codable, Equatable, Hashable, Sendable {
    public let rkey: String
    public let size: Int
    public let sha256: String

    public init(rkey: String, size: Int, sha256: String) {
        self.rkey = rkey
        self.size = size
        self.sha256 = sha256
    }
}

public struct DrivePublicLinkManifestItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let isFolder: Bool
    public let size: Int64
    public let modifiedAt: String
    public let mimeType: String?
    public let blocks: [DrivePublicLinkManifestBlock]

    public init(
        id: String,
        name: String,
        path: String,
        isFolder: Bool,
        size: Int64,
        modifiedAt: String,
        mimeType: String?,
        blocks: [DrivePublicLinkManifestBlock]
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.isFolder = isFolder
        self.size = size
        self.modifiedAt = modifiedAt
        self.mimeType = mimeType
        self.blocks = blocks
    }
}

public struct DrivePublicLinkManifest: Codable, Equatable, Sendable {
    public let version: Int
    public let title: String
    public let createdAt: String
    public let expiresAt: String?
    public let totalBytes: Int64
    public let items: [DrivePublicLinkManifestItem]

    public init(
        version: Int = DrivePublicLinkCrypto.protocolVersion,
        title: String,
        createdAt: String,
        expiresAt: String?,
        totalBytes: Int64,
        items: [DrivePublicLinkManifestItem]
    ) {
        self.version = version
        self.title = title
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.totalBytes = totalBytes
        self.items = items
    }

    public var fileItems: [DrivePublicLinkManifestItem] {
        items.filter { !$0.isFolder }
    }
}

public struct DrivePublicLinkEnvelope: Equatable, Sendable {
    public let version: Int
    public let createdAt: String
    public let expiresAt: String?
    public let passwordProtected: Bool
    public let ciphertext: Data

    public init(
        version: Int,
        createdAt: String,
        expiresAt: String?,
        passwordProtected: Bool,
        ciphertext: Data
    ) {
        self.version = version
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.passwordProtected = passwordProtected
        self.ciphertext = ciphertext
    }

    public var expirationDate: Date? {
        guard let expiresAt else { return nil }
        return DrivePublicLinkCrypto.parseISO8601(expiresAt)
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let date = expirationDate else { return false }
        return now >= date
    }
}

// MARK: - Zero-Knowledge Cryptography (CryptoKit + CommonCrypto, WebCrypto Compatible)

public enum DrivePublicLinkCrypto: Sendable {
    public static let protocolVersion = 1
    public static let manifestCollection = "blue.catbird.drive.linkManifest"
    public static let manifestRecordKey = "self"
    public static let blockCollection = "blue.catbird.drive.linkBlock"
    public static let defaultPBKDF2Iterations: UInt32 = 600_000
    public static let minimumPBKDF2Iterations: UInt32 = 10_000
    public static let maximumPBKDF2Iterations: UInt32 = 5_000_000

    private static let keyLength = 32
    private static let saltLength = 16
    private static let nonceLength = 12
    private static let tagLength = 16
    private static let wrappedPayloadLength = 1 + 4 + saltLength + nonceLength + keyLength + tagLength // 81 bytes

    public static func generateContentKey() -> Data {
        randomBytes(count: keyLength)
    }

    public static func generatePassword(length: Int = 14) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%&*")
        var result = String()
        result.reserveCapacity(length)
        var bytes = randomBytes(count: length * 2)
        var cursor = 0
        while result.count < length {
            if cursor >= bytes.count {
                bytes = randomBytes(count: length * 2)
                cursor = 0
            }
            let value = Int(bytes[cursor])
            cursor += 1
            // Rejection sampling to avoid modulo bias.
            let limit = (256 / alphabet.count) * alphabet.count
            if value < limit {
                result.append(alphabet[value % alphabet.count])
            }
        }
        return result
    }

    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        // Fallback using Swift's SystemRandomNumberGenerator if SecRandomCopyBytes fails.
        var rng = SystemRandomNumberGenerator()
        for index in 0..<count {
            bytes[index] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }

    public static func deriveSubkeys(contentKey: Data, spaceURI: String) throws -> (manifestKey: SymmetricKey, blockKey: SymmetricKey) {
        guard contentKey.count == keyLength else {
            throw DrivePublicLinkError.invalidLink
        }
        let ikm = SymmetricKey(data: contentKey)
        let salt = Data(spaceURI.utf8)
        let manifestKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("atprotodrive-link-v1-manifest".utf8),
            outputByteCount: keyLength
        )
        let blockKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("atprotodrive-link-v1-blocks".utf8),
            outputByteCount: keyLength
        )
        return (manifestKey, blockKey)
    }

    public static func derivePasswordKEK(password: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        guard !password.isEmpty else { throw DrivePublicLinkError.emptyPassword }
        guard salt.count == saltLength,
              iterations >= minimumPBKDF2Iterations,
              iterations <= maximumPBKDF2Iterations
        else {
            throw DrivePublicLinkError.invalidLink
        }
        let passwordData = Data(password.utf8)
        var derived = [UInt8](repeating: 0, count: keyLength)
        let status: CCCryptorStatus = passwordData.withUnsafeBytes { pwdPtr in
            salt.withUnsafeBytes { saltPtr in
                let pwdBase = pwdPtr.bindMemory(to: Int8.self).baseAddress
                let saltBase = saltPtr.bindMemory(to: UInt8.self).baseAddress
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwdBase,
                    passwordData.count,
                    saltBase,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    keyLength
                )
            }
        }
        guard status == kCCSuccess else {
            throw DrivePublicLinkError.corruptedContent
        }
        return SymmetricKey(data: Data(derived))
    }

    /// Wraps the 32-byte CEK with a PBKDF2-derived KEK using AES-256-GCM.
    /// Layout: version(1) || iterations(4 BE) || salt(16) || nonce(12) || ciphertext(32) || tag(16) = 81 bytes.
    public static func wrapContentKey(
        _ contentKey: Data,
        password: String,
        spaceURI: String,
        iterations: UInt32 = defaultPBKDF2Iterations
    ) throws -> Data {
        guard contentKey.count == keyLength else { throw DrivePublicLinkError.invalidLink }
        let salt = randomBytes(count: saltLength)
        let nonceData = randomBytes(count: nonceLength)
        let kek = try derivePasswordKEK(password: password, salt: salt, iterations: iterations)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let aad = Data("atprotodrive-link-v1-wrap|\(spaceURI)".utf8)
        let sealed = try AES.GCM.seal(contentKey, using: kek, nonce: nonce, authenticating: aad)
        var output = Data()
        output.reserveCapacity(wrappedPayloadLength)
        output.append(UInt8(protocolVersion))
        var bigEndianIterations = iterations.bigEndian
        withUnsafeBytes(of: &bigEndianIterations) { output.append(contentsOf: $0) }
        output.append(salt)
        output.append(nonceData)
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    public static func unwrapContentKey(
        _ wrapped: Data,
        password: String,
        spaceURI: String
    ) throws -> Data {
        guard wrapped.count == wrappedPayloadLength else {
            throw DrivePublicLinkError.invalidLink
        }
        let version = Int(wrapped[0])
        guard version == protocolVersion else {
            throw DrivePublicLinkError.unsupportedVersion
        }
        let iterations: UInt32 = try wrapped.subdata(in: 1..<5).withUnsafeBytes { ptr in
            guard let baseAddress = ptr.baseAddress else {
                throw DrivePublicLinkError.invalidLink
            }
            var value: UInt32 = 0
            memcpy(&value, baseAddress, 4)
            return UInt32(bigEndian: value)
        }
        let salt = wrapped.subdata(in: 5..<21)
        let nonceData = wrapped.subdata(in: 21..<33)
        let ciphertext = wrapped.subdata(in: 33..<65)
        let tag = wrapped.subdata(in: 65..<81)

        let kek = try derivePasswordKEK(password: password, salt: salt, iterations: iterations)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let aad = Data("atprotodrive-link-v1-wrap|\(spaceURI)".utf8)
        do {
            let plaintext = try AES.GCM.open(box, using: kek, authenticating: aad)
            guard plaintext.count == keyLength else {
                throw DrivePublicLinkError.corruptedContent
            }
            return plaintext
        } catch {
            throw DrivePublicLinkError.incorrectPassword
        }
    }

    public static func opaqueBlockRecordKey(blockKey: SymmetricKey, index: Int, plainSHA256: String) -> String {
        let input = Data("rkey|\(index)|\(plainSHA256)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: input, using: blockKey)
        return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func sealManifest(
        _ manifest: DrivePublicLinkManifest,
        contentKey: Data,
        spaceURI: String,
        passwordProtected: Bool
    ) throws -> DrivePublicLinkEnvelope {
        let (manifestKey, _) = try deriveSubkeys(contentKey: contentKey, spaceURI: spaceURI)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(manifest)
        let aad = manifestAAD(
            spaceURI: spaceURI,
            expiresAt: manifest.expiresAt,
            passwordProtected: passwordProtected
        )
        let sealed = try sealAESGCM(plaintext: plaintext, key: manifestKey, aad: aad)
        return DrivePublicLinkEnvelope(
            version: protocolVersion,
            createdAt: manifest.createdAt,
            expiresAt: manifest.expiresAt,
            passwordProtected: passwordProtected,
            ciphertext: sealed
        )
    }

    public static func openManifest(
        _ envelope: DrivePublicLinkEnvelope,
        contentKey: Data,
        spaceURI: String,
        now: Date = Date()
    ) throws -> DrivePublicLinkManifest {
        guard envelope.version == protocolVersion else {
            throw DrivePublicLinkError.unsupportedVersion
        }
        if let expDate = envelope.expirationDate, now >= expDate {
            throw DrivePublicLinkError.expired(expDate)
        }
        let (manifestKey, _) = try deriveSubkeys(contentKey: contentKey, spaceURI: spaceURI)
        let aad = manifestAAD(
            spaceURI: spaceURI,
            expiresAt: envelope.expiresAt,
            passwordProtected: envelope.passwordProtected
        )
        let plaintext = try openAESGCM(combined: envelope.ciphertext, key: manifestKey, aad: aad)
        let manifest: DrivePublicLinkManifest
        do {
            manifest = try JSONDecoder().decode(DrivePublicLinkManifest.self, from: plaintext)
        } catch {
            throw DrivePublicLinkError.corruptedContent
        }
        guard manifest.version == protocolVersion else {
            throw DrivePublicLinkError.unsupportedVersion
        }
        guard manifest.expiresAt == envelope.expiresAt else {
            throw DrivePublicLinkError.corruptedContent
        }
        if let innerExp = manifest.expiresAt.flatMap(parseISO8601), now >= innerExp {
            throw DrivePublicLinkError.expired(innerExp)
        }
        return manifest
    }

    public static func sealBlock(
        _ plaintext: Data,
        blockKey: SymmetricKey,
        spaceURI: String,
        rkey: String
    ) throws -> Data {
        let aad = Data("atprotodrive-link-v1-block|\(spaceURI)|\(rkey)".utf8)
        return try sealAESGCM(plaintext: plaintext, key: blockKey, aad: aad)
    }

    public static func openBlock(
        _ combined: Data,
        blockKey: SymmetricKey,
        spaceURI: String,
        rkey: String,
        expectedSize: Int,
        expectedSHA256: String
    ) throws -> Data {
        let aad = Data("atprotodrive-link-v1-block|\(spaceURI)|\(rkey)".utf8)
        let plaintext = try openAESGCM(combined: combined, key: blockKey, aad: aad)
        guard plaintext.count == expectedSize,
              sha256Hex(plaintext) == expectedSHA256
        else {
            throw DrivePublicLinkError.corruptedContent
        }
        return plaintext
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func manifestAAD(spaceURI: String, expiresAt: String?, passwordProtected: Bool) -> Data {
        let exp = expiresAt ?? "never"
        let pwd = passwordProtected ? "1" : "0"
        return Data("atprotodrive-link-v1-manifest|\(spaceURI)|\(exp)|\(pwd)".utf8)
    }

    private static func sealAESGCM(plaintext: Data, key: SymmetricKey, aad: Data) throws -> Data {
        let nonceData = randomBytes(count: nonceLength)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var combined = Data()
        combined.reserveCapacity(nonceLength + sealed.ciphertext.count + tagLength)
        combined.append(nonceData)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return combined
    }

    private static func openAESGCM(combined: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard combined.count >= nonceLength + tagLength else {
            throw DrivePublicLinkError.corruptedContent
        }
        let nonceData = combined.prefix(nonceLength)
        let tag = combined.suffix(tagLength)
        let ciphertext = combined.subdata(in: nonceLength..<(combined.count - tagLength))
        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw DrivePublicLinkError.corruptedContent
        }
    }

    // MARK: - Base64URL & ISO8601

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }

    public static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: string) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }
}

// MARK: - Share Link URL Builder & Parser

public struct DrivePublicLinkPayload: Equatable, Hashable, Identifiable, Sendable {
    public enum KeyMaterial: Equatable, Hashable, Sendable {
        case direct(Data)
        case passwordWrapped(Data)

        public var isPasswordProtected: Bool {
            if case .passwordWrapped = self { return true }
            return false
        }
    }

    public let spaceRef: SpaceRef
    public let keyMaterial: KeyMaterial
    public let pdsOverride: URL?

    public var id: String { spaceRef.uriString() }

    public var spaceURI: String { spaceRef.uriString() }

    public var isPasswordProtected: Bool { keyMaterial.isPasswordProtected }

    public init(spaceRef: SpaceRef, keyMaterial: KeyMaterial, pdsOverride: URL? = nil) {
        self.spaceRef = spaceRef
        self.keyMaterial = keyMaterial
        self.pdsOverride = pdsOverride
    }
}

public enum DrivePublicLinkURL: Sendable {
    public static let webBaseURLString = "https://share.atprotodrive.app/"
    public static let webHost = "share.atprotodrive.app"
    public static let appScheme = DriveOAuthConfiguration.callbackScheme
    public static let appHost = "link"

    /// Builds an HTTPS share link whose decryption key lives exclusively in the URL fragment (`#...`).
    public static func webURL(for payload: DrivePublicLinkPayload) -> URL? {
        guard payload.spaceRef.spaceType == SpaceDriveStorage.publicLinkType else { return nil }
        guard var components = URLComponents(string: webBaseURLString) else { return nil }
        components.fragment = fragmentString(for: payload)
        return components.url
    }

    /// Builds a native macOS app deep link (`blue.catbird.atprotodrive://link#...`) with fragment-only key.
    public static func appURL(for payload: DrivePublicLinkPayload) -> URL? {
        guard payload.spaceRef.spaceType == SpaceDriveStorage.publicLinkType else { return nil }
        var components = URLComponents()
        components.scheme = appScheme
        components.host = appHost
        components.fragment = fragmentString(for: payload)
        return components.url
    }

    public static func fragmentString(for payload: DrivePublicLinkPayload) -> String {
        let spaceParam = "s=\(payload.spaceRef.spaceDID)/\(payload.spaceRef.skey)"
        let keyParam: String
        switch payload.keyMaterial {
        case .direct(let key):
            keyParam = "k=\(DrivePublicLinkCrypto.base64URLEncode(key))"
        case .passwordWrapped(let wrapped):
            keyParam = "w=\(DrivePublicLinkCrypto.base64URLEncode(wrapped))"
        }
        return "\(spaceParam)&\(keyParam)"
    }

    /// Parses an HTTPS (`https://share.atprotodrive.app/#...`) or native app
    /// (`blue.catbird.atprotodrive://link#...` / `atprotodrive://link#...`) zero-knowledge share link.
    /// Never intercepts OAuth callbacks or member-list share deep links.
    public static func parse(_ url: URL) -> DrivePublicLinkPayload? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else {
            return nil
        }

        let lowerHost = (components.host ?? "").lowercased()
        let path = components.path

        if DriveDeepLinkRoute.isSupportedScheme(scheme) {
            if lowerHost == "callback" || (lowerHost.isEmpty && path.lowercased() == DriveOAuthConfiguration.callbackPath.lowercased()) {
                return nil
            }
            let isLinkRoute = (lowerHost == appHost) || (lowerHost.isEmpty && path.lowercased() == "/\(appHost)")
            guard isLinkRoute else { return nil }
        } else if scheme == "https" || scheme == "http" {
            guard lowerHost == webHost || lowerHost == "localhost" || lowerHost == "127.0.0.1" else {
                return nil
            }
        } else {
            return nil
        }

        guard let fragment = components.fragment, !fragment.isEmpty else {
            return nil
        }

        let params = parseFragmentParams(fragment)
        guard let rawSpace = params["s"] else { return nil }
        let parts = rawSpace.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2,
              DID.isValidDID(parts[0]),
              !parts[1].isEmpty,
              let ref = try? SpaceRef(
                  spaceDID: parts[0],
                  spaceType: SpaceDriveStorage.publicLinkType,
                  skey: parts[1]
              )
        else {
            return nil
        }

        let keyMaterial: DrivePublicLinkPayload.KeyMaterial
        if let rawWrapped = params["w"], !rawWrapped.isEmpty,
           let decoded = DrivePublicLinkCrypto.base64URLDecode(rawWrapped),
           decoded.count == 81 {
            keyMaterial = .passwordWrapped(decoded)
        } else if let rawKey = params["k"], !rawKey.isEmpty,
                  let decoded = DrivePublicLinkCrypto.base64URLDecode(rawKey),
                  decoded.count == 32 {
            keyMaterial = .direct(decoded)
        } else {
            return nil
        }

        let pdsOverride = components.queryItems?.first(where: { $0.name == "pds" })?.value.flatMap(URL.init(string:))
        return DrivePublicLinkPayload(spaceRef: ref, keyMaterial: keyMaterial, pdsOverride: pdsOverride)
    }

    public static func parse(_ rawString: String) -> DrivePublicLinkPayload? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return parse(url)
    }

    private static func parseFragmentParams(_ fragment: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in fragment.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let key = String(kv[0])
            let value = String(kv[1]).removingPercentEncoding ?? String(kv[1])
            result[key] = value
        }
        return result
    }
}

// MARK: - Local Active Link Registry (Metadata + Share URL, Never Plaintext Passwords)

public struct DrivePublicLinkRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let spaceURI: String
    public let skey: String
    public let title: String
    public let itemCount: Int
    public let totalBytes: Int64
    public let createdAt: Date
    public let expiresAt: Date?
    public let passwordProtected: Bool
    public let shareURL: String

    public var id: String { spaceURI }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return Date() >= expiresAt
    }

    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return now >= expiresAt
    }

    public init(
        spaceURI: String,
        skey: String,
        title: String,
        itemCount: Int,
        totalBytes: Int64,
        createdAt: Date,
        expiresAt: Date?,
        passwordProtected: Bool,
        shareURL: String
    ) {
        self.spaceURI = spaceURI
        self.skey = skey
        self.title = title
        self.itemCount = itemCount
        self.totalBytes = totalBytes
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.passwordProtected = passwordProtected
        self.shareURL = shareURL
    }
}

public enum DrivePublicLinkStore {
    public static func storageKey(for accountDID: String) -> String {
        "blue.catbird.atprotodrive.publicShareLinks.\(accountDID)"
    }

    public static func load(for accountDID: String, userDefaults: UserDefaults = .standard) -> [DrivePublicLinkRecord] {
        guard let data = userDefaults.data(forKey: storageKey(for: accountDID)),
              let records = try? JSONDecoder().decode([DrivePublicLinkRecord].self, from: data)
        else {
            return []
        }
        return records.sorted { $0.createdAt > $1.createdAt }
    }

    public static func save(
        _ record: DrivePublicLinkRecord,
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        var existing = load(for: accountDID, userDefaults: userDefaults)
        existing.removeAll { $0.spaceURI == record.spaceURI }
        existing.insert(record, at: 0)
        if let encoded = try? JSONEncoder().encode(existing) {
            userDefaults.set(encoded, forKey: storageKey(for: accountDID))
        }
    }

    public static func remove(
        spaceURI: String,
        for accountDID: String,
        userDefaults: UserDefaults = .standard
    ) {
        var existing = load(for: accountDID, userDefaults: userDefaults)
        existing.removeAll { $0.spaceURI == spaceURI }
        if let encoded = try? JSONEncoder().encode(existing) {
            userDefaults.set(encoded, forKey: storageKey(for: accountDID))
        }
    }
}

// MARK: - Publishing, Revocation & Automatic Expiration Cleanup

struct DrivePublicLinkService: Sendable {
    let account: AccountStore.Account
    let userDefaults: UserDefaults

    init(account: AccountStore.Account, userDefaults: UserDefaults = .standard) {
        self.account = account
        self.userDefaults = userDefaults
    }

    private func checkAccount() async throws {
        try Task.checkCancellation()
        let (did, _, _) = await account.client.getActiveAccountInfo()
        guard did == account.id else { throw DriveError.accountChanged }
    }

    /// Encrypts the selected files and metadata locally with a fresh random CEK,
    /// uploads only encrypted blocks and an authenticated manifest to a dedicated
    /// `blue.catbird.drive.link` public-read Space, and returns the generated share link record.
    func createLink(
        selection: Set<UUID>,
        catalog: DriveCatalog,
        from source: any DriveStorage,
        password: String?,
        expiration: DrivePublicLinkExpiration,
        now: Date = Date(),
        progress: @escaping DriveProgress = { _, _ in }
    ) async throws -> DrivePublicLinkRecord {
        try await checkAccount()
        if let password, password.isEmpty {
            throw DrivePublicLinkError.emptyPassword
        }

        let subset = try catalog.projection(of: selection)
        let activeItems = subset.items.values.filter { $0.trashedAt == nil }
        guard !activeItems.isEmpty else { throw DriveError.noSelection }

        let skey = UUID().uuidString.lowercased()
        let createInput = try SpaceDetailModel.makeCreateSpaceInput(
            spaceType: SpaceDriveStorage.publicLinkType,
            skey: skey,
            policy: .publicRead
        )
        let (createStatus, createOutput) = try await account.client.com.atproto.space.createSpace(input: createInput)
        guard (200...299).contains(createStatus),
              let ref = createOutput?.space,
              ref.spaceDID == account.id,
              ref.spaceType == SpaceDriveStorage.publicLinkType,
              ref.skey == skey
        else {
            throw DrivePublicLinkError.policyViolation
        }

        // Verify the PDS applied publicRead: true, publicWrite: false before uploading anything.
        let (getStatus, getOutput) = try await account.client.com.atproto.space.getSpace(input: .init(space: ref))
        guard (200...299).contains(getStatus), let getOutput, getOutput.space == ref else {
            throw DrivePublicLinkError.policyViolation
        }
        let policySummary = SpaceDetailModel.summarizePolicy(getOutput.policy)
        guard case .memberList(true, false, _, _, _) = policySummary else {
            throw DrivePublicLinkError.policyViolation
        }

        let spaceURI = ref.uriString()
        let contentKey = DrivePublicLinkCrypto.generateContentKey()
        let (_, blockKey) = try DrivePublicLinkCrypto.deriveSubkeys(contentKey: contentKey, spaceURI: spaceURI)

        let totalBytes = subset.byteCount
        var completedBytes: Int64 = 0
        progress(0, totalBytes)

        let did = try DID(didString: account.id)
        let blockCollection = try NSID(nsidString: DrivePublicLinkCrypto.blockCollection)
        let manifestCollection = try NSID(nsidString: DrivePublicLinkCrypto.manifestCollection)

        // Build relative paths and encrypt + upload blocks for every file in the snapshot.
        let itemsByID = subset.items
        func relativePath(for item: DriveItem) -> String {
            var components = [item.name]
            var currentParent = item.parent
            var guardCount = 0
            while let pid = currentParent, let parent = itemsByID[pid], guardCount < DriveFormat.maximumDepth {
                components.append(parent.name)
                currentParent = parent.parent
                guardCount += 1
            }
            return components.reversed().joined(separator: "/")
        }

        let sortedItems = activeItems.sorted { relativePath(for: $0).localizedStandardCompare(relativePath(for: $1)) == .orderedAscending }
        var manifestItems: [DrivePublicLinkManifestItem] = []
        manifestItems.reserveCapacity(sortedItems.count)
        var uploadedRKeys: Set<String> = []
        var blockCounter = 0

        for item in sortedItems {
            try Task.checkCancellation()
            let path = relativePath(for: item)
            let modifiedISO = DrivePublicLinkCrypto.formatISO8601(item.modified)
            if item.isFolder {
                manifestItems.append(DrivePublicLinkManifestItem(
                    id: item.id.uuidString,
                    name: item.name,
                    path: path,
                    isFolder: true,
                    size: 0,
                    modifiedAt: modifiedISO,
                    mimeType: nil,
                    blocks: []
                ))
                continue
            }

            guard let version = item.current else { continue }
            let parts = try await source.parts(of: version)
            var manifestBlocks: [DrivePublicLinkManifestBlock] = []
            manifestBlocks.reserveCapacity(parts.count)

            for part in parts {
                try Task.checkCancellation()
                let plaintext = try await source.verified(part)
                let plainSHA = DrivePublicLinkCrypto.sha256Hex(plaintext)
                let rkey = DrivePublicLinkCrypto.opaqueBlockRecordKey(
                    blockKey: blockKey,
                    index: blockCounter,
                    plainSHA256: plainSHA
                )
                blockCounter += 1

                if uploadedRKeys.insert(rkey).inserted {
                    let sealed = try DrivePublicLinkCrypto.sealBlock(
                        plaintext,
                        blockKey: blockKey,
                        spaceURI: spaceURI,
                        rkey: rkey
                    )
                    let record = ATProtocolUnknown(data: .object([
                        "$type": .string(DrivePublicLinkCrypto.blockCollection),
                        "version": .integer(DrivePublicLinkCrypto.protocolVersion),
                        "data": .bytes(Bytes(data: sealed)),
                    ]))
                    try await checkAccount()
                    let input = try ComAtprotoSpaceCreateRecord.Input(
                        space: ref,
                        repo: did,
                        collection: blockCollection,
                        rkey: RecordKey(keyString: rkey),
                        validate: false,
                        record: record
                    )
                    let (status, _) = try await account.client.com.atproto.space.createRecord(input: input)
                    guard (200...299).contains(status) else {
                        throw DriveError.invalidData
                    }
                }

                completedBytes += Int64(plaintext.count)
                progress(completedBytes, totalBytes)
                manifestBlocks.append(DrivePublicLinkManifestBlock(
                    rkey: rkey,
                    size: plaintext.count,
                    sha256: plainSHA
                ))
            }

            let mimeType = UTType(filenameExtension: item.fileExtension)?.preferredMIMEType
            manifestItems.append(DrivePublicLinkManifestItem(
                id: item.id.uuidString,
                name: item.name,
                path: path,
                isFolder: false,
                size: version.size,
                modifiedAt: modifiedISO,
                mimeType: mimeType,
                blocks: manifestBlocks
            ))
        }

        let summary = DriveShareSummary(catalog: subset, fallbackKey: skey, createdAt: now)
        let expiresAtDate = expiration.expirationDate(from: now)
        let createdISO = DrivePublicLinkCrypto.formatISO8601(now)
        let expiresISO = expiresAtDate.map(DrivePublicLinkCrypto.formatISO8601)

        let manifest = DrivePublicLinkManifest(
            version: DrivePublicLinkCrypto.protocolVersion,
            title: summary.title,
            createdAt: createdISO,
            expiresAt: expiresISO,
            totalBytes: totalBytes,
            items: manifestItems
        )

        let isPasswordProtected = password != nil
        let envelope = try DrivePublicLinkCrypto.sealManifest(
            manifest,
            contentKey: contentKey,
            spaceURI: spaceURI,
            passwordProtected: isPasswordProtected
        )

        var manifestFields: [String: ATProtoData] = [
            "$type": .string(DrivePublicLinkCrypto.manifestCollection),
            "version": .integer(envelope.version),
            "createdAt": .string(envelope.createdAt),
            "passwordProtected": .bool(envelope.passwordProtected),
            "ciphertext": .bytes(Bytes(data: envelope.ciphertext)),
        ]
        if let expiresISO {
            manifestFields["expiresAt"] = .string(expiresISO)
        }
        let manifestRecord = ATProtocolUnknown(data: .object(manifestFields))

        try await checkAccount()
        let manifestInput = try ComAtprotoSpaceCreateRecord.Input(
            space: ref,
            repo: did,
            collection: manifestCollection,
            rkey: RecordKey(keyString: DrivePublicLinkCrypto.manifestRecordKey),
            validate: false,
            record: manifestRecord
        )
        let (manifestStatus, _) = try await account.client.com.atproto.space.createRecord(input: manifestInput)
        guard (200...299).contains(manifestStatus) else {
            throw DriveError.invalidData
        }

        let keyMaterial: DrivePublicLinkPayload.KeyMaterial
        if let password {
            let wrapped = try DrivePublicLinkCrypto.wrapContentKey(
                contentKey,
                password: password,
                spaceURI: spaceURI
            )
            keyMaterial = .passwordWrapped(wrapped)
        } else {
            keyMaterial = .direct(contentKey)
        }

        let payload = DrivePublicLinkPayload(spaceRef: ref, keyMaterial: keyMaterial)
        guard let url = DrivePublicLinkURL.webURL(for: payload) else {
            throw DrivePublicLinkError.invalidLink
        }

        let record = DrivePublicLinkRecord(
            spaceURI: spaceURI,
            skey: skey,
            title: summary.title,
            itemCount: activeItems.count,
            totalBytes: totalBytes,
            createdAt: now,
            expiresAt: expiresAtDate,
            passwordProtected: isPasswordProtected,
            shareURL: url.absoluteString
        )
        DrivePublicLinkStore.save(record, for: account.id, userDefaults: userDefaults)
        progress(totalBytes, totalBytes)
        return record
    }

    /// Immediately revokes a share link by deleting its backing `blue.catbird.drive.link` Space on the PDS.
    /// Strictly refuses personal Drive Spaces, member-list shares, and foreign Spaces.
    func revokeLink(spaceRef: SpaceRef) async throws {
        try await checkAccount()
        try await Self.revokeLink(ref: spaceRef, owner: account.id) { input in
            try await checkAccount()
            return try await account.client.com.atproto.space.deleteSpace(input: input)
        }
        DrivePublicLinkStore.remove(spaceURI: spaceRef.uriString(), for: account.id, userDefaults: userDefaults)
    }

    static func revokeLink(
        ref: SpaceRef,
        owner: String,
        delete: @Sendable (ComAtprotoSpaceDeleteSpace.Input) async throws -> Int
    ) async throws {
        guard ref.spaceDID == owner, ref.spaceType == SpaceDriveStorage.publicLinkType else {
            throw DriveError.readOnly
        }
        try Task.checkCancellation()
        let status = try await delete(.init(space: ref))
        // Treat 404 as already deleted on the PDS.
        guard (200...299).contains(status) || status == 404 else {
            throw ATProtoXRPCError(
                error: "DeleteSpaceFailed",
                message: "Failed with HTTP \(status)",
                statusCode: status
            )
        }
    }

    /// Cleans up any expired `blue.catbird.drive.link` Spaces owned by this account.
    /// Called on app launch and periodically while ATProtoDrive is running.
    @discardableResult
    func cleanupExpiredLinks(now: Date = Date()) async -> Int {
        let localRecords = DrivePublicLinkStore.load(for: account.id, userDefaults: userDefaults)
        let expiredLocal = localRecords.filter { $0.isExpired(at: now) }
        var deletedCount = 0

        for record in expiredLocal {
            guard let ref = try? SpaceRef(uriString: record.spaceURI) else {
                DrivePublicLinkStore.remove(spaceURI: record.spaceURI, for: account.id, userDefaults: userDefaults)
                continue
            }
            do {
                try await revokeLink(spaceRef: ref)
                deletedCount += 1
            } catch {
                // Keep in local store so next launch retries deletion on the PDS.
            }
        }
        return deletedCount
    }

    /// Pure testable helper for expiration cleanup without requiring a live `AccountStore.Account`.
    @discardableResult
    static func cleanupExpiredLinks(
        for accountDID: String,
        now: Date = Date(),
        userDefaults: UserDefaults = .standard,
        delete: @Sendable (ComAtprotoSpaceDeleteSpace.Input) async throws -> Int
    ) async -> Int {
        let expired = DrivePublicLinkStore.load(for: accountDID, userDefaults: userDefaults)
            .filter { $0.isExpired(at: now) }
        var deleted = 0
        for record in expired {
            guard let ref = try? SpaceRef(uriString: record.spaceURI) else { continue }
            do {
                try await revokeLink(ref: ref, owner: accountDID, delete: delete)
                DrivePublicLinkStore.remove(spaceURI: record.spaceURI, for: accountDID, userDefaults: userDefaults)
                deleted += 1
            } catch {
                // Retry on next cleanup cycle.
            }
        }
        return deleted
    }
}

// MARK: - Unauthenticated Public-Read Link Client (Works Without an ATProto Account)

public struct DrivePublicLinkClient: Sendable {
    public typealias ResolvePDS = @Sendable (_ did: String) async throws -> URL
    public typealias FetchData = @Sendable (_ url: URL) async throws -> (Data, Int)

    private let resolvePDS: ResolvePDS
    private let fetchData: FetchData

    public init(
        resolvePDS: ResolvePDS? = nil,
        fetchData: FetchData? = nil
    ) {
        self.resolvePDS = resolvePDS ?? { did in
            let identity = try await DIDDocumentPDSResolver.shared.resolvePDS(for: did)
            return identity.pdsURL
        }
        self.fetchData = fetchData ?? { url in
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (data, status)
        }
    }

    public func fetchEnvelope(for payload: DrivePublicLinkPayload) async throws -> (pdsURL: URL, envelope: DrivePublicLinkEnvelope) {
        let pdsURL: URL
        if let override = payload.pdsOverride {
            pdsURL = override
        } else {
            pdsURL = try await resolvePDS(payload.spaceRef.spaceDID)
        }

        let recordURL = try buildGetRecordURL(
            pdsURL: pdsURL,
            spaceRef: payload.spaceRef,
            collection: DrivePublicLinkCrypto.manifestCollection,
            rkey: DrivePublicLinkCrypto.manifestRecordKey
        )
        let (data, status) = try await fetchData(recordURL)
        if status == 401 || status == 403 || status == 404 || status == 410 {
            throw DrivePublicLinkError.unavailable
        }
        guard (200...299).contains(status) else {
            throw DrivePublicLinkError.unavailable
        }
        let envelope = try parseManifestEnvelopeJSON(data)
        return (pdsURL, envelope)
    }

    public func decryptManifest(
        envelope: DrivePublicLinkEnvelope,
        payload: DrivePublicLinkPayload,
        password: String?,
        now: Date = Date()
    ) throws -> (contentKey: Data, manifest: DrivePublicLinkManifest) {
        if let expDate = envelope.expirationDate, now >= expDate {
            throw DrivePublicLinkError.expired(expDate)
        }
        let contentKey: Data
        switch payload.keyMaterial {
        case .direct(let key):
            contentKey = key
        case .passwordWrapped(let wrapped):
            guard let password, !password.isEmpty else {
                throw DrivePublicLinkError.passwordRequired
            }
            contentKey = try DrivePublicLinkCrypto.unwrapContentKey(
                wrapped,
                password: password,
                spaceURI: payload.spaceURI
            )
        }
        let manifest = try DrivePublicLinkCrypto.openManifest(
            envelope,
            contentKey: contentKey,
            spaceURI: payload.spaceURI,
            now: now
        )
        return (contentKey, manifest)
    }

    public func downloadItem(
        _ item: DrivePublicLinkManifestItem,
        pdsURL: URL,
        payload: DrivePublicLinkPayload,
        contentKey: Data
    ) async throws -> Data {
        guard !item.isFolder else { return Data() }
        let (_, blockKey) = try DrivePublicLinkCrypto.deriveSubkeys(contentKey: contentKey, spaceURI: payload.spaceURI)
        var assembled = Data()
        assembled.reserveCapacity(Int(min(item.size, Int64(Int.max))))

        for block in item.blocks {
            try Task.checkCancellation()
            let url = try buildGetRecordURL(
                pdsURL: pdsURL,
                spaceRef: payload.spaceRef,
                collection: DrivePublicLinkCrypto.blockCollection,
                rkey: block.rkey
            )
            let (data, status) = try await fetchData(url)
            if status == 401 || status == 403 || status == 404 || status == 410 {
                throw DrivePublicLinkError.unavailable
            }
            guard (200...299).contains(status) else {
                throw DrivePublicLinkError.corruptedContent
            }
            let combined = try parseBlockDataJSON(data)
            let decrypted = try DrivePublicLinkCrypto.openBlock(
                combined,
                blockKey: blockKey,
                spaceURI: payload.spaceURI,
                rkey: block.rkey,
                expectedSize: block.size,
                expectedSHA256: block.sha256
            )
            assembled.append(decrypted)
        }
        return assembled
    }

    private func buildGetRecordURL(
        pdsURL: URL,
        spaceRef: SpaceRef,
        collection: String,
        rkey: String
    ) throws -> URL {
        let base = pdsURL.appendingPathComponent("xrpc/com.atproto.space.getRecord")
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw DrivePublicLinkError.invalidLink
        }
        components.queryItems = [
            URLQueryItem(name: "space", value: spaceRef.uriString()),
            URLQueryItem(name: "repo", value: spaceRef.spaceDID),
            URLQueryItem(name: "collection", value: collection),
            URLQueryItem(name: "rkey", value: rkey),
        ]
        guard let url = components.url else {
            throw DrivePublicLinkError.invalidLink
        }
        return url
    }

    private func parseManifestEnvelopeJSON(_ data: Data) throws -> DrivePublicLinkEnvelope {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["value"] as? [String: Any],
              let type = value["$type"] as? String,
              type == DrivePublicLinkCrypto.manifestCollection,
              let version = value["version"] as? Int,
              let createdAt = value["createdAt"] as? String,
              let ciphertext = extractBytes(value["ciphertext"])
        else {
            throw DrivePublicLinkError.corruptedContent
        }
        let expiresAt = value["expiresAt"] as? String
        let passwordProtected = value["passwordProtected"] as? Bool ?? false
        return DrivePublicLinkEnvelope(
            version: version,
            createdAt: createdAt,
            expiresAt: expiresAt,
            passwordProtected: passwordProtected,
            ciphertext: ciphertext
        )
    }

    private func parseBlockDataJSON(_ data: Data) throws -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = root["value"] as? [String: Any],
              let type = value["$type"] as? String,
              type == DrivePublicLinkCrypto.blockCollection,
              let bytes = extractBytes(value["data"])
        else {
            throw DrivePublicLinkError.corruptedContent
        }
        return bytes
    }

    private func extractBytes(_ raw: Any?) -> Data? {
        if let dict = raw as? [String: Any], let b64 = dict["$bytes"] as? String {
            return Data(base64Encoded: b64)
        }
        if let b64 = raw as? String {
            return Data(base64Encoded: b64)
        }
        return nil
    }
}
