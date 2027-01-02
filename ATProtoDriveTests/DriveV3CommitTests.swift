import CryptoKit
import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveV3CommitTests {
    private let host = DriveV3FakeHost()
    private let mac = DriveV3Mac()

    private func created() async throws -> (author: DriveV3Author, store: DriveV3Store, state: DriveV3State) {
        let code = try DriveSpaceCipher.generateRecoveryCode(), store = mac.store(host)
        let state = try await store.create(recoveryCode: code)
        return try await (DriveV3Author(host, code: code), store, state)
    }

    private func edits(
        _ put: [DriveV3Item] = [], remove: Set<UUID> = [], contents: [DriveV3Sealed] = [], drop: Set<String> = []
    ) -> DriveV3Edits {
        DriveV3Edits(put: put, remove: remove, contents: contents, dropContents: drop)
    }

    private func bytes(_ writes: [DriveV3Write]) throws -> Int {
        let input = try DriveV3Wire.input(
            writes, space: SpaceRef(uriString: DriveV3Mac.space), repo: DID(didString: "did:plc:alice")
        )
        return try JSONEncoder().encode(input).count
    }

    /// A file whose content records each describe `blocks` random blocks.
    private func file(_ records: Int, blocks: Int, _ keys: DriveV3Keys) async throws -> (DriveV3Item, [DriveV3Sealed]) {
        let version = UUID()
        var contents: [DriveV3Sealed] = []
        let blob = try await host.upload(Data(repeating: 1, count: 100))
        for index in 0..<records {
            var hashes = Data()
            for _ in 0..<blocks { hashes += SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
            let parts = stride(from: 0, to: blocks, by: 10).map {
                DriveV3Content.Part(key: Data(repeating: 1, count: 32), blocks: min(10, blocks - $0), blob: blob)
            }
            try contents.append(DriveV3Codec.seal(
                DriveV3Content(version: version, hashes: hashes, body: .parts(parts)), index: index, keys
            ))
        }
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let item = DriveV3Item(
            id: UUID(), parent: nil, name: "Film.mov", kind: .file, created: date, modified: date, starred: false,
            trashedAt: nil, versions: [DriveV3Version(
                id: version, date: date, size: Int64(records * blocks * DriveFormat.blockSize),
                content: contents.map { .init(repo: nil, key: $0.key, digest: $0.hash) }
            )]
        )
        return (item, contents)
    }

    @Test func aRenameIsOneSmallBatch() async throws {
        let (_, store, first) = try await created()
        let folders = (0..<10_000).map { DriveV3Author.folder("\($0)") }
        let state = try await store.commit(edits(folders), on: first)
        #expect(state.entries.count == 10_000)
        let before = await host.batches.count
        var renamed = folders[5_000]
        renamed.name = "Renamed"
        let after = try await store.commit(edits([renamed]), on: state)

        let batches = await host.batches
        #expect(batches.count == before + 1)
        let batch = try #require(batches.last)
        #expect(batch.map(\.kind) == [.item, .head, .head])
        guard case .update = batch[0], case .delete = batch[1], case .create = batch[2] else {
            Issue.record("Expected one update and a head swap")
            return
        }
        #expect(try bytes(batch) < 10_000)
        #expect(after.sequence == state.sequence + 1)
        #expect(after.entries[renamed.id] == .item(renamed))
        #expect(try await mac.store(host).sync(from: nil).entries == after.entries)
    }

    @Test func nothingToDoWritesNothing() async throws {
        let (_, store, state) = try await created()
        #expect(try await store.commit(edits(), on: state) == state)
        #expect(try await store.commit(edits(remove: [UUID()]), on: state) == state)
        #expect(await host.batches.count == 1)
    }

    @Test func ofTwoMacsExactlyOneWins() async throws {
        let (_, store, state) = try await created()
        let other = mac.store(host)
        _ = try await other.keys()
        let outcomes = await withTaskGroup(of: DriveError?.self) { group in
            for store in [store, other] {
                group.addTask {
                    do {
                        _ = try await store.commit(.init(
                            put: [DriveV3Author.folder("A")], remove: [], contents: [], dropContents: []
                        ), on: state)
                        return nil
                    } catch { return error as? DriveError ?? .cannotWrite }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(outcomes.filter { $0 == nil }.count == 1)
        #expect(outcomes.contains(.conflict))
        #expect(await host.stored(.item).count == 1)
        #expect(await host.stored(.head).count == 1)
    }

    @Test func aMacFarBehindIsRefused() async throws {
        let (author, store, old) = try await created()
        for name in ["A", "B", "C"] { try await author.put([DriveV3Author.folder(name)]) }
        let before = await host.batches.count
        await #expect(throws: DriveError.conflict) {
            try await store.commit(edits([DriveV3Author.folder("D")]), on: old)
        }
        #expect(await host.batches.count == before)
        #expect(await host.stored(.item).count == 3)
    }

    @Test func aLostResponseIsNotAppliedTwice() async throws {
        let (_, store, state) = try await created()
        await host.loseNextResponse()
        let after = try await store.commit(edits([DriveV3Author.folder("A")]), on: state)
        #expect(after.sequence == 2)
        #expect(await host.batches.count == 2)
        #expect(try await store.sync(from: after) == after)
    }

    @Test func aLostResponseFollowedByAnotherCommit() async throws {
        let (author, store, state) = try await created()
        let mine = DriveV3Author.folder("Mine"), theirs = DriveV3Author.folder("Theirs")
        let relay = DriveV3Interruption(host: host) { try await author.put([theirs]) }
        let shaky = DriveV3Store(space: DriveV3Mac.space, host: relay, vaultStore: mac.vaults, marks: mac.marks)
        await #expect(throws: DriveError.conflict) { try await shaky.commit(edits([mine]), on: state) }

        let synced = try await store.sync(from: state)
        #expect(synced.entries == [mine.id: .item(mine), theirs.id: .item(theirs)])
        let again = try await store.commit(edits([mine]), on: synced)
        #expect(again.entries == synced.entries)
        #expect(await host.stored(.item).count == 2)
    }

    @Test func aFailedCommitWithAnUnchangedHeadKeepsItsError() async throws {
        let (_, store, state) = try await created()
        await host.beforeNextApply { throw URLError(.timedOut) }
        await #expect(throws: URLError(.timedOut)) {
            try await store.commit(edits([DriveV3Author.folder("A")]), on: state)
        }
        #expect(await host.requests.filter { $0 == "apply" }.count == 2)
    }

    @Test func foldersComeBeforeTheirContents() async throws {
        let (author, store, state) = try await created()
        var items: [DriveV3Item] = [], parents: [UUID?] = [nil]
        for index in 0..<500 {
            let folder = DriveV3Author.folder("\(index)", in: parents[index / 4])
            parents.append(folder.id)
            items.append(folder)
        }
        let after = try await store.commit(edits(items.shuffled()), on: state)
        let batches = await host.batches.dropFirst()
        var present: Set<UUID> = []
        for batch in batches {
            #expect(batch.count <= 200)
            #expect(try bytes(batch) <= 900_000)
            var added: [DriveV3Item] = []
            for case .create(.item, let key, let record) in batch {
                guard case .item(let item) = try DriveV3Codec.entry(record, key: key, author.keys).0 else { continue }
                added.append(item)
            }
            present.formUnion(added.map(\.id))
            #expect(added.allSatisfy { $0.parent.map(present.contains) ?? true })
        }
        #expect(present.count == 500)

        // Removing them again never leaves an item without its folder.
        _ = try await store.commit(edits(remove: Set(items.map(\.id))), on: after)
        let parentOf = try Dictionary(uniqueKeysWithValues: items.map {
            try (author.keys.recordKey(.item, id: $0.id), $0.parent.map { try author.keys.recordKey(.item, id: $0) })
        })
        var left = Set(parentOf.keys)
        for batch in await host.batches.dropFirst(1 + batches.count) {
            for case .delete(.item, let key) in batch { left.remove(key) }
            #expect(left.allSatisfy { key in parentOf[key]!.map(left.contains) ?? true })
        }
        #expect(left.isEmpty)
        #expect(await host.stored(.item).isEmpty)
    }

    @Test func aSmallFileSharesABatchWithItsContent() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(1, blocks: 3, author.keys)
        _ = try await store.commit(edits([item], contents: contents), on: state)
        #expect(await host.batches.last?.map(\.kind) == [.content, .item, .head, .head])

        let after = try await store.commit(edits(remove: [item.id], drop: [contents[0].key]), on: store.sync(from: nil))
        #expect(after.entries.isEmpty)
        #expect(await host.stored(.content).isEmpty)
    }

    @Test func aVeryLargeVersionWritesItsContentFirst() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(3, blocks: 9_000, author.keys)
        let plan = try DriveV3Batches.plan(edits([item], contents: contents), on: state, author.keys)
        #expect(plan.map(\.movesHead) == [false, false, false, true])
        #expect(plan.map(\.contents.count) == [1, 1, 1, 0])
        let after = try await store.commit(edits([item], contents: contents), on: state)
        #expect(after.sequence == 2)
        for batch in await host.batches { #expect(try bytes(batch) <= 900_000) }
        #expect(await host.stored(.content).count == 3)
    }

    @Test func contentAlreadyStoredDoesNotBlockARetry() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(3, blocks: 9_000, author.keys)
        // The first content batch is stored, its answer is lost, and the connection then stays down.
        try await host.apply([.create(.content, key: contents[0].key, contents[0].record)])
        let after = try await store.commit(edits([item], contents: contents), on: state)
        #expect(after.entries[item.id] == .item(item))
        #expect(await host.stored(.content).count == 3)

        // Dropping a record that is already gone is not an error either.
        try await host.apply([.delete(.content, key: contents[1].key)])
        let empty = try await store.commit(edits(remove: [item.id], drop: Set(contents.map(\.key))), on: after)
        #expect(empty.entries.isEmpty)
        #expect(await host.stored(.content).isEmpty)
    }

    @Test func anItemCannotReferToMissingContent() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(1, blocks: 2, author.keys)
        await #expect(throws: DriveError.missing) { try await store.commit(edits([item]), on: state) }

        // One Mac deletes a file for good. Another then restores it from an older copy.
        let full = try await store.commit(edits([item], contents: contents), on: state)
        let empty = try await store.commit(edits(remove: [item.id], drop: [contents[0].key]), on: full)
        await #expect(throws: DriveError.missing) { try await store.commit(edits([item]), on: empty) }
    }

    @Test func contentStillInUseIsNeverDropped() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(1, blocks: 2, author.keys)
        let full = try await store.commit(edits([item], contents: contents), on: state)
        await #expect(throws: DriveError.invalidData) { try await store.commit(edits(drop: [contents[0].key]), on: full) }
    }

    @Test func droppingContentCompetesWithOtherCommits() async throws {
        let (author, store, state) = try await created()
        let (_, contents) = try await file(1, blocks: 2, author.keys)
        try await host.apply([.create(.content, key: contents[0].key, contents[0].record)])
        try await author.put([DriveV3Author.folder("A")])
        await #expect(throws: DriveError.conflict) { try await store.commit(edits(drop: [contents[0].key]), on: state) }
        #expect(await host.stored(.content).count == 1)
        let after = try await store.commit(edits(drop: [contents[0].key]), on: store.sync(from: nil))
        #expect(after.sequence == 3)
        #expect(await host.stored(.content).isEmpty)
    }

    @Test func contentsThatNewerItemsMayUseAreNotDropped() async throws {
        let (author, store, state) = try await created()
        let (_, contents) = try await file(1, blocks: 2, author.keys)
        try await host.apply([.create(.content, key: contents[0].key, contents[0].record)])
        let id = UUID()
        try await author.put([.unknown(id: id, plain: Data(#"{"id":"\#(id.uuidString)","kind":"link"}"#.utf8))])
        let current = try await store.sync(from: state)
        // This version can't tell whether the newer item uses these contents.
        await #expect(throws: DriveError.readOnly) {
            try await store.commit(edits(drop: [contents[0].key]), on: current)
        }
        #expect(await host.stored(.content).count == 1)
    }

    @Test func contentsInUseAreNeverRewritten() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(3, blocks: 9_000, author.keys)
        let after = try await store.commit(edits([item], contents: contents), on: state)
        // Sealing the same contents again gives the same keys and different bytes.
        var again = item
        let sealed = try contents.enumerated().map { index, content in
            try DriveV3Codec.seal(DriveV3Codec.content(
                content.record, ref: .init(repo: nil, key: content.key, digest: content.hash), author.keys
            ), index: index, author.keys)
        }
        again.versions[0] = DriveV3Version(
            id: item.versions[0].id, date: item.versions[0].date, size: item.versions[0].size,
            content: sealed.map { .init(repo: nil, key: $0.key, digest: $0.hash) }
        )
        #expect(sealed.map(\.key) == contents.map(\.key) && sealed.map(\.hash) != contents.map(\.hash))
        let before = await host.batches.count
        await #expect(throws: DriveError.invalidData) {
            try await store.commit(edits([again], contents: sealed), on: after)
        }
        #expect(await host.batches.count == before)
    }

    @Test func aMacBehindStoresNoContents() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(3, blocks: 9_000, author.keys)
        try await author.put([DriveV3Author.folder("A")])
        await #expect(throws: DriveError.conflict) { try await store.commit(edits([item], contents: contents), on: state) }
        #expect(await host.stored(.content).isEmpty)
    }

    @Test func contentWithoutItsItemIsRefused() async throws {
        let (author, store, state) = try await created()
        let (_, contents) = try await file(1, blocks: 2, author.keys)
        await #expect(throws: DriveError.invalidData) { try await store.commit(edits(contents: contents), on: state) }
    }

    @Test func itemsFromANewerVersionSurvive() async throws {
        let (author, store, _) = try await created()
        let id = UUID()
        let newer = DriveV3Entry.unknown(id: id, plain: Data(#"{"id":"\#(id.uuidString)","kind":"link"}"#.utf8))
        try await author.put([newer])
        let state = try await store.sync(from: nil), key = try author.keys.recordKey(.item, id: id)
        let after = try await store.commit(edits([DriveV3Author.folder("A")]), on: state)
        #expect(after.entries[id] == newer)
        #expect(after.hashes[key] == state.hashes[key])
        #expect(try await mac.store(host).sync(from: nil).entries[id] == newer)

        let date = Date(), clash = DriveV3Item(
            id: id, parent: nil, name: "x", kind: .folder, created: date, modified: date, starred: false,
            trashedAt: nil, versions: []
        )
        await #expect(throws: DriveError.readOnly) { try await store.commit(edits([clash]), on: after) }
        await #expect(throws: DriveError.readOnly) { try await store.commit(edits(remove: [id]), on: after) }
    }

    @Test func aPolicyChangeStopsTheCommit() async throws {
        let (_, store, state) = try await created()
        await host.failPolicy()
        await host.clearRequests()
        await #expect(throws: DriveError.wrongPolicy) {
            try await store.commit(edits([DriveV3Author.folder("A")]), on: state)
        }
        #expect(await host.requests == ["policy"])
    }

    @Test func incrementalItemSyncReadsConcurrentlyAndPropagatesCancellation() async throws {
        let (author, store, _) = try await created()
        let base = try await store.sync(from: nil)
        #expect(base.rev != nil)
        let added = (0..<8).map { DriveV3Author.folder("Folder-\($0)") }
        try await author.put(added)

        await host.clearRequests()
        await host.resetReadStats()
        await host.requireReadOverlap(2)
        await host.setReadDelay(.milliseconds(20))
        let synced = try await store.sync(from: base)
        #expect(synced.entries.count == 8)
        for folder in added {
            #expect(synced.entries[folder.id] == .item(folder))
        }
        #expect(await host.requests.contains("changes"))
        #expect(await host.mostReadsAtOnce > 1)
        #expect(await host.mostReadsAtOnce <= DriveBlockRunner.defaultMaxConcurrency)

        // Cancellation stops queued item reads promptly.
        let more = (8..<16).map { DriveV3Author.folder("Folder-\($0)") }
        try await author.put(more)
        await host.resetReadStats()
        await host.setReadDelay(.seconds(5))
        let task = Task { try await store.sync(from: synced) }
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

    @Test func reconcileProbesContentsAndDropsConcurrentlyAndPropagatesCancellation() async throws {
        let (author, store, state) = try await created()
        let (item, contents) = try await file(6, blocks: 2, author.keys)
        // Pre-store one content record so the first apply fails and triggers reconcile across all 6 keys.
        try await host.apply([.create(.content, key: contents[0].key, contents[0].record)])

        await host.resetReadStats()
        await host.requireReadOverlap(2)
        await host.setReadDelay(.milliseconds(20))
        let after = try await store.commit(edits([item], contents: contents), on: state)
        #expect(after.entries[item.id] == .item(item))
        #expect(await host.stored(.content).count == 6)
        #expect(await host.mostReadsAtOnce > 1)
        #expect(await host.mostReadsAtOnce <= DriveBlockRunner.defaultMaxConcurrency)

        // Dropping multiple content records when one is already gone also reconciles concurrently.
        try await host.apply([.delete(.content, key: contents[1].key)])
        await host.resetReadStats()
        await host.requireReadOverlap(2)
        await host.setReadDelay(.milliseconds(20))
        let empty = try await store.commit(edits(remove: [item.id], drop: Set(contents.map(\.key))), on: after)
        #expect(empty.entries.isEmpty)
        #expect(await host.stored(.content).isEmpty)
        #expect(await host.mostReadsAtOnce > 1)
        #expect(await host.mostReadsAtOnce <= DriveBlockRunner.defaultMaxConcurrency)

        // Cancellation during reconcile stops queued probes promptly.
        let (item2, contents2) = try await file(6, blocks: 2, author.keys)
        try await host.apply([.create(.content, key: contents2[0].key, contents2[0].record)])
        await host.resetReadStats()
        await host.setReadDelay(.seconds(5))
        let task = Task { try await store.commit(edits([item2], contents: contents2), on: empty) }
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

    @Test func multiBatchCommitReusesPolicyCacheWithinTTLAndInvalidatesOnLock() async throws {
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let store = mac.store(host)
        let state = try await store.create(recoveryCode: code)
        let folders = (0..<450).map { DriveV3Author.folder("F-\($0)") }

        await host.clearRequests()
        let after = try await store.commit(edits(folders), on: state)
        #expect(after.entries.count == 450)
        #expect(await host.batches.count >= 4)
        #expect(await host.requests.filter { $0 == "policy" }.count == 1)

        // Locking invalidates the cached policy so the next commit re-verifies and fails closed.
        await store.lock()
        try await store.unlock(recoveryCode: code)
        await host.failPolicy()
        await host.clearRequests()
        await #expect(throws: DriveError.wrongPolicy) {
            try await store.commit(edits([DriveV3Author.folder("AfterLock")]), on: after)
        }
        #expect(await host.requests == ["policy"])
    }

    @Test func policyCacheExpiresAfterTTLAndInvalidatesOnAuthError() async throws {
        let code = try DriveSpaceCipher.generateRecoveryCode()
        let store = DriveV3Store(
            space: DriveV3Mac.space,
            host: host,
            vaultStore: mac.vaults,
            marks: mac.marks,
            busyWaits: [.milliseconds(1)],
            lockRegistry: mac.lockRegistry,
            policyCacheTTL: .milliseconds(30)
        )
        let state = try await store.create(recoveryCode: code)

        await host.clearRequests()
        try await store.verifyPolicy()
        try await store.verifyPolicy()
        #expect(await host.requests.filter { $0 == "policy" }.count == 1)

        try await Task.sleep(for: .milliseconds(50))
        try await store.verifyPolicy()
        #expect(await host.requests.filter { $0 == "policy" }.count == 2)

        // An authorization error during apply invalidates the cached policy immediately.
        await host.beforeNextApply {
            throw ATProtoXRPCError(error: "Forbidden", statusCode: 403)
        }
        await #expect(throws: ATProtoXRPCError.self) {
            try await store.commit(edits([DriveV3Author.folder("Denied")]), on: state)
        }
        await host.failPolicy()
        await #expect(throws: DriveError.wrongPolicy) {
            try await store.verifyPolicy()
        }
        #expect(await host.requests.filter { $0 == "policy" }.count == 3)
    }
}

/// Stores the next batch, runs `then`, and reports a lost connection.
private struct DriveV3Interruption: DriveV3Host {
    let host: DriveV3FakeHost
    let then: @Sendable () async throws -> Void

    func checkPolicy() async throws { try await host.checkPolicy() }
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] { await host.list(kind, values: values) }
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? { try await host.read(kind, key: key) }
    func changes(since rev: String) async throws -> Set<String>? { await host.changes(since: rev) }
    func latestRev() async throws -> String? { try await host.latestRev() }
    func upload(_ bytes: Data) async throws -> Blob { try await host.upload(bytes) }
    func download(_ cid: String) async throws -> Data { try await host.download(cid) }

    func apply(_ writes: [DriveV3Write]) async throws {
        try await host.apply(writes)
        try await then()
        throw URLError(.networkConnectionLost)
    }
}
