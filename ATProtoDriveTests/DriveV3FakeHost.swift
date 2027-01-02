import Foundation
import Petrel
@testable import ATProtoDrive
@testable import DriveCore

/// A server with the real rules, and switches that make it misbehave.
/// Like Swan, it never says why it refused a batch.
actor DriveV3FakeHost: DriveV3Host {
    struct Snapshot: Sendable {
        fileprivate let records: [DriveV3Kind: [String: ATProtocolUnknown]]
        fileprivate let rev: Int
    }

    static let refusal = ATProtoXRPCError(error: "InvalidRequest", statusCode: 400)

    private(set) var requests: [String] = []
    /// Every batch that was stored, in order.
    private(set) var batches: [[DriveV3Write]] = []
    private(set) var blobs: [String: Data] = [:]
    private(set) var mostUploadsAtOnce = 0
    private(set) var mostReadsAtOnce = 0
    private(set) var startedReads = 0

    private var records: [DriveV3Kind: [String: ATProtocolUnknown]] = [:]
    private var log: [(rev: Int, kind: DriveV3Kind, key: String)] = []
    private var rev = 0
    private var hidden: Set<DriveV3Kind> = []
    private var omitted: Set<String> = []
    private var losesNextResponse = false
    private var losesEveryResponse = false
    private var forgetsLog = false
    private var beforeApply: (@Sendable () async throws -> Void)?
    private var beforeEveryApply: (@Sendable () async throws -> Void)?
    private var policyFails = false
    private var spaceMissing = false
    private var uploading = 0
    private var uploadsLeft = Int.max
    private var uploadsAllowed = true
    private var maximumBlobBytes = 5 << 20
    private var maximumUploads = Int.max
    private var busyUploads = 0
    private var limits: [String: (skip: Int, left: Int, together: Bool, headers: [String: String])] = [:]
    private var refused: [CheckedContinuation<Void, Never>] = []
    private var overlapTarget = 0
    private var overlapWaiters: [AsyncThrowingStream<Void, any Error>.Continuation] = []
    private var reading = 0
    private var readOverlapTarget = 0
    private var readOverlapWaiters: [AsyncThrowingStream<Void, any Error>.Continuation] = []
    private var readDelay: Duration?
    private var readDelayByKey: [String: Duration] = [:]
    private var readStartWaitTarget = 0
    private var readStartWaiter: CheckedContinuation<Void, Never>?

    // MARK: Switches

    func hide(_ kind: DriveV3Kind) { hidden.insert(kind) }
    func show(_ kind: DriveV3Kind) { hidden.remove(kind) }
    func omitItem(_ key: String) { omitted.insert(key) }
    func loseNextResponse() { losesNextResponse = true }
    func loseEveryResponse(_ loses: Bool) { losesEveryResponse = loses }
    func beforeNextApply(_ action: @escaping @Sendable () async throws -> Void) { beforeApply = action }
    /// The action's own saves don't run it again.
    func beforeEachApply(_ action: (@Sendable () async throws -> Void)?) { beforeEveryApply = action }
    func forgetLog() { forgetsLog = true }
    func failPolicy() { policyFails = true }
    func removeSpace() { spaceMissing = true }
    func setMaximumBlobBytes(_ count: Int) { maximumBlobBytes = count }
    func setMaximumUploads(_ count: Int) { maximumUploads = count }
    func setBusyUploads(_ count: Int) { busyUploads = count }
    /// Refuses some of the requests with this name, after letting a few through. With `together`, nobody is
    /// refused until all of them have arrived.
    func limit(_ request: String, after skip: Int = 0, times: Int = 1, together: Bool = false, headers: [String: String] = [:]) {
        limits[request] = (skip, times, together, headers)
    }
    /// Hold the first uploads until this many requests overlap, including a request
    /// that will be refused when the host is already at capacity.
    func requireUploadOverlap(_ count: Int) { overlapTarget = count }
    /// Hold the first reads until this many requests overlap.
    func requireReadOverlap(_ count: Int) { readOverlapTarget = count }
    func setReadDelay(_ delay: Duration?, byKey: [String: Duration] = [:]) {
        readDelay = delay
        readDelayByKey = byKey
    }
    func resetReadStats() {
        mostReadsAtOnce = 0
        startedReads = 0
        reading = 0
        readOverlapTarget = 0
        readDelay = nil
        readDelayByKey = [:]
    }
    func waitForReadsStarted(_ target: Int) async {
        if startedReads >= target { return }
        readStartWaitTarget = target
        await withCheckedContinuation { continuation in
            if startedReads >= target {
                continuation.resume()
            } else {
                readStartWaiter = continuation
            }
        }
    }
    /// An account that signed in before Drive asked for permission to upload.
    func allowUploads(_ allowed: Bool) { uploadsAllowed = allowed }
    func setUploadsLeft(_ count: Int) { uploadsLeft = count }
    func forgetBlob(_ cid: String) { blobs[cid] = nil }
    func damageBlob(_ cid: String) { blobs[cid]?[200] ^= 1 }
    func clearRequests() { requests = [] }

    func snapshot() -> Snapshot { Snapshot(records: records, rev: rev) }

    func rollBack(to snapshot: Snapshot) {
        records = snapshot.records
        rev = snapshot.rev
        log.removeAll { $0.rev > snapshot.rev }
    }

    func stored(_ kind: DriveV3Kind) -> [String: ATProtocolUnknown] { records[kind] ?? [:] }

    // MARK: DriveV3Host

    func checkPolicy() throws {
        requests.append("policy")
        if spaceMissing { throw DriveError.notConfigured }
        if policyFails { throw DriveError.wrongPolicy }
    }

    func list(_ kind: DriveV3Kind, values: Bool) -> [DriveV3Listed] {
        requests.append("list \(kind.rawValue)")
        return visible(kind).sorted { $0.key < $1.key }.map { .init(key: $0.key, record: values ? $0.value : nil) }
    }

    private func waitForReadOverlap() async throws {
        let (stream, signal) = AsyncThrowingStream<Void, any Error>.makeStream()
        readOverlapWaiters.append(signal)
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            signal.finish(throwing: URLError(.timedOut))
        }
        defer { timeout.cancel() }
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
    }

    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        requests.append("read \(kind.rawValue)")
        startedReads += 1
        reading += 1
        mostReadsAtOnce = max(mostReadsAtOnce, reading)
        if readStartWaitTarget > 0, startedReads >= readStartWaitTarget, let waiter = readStartWaiter {
            readStartWaiter = nil
            readStartWaitTarget = 0
            waiter.resume()
        }
        if readOverlapTarget > 0, reading >= readOverlapTarget {
            readOverlapTarget = 0
            for waiter in readOverlapWaiters { waiter.finish() }
            readOverlapWaiters.removeAll()
        }
        defer { reading -= 1 }
        if readOverlapTarget > 0 {
            try await waitForReadOverlap()
        }
        if let delay = readDelayByKey[key] ?? readDelay {
            try await Task.sleep(for: delay)
        }
        try Task.checkCancellation()
        return visible(kind)[key]
    }

    func changes(since rev: String) -> Set<String>? {
        requests.append("changes")
        guard !forgetsLog, let since = Int(rev), since <= self.rev else { return nil }
        return Set(log.filter { $0.rev > since && $0.kind == .item && !omitted.contains($0.key) }.map(\.key))
    }

    func latestRev() async throws -> String? {
        requests.append("rev")
        try await checkLimit("rev")
        return rev == 0 ? nil : String(rev)
    }

    func apply(_ writes: [DriveV3Write]) async throws {
        requests.append("apply")
        try await checkLimit("apply")
        if let action = beforeApply {
            beforeApply = nil
            try await action()
        }
        if let action = beforeEveryApply {
            beforeEveryApply = nil
            try await action()
            beforeEveryApply = action
        }
        guard !writes.isEmpty, writes.count <= 200 else { throw Self.refusal }
        var next = records
        for write in writes {
            switch write {
            case .create(let kind, let key, let record):
                guard next[kind]?[key] == nil, hasBlobs(record) else { throw Self.refusal }
                next[kind, default: [:]][key] = record
            case .update(let kind, let key, let record):
                guard next[kind]?[key] != nil, hasBlobs(record) else { throw Self.refusal }
                next[kind]?[key] = record
            case .delete(let kind, let key):
                guard next[kind]?.removeValue(forKey: key) != nil else { throw Self.refusal }
            }
        }
        records = next
        rev += 1
        for write in writes { log.append((rev, write.kind, write.key)) }
        batches.append(writes)
        if losesNextResponse || losesEveryResponse {
            losesNextResponse = false
            throw URLError(.networkConnectionLost)
        }
    }

    private func waitForOverlap() async throws {
        let (stream, signal) = AsyncThrowingStream<Void, any Error>.makeStream()
        overlapWaiters.append(signal)
        // A serial uploader must fail the test rather than hang it.
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            signal.finish(throwing: URLError(.timedOut))
        }
        defer { timeout.cancel() }
        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next()
    }

    func upload(_ bytes: Data) async throws -> Blob {
        requests.append("upload")
        try await checkLimit("upload")
        guard uploadsAllowed else { throw DriveError.uploadPermissionMissing }
        guard bytes.count <= maximumBlobBytes else { throw DriveError.tooLarge }
        if busyUploads > 0 {
            busyUploads -= 1
            throw ATProtoXRPCError(error: "temporarily_unavailable", statusCode: 503)
        }
        if uploading + 1 == overlapTarget {
            overlapTarget = 0
            for waiter in overlapWaiters { waiter.finish() }
            overlapWaiters.removeAll()
        }
        guard uploading < maximumUploads else {
            throw ATProtoXRPCError(error: "temporarily_unavailable", statusCode: 503)
        }
        guard uploadsLeft > 0 else { throw URLError(.networkConnectionLost) }
        uploadsLeft -= 1
        uploading += 1
        mostUploadsAtOnce = max(mostUploadsAtOnce, uploading)
        defer { uploading -= 1 }
        if overlapTarget > 0 {
            try await waitForOverlap()
        } else {
            // Keep ordinary uploads reentrant so the high-water mark still
            // observes overlapping requests after the first group.
            await Task.yield()
        }
        try Task.checkCancellation()
        let cid = CID.fromBlob(bytes)
        blobs[cid.string] = bytes
        return Blob(ref: ATProtoLink(cid: cid), mimeType: "application/octet-stream", size: bytes.count)
    }

    /// Serves a blob only while some record refers to it.
    func download(_ cid: String) async throws -> Data {
        requests.append("download")
        try await checkLimit("download")
        let used = stored(.content).values.contains { references($0).contains(cid) }
        guard used, let bytes = blobs[cid] else { throw DriveError.invalidBlock }
        return bytes
    }

    private func checkLimit(_ request: String) async throws {
        guard let limit = limits[request] else { return }
        if limit.skip > 0 {
            limits[request]?.skip -= 1
        } else if limit.left > 0 {
            limits[request]?.left -= 1
            if limit.together, limit.left > 1 {
                await withCheckedContinuation { refused.append($0) }
            } else {
                refused.forEach { $0.resume() }
                refused = []
            }
            throw ATProtoXRPCError(error: "RateLimitExceeded", message: nil, statusCode: 429, headers: limit.headers)
        }
    }

    private func visible(_ kind: DriveV3Kind) -> [String: ATProtocolUnknown] {
        hidden.contains(kind) ? [:] : stored(kind).filter { !omitted.contains($0.key) }
    }

    private func hasBlobs(_ record: ATProtocolUnknown) -> Bool {
        references(record).allSatisfy { blobs[$0] != nil }
    }

    private nonisolated func references(_ record: ATProtocolUnknown) -> [String] {
        guard case .object(let fields) = try? record.toData(), case .array(let values) = fields["blobs"] else { return [] }
        return values.compactMap {
            guard case .object(let blob) = $0, case .link(let link) = blob["ref"] else { return nil }
            return link.cid.string
        }
    }
}

