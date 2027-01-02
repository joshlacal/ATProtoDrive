import Foundation
import Petrel

final class AtomicEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func current() -> UInt64 {
        lock.withLock { value }
    }

    @discardableResult
    func bump() -> UInt64 {
        lock.withLock {
            value &+= 1
            return value
        }
    }
}

public struct DriveRemoteCommitCheckpoint: Codable, Equatable, Sendable {
    public let commitRev: String
    public let revision: Int

    public init(commitRev: String, revision: Int) {
        self.commitRev = commitRev
        self.revision = revision
    }
}

private protocol SpaceRPCError: Error {
    var errorNameString: String { get }
    var statusCode: Int { get }
}

private extension SpaceRPCError {
    var isRefusal: Bool {
        (400..<500).contains(statusCode) && ![401, 403, 408, 429].contains(statusCode)
    }
}

extension ATProtoXRPCError: SpaceRPCError {
    fileprivate var errorNameString: String { error }
}

extension ATProtoError: SpaceRPCError {
    fileprivate var errorNameString: String { error.errorName }
}
/// Any in-memory vault cache or storage instance that participates in process-wide vault locking.
public protocol SpaceVaultLockParticipant: AnyObject, Sendable {
    func invalidateUnlocked()
    func invalidateAll()
}

/// Process-wide registry coordinating vault lock epochs and registered `SpaceVaultLockParticipant`
/// instances keyed by Space URI. Holds weak references so participants deallocate normally.
public final class SpaceVaultLockRegistry: @unchecked Sendable {
    public static let shared = SpaceVaultLockRegistry()
    public static let vaultDidLockNotification = Notification.Name("blue.catbird.atprotodrive.vaultDidLock")
    public static let spaceURIUserInfoKey = "spaceURI"

    private struct WeakParticipant {
        weak var participant: (any SpaceVaultLockParticipant)?
    }

    private struct SpaceEntry {
        var epoch: UInt64 = 0
        var participants: [ObjectIdentifier: WeakParticipant] = [:]
    }

    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var entries: [String: SpaceEntry] = [:]

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    public func register(_ participant: any SpaceVaultLockParticipant, for spaceURI: String) {
        guard !spaceURI.isEmpty else { return }
        let id = ObjectIdentifier(participant)
        lock.withLock {
            var entry = entries[spaceURI] ?? SpaceEntry()
            entry.participants = entry.participants.filter { $0.value.participant != nil }
            entry.participants[id] = WeakParticipant(participant: participant)
            entries[spaceURI] = entry
        }
    }

    public func unregister(id: ObjectIdentifier, for spaceURI: String) {
        guard !spaceURI.isEmpty else { return }
        lock.withLock {
            guard var entry = entries[spaceURI] else { return }
            entry.participants.removeValue(forKey: id)
            entry.participants = entry.participants.filter { $0.value.participant != nil }
            entries[spaceURI] = entry
        }
    }

    public func currentEpoch(for spaceURI: String) -> UInt64 {
        guard !spaceURI.isEmpty else { return 0 }
        return lock.withLock {
            entries[spaceURI]?.epoch ?? 0
        }
    }

    /// Returns all Space URIs currently tracked by this registry.
    public func registeredSpaceURIs() -> Set<String> {
        lock.withLock {
            Set(entries.keys)
        }
    }

    /// Bumps the lock epoch for `spaceURI`, immediately invalidates and wipes all registered
    /// in-process participants for that Space, and posts `vaultDidLockNotification`.
    @discardableResult
    public func lockSpace(_ spaceURI: String, invalidateDescriptors: Bool = false) -> UInt64 {
        guard !spaceURI.isEmpty else { return 0 }
        let (newEpoch, liveParticipants): (UInt64, [any SpaceVaultLockParticipant]) = lock.withLock {
            var entry = entries[spaceURI] ?? SpaceEntry()
            entry.epoch &+= 1
            var live: [any SpaceVaultLockParticipant] = []
            entry.participants = entry.participants.filter { _, weakRef in
                guard let participant = weakRef.participant else { return false }
                live.append(participant)
                return true
            }
            entries[spaceURI] = entry
            return (entry.epoch, live)
        }
        for participant in liveParticipants {
            if invalidateDescriptors {
                participant.invalidateAll()
            } else {
                participant.invalidateUnlocked()
            }
        }
        notificationCenter.post(
            name: Self.vaultDidLockNotification,
            object: nil,
            userInfo: [Self.spaceURIUserInfoKey: spaceURI]
        )
        return newEpoch
    }

    /// Bumps the epoch and invalidates all cached descriptors and sessions for `spaceURI`
    /// across in-process participants without posting `vaultDidLockNotification`.
    /// Used after vault key rotation so sibling `SpaceDriveStorage` instances refresh their
    /// descriptor and session from Keychain instead of locking the UI or using stale keys.
    @discardableResult
    func invalidateRotatedSpace(_ spaceURI: String) -> UInt64 {
        guard !spaceURI.isEmpty else { return 0 }
        let (newEpoch, liveParticipants): (UInt64, [any SpaceVaultLockParticipant]) = lock.withLock {
            var entry = entries[spaceURI] ?? SpaceEntry()
            entry.epoch &+= 1
            var live: [any SpaceVaultLockParticipant] = []
            entry.participants = entry.participants.filter { _, weakRef in
                guard let participant = weakRef.participant else { return false }
                live.append(participant)
                return true
            }
            entries[spaceURI] = entry
            return (entry.epoch, live)
        }
        for participant in liveParticipants {
            participant.invalidateAll()
        }
        return newEpoch
    }

    private var rotationGates: [String: SpaceRotationGate] = [:]

    func rotationGate(for spaceURI: String) -> SpaceRotationGate {
        let key = spaceURI.isEmpty ? "__default__" : spaceURI
        return lock.withLock {
            if let existing = rotationGates[key] {
                return existing
            }
            let created = SpaceRotationGate()
            rotationGates[key] = created
            return created
        }
    }

    /// Convenience alias for `lockSpace(_:invalidateDescriptors:)`.
    @discardableResult
    public func lock(spaceURI: String, invalidateDescriptors: Bool = false) -> UInt64 {
        lockSpace(spaceURI, invalidateDescriptors: invalidateDescriptors)
    }

    /// Locks every currently registered Space URI (used on full sign-out / last-account removal).
    public func lockAll(invalidateDescriptors: Bool = true) {
        let uris = registeredSpaceURIs()
        for uri in uris {
            lockSpace(uri, invalidateDescriptors: invalidateDescriptors)
        }
    }

    /// Prunes deallocated weak references and returns the count of live participants for `spaceURI`.
    public func registeredCacheCount(for spaceURI: String) -> Int {
        guard !spaceURI.isEmpty else { return 0 }
        return lock.withLock {
            guard var entry = entries[spaceURI] else { return 0 }
            entry.participants = entry.participants.filter { $0.value.participant != nil }
            entries[spaceURI] = entry
            return entry.participants.count
        }
    }
}

private final class ActiveSecretBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: DriveSpaceCipher.Session?
    private var secret: ZeroizableSecretBuffer?

    func replace(session nextSession: DriveSpaceCipher.Session?, secret nextSecret: ZeroizableSecretBuffer?) {
        let (previousSession, previousSecret): (DriveSpaceCipher.Session?, ZeroizableSecretBuffer?) = lock.withLock {
            let oldSession = session
            let oldSecret = secret
            session = nextSession
            secret = nextSecret
            return (oldSession, oldSecret)
        }
        if let previousSession, previousSession !== nextSession {
            previousSession.clear()
        }
        if let previousSecret, previousSecret !== nextSecret {
            previousSecret.clear()
        }
    }

    func clearAndTake() {
        let (previousSession, previousSecret): (DriveSpaceCipher.Session?, ZeroizableSecretBuffer?) = lock.withLock {
            let oldSession = session
            let oldSecret = secret
            session = nil
            secret = nil
            return (oldSession, oldSecret)
        }
        previousSession?.clear()
        previousSecret?.clear()
    }
}

actor SpaceRotationGate {
    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var cancelledIDs: Set<UUID> = []

    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        if busy {
            let waiterID = UUID()
            try await withTaskCancellationHandler(
                operation: {
                    try await self.waitForTurn(id: waiterID)
                },
                onCancel: {
                    Task { await self.cancelWaiter(id: waiterID) }
                }
            )
        } else {
            busy = true
        }
        defer { release() }
        return try await body()
    }

    private func waitForTurn(id: UUID) async throws {
        if cancelledIDs.remove(id) != nil {
            throw CancellationError()
        }
        try Task.checkCancellation()
        if !busy {
            busy = true
            return
        }
        try await withCheckedThrowingContinuation { continuation in
            waiters.append((id, continuation))
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: index)
            entry.continuation.resume(throwing: CancellationError())
        } else {
            cancelledIDs.insert(id)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            busy = false
        }
    }
}

