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

/// Reconstructs an executable `TransferOperation` from a persisted `TransferRetryDescriptor`
/// after app relaunch. Returns `nil` when the descriptor cannot be replayed in the current session.
public typealias TransferDescriptorReplayHandler = @MainActor @Sendable (
    _ record: TransferJobRecord,
    _ descriptor: TransferRetryDescriptor
) -> TransferOperation?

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

/// App-scoped durable transfer queue managing execution, cancellation fencing,
/// retry closures, and atomic metadata persistence.
@MainActor @Observable
public final class TransferQueue {
    public static let accountRemovalInterruptionMessage =
        "Interrupted because account access was removed."

    public private(set) var jobs: [TransferJobRecord] = []
    public private(set) var lastPersistenceError: String?
    public private(set) var telemetryByJobID: [UUID: TransferTelemetry] = [:]

    public var activeCount: Int {
        jobs.filter(\.state.isActive).count
    }

    public var finishedCount: Int {
        jobs.filter(\.state.isFinished).count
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
    @ObservationIgnored private let persistChanges: Bool
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let defaultRetryPolicy: TransferRetryPolicy
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var activeTasks: [UUID: ActiveTaskHandle] = [:]
    @ObservationIgnored private var executionGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored private var progressSamples: [UUID: ProgressSample] = [:]
    @ObservationIgnored private var retryPoliciesByJobID: [UUID: TransferRetryPolicy] = [:]
    @ObservationIgnored private var descriptorReplayers: [TransferDescriptorReplayHandler] = []
    private var descriptorRegistryRevision: Int = 0
    // Removing an account can revoke retry/resume without changing a finished job's state.
    private var retryOperations: [UUID: TransferOperation] = [:]
    private var resumableOperations: [UUID: TransferOperation] = [:]

    public init(
        store: TransferStore = TransferStore(),
        restoreOnInit: Bool = true,
        persistChanges: Bool = true,
        retryPolicy: TransferRetryPolicy = .default,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.persistChanges = persistChanges
        self.defaultRetryPolicy = retryPolicy
        self.now = now
        self.sleep = sleep
        if restoreOnInit {
            reloadFromStore()
        }
    }

    /// Creates an ephemeral in-memory queue that never reads from or writes to disk.
    /// Useful for SwiftUI previews, fixtures, and isolated tests.
    public static func inMemory(
        retryPolicy: TransferRetryPolicy = .default,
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
            retryPolicy: retryPolicy,
            now: now,
            sleep: sleep
        )
    }

    /// Registers a descriptor replayer used to reconstruct operations for persisted jobs
    /// across app relaunches.
    public func registerDescriptorReplayer(_ replayer: @escaping TransferDescriptorReplayHandler) {
        descriptorReplayers.append(replayer)
        descriptorRegistryRevision &+= 1
    }

    /// Reloads persisted job records from disk, normalizing any stale in-flight
    /// records (`queued`, `discovering`, `running`, `verifying`) to `.interrupted`.
    public func reloadFromStore() {
        do {
            let timestamp = now()
            let raw = try store.load(normalizeInFlight: false, now: timestamp)
            let normalized = try store.load(normalizeInFlight: true, now: timestamp)
            jobs = normalized
            lastPersistenceError = nil
            if persistChanges && raw != normalized {
                persistCurrentJobs()
            }
        } catch {
            lastPersistenceError = Self.redactedErrorMessage(for: error)
        }
    }

    /// Looks up a transfer job by identifier.
    public func job(id: UUID) -> TransferJobRecord? {
        jobs.first { $0.id == id }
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
        retryPolicy: TransferRetryPolicy? = nil,
        operation: @escaping TransferOperation
    ) -> UUID {
        let timestamp = now()
        let persistedDescriptor = allowRetry ? retryDescriptor : nil
        let effectivePolicy = allowRetry ? (retryPolicy ?? defaultRetryPolicy) : .none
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
            retryDescriptor: persistedDescriptor
        )
        jobs.insert(record, at: 0)
        // One-shot operations may contain ephemeral recovery codes or scoped permissions.
        if allowRetry {
            retryOperations[record.id] = operation
            resumableOperations[record.id] = operation
            retryPoliciesByJobID[record.id] = effectivePolicy
        }
        persistCurrentJobs()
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
        jobs[index].errorMessage = nil
        jobs[index].updatedAt = now()
        resumableOperations.removeValue(forKey: jobID)
        clearTelemetry(for: jobID)
        persistCurrentJobs()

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
        persistCurrentJobs()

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
        clearTelemetry(for: jobID)
        persistCurrentJobs()

