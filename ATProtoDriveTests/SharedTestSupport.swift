import AppKit
import Foundation
import Petrel
import PetrelCore
@testable import ATProtoDrive
@testable import DriveCore

/// Polls an async condition until it returns `true` or `timeout` elapses.
@discardableResult
func waitUntil(
    isolation: isolated (any Actor)? = #isolation,
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(10),
    condition: () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: pollInterval)
    }
    return await condition()
}

/// Ensures `NSApplication.shared` is initialized before creating offscreen `NSWindow` / `NSHostingView`
/// instances inside the non-hosted `ATProtoDriveUnitTests` runner.
@MainActor
func ensureAppKitInitialized() {
    _ = NSApplication.shared
}

/// Per-test isolated `UserDefaults` backed by a unique suite name.
struct IsolatedUserDefaults {
    let suiteName: String
    let defaults: UserDefaults

    init(prefix: String = "ATProtoDrive.Test") {
        let suite = "\(prefix).\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            preconditionFailure("Unable to create UserDefaults suite \(suite)")
        }
        self.suiteName = suite
        self.defaults = defaults
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
    }
}

struct DriveTestDirectory {
    let root: URL
    var disk: DiskDriveStorage { DiskDriveStorage(root: root.appendingPathComponent("Library")) }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("atd-test-\(UUID().uuidString)", isDirectory: true)
        try DiskDriveStorage.makePrivateDirectory(root)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    // The private root already excludes this entire tree from backup. Setting the
    // same resource value on each source folder can update its ctime mid-import.
    func createInputDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: PrivateFileStorage.directoryPermissions]
        )
    }

    func file(_ name: String, bytes: Data) throws -> URL {
        let url = root.appendingPathComponent(name)
        try createInputDirectory(url.deletingLastPathComponent())
        try bytes.write(to: url)
        return url
    }
}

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

    nonisolated func drive(
        _ access: SpaceDriveStorage.Access = .personal,
        lockRegistry: SpaceVaultLockRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter()),
        vaultCache: SpaceVaultCache? = nil
    ) -> SpaceDriveStorage {
        SpaceDriveStorage(
            access: access,
            wire: .init(
                policy: { await self.policy },
                latest: { try await self.latest() },
                read: { try await self.read($0, $1) },
                create: { try await self.create($0, $1, $2) }
            ),
            lockRegistry: lockRegistry,
            vaultCache: vaultCache
        )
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

actor InventoryBlobService: PublicBlobServing {
    var pages: [String?: BlobCIDPage]
    var failure: BrowserFailure?
    init(_ pages: [String?: BlobCIDPage]) { self.pages = pages }
    func setFailure(_ failure: BrowserFailure?) { self.failure = failure }
    func listBlobs(in repository: ResolvedRepository, cursor: String?, limit: Int) async throws -> BlobCIDPage {
        if let failure { throw failure }
        return pages[cursor] ?? .init(cids: [])
    }
}
