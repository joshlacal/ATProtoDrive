import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

/// One Mac with its own Keychain and files.
struct DriveV3Desk {
    let mac = DriveV3Mac()
    let host: DriveV3FakeHost
    let folder: URL
    var stateFile: URL { folder.appending(path: "state.json") }
    var journalFile: URL { folder.appending(path: "uploads.json") }

    init(_ host: DriveV3FakeHost, in root: URL, code: String? = nil) throws {
        self.host = host
        folder = root.appending(path: "Desk \(UUID().uuidString)")
        if let code { try mac.vaults.setRecoveryCode(code, for: DriveV3Mac.space) }
    }

    /// As after a restart: nothing in memory.
    func storage() throws -> DriveV3Storage {
        try DriveV3Storage(store: mac.store(host), vaultStore: mac.vaults, journal: DriveV3Journal(file: journalFile),
                           known: DriveV3StateFile(url: stateFile, space: DriveV3Mac.space))
    }
}

struct DriveV3StorageTests {
    private let host = DriveV3FakeHost()
    private let files: DriveTestDirectory
    private let desk: DriveV3Desk
    private let code: String

    init() throws {
        files = try DriveTestDirectory()
        desk = try DriveV3Desk(host, in: files.root)
        code = try DriveSpaceCipher.generateRecoveryCode()
    }

    private func created() async throws -> (DriveV3Storage, DriveCatalog) {
        let storage = try desk.storage()
        return try await (storage, storage.create(recoveryCode: code))
    }

