import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

/// Cross the actual Petrel JSON boundary, including $bytes and $type, for every simulated Space call.
actor DriveTestSpace {
    private var records: [String: Data] = [:]
    private var policy: SpacePolicySummary = .personal
    private var dropReply = false
    private var refuseAfter: Int?

    func usePolicy(_ policy: SpacePolicySummary) { self.policy = policy }
    func loseNextCommitReply() { dropReply = true }
    func refuseWrites(after limit: Int?) { refuseAfter = limit }
    var recordCount: Int { records.count }

    nonisolated func drive(_ access: SpaceDriveStorage.Access = .personal) -> SpaceDriveStorage {
        SpaceDriveStorage(access: access, wire: .init(
            policy: { await self.policy },
            latest: { try await self.latest() },
            read: { try await self.read($0, $1) },
            create: { try await self.create($0, $1, $2) }
        ))
    }

    private func read(_ collection: String, _ key: String) throws -> ATProtocolUnknown {
        guard let data = records["\(collection)/\(key)"] else { throw DriveError.missing }
        return try JSONDecoder().decode(ATProtocolUnknown.self, from: data)
    }

    private func latest() throws -> SpaceDriveStorage.Record? {
        let prefix = SpaceDriveStorage.revisionCollection + "/"
        guard let path = records.keys.filter({ $0.hasPrefix(prefix) }).max() else { return nil }
        let key = String(path.dropFirst(prefix.count))
        return try .init(key: key, value: read(SpaceDriveStorage.revisionCollection, key))
    }

    private func create(_ collection: String, _ key: String, _ value: ATProtocolUnknown) throws {
        if let refuseAfter, records.count >= refuseAfter { throw DriveError.unsupportedServer }
        let path = "\(collection)/\(key)"
        guard records[path] == nil else { throw DriveError.conflict }
        let input = try ComAtprotoSpaceCreateRecord.Input(
            space: SpaceRef(uriString: "at:space/did:plc:ewvi7nxzyoun6zhxrhs64oiz/blue.catbird.drive.library/self"),
            repo: DID(didString: "did:plc:ewvi7nxzyoun6zhxrhs64oiz"), collection: NSID(nsidString: collection),
            rkey: RecordKey(keyString: key), validate: false, record: value
        )
        let json = try JSONEncoder().encode(input)
        guard json.count < 1_048_576 else { throw DriveError.tooLarge }
        let decoded = try JSONDecoder().decode(ComAtprotoSpaceCreateRecord.Input.self, from: json)
        records[path] = try JSONEncoder().encode(decoded.record)
        if dropReply && collection == SpaceDriveStorage.revisionCollection {
            dropReply = false
            throw URLError(.timedOut)
        }
    }
}

@Suite("Drive Space storage")
struct DriveSpaceTests {
    @Test func uploadSurvivesLostCommitResponseAndAnotherClientCanRecoverContents() async throws {
        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let first = server.drive()
        let second = server.drive()
        let bytes = Data(repeating: 0x77, count: DriveFormat.blockSize + 1)
        let url = try local.file("Photos/Frame.bin", bytes: bytes)
        await server.loseNextCommitReply()
        let result = try await DriveFiles.importItems([url], into: nil, catalog: first.load(), storage: first)
        let reloaded = try await second.load()
        #expect(reloaded == result.catalog)
        let current = try #require(reloaded.items.values.first?.current)
        #expect(try await DriveFiles.read(current, from: second, maximum: bytes.count) == bytes)
        var draft = reloaded
        _ = try draft.createFolder(named: "New", parent: nil)
        let updated = try await second.save(draft)
        await #expect(throws: DriveError.conflict) { try await first.save(reloaded) }
        #expect(try await first.load() == updated)
    }