public actor SpaceVaultCache: SpaceVaultLockParticipant {
    private struct UnlockedEntry {
        let descriptor: DriveSpaceVaultDescriptor
        let session: DriveSpaceCipher.Session?
        let secret: ZeroizableSecretBuffer?
        let localEpoch: UInt64
        let registryEpoch: UInt64

        var isCleared: Bool {
            if let session, session.isCleared { return true }
            if let secret, secret.isCleared { return true }
            return session == nil && secret == nil
        }

        func clear() {
            session?.clear()
            secret?.clear()
        }
    }
    private var cached: (descriptor: DriveSpaceVaultDescriptor, epoch: UInt64)?
    private var unlocked: UnlockedEntry?
    private let spaceURI: String
    private let lockRegistry: SpaceVaultLockRegistry
    private let descriptorEpoch = AtomicEpoch()
    private let unlockedEpoch = AtomicEpoch()
    private let activeSecretBox = ActiveSecretBox()

    public init(spaceURI: String = "", lockRegistry: SpaceVaultLockRegistry = .shared) {
        self.spaceURI = spaceURI
        self.lockRegistry = lockRegistry
    }

    deinit {
        activeSecretBox.clearAndTake()
        lockRegistry.unregister(id: ObjectIdentifier(self), for: spaceURI)
    }

    public func descriptor() -> DriveSpaceVaultDescriptor? {
        let epoch = descriptorEpoch.current()
        guard let cached, cached.epoch == epoch else {
            self.cached = nil
            return nil
        }
        return cached.descriptor
    }

    public func setDescriptor(_ descriptor: DriveSpaceVaultDescriptor) {
        cached = (descriptor, descriptorEpoch.current())
    }

    public func setUnlocked(_ session: DriveSpaceCipher.Session, for descriptor: DriveSpaceVaultDescriptor, spaceURI: String) {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: spaceURI)
        activeSecretBox.replace(session: session, secret: nil)
        if let previous = unlocked {
            if previous.session !== session { previous.session?.clear() }
            previous.secret?.clear()
        }
        unlocked = UnlockedEntry(
            descriptor: descriptor,
            session: session,
            secret: nil,
            localEpoch: localEpoch,
            registryEpoch: registryEpoch
        )
    }

    public func setUnlocked(_ secret: ZeroizableSecretBuffer, for descriptor: DriveSpaceVaultDescriptor, spaceURI: String) {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: spaceURI)
        let session = try? DriveSpaceCipher.Session(recoveryCode: secret, descriptor: descriptor, spaceURI: spaceURI)
        activeSecretBox.replace(session: session, secret: secret)
        if let previous = unlocked {
            if previous.session !== session { previous.session?.clear() }
            if previous.secret !== secret { previous.secret?.clear() }
        }
        unlocked = UnlockedEntry(
            descriptor: descriptor,
            session: session,
            secret: secret,
            localEpoch: localEpoch,
            registryEpoch: registryEpoch
        )
    }

    public func requireUnlocked(
        _ descriptor: DriveSpaceVaultDescriptor,
        spaceURI: String,
        vaultStore: any DriveVaultKeyStore
    ) throws -> DriveSpaceCipher.Session {
        let localEpoch = unlockedEpoch.current()
        let registryEpoch = lockRegistry.currentEpoch(for: spaceURI)
        if let unlocked,
           let session = unlocked.session,
           unlocked.localEpoch == localEpoch,
           unlocked.registryEpoch == registryEpoch,
           unlocked.descriptor == descriptor,
           !unlocked.isCleared {
            return session
        }
        clearUnlockedEntry()
        guard !spaceURI.isEmpty,
              let code = try vaultStore.recoveryCode(for: spaceURI)
        else { throw DriveError.vaultLocked }
        let secret = ZeroizableSecretBuffer(normalizing: code)
        defer { secret.clear() }
        var createdSession: DriveSpaceCipher.Session?
        do {
            let session = try DriveSpaceCipher.Session(
                recoveryCode: secret,
                descriptor: descriptor,
                spaceURI: spaceURI
            )
            createdSession = session
            try session.verify()
            guard unlockedEpoch.current() == localEpoch,
                  lockRegistry.currentEpoch(for: spaceURI) == registryEpoch else {
                session.clear()
                throw DriveError.vaultLocked
            }
            activeSecretBox.replace(session: session, secret: nil)
            self.unlocked = UnlockedEntry(
                descriptor: descriptor,
                session: session,
                secret: nil,
                localEpoch: localEpoch,
                registryEpoch: registryEpoch
            )
            return session
        } catch let error as DriveError where error == .vaultLocked {
            createdSession?.clear()
            throw error
        } catch {
            createdSession?.clear()
            throw DriveError.vaultLocked
        }
    }

    private func clearUnlockedEntry() {
        if let unlocked {
            unlocked.clear()
            self.unlocked = nil
        }
        activeSecretBox.clearAndTake()
    }

    private func purgeStaleUnlocked() {
        if let unlocked,
           unlocked.localEpoch != unlockedEpoch.current()
            || unlocked.registryEpoch != lockRegistry.currentEpoch(for: spaceURI)
            || unlocked.isCleared {
            unlocked.clear()
            self.unlocked = nil
        }
    }

    private func purgeStaleAll() {
        if let cached, cached.epoch != descriptorEpoch.current() {
            self.cached = nil
        }
        purgeStaleUnlocked()
    }

    nonisolated public func invalidateUnlocked() {
        unlockedEpoch.bump()
        activeSecretBox.clearAndTake()
        Task { [weak self] in await self?.purgeStaleUnlocked() }
    }

    nonisolated public func invalidateAll() {
        descriptorEpoch.bump()
        unlockedEpoch.bump()
        activeSecretBox.clearAndTake()
        Task { [weak self] in await self?.purgeStaleAll() }
    }
}

actor SpacePolicyCache {
    private let ttl: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var verifiedAt: ContinuousClock.Instant?
    private var verifiedSummary: SpacePolicySummary?
    private var generation: UInt64 = 0
    private var inFlight: (id: UUID, task: Task<SpacePolicySummary, any Error>)?
    private var waiters: [UUID: Set<UUID>] = [:]

    init(ttl: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.ttl = ttl
        self.now = now
    }

    func clear() {
        generation &+= 1
        verifiedAt = nil
        verifiedSummary = nil
        if let current = inFlight {
            current.task.cancel()
            inFlight = nil
            waiters.removeValue(forKey: current.id)
        }
    }

    private func cancelWaiter(_ waiterID: UUID, for flightID: UUID) {
        waiters[flightID]?.remove(waiterID)
        if waiters[flightID]?.isEmpty == true {
            waiters.removeValue(forKey: flightID)
            if inFlight?.id == flightID {
                inFlight?.task.cancel()
                inFlight = nil
            }
        }
    }

    @discardableResult
    func check(
        forceRefresh: Bool = false,
        fetch: @escaping @Sendable () async throws -> SpacePolicySummary,
        validate: @escaping @Sendable (SpacePolicySummary) throws -> Void
    ) async throws -> SpacePolicySummary {
        try Task.checkCancellation()
        if !forceRefresh,
           let verifiedAt,
           let verifiedSummary,
           ttl > .zero,
           now() < verifiedAt.advanced(by: ttl) {
            return verifiedSummary
        }
        if forceRefresh {
            generation &+= 1
            verifiedAt = nil
            verifiedSummary = nil
        }
        let startedGeneration = generation
        let flightID: UUID
        let task: Task<SpacePolicySummary, any Error>
        if !forceRefresh, let current = inFlight {
            flightID = current.id
            task = current.task
        } else {
            let id = UUID()
            let created = Task { try await fetch() }
            flightID = id
            task = created
            if !forceRefresh {
                inFlight = (id, created)
            }
        }
        let waiterID = UUID()
        if !forceRefresh {
            waiters[flightID, default: []].insert(waiterID)
        }
        let summary: SpacePolicySummary
        do {
            summary = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                if forceRefresh {
                    task.cancel()
                } else {
                    Task { await self.cancelWaiter(waiterID, for: flightID) }
                }
            }
        } catch {
            if !forceRefresh {
                waiters[flightID]?.remove(waiterID)
                if waiters[flightID]?.isEmpty == true {
                    waiters.removeValue(forKey: flightID)
                }
                if inFlight?.id == flightID {
                    inFlight = nil
                }
            }
            if startedGeneration == generation {
                verifiedAt = nil
                verifiedSummary = nil
            }
            throw error
        }
        if !forceRefresh {
            waiters[flightID]?.remove(waiterID)
            if waiters[flightID]?.isEmpty == true {
                waiters.removeValue(forKey: flightID)
            }
            if inFlight?.id == flightID {
                inFlight = nil
            }
        }
        try Task.checkCancellation()
        do {
            try validate(summary)
        } catch {
            if startedGeneration == generation {
                verifiedAt = nil
                verifiedSummary = nil
            }
            throw error
        }
        if startedGeneration == generation {
            verifiedAt = now()
            verifiedSummary = summary
        }
        return summary
    }
}

private actor SpaceSyncPass {
    struct VerifiedHead: Sendable {
        let revision: Int
        let blocks: [String]?
        let format: Int?
        let commitRev: String?
    }

    let ownerID: ObjectIdentifier
    private var checkpoint: DriveRemoteCommitCheckpoint?
    private var head: VerifiedHead?

    init(ownerID: ObjectIdentifier, checkpoint: DriveRemoteCommitCheckpoint?) {
        self.ownerID = ownerID
        self.checkpoint = checkpoint
    }

    func currentCheckpoint() -> DriveRemoteCommitCheckpoint? { checkpoint }
    func currentHead() -> VerifiedHead? { head }

    func recordHead(revision: Int, blocks: [String]? = nil, format: Int? = nil, commitRev: String? = nil) {
        let sameRevision = head?.revision == revision
        let resolvedBlocks = blocks ?? (sameRevision ? head?.blocks : nil)
        let resolvedFormat = format ?? (sameRevision ? head?.format : nil)
        let resolvedCommitRev = commitRev ?? (sameRevision ? head?.commitRev : nil)
        head = VerifiedHead(
            revision: revision,
            blocks: resolvedBlocks,
            format: resolvedFormat,
            commitRev: resolvedCommitRev
        )
        if let rev = resolvedCommitRev {
            checkpoint = DriveRemoteCommitCheckpoint(commitRev: rev, revision: revision)
        }
    }

    func recordCommit(revision: Int, blocks: [String], format: Int) {
        let priorCommitRev = head?.commitRev ?? checkpoint?.commitRev
        head = VerifiedHead(revision: revision, blocks: blocks, format: format, commitRev: nil)
        if let priorCommitRev {
            checkpoint = DriveRemoteCommitCheckpoint(commitRev: priorCommitRev, revision: revision)
        } else {
            checkpoint = nil
        }
    }

    func clearHead() {
        head = nil
    }
}

private enum ActiveSpaceSyncPass {
    @TaskLocal static var current: SpaceSyncPass?
}

/// One Drive per writer. Only the owner's account can create records. Shared copies
/// use a separate memberspace and give the recipient read access only.
public struct SpaceDriveStorage: DriveBlockStorage {
    public static let personalType = "blue.catbird.drive.library"
    public static let shareType = "blue.catbird.drive.share"
    public static let vaultCollection = DriveSpaceVaultDescriptor.collection
    public static let revisionCollection = "blue.catbird.drive.revision"
    public static let blockCollection = "blue.catbird.drive.block"
    public static let defaultPolicyCacheTTL: Duration = .seconds(30)
    public static let revisionPageSize = 1000

    public struct Record: Sendable {
        public let key: String
        public let value: ATProtocolUnknown

        public init(key: String, value: ATProtocolUnknown) {
            self.key = key
            self.value = value
        }
    }

    public enum WriteOperation: Sendable {
        case create(collection: String, key: String, record: ATProtocolUnknown)
        case update(collection: String, key: String, record: ATProtocolUnknown)
    }

    public struct Transport: Sendable {
        public let policy: @Sendable () async throws -> SpacePolicySummary
        public let latest: @Sendable () async throws -> Record?
        public let read: @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown
        public let create: @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void
        public let applyWrites: (@Sendable (_ operations: [WriteOperation]) async throws -> Void)?
        public let latestRevisionNumber: (@Sendable () async throws -> Int)?
        public let vault: (@Sendable () async throws -> ATProtocolUnknown?)?
        public let latestCommitRev: (@Sendable () async throws -> String?)?
        public let listRepoOps: (@Sendable (_ sinceRev: String) async throws -> Set<String>?)?

        public init(
            policy: @escaping @Sendable () async throws -> SpacePolicySummary,
            latest: @escaping @Sendable () async throws -> Record?,
            read: @escaping @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown,
            create: @escaping @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void,
            applyWrites: (@Sendable (_ operations: [WriteOperation]) async throws -> Void)? = nil,
            latestRevisionNumber: (@Sendable () async throws -> Int)? = nil,
            vault: (@Sendable () async throws -> ATProtocolUnknown?)? = nil,
            latestCommitRev: (@Sendable () async throws -> String?)? = nil,
            listRepoOps: (@Sendable (_ sinceRev: String) async throws -> Set<String>?)? = nil
        ) {
            self.policy = policy
            self.latest = latest
            self.read = read
            self.create = create
            self.applyWrites = applyWrites
            self.latestRevisionNumber = latestRevisionNumber
            self.vault = vault
            self.latestCommitRev = latestCommitRev
            self.listRepoOps = listRepoOps
        }
    }