    private static func bytes(_ count: Int, seed: Int = 1) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            for start in stride(from: 0, to: raw.count, by: 4096) {
                let value = UInt64(start) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(seed)
                withUnsafeBytes(of: value) { UnsafeMutableRawBufferPointer(rebasing: raw[start...]).copyBytes(from: $0.prefix(raw.count - start)) }
            }
        }
        return data
    }

    private func make(_ path: String, _ data: Data) throws -> URL {
        let url = files.root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func requests(_ name: String) async -> Int { await host.requests.filter { $0 == name }.count }

    @Test func aDriveRoundTrips() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        #expect(empty.revision == 1 && empty.items.isEmpty)
        let sizes = [0, 1, 393_216, 5_000_000]
        for size in sizes { _ = try make("Trip/Inner/\(size).bin", Self.bytes(size)) }
        let saved = try await DriveFiles.importItems([files.root.appending(path: "Trip")], into: nil, catalog: empty, storage: storage)
        #expect(try await storage.load() == saved.catalog)

        let other = try DriveV3Desk(host, in: files.root, code: code).storage()
        let seen = try await other.load()
        #expect(seen == saved.catalog)
        #expect(seen.items.count == 6)
        for size in sizes {
            let version = try #require(seen.items.values.first { $0.name == "\(size).bin" }?.current)
            var read = Data()
            for block in try await other.parts(of: version) { read += try await other.verified(block) }
            #expect(read == Self.bytes(size))
        }
    }

    @Test func aRenameSendsOneSmallBatch() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var draft = empty
        for number in 0..<10_000 { try draft.insert(DriveItem(name: "Folder \(number)", kind: .folder)) }
        let full = try await storage.save(draft, replacing: empty)
        #expect(full.items.count == 10_000)
        let before = await host.batches.count
        var renamed = full
        let id = try #require(full.items.keys.first)
        try renamed.rename(id, to: "New name")
        let after = try await storage.save(renamed, replacing: full)
        #expect(after.items[id]?.name == "New name")
        let batches = await host.batches
        #expect(batches.count == before + 1)
        let sent = try batches.last?.reduce(0) { total, write in
            switch write {
            case .create(_, _, let record), .update(_, _, let record): try total + JSONEncoder().encode(record).count
            case .delete: total
            }
        }
        #expect(try #require(sent) < 10_000)
    }

    @Test func anUnchangedDriveMakesOneRequest() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var draft = empty
        _ = try draft.createFolder(named: "Folder", parent: nil)
        let saved = try await storage.save(draft, replacing: empty)
        _ = try await storage.load()
        await host.clearRequests()
        #expect(try await storage.load() == saved)
        #expect(try await storage.latestRevision() == saved.revision)
        #expect(await host.requests == ["list head", "list head"])

        // After a restart the keys are read again too.
        await host.clearRequests()
        #expect(try await desk.storage().load() == saved)
        #expect(await host.requests == ["read vault", "list head"])
        let mode = try FileManager.default.attributesOfItem(atPath: desk.stateFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        // A damaged file, or one for another Space, only costs reading the list again.
        #expect(DriveV3StateFile(url: desk.stateFile, space: "at:space/did:plc:bob/blue.catbird.drive.library/main").read() == nil)
        try Data("{".utf8).write(to: desk.stateFile)
        #expect(try await desk.storage().load() == saved)
    }

    @Test func aLargeImportKeepsWhatLanded() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        for number in 0..<300 { _ = try make("Many/Sub \(number % 3)/\(number).txt", Data("file \(number)".utf8)) }
        let author = try await DriveV3Author(host, code: code)
        let many = files.root.appending(path: "Many")
        // The folders go first, then the files. Someone else saves after the first files.
        let applies = DriveV3Count(), host = host
        await host.beforeEachApply {
            if await applies.next() == 3 { try await author.put([DriveV3Author.folder("Elsewhere")]) }
        }
        let failure = try #require(await #expect(throws: DriveImportError.self) {
            try await DriveFiles.importItems([many], into: nil, catalog: empty, storage: storage)
        })
        await host.beforeEachApply(nil)
        let left = try await storage.load()
        // 300 files, their 3 folders and the one holding them. The folder from someone else is not counted.
        #expect(failure.reason as? DriveError == .conflict)
        #expect(failure.saved == left.items.count - 1 && failure.total == 304)
        let names = left.items.values.filter { !$0.isFolder }.map(\.name)
        #expect(!names.isEmpty && names.count < 300)
        #expect(Set(names).count == names.count)
        #expect(left.items.values.allSatisfy { $0.parent == nil || left.items[$0.parent ?? $0.id]?.isFolder == true })
        #expect(left.items.values.filter { $0.parent == nil }.map(\.name).sorted() == ["Elsewhere", "Many"])
        for item in left.items.values { if let version = item.current { #expect(try await storage.parts(of: version).count == 1) } }
    }

    @Test func aLargeImportStaysSmallInMemory() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let size = 300_000, data = Self.bytes(300_000)
        var draft = empty
        for number in 0..<150 {
            var bytes = data
            withUnsafeBytes(of: number) { bytes.replaceSubrange(0..<8, with: $0) }
            let key = DriveFormat.digest(bytes)
            try draft.insert(DriveItem(name: "\(number)", kind: .file, versions: [DriveVersion(size: Int64(size), blocks: [key])]))
        }
        /// Knows how much was read, and how much of that the server has.
        actor Meter: DriveReadable {
            let host: DriveV3FakeHost, data: Data
            var read = 0, most = 0
            init(host: DriveV3FakeHost, data: Data) { (self.host, self.data) = (host, data) }
            func get(_ block: DriveBlock) async throws -> Data {
                read += 1
                most = max(most, await read - host.stored(.content).count)
                guard let name = number(block.version.id) else { throw DriveError.missing }
                var bytes = data
                withUnsafeBytes(of: name) { bytes.replaceSubrange(0..<8, with: $0) }
                return bytes
            }
            var names: [UUID: Int] = [:]
            func know(_ catalog: DriveCatalog) {
                for item in catalog.items.values { if let id = item.current?.id { names[id] = Int(item.name) } }
            }
            private func number(_ id: UUID) -> Int? { names[id] }
        }
        let meter = Meter(host: host, data: data)
        await meter.know(draft)
        let saved = try await storage.save(draft, replacing: empty, from: meter)
        #expect(saved.items.count == 150)
        #expect(await meter.read == 150)
        #expect(await meter.most * size < 2_000_000)
    }

    @Test func duplicatesShareContents() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let one = try await DriveFiles.importItems([make("Big.bin", Self.bytes(5_000_000))], into: nil, catalog: empty, storage: storage)
        let original = try #require(one.selection.first)
        await host.clearRequests()
        let subset = try one.catalog.projection(of: [original])
        let two = try await DriveCopy.transfer(subset, from: storage, to: storage, catalog: one.catalog, parent: nil)
        #expect(await requests("upload") == 0)
        #expect(await host.stored(.content).count == 1)
        let copy = try #require(two.selection.first)

        var draft = two.catalog
        try draft.trash([original])
        try draft.deletePermanently([original])
        let left = try await storage.save(draft, replacing: two.catalog)
        let version = try #require(left.items[copy]?.current)
        let fresh = try DriveV3Desk(host, in: files.root, code: code).storage()
        _ = try await fresh.load()
        for block in try await fresh.parts(of: version) { _ = try await fresh.verified(block) }

        draft = left
        try draft.trash([copy])
        try draft.deletePermanently([copy])
        let none = try await storage.save(draft, replacing: left)
        #expect(none.items.isEmpty)
        let records = await host.stored(.content).count, items = await host.stored(.item).count
        #expect(records == 0 && items == 0)
    }

    @Test func twoNewItemsMayShareAVersion() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let source = DriveMemoryBlocks(Self.bytes(1_000))
        let version = DriveVersion(size: 1_000, blocks: source.keys)
        var draft = empty
        for name in ["One", "Two", "Three"] { try draft.insert(DriveItem(name: name, kind: .file, versions: [version])) }
        let recorder = DriveRecordingSource(source)
        let saved = try await storage.save(draft, replacing: empty, from: recorder)
        #expect(saved.items.count == 3)
        #expect(await host.stored(.content).count == 1)
        #expect(await recorder.asked.count == 1)
    }

    @Test func restoringAVersionReadsNothing() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let one = try await DriveFiles.importItems([make("A.bin", Self.bytes(1_000_000))], into: nil, catalog: empty, storage: storage)
        let id = try #require(one.selection.first), first = try #require(one.catalog.items[id]?.current)
        let two = try await DriveFiles.importItems([make("B.bin", Self.bytes(900_000, seed: 2))], into: nil, catalog: one.catalog,
                                                   storage: storage, replacing: id)
        await host.clearRequests()
        var draft = two.catalog
        try draft.restoreVersion(first.id, of: id)
        let recorder = DriveRecordingSource(DriveNoContents())
        let saved = try await storage.save(draft, replacing: two.catalog, from: recorder)
        #expect(await recorder.asked.isEmpty)
        #expect(await requests("upload") == 0)
        let current = try #require(saved.items[id]?.current)
        #expect(saved.items[id]?.versions.count == 3 && current.id != first.id)
        #expect(try await storage.blocks(of: current) == storage.blocks(of: first))
    }

    @Test func aNewVersionReusesUnchangedParts() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var data = Self.bytes(20_000_000)
        let one = try await DriveFiles.importItems([make("A.bin", data)], into: nil, catalog: empty, storage: storage)
        data[data.count - 1] ^= 1
        await host.clearRequests()
        _ = try await DriveFiles.importItems([make("B.bin", data)], into: nil, catalog: one.catalog, storage: storage,
                                             replacing: one.selection.first)
        #expect(await requests("upload") == 1)
    }

    @Test func importingAgainResumes() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let url = try make("Large.bin", Self.bytes(100 << 20))
        await host.setUploadsLeft(10)
        await #expect(throws: URLError.self) {
            try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: storage)
        }
        await host.setUploadsLeft(.max)
        await host.clearRequests()
        // The app was opened again, and the new item has new IDs.
        let saved = try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: desk.storage())
        #expect(saved.catalog.items.count == 1)
        #expect(await requests("upload") == 17)
        let v3Keys = try await desk.mac.store(host).keys()
        #expect(try await DriveV3Journal(file: desk.journalFile).recent(now: Date(), keys: v3Keys).isEmpty)
    }

    @Test func discardedPartsAreSentAgain() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let url = try make("Large.bin", Self.bytes(12_000_000))
        await host.setUploadsLeft(2)
        await #expect(throws: URLError.self) {
            try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: storage)
        }
        await host.setUploadsLeft(.max)
        for cid in await host.blobs.keys { await host.forgetBlob(cid) }
        let saved = try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: storage)
        #expect(saved.catalog.items.count == 1)
    }

    @Test func aBackupOfAV3DriveUsesTheSameFormat() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        let data = Self.bytes(1_000_000)
        let one = try await DriveFiles.importItems([make("A.bin", data)], into: nil, catalog: empty, storage: storage)
        var draft = one.catalog
        let id = try #require(one.selection.first), first = try #require(one.catalog.items[id]?.current)
        try draft.restoreVersion(first.id, of: id)
        let catalog = try await storage.save(draft, replacing: one.catalog)
        let backup = try LabyrinthFrames.generateCode()
        let result = try await DriveArchive.export(.drive(catalog, storage), code: backup, to: files.root)
        let restored = try DriveTestDirectory()
        defer { restored.cleanUp() }
        _ = try await DriveArchive.restore(result, code: backup, to: restored.disk, repositories: restored.root)
        let index = try await restored.disk.load()
        #expect(index.isListed)
        #expect(!String(decoding: try index.encoded(), as: UTF8.self).contains("copyOf"))
        #expect(index.items.values.first?.versions.count == 2)
        for version in index.items.values.flatMap(\.versions) {
            #expect(try await DriveFiles.read(version, from: restored.disk, maximum: data.count) == data)
        }
    }

    @Test func aStaleDraftIsRefused() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var draft = empty
        _ = try draft.createFolder(named: "Folder", parent: nil)
        _ = try await storage.save(draft, replacing: empty)
        await host.clearRequests()
        let url = try make("Large.bin", Self.bytes(5_000_000))
        await #expect(throws: DriveError.conflict) {
            try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: storage)
        }
        #expect(await requests("upload") == 0)
        #expect(await requests("apply") == 0)

        // Changed by another Mac, which this one hasn't noticed.
        let current = try await storage.load()
        try await DriveV3Author(host, code: code).put([DriveV3Author.folder("Elsewhere")])
        await host.clearRequests()
        await #expect(throws: DriveError.conflict) {
            try await DriveFiles.importItems([url], into: nil, catalog: current, storage: storage)
        }
        #expect(await requests("upload") == 0)
        #expect(await requests("apply") == 0)
    }

    @Test func lockingForgetsEverythingReadable() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var draft = empty
        _ = try draft.createFolder(named: "Folder", parent: nil)
        let saved = try await storage.save(draft, replacing: empty)
        #expect(try await storage.storedRecoveryCode() == code)
        #expect(try await storage.isEncrypted())
        try await storage.lockLocally()
        #expect(!FileManager.default.fileExists(atPath: desk.stateFile.path))
        await #expect(throws: DriveError.vaultLocked) { try await storage.load() }
        try await storage.unlock(with: code)
        #expect(try await storage.load() == saved)
        #expect(try await storage.newerItems() == 0)
    }

    @Test func siblingStorageInstancesImmediatelyRevokeKeysPartsAndMetadataOnLock() async throws {
        defer { files.cleanUp() }
        let (storageA, empty) = try await created()
        let fileURL = try make("Secret.bin", Self.bytes(DriveFormat.blockSize + 1_024, seed: 7))
        let imported = try await DriveFiles.importItems([fileURL], into: nil, catalog: empty, storage: storageA)

        // Sibling instance B shares the same Mac Keychain and SpaceVaultLockRegistry.
        let storageB = try desk.storage()
        let loaded = try await storageB.load()
        let version = try #require(loaded.items.values.first { $0.name == "Secret.bin" }?.current)
        let parts = try await storageB.parts(of: version)
        let firstBlock = try #require(parts.first)
        _ = try await storageB.get(firstBlock)

        #expect(await storageB.store.hasCachedKeysForTesting)
        #expect(await storageB.store.openedPartCountForTesting > 0)
        #expect(await storageB.hasCachedStateForTesting)
        #expect(await storageB.cachedVersionCountForTesting > 0)
        #expect(await storageB.cachedContentCountForTesting > 0)
        #expect(imported.catalog.items.count == 1)

        // Locking instance A immediately revokes instance B.
        try await storageA.lockLocally()

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storageB.store.keys()
        }
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storageB.load()
        }
        for _ in 0..<100 {
            let keysCleared = !(await storageB.store.hasCachedKeysForTesting)
            let partsCleared = await storageB.store.openedPartCountForTesting == 0
            let stateCleared = !(await storageB.hasCachedStateForTesting)
            let versionsCleared = await storageB.cachedVersionCountForTesting == 0
            let contentsCleared = await storageB.cachedContentCountForTesting == 0
            if keysCleared && partsCleared && stateCleared && versionsCleared && contentsCleared {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!(await storageB.store.hasCachedKeysForTesting))
        #expect(await storageB.store.openedPartCountForTesting == 0)
        #expect(!(await storageB.hasCachedStateForTesting))
        #expect(await storageB.cachedVersionCountForTesting == 0)
        #expect(await storageB.cachedContentCountForTesting == 0)
    }

    @Test func concurrentLockWhileAwaitingStoredVaultFailsClosedWithoutCachingKeys() async throws {
        defer { files.cleanUp() }
        let (_, _) = try await created()

        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let gate = DriveV3VaultReadGate()
        let gatedHost = DriveV3GatedVaultHost(inner: host, gate: gate)
        let store = DriveV3Store(
            space: DriveV3Mac.space,
            host: gatedHost,
            vaultStore: desk.mac.vaults,
            marks: desk.mac.marks,
            busyWaits: [.milliseconds(1)],
            lockRegistry: registry
        )

        let keysTask = Task {
            try await store.keys()
        }
        await gate.waitUntilEntered()
        registry.lockSpace(DriveV3Mac.space)
        await gate.release()

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await keysTask.value
        }
        #expect(!(await store.hasCachedKeysForTesting))
    }

    @Test func driveV3StorageAndStoreUnregisterFromLockRegistryOnDeallocation() async throws {
        defer { files.cleanUp() }
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let spaceURI = "at:space/did:plc:v3dealloc-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/main"

        do {
            let store = DriveV3Store(
                space: spaceURI,
                host: host,
                vaultStore: desk.mac.vaults,
                marks: desk.mac.marks,
                busyWaits: [.milliseconds(1)],
                lockRegistry: registry
            )
            let storage = try DriveV3Storage(
                store: store,
                vaultStore: desk.mac.vaults,
                journal: DriveV3Journal(file: desk.journalFile),
                known: nil,
                lockRegistry: registry
            )
            #expect(storage.spaceURI == spaceURI)
            #expect(registry.registeredCacheCount(for: spaceURI) == 2)
        }

        for _ in 0..<100 where registry.registeredCacheCount(for: spaceURI) != 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(registry.registeredCacheCount(for: spaceURI) == 0)
    }

    @Test func lockRegistryLockAllAndLockSpaceAliasAdvanceEpochsForAllRegisteredSpaces() async throws {
        defer { files.cleanUp() }
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let spaceA = "at:space/did:plc:lockalla-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/main"
        let spaceB = "at:space/did:plc:lockallb-\(UUID().uuidString.lowercased())/blue.catbird.drive.library/main"

        let storeA = DriveV3Store(space: spaceA, host: host, vaultStore: desk.mac.vaults, marks: desk.mac.marks, lockRegistry: registry)
        let storeB = DriveV3Store(space: spaceB, host: host, vaultStore: desk.mac.vaults, marks: desk.mac.marks, lockRegistry: registry)
        #expect(await storeA.space == spaceA)
        #expect(await storeB.space == spaceB)
        #expect(registry.registeredSpaceURIs().isSuperset(of: [spaceA, spaceB]))

        let epochA = registry.lock(spaceURI: spaceA)
        #expect(epochA == 1)
        #expect(registry.currentEpoch(for: spaceA) == 1)
        #expect(registry.currentEpoch(for: spaceB) == 0)

        registry.lockAll()
        #expect(registry.currentEpoch(for: spaceA) == 2)
        #expect(registry.currentEpoch(for: spaceB) == 1)
    }

    @Test func spaceDriveStorageMapsQuotaPermissionPayloadErrorsAndServerMessages() throws {
        let quotaErr = ATProtoXRPCError(error: "AccountBlobQuotaExceeded", message: "Quota exceeded", statusCode: 400)
        #expect(quotaErr.serverMessage == "Quota exceeded")
        #expect(SpaceDriveStorage.mapCreateRecordError(quotaErr) as? DriveError == .storageFull)

        let forbiddenErr = ATProtoXRPCError(error: "Forbidden", message: "Missing upload scope", statusCode: 403)
        #expect(SpaceDriveStorage.mapCreateRecordError(forbiddenErr) as? DriveError == .uploadPermissionMissing)

        let payloadErr = ATProtoXRPCError(error: "PayloadTooLarge", message: "Too big", statusCode: 413)
        #expect(SpaceDriveStorage.mapCreateRecordError(payloadErr) as? DriveError == .tooLarge)

        let blobTooLarge = ATProtoXRPCError(error: "BlobTooLarge", message: "Exceeds limit", statusCode: 400)
        #expect(SpaceDriveStorage.mapCreateRecordError(blobTooLarge) as? DriveError == .tooLarge)

        #expect(throws: DriveError.tooLarge) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 413, output: nil)
        }
        #expect(throws: DriveError.uploadPermissionMissing) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 403, output: nil)
        }
        #expect(throws: DriveError.invalidData) {
            _ = try SpaceDriveStorage.unwrapCreateRecordResponse(status: 200, output: nil)
        }
    }

    @Test func evictedInFlightPartDownloadIsStillCancelledOnVaultLock() async throws {
        defer { files.cleanUp() }
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let gate = DriveV3DownloadGate()
        let gatedHost = DriveV3GatedDownloadHost(inner: host, gate: gate)
        let store = DriveV3Store(
            space: DriveV3Mac.space,
            host: gatedHost,
            vaultStore: desk.mac.vaults,
            marks: desk.mac.marks,
            busyWaits: [.milliseconds(1)],
            lockRegistry: registry
        )

        // Start 5 concurrent part downloads (> maximumOpenedParts == 4) so part 0 is evicted while still in-flight.
        let parts: [DriveV3Content.Part] = (0..<5).map { idx in
            let cid = CID.fromBlob(Data(repeating: UInt8(idx + 1), count: 32))
            let blob = Blob(ref: ATProtoLink(cid: cid), mimeType: "application/octet-stream", size: 32)
            return DriveV3Content.Part(key: Data(repeating: UInt8(idx + 10), count: 32), blocks: 1, blob: blob)
        }
        let evictedCID = try #require(parts[0].blob.ref?.cid.string)

        let evictedTask = Task {
            try await store.opened(parts[0])
        }
        await gate.waitUntilStartedCount(1)

        let otherTasks = parts.dropFirst().map { part in
            Task { try await store.opened(part) }
        }
        await gate.waitUntilStartedCount(parts.count)

        // Evicted part 0 is no longer in `openedParts`, yet lockSpace must still cancel its in-flight download.
        registry.lockSpace(DriveV3Mac.space)

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await evictedTask.value
        }
        for task in otherTasks {
            await #expect(throws: DriveError.vaultLocked) {
                _ = try await task.value
            }
        }
        let cancelled = await gate.cancelledCIDs
        #expect(cancelled.contains(evictedCID))
    }

    @Test func concurrentLockDuringCommitDoesNotRepopulateStateOrRewriteKnownFile() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        var draft = empty
        _ = try draft.createFolder(named: "TopSecretFolder", parent: nil)

        await host.beforeNextApply {
            try await storage.lockLocally()
        }

        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.save(draft, replacing: empty)
        }
        #expect(!(await storage.hasCachedStateForTesting))
        #expect(await storage.cachedVersionCountForTesting == 0)
        #expect(!FileManager.default.fileExists(atPath: desk.stateFile.path))

        // Direct remember with stale epochs must also refuse to cache state or rewrite `known`.
        let staleState = DriveV3State(sequence: 99, rev: nil, entries: [:], hashes: [:])
        await storage.remember(staleState, localEpoch: 0, registryEpoch: 0)
        #expect(!(await storage.hasCachedStateForTesting))
        #expect(!FileManager.default.fileExists(atPath: desk.stateFile.path))
    }

    @Test func concurrentLockDuringCleanUpDoesNotRepopulateStateOrRewriteKnownFile() async throws {
        defer { files.cleanUp() }
        let (_, _) = try await created()
        let registry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())
        let lockHook = DriveV3CleanUpLockHook()
        let gatedHost = DriveV3GatedListHost(inner: host, lockHook: lockHook)
        let store = DriveV3Store(
            space: DriveV3Mac.space,
            host: gatedHost,
            vaultStore: desk.mac.vaults,
            marks: desk.mac.marks,
            busyWaits: [.milliseconds(1)],
            lockRegistry: registry
        )
        let storage = try DriveV3Storage(
            store: store,
            vaultStore: desk.mac.vaults,
            journal: DriveV3Journal(file: desk.journalFile),
            known: DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space),
            lockRegistry: registry
        )
        _ = try await storage.load()
        #expect(await storage.hasCachedStateForTesting)
        #expect(FileManager.default.fileExists(atPath: desk.stateFile.path))

        await lockHook.setAction {
            try await storage.lockLocally()
        }

        let seenFile = desk.folder.appending(path: "unused-seen.json")
        await #expect(throws: DriveError.vaultLocked) {
            _ = try await storage.cleanUp(seen: seenFile, now: Date())
        }
        #expect(!(await storage.hasCachedStateForTesting))
        #expect(await storage.cachedVersionCountForTesting == 0)
        #expect(!FileManager.default.fileExists(atPath: desk.stateFile.path))
    }

    @Test func multiBatchCommitCoalescesStateSnapshotWritesOnSuccessAndPartialFailure() async throws {
        defer { files.cleanUp() }
        let (storage, empty) = try await created()
        for number in 0..<220 {
            _ = try make("Coalesced/Sub \(number % 2)/\(number).txt", Data("file \(number)".utf8))
        }
        let folderURL = files.root.appending(path: "Coalesced")
        let writesBefore = await storage.stateFileWriteCountForTesting
        let batchesBefore = await host.batches.count

        let imported = try await DriveFiles.importItems([folderURL], into: nil, catalog: empty, storage: storage)
        #expect(await host.batches.count - batchesBefore >= 3)
        #expect(await storage.stateFileWriteCountForTesting == writesBefore + 1)
        #expect(!(await storage.hasPendingStateSnapshotForTesting))
        #expect(DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space).read()?.sequence == imported.catalog.revision)

        // Partial-commit failure flushes the landed state snapshot once on exit.
        for number in 0..<220 {
            _ = try make("Partial/Sub \(number % 2)/\(number).txt", Data("partial \(number)".utf8))
        }
        let partialURL = files.root.appending(path: "Partial")
        let author = try await DriveV3Author(host, code: code)
        let applies = DriveV3Count(), host = host
        await host.beforeEachApply {
            if await applies.next() == 3 {
                try await author.put([DriveV3Author.folder("Concurrent")])
            }
        }
        let writesBeforePartial = await storage.stateFileWriteCountForTesting
        await #expect(throws: DriveImportError.self) {
            try await DriveFiles.importItems([partialURL], into: nil, catalog: imported.catalog, storage: storage)
        }
        await host.beforeEachApply(nil)
        #expect(await storage.stateFileWriteCountForTesting == writesBeforePartial + 1)
        #expect(!(await storage.hasPendingStateSnapshotForTesting))
        let persisted = try #require(DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space).read())
        #expect(persisted.sequence > imported.catalog.revision)
    }

    @Test func lockingDuringMultiBatchCommitCancelsPendingSnapshotAndClearsJournalCache() async throws {
        defer { files.cleanUp() }
        let journal = try DriveV3Journal(file: desk.journalFile)
        let storage = DriveV3Storage(
            store: desk.mac.store(host),
            vaultStore: desk.mac.vaults,
            journal: journal,
            known: DriveV3StateFile(url: desk.stateFile, space: DriveV3Mac.space)
        )
        let empty = try await storage.create(recoveryCode: code)
        let keys = try await storage.store.keys()
        let blob = Blob(type: "blob", ref: nil, mimeType: "application/octet-stream", size: 16)
        try await journal.add(
            DriveV3Upload(
                version: UUID(), firstBlock: 0, hashes: Data(repeating: 0xAA, count: 32),
                key: Data(repeating: 0xBB, count: 32), blob: blob
            ),
            keys: keys
        )
        #expect(await journal.cachedUnwrappedCountForTesting == 1)

        // Two-batch commit: batch 1 commits folder (staging pending snapshot), batch 2 locks before file apply.
        let fileURL = try make("Locked/File.txt", Data("secret".utf8))
        let applies = DriveV3Count()
        await host.beforeEachApply {
            if await applies.next() == 2 {
                try await storage.lockLocally()
            }
        }
        await #expect(throws: DriveError.vaultLocked) {
            try await DriveFiles.importItems([fileURL.deletingLastPathComponent()], into: nil, catalog: empty, storage: storage)
        }
        await host.beforeEachApply(nil)
        #expect(!(await storage.hasCachedStateForTesting))
        #expect(!(await storage.hasPendingStateSnapshotForTesting))
        #expect(!FileManager.default.fileExists(atPath: desk.stateFile.path))
        #expect(await journal.cachedUnwrappedCountForTesting == 0)
    }
}

