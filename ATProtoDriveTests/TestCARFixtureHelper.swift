//
//  TestCARFixtureHelper.swift
//  ATProtoDriveTests
//

import CryptoKit
import Foundation
import Petrel
import PetrelCrypto

public enum TestCARFixtureHelper {
    public static let authorDID = "did:plc:alice"
    public static let spaceRefString = "at:space/did:plc:alice/app.bsky.bookmarks/shared"
    public static let revision = "3l3vbfz2zsk22"
    public static let privateKeyRaw = Data(repeating: 1, count: 32)
    public static let secp256k1PrivateRaw = Data(repeating: 2, count: 32)
}

enum TestSTARFixtureHelper {
    static func makeFixture(authorDID: String = TestCARFixtureHelper.authorDID, spaceURI: String = TestCARFixtureHelper.spaceRefString) throws -> (archive: Data, spaceRef: SpaceRef) {
        let space = try SpaceRef(uriString: spaceURI)
        let records = [("app.bsky.feed.post/one", "hello"), ("app.bsky.feed.post/two", "world")]
        var digest = SpaceSetHash()
        var frames: [Data] = []
        for (path, text) in records {
            let record = try DAGCBOR.encodeValue(["text": text])
            digest.add(path: path, cid: CID.fromDAGCBOR(record).string)
            frames.append(Data(path.utf8)); frames.append(record)
        }
        let metadata = try DAGCBOR.encodeValue([
            "$type": "atproto-space-repo", "ver": 1, "space": space.uriString(),
            "repo": authorDID, "rev": TestCARFixtureHelper.revision, "data": digest.digest
        ] as [String: Any])
        var archive = Data([0x2a, 0x6c, 1, 0])
        for (index, frame) in ([metadata] + frames).enumerated() {
            if index % 2 == 1 { archive.append(1) }
            var length = frame.count
            repeat {
                let byte = UInt8(length & 0x7f)
                length >>= 7
                archive.append(length > 0 ? byte | 0x80 : byte)
            } while length > 0
            archive.append(frame)
        }
        archive.append(0)
        return (archive, space)
    }
}