    public enum Access: Sendable { case personal, outgoing, reader }
    public let access: Access
    public let wire: Transport
    public let spaceURI: String
    public let vaultStore: any DriveVaultKeyStore
    public let maxConcurrency: Int
    private let lockRegistry: SpaceVaultLockRegistry
    private let vaultCache: SpaceVaultCache
    private let policyCache: SpacePolicyCache
    private let rotationLockURL: URL?

    public init(
        access: Access,
        wire: Transport,
        spaceURI: String = "",
        vaultStore: any DriveVaultKeyStore = InMemoryDriveVaultKeyStore(),
        policyCacheTTL: Duration = SpaceDriveStorage.defaultPolicyCacheTTL,
        policyCacheClock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
        lockRegistry: SpaceVaultLockRegistry = .shared,
        vaultCache: SpaceVaultCache? = nil,
        rotationLockURL: URL? = nil
    ) {
        self.access = access
        self.wire = wire
        self.spaceURI = spaceURI
        self.vaultStore = vaultStore
        self.maxConcurrency = max(1, maxConcurrency)
        self.lockRegistry = lockRegistry
        let cache = vaultCache ?? SpaceVaultCache(spaceURI: spaceURI, lockRegistry: lockRegistry)
        self.vaultCache = cache
        lockRegistry.register(cache, for: spaceURI)
        self.policyCache = SpacePolicyCache(ttl: policyCacheTTL, now: policyCacheClock)
        self.rotationLockURL = rotationLockURL
    }

    public static func revisionKey(_ revision: Int) -> String {
        String(format: "%012lld", Int64(revision))
    }

    public static func personalSpaceURI(forAccountDID did: String) throws -> String {
        try SpaceRef(spaceDID: did, spaceType: personalType, skey: "self").uriString()
    }

    public func requireLocallyUnlocked() throws {
        do {
            try vaultStore.requireNotLocked(for: spaceURI)
        } catch {
            vaultCache.invalidateUnlocked()
            if !spaceURI.isEmpty {
                lockRegistry.lockSpace(spaceURI, invalidateDescriptors: false)
            }
            throw error
        }
    }

    private var syncPassOwnerID: ObjectIdentifier {
        ObjectIdentifier(vaultCache)
    }

    private func activeSyncPass() -> SpaceSyncPass? {
        guard let pass = ActiveSpaceSyncPass.current, pass.ownerID == syncPassOwnerID else { return nil }
        return pass
    }

    public var hasActiveSyncPass: Bool {
        activeSyncPass() != nil
    }

    public func activeSyncPassCheckpoint() async -> DriveRemoteCommitCheckpoint? {
        await activeSyncPass()?.currentCheckpoint()
    }

    /// Scopes head discovery and commit-rev caching to a single sync pass so `latestRevision()`,
    /// `load()`, and `commit()` reuse the verified remote head without repeating full scans.
    public func withSyncPass<T>(
        isolation: isolated (any Actor)? = #isolation,
        checkpoint: DriveRemoteCommitCheckpoint? = nil,
        operation: () async throws -> T
    ) async throws -> (value: T, checkpoint: DriveRemoteCommitCheckpoint?) {
        let pass = SpaceSyncPass(ownerID: syncPassOwnerID, checkpoint: checkpoint)
        let value = try await ActiveSpaceSyncPass.$current.withValue(pass) {
            try await operation()
        }
        return (value, await pass.currentCheckpoint())
    }

    private static func isRepoNotFound(_ error: Error) -> Bool {
        (error as? any SpaceRPCError)?.errorNameString == "RepoNotFound"
    }

    private static func isRepoOpsRefusal(_ error: Error) -> Bool {
        (error as? any SpaceRPCError)?.isRefusal == true
    }

    public func checkPolicy(forceRefresh: Bool = false) async throws {
        try Task.checkCancellation()
        if access == .reader { return }
        let access = self.access
        let fetch = self.wire.policy
        try await policyCache.check(
            forceRefresh: forceRefresh,
            fetch: fetch,
            validate: { summary in
                switch (access, summary) {
                case (.personal, .personal), (.outgoing, .memberList(false, false, _, false, false)): return
                default: throw DriveError.wrongPolicy
                }
            }
        )
    }

    /// `nil` means an unencrypted Space. The host is not trusted to say so for a
    /// Space this Mac has already seen encrypted.
    public func encryptionDescriptor() async throws -> DriveSpaceVaultDescriptor? {
        if let cached = await vaultCache.descriptor() { return cached }
        guard wire.vault != nil else { return nil }
        let known = try vaultStore.vaultState(for: spaceURI)
        guard let descriptor = try await reportedDescriptor() else {
            guard known != .encrypted && known != .rotating else { throw DriveError.vaultMissing }
            return nil
        }
        if known == nil { try vaultStore.setVaultState(.encrypted, for: spaceURI) }
        await vaultCache.setDescriptor(descriptor)
        return descriptor
    }

    /// The host's answer alone, without this Mac's record of the Space.
    private func reportedDescriptor() async throws -> DriveSpaceVaultDescriptor? {
        guard let record = try await wire.vault?() else { return nil }
        return try DriveSpaceVaultDescriptor.fromRecord(record)
    }

    public func isEncrypted() async throws -> Bool {
        let known = try vaultStore.vaultState(for: spaceURI)
        if known == .encrypted || known == .rotating { return true }
        return try await encryptionDescriptor() != nil
    }

    /// Only for a Space the owner has just created without encryption.
    public func forgetEncryption() throws {
        vaultCache.invalidateAll()
        if !spaceURI.isEmpty {
            lockRegistry.lockSpace(spaceURI, invalidateDescriptors: true)
        }
        try vaultStore.removeRecoveryCode(for: spaceURI)
        try vaultStore.setVaultState(nil, for: spaceURI)
    }
    public func storedRecoveryCode() throws -> String? {
        guard !spaceURI.isEmpty else { return nil }
        return try vaultStore.recoveryCode(for: spaceURI)
    }

    private func requireUnlocked(_ descriptor: DriveSpaceVaultDescriptor) async throws -> DriveSpaceCipher.Session {
        try await vaultCache.requireUnlocked(descriptor, spaceURI: spaceURI, vaultStore: vaultStore)
    }

    public func initializeEncryption(recoveryCode: String) async throws {
        guard access == .personal, !spaceURI.isEmpty else { throw DriveError.wrongPolicy }
        try await checkPolicy()
        // A deliberately recreated Space has no vault even if this Mac knew an earlier one.
        guard try await reportedDescriptor() == nil else { throw DriveError.conflict }
        let descriptor = try DriveSpaceCipher.makeDescriptor(spaceURI: spaceURI, recoveryCode: recoveryCode)
        try await publishVault(descriptor, recoveryCode: recoveryCode)
        try vaultStore.setVaultState(.encrypted, for: spaceURI)
    }

    public func unlock(with recoveryCode: String) async throws {
        guard !spaceURI.isEmpty, let descriptor = try await encryptionDescriptor() else {
            throw DriveError.invalidData
        }
        let secret = ZeroizableSecretBuffer(normalizing: recoveryCode)
        defer { secret.clear() }
        var createdSession: DriveSpaceCipher.Session?
        do {
            let session = try DriveSpaceCipher.Session(recoveryCode: secret, descriptor: descriptor, spaceURI: spaceURI)
            createdSession = session
            try session.verify()
            try vaultStore.setRecoveryCode(recoveryCode, for: spaceURI)
            await vaultCache.setUnlocked(session, for: descriptor, spaceURI: spaceURI)
        } catch {
            createdSession?.clear()
            throw error
        }
    }

    public func lockLocally() throws {
        vaultCache.invalidateUnlocked()
        guard !spaceURI.isEmpty else { return }
        lockRegistry.lockSpace(spaceURI, invalidateDescriptors: false)
        try vaultStore.removeRecoveryCode(for: spaceURI)
        if (try? vaultStore.vaultState(for: spaceURI)) == .rotating {
            try? vaultStore.setVaultState(.encrypted, for: spaceURI)
        }
    }

    nonisolated public func invalidateUnlockedCache() {
        vaultCache.invalidateUnlocked()
    }

    /// Upgrade an existing plaintext personal Space to Labyrinth format 2.
    /// Encrypts and uploads every referenced block before writing `vault/self`,
    /// then immediately publishes `revision + 1` as an encrypted index snapshot.
    /// If that last step is interrupted, the next `load()` on this Mac finishes it.
    public func upgradeToEncrypted(recoveryCode: String, progress: DriveProgress = { _, _ in }) async throws -> DriveCatalog {
        guard access == .personal, !spaceURI.isEmpty else { throw DriveError.wrongPolicy }
        try await checkPolicy()
        guard try await encryptionDescriptor() == nil else { throw DriveError.conflict }

        let current = try await load()
        let descriptor = try DriveSpaceCipher.makeDescriptor(spaceURI: spaceURI, recoveryCode: recoveryCode)
        let upgradeSecret = ZeroizableSecretBuffer(normalizing: recoveryCode)
        defer { upgradeSecret.clear() }
        let session = try DriveSpaceCipher.Session(recoveryCode: upgradeSecret, descriptor: descriptor, spaceURI: spaceURI)
        do {
            try await encryptBlocks(of: current, session: session, progress: progress)
            try await publishVault(descriptor, recoveryCode: recoveryCode, session: session)
        } catch {
            session.clear()
            throw error
        }
        return try await publishEncrypted(current)
    }

    /// Serializes format-2 key rotation and rotation resumption across both in-process tasks
    /// (via `SpaceVaultLockRegistry`) and sibling macOS processes (via `DriveCrossProcessLock`).
    private func withRotationLock<T: Sendable>(
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = lockRegistry.rotationGate(for: spaceURI)
        if let lockURL = rotationLockURL {
            return try await gate.withLock {
                try await DriveCrossProcessLock.withLock(at: lockURL, timeout: .seconds(30)) {
                    try await body()
                }
            }
        }
        return try await gate.withLock(body)
    }

