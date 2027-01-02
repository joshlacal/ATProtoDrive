import CryptoKit
import Foundation
import Petrel
import Security

// MARK: - Mode 1 Shared Folder Constants & Roles

public enum DriveSharedFolder {
    public static let spaceType = "blue.catbird.drive.folder"
    public static let maxMembers = 100
    public static let maxEditors = 20
    public static let tombstoneRetentionDays = 7
    public static let tombstoneRetentionInterval: TimeInterval = Double(tombstoneRetentionDays) * 24 * 60 * 60
}

/// Role inside a Mode 1 encrypted shared folder.
/// In Mode 1, only the folder owner holds `.admin`; collaborators hold `.edit` or `.view`.
public enum DriveSharedRole: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case admin
    case edit
    case view

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .admin: "Owner (Admin)"
        case .edit: "Can Edit"
        case .view: "Can View"
        }
    }

    public var canWrite: Bool { self == .admin || self == .edit }
}

public struct DriveSharedMember: Codable, Hashable, Identifiable, Sendable {
    public let did: String
    public var handle: String?
    public var role: DriveSharedRole
    public let addedAt: Date

    public var id: String { did }

    public init(did: String, handle: String?, role: DriveSharedRole, addedAt: Date) {
        self.did = did
        self.handle = handle
        self.role = role
        self.addedAt = addedAt
    }
}

/// Records the last head sequence number accepted from a former editor so their prior work
/// remains valid while any subsequent writes from their repo are ignored.
public struct DriveFormerEditor: Codable, Hashable, Identifiable, Sendable {
    public let did: String
    public let lastAcceptedHead: Int
    public let removedAt: Date

    public var id: String { did }

    public init(did: String, lastAcceptedHead: Int, removedAt: Date) {
        self.did = did
        self.lastAcceptedHead = lastAcceptedHead
        self.removedAt = removedAt
    }
}

/// Signed, encrypted membership roster stored inside `blue.catbird.drive.folderKey/<n>`.
public struct DriveSharedMemberList: Codable, Equatable, Hashable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public var members: [DriveSharedMember]
    public var formerEditors: [DriveFormerEditor]

    public init(
        version: Int = Self.currentVersion,
        members: [DriveSharedMember],
        formerEditors: [DriveFormerEditor] = []
    ) throws {
        guard version == Self.currentVersion else { throw DriveError.invalidData }
        let uniqueDIDs = Set(members.map(\.did))
        guard uniqueDIDs.count == members.count,
              members.count >= 1,
              members.count <= DriveSharedFolder.maxMembers else {
            throw DriveError.invalidReaders
        }
        let editorCount = members.filter(\.role.canWrite).count
        guard editorCount <= DriveSharedFolder.maxEditors else {
            throw DriveError.tooManyEditors
        }
        self.version = version
        self.members = members.sorted { $0.did < $1.did }
        self.formerEditors = formerEditors.sorted { $0.did < $1.did }
    }

    public func role(for did: String) -> DriveSharedRole? {
        members.first { $0.did == did }?.role
    }

    public func formerEditor(for did: String) -> DriveFormerEditor? {
        formerEditors.first { $0.did == did }
    }

    /// Returns whether a head at `sequence` from `authorDID` is authorized by this member list.
    public func acceptsHead(from authorDID: String, sequence: Int) -> Bool {
        if let role = role(for: authorDID), role.canWrite {
            return true
        }
        if let former = formerEditor(for: authorDID) {
            return sequence <= former.lastAcceptedHead
        }
        return false
    }
}

// MARK: - My Drive Mount Metadata (`kind == .shared`)

/// Metadata attached to a `shared` item inside each participant's My Drive so every Mac
/// belonging to that user can mount the live shared folder in My Drive and Finder.
public struct DriveSharedMount: Codable, Hashable, Sendable {
    public let spaceURI: String
    public let ownerDID: String
    public var latestKeyVersion: Int
    public var role: DriveSharedRole
    public var memberCount: Int
    /// Always `true` for Mode 1 Labyrinth-encrypted shared folders.
    public let isEncrypted: Bool

    public init(
        spaceURI: String,
        ownerDID: String,
        latestKeyVersion: Int,
        role: DriveSharedRole,
        memberCount: Int,
        isEncrypted: Bool = true
    ) {
        self.spaceURI = spaceURI
        self.ownerDID = ownerDID
        self.latestKeyVersion = latestKeyVersion
        self.role = role
        self.memberCount = memberCount
        self.isEncrypted = isEncrypted
    }
}

// MARK: - Folder Key Record (`blue.catbird.drive.folderKey/<n>`)