/// One Mac's Keychain, and stores opened with it.
struct DriveV3Mac: Sendable {
    static let space = "at:space/did:plc:alice/blue.catbird.drive.library/main"

    let vaults = InMemoryDriveVaultKeyStore()
    let marks = InMemoryDriveV3MarkStore()
    let lockRegistry = SpaceVaultLockRegistry(notificationCenter: NotificationCenter())

    /// A store with nothing cached, as after a restart.
    func store(_ host: any DriveV3Host) -> DriveV3Store {
        DriveV3Store(space: Self.space, host: host, vaultStore: vaults, marks: marks,
                     busyWaits: [.milliseconds(1), .milliseconds(1)],
                     lockRegistry: lockRegistry)
    }
}

/// Writes a drive directly, without the code under test.
struct DriveV3Author: Sendable {
    let host: DriveV3FakeHost
    let keys: DriveV3Keys

    init(_ host: DriveV3FakeHost, code: String) async throws {
        self.host = host
        guard let record = await host.stored(.vault)["self"] else { throw DriveError.missing }
        keys = try DriveV3Vault.fromRecord(record).open(space: DriveV3Mac.space, recoveryCode: code)
    }

    static func folder(_ name: String, in parent: UUID? = nil) -> DriveV3Item {
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        return DriveV3Item(id: UUID(), parent: parent, name: name, kind: .folder, created: date, modified: date,
                           starred: false, trashedAt: nil, versions: [])
    }

