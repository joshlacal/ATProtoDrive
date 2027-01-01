import CryptoKit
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
        let keys = try await store.keys()
        let journal = try DriveV3Journal(file: journalFile)
        #expect(await journal.recent(keys: keys).count == 10)
        let (_, saved) = try await save(data, version: version, journal: journal, mac.store(host), on: state)
        #expect(await uploads() == 17)
        #expect(try await read(saved, store) == data)
        #expect(try await DriveV3Journal(file: journalFile).recent(keys: keys).isEmpty)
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
        let fileMode = try FileManager.default.attributesOfItem(atPath: journalFile.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        let fileExcluded = try journalFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let dirExcluded = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(fileMode == 0o600)
        #expect(dirMode == 0o700)
        #expect(fileExcluded == true)
        #expect(dirExcluded == true)
    }

    @Test func journalWrapsPartKeysAndDiscardsWrongKeysOrLegacyPlaintext() async throws {
        let (store, state) = try await created()
        let keys = try await store.keys()
        let version = UUID()
        await host.setUploadsLeft(1)
        await #expect(throws: URLError.self) { try await save(Self.bytes(12_000_000), version: version, store, on: state) }

        let journal = try DriveV3Journal(file: journalFile)
        let unwrapped = await journal.uploads(for: version, keys: keys)
        #expect(unwrapped.count == 1)
        let rawKey = try #require(unwrapped.first?.key)
        #expect(rawKey.count == 32)

        // Raw 32-byte part key must never appear in plaintext or base64 on disk.
        let diskBytes = try Data(contentsOf: journalFile)
        let diskText = String(decoding: diskBytes, as: UTF8.self)
        #expect(!diskText.contains(rawKey.base64EncodedString()))
        #expect(diskBytes.range(of: rawKey) == nil)

        // Entries sealed under a different Space or drive key are safely discarded without crashing.
        let differentSpaceKeys = DriveV3Keys.generate(space: "at:space/did:plc:other/blue.catbird.drive.library/main")
        #expect(await journal.uploads(for: version, keys: differentSpaceKeys).isEmpty)

        // Malformed or legacy plaintext JSON is treated safely as empty and overwritten on next write.
        let legacyFile = folder.appending(path: "legacy.json")
        let legacyJSON = """
        [{"version":"\(version.uuidString)","firstBlock":0,"hashes":"AAAA","key":"\(rawKey.base64EncodedString())","blob":{"$type":"blob","mimeType":"application/octet-stream","size":10}}]
        """
        try Data(legacyJSON.utf8).write(to: legacyFile)
        let legacyJournal = try DriveV3Journal(file: legacyFile)
        #expect(await legacyJournal.uploads(for: version, keys: keys).isEmpty)

        let upload = try #require(unwrapped.first)
        try await legacyJournal.add(upload, keys: keys)
        let rewritten = try String(decoding: Data(contentsOf: legacyFile), as: UTF8.self)
        #expect(!rewritten.contains(rawKey.base64EncodedString()))
        #expect(try await DriveV3Journal(file: legacyFile).uploads(for: version, keys: keys).count == 1)
    }

    @Test func journalPrunesExpiredEntriesOnInitAndMutation() async throws {
        let keys = DriveV3Keys.generate(space: "at:space/did:plc:alice/blue.catbird.drive.library/main")
        let versionA = UUID(), versionB = UUID()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        final class ClockBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Date
            init(_ value: Date) { self.value = value }
            func now() -> Date { lock.withLock { value } }
            func advance(by interval: TimeInterval) { lock.withLock { value = value.addingTimeInterval(interval) } }
        }
        let clock = ClockBox(start)
        let ttlFile = folder.appending(path: "ttl.json")
        let blob = try await host.upload(Data(repeating: 0xA5, count: 16))
        let keyA = Data(repeating: 0x11, count: 32)
        let keyB = Data(repeating: 0x22, count: 32)

        let journal = try DriveV3Journal(file: ttlFile, ttl: 60, now: { clock.now() })
        try await journal.add(
            DriveV3Upload(version: versionA, firstBlock: 0, hashes: Data(repeating: 1, count: 32), key: keyA, blob: blob, createdAt: clock.now()),
            keys: keys
        )
        #expect(await journal.uploads(for: versionA, keys: keys).count == 1)

        // Prove a fresh reader can recover the entry before testing expiry.
        let fresh = try DriveV3Journal(file: ttlFile, ttl: 60, now: { clock.now() })
        #expect(await fresh.uploads(for: versionA, keys: keys).first?.blob == blob)

        // A reloaded journal prunes on first access.
        clock.advance(by: 61)
        let reloaded = try DriveV3Journal(file: ttlFile, ttl: 60, now: { clock.now() })
        #expect(await reloaded.uploads(for: versionA, keys: keys).isEmpty)

        // Add fresh entry, then advance past TTL and verify mutation prunes it.
        try await reloaded.add(
            DriveV3Upload(version: versionB, firstBlock: 0, hashes: Data(repeating: 2, count: 32), key: keyB, blob: blob, createdAt: clock.now()),
            keys: keys
        )
        #expect(await reloaded.uploads(for: versionB, keys: keys).count == 1)
        clock.advance(by: 61)
        #expect(await reloaded.uploads(for: versionB, keys: keys).isEmpty)
    }

    @Test func cancelledSaveDiscardsJournalEntriesImmediately() async throws {
        let (store, state) = try await created()
        let keys = try await store.keys()
        let version = UUID()
        let data = Self.bytes(12_000_000)
        let journal = try DriveV3Journal(file: journalFile)

        // Seed one part into the journal first via an interrupted attempt.
        await host.setUploadsLeft(1)
        await #expect(throws: URLError.self) {
            try await save(data, version: version, journal: journal, store, on: state)
        }
        #expect(await journal.uploads(for: version, keys: keys).count == 1)

        // An explicit cancellation during save clears the version's journal entries immediately.
        await host.setUploadsLeft(.max)
        await #expect(throws: CancellationError.self) {
            try await store.save(
                version: version, date: Date(timeIntervalSince1970: 1_798_000_000), size: Int64(data.count),
                reusing: [], journal: journal, on: state, progress: { _, _ in },
                block: { _ in throw CancellationError() }
            ) { Self.edits($0, id: UUID()) }
        }
        #expect(await journal.uploads(for: version, keys: keys).isEmpty)
        #expect(try await DriveV3Journal(file: journalFile).uploads(for: version, keys: keys).isEmpty)
    }

    @Test func conflictPreservesJournalEntriesForRetry() async throws {
        let store = mac.store(host)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let state = try await store.create(recoveryCode: code)
        let keys = try await store.keys()

        let version = UUID()
        let data = Self.bytes(12_000_000)
        let journal = try DriveV3Journal(file: journalFile)

        // Simulate another device committing after parts upload, before this apply lands.
        let host = self.host
        await host.beforeNextApply {
            try await DriveV3Author(host, code: code).put([DriveV3Author.folder("Concurrent")])
        }

        await #expect(throws: DriveError.conflict) {
            try await save(data, version: version, journal: journal, store, on: state)
        }
        let persistedCount = try await DriveV3Journal(file: journalFile).uploads(for: version, keys: keys).count
        #expect(persistedCount > 0)

        // Syncing and retrying reuses the journaled parts without re-uploading them.
        let latestState = try await store.sync(from: nil)
        await host.clearRequests()
        let (_, committed) = try await save(data, version: version, journal: journal, store, on: latestState)
        #expect(committed.id == version)
        #expect(await uploads() == 0)
        #expect(try await read(committed, store) == data)
        #expect(await journal.uploads(for: version, keys: keys).isEmpty)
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

    @Test func contentReadsConcurrentlyPreservesOrderAndPropagatesCancellation() async throws {
        let (store, state) = try await created()
        let keys = try await store.keys()
        let versionID = UUID()
        let recordCount = 6
        let blocksPerRecord = 2
        let blob = try await host.upload(Data(repeating: 7, count: 64))
        var expected: [DriveV3Content] = []
        var sealed: [DriveV3Sealed] = []
        var delays: [String: Duration] = [:]
        for index in 0..<recordCount {
            var hashes = Data()
            for blockIndex in 0..<blocksPerRecord {
                hashes += Data(repeating: UInt8(index * 10 + blockIndex + 1), count: 32)
            }
            let content = DriveV3Content(
                version: versionID,
                hashes: hashes,
                body: .parts([.init(key: Data(repeating: UInt8(index + 1), count: 32), blocks: blocksPerRecord, blob: blob)])
            )
            let record = try DriveV3Codec.seal(content, index: index, keys)
            expected.append(content)
            sealed.append(record)
            // Earlier records take longer so concurrent reads complete out of order.
            delays[record.key] = .milliseconds(10 + (recordCount - 1 - index) * 10)
        }
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let version = DriveV3Version(
            id: versionID,
            date: date,
            size: Int64(recordCount * blocksPerRecord * Self.block),
            content: sealed.map { .init(repo: nil, key: $0.key, digest: $0.hash) }
        )
        let item = DriveV3Item(
            id: UUID(), parent: nil, name: "MultiContent.bin", kind: .file,
            created: date, modified: date, starred: false, trashedAt: nil, versions: [version]
        )
        _ = try await store.commit(
            DriveV3Edits(put: [item], remove: [], contents: sealed, dropContents: []),
            on: state
        )

        await host.resetReadStats()
        await host.requireReadOverlap(2)
        await host.setReadDelay(.milliseconds(10), byKey: delays)
        let loaded = try await store.content(of: version)
        #expect(loaded == expected)
        #expect(await host.mostReadsAtOnce > 1)
        #expect(await host.mostReadsAtOnce <= DriveBlockRunner.defaultMaxConcurrency)

        // Non-nil repo reference still fails with .invalidBlock.
        var foreignRefs = version.content
        foreignRefs[2] = DriveV3ContentRef(repo: "did:plc:other", key: sealed[2].key, digest: sealed[2].hash)
        let foreign = DriveV3Version(id: version.id, date: version.date, size: version.size, content: foreignRefs)
        await host.resetReadStats()
        await #expect(throws: DriveError.invalidBlock) { try await store.content(of: foreign) }

        // Cancellation stops queued content reads promptly.
        await host.resetReadStats()
        await host.setReadDelay(.seconds(5))
        let task = Task { try await store.content(of: version) }
        await host.waitForReadsStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await host.startedReads <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test func appendOnlyJournalAppendsPerPartRecoversTruncatedTailAndCompactsOnFinish() async throws {
        let (store, state) = try await created()
        let keys = try await store.keys()
        let data = Self.bytes(24_000_000) // 7 parts (6 x 10 blocks + 1 partial)
        let version = UUID()
        let journal = try DriveV3Journal(file: journalFile)

        await host.setUploadsLeft(4)
        await #expect(throws: URLError.self) {
            try await save(data, version: version, journal: journal, store, on: state)
        }
        #expect(await journal.appendCountForTesting == 4)
        #expect(await journal.compactionCountForTesting == 0)

        let fileMode = try FileManager.default.attributesOfItem(atPath: journalFile.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        let fileExcluded = try journalFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(fileMode == 0o600)
        #expect(dirMode == 0o700)
        #expect(fileExcluded == true)

        // Simulate a crash leaving a truncated trailing NDJSON record.
        let handle = try FileHandle(forWritingTo: journalFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"schema\":2,\"version\":\"truncated".utf8))
        try handle.close()

        let reloaded = try DriveV3Journal(file: journalFile)
        #expect(await reloaded.recent(keys: keys).count == 4)
        #expect(await reloaded.compactionCountForTesting == 1)

        await host.setUploadsLeft(.max)
        await host.clearRequests()
        let (_, saved) = try await save(data, version: version, journal: reloaded, mac.store(host), on: state)
        #expect(await uploads() == 3)
        #expect(await reloaded.appendCountForTesting == 3)
        #expect(await reloaded.compactionCountForTesting == 2)
        #expect(try await read(saved, store) == data)
        #expect(try await DriveV3Journal(file: journalFile).recent(keys: keys).isEmpty)
    }

    @Test func journalReadsLegacyJSONArrayFormatAndCompactsToNDJSON() async throws {
        let (store, _) = try await created()
        let keys = try await store.keys()
        let version = UUID()
        let partKey = Data(repeating: 0x5A, count: 32)
        let sealedKey = try keys.sealJournal(partKey, version: version)
        let blob = try await host.upload(Data(repeating: 0xA5, count: 64))
        struct LegacyEntry: Encodable {
            let schema: Int
            let version: UUID
            let firstBlock: Int
            let hashes: Data
            let sealedKey: Data
            let blob: Blob
            let createdAt: Date
        }
        let legacyFile = folder.appending(path: "legacy-array.json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoded = try JSONEncoder().encode([
            LegacyEntry(
                schema: 2,
                version: version,
                firstBlock: 0,
                hashes: Data(repeating: 0x11, count: 32),
                sealedKey: sealedKey,
                blob: blob,
                createdAt: Date()
            ),
        ])
        try encoded.write(to: legacyFile)

        let journal = try DriveV3Journal(file: legacyFile)
        let loaded = await journal.uploads(for: version, keys: keys)
        #expect(await journal.compactionCountForTesting == 1)
        #expect(loaded.count == 1)
        #expect(loaded.first?.key == partKey)
        #expect(loaded.first?.blob == blob)

        let compacted = try Data(contentsOf: legacyFile)
        #expect(compacted.first != UInt8(ascii: "["))
        #expect(compacted.last == 0x0A)
        let reopened = try await DriveV3Journal(file: legacyFile).uploads(for: version, keys: keys)
        #expect(reopened.count == 1)
        #expect(reopened.first?.key == partKey)
        #expect(reopened.first?.blob == blob)
    }

    @Test func journalCachesUnwrappedKeysAcrossPrepareRetriesAndClearsOnCacheReset() async throws {
        let (store, state) = try await created()
        let keys = try await store.keys()
        let data = Self.bytes(12_000_000)
        let version = UUID()
        let journal = try DriveV3Journal(file: journalFile)

        // Entries added in the same session are cached immediately and require 0 AEAD decryptions.
        await host.setUploadsLeft(2)
        await #expect(throws: URLError.self) {
            try await save(data, version: version, journal: journal, store, on: state)
        }
        #expect(await journal.recent(keys: keys).count == 2)
        #expect(await journal.uploads(for: version, keys: keys).count == 2)
        #expect(await journal.openJournalCountForTesting == 0)

        // Reloading from disk decrypts each entry at most once across repeated reads and size-reduction retries.
        let reloaded = try DriveV3Journal(file: journalFile)
        #expect(await reloaded.recent(keys: keys).count == 2)
        #expect(await reloaded.recent(keys: keys).count == 2)
        #expect(await reloaded.openJournalCountForTesting == 2)

        await host.setUploadsLeft(.max)
        await host.setMaximumBlobBytes(2_000_000)
        _ = try await store.prepare(
            version: UUID(), date: Date(), size: Int64(data.count), reusing: [], journal: reloaded,
            progress: { _, _ in }, block: Self.reader(data)
        )
        let expectedCount = await reloaded.recent(keys: keys).count
        #expect(expectedCount > 2)
        #expect(await reloaded.openJournalCountForTesting == 2)

        await reloaded.clearCache()
        #expect(await reloaded.cachedUnwrappedCountForTesting == 0)
        #expect(await reloaded.recent(keys: keys).count == expectedCount)
        #expect(await reloaded.openJournalCountForTesting == 2 + expectedCount)
    }

    @Test func reusedBlockConfirmationRunsConcurrentlyFailsFastAndPropagatesCancellation() async throws {
        let (store, state) = try await created()
        let id = UUID()
        var data = Self.bytes(30 * Self.block)
        let (_, version) = try await save(data, as: id, store, on: state)
        let earlier = try await store.content(of: version)
        // Change only the last block so the first two 10-block parts (20 blocks) are reused and confirmed.
        data[data.count - 1] ^= 1
        let modified = data
        let hashes = Data((0..<30).flatMap { index -> Data in
            let chunk = modified.subdata(in: index * Self.block..<(index + 1) * Self.block)
            return Data(SHA256.hash(data: chunk))
        })

        actor ConfirmProbe {
            private let data: Data
            private var active = 0
            private(set) var peak = 0
            private(set) var started = 0
            private var overlapTarget: Int
            private var waiters: [AsyncThrowingStream<Void, any Error>.Continuation] = []
            private var startWaitTarget = 0
            private var startWaiter: CheckedContinuation<Void, Never>?
            private var delay: Duration?
            private var corruptIndex: Int?

            init(data: Data, overlapTarget: Int = 0, delay: Duration? = nil, corruptIndex: Int? = nil) {
                self.data = data
                self.overlapTarget = overlapTarget
                self.delay = delay
                self.corruptIndex = corruptIndex
            }

            func waitForStarted(_ target: Int) async {
                if started >= target { return }
                startWaitTarget = target
                await withCheckedContinuation { continuation in
                    if started >= target {
                        continuation.resume()
                    } else {
                        startWaiter = continuation
                    }
                }
            }

            func read(_ index: Int) async throws -> Data {
                started += 1
                active += 1
                peak = max(peak, active)
                if startWaitTarget > 0, started >= startWaitTarget, let waiter = startWaiter {
                    startWaiter = nil
                    startWaitTarget = 0
                    waiter.resume()
                }
                if overlapTarget > 0, active >= overlapTarget {
                    overlapTarget = 0
                    for waiter in waiters { waiter.finish() }
                    waiters.removeAll()
                }
                defer { active -= 1 }
                if overlapTarget > 0 {
                    let (stream, signal) = AsyncThrowingStream<Void, any Error>.makeStream()
                    waiters.append(signal)
                    let timeout = Task {
                        try await Task.sleep(for: .seconds(15))
                        signal.finish(throwing: URLError(.timedOut))
                    }
                    defer { timeout.cancel() }
                    var iterator = stream.makeAsyncIterator()
                    _ = try await iterator.next()
                }
                if let delay {
                    try await Task.sleep(for: delay)
                }
                try Task.checkCancellation()
                var chunk = data.subdata(in: index * DriveFormat.blockSize..<(index + 1) * DriveFormat.blockSize)
                if corruptIndex == index {
                    chunk[0] ^= 0xFF
                }
                return chunk
            }
        }

        // Concurrent confirmation bounded by DriveBlockRunner.defaultMaxConcurrency.
        let probe = ConfirmProbe(data: modified, overlapTarget: 2, delay: .milliseconds(10))
        let journal = try DriveV3Journal(file: journalFile)
        _ = try await store.prepare(
            version: UUID(), date: Date(), size: Int64(modified.count), reusing: earlier, journal: journal,
            hashes: hashes, progress: { _, _ in }, block: { try await probe.read($0) }
        )
        #expect(await probe.peak > 1)
        #expect(await probe.peak <= DriveBlockRunner.defaultMaxConcurrency)

        // Mismatch fails fast with DriveError.fileChanged.
        let mismatchProbe = ConfirmProbe(data: modified, corruptIndex: 1)
        await #expect(throws: DriveError.fileChanged) {
            _ = try await store.prepare(
                version: UUID(), date: Date(), size: Int64(modified.count), reusing: earlier, journal: journal,
                hashes: hashes, progress: { _, _ in }, block: { try await mismatchProbe.read($0) }
            )
        }

        // Cancellation stops queued block confirmations promptly.
        let cancelProbe = ConfirmProbe(data: modified, delay: .seconds(5))
        let task = Task {
            try await store.prepare(
                version: UUID(), date: Date(), size: Int64(modified.count), reusing: earlier, journal: journal,
                hashes: hashes, progress: { _, _ in }, block: { try await cancelProbe.read($0) }
            )
        }
        await cancelProbe.waitForStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await cancelProbe.started <= DriveBlockRunner.defaultMaxConcurrency)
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
