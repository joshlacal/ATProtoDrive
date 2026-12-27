import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

struct DriveV3ContentsTests {
    private static let block = DriveFormat.blockSize
    private static let hundredMiB = 100 << 20

    private let host = DriveV3FakeHost()
    private let mac = DriveV3Mac()
    private let folder = FileManager.default.temporaryDirectory.appending(path: "DriveV3-\(UUID().uuidString)")
    private var journalFile: URL { folder.appending(path: "uploads.json") }

    private func created() async throws -> (store: DriveV3Store, state: DriveV3State) {
        let store = mac.store(host)
        return try await (store, store.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode()))
    }

    /// Repeatable bytes that differ in every block.
    private static func bytes(_ count: Int, seed: UInt8 = 1) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            for start in stride(from: 0, to: raw.count, by: 4096) {
                let value = UInt64(start) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(seed)
                withUnsafeBytes(of: value) { UnsafeMutableRawBufferPointer(rebasing: raw[start...]).copyBytes(from: $0.prefix(raw.count - start)) }
            }
        }
        return data
    }

    private static func reader(_ data: Data) -> @Sendable (Int) async throws -> Data {
        { index in data.subdata(in: index * block..<min(data.count, (index + 1) * block)) }
    }

    private static func edits(_ prepared: DriveV3Prepared, id: UUID) -> DriveV3Edits {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        return DriveV3Edits(put: [DriveV3Item(
            id: id, parent: nil, name: "File", kind: .file, created: date, modified: date, starred: false,
            trashedAt: nil, versions: [prepared.version]
        )], remove: [], contents: prepared.contents, dropContents: [])
    }

    private func save(
        _ data: Data, as id: UUID = UUID(), version: UUID = UUID(), reusing earlier: [DriveV3Content] = [],
        journal: DriveV3Journal? = nil, _ store: DriveV3Store, on state: DriveV3State
    ) async throws -> (state: DriveV3State, version: DriveV3Version) {
        let journal = try journal ?? DriveV3Journal(file: journalFile)
        let next = try await store.save(
            version: version, date: Date(timeIntervalSince1970: 1_798_000_000), size: Int64(data.count),
            reusing: earlier, journal: journal, on: state, progress: { _, _ in }, block: Self.reader(data)
        ) { Self.edits($0, id: id) }
        guard case .item(let item) = next.entries[id], let saved = item.versions.last else { throw DriveError.missing }
        return (next, saved)
    }

    private func read(_ version: DriveV3Version, _ store: DriveV3Store) async throws -> Data {
        let contents = try await store.content(of: version)
        var data = Data()
        for index in 0..<(Int(version.size) + Self.block - 1) / Self.block {
            data += try await store.block(index, of: contents, size: version.size)
        }
        return data
    }

    private func uploads() async -> Int { await host.requests.filter { $0 == "upload" }.count }

    @Test(arguments: [
        (0, 0), (1, 0), (393_215, 0), (393_216, 0), (393_217, 1), (3_932_160, 1), (3_932_161, 2),
    ])
    func sizesAroundTheBlockLimitRoundTrip(size: Int, blobs: Int) async throws {
        let (store, state) = try await created(), data = Self.bytes(size)
        let (_, version) = try await save(data, store, on: state)
        #expect(await host.blobs.count == blobs)
        #expect(version.size == Int64(size))
        #expect(version.content.count == (size == 0 ? 0 : 1))
        let other = mac.store(host)
        #expect(try await read(version, other) == data)
    }

    @Test func aHundredMiBUploadUsesTwentySevenBlobs() async throws {
        let (store, state) = try await created(), data = Self.bytes(Self.hundredMiB)
        await host.requireUploadOverlap(2)
        await host.clearRequests()
        let (_, version) = try await save(data, store, on: state)
        let requests = await host.requests
        #expect(requests.filter { $0 == "upload" }.count == 27)
        #expect(requests.filter { $0 == "apply" }.count == 1)
        #expect(requests.filter { $0 != "upload" && $0 != "apply" }.count <= 5)
        #expect(await (2...4).contains(host.mostUploadsAtOnce))
        #expect(try await read(version, store) == data)
    }

    @Test func anInterruptedUploadResumes() async throws {
        let (store, state) = try await created(), data = Self.bytes(Self.hundredMiB), version = UUID()
        await host.setUploadsLeft(10)
        await #expect(throws: URLError.self) { try await save(data, version: version, store, on: state) }
        #expect(await host.blobs.count == 10)

        await host.setUploadsLeft(.max)
        await host.clearRequests()
        let journal = try DriveV3Journal(file: journalFile)
        #expect(try await journal.recent(now: Date()).count == 10)
        let (_, saved) = try await save(data, version: version, journal: journal, mac.store(host), on: state)
        #expect(await uploads() == 17)
        #expect(try await read(saved, store) == data)
        #expect(try await DriveV3Journal(file: journalFile).recent(now: Date()).isEmpty)
    }

    @Test func aResumedUploadOfAnotherFileIsNotReused() async throws {
        let (store, state) = try await created(), version = UUID()
        await host.setUploadsLeft(2)
        await #expect(throws: URLError.self) {
            try await save(Self.bytes(12_000_000), version: version, store, on: state)
        }
        await host.setUploadsLeft(.max)
        let changed = Self.bytes(12_000_000, seed: 2)
        let (_, saved) = try await save(changed, version: version, store, on: state)
        #expect(try await read(saved, store) == changed)
    }

    @Test func theJournalIsPrivate() async throws {
        let (store, state) = try await created()
        await host.setUploadsLeft(1)
        await #expect(throws: URLError.self) { try await save(Self.bytes(12_000_000), store, on: state) }
        let mode = try FileManager.default.attributesOfItem(atPath: journalFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func aChangedFileIsRefused() async throws {
        let size = 1_000_000
        let (store, state) = try await created(), reads = DriveV3Counter()
        let journal = try DriveV3Journal(file: journalFile), before = await host.batches.count
        await #expect(throws: DriveError.fileChanged) {
            try await store.save(
                version: UUID(), date: Date(), size: Int64(size), reusing: [], journal: journal, on: state,
                progress: { _, _ in }, block: { index in
                    let seed: UInt8 = await reads.next(index) == 1 ? 1 : 2
                    return try await Self.reader(Self.bytes(size, seed: seed))(index)
                }
            ) { Self.edits($0, id: UUID()) }
        }
        #expect(await host.batches.count == before)
    }

    @Test func aFileThatShrinksIsRefused() async throws {
        let (store, _) = try await created(), journal = try DriveV3Journal(file: journalFile)
        await #expect(throws: DriveError.fileChanged) {
            try await store.prepare(version: UUID(), date: Date(), size: 1_000_000, reusing: [], journal: journal,
                                    progress: { _, _ in }, block: Self.reader(Self.bytes(900_000)))
        }
    }

    @Test func anUnchangedPartIsReused() async throws {
        let (store, state) = try await created(), id = UUID()
        var data = Self.bytes(Self.hundredMiB)
        let (second, version) = try await save(data, as: id, store, on: state)
        let earlier = try await store.content(of: version)
        data[data.count - 1] ^= 1
        await host.clearRequests()
        let (_, next) = try await save(data, as: id, reusing: earlier, store, on: second)
        #expect(await uploads() == 1)
        #expect(try await read(next, store) == data)
    }

    @Test(arguments: [(2_000_000, 5), (1_000_000, 2), (500_000, 1)])
    func aSmallerBlobLimitIsRespected(limit: Int, blocks: Int) async throws {
        let (store, state) = try await created(), data = Self.bytes(3_932_160)
        await host.setMaximumBlobBytes(limit)
        let (next, version) = try await save(data, store, on: state)
        #expect(await host.blobs.count == 10 / blocks)
        #expect(try await read(version, store) == data)

        // The size that worked is tried first from then on.
        await host.clearRequests()
        _ = try await save(Self.bytes(3_932_160, seed: 2), store, on: next)
        #expect(await uploads() == 10 / blocks)
    }

    @Test func aServerThatTakesNoBlobsIsAnError() async throws {
        let (store, state) = try await created()
        await host.setMaximumBlobBytes(1_000)
        await #expect(throws: DriveError.tooLarge) { try await save(Self.bytes(1_000_000), store, on: state) }
    }

    @Test func aBusyServerGetsFewerUploadsAtOnce() async throws {
        // Swan sets aside 256 MB for each upload and 512 MB for each account, so it accepts two.
        let (store, state) = try await created(), data = Self.bytes(23_592_960)
        await host.setMaximumUploads(2)
        // A third request must hit the limit before either accepted upload finishes.
        await host.requireUploadOverlap(3)
        let (_, version) = try await save(data, store, on: state)
        #expect(await host.blobs.count == 6)
        #expect(await uploads() > 6)
        #expect(await host.mostUploadsAtOnce == 2)
        #expect(try await read(version, store) == data)
    }

    @Test func aServerThatStaysBusyIsAnError() async throws {
        let (store, state) = try await created()
        await host.setMaximumUploads(0)
        await #expect(throws: ATProtoXRPCError.self) { try await save(Self.bytes(12_000_000), store, on: state) }
        // Four at first, then one after each of the two waits.
        #expect(await uploads() == 6)
    }

    @Test func aBusyServerIsTriedAgain() async throws {
        let (store, state) = try await created(), data = Self.bytes(12_000_000)
        await host.setBusyUploads(5)
        let (_, version) = try await save(data, store, on: state)
        #expect(try await read(version, store) == data)
    }

    @Test(arguments: [true, false])
    func aFileRewrittenWhilePartsAreReusedIsRefused(fromEarlierVersion: Bool) async throws {
        let (store, first) = try await created(), id = UUID(), version = UUID()
        let old = Self.bytes(20 * Self.block), new = Self.bytes(20 * Self.block, seed: 2)
        let journal = try DriveV3Journal(file: journalFile)
        var state = first, earlier: [DriveV3Content] = []
        if fromEarlierVersion {
            let saved = try await save(old, as: id, store, on: first)
            state = saved.state
            earlier = try await store.content(of: saved.version)
        } else {
            _ = try await store.prepare(version: version, date: Date(), size: Int64(old.count), reusing: [],
                                        journal: journal, progress: { _, _ in }, block: Self.reader(old))
        }
        // Another app replaces the whole file after its first half was read.
        let disk = DriveV3Disk(old, then: new, at: 10), before = await host.batches.count
        await #expect(throws: DriveError.fileChanged) {
            try await store.save(
                version: version, date: Date(), size: Int64(new.count), reusing: earlier, journal: journal, on: state,
                progress: { _, _ in }, block: { await disk.read($0) }
            ) { Self.edits($0, id: id) }
        }
        #expect(await host.batches.count == before)
    }

    @Test func savesAtOnceKeepTheSizeThatFits() async throws {
        let (store, _) = try await created()
        await host.setMaximumBlobBytes(2_000_000)
        let folder = folder
        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<4 {
                group.addTask {
                    let data = Self.bytes(10 * Self.block, seed: UInt8(index))
                    return try await store.prepare(
                        version: UUID(), date: Date(), size: Int64(data.count), reusing: [],
                        journal: DriveV3Journal(file: folder.appending(path: "\(index).json")),
                        progress: { _, _ in }, block: Self.reader(data)
                    ).contents.count
                }
            }
            for try await count in group { #expect(count == 1) }
        }
        #expect(await store.partBlocks == 5)
    }

    @Test func aRefusedSizeIsForgottenWhenNothingFits() async throws {
        let (store, state) = try await created()
        await host.setMaximumBlobBytes(1_000)
        await #expect(throws: DriveError.tooLarge) { try await save(Self.bytes(1_000_000), store, on: state) }
        #expect(await store.partBlocks == 10)
    }

    @Test(arguments: ["head", "policy", "behind"])
    func nothingIsUploadedToADriveThatCannotBeSaved(_ problem: String) async throws {
        let store = mac.store(host), code = try DriveSpaceCipher.generateRecoveryCode()
        let state = try await store.create(recoveryCode: code)
        let expected: DriveError
        switch problem {
        case "head":
            await host.hide(.head)
            expected = .rolledBack
        case "policy":
            await host.failPolicy()
            expected = .wrongPolicy
        default:
            try await DriveV3Author(host, code: code).put([DriveV3Author.folder("A")])
            expected = .conflict
        }
        await #expect(throws: expected) { try await save(Self.bytes(1_000_000), store, on: state) }
        #expect(await uploads() == 0)
    }

    @Test(arguments: [10, 1_000_000])
    func savingAVersionThatLandedChangesNothing(size: Int) async throws {
        let store = mac.store(host), code = try DriveSpaceCipher.generateRecoveryCode()
        let first = try await store.create(recoveryCode: code), id = UUID(), version = UUID(), data = Self.bytes(size)
        let (_, saved) = try await save(data, as: id, version: version, store, on: first)
        try await DriveV3Author(host, code: code).put([DriveV3Author.folder("Theirs")])
        // The first answer was lost and another Mac committed, so the app syncs and saves again.
        let state = try await store.sync(from: nil)
        await host.clearRequests()
        let (next, again) = try await save(data, as: id, version: version, store, on: state)
        #expect(again == saved)
        #expect(next.entries.count == 2)
        #expect(await uploads() == 0)
        #expect(try await read(again, mac.store(host)) == data)

        await #expect(throws: DriveError.fileChanged) {
            try await save(Self.bytes(size, seed: 2), as: id, version: version, store, on: next)
        }
    }

    @Test func aDiscardedUploadIsSentAgain() async throws {
        let (store, state) = try await created(), data = Self.bytes(11_796_480), version = UUID()
        let journal = try DriveV3Journal(file: journalFile)
        _ = try await store.prepare(
            version: version, date: Date(), size: Int64(data.count), reusing: [], journal: journal,
            progress: { _, _ in }, block: Self.reader(data)
        )
        let cid = try #require(await host.blobs.keys.first)
        await host.forgetBlob(cid)
        await host.clearRequests()
        let (_, saved) = try await save(data, version: version, journal: journal, store, on: state)
        #expect(await uploads() == 3)
        #expect(await host.requests.filter { $0 == "apply" }.count == 2)
        #expect(try await read(saved, store) == data)
    }

    @Test func aRefusalWithNothingResumedIsReported() async throws {
        let (store, state) = try await created()
        await host.beforeNextApply { throw DriveV3FakeHost.refusal }
        await host.clearRequests()
        await #expect(throws: ATProtoXRPCError.self) { try await save(Self.bytes(1_000_000), store, on: state) }
        #expect(await host.requests.filter { $0 == "apply" }.count == 1)
        #expect(await uploads() == 1)
    }

    @Test func aDamagedPartIsRefused() async throws {
        let (store, state) = try await created()
        let (_, version) = try await save(Self.bytes(1_000_000), store, on: state)
        try await host.damageBlob(#require(await host.blobs.keys.first))
        await #expect(throws: DriveError.invalidBlock) { try await read(version, mac.store(host)) }
    }

    @Test func neighboringBlocksShareOneDownload() async throws {
        let (store, state) = try await created()
        let (_, version) = try await save(Self.bytes(3_932_160), store, on: state)
        await host.clearRequests()
        _ = try await read(version, store)
        #expect(await host.requests.filter { $0 == "download" }.count == 1)
    }

    @Test func aMissingContentRecordIsReported() async throws {
        let (store, state) = try await created()
        let (_, version) = try await save(Self.bytes(10), store, on: state)
        await host.hide(.content)
        await #expect(throws: DriveError.invalidBlock) { try await store.content(of: version) }
    }
}