        startTask(
            for: jobID,
            requiredAccountDIDs: requiredDIDs,
            retryPolicy: retryPoliciesByJobID[jobID] ?? defaultRetryPolicy,
            operation: operation
        )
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
        persistCurrentJobs()
    }

    /// Whether the given job can be retried using either an in-memory closure or a
    /// persisted `TransferRetryDescriptor` backed by a registered replayer.
    public func canRetry(jobID: UUID) -> Bool {
        _ = descriptorRegistryRevision
        guard let record = jobs.first(where: { $0.id == jobID }) else { return false }
        guard record.state.isRetryable else { return false }
        if retryOperations[jobID] != nil {
            return true
        }
        guard let descriptor = record.retryDescriptor else { return false }
        return resolveOperation(for: record, descriptor: descriptor) != nil
    }

    /// Re-runs a failed, interrupted, or cancelled job using its in-memory operation closure
    /// or a persisted `TransferRetryDescriptor` resolved through the replay registry.
    public func retry(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].state.isRetryable else { return }

        let resolvedOperation: TransferOperation?
        if let inMemory = retryOperations[jobID] {
            resolvedOperation = inMemory
        } else if let descriptor = jobs[index].retryDescriptor {
            resolvedOperation = resolveOperation(for: jobs[index], descriptor: descriptor)
        } else {
            resolvedOperation = nil
        }
        guard let operation = resolvedOperation else { return }

        activeTasks[jobID]?.task.cancel()
        jobs[index].state = .queued
        jobs[index].bytesCompleted = 0
        jobs[index].errorMessage = nil
        jobs[index].updatedAt = now()
        retryOperations[jobID] = operation
        resumableOperations[jobID] = operation
        let policy = retryPoliciesByJobID[jobID] ?? defaultRetryPolicy
        retryPoliciesByJobID[jobID] = policy
        clearTelemetry(for: jobID)
        let requiredDIDs = jobs[index].requiredAccountDIDs
        persistCurrentJobs()

        startTask(
            for: jobID,
            requiredAccountDIDs: requiredDIDs,
            retryPolicy: policy,
            operation: operation
        )
    }

    private func resolveOperation(
        for record: TransferJobRecord,
        descriptor: TransferRetryDescriptor
    ) -> TransferOperation? {
        for replayer in descriptorReplayers.reversed() {
            if let op = replayer(record, descriptor) {
                return op
            }
        }
        return nil
    }

    /// Dismisses a single finished (non-active) job from the queue and persists the remaining jobs.
    public func dismiss(jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        guard jobs[index].state.isFinished else { return }
        jobs.remove(at: index)
        retryOperations.removeValue(forKey: jobID)
        resumableOperations.removeValue(forKey: jobID)
        retryPoliciesByJobID.removeValue(forKey: jobID)
        clearTelemetry(for: jobID)
        if activeTasks[jobID] == nil {
            executionGenerations.removeValue(forKey: jobID)
        }
        persistCurrentJobs()
    }

    /// Removes all finished (non-active) jobs from the queue and persists the remaining jobs.
    public func clearFinished() {
        let finishedIDs = Set(jobs.filter(\.state.isFinished).map(\.id))
        guard !finishedIDs.isEmpty else { return }
        jobs.removeAll { finishedIDs.contains($0.id) }
        for id in finishedIDs {
            retryOperations.removeValue(forKey: id)
            resumableOperations.removeValue(forKey: id)
            retryPoliciesByJobID.removeValue(forKey: id)
            clearTelemetry(for: id)
            if activeTasks[id] == nil {
                executionGenerations.removeValue(forKey: id)
            }
        }
        persistCurrentJobs()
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
        var parkedIDs: [UUID] = []
        var mutated = false

        for index in jobs.indices {
            guard !jobs[index].requiredAccountDIDs.isDisjoint(with: accountDIDs) else {
                continue
            }
            let jobID = jobs[index].id
            retryOperations.removeValue(forKey: jobID)
            resumableOperations.removeValue(forKey: jobID)
            retryPoliciesByJobID.removeValue(forKey: jobID)
            clearTelemetry(for: jobID)

            if jobs[index].retryDescriptor != nil {
                jobs[index].retryDescriptor = nil
                mutated = true
            }

            if jobs[index].state.isActive {
                executionGenerations[jobID] = (executionGenerations[jobID] ?? 0) &+ 1
                jobs[index].state = .interrupted
                jobs[index].errorMessage = Self.accountRemovalInterruptionMessage
                jobs[index].updatedAt = timestamp
                parkedIDs.append(jobID)
                mutated = true
            }
        }

        var handlesToAwait: [ActiveTaskHandle] = []
        for (jobID, handle) in activeTasks {
            guard !handle.requiredAccountDIDs.isDisjoint(with: accountDIDs) else {
                continue
            }
            executionGenerations[jobID] = max(executionGenerations[jobID] ?? 0, handle.generation) &+ 1
            handle.task.cancel()
            handlesToAwait.append(handle)
        }

        if mutated {
            persistCurrentJobs()
        }

        for handle in handlesToAwait {
            await handle.task.value
        }

        return TransferAccountParkingReceipt(
            accountDIDs: accountDIDs,
            parkedJobIDs: parkedIDs.sorted { $0.uuidString < $1.uuidString },
            parkedAt: now()
        )
    }

    /// Awaits the currently running task for `id`, if any. Primarily useful for deterministic tests.
    public func waitForJob(id: UUID) async {
        while let handle = activeTasks[id] {
            await handle.task.value
            if activeTasks[id]?.generation == handle.generation {
                break
            }
        }
    }

    private func startTask(
        for jobID: UUID,
        requiredAccountDIDs: Set<String>,
        retryPolicy: TransferRetryPolicy,
        operation: @escaping TransferOperation
    ) {
        let generation = (executionGenerations[jobID] ?? 0) &+ 1
        executionGenerations[jobID] = generation
        let sleepFn = self.sleep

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
            let outcome: Result<URL?, any Error>
            var attempt = 0
            loop: while true {
                do {
                    try Task.checkCancellation()
                    let finalURL = try await operation(report)
                    try Task.checkCancellation()
                    outcome = .success(finalURL)
                    break loop
                } catch {
                    if error is CancellationError || Task.isCancelled {
                        outcome = .failure(CancellationError())
                        break loop
                    }
                    if attempt < retryPolicy.maxAutomaticRetries, Self.isTransientRetryableError(error) {
                        attempt += 1
                        let delay = retryPolicy.delay(forAttempt: attempt)
                        do {
                            if delay > .zero {
                                try await sleepFn(delay)
                            }
                            try Task.checkCancellation()
                            continue loop
                        } catch {
                            outcome = .failure(CancellationError())
                            break loop
                        }
                    }
                    outcome = .failure(error)
                    break loop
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

    /// Identifies transient network and server errors eligible for bounded automatic retry.
    nonisolated public static func isTransientRetryableError(_ error: any Error) -> Bool {
        if error is CancellationError {
            return false
        }
        if let httpError = error as? any TransferHTTPStatusError,
           let status = httpError.transferHTTPStatusCode {
            return status == 429 || (500...599).contains(status)
        }
        if let serverError = error as? any DriveV3ServerError {
            return serverError.statusCode == 429 || (500...599).contains(serverError.statusCode)
        }
        if let urlError = error as? URLError {
            return isTransientURLErrorCode(urlError.code)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return isTransientURLErrorCode(URLError.Code(rawValue: nsError.code))
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
            return isTransientRetryableError(underlying)
        }
        return false
    }

    nonisolated private static func isTransientURLErrorCode(_ code: URLError.Code) -> Bool {
        switch code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed,
             .secureConnectionFailed,
             .cannotLoadFromNetwork,
             .resourceUnavailable:
            return true
        default:
            return false
        }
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
            persistCurrentJobs()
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
            if let destinationURL {
                jobs[index].destinationPath = destinationURL.path
            }
            if let total = jobs[index].totalBytes {
                jobs[index].bytesCompleted = max(jobs[index].bytesCompleted, total)
            }
            jobs[index].errorMessage = nil
            jobs[index].updatedAt = now()

        case .failure(let error):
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
        persistCurrentJobs()
    }

    private func persistCurrentJobs() {
        guard persistChanges else { return }
        do {
            try store.save(jobs)
            lastPersistenceError = nil
        } catch {
            lastPersistenceError = Self.redactedErrorMessage(for: error)
        }
    }

    private static func redactedErrorMessage(for error: any Error) -> String {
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
            state: .running,
            bytesCompleted: 144_000_000,
            totalBytes: 240_000_000
        )
        let queued = TransferJobRecord(
            kind: .blobDownload,
            title: "Project archive.tar.zst",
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
                              errorMessage: TransferStore.relaunchInterruptionMessage,
                              updatedAt: Date.now.addingTimeInterval(-600)),
            TransferJobRecord(kind: .blobPreview, title: "Harbour.pdf", state: .completed,
                              bytesCompleted: 960_000, totalBytes: 960_000, updatedAt: Date.now.addingTimeInterval(-3600)),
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