/// Numbered folder key record stored in the owner's repo inside the shared folder Space.
/// Contains folder key `n` wrapped once per active member, the encrypted previous key `n-1`
/// (forming a backward chain), and the encrypted member list, all signed by the owner.
public struct DriveFolderKeyRecord: Codable, Equatable, Sendable {
    public static let collection = DriveV3Kind.folderKey.collection
    public static let currentFormatVersion = 3

    public let keyVersion: Int
    public let ownerDID: String
    public let wrappedKeys: [DriveWrappedFolderKey]
    /// Folder key `n-1` encrypted under folder key `n` (nil when `keyVersion == 1`).
    public let sealedPreviousKey: Data?
    /// `DriveSharedMemberList` JSON encrypted under folder key `n`.
    public let sealedMemberList: Data
    /// Ed25519 signature by `ownerDID`'s sharing signing key over the canonical record body.
    public let signature: Data

    public init(
        keyVersion: Int,
        ownerDID: String,
        wrappedKeys: [DriveWrappedFolderKey],
        sealedPreviousKey: Data?,
        sealedMemberList: Data,
        signature: Data
    ) {
        self.keyVersion = keyVersion
        self.ownerDID = ownerDID
        self.wrappedKeys = wrappedKeys
        self.sealedPreviousKey = sealedPreviousKey
        self.sealedMemberList = sealedMemberList
        self.signature = signature
    }

    public struct Opened: Equatable, Sendable {
        public let keyVersion: Int
        public let folderKey: Data
        public let previousKey: Data?
        public let memberList: DriveSharedMemberList

        public init(
            keyVersion: Int,
            folderKey: Data,
            previousKey: Data?,
            memberList: DriveSharedMemberList
        ) {
            self.keyVersion = keyVersion
            self.folderKey = folderKey
            self.previousKey = previousKey
            self.memberList = memberList
        }
    }

