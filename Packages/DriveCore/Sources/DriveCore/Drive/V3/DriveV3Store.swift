import Foundation
import Petrel

/// The newest state this Mac has accepted from a server.
public struct DriveV3Mark: Codable, Equatable, Sendable {
    public let sequence: Int
    public let digest: Data

    public init(sequence: Int, digest: Data) {
        self.sequence = sequence
        self.digest = digest
    }
}

public protocol DriveV3MarkStore: Sendable {
    /// Throws when the answer is unknown. Callers must not read that as "never opened".
    func mark(for space: String) throws -> DriveV3Mark?
    func setMark(_ mark: DriveV3Mark?, for space: String) throws
}

extension DriveV3MarkStore {
    /// Another process may already have accepted something newer.
    public func advance(to mark: DriveV3Mark, for space: String) throws {
        if let current = try self.mark(for: space), current.sequence >= mark.sequence { return }
        try setMark(mark, for: space)
    }
}

public struct KeychainDriveV3MarkStore: DriveV3MarkStore {
    public static let service = "blue.catbird.atprotodrive.mark.v3"
    private let keychain: KeychainDriveVaultKeyStore

    public init(
        accessGroup: String? = DriveSharedContainer.keychainAccessGroup,
        backend: any DriveKeychainBackend = SystemDriveKeychainBackend()
    ) {
        keychain = KeychainDriveVaultKeyStore(accessGroup: accessGroup, backend: backend)
    }

    public func mark(for space: String) throws -> DriveV3Mark? {
        guard let data = try keychain.data(for: space, service: Self.service) else { return nil }
        guard let mark = try? JSONDecoder().decode(DriveV3Mark.self, from: data) else {
            throw DriveKeychainError.invalidPayload
        }
        return mark
    }

    public func setMark(_ mark: DriveV3Mark?, for space: String) throws {
        let data = try mark.map { try JSONEncoder().encode($0) }
        try keychain.setData(data, for: space, service: Self.service)
    }
}

public final class InMemoryDriveV3MarkStore: DriveV3MarkStore, @unchecked Sendable {
    private let lock = NSLock()
    private var marks: [String: DriveV3Mark] = [:]

    public init() {}

    public func mark(for space: String) throws -> DriveV3Mark? { lock.withLock { marks[space] } }
    public func setMark(_ mark: DriveV3Mark?, for space: String) throws { lock.withLock { marks[space] = mark } }
}

/// One verified copy of the file list.
public struct DriveV3State: Codable, Equatable, Sendable {
    public var sequence: Int
    /// Where the server's change log stood when this was read. It may be older than the state, never newer.
    public var rev: String?
    public var entries: [UUID: DriveV3Entry]
    /// Each item's record key and the SHA-256 of its `sealed` bytes.
    public var hashes: [String: Data]
    public var history = DriveV3History()

    public init(
        sequence: Int,
        rev: String?,
        entries: [UUID: DriveV3Entry],
        hashes: [String: Data],
        history: DriveV3History = DriveV3History()
    ) {
        self.sequence = sequence
        self.rev = rev
        self.entries = entries
        self.hashes = hashes
        self.history = history
    }

    public var mark: DriveV3Mark { DriveV3Mark(sequence: sequence, digest: DriveV3Codec.stateDigest(hashes)) }
}

private final class ActivePartTasksBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [UUID: Task<Data, any Error>] = [:]

    func register(_ task: Task<Data, any Error>) -> UUID {
        let id = UUID()
        lock.withLock {
            tasks[id] = task
        }
        return id
    }

    func remove(_ id: UUID) {
        lock.withLock {
            _ = tasks.removeValue(forKey: id)
        }
    }

    func cancelAll() {
        let active: [Task<Data, any Error>] = lock.withLock {
            let current = Array(tasks.values)
            tasks.removeAll()
            return current
        }
        for task in active {
            task.cancel()
        }
    }
}

