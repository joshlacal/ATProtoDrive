import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("Zero-knowledge public-read Space links")
struct DrivePublicLinkTests {
    static let ownerDID = "did:plc:abcdefghijklmnopqrstuvwx"
    static let otherDID = "did:plc:bcdefghijklmnopqrstuvwxy"
    static let sampleSKey = "8c9d0e1f-2a3b-4c5d-6e7f-8a9b0c1d2e3f"

    private func makeRef(did: String = ownerDID, type: String = SpaceDriveStorage.publicLinkType, skey: String = sampleSKey) throws -> SpaceRef {
        try SpaceRef(spaceDID: did, spaceType: type, skey: skey)
    }

    // MARK: - Policy Guardrails

    @Test("makeCreateSpaceInput maps publicRead to publicRead: true and publicWrite: false")
    func createSpaceInputPublicReadPolicy() throws {
        let input = try SpaceDetailModel.makeCreateSpaceInput(
            spaceType: SpaceDriveStorage.publicLinkType,
            skey: Self.sampleSKey,
            policy: .publicRead
        )
        #expect(input.spaceType.description == SpaceDriveStorage.publicLinkType)
        guard case let .comAtprotoMemberspacePolicy(policy) = input.policy else {
            Issue.record("Expected memberspace policy for publicRead")
            return
        }
        #expect(policy.publicRead == true)
        #expect(policy.publicWrite == false)
    }