    /// Rotate a live Labyrinth format 2 personal Space to a new recovery code atomically.
    ///
    /// Protocol invariants:
    /// 1. Serialized across in-process tasks and sibling processes (Main App, File Provider,
    ///    Background Sync Agent) via `withRotationLock`.
    /// 2. Re-encrypts all active blocks and uploads all encrypted index chunks for `revision + 1`
    ///    under the fresh salt/verifier BEFORE mutating any server metadata or Keychain state.
    /// 3. Stages `DriveVaultRotationStage` + `.rotating` in Keychain (preserving `oldCode` and
    ///    leaving `vaultCache` untouched) before issuing a single atomic `com.atproto.space.applyWrites`
    ///    containing `[Update(vault/self, newDescriptor), Create(revision/<N+1>, newRevisionRecord)]`.
    /// 4. Because `vault/self` and `revision/<N+1>` commit atomically in one repository commit,
    ///    concurrent writers at `revision + 1` fail the entire transaction without touching `vault/self`,
    ///    eliminating any Space-bricking window.
    /// 5. Only after the atomic commit is confirmed on the server does Keychain switch to `newCode`,
    ///    clear `.rotating`, and invalidate all sibling in-process `SpaceVaultCache` instances.
    public func rotateRecoveryCode(to newRecoveryCode: String, progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveCatalog {
        guard access == .personal, !spaceURI.isEmpty else { throw DriveError.wrongPolicy }
        guard wire.applyWrites != nil else { throw DriveError.unsupportedServer }
        let normalizedNewCode = DriveSpaceCipher.normalizeCode(newRecoveryCode)
        guard !normalizedNewCode.isEmpty else { throw DriveError.invalidCode }

        return try await withRotationLock {
            try self.requireLocallyUnlocked()
            try await self.checkPolicy(forceRefresh: true)

            let knownState = try self.vaultStore.vaultState(for: self.spaceURI)
            if knownState == .upgrading || knownState == .rotating {
                throw DriveError.conflict
            }

            // Fetch fresh descriptor from the host so rotation never runs against stale state.
            guard let oldDescriptor = try await self.reportedDescriptor() else {
                throw DriveError.invalidData
            }
            let oldSession = try await self.requireUnlocked(oldDescriptor)

            let base = try await self.head(descriptor: oldDescriptor)
            let current: DriveCatalog
            if let base {
                current = try await self.catalog(at: base, session: oldSession)
            } else {
                current = DriveCatalog()
            }

            let newDescriptor = try DriveSpaceCipher.makeDescriptor(
                spaceURI: self.spaceURI,
                recoveryCode: normalizedNewCode
            )
            let newSecret = ZeroizableSecretBuffer(normalizing: normalizedNewCode)
            defer { newSecret.clear() }
            let newSession = try DriveSpaceCipher.Session(
                recoveryCode: newSecret,
                descriptor: newDescriptor,
                spaceURI: self.spaceURI
            )
            var transferredNewSession = false
            defer {
                if !transferredNewSession {
                    newSession.clear()
                }
            }

            // Upload re-encrypted data blocks and encrypted index chunks under disjoint HMAC keys
            // before mutating Keychain or server metadata.
            try await self.reencryptBlocks(
                of: current,
                from: oldSession,
                to: newSession,
                progress: progress
            )
            let next = try current.nextRevision()
            let indexKeys = try await self.uploadEncryptedIndexChunks(for: next, session: newSession)
            let revisionRecord = Self.makeRevisionRecord(
                revision: next.revision,
                format: DriveSpaceVaultDescriptor.formatVersion,
                blockKeys: indexKeys
            )

            // Stage the rotation payload and `.rotating` state while preserving `oldCode` in Keychain
            // and leaving `vaultCache` untouched until the atomic server commit succeeds.
            let stage = DriveVaultRotationStage(
                previousSalt: oldDescriptor.salt,
                previousVerifier: oldDescriptor.verifier,
                newRecoveryCode: normalizedNewCode,
                newSalt: newDescriptor.salt,
                newVerifier: newDescriptor.verifier,
                sourceRevision: current.revision
            )
            try self.vaultStore.setRotationStage(stage, for: self.spaceURI)
            try self.vaultStore.setVaultState(.rotating, for: self.spaceURI)

            try await self.applyAtomicRotationCommit(
                oldDescriptor: oldDescriptor,
                newDescriptor: newDescriptor,
                sourceRevision: current.revision,
                targetRevision: next.revision,
                revisionRecord: revisionRecord
            )

            try await self.finalizeRotation(
                newDescriptor: newDescriptor,
                newCode: normalizedNewCode,
                session: newSession
            )
            transferredNewSession = true
            if let pass = self.activeSyncPass() {
                await pass.clearHead()
            }
            await self.policyCache.clear()
            return next
        }
    }

    private func uploadEncryptedIndexChunks(
        for catalog: DriveCatalog,
        session: DriveSpaceCipher.Session
    ) async throws -> [ATProtoData] {
        let index = try catalog.encoded()
        let chunkRanges: [IndexChunkSlice] = stride(from: 0, to: index.count, by: DriveFormat.blockSize)
            .enumerated()
            .map { IndexChunkSlice(index: $0.offset, range: $0.element..<min($0.element + DriveFormat.blockSize, index.count)) }
        var keys: [ATProtoData] = []
        keys.reserveCapacity(chunkRanges.count)
        try await DriveBlockRunner.forEachOrdered(
            chunkRanges,
            maxConcurrency: maxConcurrency,
            operation: { _, item in
                let chunk = index.subdata(in: item.range)
                return try await self.putEncryptedIndexChunk(
                    chunk,
                    revision: catalog.revision,
                    chunkIndex: item.index,
                    session: session
                )
            },
            consume: { _, key in
                keys.append(.string(key))
            }
        )
        return keys
    }

    private static func makeRevisionRecord(
        revision: Int,
        format: Int,
        blockKeys: [ATProtoData]
    ) -> ATProtocolUnknown {
        ATProtocolUnknown(data: .object([
            "$type": .string(Self.revisionCollection),
            "format": .integer(format),
            "revision": .integer(revision),
            "blocks": .array(blockKeys),
        ]))
    }

    /// Executes the single atomic `com.atproto.space.applyWrites` transaction that updates
    /// `vault/self` and creates `revision/<targetRevision>` together.
    /// Reconciles lost responses and cleans up local staging if the server rejected the transaction.
    private func applyAtomicRotationCommit(
        oldDescriptor: DriveSpaceVaultDescriptor,
        newDescriptor: DriveSpaceVaultDescriptor,
        sourceRevision: Int,
        targetRevision: Int,
        revisionRecord: ATProtocolUnknown
    ) async throws {
        guard let applyWrites = wire.applyWrites else { throw DriveError.unsupportedServer }
        let revisionKey = Self.revisionKey(targetRevision)
        let operations: [WriteOperation] = [
            .update(
                collection: Self.vaultCollection,
                key: DriveSpaceVaultDescriptor.recordKey,
                record: newDescriptor.toRecord()
            ),
            .create(
                collection: Self.revisionCollection,
                key: revisionKey,
                record: revisionRecord
            ),
        ]
        try await checkPolicy()
        do {
            try await applyWrites(operations)
        } catch {
            // Reconcile server state even on cancellation/timeout because the request may have committed.
            let serverDescriptor: DriveSpaceVaultDescriptor?
            do {
                serverDescriptor = try await reportedDescriptor()
            } catch {
                // Ambiguous network outcome: preserve `.rotating` stage + `oldCode` for `resumeRotation()`
                // and wipe in-memory caches so no stale or partial state can be used.
                lockRegistry.invalidateRotatedSpace(spaceURI)
                if let pass = activeSyncPass() {
                    await pass.clearHead()
                }
                throw error
            }

            if serverDescriptor == newDescriptor {
                // Lost response after atomic commit: verify our exact revision record landed.
                if let storedRevision = try? await wire.read(Self.revisionCollection, revisionKey),
                   let storedData = try? storedRevision.toData(),
                   let expectedData = try? revisionRecord.toData(),
                   storedData == expectedData {
                    return
                }
                // Server already has `newDescriptor`; leave reconciliation to `resumeRotation()` on next load.
                lockRegistry.invalidateRotatedSpace(spaceURI)
                if let pass = activeSyncPass() {
                    await pass.clearHead()
                }
                throw error
            }

            if serverDescriptor == oldDescriptor {
                // Atomic transaction did NOT commit on the server: roll back local `.rotating` stage cleanly.
                try? vaultStore.setRotationStage(nil, for: spaceURI)
                try? vaultStore.setVaultState(.encrypted, for: spaceURI)
                vaultCache.invalidateAll()
                if let pass = activeSyncPass() {
                    await pass.clearHead()
                }
                let currentHeadRevision = (try? await head(descriptor: oldDescriptor)?.revision) ?? sourceRevision
                if currentHeadRevision != sourceRevision {
                    throw DriveError.conflict
                }
                throw error
            }

            // Another device rotated to an unrelated descriptor concurrently.
            try? vaultStore.setRotationStage(nil, for: spaceURI)
            try? vaultStore.setVaultState(.encrypted, for: spaceURI)
            lockRegistry.invalidateRotatedSpace(spaceURI)
            if let pass = activeSyncPass() {
                await pass.clearHead()
            }
            throw DriveError.conflict
        }
    }

    private func reencryptBlocks(
        of catalog: DriveCatalog,
        from oldSession: DriveSpaceCipher.Session,
        to newSession: DriveSpaceCipher.Session,
        progress: DriveProgress = { _, _ in }
    ) async throws {
        let blocks = try catalog.blocks()
        let entries = blocks.sorted(by: { $0.key < $1.key }).map { DriveBlockEntry(key: $0.key, size: $0.value.size) }
        let total = blocks.values.reduce(Int64(0)) { $0 + Int64($1.size) }
        var done: Int64 = 0
        try await DriveBlockRunner.run(
            entries,
            maxConcurrency: maxConcurrency,
            operation: { entry in
                let plain = try await self.getEncryptedBlock(
                    plainDigest: entry.key,
                    session: oldSession
                )
                guard plain.count == entry.size else { throw DriveError.invalidBlock }
                try await self.putEncrypted(
                    plain,
                    key: entry.key,
                    session: newSession
                )
                return Int64(entry.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
    }

    private func finalizeRotation(
        newDescriptor: DriveSpaceVaultDescriptor,
        newCode: String,
        session: DriveSpaceCipher.Session
    ) async throws {
        try vaultStore.setRecoveryCode(newCode, for: spaceURI)
        try vaultStore.setRotationStage(nil, for: spaceURI)
        try vaultStore.setVaultState(.encrypted, for: spaceURI)
        lockRegistry.invalidateRotatedSpace(spaceURI)
        await vaultCache.setDescriptor(newDescriptor)
        await vaultCache.setUnlocked(session, for: newDescriptor, spaceURI: spaceURI)
    }

    /// Automatically reconciles an interrupted format 2 recovery key rotation on `load()`.
    /// Serialized under `withRotationLock` so sibling processes never race resumption.
    private func resumeRotation() async throws -> DriveCatalog? {
        guard access == .personal else { return nil }
        return try await withRotationLock {
            // Re-check after acquiring the lock: another process may have already finalized.
            guard try self.vaultStore.vaultState(for: self.spaceURI) == .rotating else {
                self.vaultCache.invalidateAll()
                return nil
            }
            guard let stage = try self.vaultStore.rotationStage(for: self.spaceURI),
                  let oldDescriptor = stage.previousDescriptor,
                  let newDescriptor = stage.newDescriptor
            else {
                try self.vaultStore.setRotationStage(nil, for: self.spaceURI)
                try self.vaultStore.setVaultState(.encrypted, for: self.spaceURI)
                self.vaultCache.invalidateAll()
                return nil
            }

            let newCode = DriveSpaceCipher.normalizeCode(stage.newRecoveryCode)
            let newSecret = ZeroizableSecretBuffer(normalizing: newCode)
            defer { newSecret.clear() }
            let newSession = try DriveSpaceCipher.Session(
                recoveryCode: newSecret,
                descriptor: newDescriptor,
                spaceURI: self.spaceURI
            )
            var transferredNewSession = false
            defer {
                if !transferredNewSession {
                    newSession.clear()
                }
            }
            guard let serverDescriptor = try await self.reportedDescriptor() else {
                throw DriveError.vaultMissing
            }

            if serverDescriptor == newDescriptor {
                // Atomic `applyWrites` already committed on the server; finalize Keychain & load.
                try await self.finalizeRotation(
                    newDescriptor: newDescriptor,
                    newCode: newCode,
                    session: newSession
                )
                transferredNewSession = true
                if let pass = self.activeSyncPass() {
                    await pass.clearHead()
                }
                guard let latest = try await self.head(descriptor: newDescriptor) else {
                    return DriveCatalog()
                }
                return try await self.catalog(at: latest, session: newSession)
            }

            if serverDescriptor == oldDescriptor {
                // Crashed before atomic `applyWrites` took effect on the server.
                let base = try await self.head(descriptor: oldDescriptor)
                let currentRevision = base?.revision ?? 0
                guard currentRevision == stage.sourceRevision, self.wire.applyWrites != nil else {
                    // Another writer advanced the head (or transport lacks applyWrites): roll back cleanly.
                    try self.vaultStore.setRotationStage(nil, for: self.spaceURI)
                    try self.vaultStore.setVaultState(.encrypted, for: self.spaceURI)
                    self.vaultCache.invalidateAll()
                    return nil
                }
                guard let oldCode = try self.vaultStore.recoveryCode(for: self.spaceURI) else {
                    throw DriveError.vaultLocked
                }
                let oldSecret = ZeroizableSecretBuffer(normalizing: oldCode)
                defer { oldSecret.clear() }
                let oldSession = try DriveSpaceCipher.Session(
                    recoveryCode: oldSecret,
                    descriptor: oldDescriptor,
                    spaceURI: self.spaceURI
                )
                defer { oldSession.clear() }
                try oldSession.verify()
                let current: DriveCatalog
                if let base {
                    current = try await self.catalog(at: base, session: oldSession)
                } else {
                    current = DriveCatalog()
                }
                try await self.reencryptBlocks(
                    of: current,
                    from: oldSession,
                    to: newSession
                )
                let next = try current.nextRevision()
                let indexKeys = try await self.uploadEncryptedIndexChunks(for: next, session: newSession)
                let revisionRecord = Self.makeRevisionRecord(
                    revision: next.revision,
                    format: DriveSpaceVaultDescriptor.formatVersion,
                    blockKeys: indexKeys
                )
                try await self.applyAtomicRotationCommit(
                    oldDescriptor: oldDescriptor,
                    newDescriptor: newDescriptor,
                    sourceRevision: current.revision,
                    targetRevision: next.revision,
                    revisionRecord: revisionRecord
                )
                try await self.finalizeRotation(
                    newDescriptor: newDescriptor,
                    newCode: newCode,
                    session: newSession
                )
                transferredNewSession = true
                if let pass = self.activeSyncPass() {
                    await pass.clearHead()
                }
                await self.policyCache.clear()
                return next
            }

            // Another device rotated the vault to an unrelated descriptor while we were interrupted.
            try self.vaultStore.setRotationStage(nil, for: self.spaceURI)
            try self.vaultStore.setVaultState(.encrypted, for: self.spaceURI)
            self.lockRegistry.invalidateRotatedSpace(self.spaceURI)
            return nil
        }
    }

    private struct IndexChunkSlice: Sendable {
        let index: Int
        let range: Range<Int>
    }

    private func encryptBlocks(of catalog: DriveCatalog, session: DriveSpaceCipher.Session,
                               progress: DriveProgress = { _, _ in }) async throws {
        let blocks = try catalog.blocks()
        let entries = blocks.sorted(by: { $0.key < $1.key }).map { DriveBlockEntry(key: $0.key, size: $0.value.size) }
        let total = blocks.values.reduce(Int64(0)) { $0 + Int64($1.size) }
        var done: Int64 = 0
        try await DriveBlockRunner.run(
            entries,
            maxConcurrency: maxConcurrency,
            operation: { entry in
                let plain = try await self.getPlainBlock(entry.key)
                guard plain.count == entry.size else { throw DriveError.invalidBlock }
                try await self.putEncrypted(plain, key: entry.key, session: session)
                return Int64(entry.size)
            },
            onComplete: { size in
                done += size
                progress(done, total)
            }
        )
    }

    private func publishEncrypted(_ current: DriveCatalog) async throws -> DriveCatalog {
        let next = try current.nextRevision()
        try await commit(next, replacing: current.revision, allowPlaintextBase: true)
        try vaultStore.setVaultState(.encrypted, for: spaceURI)
        return next
    }

    /// Complete an upgrade that this Mac started. Without the local marker a
    /// plaintext revision beside a vault is a downgrade, and `load()` rejects it.
    private func resumeUpgrade(_ descriptor: DriveSpaceVaultDescriptor, session: DriveSpaceCipher.Session) async throws -> DriveCatalog? {
        guard access == .personal, try vaultStore.vaultState(for: spaceURI) == .upgrading else { return nil }
        guard let record = try await wire.latest(),
              case .object(let fields) = try record.value.toData(), fields["format"]?.intValue == 1,
              let base = try await head(descriptor: nil)
        else {
            // Nothing plaintext is left to carry over: the drive is empty, or the
            // encrypted revision was stored and only its response was lost.
            _ = try await head(descriptor: descriptor)
            try vaultStore.setVaultState(.encrypted, for: spaceURI)
            return nil
        }
        let current = try await catalog(at: base, session: nil)
        // Another Mac may have added plaintext blocks since the interrupted pass.
        try await encryptBlocks(of: current, session: session)
        return try await publishEncrypted(current)
    }

    /// Save the code first: a vault on the server whose code was lost is unrecoverable.
    /// After an ambiguous failure keep both, because the record may have been stored.
    private func publishVault(_ descriptor: DriveSpaceVaultDescriptor, recoveryCode: String,
                              session existingSession: DriveSpaceCipher.Session? = nil) async throws {
        let session: DriveSpaceCipher.Session
        if let existingSession {
            session = existingSession
        } else {
            let secret = ZeroizableSecretBuffer(normalizing: recoveryCode)
            defer { secret.clear() }
            session = try DriveSpaceCipher.Session(
                recoveryCode: secret,
                descriptor: descriptor,
                spaceURI: spaceURI
            )
        }
        let previous = try vaultStore.vaultState(for: spaceURI)
        do {
            try vaultStore.setRecoveryCode(recoveryCode, for: spaceURI)
            try vaultStore.setVaultState(.upgrading, for: spaceURI)
            try await writeVaultRecord(descriptor)
        } catch DriveError.conflict {
            // Another device's vault is there, so this code can never open it.
            if existingSession == nil { session.clear() }
            try? vaultStore.removeRecoveryCode(for: spaceURI)
            try? vaultStore.setVaultState(previous, for: spaceURI)
            throw DriveError.conflict
        } catch {
            if existingSession == nil { session.clear() }
            throw error
        }
        await vaultCache.setDescriptor(descriptor)
        await vaultCache.setUnlocked(session, for: descriptor, spaceURI: spaceURI)
    }

    private func writeVaultRecord(_ descriptor: DriveSpaceVaultDescriptor) async throws {
        let record = descriptor.toRecord()
        do {
            try await wire.create(Self.vaultCollection, DriveSpaceVaultDescriptor.recordKey, record)
        } catch {
            try Task.checkCancellation()
            guard let stored = try? await wire.read(Self.vaultCollection, DriveSpaceVaultDescriptor.recordKey) else {
                throw error
            }
            guard try stored.toData() == record.toData() else { throw DriveError.conflict }
        }
    }

    private func parseRevisionRecord(_ record: Record, expectedFormat: Int) throws -> (revision: Int, blocks: [String]) {
        guard case .object(let fields) = try record.value.toData(),
              fields["$type"]?.stringValue == Self.revisionCollection,
              fields["format"]?.intValue == expectedFormat,
              let revision = fields["revision"]?.intValue, (1...999_999_999_999).contains(revision),
              Self.revisionKey(revision) == record.key,
              case .array(let keys) = fields["blocks"],
              !keys.isEmpty, keys.count <= (DriveFormat.maximumIndexBytes + DriveFormat.blockSize - 1) / DriveFormat.blockSize
        else { throw DriveError.invalidData }
        let blocks = try keys.map { field in
            guard let key = field.stringValue, DriveFormat.isDigest(key) else { throw DriveError.invalidData }
            return key
        }
        return (revision, blocks)
    }

    private func latestRevisionFromRepoOps(sinceRev: String, baselineRevision: Int) async throws -> Int? {
        guard let listRepoOps = wire.listRepoOps else { return nil }
        let keys: Set<String>?
        do {
            keys = try await listRepoOps(sinceRev)
        } catch let error where Self.isRepoOpsRefusal(error) {
            return nil
        }
        guard let keys else { return nil }
        var latest = baselineRevision
        for key in keys {
            guard key.utf8.count == 12,
                  let number = Int(key), number > 0, key == Self.revisionKey(number) else {
                throw DriveError.invalidData
            }
            if number > latest { latest = number }
        }
        return latest
    }

    private func scanLatestRevisionNumber() async throws -> Int {
        if let latestRevisionNumber = wire.latestRevisionNumber {
            return try await latestRevisionNumber()
        }
        let descriptor = try await encryptionDescriptor()
        guard let record = try await wire.latest() else { return 0 }
        let expectedFormat = descriptor == nil ? 1 : DriveSpaceVaultDescriptor.formatVersion
        return try parseRevisionRecord(record, expectedFormat: expectedFormat).revision
    }

    private func head(descriptor: DriveSpaceVaultDescriptor?) async throws -> (revision: Int, blocks: [String])? {
        let expectedFormat = descriptor == nil ? 1 : DriveSpaceVaultDescriptor.formatVersion
        guard let pass = activeSyncPass() else {
            guard let record = try await wire.latest() else { return nil }
            return try parseRevisionRecord(record, expectedFormat: expectedFormat)
        }

        if let cached = await pass.currentHead() {
            if cached.revision == 0 {
                return nil
            }
            if let blocks = cached.blocks, cached.format == expectedFormat {
                return (cached.revision, blocks)
            }
            let key = Self.revisionKey(cached.revision)
            let value = try await wire.read(Self.revisionCollection, key)
            let parsed = try parseRevisionRecord(Record(key: key, value: value), expectedFormat: expectedFormat)
            await pass.recordHead(revision: parsed.revision, blocks: parsed.blocks, format: expectedFormat, commitRev: cached.commitRev)
            return parsed
        }

        if let latestCommitRev = wire.latestCommitRev {
            let currentRev = try await latestCommitRev()
            guard let currentRev else {
                await pass.recordHead(revision: 0, commitRev: nil)
                return nil
            }
            if let saved = await pass.currentCheckpoint() {
                let discoveredRevision: Int?
                if saved.commitRev == currentRev {
                    discoveredRevision = saved.revision
                } else {
                    discoveredRevision = try await latestRevisionFromRepoOps(
                        sinceRev: saved.commitRev,
                        baselineRevision: saved.revision
                    )
                }
                if let discoveredRevision {
                    if discoveredRevision == 0 {
                        await pass.recordHead(revision: 0, commitRev: currentRev)
                        return nil
                    }
                    let key = Self.revisionKey(discoveredRevision)
                    let value = try await wire.read(Self.revisionCollection, key)
                    let parsed = try parseRevisionRecord(Record(key: key, value: value), expectedFormat: expectedFormat)
                    await pass.recordHead(revision: parsed.revision, blocks: parsed.blocks, format: expectedFormat, commitRev: currentRev)
                    return parsed
                }
            }
            guard let record = try await wire.latest() else {
                await pass.recordHead(revision: 0, commitRev: currentRev)
                return nil
            }
            let parsed = try parseRevisionRecord(record, expectedFormat: expectedFormat)
            await pass.recordHead(revision: parsed.revision, blocks: parsed.blocks, format: expectedFormat, commitRev: currentRev)
            return parsed
        }

        guard let record = try await wire.latest() else {
            await pass.recordHead(revision: 0, commitRev: nil)
            return nil
        }
        let parsed = try parseRevisionRecord(record, expectedFormat: expectedFormat)
        await pass.recordHead(revision: parsed.revision, blocks: parsed.blocks, format: expectedFormat, commitRev: nil)
        return parsed
    }

    /// Cheap head check that inspects commit rev / revision keys without downloading catalog blocks.
    public func latestRevision() async throws -> Int {
        try await checkPolicy()
        guard let pass = activeSyncPass() else {
            return try await scanLatestRevisionNumber()
        }
        if let cached = await pass.currentHead() {
            return cached.revision
        }
        if let latestCommitRev = wire.latestCommitRev {
            let currentRev = try await latestCommitRev()
            guard let currentRev else {
                await pass.recordHead(revision: 0, commitRev: nil)
                return 0
            }
            if let saved = await pass.currentCheckpoint() {
                if saved.commitRev == currentRev {
                    await pass.recordHead(revision: saved.revision, commitRev: currentRev)
                    return saved.revision
                }
                if let incremental = try await latestRevisionFromRepoOps(
                    sinceRev: saved.commitRev,
                    baselineRevision: saved.revision
                ) {
                    await pass.recordHead(revision: incremental, commitRev: currentRev)
                    return incremental
                }
            }
            let revision = try await scanLatestRevisionNumber()
            await pass.recordHead(revision: revision, commitRev: currentRev)
            return revision
        }
        let revision = try await scanLatestRevisionNumber()
        await pass.recordHead(revision: revision, commitRev: nil)
        return revision
    }

    public func load() async throws -> DriveCatalog {
        try requireLocallyUnlocked()
        try await checkPolicy()
        if access == .personal, try vaultStore.vaultState(for: spaceURI) == .rotating {
            if let finished = try await resumeRotation() {
                return finished
            }
        }
        let descriptor = try await encryptionDescriptor()
        let session: DriveSpaceCipher.Session?
        if let descriptor {
            session = try await requireUnlocked(descriptor)
        } else {
            session = nil
        }
        if let descriptor, let session, let finished = try await resumeUpgrade(descriptor, session: session) {
            return finished
        }
        guard let latest = try await head(descriptor: descriptor) else {
            guard access != .reader else { throw DriveError.missing }
            return DriveCatalog()
        }
        do {
            return try await catalog(at: latest, session: session)
        } catch DriveError.invalidCode where descriptor != nil {
            // Another process or device may have rotated `vault/self` since we cached `descriptor`.
            guard let freshDescriptor = try await reportedDescriptor() else {
                throw DriveError.vaultMissing
            }
            guard freshDescriptor != descriptor else {
                throw DriveError.invalidCode
            }
            vaultCache.invalidateAll()
            await vaultCache.setDescriptor(freshDescriptor)
            let freshSession = try await requireUnlocked(freshDescriptor)
            if let pass = activeSyncPass() {
                await pass.clearHead()
            }
            guard let freshLatest = try await head(descriptor: freshDescriptor) else {
                guard access != .reader else { throw DriveError.missing }
                return DriveCatalog()
            }
            return try await catalog(at: freshLatest, session: freshSession)
        }
    }

    private func catalog(at latest: (revision: Int, blocks: [String]),
                         session: DriveSpaceCipher.Session?) async throws -> DriveCatalog {
        var index = Data()
        try await DriveBlockRunner.forEachOrdered(
            latest.blocks,
            maxConcurrency: maxConcurrency,
            operation: { chunkIndex, key in
                if let session {
                    return try await self.getEncryptedIndexChunk(
                        remoteKey: key,
                        revision: latest.revision,
                        chunkIndex: chunkIndex,
                        session: session
                    )
                } else {
                    return try await self.getPlainBlock(key)
                }
            },
            consume: { _, part in
                guard index.count + part.count <= DriveFormat.maximumIndexBytes else { throw DriveError.tooLarge }
                index.append(part)
            }
        )
        let catalog = try DriveCatalog.decode(index)
        guard catalog.revision == latest.revision else { throw DriveError.invalidData }
        return catalog
    }

    public func commit(_ catalog: DriveCatalog, replacing before: DriveCatalog, from source: any DriveReadable,
                       progress: @escaping DriveProgress) async throws -> DriveCatalog {
        guard access != .reader else { throw DriveError.readOnly }
        try requireLocallyUnlocked()
        try await storeContents(of: catalog, replacing: before, from: source, progress: progress)
        try await commit(catalog, replacing: before.revision)
        return catalog
    }

    public func commit(_ catalog: DriveCatalog, replacing revision: Int) async throws {
        try await commit(catalog, replacing: revision, allowPlaintextBase: false)
    }

    private func commit(
        _ catalog: DriveCatalog,
        replacing revision: Int,
        allowPlaintextBase: Bool,
        overrideSession: DriveSpaceCipher.Session? = nil
    ) async throws {
        guard access != .reader else { throw DriveError.readOnly }
        try requireLocallyUnlocked()
        try await checkPolicy(forceRefresh: true)
        let descriptor: DriveSpaceVaultDescriptor?
        let session: DriveSpaceCipher.Session?
        if let overrideSession {
            descriptor = overrideSession.descriptor
            session = overrideSession
        } else {
            if try vaultStore.vaultState(for: spaceURI) == .rotating {
                throw DriveError.conflict
            }
            let cachedDescriptor = await vaultCache.descriptor()
            let resolvedDescriptor: DriveSpaceVaultDescriptor?
            if wire.vault != nil {
                let fresh = try await reportedDescriptor()
                if let cachedDescriptor, fresh != cachedDescriptor {
                    lockRegistry.invalidateRotatedSpace(spaceURI)
                    if let pass = activeSyncPass() {
                        await pass.clearHead()
                    }
                    if fresh == nil {
                        throw DriveError.vaultMissing
                    }
                    throw DriveError.conflict
                }
                if let fresh {
                    let known = try vaultStore.vaultState(for: spaceURI)
                    if known == nil { try vaultStore.setVaultState(.encrypted, for: spaceURI) }
                    await vaultCache.setDescriptor(fresh)
                } else {
                    let known = try vaultStore.vaultState(for: spaceURI)
                    guard known != .encrypted && known != .rotating else { throw DriveError.vaultMissing }
                }
                resolvedDescriptor = fresh
            } else {
                resolvedDescriptor = nil
            }
            descriptor = resolvedDescriptor
            if let resolvedDescriptor {
                session = try await requireUnlocked(resolvedDescriptor)
            } else {
                session = nil
            }
        }
        let baseDescriptor = allowPlaintextBase ? nil : descriptor
        guard catalog.revision == revision + 1, try await head(descriptor: baseDescriptor)?.revision ?? 0 == revision else {
            throw DriveError.conflict
        }
        let index = try catalog.encoded()
        let chunkRanges: [IndexChunkSlice] = stride(from: 0, to: index.count, by: DriveFormat.blockSize)
            .enumerated()
            .map { IndexChunkSlice(index: $0.offset, range: $0.element..<min($0.element + DriveFormat.blockSize, index.count)) }
        var keys: [ATProtoData] = []
        keys.reserveCapacity(chunkRanges.count)
        try await DriveBlockRunner.forEachOrdered(
            chunkRanges,
            maxConcurrency: maxConcurrency,
            operation: { _, item in
                let chunk = index.subdata(in: item.range)
                if let session {
                    return try await self.putEncryptedIndexChunk(
                        chunk,
                        revision: catalog.revision,
                        chunkIndex: item.index,
                        session: session
                    )
                } else {
                    return try await self.storePlainBlock(chunk)
                }
            },
            consume: { _, key in
                keys.append(.string(key))
            }
        )
        let key = Self.revisionKey(catalog.revision)
        let format = descriptor == nil ? 1 : DriveSpaceVaultDescriptor.formatVersion
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.revisionCollection), "format": .integer(format),
            "revision": .integer(catalog.revision), "blocks": .array(keys),
        ]))
        try await checkPolicy()
        // createRecord rejects a competing writer at the same sequence number.
        // On a lost response, accept only this exact snapshot at that exact path.
        do {
            try await wire.create(Self.revisionCollection, key, record)
        } catch {
            try Task.checkCancellation()
            guard let stored = try? await wire.read(Self.revisionCollection, key) else {
                if let pass = activeSyncPass() {
                    await pass.clearHead()
                }
                throw error
            }
            guard try stored.toData() == record.toData() else {
                if let pass = activeSyncPass() {
                    await pass.clearHead()
                }
                throw DriveError.conflict
            }
        }
        if let pass = activeSyncPass() {
            let blockKeys = keys.compactMap(\.stringValue)
            await pass.recordCommit(revision: catalog.revision, blocks: blockKeys, format: format)
        }
        await policyCache.clear()
    }

