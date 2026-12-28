import CryptoKit
import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveV3RecordsTests {
    private let space = "at:space/did:plc:alice/blue.catbird.drive.library/main"
    private var keys: DriveV3Keys { get throws { try DriveV3Keys(drive: Data(repeating: 7, count: 32), space: space) } }

    private func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    /// A date survives as whole milliseconds.
    private let date = Date(timeIntervalSince1970: 1_798_070_400.123)

    private func file(_ name: String = "Lake house budget.xlsx") throws -> DriveV3Item {
        DriveV3Item(
            id: UUID(), parent: UUID(), name: name, kind: .file, created: date, modified: date + 60,
            starred: true, trashedAt: date + 120,
            versions: [DriveV3Version(id: UUID(), date: date, size: 5, content: [
                DriveV3ContentRef(repo: nil, key: String(repeating: "a", count: 64), digest: Data(repeating: 3, count: 32)),
                DriveV3ContentRef(repo: "did:plc:bob", key: String(repeating: "b", count: 64), digest: Data(repeating: 4, count: 32)),
            ])]
        )
    }

    private func sealedItem(_ json: String, id: UUID) throws -> (record: ATProtocolUnknown, key: String) {
        let key = try keys.recordKey(.item, id: id)
        let sealed = try keys.seal(Data(json.utf8), .item, key: key)
        return (ATProtocolUnknown(data: .object([
            "$type": .string("blue.catbird.drive.item"), "v": .integer(3), "key": .integer(1),
            "sealed": .bytes(Bytes(data: sealed)),
        ])), key)
    }

    @Test func anItemRoundTripsAndHidesItsName() throws {
        let item = try file(), sealed = try DriveV3Codec.seal(.item(item), keys)
        let (entry, hash) = try DriveV3Codec.entry(sealed.record, key: sealed.key, keys)
        #expect(entry == .item(item))
        #expect(hash == sealed.hash)
        #expect(try sealed.key == keys.recordKey(.item, id: item.id))

        let wire = try String(decoding: JSONEncoder().encode(sealed.record), as: UTF8.self)
        #expect(!wire.contains("budget"))
        #expect(!wire.lowercased().contains(item.id.uuidString.lowercased()))

        var folder = item
        folder.parent = nil
        folder.trashedAt = nil
        let again = try DriveV3Codec.seal(.item(folder), keys)
        #expect(try DriveV3Codec.entry(again.record, key: again.key, keys).0 == .item(folder))
    }

    @Test func aHeadMustMatchItsNumber() throws {
        let head = DriveV3Head(sequence: 42, count: 3, digest: Data(repeating: 1, count: 32), commit: UUID(),
                               history: DriveV3History().adding(Data(repeating: 2, count: 32), at: 7, next: 42))
        let sealed = try DriveV3Codec.seal(head, keys)
        #expect(sealed.key == "000000000042")
        #expect(try DriveV3Codec.head(sealed.record, key: sealed.key, keys) == head)
        #expect(throws: DriveError.invalidData) { try DriveV3Codec.head(sealed.record, key: "000000000043", keys) }
    }

    @Test func aHistoryTellsWhatAHeadIncludes() throws {
        func digest(_ number: Int, _ branch: UInt8 = 0) -> Data { Data([branch, UInt8(number & 255), UInt8(number >> 8)] + Array(repeating: 0, count: 29)) }
        func go(_ history: DriveV3History, _ from: Int, _ to: Int, _ branch: UInt8 = 0) -> DriveV3History {
            (from..<to).reduce(history) { $0.adding(digest($1, branch), at: $1, next: $1 + 1) }
        }
        let ninety = go(.init(), 1, 90)
        #expect(ninety.includes(89, digest: digest(89), before: 90) && ninety.includes(90, digest: digest(90), before: 90))
        #expect(!ninety.includes(89, digest: digest(89, 1), before: 90))
        // Too long ago to tell.
        #expect(ninety.includes(3, digest: digest(3, 1), before: 90))

        // Restored at 50, repaired by a Mac that had seen 90.
        let repaired = go(.init(), 1, 50).adding(digest(50), at: 50, next: 91)
        #expect(repaired.includes(50, digest: digest(50), before: 91) && repaired.includes(49, digest: digest(49), before: 91))
        for lost in [51, 89, 90] { #expect(!repaired.includes(lost, digest: digest(lost), before: 91)) }
        let later = go(repaired, 91, 400)
        #expect(!later.includes(70, digest: digest(70), before: 400) && !later.includes(90, digest: nil, before: 400))
        #expect(later.includes(50, digest: digest(50), before: 400) && later.includes(91, digest: digest(91), before: 400))
        #expect(later.isValid && later.recent.count == 384)

        // Restored at 50, and a Mac that had seen no more than that carried on.
        let unnoticed = go(go(.init(), 1, 50), 50, 95, 1)
        #expect(!unnoticed.includes(90, digest: digest(90), before: 95) && unnoticed.includes(49, digest: digest(49), before: 95))

        let many = (0..<20).reduce(DriveV3History()) { $0.adding(digest($1), at: $1 * 10 + 1, next: $1 * 10 + 11) }
        #expect(many.isValid && many.rewinds.count == 16 && !many.includes(5, digest: nil, before: 1_000))
    }

    @Test func stateDigestIgnoresOrderAndSeesEveryChange() {
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        let one = Data(repeating: 1, count: 32), two = Data(repeating: 2, count: 32)
        var forward: [String: Data] = [:], backward: [String: Data] = [:]
        forward[a] = one; forward[b] = two
        backward[b] = two; backward[a] = one
        let base = DriveV3Codec.stateDigest(forward)
        #expect(base == DriveV3Codec.stateDigest(backward))
        #expect(base.map { String(format: "%02x", $0) }.joined()
            == "29c293854f026b6bd268d9ecdbdea21a5f9f620bf2dd9f86acce0d746d042ade")
        #expect(base != DriveV3Codec.stateDigest([a: one, b: one]))
        #expect(base != DriveV3Codec.stateDigest([a: one, String(repeating: "c", count: 64): two]))
        #expect(base != DriveV3Codec.stateDigest([a: one]))
    }

    @Test func unknownKindsAndFieldsAreKept() throws {
        let id = UUID(), text = id.uuidString
        let known = #""created":1,"id":"\#(text)","kind":"folder","modified":1,"name":"A","starred":false,"versions":[]"#
        let link = known.replacingOccurrences(of: "folder", with: "link")
        for json in ["{\(link)}", #"{"color":"red",\#(known)}"#] {
            let (record, key) = try sealedItem(json, id: id)
            let entry = try DriveV3Codec.entry(record, key: key, keys).0
            #expect(entry == .unknown(id: id, plain: Data(json.utf8)))
            let again = try DriveV3Codec.seal(entry, keys)
            #expect(again.key == key)
            #expect(try DriveV3Codec.entry(again.record, key: key, keys).0 == entry)
        }
        let (record, key) = try sealedItem("{\(known)}", id: id)
        guard case .item(let item) = try DriveV3Codec.entry(record, key: key, keys).0 else {
            Issue.record("The same item without extras is understood")
            return
        }
        #expect(item.name == "A" && item.kind == .folder)
    }

    @Test func aRecordKeyMustMatchItsItem() throws {
        let (record, key) = try sealedItem(#"{"id":"\#(UUID().uuidString)"}"#, id: UUID())
        #expect(throws: DriveError.invalidData) { try DriveV3Codec.entry(record, key: key, keys) }
    }

    @Test func contentRoundTripsWithItsBlobs() throws {
        let blocks = [Data("one".utf8), Data("two".utf8)]
        let content = try DriveV3Content(version: UUID(), hashes: blocks.map(digest).reduce(Data(), +), body: .parts([part(blocks: 2)]))
        let sealed = try DriveV3Codec.seal(content, index: 1, keys)
        let ref = DriveV3ContentRef(repo: nil, key: sealed.key, digest: sealed.hash)
        #expect(try sealed.key == keys.recordKey(.content, id: content.version, index: 1))
        #expect(try DriveV3Codec.content(sealed.record, ref: ref, keys) == content)

        // What a server sends back decodes the same way.
        let returned = try JSONDecoder().decode(ATProtocolUnknown.self, from: JSONEncoder().encode(sealed.record))
        #expect(try DriveV3Codec.content(returned, ref: ref, keys) == content)

        let inline = DriveV3Content(version: UUID(), hashes: digest(blocks[0]), body: .inline(blocks[0]))
        let small = try DriveV3Codec.seal(inline, index: 0, keys)
        #expect(try DriveV3Codec.content(small.record, ref: .init(repo: nil, key: small.key, digest: small.hash), keys) == inline)
    }

    @Test func malformedContentIsRefused() throws {
        let hash = digest(Data("a".utf8))
        let bad: [DriveV3Content] = try [
            .init(version: UUID(), hashes: hash.dropLast(), body: .inline(Data("a".utf8))),
            .init(version: UUID(), hashes: hash, body: .inline(Data("b".utf8))),
            .init(version: UUID(), hashes: hash + hash, body: .inline(Data("a".utf8))),
            .init(version: UUID(), hashes: hash + hash, body: .parts([part(blocks: 1)])),
            .init(version: UUID(), hashes: Data(), body: .parts([])),
        ]
        for content in bad {
            #expect(throws: DriveError.invalidData) { try DriveV3Codec.seal(content, index: 0, keys) }
        }
    }

    @Test func aContentRecordMustMatchItsReference() throws {
        let hash = digest(Data("a".utf8)), version = UUID()
        let content = DriveV3Content(version: version, hashes: hash, body: .inline(Data("a".utf8)))
        let first = try DriveV3Codec.seal(content, index: 0, keys)
        let other = try DriveV3Codec.seal(content, index: 0, keys)
        #expect(first.key == other.key)
        #expect(throws: DriveError.invalidData) {
            try DriveV3Codec.content(other.record, ref: .init(repo: nil, key: first.key, digest: first.hash), keys)
        }
    }

    @Test func theLargestContentRecordFitsOneBatch() throws {
        let blocks = 10_923
        var hashes = Data(capacity: blocks * 32)
        for _ in 0..<(blocks * 4) { withUnsafeBytes(of: UInt64.random(in: 0 ... .max)) { hashes.append(contentsOf: $0) } }
        let parts = try (0..<1_093).map { try part(blocks: $0 == 1_092 ? 3 : 10) }
        let content = DriveV3Content(version: UUID(), hashes: hashes, body: .parts(parts))
        let sealed = try DriveV3Codec.seal(content, index: 0, keys)
        var item = try file(String(repeating: "n", count: 255))
        item.versions = [.init(id: content.version, date: date, size: 4 << 30, content: [
            .init(repo: nil, key: sealed.key, digest: sealed.hash),
        ])]
        let entry = try DriveV3Codec.seal(.item(item), keys)
        let head = try DriveV3Codec.seal(
            DriveV3Head(sequence: 2, count: 100_000, digest: hashes.prefix(32), commit: UUID()), keys
        )
        let did = try DID(didString: "did:plc:alice")
        func create(_ kind: DriveV3Kind, _ record: DriveV3Sealed) throws -> ComAtprotoSpaceApplyWrites.InputWritesUnion {
            try .init(ComAtprotoSpaceApplyWrites.Create(
                collection: NSID(nsidString: kind.collection), rkey: RecordKey(keyString: record.key), value: record.record
            ))
        }
        let input = try ComAtprotoSpaceApplyWrites.Input(
            space: SpaceRef(uriString: space), repo: did, validate: false,
            writes: [
                create(.content, sealed), create(.item, entry),
                .init(ComAtprotoSpaceApplyWrites.Delete(
                    collection: NSID(nsidString: DriveV3Kind.head.collection), rkey: RecordKey(keyString: "000000000001")
                )),
                create(.head, head),
            ]
        )
        let bytes = try JSONEncoder().encode(input).count
        #expect(bytes < 900_000, "\(bytes) bytes")
        #expect(bytes > 800_000, "\(bytes) bytes")
    }

    private func part(blocks: Int) throws -> DriveV3Content.Part {
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let blob = Blob(
            ref: ATProtoLink(cid: CID.fromBlob(key)), mimeType: "application/octet-stream",
            size: blocks * DriveFormat.blockSize + DriveSpaceCipher.overhead
        )
        return .init(key: key, blocks: blocks, blob: blob)
    }
}
