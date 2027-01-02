import Crypto
import Foundation
import HTTPTypes
import PetrelCrypto
import SwanCore
@testable import SwanOAuth
import SwanSQLite
import SwanSpaces
import SwanStorage

struct SwanSimpleSpaceTokenMaterial: Sendable {
    let token: String
    let key: P256.Signing.PrivateKey
    let jwk: OAuthJSONWebKey
}

struct SwanSimpleSpaceFixture: Sendable {
    static let alice = "did:plc:abcdefghijklmnopqrstuvwx"
    static let bob = "did:plc:bcdefghijklmnopqrstuvwxy"
    static let defaultPublicURL = URL(string: "https://swan.example")!
    static let defaultProtocolProfileName = "permissioned-data-0016-2026-11-12.json"

    let root: URL
    let publicURL: URL
    let control: SQLiteControlDatabase
    let directory: SQLitePreMigratedAccountDirectory
    let runtime: SwanOAuthRuntime
    let alice: SwanSimpleSpaceTokenMaterial
    let bob: SwanSimpleSpaceTokenMaterial

    static func swanPackageRoot() -> URL {
        if let override = ProcessInfo.processInfo.environment["ATD_SWAN_ROOT"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(filePath: override)
        }
        // Integration/Swan/Tests/DriveSwanTests/SwanTestSupport.swift -> sibling ../Swan checkout
        return URL(filePath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Swan")
    }

    static func loadProtocolProfile(
        named name: String = defaultProtocolProfileName
    ) throws -> ProtocolProfile {
        try ProtocolProfile.load(from: swanPackageRoot().appending(path: "Profiles/\(name)"))
    }

    static func make(
        prefix: String = "SwanSimpleSpaceFixture",
        publicURL: URL = defaultPublicURL
    ) async throws -> SwanSimpleSpaceFixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "\(prefix)-\(UUID().uuidString)")
        let control = try await SQLiteControlDatabase(dataDirectory: root)
        do {
            _ = try await control.createAccount(registration(did: alice, handle: "alice.example.com"))
            _ = try await control.createAccount(registration(did: bob, handle: "bob.example.com"))
            for did in [alice, bob] {
                let database = try await SQLiteAccountDatabase(dataDirectory: root, did: did)
                try await database.close()
            }
            let directory = try await SQLitePreMigratedAccountDirectory.bootstrap(
                dataDirectory: root,
                controlStore: control,
                publicIdentityVerifier: nil
            )
            let runtime = try SwanOAuthRuntime(controlStore: control, serverKey: Data(repeating: 0x5A, count: 32))
            let fullSpaceScopes: Set<String> = [
                "atproto",
                "space:*?authority=*&skey=*&action=read_self",
                "space:*?authority=*&skey=*&manage=create",
                "space:*?authority=*&skey=*&manage=update",
                "space:*?authority=*&skey=*&manage=delete",
            ]
            let aliceToken = try await issueToken(runtime, subject: alice, scopes: fullSpaceScopes, publicURL: publicURL)
            let bobToken = try await issueToken(runtime, subject: bob, scopes: fullSpaceScopes, publicURL: publicURL)
            return SwanSimpleSpaceFixture(
                root: root,
                publicURL: publicURL,
                control: control,
                directory: directory,
                runtime: runtime,
                alice: aliceToken,
                bob: bobToken
            )
        } catch {
            try? await control.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    static func issueToken(
        _ runtime: SwanOAuthRuntime,
        subject: String,
        scopes: Set<String>,
        publicURL: URL = defaultPublicURL
    ) async throws -> SwanSimpleSpaceTokenMaterial {
        let key = P256.Signing.PrivateKey()
        let jwk = try makeJWK(key)
        let now = Date()
        let session = try OAuthValidatedSession(
            issuer: publicURL.absoluteString,
            client: OAuthResolvedClientMetadata(
                metadata: try OAuthClientMetadata(
                    clientID: URL(string: "https://client.example/metadata")!,
                    redirectURIs: [URL(string: "https://client.example/callback")!],
                    grantTypes: ["authorization_code", "refresh_token"],
                    responseTypes: ["code"],
                    scopes: scopes.union(["atproto"]),
                    dpopBoundAccessTokens: true
                ),
                keySet: nil
            ),
            redirectURI: URL(string: "https://client.example/callback")!,
            scopes: scopes,
            dpopProof: OAuthValidatedDPoPProof(
                keyThumbprint: jwk.thumbprint(),
                jwtID: "simple-space-\(UUID().uuidString)",
                issuedAt: now
            ),
            now: now
        )
        let tokens = try await runtime.tokenService.issue(subject: subject, session: session, now: now)
        return SwanSimpleSpaceTokenMaterial(token: tokens.accessToken, key: key, jwk: jwk)
    }

    func issueToken(
        subject: String,
        scopes: Set<String>
    ) async throws -> SwanSimpleSpaceTokenMaterial {
        try await Self.issueToken(runtime, subject: subject, scopes: scopes, publicURL: publicURL)
    }

    func signedHeaders(
        _ token: SwanSimpleSpaceTokenMaterial,
        path: String,
        jti: String,
        method: String
    ) throws -> HTTPFields {
        struct Header: Encodable {
            let alg = "ES256"
            let typ = OAuthDPoPProofValidator.proofType
            let jwk: OAuthJSONWebKey
        }
        struct Claims: Encodable {
            let jti: String
            let iat: Int64
            let htm: String
            let htu: String
            let nonce: String
            let ath: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = try encoder.encode(Header(jwk: token.jwk)).swanTestBase64URLEncodedString()
        let claims = try encoder.encode(
            Claims(
                jti: jti,
                iat: Int64(Date().timeIntervalSince1970),
                htm: method,
                htu: "\(publicURL.absoluteString)\(path)",
                nonce: runtime.dpopNonceService.issue(),
                ath: Data(SHA256.hash(data: Data(token.token.utf8))).swanTestBase64URLEncodedString()
            )
        ).swanTestBase64URLEncodedString()
        let input = "\(header).\(claims)"
        let signature = try P256WireSignature.sign(Data(input.utf8), using: token.key).swanTestBase64URLEncodedString()
        var headers = HTTPFields()
        headers[.authorization] = "DPoP \(token.token)"
        headers[HTTPField.Name("DPoP")!] = "\(input).\(signature)"
        return headers
    }

    static func withJSON(_ headers: HTTPFields) -> HTTPFields {
        var value = headers
        value[.contentType] = "application/json"
        return value
    }

    func close() async throws {
        try await directory.close()
        try await control.close()
    }

    private static func registration(did: String, handle: String) throws -> AccountControlRegistration {
        try AccountControlRegistration(
            did: did,
            canonicalHandle: handle,
            passwordVerifier: "$argon2id$v=19$m=65536,t=2,p=1$abcdefghijklmnopqrstuv$abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQ",
            signingKey: try .init(purpose: .signing, generation: 1),
            rotationKey: try .init(purpose: .rotation, generation: 1),
            createdAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
    }

    private static func makeJWK(_ key: P256.Signing.PrivateKey) throws -> OAuthJSONWebKey {
        let value = key.publicKey.x963Representation
        return try OAuthJSONWebKey(
            x: Data(value[1 ..< 33]).swanTestBase64URLEncodedString(),
            y: Data(value[33 ..< 65]).swanTestBase64URLEncodedString()
        )
    }
}

struct November12MACProvider: SpaceRepositoryCommitSigner {
    static var key: P256.KeyAgreement.PrivateKey {
        get throws {
            try P256.KeyAgreement.PrivateKey(
                rawRepresentation: Data(repeating: 0x51, count: 32)
            )
        }
    }

    static var publicKey: String {
        get throws {
            try P256DIDKey(
                publicKey: P256.Signing.PublicKey(
                    x963Representation: key.publicKey.x963Representation
                )
            ).value
        }
    }

    func sharedSecret(author: String, keyID: String) async throws -> Data {
        try SpaceMACKeyAgreement.receive(authorPrivateKey: Self.key, keyID: keyID)
    }
}

struct StaticSigningKeyResolver: SpaceCredentialSigningKeyResolver {
    let authority: String
    let key: P256.Signing.PrivateKey

    func signingKey(
        for authority: String
    ) async throws -> SpaceCredentialAuthoritySigningKey? {
        guard authority == self.authority else { return nil }
        return SpaceCredentialAuthoritySigningKey(
            authority: authority,
            privateKey: key
        )
    }
}

/// Fixed test-only holder key for Space credential HTTP message signatures.
enum SpaceCredentialSignatureTestSupport {
    static var key: P256.Signing.PrivateKey {
        get throws { try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x3C, count: 32)) }
    }

    static var keyID: String {
        get throws { SpaceHTTPSignature.keyID(for: try key) }
    }

    static func headers(
        token: String,
        audience: String,
        key: P256.Signing.PrivateKey? = nil
    ) throws -> HTTPFields {
        let signed = try SpaceHTTPSignature.sign(
            authorization: "Atproto-Space-Credential \(token)",
            audience: audience,
            key: key ?? self.key
        )
        var headers = HTTPFields()
        headers[.authorization] = signed.authorization
        headers[HTTPField.Name(SpaceHTTPSignature.audienceFieldName)!] = audience
        headers[HTTPField.Name(SpaceHTTPSignature.signatureInputFieldName)!] = signed.signatureInput
        headers[HTTPField.Name(SpaceHTTPSignature.signatureFieldName)!] = signed.signature
        return headers
    }

    static func headers(token: String, uri: String) throws -> HTTPFields {
        try headers(token: token, audience: audience(forURI: uri))
    }

    static func audience(forURI uri: String) throws -> String {
        let items = URLComponents(string: uri)?.queryItems ?? []
        if let repo = items.first(where: { $0.name == "repo" })?.value { return repo }
        guard let space = items.first(where: { $0.name == "space" })?.value else {
            throw SpaceCredentialSignatureTestSupportError.noAudience
        }
        return try SpaceURI(space).authority
    }

    static func exchangeHeaders() -> HTTPFields {
        var headers = HTTPFields()
        headers[.contentType] = "application/json"
        return headers
    }
}

enum SpaceCredentialSignatureTestSupportError: Error, Sendable {
    case noAudience
}

private extension Data {
    func swanTestBase64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