    public static func generateFolderKey() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw DriveError.cannotWrite
        }
        return Data(bytes)
    }

    /// Creates and signs `blue.catbird.drive.folderKey/<keyVersion>`.
    public static func create(
        spaceURI: String,
        keyVersion: Int,
        folderKey: Data,
        previousKey: Data?,
        memberList: DriveSharedMemberList,
        recipientKeys: [String: DriveSharingPublicKey],
        ownerDID: String,
        ownerIdentity: DriveSharingIdentity
    ) throws -> DriveFolderKeyRecord {
        guard keyVersion >= 1, folderKey.count == 32 else { throw DriveError.invalidData }
        if keyVersion > 1 {
            guard let previousKey, previousKey.count == 32 else { throw DriveError.invalidData }
        } else {
            guard previousKey == nil else { throw DriveError.invalidData }
        }

        var wrapped: [DriveWrappedFolderKey] = []
        for member in memberList.members {
            guard let recipientKey = recipientKeys[member.did] else {
                throw DriveError.recipientSharingNotEnabled(did: member.did)
            }
            let entry = try DriveSharingIdentity.wrapFolderKey(
                folderKey,
                for: member.did,
                recipientKey: recipientKey,
                spaceURI: spaceURI,
                keyVersion: keyVersion
            )
            wrapped.append(entry)
        }
        wrapped.sort { $0.recipientDID < $1.recipientDID }

        let sealedPrevious: Data? = try previousKey.map { prev in
            try DriveV3AEAD.seal(
                prev,
                key: folderKey,
                aad: previousKeyAAD(spaceURI: spaceURI, keyVersion: keyVersion)
            )
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let memberListPlain = try encoder.encode(memberList)
        let sealedMembers = try DriveV3AEAD.seal(
            memberListPlain,
            key: folderKey,
            aad: memberListAAD(spaceURI: spaceURI, keyVersion: keyVersion)
        )

        let payload = try signingPayload(
            spaceURI: spaceURI,
            keyVersion: keyVersion,
            ownerDID: ownerDID,
            wrappedKeys: wrapped,
            sealedPreviousKey: sealedPrevious,
            sealedMemberList: sealedMembers
        )
        let signature = try ownerIdentity.sign(payload)

        return DriveFolderKeyRecord(
            keyVersion: keyVersion,
            ownerDID: ownerDID,
            wrappedKeys: wrapped,
            sealedPreviousKey: sealedPrevious,
            sealedMemberList: sealedMembers,
            signature: signature
        )
    }

    /// Verifies the owner's signature and unwraps folder key `keyVersion` + member list for `recipientDID`.
    public func open(
        for recipientDID: String,
        identity: DriveSharingIdentity,
        ownerPublicKey: DriveSharingPublicKey,
        spaceURI: String
    ) throws -> Opened {
        let payload = try Self.signingPayload(
            spaceURI: spaceURI,
            keyVersion: keyVersion,
            ownerDID: ownerDID,
            wrappedKeys: wrappedKeys,
            sealedPreviousKey: sealedPreviousKey,
            sealedMemberList: sealedMemberList
        )
        guard ownerPublicKey.verify(payload, signature: signature) else {
            throw DriveError.invalidData
        }
        guard let wrapped = wrappedKeys.first(where: { $0.recipientDID == recipientDID }) else {
            throw DriveError.wrongPolicy
        }
        let folderKey = try identity.unwrapFolderKey(wrapped, spaceURI: spaceURI, keyVersion: keyVersion)
        return try openWithFolderKey(folderKey, spaceURI: spaceURI)
    }

    /// Opens the previous key and member list when the caller already holds `folderKey` (e.g., walking the chain backwards).
    public func openWithFolderKey(_ folderKey: Data, spaceURI: String) throws -> Opened {
        guard folderKey.count == 32 else { throw DriveError.invalidData }
        let prevKey: Data? = try sealedPreviousKey.map { sealed in
            let plain = try DriveV3AEAD.open(
                sealed,
                key: folderKey,
                aad: Self.previousKeyAAD(spaceURI: spaceURI, keyVersion: keyVersion)
            )
            guard plain.count == 32 else { throw DriveError.invalidData }
            return plain
        }
        let membersPlain = try DriveV3AEAD.open(
            sealedMemberList,
            key: folderKey,
            aad: Self.memberListAAD(spaceURI: spaceURI, keyVersion: keyVersion)
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let memberList = try decoder.decode(DriveSharedMemberList.self, from: membersPlain)
        return Opened(
            keyVersion: keyVersion,
            folderKey: folderKey,
            previousKey: prevKey,
            memberList: memberList
        )
    }

    /// Walks backwards from the newest folder key record so newly added members can decrypt
    /// items written under earlier key versions `1...latest`.
    public static func unwrapKeyChain(
        records: [Int: DriveFolderKeyRecord],
        for recipientDID: String,
        identity: DriveSharingIdentity,
        ownerPublicKey: DriveSharingPublicKey,
        spaceURI: String
    ) throws -> (keysByVersion: [Int: Data], latestMemberList: DriveSharedMemberList, latestVersion: Int) {
        guard let latestVersion = records.keys.max(),
              let latestRecord = records[latestVersion] else {
            throw DriveError.notConfigured
        }
        let latestOpened = try latestRecord.open(
            for: recipientDID,
            identity: identity,
            ownerPublicKey: ownerPublicKey,
            spaceURI: spaceURI
        )
        var keysByVersion: [Int: Data] = [latestVersion: latestOpened.folderKey]
        var cursorVersion = latestVersion
        var nextPrevKey = latestOpened.previousKey

        while cursorVersion > 1 {
            guard let prevKey = nextPrevKey else { throw DriveError.invalidData }
            let targetVersion = cursorVersion - 1
            keysByVersion[targetVersion] = prevKey
            if let priorRecord = records[targetVersion] {
                let payload = try signingPayload(
                    spaceURI: spaceURI,
                    keyVersion: priorRecord.keyVersion,
                    ownerDID: priorRecord.ownerDID,
                    wrappedKeys: priorRecord.wrappedKeys,
                    sealedPreviousKey: priorRecord.sealedPreviousKey,
                    sealedMemberList: priorRecord.sealedMemberList
                )
                guard ownerPublicKey.verify(payload, signature: priorRecord.signature) else {
                    throw DriveError.invalidData
                }
                let opened = try priorRecord.openWithFolderKey(prevKey, spaceURI: spaceURI)
                nextPrevKey = opened.previousKey
            } else {
                nextPrevKey = nil
            }
            cursorVersion = targetVersion
        }
        return (keysByVersion, latestOpened.memberList, latestVersion)
    }

    public func toRecord() throws -> DriveV3Sealed {
        let rkey = try DriveV3Keys.folderKeyRecordKey(version: keyVersion)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = try encoder.encode(self)
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.collection),
            "v": .integer(Self.currentFormatVersion),
            "key": .integer(keyVersion),
            "sealed": .bytes(Bytes(data: payload)),
        ]))
        return DriveV3Sealed(key: rkey, record: record, hash: Data(SHA256.hash(data: payload)))
    }

    public static func fromRecord(_ value: ATProtocolUnknown, key: String) throws -> (record: Self, hash: Data) {
        guard case .object(let fields) = try? value.toData(),
              fields["$type"]?.stringValue == Self.collection,
              fields["v"]?.intValue == Self.currentFormatVersion,
              case .bytes(let payload) = fields["sealed"] else {
            throw DriveError.invalidData
        }
        let decoded = try JSONDecoder().decode(Self.self, from: payload.data)
        guard try DriveV3Keys.folderKeyRecordKey(version: decoded.keyVersion) == key else {
            throw DriveError.invalidData
        }
        return (decoded, Data(SHA256.hash(data: payload.data)))
    }

    /// Namespaced key used when folding folderKey hashes into the owner's `DriveV3Codec.stateDigest`.
    public static func digestKey(for version: Int) -> String { "folderKey|\(version)" }

    private static func previousKeyAAD(spaceURI: String, keyVersion: Int) -> Data {
        Data("blue.catbird.drive.v3|folderKeyPrev|\(spaceURI)|\(keyVersion)".utf8)
    }

    private static func memberListAAD(spaceURI: String, keyVersion: Int) -> Data {
        Data("blue.catbird.drive.v3|folderMembers|\(spaceURI)|\(keyVersion)".utf8)
    }

    private static func signingPayload(
        spaceURI: String,
        keyVersion: Int,
        ownerDID: String,
        wrappedKeys: [DriveWrappedFolderKey],
        sealedPreviousKey: Data?,
        sealedMemberList: Data
    ) throws -> Data {
        struct Canonical: Encodable {
            let spaceURI: String
            let keyVersion: Int
            let ownerDID: String
            let wrappedKeys: [DriveWrappedFolderKey]
            let sealedPreviousKey: Data?
            let sealedMemberList: Data
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data("blue.catbird.drive.v3|folderKeySig|".utf8)
        data.append(try encoder.encode(Canonical(
            spaceURI: spaceURI,
            keyVersion: keyVersion,
            ownerDID: ownerDID,
            wrappedKeys: wrappedKeys,
            sealedPreviousKey: sealedPreviousKey,
            sealedMemberList: sealedMemberList
        )))
        return data
    }
}

