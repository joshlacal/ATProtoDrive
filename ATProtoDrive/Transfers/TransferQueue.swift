import DriveCore
import Foundation
import Observation

/// Progress and state callback passed into each transfer operation.
public typealias TransferProgressHandler = @Sendable (
    _ state: TransferState,
    _ bytesCompleted: Int64,
    _ totalBytes: Int64?
) -> Void

/// Async unit of work executed by `TransferQueue`.
/// Returns an optional local destination `URL` once the transfer completes.
public typealias TransferOperation = @Sendable (
    _ report: @escaping TransferProgressHandler
) async throws -> URL?

/// Replay factory that reconstructs an executable `TransferOperation` from a persisted
/// `TransferJobRecord`'s non-secret `retryDescriptor` after app relaunch.
public typealias TransferDescriptorReplayHandler = @MainActor (TransferJobRecord) -> TransferOperation?

/// Serialize the final cancellation check with cancel(jobID:). Once a public
/// file or folder can become visible, only the filesystem result can settle it.
@MainActor @Observable
final class PublicFilePublication {
    private(set) var started = false

    func begin() throws {
        try Task.checkCancellation()
        started = true
    }
}

struct TransferPersistenceWriteOutcome: Sendable {
    let writtenRevision: UInt64
    let errorMessage: String?
}

/// Serialized background actor executing all `TransferStore` disk reads and atomic
/// writes off `@MainActor`, coalescing rapid non-terminal updates while preserving
/// strict revision ordering and never delaying terminal immediate writes.
actor TransferPersistenceActor {
    private let store: TransferStore
    private let coalesceInterval: Duration
    private var latestRevision: UInt64 = 0
    private var writtenRevision: UInt64 = 0
    private var lastErrorMessage: String?
    private var pendingSnapshot: (revision: UInt64, jobs: [TransferJobRecord])?
    private var debounceTask: Task<Void, Never>?

    init(store: TransferStore, coalesceInterval: Duration) {
        self.store = store
        self.coalesceInterval = coalesceInterval
    }

    func load(normalizeInFlight: Bool, now: Date) throws -> TransferStore.LoadResult {
        try store.loadWithStatus(normalizeInFlight: normalizeInFlight, now: now)
    }

    func enqueueWrite(
        jobs: [TransferJobRecord],
        revision: UInt64,
        immediate: Bool,
        onDebouncedWrite: @escaping @Sendable (TransferPersistenceWriteOutcome) -> Void
    ) -> TransferPersistenceWriteOutcome? {
        guard revision > latestRevision else {
            // If an earlier immediate (e.g. terminal) write arrives after a newer
            // debounced non-terminal write due to Task scheduling order, flush the
            // pending newer snapshot immediately so terminal state is never delayed.
            if immediate, pendingSnapshot != nil {
                debounceTask?.cancel()
                debounceTask = nil
                return drainPendingWrite()
            }
            return nil
        }
        latestRevision = revision
        pendingSnapshot = (revision, jobs)

        if immediate {
            debounceTask?.cancel()
            debounceTask = nil
            return drainPendingWrite()
        }

        if debounceTask == nil {
            let interval = coalesceInterval
            debounceTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self?.handleDebounceTimerFired(onDebouncedWrite: onDebouncedWrite)
            }
        }
        return nil
    }

    func flush(
        jobs: [TransferJobRecord],
        revision: UInt64
    ) -> TransferPersistenceWriteOutcome {
        if revision > latestRevision {
            latestRevision = revision
            pendingSnapshot = (revision, jobs)
        }
        debounceTask?.cancel()
        debounceTask = nil
        if let outcome = drainPendingWrite() {
            return outcome
        }
        return TransferPersistenceWriteOutcome(
            writtenRevision: writtenRevision,
            errorMessage: lastErrorMessage
        )
    }

    func waitUntilIdle() -> TransferPersistenceWriteOutcome? {
        debounceTask?.cancel()
        debounceTask = nil
        return drainPendingWrite()
    }

    private func handleDebounceTimerFired(
        onDebouncedWrite: @escaping @Sendable (TransferPersistenceWriteOutcome) -> Void
    ) {
        guard !Task.isCancelled else { return }
        debounceTask = nil
        if let outcome = drainPendingWrite() {
            onDebouncedWrite(outcome)
        }
    }

    private func drainPendingWrite() -> TransferPersistenceWriteOutcome? {
        guard let pending = pendingSnapshot else {
            return nil
        }
        pendingSnapshot = nil
        do {
            try store.save(pending.jobs)
            writtenRevision = pending.revision
            lastErrorMessage = nil
            return TransferPersistenceWriteOutcome(
                writtenRevision: pending.revision,
                errorMessage: nil
            )
        } catch {
            let message = TransferQueue.redactedErrorMessage(for: error)
            lastErrorMessage = message
            return TransferPersistenceWriteOutcome(
                writtenRevision: pending.revision,
                errorMessage: message
            )
        }
    }
}

/// App-scoped durable transfer queue managing execution, cancellation fencing,
/// retry closures, and atomic metadata persistence.
@MainActor @Observable
public final class TransferQueue {
    nonisolated public static let accountRemovalInterruptionMessage =
        "Interrupted because account access was removed."
    nonisolated public static let defaultMaxFinishedHistoryCount = 200
    nonisolated public static let defaultMaxTerminalResultCacheCount = 256
    nonisolated public static let defaultCoalesceInterval: Duration = .milliseconds(250)