/// A file that another app replaces while it is being read.
private actor DriveV3Disk {
    private var data: Data
    private let next: Data
    private let index: Int

    init(_ data: Data, then next: Data, at index: Int) {
        (self.data, self.next, self.index) = (data, next, index)
    }

    func read(_ block: Int) -> Data {
        if block == index { data = next }
        let start = block * DriveFormat.blockSize
        return data.subdata(in: start..<min(data.count, start + DriveFormat.blockSize))
    }
}

private actor DriveV3Counter {
    private var counts: [Int: Int] = [:]

    func next(_ index: Int) -> Int {
        counts[index, default: 0] += 1
        return counts[index]!
    }
}

extension DriveV3Store {
    /// One version at a time, with the file hashed here.
    func save(
        version: UUID, date: Date, size: Int64, reusing earlier: [DriveV3Content], journal: DriveV3Journal,
        on state: DriveV3State, progress: @escaping DriveProgress, block: @escaping @Sendable (Int) async throws -> Data,
        edits: @Sendable (DriveV3Prepared) throws -> DriveV3Edits
    ) async throws -> DriveV3State {
        let new = DriveV3NewVersion(version: version, date: date, size: size, reusing: earlier, block: block)
        return try await save([new], journal: journal, on: state, progress: progress) { try edits($0[0]) }
    }
}