    public func put(_ data: Data, key: String) async throws {
        guard access != .reader else { throw DriveError.readOnly }
        guard (1...DriveFormat.blockSize).contains(data.count), DriveFormat.digest(data) == key else {
            throw DriveError.invalidBlock
        }
        if try vaultStore.vaultState(for: spaceURI) == .rotating {
            throw DriveError.conflict
        }
        let descriptor = try await encryptionDescriptor()
        if let descriptor {
            let session = try await requireUnlocked(descriptor)
            try await putEncrypted(data, key: key, session: session)
            return
        }
        try await putPlainBlock(data, key: key)
    }

    /// Asking would cost a request for each block.
    public func holds(_ key: String) -> Bool { true }

    public func get(_ key: String) async throws -> Data {
        try Task.checkCancellation()
        guard DriveFormat.isDigest(key) else { throw DriveError.invalidBlock }
        if let descriptor = try await encryptionDescriptor() {
            let session = try await requireUnlocked(descriptor)
            do {
                return try await getEncryptedBlock(plainDigest: key, session: session)
            } catch let error where error as? DriveError == .invalidCode || error as? DriveError == .missing {
                guard let freshDescriptor = try await reportedDescriptor() else {
                    throw DriveError.vaultMissing
                }
                guard freshDescriptor != descriptor else {
                    throw error
                }
                vaultCache.invalidateAll()
                await vaultCache.setDescriptor(freshDescriptor)
                let freshSession = try await requireUnlocked(freshDescriptor)
                return try await getEncryptedBlock(plainDigest: key, session: freshSession)
            }
        }
        return try await getPlainBlock(key)
    }