    public private(set) var jobs: [TransferJobRecord] = []
    public private(set) var lastPersistenceError: String?
    public private(set) var telemetryByJobID: [UUID: TransferTelemetry] = [:]

    public var activeCount: Int {
        jobs.filter(\.state.isActive).count
    }

    public var finishedCount: Int {
        finishedCount(matching: { _ in true })
    }

    public var completedCount: Int {
        completedCount(matching: { _ in true })
    }

    public var attentionCount: Int {
        jobs.filter { $0.state == .failed || $0.state == .interrupted }.count
    }

    public var retryableCount: Int {
        retryableCount(matching: { _ in true })
    }

    public var aggregateBytesPerSecond: Double {
        aggregateBytesPerSecond(matching: { _ in true })
    }

    public func finishedCount(matching predicate: (TransferJobRecord) -> Bool) -> Int {
        jobs.filter { $0.state.isFinished && predicate($0) }.count
    }

    public func completedCount(matching predicate: (TransferJobRecord) -> Bool) -> Int {
        jobs.filter { $0.state == .completed && predicate($0) }.count
    }

    public func retryableCount(matching predicate: (TransferJobRecord) -> Bool) -> Int {
        jobs.filter { predicate($0) && canRetry(jobID: $0.id) }.count
    }

    public func aggregateBytesPerSecond(matching predicate: (TransferJobRecord) -> Bool) -> Double {
        jobs.reduce(0.0) { total, job in
            guard predicate(job),
                  job.state == .running || job.state == .verifying,
                  let rate = telemetryByJobID[job.id]?.bytesPerSecond,
                  rate.isFinite, rate > 0 else {
                return total
            }
            return total + rate
        }
    }

    public func telemetry(for jobID: UUID) -> TransferTelemetry? {
        telemetryByJobID[jobID]
    }

    private struct ActiveTaskHandle {
        let generation: UInt64
        let requiredAccountDIDs: Set<String>
        let task: Task<Void, Never>
        var publication: PublicFilePublication?
    }

    private struct ProgressSample {
        let bytesCompleted: Int64
        let timestamp: Date
        let smoothedBytesPerSecond: Double?
    }

    @ObservationIgnored private let store: TransferStore
    @ObservationIgnored private let persistenceActor: TransferPersistenceActor
    @ObservationIgnored private let persistChanges: Bool
    @ObservationIgnored private let maxFinishedHistoryCount: Int
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var hasCompletedInitialRestore: Bool
    @ObservationIgnored private var hasUnpersistedChangesBeforeRestore = false
    @ObservationIgnored private var persistenceBlockedByRestoreFailure = false
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var persistenceRevision: UInt64 = 0
    @ObservationIgnored private var lastWrittenRevision: UInt64 = 0
    @ObservationIgnored private var lastReportedWriteRevision: UInt64 = 0
    @ObservationIgnored private var activeTasks: [UUID: ActiveTaskHandle] = [:]
    @ObservationIgnored private var executionGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored private var progressSamples: [UUID: ProgressSample] = [:]
    @ObservationIgnored private var retryPolicies: [UUID: TransferRetryPolicy] = [:]
    @ObservationIgnored private var terminalResults: [UUID: TransferJobRecord] = [:]
    @ObservationIgnored private var terminalResultOrder: [UUID] = []
    // Removing an account can revoke retry/resume without changing a finished job's state.
    private var retryOperations: [UUID: TransferOperation] = [:]
    private var resumableOperations: [UUID: TransferOperation] = [:]
    private var descriptorReplayer: TransferDescriptorReplayHandler?

    public init(
        store: TransferStore = TransferStore(),
        restoreOnInit: Bool = true,
        persistChanges: Bool = true,
        maxFinishedHistoryCount: Int = TransferQueue.defaultMaxFinishedHistoryCount,
        coalesceInterval: Duration = TransferQueue.defaultCoalesceInterval,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.persistenceActor = TransferPersistenceActor(
            store: store,
            coalesceInterval: coalesceInterval
        )
        self.persistChanges = persistChanges
        self.maxFinishedHistoryCount = max(0, maxFinishedHistoryCount)
        self.now = now
        self.sleep = sleep
        self.hasCompletedInitialRestore = restoreOnInit || !persistChanges
        if restoreOnInit {
            reloadFromStore()
        }
    }