    @Test func interruptedUploadResumesWithoutPartialPublication() async throws {
        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let drive = server.drive()
        let file = try local.file("movie.mov", bytes: Data(repeating: 12, count: DriveFormat.blockSize + 42))
        await server.refuseWrites(after: 1)
        await #expect(throws: DriveError.unsupportedServer) {
            try await DriveFiles.importItems([file], into: nil, catalog: DriveCatalog(), storage: drive)
        }
        #expect(try await drive.load().items.isEmpty)
        #expect(await server.recordCount == 1)
        await server.refuseWrites(after: nil)
        let result = try await DriveFiles.importItems([file], into: nil, catalog: DriveCatalog(), storage: drive)
        #expect(result.catalog.items.count == 1)
        #expect(await server.recordCount == 4)
    }

    @Test func personalPolicyIsRequiredAndReadersNeverWrite() async throws {
        let space = DriveTestSpace()
        let drive = space.drive()
        await space.usePolicy(.memberList(publicRead: false, publicWrite: false, allowedApps: [], publishPolicy: false, publishMembers: false))
        await #expect(throws: DriveError.wrongPolicy) { try await drive.load() }
        await #expect(throws: DriveError.wrongPolicy) { try await drive.store(Data([1])) }
        let outgoing = space.drive(.outgoing)
        let saved = try await DriveFiles.text("shared", named: "For you.txt", parent: nil, catalog: DriveCatalog(), storage: outgoing)
        let reader = space.drive(.reader)
        #expect(try await reader.load() == saved.catalog)
        await #expect(throws: DriveError.readOnly) { try await reader.store(Data([2])) }
        await #expect(throws: DriveError.readOnly) { try await reader.save(saved.catalog) }
        await space.usePolicy(.memberList(publicRead: true, publicWrite: false, allowedApps: [], publishPolicy: false, publishMembers: false))
        await #expect(throws: DriveError.wrongPolicy) { try await outgoing.store(Data([3])) }
    }

    @Test func changingPrivacyDuringUseCannotPublish() async throws {
        let space = DriveTestSpace()
        let drive = space.drive()
        let catalog = try await drive.load()
        _ = try await drive.store(Data([1, 2]))
        await space.usePolicy(.other("unsupported"))
        await #expect(throws: DriveError.wrongPolicy) { try await drive.save(catalog) }
        #expect(await space.recordCount == 1)
    }

    @Test func repeatedCursorNeverLooksLikeACompleteDrive() async throws {
        await #expect(throws: DriveError.invalidData) {
            try await SpaceDriveStorage.latestKey { _ in .init(cursor: "same", records: []) }
        }
    }

    @Test func onlyOwnersCanManageCopiesAndAnUnconfirmedRemovalFails() async throws {
        let alice = "did:plc:abcdefghijklmnopqrstuvwx"
        let bob = "did:plc:bcdefghijklmnopqrstuvwxy"
        let share = try SpaceRef(spaceDID: alice, spaceType: SpaceDriveStorage.shareType, skey: "copy")
        let privateDrive = try SpaceRef(spaceDID: alice, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let user = try DID(didString: bob)
        let issuer = try DID(didString: alice)
        @Sendable func access(_ ref: SpaceRef, _ owner: String) throws -> DriveShareAccess {
            try DriveShareAccess(ref: ref, owner: owner, validate: {}, list: { input in
                if input.cursor == nil { return .init(cursor: "page-2", members: [.init(did: issuer, read: true, write: true)]) }
                return .init(cursor: nil, members: [.init(did: user, read: true, write: false)])
            }, remove: { input in
                #expect(input.space == share)
                #expect(input.dids == [user])
            })
        }
        #expect(throws: DriveError.readOnly) { try access(share, bob) }
        #expect(throws: DriveError.readOnly) { try access(privateDrive, alice) }
        let owned = try access(share, alice)
        #expect(try await owned.members() == [SpaceMemberEntry(did: bob, read: true, write: false)])
        await #expect(throws: DriveError.readOnly) { try await owned.revoke(alice) }
        await #expect(throws: DriveError.unsupportedServer) { try await owned.revoke(bob) }
    }

    @Test func shareMembershipStopsOnPolicyChangesOrIncompletePagination() async throws {
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let share = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.shareType, skey: "copy")
        let broken = try DriveShareAccess(ref: share, owner: owner, validate: {}, list: { _ in
            .init(cursor: "repeated", members: [])
        }, remove: { _ in Issue.record("No change expected") })
        await #expect(throws: DriveError.invalidData) { try await broken.members() }
        let changed = try DriveShareAccess(ref: share, owner: owner, validate: { throw DriveError.wrongPolicy }, list: { _ in
            Issue.record("No list expected")
            return .init(cursor: nil, members: [])
        }, remove: { _ in Issue.record("No removal expected") })
        await #expect(throws: DriveError.wrongPolicy) { try await changed.revoke("did:plc:bcdefghijklmnopqrstuvwxy") }
    }

    @Test func multiBlockUploadCachesPolicyPerWindowAndRevalidatesOnCommit() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }

        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let policyCalls = Counter()
        let baseDrive = server.drive()
        let countedDrive = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: {
                    policyCalls.increment()
                    return try await baseDrive.wire.policy()
                },
                latest: baseDrive.wire.latest,
                read: baseDrive.wire.read,
                create: baseDrive.wire.create
            ),
            policyCacheTTL: .seconds(30)
        )

        var payload = Data(capacity: 6 * DriveFormat.blockSize + 17)
        for index in 0..<6 {
            payload.append(Data(repeating: UInt8(index + 1), count: DriveFormat.blockSize))
        }
        payload.append(Data(repeating: 0xAA, count: 17))
        let fileURL = try local.file("Large.bin", bytes: payload)

        let imported = try await DriveFiles.importItems([fileURL], into: nil, catalog: DriveCatalog(), storage: countedDrive)
        #expect(imported.catalog.items.count == 1)
        // One policy check for the multi-block upload window plus one re-validation on commit.
        #expect(policyCalls.count == 2)

        // Short expiration window re-checks policy after expiry and does not share across instances.
        let expiringCalls = Counter()
        let expiringDrive = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: {
                    expiringCalls.increment()
                    return try await baseDrive.wire.policy()
                },
                latest: baseDrive.wire.latest,
                read: baseDrive.wire.read,
                create: baseDrive.wire.create
            ),
            policyCacheTTL: .milliseconds(30)
        )
        _ = try await expiringDrive.store(Data([10, 11, 12]))
        _ = try await expiringDrive.store(Data([13, 14, 15]))
        #expect(expiringCalls.count == 1)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await expiringDrive.store(Data([16, 17, 18]))
        #expect(expiringCalls.count == 2)

        let separateDrive = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: {
                    expiringCalls.increment()
                    return try await baseDrive.wire.policy()
                },
                latest: baseDrive.wire.latest,
                read: baseDrive.wire.read,
                create: baseDrive.wire.create
            ),
            policyCacheTTL: .seconds(30)
        )
        _ = try await separateDrive.store(Data([19, 20, 21]))
        #expect(expiringCalls.count == 3)
    }

    @Test func boundedConcurrencyAndByteExactReassemblyForReadExportAndReplicaExchange() async throws {
        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Int64] = []
            func record(_ completed: Int64) { lock.withLock { values.append(completed) } }
            var recorded: [Int64] { lock.withLock { values } }
            func reset() { lock.withLock { values.removeAll() } }
        }

        actor TrackedStorage: DriveBlockStorage {
            private let inner: SpaceDriveStorage
            private var delayByKey: [String: Duration] = [:]
            private var defaultDelay: Duration = .milliseconds(25)
            private var activeGets = 0
            private var peakGets = 0
            private var activePuts = 0
            private var peakPuts = 0

            init(inner: SpaceDriveStorage) { self.inner = inner }

            func setDelays(_ delays: [String: Duration]) { delayByKey = delays }
            func resetStats() { peakGets = 0; peakPuts = 0 }
            func stats() -> (peakGets: Int, peakPuts: Int) { (peakGets, peakPuts) }

            func load() async throws -> DriveCatalog { try await inner.load() }
            func holds(_ key: String) async -> Bool { await inner.holds(key) }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
                try await inner.commit(catalog, replacing: before.revision)
                return catalog
            }

            func put(_ data: Data, key: String) async throws {
                activePuts += 1
                peakPuts = max(peakPuts, activePuts)
                defer { activePuts -= 1 }
                try await Task.sleep(for: delayByKey[key] ?? defaultDelay)
                try await inner.put(data, key: key)
            }

            func get(_ key: String) async throws -> Data {
                activeGets += 1
                peakGets = max(peakGets, activeGets)
                defer { activeGets -= 1 }
                try await Task.sleep(for: delayByKey[key] ?? defaultDelay)
                return try await inner.get(key)
            }
        }

        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let tracked = TrackedStorage(inner: server.drive())
        let progress = ProgressRecorder()

        var payload = Data(capacity: 10 * DriveFormat.blockSize + 123)
        var blockDelays: [String: Duration] = [:]
        for index in 0..<10 {
            var block = Data(repeating: UInt8(index + 1), count: DriveFormat.blockSize)
            block[0] = UInt8(index)
            block[block.count - 1] = UInt8(255 - index)
            payload.append(block)
            // Earlier blocks take longer so concurrent downloads complete out of order.
            blockDelays[DriveFormat.digest(block)] = .milliseconds(10 + (3 - (index % 4)) * 12)
        }
        let tail = Data((0..<123).map { UInt8($0) })
        payload.append(tail)
        blockDelays[DriveFormat.digest(tail)] = .milliseconds(10)
        await tracked.setDelays(blockDelays)

        let sourceURL = try local.file("MultiBlock.bin", bytes: payload)
        let imported = try await DriveFiles.importItems(
            [sourceURL],
            into: nil,
            catalog: DriveCatalog(),
            storage: tracked,
            progress: { done, _ in progress.record(done) }
        )
        let importStats = await tracked.stats()
        #expect(importStats.peakPuts <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(importStats.peakPuts > 1)
        #expect(progress.recorded.last == Int64(payload.count))
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })

        let itemID = try #require(imported.selection.first)
        let version = try #require(imported.catalog.items[itemID]?.current)

        await tracked.resetStats()
        let readBytes = try await DriveFiles.read(version, from: tracked, maximum: payload.count)
        let readStats = await tracked.stats()
        #expect(readBytes == payload)
        #expect(readStats.peakGets <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(readStats.peakGets > 1)

        await tracked.resetStats()
        progress.reset()
        let exportDir = local.root.appendingPathComponent("Export", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let exportedURL = try await DriveFiles.export(
            try imported.catalog.projection(of: [itemID]),
            from: tracked,
            to: exportDir,
            progress: { done, _ in progress.record(done) }
        )
        let exportStats = await tracked.stats()
        #expect(try Data(contentsOf: exportedURL) == payload)
        #expect(exportStats.peakGets <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(exportStats.peakGets > 1)
        #expect(progress.recorded.last == Int64(payload.count))
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })

        // Verify DriveReplica.exchange bounds concurrency on both download and upload phases.
        await tracked.resetStats()
        progress.reset()
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let replicaRoot = local.root.appendingPathComponent("Replica", isDirectory: true)
        let replica = DriveReplica(root: replicaRoot, account: owner)
        let synced = try await replica.sync(
            with: tracked,
            owner: owner,
            enable: true,
            progress: { done, _ in progress.record(done) }
        )
        let downloadStats = await tracked.stats()
        #expect(downloadStats.peakGets <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(downloadStats.peakGets > 1)
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })
        let syncedVersion = try #require(synced.catalog.items[itemID]?.current)
        #expect(try await DriveFiles.read(syncedVersion, from: replica, maximum: payload.count) == payload)

        // Add a second multi-block file offline and sync it up to remote.
        var secondPayload = Data(capacity: 8 * DriveFormat.blockSize + 55)
        for index in 0..<8 {
            secondPayload.append(Data(repeating: UInt8(index + 40), count: DriveFormat.blockSize))
        }
        secondPayload.append(Data(repeating: 0x5E, count: 55))
        let secondURL = try local.file("OfflineUpload.bin", bytes: secondPayload)
        _ = try await DriveFiles.importItems([secondURL], into: nil, catalog: synced.catalog, storage: replica)

        await tracked.resetStats()
        progress.reset()
        let pushed = try await replica.sync(
            with: tracked,
            owner: owner,
            progress: { done, _ in progress.record(done) }
        )
        let uploadStats = await tracked.stats()
        #expect(uploadStats.peakPuts <= DriveBlockRunner.defaultMaxConcurrency)
        #expect(uploadStats.peakPuts > 1)
        #expect(zip(progress.recorded, progress.recorded.dropFirst()).allSatisfy { $0 <= $1 })
        let pushedItem = try #require(pushed.catalog.items.values.first { $0.name == "OfflineUpload.bin" }?.current)
        #expect(try await DriveFiles.read(pushedItem, from: server.drive(), maximum: secondPayload.count) == secondPayload)
    }

    @Test func cancellingActiveMultiBlockTransferStopsQueuedBlocksAndPropagatesCancellation() async throws {
        actor GatedStorage: DriveBlockStorage {
            private let inner: SpaceDriveStorage
            private var started = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            init(inner: SpaceDriveStorage) { self.inner = inner }

            func waitForStarted(_ target: Int) async {
                if started >= target { return }
                await withCheckedContinuation { continuation in
                    if started >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }

            func startedCount() -> Int { started }

            func load() async throws -> DriveCatalog { try await inner.load() }
            func holds(_ key: String) async -> Bool { await inner.holds(key) }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
                try await inner.commit(catalog, replacing: before.revision)
                return catalog
            }
            func get(_ key: String) async throws -> Data { try await inner.get(key) }

            func put(_ data: Data, key: String) async throws {
                started += 1
                if started >= 2, let continuation = waitContinuation {
                    waitContinuation = nil
                    continuation.resume()
                }
                try await Task.sleep(for: .seconds(5))
                try await inner.put(data, key: key)
            }
        }

        let local = try DriveTestDirectory()
        defer { local.cleanUp() }
        let server = DriveTestSpace()
        let gated = GatedStorage(inner: server.drive())

        var payload = Data(capacity: 12 * DriveFormat.blockSize)
        for index in 0..<12 {
            payload.append(Data(repeating: UInt8(index + 1), count: DriveFormat.blockSize))
        }
        let fileURL = try local.file("Cancelled.bin", bytes: payload)

        let uploadTask = Task {
            try await DriveFiles.importItems([fileURL], into: nil, catalog: DriveCatalog(), storage: gated)
        }
        await gated.waitForStarted(2)
        uploadTask.cancel()

        do {
            _ = try await uploadTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await gated.startedCount() <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test func textSaveUsesBoundedConcurrencyPreservesBlockOrderAndPropagatesCancellation() async throws {
        actor TrackedTextStorage: DriveBlockStorage {
            private let inner: SpaceDriveStorage
            private var delayByKey: [String: Duration] = [:]
            private var defaultDelay: Duration = .milliseconds(20)
            private var activePuts = 0
            private var peakPuts = 0
            private var startedPuts = 0
            private var waitTarget = 0
            private var waitContinuation: CheckedContinuation<Void, Never>?

            init(inner: SpaceDriveStorage) { self.inner = inner }

            func setDelays(_ delays: [String: Duration], default defaultDelay: Duration = .milliseconds(20)) {
                delayByKey = delays
                self.defaultDelay = defaultDelay
            }
            func resetStats() { activePuts = 0; peakPuts = 0; startedPuts = 0 }
            func stats() -> (peakPuts: Int, startedPuts: Int) { (peakPuts, startedPuts) }

            func waitForStarted(_ target: Int) async {
                if startedPuts >= target { return }
                waitTarget = target
                await withCheckedContinuation { continuation in
                    if startedPuts >= target {
                        continuation.resume()
                    } else {
                        waitContinuation = continuation
                    }
                }
            }

            func load() async throws -> DriveCatalog { try await inner.load() }
            func holds(_ key: String) async -> Bool { await inner.holds(key) }
            func get(_ key: String) async throws -> Data { try await inner.get(key) }
            func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                        progress: @escaping DriveProgress) async throws -> DriveCatalog {
                try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
                try await inner.commit(catalog, replacing: before.revision)
                return catalog
            }

            func put(_ data: Data, key: String) async throws {
                startedPuts += 1
                activePuts += 1
                peakPuts = max(peakPuts, activePuts)
                if waitTarget > 0, startedPuts >= waitTarget, let continuation = waitContinuation {
                    waitContinuation = nil
                    waitTarget = 0
                    continuation.resume()
                }
                defer { activePuts -= 1 }
                try await Task.sleep(for: delayByKey[key] ?? defaultDelay)
                try await inner.put(data, key: key)
            }
        }

        let server = DriveTestSpace()
        let tracked = TrackedTextStorage(inner: server.drive())
        var chunks: [String] = []
        var delays: [String: Duration] = [:]
        for index in 0..<6 {
            let letter = Character(UnicodeScalar(65 + index)!)
            let chunk = String(repeating: letter, count: DriveFormat.blockSize)
            chunks.append(chunk)
            // Earlier blocks take longer so concurrent puts finish out of order.
            delays[DriveFormat.digest(Data(chunk.utf8))] = .milliseconds(10 + (5 - index) * 10)
        }
        let tail = "final-tail-block"
        chunks.append(tail)
        let fullText = chunks.joined()
        await tracked.setDelays(delays)

        let saved = try await DriveFiles.text(
            fullText,
            named: "LargeNote.txt",
            parent: nil,
            catalog: DriveCatalog(),
            storage: tracked
        )
        let stats = await tracked.stats()
        #expect(stats.peakPuts > 1)
        #expect(stats.peakPuts <= DriveBlockRunner.defaultMaxConcurrency)
        let id = try #require(saved.selection.first)
        let version = try #require(saved.catalog.items[id]?.current)
        #expect(version.blocks == chunks.map { DriveFormat.digest(Data($0.utf8)) })
        #expect(try await DriveFiles.read(version, from: server.drive(), maximum: fullText.utf8.count) == Data(fullText.utf8))

        // 4 MiB limit remains enforced.
        let oversized = String(repeating: "x", count: 4 * 1024 * 1024 + 1)
        await #expect(throws: DriveError.tooLarge) {
            try await DriveFiles.text(oversized, named: "TooBig.txt", parent: nil, catalog: saved.catalog, storage: tracked)
        }

        // Cancellation propagates promptly and bounds started puts.
        let cancelServer = DriveTestSpace()
        let gated = TrackedTextStorage(inner: cancelServer.drive())
        await gated.setDelays([:], default: .seconds(5))
        let task = Task {
            try await DriveFiles.text(fullText, named: "Cancelled.txt", parent: nil, catalog: DriveCatalog(), storage: gated)
        }
        await gated.waitForStarted(2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected cancellation propagation.
        }
        #expect(await gated.stats().startedPuts <= DriveBlockRunner.defaultMaxConcurrency)
    }

    @Test func commitRevUnchangedShortCircuitsLatestRevisionWithoutListScans() async throws {
        actor CallCounter {
            var listCalls = 0
            var commitCalls = 0
            var repoOpsCalls = 0
            func recordList() { listCalls += 1 }
            func recordCommit() { commitCalls += 1 }
            func recordRepoOps() { repoOpsCalls += 1 }
        }
        let counter = CallCounter()
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let rev = "3l3vbfz2zsk22"
        let storage = try SpaceDriveStorage.make(
            ref: ref,
            access: .personal,
            policy: { .personal },
            list: { _ in
                await counter.recordList()
                return .init(records: [])
            },
            get: { _ in throw DriveError.missing },
            create: { _ in throw DriveError.readOnly },
            getLatestCommit: { _ in
                await counter.recordCommit()
                return ComAtprotoSpaceGetLatestCommit.Output(
                    commit: ComAtprotoSpaceDefs.Commit(
                        ver: 1,
                        repo: try DID(didString: owner),
                        space: ref,
                        rev: try TID(tidString: rev),
                        data: Bytes(data: Data([1]))
                    )
                )
            },
            listRepoOps: { _ in
                await counter.recordRepoOps()
                throw DriveError.unsupportedServer
            }
        )

        let checkpoint = DriveRemoteCommitCheckpoint(commitRev: rev, revision: 42)
        let result = try await storage.withSyncPass(checkpoint: checkpoint) {
            try await storage.latestRevision()
        }
        #expect(result.value == 42)
        #expect(result.checkpoint == checkpoint)
        #expect(await counter.commitCalls == 1)
        #expect(await counter.listCalls == 0)
        #expect(await counter.repoOpsCalls == 0)
    }

    @Test func commitRevAdvanceUsesListRepoOpsWithoutScanningOlderPages() async throws {
        actor Probe {
            var commitRev = "3kq2w7hxyzs2a"
            var opsSince: [String: Set<String>] = [:]
            var latestCalls = 0
            var latestRevCalls = 0
            var repoOpsCalls = 0
            func setCommitRev(_ rev: String) { commitRev = rev }
            func setOps(since rev: String, keys: Set<String>) { opsSince[rev] = keys }
            func recordLatest() { latestCalls += 1 }
            func recordLatestRev() { latestRevCalls += 1 }
            func recordRepoOps() { repoOpsCalls += 1 }
        }
        let probe = Probe()
        let backing = DriveTestSpace()
        let writer = backing.drive()
        let rev1 = try await DriveFiles.text("one", named: "a.txt", parent: nil, catalog: DriveCatalog(), storage: writer)
        let rev2 = try await DriveFiles.text("two", named: "b.txt", parent: nil, catalog: rev1.catalog, storage: writer)
        await probe.setCommitRev("3kq2w7hxyzs2b")
        await probe.setOps(since: "3kq2w7hxyzs2a", keys: [SpaceDriveStorage.revisionKey(2)])

        let storage = SpaceDriveStorage(
            access: .personal,
            wire: .init(
                policy: { .personal },
                latest: {
                    await probe.recordLatest()
                    return try await writer.wire.latest()
                },
                read: { collection, key in
                    try await writer.wire.read(collection, key)
                },
                create: { collection, key, record in
                    try await writer.wire.create(collection, key, record)
                },
                latestRevisionNumber: {
                    await probe.recordLatestRev()
                    return try await writer.latestRevision()
                },
                latestCommitRev: {
                    await probe.commitRev
                },
                listRepoOps: { since in
                    await probe.recordRepoOps()
                    return await probe.opsSince[since]
                }
            )
        )

        let prior = DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2a", revision: 1)
        let pass = try await storage.withSyncPass(checkpoint: prior) {
            let discoveredRev = try await storage.latestRevision()
            let loaded = try await storage.load()
            return (discoveredRev, loaded)
        }
        #expect(pass.value.0 == 2)
        #expect(pass.value.1 == rev2.catalog)
        #expect(pass.checkpoint == DriveRemoteCommitCheckpoint(commitRev: "3kq2w7hxyzs2b", revision: 2))
        #expect(await probe.repoOpsCalls == 1)
        #expect(await probe.latestCalls == 0)
        #expect(await probe.latestRevCalls == 0)
    }

    @Test func listRepoOpsServerRefusalFallsBackToListRecordsWithLimit1000() async throws {
        actor Probe {
            var limits: [Int?] = []
            var repoOpsError: Error = ATProtoXRPCError(error: "full_repo_recovery_required", statusCode: 409)
            func recordLimit(_ limit: Int?) { limits.append(limit) }
            func setError(_ error: Error) { repoOpsError = error }
        }
        let probe = Probe()
        let owner = "did:plc:abcdefghijklmnopqrstuvwx"
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let storage = try SpaceDriveStorage.make(
            ref: ref,
            access: .personal,
            policy: { .personal },
            list: { input in
                await probe.recordLimit(input.limit)
                let record = try ComAtprotoSpaceListRecords.Record(
                    collection: NSID(nsidString: SpaceDriveStorage.revisionCollection),
                    rkey: RecordKey(keyString: SpaceDriveStorage.revisionKey(2)),
                    cid: CIDString(cidString: CID.fromBlob(Data([1])).string),
                    value: nil
                )
                return .init(cursor: nil, records: [record])
            },
            get: { _ in throw DriveError.missing },
            create: { _ in throw DriveError.readOnly },
            getLatestCommit: { _ in
                ComAtprotoSpaceGetLatestCommit.Output(
                    commit: ComAtprotoSpaceDefs.Commit(
                        ver: 1,
                        repo: try DID(didString: owner),
                        space: ref,
                        rev: try TID(tidString: "3l3vbfz2zsk23"),
                        data: Bytes(data: Data([1]))
                    )
                )
            },
            listRepoOps: { _ in
                throw await probe.repoOpsError
            }
        )

        let prior = DriveRemoteCommitCheckpoint(commitRev: "3l3vbfz2zsk22", revision: 1)
        let fallback = try await storage.withSyncPass(checkpoint: prior) {
            try await storage.latestRevision()
        }
        #expect(fallback.value == 2)
        #expect(fallback.checkpoint == DriveRemoteCommitCheckpoint(commitRev: "3l3vbfz2zsk23", revision: 2))
        #expect(await probe.limits == [SpaceDriveStorage.revisionPageSize])

        await probe.setError(ATProtoXRPCError(error: "Unauthorized", statusCode: 401))
        await #expect(throws: ATProtoXRPCError.self) {
            _ = try await storage.withSyncPass(checkpoint: prior) {
                try await storage.latestRevision()
            }
        }
    }

    @Test func createRecordMapsQuotaAndPayloadLimitErrors() {
        let quota = ATProtoXRPCError(error: "AccountBlobQuotaExceeded", message: "Quota exceeded", statusCode: 400)
        #expect(SpaceDriveStorage.mapCreateRecordError(quota) as? DriveError == .storageFull)

        let tooLargeByStatus = ATProtoXRPCError(error: "PayloadTooLarge", message: "Too large", statusCode: 413)
        #expect(SpaceDriveStorage.mapCreateRecordError(tooLargeByStatus) as? DriveError == .tooLarge)

        let tooLargeByName = ATProtoXRPCError(error: "BlobTooLarge", message: "Blob too large", statusCode: 400)
        #expect(SpaceDriveStorage.mapCreateRecordError(tooLargeByName) as? DriveError == .tooLarge)

        let forbidden = ATProtoXRPCError(error: "Forbidden", message: "Missing scope", statusCode: 403)
        #expect(SpaceDriveStorage.mapCreateRecordError(forbidden) as? DriveError == .uploadPermissionMissing)

        #expect(throws: DriveError.tooLarge) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 413, output: nil)
        }
        #expect(throws: DriveError.uploadPermissionMissing) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 403, output: nil)
        }
        #expect(throws: DriveError.invalidData) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 200, output: nil)
        }
        do {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 502, output: nil)
            Issue.record("Expected HTTP 502 error")
        } catch let xrpc as ATProtoXRPCError {
            #expect(xrpc.statusCode == 502)
            #expect(xrpc.error == "CreateRecordFailed")
        } catch {
            Issue.record("Expected ATProtoXRPCError, got \(error)")
        }
    }
}