private actor DriveV3VaultReadGate {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func enterAndWait() async {
        entered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                releaseWaiter = continuation
            }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            if entered {
                continuation.resume()
            } else {
                enteredWaiter = continuation
            }
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private struct DriveV3GatedVaultHost: DriveV3Host {
    let inner: DriveV3FakeHost
    let gate: DriveV3VaultReadGate

    func checkPolicy() async throws { try await inner.checkPolicy() }
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] { await inner.list(kind, values: values) }
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        if kind == .vault && key == DriveV3Vault.recordKey {
            await gate.enterAndWait()
        }
        return try await inner.read(kind, key: key)
    }
    func changes(since rev: String) async throws -> Set<String>? { await inner.changes(since: rev) }
    func latestRev() async throws -> String? { try await inner.latestRev() }
    func apply(_ writes: [DriveV3Write]) async throws { try await inner.apply(writes) }
    func upload(_ bytes: Data) async throws -> Blob { try await inner.upload(bytes) }
    func download(_ cid: String) async throws -> Data { try await inner.download(cid) }
}

actor DriveV3Count {
    private var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private actor DriveV3DownloadGate {
    private var started: Set<String> = []
    private(set) var cancelledCIDs: Set<String> = []
    private var waiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func markStarted(_ cid: String) {
        started.insert(cid)
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if started.count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    func markCancelled(_ cid: String) {
        cancelledCIDs.insert(cid)
    }

    func waitUntilStartedCount(_ target: Int) async {
        if started.count >= target { return }
        await withCheckedContinuation { continuation in
            if started.count >= target {
                continuation.resume()
            } else {
                waiters.append((target: target, continuation: continuation))
            }
        }
    }
}

private struct DriveV3GatedDownloadHost: DriveV3Host {
    let inner: DriveV3FakeHost
    let gate: DriveV3DownloadGate

    func checkPolicy() async throws { try await inner.checkPolicy() }
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] { await inner.list(kind, values: values) }
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? { try await inner.read(kind, key: key) }
    func changes(since rev: String) async throws -> Set<String>? { await inner.changes(since: rev) }
    func latestRev() async throws -> String? { try await inner.latestRev() }
    func apply(_ writes: [DriveV3Write]) async throws { try await inner.apply(writes) }
    func upload(_ bytes: Data) async throws -> Blob { try await inner.upload(bytes) }
    func download(_ cid: String) async throws -> Data {
        await gate.markStarted(cid)
        do {
            try await Task.sleep(for: .seconds(30))
        } catch is CancellationError {
            await gate.markCancelled(cid)
            throw CancellationError()
        }
        return try await inner.download(cid)
    }
}

private actor DriveV3CleanUpLockHook {
    private var action: (@Sendable () async throws -> Void)?

    func setAction(_ action: (@Sendable () async throws -> Void)?) {
        self.action = action
    }

    func takeAction() -> (@Sendable () async throws -> Void)? {
        defer { action = nil }
        return action
    }
}

private struct DriveV3GatedListHost: DriveV3Host {
    let inner: DriveV3FakeHost
    let lockHook: DriveV3CleanUpLockHook

    func checkPolicy() async throws { try await inner.checkPolicy() }
    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        if kind == .content && !values, let action = await lockHook.takeAction() {
            try await action()
        }
        return await inner.list(kind, values: values)
    }
    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? { try await inner.read(kind, key: key) }
    func changes(since rev: String) async throws -> Set<String>? { await inner.changes(since: rev) }
    func latestRev() async throws -> String? { try await inner.latestRev() }
    func apply(_ writes: [DriveV3Write]) async throws { try await inner.apply(writes) }
    func upload(_ bytes: Data) async throws -> Blob { try await inner.upload(bytes) }
    func download(_ cid: String) async throws -> Data { try await inner.download(cid) }
}