// MARK: - Signed Shared Folder Head

/// Signed head for an editor's repo inside a shared folder Space.
/// Carries the newest folder key version seen by that editor so omitted keys are detected.
public struct DriveSharedHead: Codable, Equatable, Sendable {
    public let head: DriveV3Head
    public let authorDID: String
    /// Newest folder key version this writer has observed from the owner's repo.
    public let keyVersion: Int
    /// Ed25519 signature by `authorDID`'s sharing signing key.
    public let signature: Data

    public init(head: DriveV3Head, authorDID: String, keyVersion: Int, signature: Data) {
        self.head = head
        self.authorDID = authorDID
        self.keyVersion = keyVersion
        self.signature = signature
    }

    public static func create(
        head: DriveV3Head,
        authorDID: String,
        keyVersion: Int,
        spaceURI: String,
        identity: DriveSharingIdentity
    ) throws -> Self {
        guard keyVersion >= 1 else { throw DriveError.invalidData }
        let payload = try signingPayload(head: head, authorDID: authorDID, keyVersion: keyVersion, spaceURI: spaceURI)
        let signature = try identity.sign(payload)
        return Self(head: head, authorDID: authorDID, keyVersion: keyVersion, signature: signature)
    }

    /// Verifies the writer's signature, checks authorization against the owner's signed member list
    /// (including `formerEditors.lastAcceptedHead`), and checks whether the editor saw a higher
    /// folder key version than `ownerLatestKeyVersion` (detecting an omitted key).
    public func verify(
        spaceURI: String,
        authorPublicKey: DriveSharingPublicKey,
        memberList: DriveSharedMemberList,
        ownerLatestKeyVersion: Int
    ) throws -> Bool {
        let payload = try Self.signingPayload(head: head, authorDID: authorDID, keyVersion: keyVersion, spaceURI: spaceURI)
        guard authorPublicKey.verify(payload, signature: signature) else {
            return false
        }
        if keyVersion > ownerLatestKeyVersion {
            throw DriveError.folderKeyOmitted
        }
        return memberList.acceptsHead(from: authorDID, sequence: head.sequence)
    }

    private static func signingPayload(
        head: DriveV3Head,
        authorDID: String,
        keyVersion: Int,
        spaceURI: String
    ) throws -> Data {
        struct Canonical: Encodable {
            let spaceURI: String
            let authorDID: String
            let keyVersion: Int
            let head: DriveV3Head
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data("blue.catbird.drive.v3|sharedHeadSig|".utf8)
        data.append(try encoder.encode(Canonical(
            spaceURI: spaceURI,
            authorDID: authorDID,
            keyVersion: keyVersion,
            head: head
        )))
        return data
    }
}
