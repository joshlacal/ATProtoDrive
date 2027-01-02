import Darwin
import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@Suite("Recent repository store")
struct RecentRepositoryStoreTests {
    @MainActor
    @Test("recents use a versioned envelope, dedupe, and restore without production preferences")
    func recentRepositoryPersistence() async throws {
        let persistence = MemoryRecentRepositoryPersistence()
        let first = RecentRepositoryStore(persistence: persistence, maximumCount: 2)
        let summary = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: ResolvedRepository.fixture.did,
            lastOpenedAt: .distantPast
        )
        await first.remember(summary)
        let newestDate = Date(timeIntervalSince1970: 1_787_488_496)
        await first.remember(.init(
            did: summary.did,
            handle: summary.handle,
            pdsURL: summary.pdsURL,
            sourceAccountDID: summary.sourceAccountDID,
            lastOpenedAt: newestDate
        ))
        let encoded = try #require(await persistence.data)
        #expect(try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: encoded).version == 1)

        let restored = RecentRepositoryStore(persistence: persistence, maximumCount: 2)
        await restored.restore()
        #expect(restored.entries.count == 1)
        #expect(restored.entries[0].lastOpenedAt == newestDate)
    }

    @MainActor
    @Test("recents cap by newest and account cleanup preserves anonymous history")
    func recentRepositoryQualificationAndCap() async {
        let store = RecentRepositoryStore(
            persistence: MemoryRecentRepositoryPersistence(),
            maximumCount: 2
        )
        let did = ResolvedRepository.fixture.did
        let anonymous = OpenedRepositorySummary(
            did: did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: Date(timeIntervalSince1970: 30)
        )
        let accountQualified = OpenedRepositorySummary(
            did: did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: did,
            lastOpenedAt: Date(timeIntervalSince1970: 20)
        )
        await store.remember(.init(
            did: ResolvedRepository.secondFixture.did,
            handle: nil,
            pdsURL: ResolvedRepository.secondFixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: Date(timeIntervalSince1970: 10)
        ))
        await store.remember(accountQualified)
        await store.remember(anonymous)
        #expect(store.entries.map(\.id) == [anonymous.id, accountQualified.id])
        await store.removeEntries(sourceAccountDID: did)
        #expect(store.entries.map(\.id) == [anonymous.id])
    }

    @Test("file persistence failure keeps old envelope and retry replaces with new envelope")
    func filePersistenceFailureKeepsOldEnvelope() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("RecentRepositories-v1.json")
        let initialData = try JSONEncoder().encode(RecentRepositoryEnvelope(version: 1, entries: []))
        try initialData.write(to: fileURL)

        final class ThrowingFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var _shouldThrow = true
            var shouldThrow: Bool {
                get {
                    lock.lock()
                    defer { lock.unlock() }
                    return _shouldThrow
                }
                set {
                    lock.lock()
                    defer { lock.unlock() }
                    _shouldThrow = newValue
                }
            }
        }
        let flag = ThrowingFlag()

        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL) { data, url in
            if flag.shouldThrow {
                throw NSError(domain: "test", code: -1, userInfo: nil)
            }
            try data.write(to: url, options: .atomic)
        }

        let store = await RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        let summary = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: nil,
            lastOpenedAt: Date()
        )
        await store.remember(summary)
        let storeFailure = await store.failure
        #expect(storeFailure != nil)

        // Old file unchanged and valid
        let diskData = try Data(contentsOf: fileURL)
        let diskEnvelope = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: diskData)
        #expect(diskEnvelope.entries.isEmpty)

        // Retry succeeds
        flag.shouldThrow = false
        await store.remember(summary)
        let retryFailure = await store.failure
        #expect(retryFailure == nil)

        let newDiskData = try Data(contentsOf: fileURL)
        let newDiskEnvelope = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: newDiskData)
        #expect(newDiskEnvelope.entries.count == 1)
    }

    @Test("file persistence enforces 0o700 directory, 0o600 file, and isExcludedFromBackup on save")
    func filePersistenceEnforcesPrivateStorageOnSave() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentRepositoryPrivateSave-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeDir = root.appendingPathComponent("ATProtoDrive", isDirectory: true)
        let fileURL = storeDir.appendingPathComponent("RecentRepositories-v1.json", isDirectory: false)
        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL)
        let envelope = RecentRepositoryEnvelope(
            version: 1,
            entries: [
                OpenedRepositorySummary(
                    did: ResolvedRepository.fixture.did,
                    handle: "alice.test",
                    pdsURL: ResolvedRepository.fixture.pdsURL,
                    sourceAccountDID: ResolvedRepository.fixture.did,
                    lastOpenedAt: Date(timeIntervalSince1970: 1_787_488_496)
                )
            ]
        )
        let payload = try JSONEncoder().encode(envelope)
        try await persistence.saveAtomically(payload)

        let fm = FileManager.default
        let dirMode = try fm.attributesOfItem(atPath: storeDir.path)[.posixPermissions] as? Int
        let fileMode = try fm.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        let dirExcluded = try URL(fileURLWithPath: storeDir.path, isDirectory: true)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let fileExcluded = try URL(fileURLWithPath: fileURL.path, isDirectory: false)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup

        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        #expect(dirExcluded == true)
        #expect(fileExcluded == true)
    }

    @Test("file persistence tightens legacy 0o755/0o644 backup-included files on load")
    func filePersistenceTightensLegacyPermissionsOnLoad() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentRepositoryLegacyHarden-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        let storeDir = root.appendingPathComponent("LegacyATProtoDrive", isDirectory: true)
        try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let fileURL = storeDir.appendingPathComponent("RecentRepositories-v1.json", isDirectory: false)

        let summary = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: ResolvedRepository.fixture.did,
            lastOpenedAt: Date(timeIntervalSince1970: 1_787_488_496)
        )
        let payload = try JSONEncoder().encode(RecentRepositoryEnvelope(version: 1, entries: [summary]))
        try payload.write(to: fileURL, options: [.atomic])

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: storeDir.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        var dirResource = URLResourceValues()
        dirResource.isExcludedFromBackup = false
        var mutableDir = URL(fileURLWithPath: storeDir.path, isDirectory: true)
        try mutableDir.setResourceValues(dirResource)
        var fileResource = URLResourceValues()
        fileResource.isExcludedFromBackup = false
        var mutableFile = URL(fileURLWithPath: fileURL.path, isDirectory: false)
        try mutableFile.setResourceValues(fileResource)

        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL)
        let loadedData = try #require(try await persistence.load())
        let decoded = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: loadedData)
        #expect(decoded.version == 1)
        #expect(decoded.entries == [summary])

        let dirMode = try fm.attributesOfItem(atPath: storeDir.path)[.posixPermissions] as? Int
        let fileMode = try fm.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        let dirExcluded = try URL(fileURLWithPath: storeDir.path, isDirectory: true)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let fileExcluded = try URL(fileURLWithPath: fileURL.path, isDirectory: false)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup

        #expect(dirMode == 0o700)
        #expect(fileMode == 0o600)
        #expect(dirExcluded == true)
        #expect(fileExcluded == true)
    }

    @Test("file persistence rejects symlinks, FIFOs, directories, and oversized files")
    func filePersistenceRejectsUnsafeTargetsAndOversizedFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentRepositorySafeReads-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Live symlink to a valid envelope: rejected without modifying target.
        let targetFile = root.appendingPathComponent("target.json", isDirectory: false)
        let validPayload = try JSONEncoder().encode(RecentRepositoryEnvelope(version: 1, entries: []))
        try validPayload.write(to: targetFile)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: targetFile.path)
        let liveLink = root.appendingPathComponent("live-link.json", isDirectory: false)
        try fm.createSymbolicLink(at: liveLink, withDestinationURL: targetFile)
        await #expect(throws: PrivateFileStorage.ReadError.unsupportedFile) {
            _ = try await FileRecentRepositoryPersistence(fileURL: liveLink).load()
        }
        let targetMode = try fm.attributesOfItem(atPath: targetFile.path)[.posixPermissions] as? Int
        #expect(targetMode == 0o644)

        // 2. Dangling symlink: rejected cleanly.
        let danglingLink = root.appendingPathComponent("dangling-link.json", isDirectory: false)
        try fm.createSymbolicLink(
            at: danglingLink,
            withDestinationURL: root.appendingPathComponent("missing.json", isDirectory: false)
        )
        await #expect(throws: PrivateFileStorage.ReadError.unsupportedFile) {
            _ = try await FileRecentRepositoryPersistence(fileURL: danglingLink).load()
        }

        // 3. FIFO: rejected without blocking.
        let fifoURL = root.appendingPathComponent("recents.fifo", isDirectory: false)
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        await #expect(throws: PrivateFileStorage.ReadError.unsupportedFile) {
            _ = try await FileRecentRepositoryPersistence(fileURL: fifoURL).load()
        }

        // 4. Directory at file path: rejected cleanly.
        let dirAtFilePath = root.appendingPathComponent("dir-as-file.json", isDirectory: true)
        try fm.createDirectory(at: dirAtFilePath, withIntermediateDirectories: true)
        await #expect(throws: PrivateFileStorage.ReadError.unsupportedFile) {
            _ = try await FileRecentRepositoryPersistence(fileURL: dirAtFilePath).load()
        }

        // 5. Oversized file: rejected cleanly and surfaced by RecentRepositoryStore.restore().
        let oversizedURL = root.appendingPathComponent("oversized.json", isDirectory: false)
        let oversizedData = Data(repeating: 0x20, count: FileRecentRepositoryPersistence.maximumFileBytes + 1)
        try oversizedData.write(to: oversizedURL)
        await #expect(
            throws: PrivateFileStorage.ReadError.tooLarge(maximumBytes: FileRecentRepositoryPersistence.maximumFileBytes)
        ) {
            _ = try await FileRecentRepositoryPersistence(fileURL: oversizedURL).load()
        }

        let store = await RecentRepositoryStore(
            persistence: FileRecentRepositoryPersistence(fileURL: oversizedURL),
            maximumCount: 5
        )
        await store.restore()
        let restoreFailure = await store.failure
        #expect(restoreFailure != nil)
    }

    @MainActor
    @Test("recents preserve resolved handle on DID reopen, filter blank DIDs, and support remove/clear")
    func recentRepositoryHandlePreservationAndRemoval() async {
        let persistence = MemoryRecentRepositoryPersistence()
        let store = RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        let did = ResolvedRepository.fixture.did
        let secondDID = ResolvedRepository.secondFixture.did

        // Blank DID entry is ignored cleanly
        await store.remember(.init(
            did: "   ",
            handle: "blank.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            lastOpenedAt: Date(timeIntervalSince1970: 50)
        ))
        #expect(store.entries.isEmpty)

        // Initial open with resolved handle
        await store.remember(.init(
            did: did,
            handle: "  alice.test  ",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            lastOpenedAt: Date(timeIntervalSince1970: 100)
        ))
        #expect(store.entries.first?.handle == "alice.test")

        // Reopen same repository by DID without handle must retain previously known handle
        await store.remember(.init(
            did: did,
            handle: nil,
            pdsURL: ResolvedRepository.fixture.pdsURL,
            lastOpenedAt: Date(timeIntervalSince1970: 200)
        ))
        #expect(store.entries.count == 1)
        #expect(store.entries.first?.handle == "alice.test")
        #expect(store.entries.first?.lastOpenedAt == Date(timeIntervalSince1970: 200))

        // Add a second entry, remove single entry, then clear
        let second = OpenedRepositorySummary(
            did: secondDID,
            handle: "bob.test",
            pdsURL: ResolvedRepository.secondFixture.pdsURL,
            lastOpenedAt: Date(timeIntervalSince1970: 300)
        )
        await store.remember(second)
        #expect(store.entries.count == 2)

        await store.remove(id: second.id)
        #expect(store.entries.map(\.did) == [did])

        await store.clear()
        #expect(store.entries.isEmpty)
        #expect(store.failure == nil)
    }

    @Test("file persistence enforces private permissions and rejects oversized files")
    func filePersistencePermissionsAndSizeCap() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("RecentRepositories-v1.json")
        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL)
        let store = await RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        await store.remember(.init(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL
        ))

        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue
        #expect(permissions == 0o600)

        // Write an oversized file exceeding maximumFileBytes and confirm restore fails cleanly
        let oversized = Data(repeating: 0x20, count: FileRecentRepositoryPersistence.maximumFileBytes + 64)
        try oversized.write(to: fileURL)
        let freshStore = await RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        await freshStore.restore()
        let loadFailure = await freshStore.failure
        #expect(loadFailure != nil)
        let restoredEntries = await freshStore.entries
        #expect(restoredEntries.isEmpty)
    }

    @Test("file persistence enforces maximumFileBytes boundary before atomic replacement and preserves prior readable file")
    func filePersistenceEnforcesSizeBoundaryAndPreservesPriorFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentRepositorySizeBoundary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root
            .appendingPathComponent("ATProtoDrive", isDirectory: true)
            .appendingPathComponent("RecentRepositories-v1.json", isDirectory: false)

        let summary = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: ResolvedRepository.fixture.did,
            lastOpenedAt: Date(timeIntervalSince1970: 1_787_488_496)
        )
        let basePayload = try JSONEncoder().encode(RecentRepositoryEnvelope(version: 1, entries: [summary]))
        let paddingCount = FileRecentRepositoryPersistence.maximumFileBytes - basePayload.count
        #expect(paddingCount > 0)

        let exactPayload = basePayload + Data(repeating: 0x20, count: paddingCount)
        #expect(exactPayload.count == FileRecentRepositoryPersistence.maximumFileBytes)

        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL)
        try await persistence.saveAtomically(exactPayload)

        let exactSize = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions] as? Int
        let fileExcluded = try URL(fileURLWithPath: fileURL.path, isDirectory: false)
            .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(exactSize == FileRecentRepositoryPersistence.maximumFileBytes)
        #expect(fileMode == 0o600)
        #expect(fileExcluded == true)

        let loadedExact = try #require(try await persistence.load())
        #expect(loadedExact == exactPayload)
        let decodedExact = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: loadedExact)
        #expect(decodedExact.entries == [summary])

        final class WriteCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _writeCount = 0
            var writeCount: Int {
                lock.lock()
                defer { lock.unlock() }
                return _writeCount
            }
            func increment() {
                lock.lock()
                _writeCount += 1
                lock.unlock()
            }
        }
        let counter = WriteCounter()
        let probedPersistence = FileRecentRepositoryPersistence(fileURL: fileURL) { data, url in
            counter.increment()
            try PrivateFileStorage.writePrivateFile(
                data,
                to: url,
                hardenDirectory: false,
                maximumBytes: FileRecentRepositoryPersistence.maximumFileBytes
            )
        }

        let oversizedPayload = exactPayload + Data([0x20])
        #expect(oversizedPayload.count == FileRecentRepositoryPersistence.maximumFileBytes + 1)
        await #expect(
            throws: PrivateFileStorage.ReadError.tooLarge(maximumBytes: FileRecentRepositoryPersistence.maximumFileBytes)
        ) {
            try await probedPersistence.saveAtomically(oversizedPayload)
        }
        #expect(counter.writeCount == 0)

        await #expect(
            throws: PrivateFileStorage.ReadError.tooLarge(maximumBytes: FileRecentRepositoryPersistence.maximumFileBytes)
        ) {
            try await persistence.saveAtomically(oversizedPayload)
        }

        // Prior readable file must remain intact and reload cleanly.
        let preserved = try #require(try await persistence.load())
        #expect(preserved == exactPayload)
        let decodedPreserved = try JSONDecoder().decode(RecentRepositoryEnvelope.self, from: preserved)
        #expect(decodedPreserved.entries == [summary])
    }

    @MainActor
    @Test("RecentRepositoryStore preserves prior oversized history across failed restore, mutations, and relaunch")
    func storePreservesPriorOversizedHistoryAcrossFailedRestoreAndRelaunch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentRepositoryOversizedRelaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("RecentRepositories-v1.json", isDirectory: false)
        let priorOversizedData = Data(repeating: 0x20, count: FileRecentRepositoryPersistence.maximumFileBytes + 128)
        try priorOversizedData.write(to: fileURL)

        let persistence = FileRecentRepositoryPersistence(fileURL: fileURL)
        let store = RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        await store.restore()
        #expect(store.failure != nil)
        #expect(store.entries.isEmpty)

        let summary = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL,
            sourceAccountDID: ResolvedRepository.fixture.did,
            lastOpenedAt: Date(timeIntervalSince1970: 1_787_488_496)
        )
        await store.remember(summary)
        #expect(store.entries == [summary])
        #expect(store.failure != nil)
        #expect(try Data(contentsOf: fileURL) == priorOversizedData)

        await store.clear()
        #expect(store.entries.isEmpty)
        #expect(store.failure != nil)
        #expect(try Data(contentsOf: fileURL) == priorOversizedData)

        let relaunched = RecentRepositoryStore(persistence: persistence, maximumCount: 5)
        await relaunched.restore()
        #expect(relaunched.failure != nil)
        #expect(relaunched.entries.isEmpty)
        #expect(try Data(contentsOf: fileURL) == priorOversizedData)
    }
}
