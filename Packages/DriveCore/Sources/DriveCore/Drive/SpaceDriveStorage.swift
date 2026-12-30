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

private actor SpacePolicyCache {
    private let ttl: Duration
    private var verifiedAt: ContinuousClock.Instant?
    private var generation: UInt64 = 0
    private var inFlight: (id: UUID, task: Task<SpacePolicySummary, any Error>)?
    private var waiters: [UUID: Set<UUID>] = [:]

    init(ttl: Duration) {
        self.ttl = ttl
    }

    func clear() {
        generation &+= 1
        verifiedAt = nil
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

    func check(
        forceRefresh: Bool = false,
        fetch: @escaping @Sendable () async throws -> SpacePolicySummary,
        validate: @escaping @Sendable (SpacePolicySummary) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        if !forceRefresh, let verifiedAt, ttl > .zero, ContinuousClock.now < verifiedAt.advanced(by: ttl) {
            return
        }
        if forceRefresh {
            generation &+= 1
            verifiedAt = nil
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
            }
            throw error
        }
        if startedGeneration == generation {
            verifiedAt = ContinuousClock.now
        }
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

    public struct Transport: Sendable {
        public let policy: @Sendable () async throws -> SpacePolicySummary
        public let latest: @Sendable () async throws -> Record?
        public let read: @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown
        public let create: @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void
        public let latestRevisionNumber: (@Sendable () async throws -> Int)?
        public let vault: (@Sendable () async throws -> ATProtocolUnknown?)?
        public let latestCommitRev: (@Sendable () async throws -> String?)?
        public let listRepoOps: (@Sendable (_ sinceRev: String) async throws -> Set<String>?)?

        public init(
            policy: @escaping @Sendable () async throws -> SpacePolicySummary,
            latest: @escaping @Sendable () async throws -> Record?,
            read: @escaping @Sendable (_ collection: String, _ key: String) async throws -> ATProtocolUnknown,
            create: @escaping @Sendable (_ collection: String, _ key: String, _ record: ATProtocolUnknown) async throws -> Void,
            latestRevisionNumber: (@Sendable () async throws -> Int)? = nil,
            vault: (@Sendable () async throws -> ATProtocolUnknown?)? = nil,
            latestCommitRev: (@Sendable () async throws -> String?)? = nil,
            listRepoOps: (@Sendable (_ sinceRev: String) async throws -> Set<String>?)? = nil
        ) {
            self.policy = policy
            self.latest = latest
            self.read = read
            self.create = create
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

    public init(
        access: Access,
        wire: Transport,
        spaceURI: String = "",
        vaultStore: any DriveVaultKeyStore = InMemoryDriveVaultKeyStore(),
        policyCacheTTL: Duration = SpaceDriveStorage.defaultPolicyCacheTTL,
        maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
        lockRegistry: SpaceVaultLockRegistry = .shared
    ) {
        self.access = access
        self.wire = wire
        self.spaceURI = spaceURI
        self.vaultStore = vaultStore
        self.maxConcurrency = max(1, maxConcurrency)
        self.lockRegistry = lockRegistry
        let cache = SpaceVaultCache(spaceURI: spaceURI, lockRegistry: lockRegistry)
        self.vaultCache = cache
        lockRegistry.register(cache, for: spaceURI)
        self.policyCache = SpacePolicyCache(ttl: policyCacheTTL)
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
            guard known != .encrypted else { throw DriveError.vaultMissing }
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
        if try vaultStore.vaultState(for: spaceURI) == .encrypted { return true }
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
        return try await catalog(at: latest, session: session)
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

    private func commit(_ catalog: DriveCatalog, replacing revision: Int, allowPlaintextBase: Bool) async throws {
        guard access != .reader else { throw DriveError.readOnly }
        try requireLocallyUnlocked()
        try await checkPolicy(forceRefresh: true)
        let descriptor = try await encryptionDescriptor()
        let session: DriveSpaceCipher.Session?
        if let descriptor {
            session = try await requireUnlocked(descriptor)
        } else {
            session = nil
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
            return try await getEncryptedBlock(plainDigest: key, session: session)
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
                latestRevisionNumber: latestRev,
                vault: vault,
                latestCommitRev: latestCommitRev,
                listRepoOps: repoOps
            ),
            spaceURI: ref.uriString(),
            vaultStore: vaultStore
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

    public static func mapCreateRecordError(_ error: any Error) -> Error {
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

    public static func unwrapCreateRecordResponse(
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