public actor DriveV3Store: SpaceVaultLockParticipant {
    private struct UnlockedKeys {
        let keys: DriveV3Keys
        let localEpoch: UInt64
        let registryEpoch: UInt64
    }

    private struct OpenedPartEntry {
        let cid: String
        let bytes: Task<Data, any Error>
        let taskID: UUID
        let localEpoch: UInt64
        let registryEpoch: UInt64
    }
    private struct VerifiedPolicy {
        let instant: ContinuousClock.Instant
        let localEpoch: UInt64
        let registryEpoch: UInt64
    }

    private struct InFlightPolicyCheck {
        let id: UUID
        let localEpoch: UInt64
        let registryEpoch: UInt64
        let task: Task<Void, any Error>
        var waiters: Set<UUID>
    }

    public static let defaultPolicyCacheTTL: Duration = .seconds(30)
    private static let attempts = 3
    private static let maximumSingleReads = 50
    private static let maximumOpenedParts = 4

    public let space: String
    public let host: any DriveV3Host
    public let marks: any DriveV3MarkStore
    public let lockRegistry: SpaceVaultLockRegistry
    private let vaultStore: any DriveVaultKeyStore
    private let policyCacheTTL: Duration
    private let unlockedEpoch = AtomicEpoch()
    private let activePartsBox = ActivePartTasksBox()
    /// How long to wait, each time, for a server too busy for even one upload.
    public let busyWaits: [Duration]
    private var unlocked: UnlockedKeys?
    private var policyVerified: VerifiedPolicy?
    private var inFlightPolicy: InFlightPolicyCheck?
    /// Blocks in each new part. It shrinks when the server refuses a blob as too large.
    public var partBlocks = DriveV3Content.maximumPartBlocks
    /// Recently opened parts, oldest first. Neighboring blocks share one download.
    private var openedParts: [OpenedPartEntry] = []

    public init(
        space: String,
        host: any DriveV3Host,
        vaultStore: any DriveVaultKeyStore,
        marks: any DriveV3MarkStore,
        busyWaits: [Duration] = [.seconds(1), .seconds(2), .seconds(4)],
        lockRegistry: SpaceVaultLockRegistry = .shared,
        policyCacheTTL: Duration = DriveV3Store.defaultPolicyCacheTTL
    ) {
        self.busyWaits = busyWaits
        self.space = space
        self.host = host
        self.vaultStore = vaultStore
        self.marks = marks
        self.lockRegistry = lockRegistry
        self.policyCacheTTL = policyCacheTTL
        lockRegistry.register(self, for: space)
    }

    deinit {
        activePartsBox.cancelAll()
        lockRegistry.unregister(id: ObjectIdentifier(self), for: space)
    }

    // MARK: Keys

    public func keys() async throws -> DriveV3Keys {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: space)
        if let unlocked,
           unlocked.localEpoch == localEpoch,
           unlocked.registryEpoch == registryEpoch {
            return unlocked.keys
        }
        unlocked = nil
        let vault = try await storedVault()
        guard unlockedEpoch.current() == localEpoch,
              lockRegistry.currentEpoch(for: space) == registryEpoch else {
            throw DriveError.vaultLocked
        }
        guard let code = try vaultStore.recoveryCode(for: space) else { throw DriveError.vaultLocked }
        let keys = try vault.open(space: space, recoveryCode: code)
        guard unlockedEpoch.current() == localEpoch,
              lockRegistry.currentEpoch(for: space) == registryEpoch else {
            throw DriveError.vaultLocked
        }
        unlocked = UnlockedKeys(keys: keys, localEpoch: localEpoch, registryEpoch: registryEpoch)
        return keys
    }

    public func unlock(recoveryCode: String) async throws {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: space)
        let keys = try await storedVault().open(space: space, recoveryCode: recoveryCode)
        guard unlockedEpoch.current() == localEpoch,
              lockRegistry.currentEpoch(for: space) == registryEpoch else {
            throw DriveError.vaultLocked
        }
        try remember(keys, code: recoveryCode, localEpoch: localEpoch, registryEpoch: registryEpoch)
    }

    public func lock() {
        unlockedEpoch.bump()
        activePartsBox.cancelAll()
        unlocked = nil
        policyVerified = nil
        inFlightPolicy?.task.cancel()
        inFlightPolicy = nil
        for entry in openedParts {
            entry.bytes.cancel()
        }
        openedParts = []
    }

    nonisolated public func invalidateUnlocked() {
        unlockedEpoch.bump()
        activePartsBox.cancelAll()
        Task { [weak self] in await self?.purgeStaleUnlocked() }
    }

    nonisolated public func invalidateAll() {
        invalidateUnlocked()
    }

    private func purgeStaleUnlocked() {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: space)
        if let unlocked, unlocked.localEpoch != localEpoch || unlocked.registryEpoch != registryEpoch {
            self.unlocked = nil
        }
        if let verified = policyVerified,
           verified.localEpoch != localEpoch || verified.registryEpoch != registryEpoch {
            policyVerified = nil
        }
        if let current = inFlightPolicy,
           current.localEpoch != localEpoch || current.registryEpoch != registryEpoch {
            current.task.cancel()
            inFlightPolicy = nil
        }
        if !openedParts.isEmpty {
            let stale = openedParts.filter { $0.localEpoch != localEpoch || $0.registryEpoch != registryEpoch }
            for entry in stale {
                activePartsBox.remove(entry.taskID)
                entry.bytes.cancel()
            }
            openedParts.removeAll { $0.localEpoch != localEpoch || $0.registryEpoch != registryEpoch }
        }
    }

    // MARK: Policy

    func verifyPolicy(forceRefresh: Bool = false) async throws {
        try Task.checkCancellation()
        purgeStaleUnlocked()
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: space)
        if !forceRefresh,
           let verified = policyVerified,
           verified.localEpoch == localEpoch,
           verified.registryEpoch == registryEpoch,
           policyCacheTTL > .zero,
           ContinuousClock.now < verified.instant.advanced(by: policyCacheTTL) {
            return
        }
        if forceRefresh {
            policyVerified = nil
        }
        let checkID: UUID
        let task: Task<Void, any Error>
        let waiterID = UUID()
        if !forceRefresh,
           var current = inFlightPolicy,
           current.localEpoch == localEpoch,
           current.registryEpoch == registryEpoch {
            checkID = current.id
            task = current.task
            current.waiters.insert(waiterID)
            inFlightPolicy = current
        } else {
            let id = UUID()
            let host = host
            let created = Task {
                try await host.checkPolicy()
            }
            checkID = id
            task = created
            if !forceRefresh {
                inFlightPolicy = InFlightPolicyCheck(
                    id: id,
                    localEpoch: localEpoch,
                    registryEpoch: registryEpoch,
                    task: created,
                    waiters: [waiterID]
                )
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                if forceRefresh {
                    task.cancel()
                } else {
                    Task { await self.cancelPolicyWaiter(waiterID, for: checkID) }
                }
            }
        } catch {
            if !forceRefresh {
                finishPolicyWaiter(waiterID, for: checkID)
            }
            if policyVerified?.localEpoch == localEpoch && policyVerified?.registryEpoch == registryEpoch {
                policyVerified = nil
            }
            throw error
        }
        if !forceRefresh {
            finishPolicyWaiter(waiterID, for: checkID)
        }
        try Task.checkCancellation()
        guard unlockedEpoch.current() == localEpoch,
              lockRegistry.currentEpoch(for: space) == registryEpoch else {
            policyVerified = nil
            return
        }
        if policyCacheTTL > .zero {
            policyVerified = VerifiedPolicy(
                instant: ContinuousClock.now,
                localEpoch: localEpoch,
                registryEpoch: registryEpoch
            )
        }
    }

    func invalidatePolicyCache() {
        policyVerified = nil
        inFlightPolicy?.task.cancel()
        inFlightPolicy = nil
    }

    func invalidatePolicyCacheIfNeeded(for error: any Error) {
        if let driveError = error as? DriveError {
            switch driveError {
            case .wrongPolicy, .uploadPermissionMissing, .readOnly, .notConfigured, .groupAuthorityRequired, .vaultLocked:
                invalidatePolicyCache()
            default:
                break
            }
            return
        }
        if let serverError = error as? any DriveV3ServerError {
            if serverError.statusCode == 401
                || serverError.statusCode == 403
                || ["SpaceNotFound", "ScopeMissingError", "Unauthorized", "Forbidden"].contains(serverError.name) {
                invalidatePolicyCache()
            }
        }
    }

    private func cancelPolicyWaiter(_ waiterID: UUID, for checkID: UUID) {
        guard var current = inFlightPolicy, current.id == checkID else { return }
        current.waiters.remove(waiterID)
        if current.waiters.isEmpty {
            current.task.cancel()
            inFlightPolicy = nil
        } else {
            inFlightPolicy = current
        }
    }

    private func finishPolicyWaiter(_ waiterID: UUID, for checkID: UUID) {
        guard var current = inFlightPolicy, current.id == checkID else { return }
        current.waiters.remove(waiterID)
        if current.waiters.isEmpty {
            inFlightPolicy = nil
        } else {
            inFlightPolicy = current
        }
    }

    private func remember(
        _ keys: DriveV3Keys,
        code: String,
        localEpoch: UInt64? = nil,
        registryEpoch: UInt64? = nil
    ) throws {
        let currentLocal = unlockedEpoch.current()
        let currentRegistry = lockRegistry.currentEpoch(for: space)
        if let localEpoch, localEpoch != currentLocal { throw DriveError.vaultLocked }
        if let registryEpoch, registryEpoch != currentRegistry { throw DriveError.vaultLocked }
        try vaultStore.setRecoveryCode(code, for: space)
        try vaultStore.setVaultState(.encrypted, for: space)
        unlocked = UnlockedKeys(keys: keys, localEpoch: currentLocal, registryEpoch: currentRegistry)
    }

    private func findVault() async throws -> DriveV3Vault? {
        try await host.read(.vault, key: DriveV3Vault.recordKey).map(DriveV3Vault.fromRecord)
    }

    private func storedVault() async throws -> DriveV3Vault {
        if let vault = try await findVault() { return vault }
        let known = try marks.mark(for: space) != nil || vaultStore.vaultState(for: space) == .encrypted
        throw known ? DriveError.vaultMissing : .notConfigured
    }

    // MARK: Parts

    public func opened(_ part: DriveV3Content.Part) async throws -> Data {
        guard let cid = part.blob.ref?.cid.string else { throw DriveError.invalidBlock }
        purgeStaleUnlocked()
        let startLocalEpoch = unlockedEpoch.current()
        let startRegistryEpoch = lockRegistry.currentEpoch(for: space)
        if let open = openedParts.first(where: {
            $0.cid == cid && $0.localEpoch == startLocalEpoch && $0.registryEpoch == startRegistryEpoch
        }) {
            let plain = try await open.bytes.value
            guard unlockedEpoch.current() == startLocalEpoch,
                  lockRegistry.currentEpoch(for: space) == startRegistryEpoch else {
                throw DriveError.vaultLocked
            }
            return plain
        }
        let host = host
        let bytes = Task {
            let sealed = try await host.download(cid)
            try Task.checkCancellation()
            guard let plain = try? DriveV3Part.open(sealed, key: part.key) else { throw DriveError.invalidBlock }
            return plain
        }
        let taskID = activePartsBox.register(bytes)
        defer {
            activePartsBox.remove(taskID)
        }
        guard unlockedEpoch.current() == startLocalEpoch,
              lockRegistry.currentEpoch(for: space) == startRegistryEpoch else {
            bytes.cancel()
            throw DriveError.vaultLocked
        }
        openedParts.append(
            OpenedPartEntry(
                cid: cid,
                bytes: bytes,
                taskID: taskID,
                localEpoch: startLocalEpoch,
                registryEpoch: startRegistryEpoch
            )
        )
        if openedParts.count > Self.maximumOpenedParts {
            openedParts.removeFirst()
        }
        do {
            let plain = try await bytes.value
            guard unlockedEpoch.current() == startLocalEpoch,
                  lockRegistry.currentEpoch(for: space) == startRegistryEpoch else {
                openedParts.removeAll { $0.taskID == taskID }
                throw DriveError.vaultLocked
            }
            return plain
        } catch {
            openedParts.removeAll { $0.taskID == taskID }
            if unlockedEpoch.current() != startLocalEpoch || lockRegistry.currentEpoch(for: space) != startRegistryEpoch {
                throw DriveError.vaultLocked
            }
            throw error
        }
    }