    private func storePlainBlock(_ bytes: Data) async throws -> String {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= DriveFormat.blockSize else { throw DriveError.invalidBlock }
        let key = DriveFormat.digest(bytes)
        try await putPlainBlock(bytes, key: key)
        return key
    }

    private func putPlainBlock(_ data: Data, key: String) async throws {
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.blockCollection), "data": .bytes(Bytes(data: data)),
        ]))
        try await checkPolicy()
        do {
            try await wire.create(Self.blockCollection, key, record)
        } catch {
            try Task.checkCancellation()
            // Identical content from a previous or interrupted upload is reusable.
            guard let previous = try? await getPlainBlock(key), previous == data else { throw error }
        }
    }

    private func getPlainBlock(_ key: String) async throws -> Data {
        let record = try await wire.read(Self.blockCollection, key)
        guard case .object(let fields) = try record.toData(),
              fields["$type"]?.stringValue == Self.blockCollection,
              fields["format"]?.intValue != DriveSpaceVaultDescriptor.formatVersion,
              case .bytes(let bytes) = fields["data"],
              (1...DriveFormat.blockSize).contains(bytes.data.count),
              DriveFormat.digest(bytes.data) == key else { throw DriveError.invalidBlock }
        return bytes.data
    }

    private func putEncrypted(
        _ data: Data,
        key: String,
        session: DriveSpaceCipher.Session
    ) async throws {
        let remoteKey = try session.remoteBlockKey(plainDigest: key)
        let sealed = try session.sealBlock(data, remoteKey: remoteKey)
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.blockCollection),
            "format": .integer(DriveSpaceVaultDescriptor.formatVersion),
            "data": .bytes(Bytes(data: sealed)),
        ]))
        try await checkPolicy()
        do {
            try await wire.create(Self.blockCollection, remoteKey, record)
        } catch {
            try Task.checkCancellation()
            guard let previous = try? await getEncryptedBlock(plainDigest: key, session: session),
                  previous == data else { throw error }
        }
    }

    private func getEncryptedBlock(
        plainDigest: String,
        session: DriveSpaceCipher.Session
    ) async throws -> Data {
        let remoteKey = try session.remoteBlockKey(plainDigest: plainDigest)
        let record = try await wire.read(Self.blockCollection, remoteKey)
        guard case .object(let fields) = try record.toData(),
              fields["$type"]?.stringValue == Self.blockCollection,
              fields["format"]?.intValue == DriveSpaceVaultDescriptor.formatVersion,
              case .bytes(let bytes) = fields["data"]
        else { throw DriveError.invalidBlock }
        let opened = try session.openBlock(bytes.data, remoteKey: remoteKey)
        guard (1...DriveFormat.blockSize).contains(opened.count),
              DriveFormat.digest(opened) == plainDigest
        else { throw DriveError.invalidBlock }
        return opened
    }

    private func putEncryptedIndexChunk(
        _ plain: Data,
        revision: Int,
        chunkIndex: Int,
        session: DriveSpaceCipher.Session
    ) async throws -> String {
        let plainDigest = DriveFormat.digest(plain)
        let remoteKey = try session.remoteIndexKey(
            revision: revision,
            chunkIndex: chunkIndex,
            plainChunkDigest: plainDigest
        )
        let sealed = try session.sealIndexChunk(
            plain,
            revision: revision,
            chunkIndex: chunkIndex,
            remoteKey: remoteKey
        )
        let record = ATProtocolUnknown(data: .object([
            "$type": .string(Self.blockCollection),
            "format": .integer(DriveSpaceVaultDescriptor.formatVersion),
            "data": .bytes(Bytes(data: sealed)),
        ]))
        try await checkPolicy()
        do {
            try await wire.create(Self.blockCollection, remoteKey, record)
        } catch {
            try Task.checkCancellation()
            let existing = try? await getEncryptedIndexChunk(
                remoteKey: remoteKey,
                revision: revision,
                chunkIndex: chunkIndex,
                session: session
            )
            guard existing == plain else { throw error }
        }
        return remoteKey
    }

    private func getEncryptedIndexChunk(
        remoteKey: String,
        revision: Int,
        chunkIndex: Int,
        session: DriveSpaceCipher.Session
    ) async throws -> Data {
        guard DriveFormat.isDigest(remoteKey) else { throw DriveError.invalidData }
        let record = try await wire.read(Self.blockCollection, remoteKey)
        guard case .object(let fields) = try record.toData(),
              fields["$type"]?.stringValue == Self.blockCollection,
              fields["format"]?.intValue == DriveSpaceVaultDescriptor.formatVersion,
              case .bytes(let bytes) = fields["data"]
        else { throw DriveError.invalidData }
        let opened = try session.openIndexChunk(
            bytes.data,
            revision: revision,
            chunkIndex: chunkIndex,
            remoteKey: remoteKey
        )
        guard (1...DriveFormat.blockSize).contains(opened.count) else { throw DriveError.invalidData }
        let plainDigest = DriveFormat.digest(opened)
        let expectedKey = try session.remoteIndexKey(
            revision: revision,
            chunkIndex: chunkIndex,
            plainChunkDigest: plainDigest
        )
        guard expectedKey == remoteKey else { throw DriveError.invalidData }
        return opened
    }
}