    @Test("SpaceDriveStorage keeps strict publicRead: false for personal and outgoing shares, while allowing publicRead: true only for publicLink")
    func policyGuardrails() async throws {
        func makeStorage(access: SpaceDriveStorage.Access, summary: SpacePolicySummary) -> SpaceDriveStorage {
            let wire = SpaceDriveStorage.Transport(
                policy: { summary },
                latest: { nil },
                read: { _, _ in throw DriveError.missing },
                create: { _, _, _ in }
            )
            return SpaceDriveStorage(access: access, wire: wire)
        }

        let publicReadOnly: SpacePolicySummary = .memberList(
            publicRead: true,
            publicWrite: false,
            allowedApps: [],
            publishPolicy: false,
            publishMembers: false
        )
        let publicReadWrite: SpacePolicySummary = .memberList(
            publicRead: true,
            publicWrite: true,
            allowedApps: [],
            publishPolicy: false,
            publishMembers: false
        )
        let privateMemberList: SpacePolicySummary = .memberList(
            publicRead: false,
            publicWrite: false,
            allowedApps: [],
            publishPolicy: false,
            publishMembers: false
        )

        // Personal and outgoing member-list Spaces must still reject publicRead: true.
        await #expect(throws: DriveError.wrongPolicy) {
            try await makeStorage(access: .personal, summary: publicReadOnly).checkPolicy()
        }
        await #expect(throws: DriveError.wrongPolicy) {
            try await makeStorage(access: .outgoing, summary: publicReadOnly).checkPolicy()
        }

        // Dedicated publicLink access allows publicRead: true && publicWrite: false only.
        try await makeStorage(access: .publicLink, summary: publicReadOnly).checkPolicy()
        await #expect(throws: DriveError.wrongPolicy) {
            try await makeStorage(access: .publicLink, summary: publicReadWrite).checkPolicy()
        }
        await #expect(throws: DriveError.wrongPolicy) {
            try await makeStorage(access: .publicLink, summary: privateMemberList).checkPolicy()
        }
    }

    // MARK: - Cryptography & Expiration

    @Test("Manifest and block encryption round-trips, hides plaintext, and binds expiresAt via AAD")
    func cryptoRoundTripAndExpiration() throws {
        let ref = try makeRef()
        let spaceURI = ref.uriString()
        let cek = DrivePublicLinkCrypto.generateContentKey()
        let (_, blockKey) = try DrivePublicLinkCrypto.deriveSubkeys(contentKey: cek, spaceURI: spaceURI)

        let fileBytes = Data("Secret Q4 Architecture Review PDF bytes".utf8)
        let plainHash = DrivePublicLinkCrypto.sha256Hex(fileBytes)
        let rkey = DrivePublicLinkCrypto.opaqueBlockRecordKey(blockKey: blockKey, index: 0, plainSHA256: plainHash)
        #expect(rkey.count == 32)
        #expect(rkey != String(plainHash.prefix(32)))

        let sealedBlock = try DrivePublicLinkCrypto.sealBlock(fileBytes, blockKey: blockKey, spaceURI: spaceURI, rkey: rkey)
        #expect(String(data: sealedBlock, encoding: .utf8)?.contains("Architecture") != true)

        let openedBlock = try DrivePublicLinkCrypto.openBlock(
            sealedBlock,
            blockKey: blockKey,
            spaceURI: spaceURI,
            rkey: rkey,
            expectedSize: fileBytes.count,
            expectedSHA256: plainHash
        )
        #expect(openedBlock == fileBytes)

        let created = Date(timeIntervalSince1970: 1_798_675_200) // 2026-12-31T00:00:00Z
        let expires = created.addingTimeInterval(7 * 24 * 60 * 60)
        let manifest = DrivePublicLinkManifest(
            title: "Q4 Architecture Review.pdf",
            createdAt: DrivePublicLinkCrypto.formatISO8601(created),
            expiresAt: DrivePublicLinkCrypto.formatISO8601(expires),
            totalBytes: Int64(fileBytes.count),
            items: [
                DrivePublicLinkManifestItem(
                    id: UUID().uuidString,
                    name: "Q4 Architecture Review.pdf",
                    path: "Q4 Architecture Review.pdf",
                    isFolder: false,
                    size: Int64(fileBytes.count),
                    modifiedAt: DrivePublicLinkCrypto.formatISO8601(created),
                    mimeType: "application/pdf",
                    blocks: [DrivePublicLinkManifestBlock(rkey: rkey, size: fileBytes.count, sha256: plainHash)]
                ),
            ]
        )

        let envelope = try DrivePublicLinkCrypto.sealManifest(
            manifest,
            contentKey: cek,
            spaceURI: spaceURI,
            passwordProtected: true
        )
        #expect(String(data: envelope.ciphertext, encoding: .utf8)?.contains("Q4 Architecture Review") != true)

        let decrypted = try DrivePublicLinkCrypto.openManifest(
            envelope,
            contentKey: cek,
            spaceURI: spaceURI,
            now: created.addingTimeInterval(3600)
        )
        #expect(decrypted == manifest)

        // Expired link must refuse to open.
        #expect(throws: DrivePublicLinkError.expired(expires)) {
            try DrivePublicLinkCrypto.openManifest(
                envelope,
                contentKey: cek,
                spaceURI: spaceURI,
                now: expires.addingTimeInterval(60)
            )
        }

        // Tampering with expiresAt on the PDS must fail AAD authentication.
        let tamperedEnvelope = DrivePublicLinkEnvelope(
            version: envelope.version,
            createdAt: envelope.createdAt,
            expiresAt: DrivePublicLinkCrypto.formatISO8601(expires.addingTimeInterval(365 * 24 * 60 * 60)),
            passwordProtected: envelope.passwordProtected,
            ciphertext: envelope.ciphertext
        )
        #expect(throws: DrivePublicLinkError.corruptedContent) {
            try DrivePublicLinkCrypto.openManifest(
                tamperedEnvelope,
                contentKey: cek,
                spaceURI: spaceURI,
                now: created.addingTimeInterval(3600)
            )
        }
    }

    @Test("Password wrapping succeeds with correct password and rejects wrong password")
    func passwordWrapping() throws {
        let ref = try makeRef()
        let spaceURI = ref.uriString()
        let cek = DrivePublicLinkCrypto.generateContentKey()

        let wrapped = try DrivePublicLinkCrypto.wrapContentKey(
            cek,
            password: "k9#mP2xL!vQ8",
            spaceURI: spaceURI,
            iterations: 10_000
        )
        #expect(wrapped.count == 81)

        let unwrapped = try DrivePublicLinkCrypto.unwrapContentKey(
            wrapped,
            password: "k9#mP2xL!vQ8",
            spaceURI: spaceURI
        )
        #expect(unwrapped == cek)

        #expect(throws: DrivePublicLinkError.incorrectPassword) {
            try DrivePublicLinkCrypto.unwrapContentKey(
                wrapped,
                password: "wrong-password",
                spaceURI: spaceURI
            )
        }
    }

    // MARK: - URL Fragment Codec & Deep Link Routing

    @Test("Share link URLs keep decryption key strictly in fragment and parse both HTTPS and app schemes")
    func urlFragmentCodec() throws {
        let ref = try makeRef()
        let cek = DrivePublicLinkCrypto.generateContentKey()
        let payload = DrivePublicLinkPayload(spaceRef: ref, keyMaterial: .direct(cek))

        let webURL = try #require(DrivePublicLinkURL.webURL(for: payload))
        #expect(webURL.query == nil)
        #expect(webURL.fragment?.contains("k=") == true)
        #expect(DrivePublicLinkURL.parse(webURL) == payload)

        let appURL = try #require(DrivePublicLinkURL.appURL(for: payload))
        #expect(appURL.scheme == DriveOAuthConfiguration.callbackScheme)
        #expect(appURL.host == "link")
        #expect(appURL.query == nil)
        #expect(DrivePublicLinkURL.parse(appURL) == payload)
        #expect(DriveDeepLinkResolver.parsePublicShareLinkURL(appURL) == payload)

        // Never intercept OAuth callbacks or member-list share deep links.
        let oauthCallback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?code=abc&state=xyz"))
        #expect(DrivePublicLinkURL.parse(oauthCallback) == nil)
        let memberShare = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=at:space/\(Self.ownerDID)/blue.catbird.drive.share/abc"))
        #expect(DrivePublicLinkURL.parse(memberShare) == nil)
    }

    // MARK: - Revocation & Automatic Expiration Cleanup

    @Test("Revocation deletes owned publicLink Space on PDS and refuses personal or foreign Spaces")
    func revocationGuardrails() async throws {
        let linkRef = try makeRef()
        var deletedRef: SpaceRef?
        try await DrivePublicLinkService.revokeLink(ref: linkRef, owner: Self.ownerDID) { input in
            deletedRef = input.space
            return 200
        }
        #expect(deletedRef == linkRef)

        let personalRef = try makeRef(type: SpaceDriveStorage.personalType)
        await #expect(throws: DriveError.readOnly) {
            try await DrivePublicLinkService.revokeLink(ref: personalRef, owner: Self.ownerDID) { _ in 200 }
        }

        let foreignLinkRef = try makeRef(did: Self.otherDID)
        await #expect(throws: DriveError.readOnly) {
            try await DrivePublicLinkService.revokeLink(ref: foreignLinkRef, owner: Self.ownerDID) { _ in 200 }
        }
    }

    @Test("Automatic expiration cleanup deletes expired link Spaces and keeps active ones")
    func automaticExpirationCleanup() async throws {
        let suiteName = "DrivePublicLinkTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 1_798_761_600)
        let expiredRef = try makeRef(skey: "expired-link-1")
        let activeRef = try makeRef(skey: "active-link-2")

        DrivePublicLinkStore.save(
            DrivePublicLinkRecord(
                spaceURI: expiredRef.uriString(),
                skey: expiredRef.skey,
                title: "Old.pdf",
                itemCount: 1,
                totalBytes: 100,
                createdAt: now.addingTimeInterval(-48 * 3600),
                expiresAt: now.addingTimeInterval(-60),
                passwordProtected: false,
                shareURL: "https://share.atprotodrive.app/#s=..."
            ),
            for: Self.ownerDID,
            userDefaults: defaults
        )
        DrivePublicLinkStore.save(
            DrivePublicLinkRecord(
                spaceURI: activeRef.uriString(),
                skey: activeRef.skey,
                title: "Fresh.pdf",
                itemCount: 1,
                totalBytes: 200,
                createdAt: now.addingTimeInterval(-3600),
                expiresAt: now.addingTimeInterval(24 * 3600),
                passwordProtected: true,
                shareURL: "https://share.atprotodrive.app/#s=..."
            ),
            for: Self.ownerDID,
            userDefaults: defaults
        )

        var deletedURIs: [String] = []
        let count = await DrivePublicLinkService.cleanupExpiredLinks(
            for: Self.ownerDID,
            now: now,
            userDefaults: defaults
        ) { input in
            deletedURIs.append(input.space.uriString())
            return 200
        }

        #expect(count == 1)
        #expect(deletedURIs == [expiredRef.uriString()])

        let remaining = DrivePublicLinkStore.load(for: Self.ownerDID, userDefaults: defaults)
        #expect(remaining.count == 1)
        #expect(remaining.first?.spaceURI == activeRef.uriString())
    }
}