    /// Creates an ephemeral in-memory queue that never reads from or writes to disk.
    /// Useful for SwiftUI previews, fixtures, and isolated tests.
    public static func inMemory(
        maxFinishedHistoryCount: Int = TransferQueue.defaultMaxFinishedHistoryCount,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) -> TransferQueue {
        TransferQueue(
            store: TransferStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("ATProtoDrive-in-memory-\(UUID().uuidString).json")
            ),
            restoreOnInit: false,
            persistChanges: false,
            maxFinishedHistoryCount: maxFinishedHistoryCount,
            now: now,
            sleep: sleep
        )
    }

    /// Registers the handler used to reconstruct replayable operations from persisted
    /// `TransferRetryDescriptor` values across app relaunches.
    public func registerDescriptorReplayer(_ handler: @escaping TransferDescriptorReplayHandler) {
        descriptorReplayer = handler
    }

    /// Asynchronously restores persisted transfer records from disk in a single pass
    /// off the main actor, normalizing stale in-flight records and safely merging any
    /// jobs enqueued before restoration completed.
    public func restore() async {
        if hasCompletedInitialRestore {
            return
        }
        if let existingTask = restoreTask {
            await existingTask.value
            return
        }
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performRestore()
        }
        restoreTask = task
        await task.value
    }

    private func performRestore() async {
        defer { restoreTask = nil }
        guard !hasCompletedInitialRestore else { return }

        let timestamp = now()
        let actor = persistenceActor
        do {
            let result = try await actor.load(normalizeInFlight: true, now: timestamp)
            mergeRestoredRecords(result.records)
            persistenceBlockedByRestoreFailure = false
            let prunedAny = pruneFinishedHistoryIfNeeded()
            hasCompletedInitialRestore = true
            updatePersistenceCapacityErrorIfNeeded()
            let hadEarlyChanges = hasUnpersistedChangesBeforeRestore
            hasUnpersistedChangesBeforeRestore = false
            if persistChanges && (result.normalizedInFlight || prunedAny || hadEarlyChanges) {
                schedulePersistence(immediate: true)
            }
        } catch {
            persistenceBlockedByRestoreFailure = true
            hasCompletedInitialRestore = true
            hasUnpersistedChangesBeforeRestore = false
            lastPersistenceError = Self.redactedErrorMessage(for: error)
        }
    }

    /// Reloads persisted job records from disk in a single pass, normalizing any stale
    /// in-flight records (`queued`, `discovering`, `running`, `paused`, `verifying`) to
    /// `.interrupted`. Retained for synchronous test initialization; production startup
    /// should use `restore()` off the main actor.
    public func reloadFromStore() {
        do {
            let timestamp = now()
            let result = try store.loadWithStatus(normalizeInFlight: true, now: timestamp)
            jobs = result.records
            persistenceBlockedByRestoreFailure = false
            removeAllTerminalResults()
            let prunedAny = pruneFinishedHistoryIfNeeded()
            hasCompletedInitialRestore = true
            hasUnpersistedChangesBeforeRestore = false
            updatePersistenceCapacityErrorIfNeeded()
            if persistChanges && (result.normalizedInFlight || prunedAny) {
                schedulePersistence(immediate: true)
            }
        } catch {
            persistenceBlockedByRestoreFailure = true
            hasCompletedInitialRestore = true
            hasUnpersistedChangesBeforeRestore = false
            lastPersistenceError = Self.redactedErrorMessage(for: error)
        }
    }

    /// Awaits completion of any pending or coalesced background persistence writes.
    /// Useful for deterministic tests and graceful shutdown.
    public func flushPersistence() async {
        if !hasCompletedInitialRestore {
            await restore()
        }
        guard persistChanges, !persistenceBlockedByRestoreFailure else { return }
        if persistenceRevision > lastWrittenRevision {
            let snapshot = jobs
            let revision = persistenceRevision
            let outcome = await persistenceActor.flush(jobs: snapshot, revision: revision)
            applyWriteOutcome(outcome)
        } else if let outcome = await persistenceActor.waitUntilIdle() {
            applyWriteOutcome(outcome)
        }
    }

    /// Looks up a transfer job by identifier.
    public func job(id: UUID) -> TransferJobRecord? {
        jobs.first { $0.id == id }
    }

    /// Returns the recorded terminal snapshot for `id`, even if finished-history retention
    /// evicted the job from `jobs` to preserve retryable work.
    public func terminalResult(for id: UUID) -> TransferJobRecord? {
        terminalResults[id]
    }

    /// Enqueues a new transfer job, persists it immediately, and launches execution off the main actor.
    @discardableResult
    public func enqueueAndRun(
        kind: TransferKind,
        title: String,
        subtitle: String? = nil,
        requiredAccountDIDs: Set<String> = [],
        destinationPath: String? = nil,
        allowRetry: Bool = true,
        retryDescriptor: TransferRetryDescriptor? = nil,
        retryPolicy: TransferRetryPolicy = .default,
        operation: @escaping TransferOperation
    ) -> UUID {
        let timestamp = now()
        let effectiveDescriptor = allowRetry ? retryDescriptor : nil
        let effectivePolicy = allowRetry ? retryPolicy : .none
        let record = TransferJobRecord(
            id: UUID(),
            kind: kind,
            title: title,
            subtitle: subtitle,
            state: .queued,
            requiredAccountDIDs: requiredAccountDIDs,
            bytesCompleted: 0,
            totalBytes: nil,
            destinationPath: destinationPath,
            errorMessage: nil,
            createdAt: timestamp,
            updatedAt: timestamp,
            retryDescriptor: effectiveDescriptor
        )
        jobs.insert(record, at: 0)
        // One-shot operations may contain ephemeral recovery codes or scoped permissions.
        if allowRetry {
            retryOperations[record.id] = operation
            resumableOperations[record.id] = operation
            retryPolicies[record.id] = effectivePolicy
        }
        _ = pruneFinishedHistoryIfNeeded()
        schedulePersistence(immediate: true)
        startTask(
            for: record.id,
            requiredAccountDIDs: requiredAccountDIDs,
            retryPolicy: effectivePolicy,
            operation: operation
        )
        return record.id
    }

    @discardableResult
    func enqueuePublicFile(
        title: String, subtitle: String,
        operation: @escaping @Sendable (PublicFilePublication, @escaping TransferProgressHandler) async throws -> URL
    ) -> UUID {
        let publication = PublicFilePublication()
        let id = enqueueAndRun(kind: .blobDownload, title: title, subtitle: subtitle, allowRetry: false) { report in
            try await operation(publication, report)
        }
        // begin() must hop to this actor, so registration always happens first.
        activeTasks[id]?.publication = publication
        return id
    }

    func isPublishing(jobID: UUID) -> Bool {
        activeTasks[jobID]?.publication?.started == true
    }

    /// Cancels an active job and fences any late progress or completion callbacks from its running task.
    public func cancel(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].state.isActive, !isPublishing(jobID: jobID) else { return }

        executionGenerations[jobID] = (executionGenerations[jobID] ?? 0) &+ 1
        jobs[index].state = .cancelled
        jobs[index].phaseDescription = nil
        jobs[index].errorMessage = nil
        jobs[index].updatedAt = now()
        resumableOperations.removeValue(forKey: jobID)
        clearTelemetry(for: jobID)
        recordTerminalResult(jobs[index])
        _ = pruneFinishedHistoryIfNeeded()
        schedulePersistence(immediate: true)

        activeTasks[jobID]?.task.cancel()
    }

    /// Whether an active job can be paused in place.
    public func canPause(jobID: UUID) -> Bool {
        guard let record = jobs.first(where: { $0.id == jobID }) else { return false }
        return record.state.isActive
            && record.state != .paused
            && !isPublishing(jobID: jobID)
            && resumableOperations[jobID] != nil
    }

    /// Pauses an active job, cancelling its in-flight task while preserving progress and resume eligibility.
    public func pause(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard canPause(jobID: jobID) else { return }

        executionGenerations[jobID] = (executionGenerations[jobID] ?? 0) &+ 1
        jobs[index].state = .paused
        jobs[index].updatedAt = now()
        clearTelemetry(for: jobID)
        schedulePersistence(immediate: true)

        activeTasks[jobID]?.task.cancel()
    }

    /// Whether a paused job can be resumed.
    public func canResume(jobID: UUID) -> Bool {
        guard let record = jobs.first(where: { $0.id == jobID }) else { return false }
        return record.state == .paused && resumableOperations[jobID] != nil
    }

    /// Resumes a paused job and re-launches its operation.
    public func resume(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard canResume(jobID: jobID), let operation = resumableOperations[jobID] else { return }

        activeTasks[jobID]?.task.cancel()
        jobs[index].state = .queued
        jobs[index].errorMessage = nil
        jobs[index].updatedAt = now()
        let requiredDIDs = jobs[index].requiredAccountDIDs
        removeTerminalResult(for: jobID)
        clearTelemetry(for: jobID)
        schedulePersistence(immediate: true)

        startTask(for: jobID, requiredAccountDIDs: requiredDIDs, operation: operation)
    }

    /// Reorders jobs in the queue by moving offsets and persisting explicit priority order.
    public func moveJobs(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        var reordered = jobs
        let moving = source.sorted().map { reordered[$0] }
        let removedBeforeDestination = source.filter { $0 < destination }.count
        for index in source.sorted(by: >) {
            reordered.remove(at: index)
        }
        let targetIndex = max(0, min(destination - removedBeforeDestination, reordered.count))
        reordered.insert(contentsOf: moving, at: targetIndex)
        applyManualPriorityOrder(reordered)
    }

    /// Reorders jobs based on a filtered/visible subset of IDs (e.g., from `ActivityView` `.onMove`).
    public func reorder(visibleJobIDs: [UUID], fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty, !visibleJobIDs.isEmpty else { return }
        var updatedVisible = visibleJobIDs
        let moving = source.sorted().compactMap { $0 < updatedVisible.count ? updatedVisible[$0] : nil }
        guard !moving.isEmpty else { return }
        let removedBeforeDestination = source.filter { $0 < destination }.count
        for index in source.sorted(by: >) where index < updatedVisible.count {
            updatedVisible.remove(at: index)
        }
        let targetIndex = max(0, min(destination - removedBeforeDestination, updatedVisible.count))
        updatedVisible.insert(contentsOf: moving, at: targetIndex)

        let visibleSet = Set(updatedVisible)
        let byID = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0) })
        var visibleIterator = updatedVisible.makeIterator()
        var reordered: [TransferJobRecord] = []
        reordered.reserveCapacity(jobs.count)

        for job in jobs {
            if visibleSet.contains(job.id) {
                if let nextID = visibleIterator.next(), let nextJob = byID[nextID] {
                    reordered.append(nextJob)
                }
            } else {
                reordered.append(job)
            }
        }

        applyManualPriorityOrder(reordered)
    }

    private func applyManualPriorityOrder(_ reordered: [TransferJobRecord]) {
        jobs = reordered.enumerated().map { index, job in
            var updated = job
            updated.priorityOrder = index
            return updated
        }
        schedulePersistence(immediate: true)
    }

    private func resolvedRetryOperation(for record: TransferJobRecord) -> TransferOperation? {
        if let existing = retryOperations[record.id] {
            return existing
        }
        guard record.retryDescriptor != nil, let replayer = descriptorReplayer else {
            return nil
        }
        return replayer(record)
    }

    /// Whether the given job can be retried using an in-memory retry closure or a supported persisted descriptor.
    public func canRetry(jobID: UUID) -> Bool {
        guard let record = jobs.first(where: { $0.id == jobID }) else { return false }
        guard record.state.isRetryable else { return false }
        return resolvedRetryOperation(for: record) != nil
    }

    /// Re-runs a failed, interrupted, or cancelled job if its in-memory operation closure
    /// or persisted retry descriptor replayer is available.
    public func retry(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].state.isRetryable else { return }
        let record = jobs[index]
        guard let operation = resolvedRetryOperation(for: record) else {
            return
        }
        if retryOperations[jobID] == nil {
            retryOperations[jobID] = operation
        }

        activeTasks[jobID]?.task.cancel()
        jobs[index].state = .queued
        jobs[index].bytesCompleted = 0
        jobs[index].phaseDescription = nil
        jobs[index].itemsCompleted = nil
        jobs[index].errorMessage = nil
        jobs[index].updatedAt = now()
        resumableOperations[jobID] = operation
        removeTerminalResult(for: jobID)
        clearTelemetry(for: jobID)
        let requiredDIDs = jobs[index].requiredAccountDIDs
        let policy = retryPolicies[jobID] ?? .default
        schedulePersistence(immediate: true)

        startTask(
            for: jobID,
            requiredAccountDIDs: requiredDIDs,
            retryPolicy: policy,
            operation: operation
        )
    }

    /// Updates live phase text and optional item progress counters for an active transfer job.
    public func updatePhase(
        _ phaseDescription: String?,
        for jobID: UUID,
        itemsCompleted: Int? = nil,
        totalItems: Int? = nil
    ) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].state.isActive else { return }
        let trimmed = phaseDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
        jobs[index].phaseDescription = (trimmed?.isEmpty == false) ? trimmed : nil
        if let itemsCompleted {
            jobs[index].itemsCompleted = max(0, itemsCompleted)
        }
        if let totalItems {
            jobs[index].totalItems = max(0, totalItems)
        }
        jobs[index].updatedAt = now()
    }

    /// Retries every job matching `predicate` that currently has an in-memory retry closure.
    public func retryAllRetryable(matching predicate: (TransferJobRecord) -> Bool = { _ in true }) {
        let retryIDs = jobs.filter { predicate($0) && canRetry(jobID: $0.id) }.map(\.id)
        for id in retryIDs {
            retry(jobID: id)
        }
    }

    /// Removes only completed jobs matching `predicate` from the queue, preserving active, failed, interrupted, cancelled, and non-matching records.
    public func clearCompleted(matching predicate: (TransferJobRecord) -> Bool = { _ in true }) {
        removeTerminalResults(matching: { $0.state == .completed && predicate($0) })
        let completedIDs = Set(jobs.filter { $0.state == .completed && predicate($0) }.map(\.id))
        guard !completedIDs.isEmpty else { return }
        jobs.removeAll { completedIDs.contains($0.id) }
        for id in completedIDs {
            retryOperations.removeValue(forKey: id)
            resumableOperations.removeValue(forKey: id)
            retryPolicies.removeValue(forKey: id)
            clearTelemetry(for: id)
            if activeTasks[id] == nil {
                executionGenerations.removeValue(forKey: id)
            }
        }
        schedulePersistence(immediate: true)
    }

    /// Removes a single finished job from history while leaving active jobs untouched.
    public func dismiss(jobID: UUID) {
        removeTerminalResult(for: jobID)
        guard let index = jobs.firstIndex(where: { $0.id == jobID }),
              jobs[index].state.isFinished else { return }
        jobs.remove(at: index)
        retryOperations.removeValue(forKey: jobID)
        resumableOperations.removeValue(forKey: jobID)
        retryPolicies.removeValue(forKey: jobID)
        clearTelemetry(for: jobID)
        if activeTasks[jobID] == nil {
            executionGenerations.removeValue(forKey: jobID)
        }
        schedulePersistence(immediate: true)
    }

    /// Removes all finished (non-active) jobs matching `predicate` from the queue and persists the remaining jobs.
    public func clearFinished(matching predicate: (TransferJobRecord) -> Bool = { _ in true }) {
        removeTerminalResults(matching: predicate)
        let finishedIDs = Set(jobs.filter { $0.state.isFinished && predicate($0) }.map(\.id))
        guard !finishedIDs.isEmpty else { return }
        jobs.removeAll { finishedIDs.contains($0.id) }
        for id in finishedIDs {
            retryOperations.removeValue(forKey: id)
            resumableOperations.removeValue(forKey: id)
            retryPolicies.removeValue(forKey: id)
            clearTelemetry(for: id)
            if activeTasks[id] == nil {
                executionGenerations.removeValue(forKey: id)
            }
        }
        schedulePersistence(immediate: true)
    }

    /// Parks and cancellation-fences every active job requiring any DID in `accountDIDs`.
    ///
    /// This method:
    /// 1. Synchronously increments the execution generation for every matching active job
    ///    so late progress or completion callbacks cannot mutate state.
    /// 2. Transitions matching active jobs to `.interrupted` and persists durably.
    /// 3. Releases in-memory retry closures for matching jobs so removed account credentials/clients
    ///    are not retained.
    /// 4. Cancels and awaits termination of every matching running task before returning the receipt.
    public func markAccountsUnavailable(
        _ accountDIDs: Set<String>
    ) async -> TransferAccountParkingReceipt {
        guard !accountDIDs.isEmpty else {
            return TransferAccountParkingReceipt(
                accountDIDs: accountDIDs,
                parkedJobIDs: [],
                parkedAt: now()
            )
        }

        let timestamp = now()
        var parkedIDs: Set<UUID> = []
        var mutated = false
        var handlesToAwait: [ActiveTaskHandle] = []
        var seenHandleKeys: Set<String> = []

        func parkMatchingJobsAndCancelTasks() {
            for index in jobs.indices {
                guard !jobs[index].requiredAccountDIDs.isDisjoint(with: accountDIDs) else {
                    continue
                }
                let jobID = jobs[index].id
                retryOperations.removeValue(forKey: jobID)
                resumableOperations.removeValue(forKey: jobID)
                retryPolicies.removeValue(forKey: jobID)
                clearTelemetry(for: jobID)
                if jobs[index].retryDescriptor != nil {
                    jobs[index].retryDescriptor = nil
                    jobs[index].updatedAt = timestamp
                    mutated = true
                }

                if jobs[index].state.isActive {
                    executionGenerations[jobID] = (executionGenerations[jobID] ?? 0) &+ 1
                    jobs[index].state = .interrupted
                    jobs[index].phaseDescription = nil
                    jobs[index].errorMessage = Self.accountRemovalInterruptionMessage
                    jobs[index].updatedAt = timestamp
                    recordTerminalResult(jobs[index])
                    parkedIDs.insert(jobID)
                    mutated = true
                }
            }

            for (jobID, handle) in activeTasks {
                guard !handle.requiredAccountDIDs.isDisjoint(with: accountDIDs) else {
                    continue
                }
                executionGenerations[jobID] = max(executionGenerations[jobID] ?? 0, handle.generation) &+ 1
                handle.task.cancel()
                let key = "\(jobID.uuidString)-\(handle.generation)"
                if seenHandleKeys.insert(key).inserted {
                    handlesToAwait.append(handle)
                }
            }
        }

        // Synchronously fence and cancel any already-active matching jobs before awaiting restore.
        parkMatchingJobsAndCancelTasks()

        if mutated {
            _ = pruneFinishedHistoryIfNeeded()
            schedulePersistence(immediate: true)
        }

        // Reconcile persisted jobs before completing account removal if initial restore has not run yet.
        if !hasCompletedInitialRestore {
            await restore()
            parkMatchingJobsAndCancelTasks()
            if mutated {
                schedulePersistence(immediate: true)
            }
        }

        for handle in handlesToAwait {
            await handle.task.value
        }

        if mutated {
            await flushPersistence()
        }

        return TransferAccountParkingReceipt(
            accountDIDs: accountDIDs,
            parkedJobIDs: parkedIDs.sorted { $0.uuidString < $1.uuidString },
            parkedAt: now()
        )
    }

    /// Awaits the currently running task for `id`, if any, flushes pending persistence,
    /// and returns the job's current or recorded terminal state even if history retention
    /// evicted the entry from `jobs`.
    @discardableResult
    public func waitForJob(id: UUID) async -> TransferJobRecord? {
        while let handle = activeTasks[id] {
            await handle.task.value
            if activeTasks[id]?.generation == handle.generation {
                break
            }
        }
        await flushPersistence()
        return job(id: id) ?? terminalResults[id]
    }

    private func startTask(
        for jobID: UUID,
        requiredAccountDIDs: Set<String>,
        retryPolicy: TransferRetryPolicy = .none,
        operation: @escaping TransferOperation
    ) {
        let generation = (executionGenerations[jobID] ?? 0) &+ 1
        executionGenerations[jobID] = generation
        let sleepFn = sleep

        let report: TransferProgressHandler = { [weak self] newState, bytesCompleted, totalBytes in
            Task { @MainActor [weak self] in
                self?.applyProgress(
                    jobID: jobID,
                    generation: generation,
                    state: newState,
                    bytesCompleted: bytesCompleted,
                    totalBytes: totalBytes
                )
            }
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            var attempt = 0
            let outcome: Result<URL?, any Error>
            while true {
                do {
                    try Task.checkCancellation()
                    let finalURL = try await operation(report)
                    try Task.checkCancellation()
                    outcome = .success(finalURL)
                    break
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        outcome = .failure(error)
                        break
                    }
                    attempt += 1
                    if attempt <= retryPolicy.maxAutomaticRetries,
                       Self.isTransientRetryableError(error) {
                        let delay = retryPolicy.delay(forAttempt: attempt)
                        if delay > .zero {
                            do {
                                try await sleepFn(delay)
                            } catch {
                                outcome = .failure(error)
                                break
                            }
                        }
                        continue
                    }
                    outcome = .failure(error)
                    break
                }
            }
            await self?.finishExecution(
                jobID: jobID,
                generation: generation,
                outcome: outcome
            )
        }

        activeTasks[jobID] = ActiveTaskHandle(
            generation: generation,
            requiredAccountDIDs: requiredAccountDIDs,
            task: task
        )
    }

    nonisolated static func isTransientRetryableError(_ error: any Error) -> Bool {
        if let httpError = error as? any TransferHTTPStatusError,
           let status = httpError.transferHTTPStatusCode {
            return status == 429 || (500...599).contains(status)
        }
        if let serverError = error as? any DriveV3ServerError {
            return serverError.statusCode == 429 || (500...599).contains(serverError.statusCode)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .networkConnectionLost,
                 .dnsLookupFailed,
                 .notConnectedToInternet,
                 .internationalRoamingOff,
                 .callIsActive,
                 .dataNotAllowed,
                 .resourceUnavailable,
                 .badServerResponse:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return isTransientRetryableError(URLError(URLError.Code(rawValue: nsError.code)))
        }
        return false
    }

    private func applyProgress(
        jobID: UUID,
        generation: UInt64,
        state: TransferState,
        bytesCompleted: Int64,
        totalBytes: Int64?
    ) {
        guard executionGenerations[jobID] == generation else { return }
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].state.isActive else { return }

        let previousState = jobs[index].state
        let clampedBytes = max(0, bytesCompleted)
        let timestamp = now()
        jobs[index].state = state
        jobs[index].bytesCompleted = clampedBytes
        if let totalBytes {
            jobs[index].totalBytes = max(0, totalBytes)
        }
        jobs[index].updatedAt = timestamp
        updateTelemetry(
            for: jobID,
            bytesCompleted: clampedBytes,
            totalBytes: jobs[index].totalBytes,
            timestamp: timestamp
        )

        if previousState != state {
            schedulePersistence(immediate: !state.isActive)
        }
    }

    private func updateTelemetry(
        for jobID: UUID,
        bytesCompleted: Int64,
        totalBytes: Int64?,
        timestamp: Date
    ) {
        if let previous = progressSamples[jobID] {
            let deltaTime = timestamp.timeIntervalSince(previous.timestamp)
            let deltaBytes = bytesCompleted - previous.bytesCompleted
            if deltaTime >= 0.05 && deltaBytes > 0 {
                let instantRate = Double(deltaBytes) / deltaTime
                let smoothed: Double
                if let priorRate = previous.smoothedBytesPerSecond {
                    smoothed = (priorRate * 0.6) + (instantRate * 0.4)
                } else {
                    smoothed = instantRate
                }
                let eta: TimeInterval?
                if let totalBytes, totalBytes > bytesCompleted, smoothed > 0 {
                    eta = TimeInterval(totalBytes - bytesCompleted) / smoothed
                } else if let totalBytes, totalBytes <= bytesCompleted {
                    eta = 0
                } else {
                    eta = nil
                }
                progressSamples[jobID] = ProgressSample(
                    bytesCompleted: bytesCompleted,
                    timestamp: timestamp,
                    smoothedBytesPerSecond: smoothed
                )
                telemetryByJobID[jobID] = TransferTelemetry(
                    bytesPerSecond: smoothed,
                    estimatedSecondsRemaining: eta
                )
            }
        } else {
            progressSamples[jobID] = ProgressSample(
                bytesCompleted: bytesCompleted,
                timestamp: timestamp,
                smoothedBytesPerSecond: nil
            )
        }
    }

    private func clearTelemetry(for jobID: UUID) {
        progressSamples.removeValue(forKey: jobID)
        telemetryByJobID.removeValue(forKey: jobID)
    }

    private func finishExecution(
        jobID: UUID,
        generation: UInt64,
        outcome: Result<URL?, any Error>
    ) {
        if activeTasks[jobID]?.generation == generation {
            activeTasks.removeValue(forKey: jobID)
        }

        guard executionGenerations[jobID] == generation else {
            return
        }
        // Advance generation so any queued MainActor progress tasks from this run are ignored.
        executionGenerations[jobID] = generation &+ 1

        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else {
            return
        }
        guard jobs[index].state.isActive else {
            return
        }

        switch outcome {
        case .success(let destinationURL):
            jobs[index].state = .completed
            jobs[index].phaseDescription = nil
            if let destinationURL {
                jobs[index].destinationPath = destinationURL.path
            }
            if let total = jobs[index].totalBytes {
                jobs[index].bytesCompleted = max(jobs[index].bytesCompleted, total)
            }
            if let totalItems = jobs[index].totalItems {
                jobs[index].itemsCompleted = max(jobs[index].itemsCompleted ?? 0, totalItems)
            }
            jobs[index].errorMessage = nil
            jobs[index].updatedAt = now()

        case .failure(let error):
            jobs[index].phaseDescription = nil
            if error is CancellationError {
                jobs[index].state = .cancelled
                jobs[index].errorMessage = nil
            } else {
                jobs[index].state = .failed
                jobs[index].errorMessage = Self.redactedErrorMessage(for: error)
            }
            jobs[index].updatedAt = now()
        }

        resumableOperations.removeValue(forKey: jobID)
        clearTelemetry(for: jobID)
        recordTerminalResult(jobs[index])
        _ = pruneFinishedHistoryIfNeeded()
        schedulePersistence(immediate: true)
    }

    private func recordTerminalResult(_ record: TransferJobRecord) {
        if terminalResults[record.id] != nil {
            terminalResultOrder.removeAll { $0 == record.id }
        }
        terminalResults[record.id] = record
        terminalResultOrder.append(record.id)
        let overflow = terminalResultOrder.count - Self.defaultMaxTerminalResultCacheCount
        if overflow > 0 {
            for evictedID in terminalResultOrder.prefix(overflow) {
                terminalResults.removeValue(forKey: evictedID)
            }
            terminalResultOrder.removeFirst(overflow)
        }
    }

    private func removeTerminalResult(for jobID: UUID) {
        guard terminalResults.removeValue(forKey: jobID) != nil else { return }
        terminalResultOrder.removeAll { $0 == jobID }
    }

    private func removeTerminalResults(matching predicate: (TransferJobRecord) -> Bool) {
        let ids = Set(terminalResults.values.filter(predicate).map(\.id))
        guard !ids.isEmpty else { return }
        for id in ids { terminalResults.removeValue(forKey: id) }
        terminalResultOrder.removeAll { ids.contains($0) }
    }

    private func removeAllTerminalResults() {
        terminalResults.removeAll()
        terminalResultOrder.removeAll()
    }

    private func mergeRestoredRecords(_ restored: [TransferJobRecord]) {
        guard !jobs.isEmpty else {
            jobs = restored
            return
        }
        let existingIDs = Set(jobs.map(\.id))
        var merged = jobs
        merged.reserveCapacity(jobs.count + restored.count)
        for record in restored where !existingIDs.contains(record.id) {
            merged.append(record)
        }
        jobs = TransferStore.sortedRecords(merged)
    }

    @discardableResult
    private func pruneFinishedHistoryIfNeeded() -> Bool {
        let result = TransferStore.pruneFinishedHistory(
            jobs,
            maxFinishedCount: maxFinishedHistoryCount,
            maxPersistedRecordCount: persistChanges ? store.maxPersistedRecordCount : nil
        )
        guard !result.prunedIDs.isEmpty else {
            return false
        }
        jobs = result.records
        for id in result.prunedIDs {
            retryOperations.removeValue(forKey: id)
            resumableOperations.removeValue(forKey: id)
            clearTelemetry(for: id)
            if activeTasks[id] == nil {
                executionGenerations.removeValue(forKey: id)
            }
        }
        return true
    }

    private func updatePersistenceCapacityErrorIfNeeded() {
        if persistChanges && jobs.count > store.maxPersistedRecordCount {
            lastPersistenceError = Self.redactedErrorMessage(
                for: TransferStoreError.recordLimitExceeded(
                    count: jobs.count,
                    limit: store.maxPersistedRecordCount
                )
            )
        } else {
            lastPersistenceError = nil
        }
    }

    private func schedulePersistence(immediate: Bool) {
        guard persistChanges else { return }
        guard hasCompletedInitialRestore else {
            hasUnpersistedChangesBeforeRestore = true
            return
        }
        guard !persistenceBlockedByRestoreFailure else {
            return
        }
        persistenceRevision &+= 1
        let revision = persistenceRevision
        let snapshot = jobs
        let actor = persistenceActor
        let onDebouncedWrite: @Sendable (TransferPersistenceWriteOutcome) -> Void = { [weak self] outcome in
            Task { @MainActor [weak self] in
                self?.applyWriteOutcome(outcome)
            }
        }
        Task { [weak self] in
            if let outcome = await actor.enqueueWrite(
                jobs: snapshot,
                revision: revision,
                immediate: immediate,
                onDebouncedWrite: onDebouncedWrite
            ) {
                self?.applyWriteOutcome(outcome)
            }
        }
    }

    private func applyWriteOutcome(_ outcome: TransferPersistenceWriteOutcome) {
        guard outcome.writtenRevision >= lastReportedWriteRevision else { return }
        lastReportedWriteRevision = outcome.writtenRevision
        if outcome.errorMessage == nil {
            lastWrittenRevision = max(lastWrittenRevision, outcome.writtenRevision)
        }
        lastPersistenceError = outcome.errorMessage
    }

    nonisolated static func redactedErrorMessage(for error: any Error) -> String {
        let raw = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "Transfer failed." }
        return raw
            .replacingOccurrences(
                of: #"(?i)\b(bearer|dpop)\s+[A-Za-z0-9._~+/=-]+"#,
                with: "$1 [redacted]",
                options: .regularExpression
            )
    }
}