#if DEBUG
    public var hasCachedKeysForTesting: Bool { unlocked != nil }
    public var openedPartCountForTesting: Int { openedParts.count }
#endif

    // MARK: Creating

    /// Writes the vault and an empty first head together, so a half-made drive can't exist.
    public func create(recoveryCode: String) async throws -> DriveV3State {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: space)
        guard try marks.mark(for: space) == nil, try vaultStore.vaultState(for: space) != .encrypted else {
            throw DriveError.conflict
        }
        try await host.checkPolicy()
        if let existing = try await findVault() {
            // An earlier attempt with this code may have been stored after all.
            guard let keys = try? existing.open(space: space, recoveryCode: recoveryCode) else {
                throw DriveError.conflict
            }
            try remember(keys, code: recoveryCode, localEpoch: localEpoch, registryEpoch: registryEpoch)
            return try await sync(from: nil)
        }

        let keys = DriveV3Keys.generate(space: space)
        let vault = try keys.vault(recoveryCode: recoveryCode)
        let digest = DriveV3Codec.stateDigest([:])
        let head = try DriveV3Codec.seal(DriveV3Head(sequence: 1, count: 0, digest: digest, commit: UUID()), keys)

        // Another window or process may have finished creating the drive meanwhile.
        guard try vaultStore.vaultState(for: space) != .encrypted else { throw DriveError.conflict }
        guard unlockedEpoch.current() == localEpoch,
              lockRegistry.currentEpoch(for: space) == registryEpoch else {
            throw DriveError.vaultLocked
        }
        // Save the code first: a drive whose code was lost can't be recovered.
        let previous = try vaultStore.recoveryCode(for: space)
        try vaultStore.setRecoveryCode(recoveryCode, for: space)
        try vaultStore.setVaultState(.upgrading, for: space)
        do {
            try await host.apply([
                .create(.vault, key: DriveV3Vault.recordKey, vault.toRecord()),
                .create(.head, key: head.key, head.record),
            ])
        } catch {
            guard let stored = try? await findVault() else { throw error }
            guard stored == vault else {
                // Another drive is there, perhaps from this Mac's own earlier attempt.
                // Undo only what this attempt saved, never the code of whoever won.
                if (try? vaultStore.recoveryCode(for: space)) == recoveryCode,
                   (try? vaultStore.vaultState(for: space)) == .upgrading {
                    if let previous {
                        try? vaultStore.setRecoveryCode(previous, for: space)
                    } else {
                        try? vaultStore.removeRecoveryCode(for: space)
                        try? vaultStore.setVaultState(nil, for: space)
                    }
                }
                throw DriveError.conflict
            }
            try remember(keys, code: recoveryCode, localEpoch: localEpoch, registryEpoch: registryEpoch)
            return try await sync(from: nil)
        }
        try remember(keys, code: recoveryCode, localEpoch: localEpoch, registryEpoch: registryEpoch)
        try marks.advance(to: DriveV3Mark(sequence: 1, digest: digest), for: space)
        return DriveV3State(sequence: 1, rev: nil, entries: [:], hashes: [:])
    }

    // MARK: Syncing

    /// Returns `cached` after one request when nothing changed.
    public func sync(from cached: DriveV3State?) async throws -> DriveV3State {
        let keys = try await keys()
        var cached = cached
        var failure = DriveError.invalidData
        for attempt in 0...Self.attempts {
            // Read before the head, because another process may move it forward meanwhile.
            let mark = try marks.mark(for: space)
            var fetchedHead: DriveV3Head?
            if let base = cached {
                guard let head = try await acceptedHead(after: mark, keys, &failure) else { continue }
                guard head.sequence >= base.sequence else { throw DriveError.rolledBack }
                if head.sequence == base.sequence {
                    if matches(base, head) { return base }
                    cached = nil
                }
                fetchedHead = head
            }
            let rev = try await host.latestRev()
            let head: DriveV3Head
            if let existing = fetchedHead {
                head = existing
            } else {
                guard let current = try await acceptedHead(after: mark, keys, &failure) else { continue }
                head = current
            }
            guard var state = try await items(from: attempt < Self.attempts ? cached : nil, keys) else { continue }
            guard matches(state, head) else {
                failure = .invalidData
                continue
            }
            state.sequence = head.sequence
            state.history = head.history
            state.rev = rev
            try marks.advance(to: DriveV3Mark(sequence: head.sequence, digest: head.digest), for: space)
            return state
        }
        throw failure
    }

    /// The server's copy, checked against its own head but not against what this Mac has seen.
    /// Throws `.conflict` when it isn't older than that.
    public func olderState() async throws -> DriveV3State {
        let keys = try await keys()
        for _ in 0...Self.attempts {
            let rev = try await host.latestRev()
            guard let head = try await currentHead(keys), var state = try await items(from: nil, keys), matches(state, head) else { continue }
            state.sequence = head.sequence
            state.history = head.history
            state.rev = rev
            _ = try mark(ahead: state)
            return state
        }
        throw DriveError.invalidData
    }

    /// What this Mac has seen, if the server is behind it.
    public func mark(ahead state: DriveV3State) throws -> DriveV3Mark {
        guard let mark = try marks.mark(for: space), state.sequence < mark.sequence
            || (state.sequence == mark.sequence && DriveV3Codec.stateDigest(state.hashes) != mark.digest) else { throw DriveError.conflict }
        return mark
    }

    /// The single current head, or nil when there isn't exactly one.
    public func currentHead(_ keys: DriveV3Keys) async throws -> DriveV3Head? {
        let listed = try await host.list(.head, values: true)
        guard listed.count == 1, let record = listed[0].record else { return nil }
        return try DriveV3Codec.head(record, key: listed[0].key, keys)
    }

    /// Throws unless `state` is still current, so nothing is sent to a drive that can't be saved.
    public func requireCurrent(_ state: DriveV3State) async throws {
        let keys = try await keys(), mark = try marks.mark(for: space)
        var failure = DriveError.conflict
        guard let head = try await acceptedHead(after: mark, keys, &failure) else { throw failure }
        guard head.sequence == state.sequence, matches(state, head) else { throw DriveError.conflict }
    }

    private func acceptedHead(
        after mark: DriveV3Mark?, _ keys: DriveV3Keys, _ failure: inout DriveError
    ) async throws -> DriveV3Head? {
        guard let head = try await currentHead(keys) else {
            failure = mark == nil ? .invalidData : .rolledBack
            return nil
        }
        if let mark {
            guard head.sequence > mark.sequence || (head.sequence == mark.sequence && head.digest == mark.digest) else {
                throw DriveError.rolledBack
            }
        }
        return head
    }

    private func matches(_ state: DriveV3State, _ head: DriveV3Head) -> Bool {
        state.hashes.count == head.count && state.entries.count == head.count
            && DriveV3Codec.stateDigest(state.hashes) == head.digest
    }

    /// Unverified until it matches a head. Nil when an item vanished while being read.
    private func items(from cached: DriveV3State?, _ keys: DriveV3Keys) async throws -> DriveV3State? {
        if var state = cached, let since = state.rev, let changed = try await host.changes(since: since),
           changed.count <= Self.maximumSingleReads {
            struct DecodedItem: Sendable {
                let key: String
                let entry: DriveV3Entry?
                let hash: Data?
            }
            var ids: [String: UUID] = [:]
            for id in state.entries.keys { try ids[keys.recordKey(.item, id: id)] = id }
            let host = host
            try await DriveBlockRunner.run(
                Array(changed),
                operation: { key in
                    guard let record = try await host.read(.item, key: key) else {
                        return DecodedItem(key: key, entry: nil, hash: nil)
                    }
                    let (entry, hash) = try DriveV3Codec.entry(record, key: key, keys)
                    return DecodedItem(key: key, entry: entry, hash: hash)
                },
                onComplete: { result in
                    if let id = ids[result.key] { state.entries[id] = nil }
                    state.hashes[result.key] = nil
                    if let entry = result.entry, let hash = result.hash {
                        state.entries[entry.id] = entry
                        state.hashes[result.key] = hash
                    }
                }
            )
            return state
        }
        var state = DriveV3State(sequence: 0, rev: nil, entries: [:], hashes: [:])
        for listed in try await host.list(.item, values: true) {
            guard let record = listed.record else { return nil }
            let (entry, hash) = try DriveV3Codec.entry(record, key: listed.key, keys)
            state.entries[entry.id] = entry
            state.hashes[listed.key] = hash
        }
        return state
    }
}