extension SpaceDriveStorage {
    /// The app and the local Swan test use identical Petrel requests and response checks.
    public static func make(
        ref: SpaceRef, access: Access,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore(),
        policy: @escaping @Sendable () async throws -> SpacePolicySummary,
        list: @escaping @Sendable (ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output,
        get: @escaping @Sendable (ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output,
        create: @escaping @Sendable (ComAtprotoSpaceCreateRecord.Input) async throws -> ComAtprotoSpaceCreateRecord.Output,
        applyWrites: (@Sendable (ComAtprotoSpaceApplyWrites.Input) async throws -> Void)? = nil,
        getLatestCommit: (@Sendable (ComAtprotoSpaceGetLatestCommit.Parameters) async throws -> ComAtprotoSpaceGetLatestCommit.Output)? = nil,
        listRepoOps: (@Sendable (ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output)? = nil
    ) throws -> Self {
        let did = try DID(didString: ref.spaceDID)
        let read: @Sendable (String, String) async throws -> ATProtocolUnknown = { collection, key in
            try Task.checkCancellation()
            let input = try ComAtprotoSpaceGetRecord.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                rkey: RecordKey(keyString: key))
            let response = try await get(input)
            let expected = try ref.recordURI(authorDID: ref.spaceDID, collection: collection, recordKey: key)
            guard response.uri == expected else { throw DriveError.invalidData }
            return response.value
        }
        let vault: @Sendable () async throws -> ATProtocolUnknown? = {
            try Task.checkCancellation()
            let input = try ComAtprotoSpaceListRecords.Parameters(
                space: ref,
                repo: did,
                collection: NSID(nsidString: Self.vaultCollection),
                limit: 10,
                cursor: nil,
                excludeValues: true
            )
            let page = try await list(input)
            guard page.records.contains(where: { $0.rkey.description == DriveSpaceVaultDescriptor.recordKey }) else {
                return nil
            }
            return try await read(Self.vaultCollection, DriveSpaceVaultDescriptor.recordKey)
        }
        let latest: @Sendable () async throws -> Record? = {
            let collection = Self.revisionCollection
            let key = try await latestKey { cursor in
                let input = try ComAtprotoSpaceListRecords.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                      limit: Self.revisionPageSize, cursor: cursor, excludeValues: true)
                return try await list(input)
            }
            guard let key else { return nil }
            return try await .init(key: key, value: read(collection, key))
        }
        let write: @Sendable (String, String, ATProtocolUnknown) async throws -> Void = { collection, key, record in
            try Task.checkCancellation()
            guard access != .reader else { throw DriveError.readOnly }
            let input = try ComAtprotoSpaceCreateRecord.Input(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                              rkey: RecordKey(keyString: key), validate: false, record: record)
            let stored: ComAtprotoSpaceCreateRecord.Output
            do {
                stored = try await create(input)
            } catch {
                throw Self.mapCreateRecordError(error)
            }
            let expected = try ref.recordURI(authorDID: ref.spaceDID, collection: collection, recordKey: key)
            guard stored.uri == expected else { throw DriveError.invalidData }
        }
        let applyWritesOp: (@Sendable ([WriteOperation]) async throws -> Void)?
        if let applyWrites {
            applyWritesOp = { operations in
                try Task.checkCancellation()
                guard access != .reader else { throw DriveError.readOnly }
                let writes: [ComAtprotoSpaceApplyWrites.InputWritesUnion] = try operations.map { operation in
                    switch operation {
                    case .create(let collection, let key, let record):
                        return .init(ComAtprotoSpaceApplyWrites.Create(
                            collection: try NSID(nsidString: collection),
                            rkey: try RecordKey(keyString: key),
                            value: record
                        ))
                    case .update(let collection, let key, let record):
                        return .init(ComAtprotoSpaceApplyWrites.Update(
                            collection: try NSID(nsidString: collection),
                            rkey: try RecordKey(keyString: key),
                            value: record
                        ))
                    }
                }
                let input = ComAtprotoSpaceApplyWrites.Input(
                    space: ref,
                    repo: did,
                    validate: false,
                    writes: writes
                )
                try await applyWrites(input)
            }
        } else {
            applyWritesOp = nil
        }
        let latestRev: @Sendable () async throws -> Int = {
            let collection = Self.revisionCollection
            guard let key = try await latestKey(fetch: { cursor in
                let input = try ComAtprotoSpaceListRecords.Parameters(space: ref, repo: did, collection: NSID(nsidString: collection),
                                                                      limit: Self.revisionPageSize, cursor: cursor, excludeValues: true)
                return try await list(input)
            }) else { return 0 }
            guard let number = Int(key), number > 0 else { throw DriveError.invalidData }
            return number
        }
        let latestCommitRev: (@Sendable () async throws -> String?)?
        if let fetchCommit = getLatestCommit {
            latestCommitRev = {
                try Task.checkCancellation()
                do {
                    let params = ComAtprotoSpaceGetLatestCommit.Parameters(space: ref, repo: did)
                    return try await fetchCommit(params).commit.rev.description
                } catch let error where Self.isRepoNotFound(error) {
                    return nil
                }
            }
        } else {
            latestCommitRev = nil
        }
        let repoOps: (@Sendable (String) async throws -> Set<String>?)?
        if let fetchOps = listRepoOps {
            repoOps = { sinceRev in
                guard let since = try? TID(tidString: sinceRev) else { return nil }
                var keys = Set<String>()
                var seen = Set<String>()
                var cursor: String?
                repeat {
                    try Task.checkCancellation()
                    do {
                        let params = ComAtprotoSpaceListRepoOps.Parameters(
                            space: ref,
                            repo: did,
                            since: since,
                            limit: Self.revisionPageSize,
                            cursor: cursor,
                            excludeValues: true
                        )
                        let page = try await fetchOps(params)
                        for entry in page.ops where entry.collection.description == Self.revisionCollection {
                            keys.insert(entry.rkey.description)
                        }
                        cursor = page.cursor
                    } catch let error where Self.isRepoOpsRefusal(error) {
                        return nil
                    }
                    if let cursor {
                        guard !cursor.isEmpty else { break }
                        guard seen.count < 10_000, seen.insert(cursor).inserted else { return nil }
                    }
                } while cursor != nil
                return keys
            }
        } else {
            repoOps = nil
        }
        return Self(
            access: access,
            wire: .init(
                policy: policy,
                latest: latest,
                read: read,
                create: write,
                applyWrites: applyWritesOp,
                latestRevisionNumber: latestRev,
                vault: vault,
                latestCommitRev: latestCommitRev,
                listRepoOps: repoOps
            ),
            spaceURI: ref.uriString(),
            vaultStore: vaultStore,
            rotationLockURL: DriveSharedContainer.isFixtureEnvironment()
                ? nil
                : DriveCrossProcessLock.vaultRotationLockURL(forSpaceURI: ref.uriString())
        )
    }

    /// Pure Petrel-only factory for background agents and the File Provider extension.
    /// Matches `DriveSpaces.personal()` semantics without depending on UI or AccountStore.
    public static func personal(
        client: ATProtoClient,
        did: String,
        vaultStore: any DriveVaultKeyStore = KeychainDriveVaultKeyStore()
    ) throws -> Self {
        let checkAccount: @Sendable () async throws -> Void = {
            try Task.checkCancellation()
            let (activeDID, _, _) = await client.getActiveAccountInfo()
            guard activeDID == did else { throw DriveError.accountChanged }
        }
        let ref = try SpaceRef(spaceDID: did, spaceType: personalType, skey: "self")
        return try make(
            ref: ref,
            access: .personal,
            vaultStore: vaultStore,
            policy: {
                try await checkAccount()
                do {
                    let (status, output) = try await client.com.atproto.space.getSpace(input: .init(space: ref))
                    guard (200...299).contains(status), let output, output.space == ref else { throw DriveError.wrongPolicy }
                    return SpacePolicyHelper.summarizePolicy(output.policy)
                } catch let typed as ATProtoError<ComAtprotoSpaceGetSpace.Error> where typed.error == .spaceNotFound {
                    throw DriveError.notConfigured
                } catch let xrpc as ATProtoXRPCError where xrpc.error == "SpaceNotFound" {
                    throw DriveError.notConfigured
                }
            },
            list: { input in
                try await checkAccount()
                do {
                    let (status, output) = try await client.com.atproto.space.listRecords(input: input)
                    guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                    return output
                } catch let typed as ATProtoError<ComAtprotoSpaceListRecords.Error> where typed.error == .repoNotFound && input.cursor == nil {
                    return .init(records: [])
                } catch let xrpc as ATProtoXRPCError where xrpc.error == "RepoNotFound" && input.cursor == nil {
                    return .init(records: [])
                }
            },
            get: { input in
                try await checkAccount()
                let (status, output) = try await client.com.atproto.space.getRecord(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.invalidBlock }
                return output
            },
            create: { input in
                try await checkAccount()
                do {
                    let (status, output) = try await client.com.atproto.space.createRecord(input: input)
                    return try Self.unwrapCreateRecordResponse(status: status, output: output)
                } catch {
                    throw Self.mapCreateRecordError(error)
                }
            },
            applyWrites: { input in
                try await checkAccount()
                let (status, _) = try await client.com.atproto.space.applyWrites(input: input)
                guard (200...299).contains(status) else { throw DriveError.invalidData }
            },
            getLatestCommit: { input in
                try await checkAccount()
                let (status, output) = try await client.com.atproto.space.getLatestCommit(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            },
            listRepoOps: { input in
                try await checkAccount()
                let (status, output) = try await client.com.atproto.space.listRepoOps(input: input)
                guard (200...299).contains(status), let output else { throw DriveError.unsupportedServer }
                return output
            }
        )
    }

    public static func latestKey(fetch: @Sendable (String?) async throws -> ComAtprotoSpaceListRecords.Output) async throws -> String? {
        var cursor: String?
        var seen = Set<String>()
        var latest: String?
        repeat {
            try Task.checkCancellation()
            let page = try await fetch(cursor)
            for record in page.records {
                let key = record.rkey.description
                guard record.collection.description == SpaceDriveStorage.revisionCollection, key.utf8.count == 12,
                      let number = Int(key), number > 0, key == SpaceDriveStorage.revisionKey(number) else {
                    throw DriveError.invalidData
                }
                if key > (latest ?? "") { latest = key }
            }
            guard let next = page.cursor, !next.isEmpty else { break }
            guard seen.count < 10_000, seen.insert(next).inserted else { throw DriveError.invalidData }
            cursor = next
        } while cursor != nil
        return latest
    }

    static func mapCreateRecordError(_ error: any Error) -> Error {
        if let serverError = error as? any DriveV3ServerError {
            if serverError.name == "AccountBlobQuotaExceeded" {
                return DriveError.storageFull
            }
            if serverError.statusCode == 403 {
                return DriveError.uploadPermissionMissing
            }
            if serverError.statusCode == 413 || serverError.name == "BlobTooLarge" {
                return DriveError.tooLarge
            }
        }
        return error
    }

    static func unwrapCreateRecordResponse(
        status: Int,
        output: ComAtprotoSpaceCreateRecord.Output?
    ) throws -> ComAtprotoSpaceCreateRecord.Output {
        if status == 413 {
            throw DriveError.tooLarge
        }
        if status == 403 {
            throw DriveError.uploadPermissionMissing
        }
        guard (200...299).contains(status) else {
            throw ATProtoXRPCError(
                error: "CreateRecordFailed",
                message: "HTTP \(status)",
                statusCode: status
            )
        }
        guard let output else {
            throw DriveError.invalidData
        }
        return output
    }
}

/// Drive only manages membership of its own shared copies. Full Space policy
/// administration stays in Spaces. A missing page cannot be treated as proof
/// that someone no longer has access.
public struct DriveShareAccess: Sendable {
    public let ref: SpaceRef
    private let validate: @Sendable () async throws -> Void
    private let list: @Sendable (ComAtprotoMemberspaceListMembers.Parameters) async throws -> ComAtprotoMemberspaceListMembers.Output
    private let remove: @Sendable (ComAtprotoMemberspaceRemoveMembers.Input) async throws -> Void

    public init(ref: SpaceRef, owner: String, validate: @escaping @Sendable () async throws -> Void,
                list: @escaping @Sendable (ComAtprotoMemberspaceListMembers.Parameters) async throws -> ComAtprotoMemberspaceListMembers.Output,
                remove: @escaping @Sendable (ComAtprotoMemberspaceRemoveMembers.Input) async throws -> Void) throws {
        guard ref.spaceDID == owner, ref.spaceType == SpaceDriveStorage.shareType else { throw DriveError.readOnly }
        self.ref = ref
        self.validate = validate
        self.list = list
        self.remove = remove
    }

    public func members() async throws -> [SpaceMemberEntry] {
        try await validate()
        var entries = [SpaceMemberEntry]()
        var ids = Set<String>()
        var cursors = Set<String>()
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await list(.init(space: ref, cursor: cursor))
            for member in page.members {
                let id = member.did.description
                guard ids.insert(id).inserted else { throw DriveError.invalidData }
                if id != ref.spaceDID {
                    entries.append(SpaceMemberEntry(did: id, read: member.read, write: member.write))
                }
            }
            guard let next = page.cursor, !next.isEmpty else { break }
            guard cursors.count < 10_000, cursors.insert(next).inserted else { throw DriveError.invalidData }
            cursor = next
        } while cursor != nil
        return entries
    }

    /// Do not release access until this fresh, restricted Space has returned the
    /// published catalog. Never add readers to an unrelated or previously used drive.
    public func publish(_ subset: DriveCatalog, from source: any DriveStorage, to target: SpaceDriveStorage,
                        readers: DriveReaders, progress: @escaping DriveProgress = { _, _ in },
                        put: @Sendable (ComAtprotoMemberspacePutMembers.Input) async throws -> Void) async throws -> DriveChange {
        guard readers.owner == ref.spaceDID else { throw DriveError.accountChanged }
        guard target.access == .outgoing, !subset.items.isEmpty,
              subset.items.values.allSatisfy({ !$0.starred && $0.trashedAt == nil && $0.versions.count <= 1 }),
              try await target.load() == DriveCatalog(), try await members().isEmpty else { throw DriveError.wrongPolicy }
        let published = try await DriveCopy.transfer(subset, from: source, to: target, catalog: DriveCatalog(), parent: nil, progress: progress)
        guard try await target.load() == published.catalog else { throw DriveError.conflict }
        _ = try await grantInitialAccess(readers, put: put)
        return published
    }

    /// A new shared copy starts with no readers. Write a single membership
    /// update, then confirm the exact resulting rights across every page.
    /// A missing write response is safe to accept only after this readback.
    public func grantInitialAccess(_ readers: DriveReaders,
                                   put: @Sendable (ComAtprotoMemberspacePutMembers.Input) async throws -> Void)
        async throws -> [SpaceMemberEntry] {
        guard readers.owner == ref.spaceDID else { throw DriveError.accountChanged }
        let grants = try readers.people.map { person in
            try ComAtprotoMemberspaceDefs.Member(did: DID(didString: person.did), read: true, write: false)
        }
        guard try await members().isEmpty else { throw DriveError.wrongPolicy }
        try Task.checkCancellation()
        do {
            try await put(.init(space: ref, members: grants))
        } catch {
            try Task.checkCancellation()
            // Resolve an ambiguous result without retrying a permission change.
        }
        do {
            let current = try await members()
            guard Set(current.map(\.did)) == Set(readers.people.map(\.did)),
                  current.allSatisfy({ $0.read && !$0.write }) else { throw DriveError.unconfirmedShare }
            return current
        } catch {
            try Task.checkCancellation()
            throw DriveError.unconfirmedShare
        }
    }

    public func revoke(_ identifier: String) async throws -> [SpaceMemberEntry] {
        guard identifier != ref.spaceDID else { throw DriveError.readOnly }
        let did = try DID(didString: identifier)
        try await validate()
        try Task.checkCancellation()
        try await remove(.init(space: ref, dids: [did]))
        let current = try await members()
        guard !current.contains(where: { $0.did == identifier }) else { throw DriveError.unsupportedServer }
        return current
    }
}

/// Resolve handles before presenting the final confirmation. The values granted
/// are exactly these DIDs even if a handle changes owners while the sheet is open.
public struct DriveReaders: Equatable, Sendable {
    public struct Person: Identifiable, Equatable, Sendable {
        public let entered: String
        public let did: String
        public var id: String { did }