#if DEBUG
extension TransferQueue {
    /// Sample history for the isolated public-browser fixture. No files, accounts or network operations.
    func seedActivitySample() {
        guard !persistChanges, jobs.isEmpty else { return }
        let backup = TransferJobRecord(
            kind: .backupExport,
            title: "December backup",
            subtitle: "ATProtoDrive 2026-12-29.atdlock",
            state: .running,
            bytesCompleted: 144_000_000,
            totalBytes: 240_000_000,
            phaseDescription: "Encrypting backup",
            itemsCompleted: 5,
            totalItems: 8
        )
        let queued = TransferJobRecord(
            kind: .blobDownload,
            title: "Project archive.tar.zst",
            subtitle: "bafkreihdwd…xquvyku",
            state: .queued,
            bytesCompleted: 0,
            totalBytes: 64_000_000
        )
        let failed = TransferJobRecord(kind: .blobPreview, title: "Coastline.jpg", state: .failed,
                                       bytesCompleted: 2_000_000, totalBytes: 8_000_000,
                                       errorMessage: "The connection was lost during the preview.",
                                       updatedAt: Date.now.addingTimeInterval(-120))
        jobs = [
            backup,
            queued,
            failed,
            TransferJobRecord(kind: .blobDownload, title: "Field recordings.aiff", state: .interrupted,
                              bytesCompleted: 18_400_000, totalBytes: 42_000_000,
                              errorMessage: TransferStore.relaunchInterruptionMessage,
                              updatedAt: Date.now.addingTimeInterval(-600)),
            TransferJobRecord(kind: .backupExport, title: "Harbour.pdf", subtitle: "Saved to Backups",
                              state: .completed, bytesCompleted: 960_000, totalBytes: 960_000,
                              destinationPath: FileManager.default.temporaryDirectory.path,
                              updatedAt: Date.now.addingTimeInterval(-3600)),
            TransferJobRecord(kind: .blobDownload, title: "Field notes.pdf", state: .cancelled,
                              updatedAt: Date.now.addingTimeInterval(-7200))
        ]
        telemetryByJobID[backup.id] = TransferTelemetry(
            bytesPerSecond: 18_400_000,
            estimatedSecondsRemaining: 5
        )
        resumableOperations[backup.id] = { report in
            report(.running, 240_000_000, 240_000_000)
            return nil
        }
        resumableOperations[queued.id] = { report in
            report(.running, 64_000_000, 64_000_000)
            return nil
        }
        retryOperations[failed.id] = { report in
            report(.running, 8_000_000, 8_000_000)
            return nil
        }
    }
}
#endif