    func put(_ items: [DriveV3Item], remove: [UUID] = []) async throws {
        try await put(items.map(DriveV3Entry.item), remove: remove)
    }

    func put(_ entries: [DriveV3Entry], remove: [UUID] = []) async throws {
        let stored = await host.stored(.item), heads = await host.stored(.head)
        guard let old = heads.first else { throw DriveError.missing }
        var hashes = try stored.mapValues { try DriveV3Codec.entry($0, key: key(of: $0, in: stored), keys).hash }
        var writes: [DriveV3Write] = []
        for entry in entries {
            let sealed = try DriveV3Codec.seal(entry, keys)
            writes.append(stored[sealed.key] == nil
                ? .create(.item, key: sealed.key, sealed.record) : .update(.item, key: sealed.key, sealed.record))
            hashes[sealed.key] = sealed.hash
        }
        for id in remove {
            let key = try keys.recordKey(.item, id: id)
            writes.append(.delete(.item, key: key))
            hashes[key] = nil
        }
        let sequence = try DriveV3Codec.head(old.value, key: old.key, keys).sequence + 1
        let head = try DriveV3Codec.seal(DriveV3Head(
            sequence: sequence, count: hashes.count, digest: DriveV3Codec.stateDigest(hashes), commit: UUID()
        ), keys)
        try await host.apply(writes + [.delete(.head, key: old.key), .create(.head, key: head.key, head.record)])
    }

    private func key(of record: ATProtocolUnknown, in stored: [String: ATProtocolUnknown]) -> String {
        stored.first { $0.value == record }?.key ?? ""
    }
}