        public init(entered: String, did: String) {
            self.entered = entered
            self.did = did
        }
    }

    public let owner: String
    public let people: [Person]

    private init(owner: String, people: [Person]) {
        self.owner = owner
        self.people = people
    }

    private struct Entry: Sendable {
        let entered: String
        let identifier: String
    }

    public static func resolve(_ input: String, owner: String,
                               maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                               using lookup: @escaping @Sendable (String) async throws -> String) async throws -> Self {
        let names = input.split { $0 == "," || $0.isWhitespace }
        guard (1...100).contains(names.count) else { throw DriveError.invalidReaders }
        var entries: [Entry] = []
        entries.reserveCapacity(names.count)
        for name in names {
            try Task.checkCancellation()
            let entered = String(name)
            let identifier = entered.hasPrefix("@") ? String(entered.dropFirst()) : entered
            guard !identifier.isEmpty else { throw DriveError.invalidReaders }
            entries.append(Entry(entered: entered, identifier: identifier))
        }
        var people: [Person] = []
        people.reserveCapacity(entries.count)
        var seen = Set([owner])
        try await DriveBlockRunner.forEachOrdered(
            entries,
            maxConcurrency: maxConcurrency,
            operation: { _, entry in
                entry.identifier.hasPrefix("did:") ? entry.identifier : try await lookup(entry.identifier)
            },
            consume: { index, did in
                guard DID.isValidDID(did), seen.insert(did).inserted else { throw DriveError.invalidReaders }
                people.append(Person(entered: entries[index].entered, did: did))
            }
        )
        return Self(owner: owner, people: people)
    }
}
