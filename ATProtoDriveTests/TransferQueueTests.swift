import Foundation
import Observation
import PetrelCore
import Synchronization
import Testing
@testable import ATProtoDrive

private actor AsyncSignal {
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !signaled else { return }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { continuation in
            if signaled {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private actor AttemptCounter {
    private var count = 0

    func increment() -> Int {
        count += 1
        return count
    }
}

private actor BoolBox {
    private var value = false

    func set(_ newValue: Bool) {
        value = newValue
    }

    func get() -> Bool {
        value
    }
}

private enum TransferTestError: Error, LocalizedError, Sendable {
    case transientFailure
    case leakedTokenFailure

    var errorDescription: String? {
        switch self {
        case .transientFailure:
            return "Simulated network interruption"
        case .leakedTokenFailure:
            return "Upstream rejected Bearer secret-token-12345 with DPoP proof.jwt.abc"
        }
    }
}

@Suite("Transfer queue and store")
@MainActor
struct TransferQueueTests {
    private static func makeTempStoreURL(prefix: String) throws -> (root: URL, fileURL: URL) {
        let root = try FixtureRoot.make(prefix: prefix)
        return (root, root.appendingPathComponent("transfers.json"))
    }

    @Test("Search matches visible names, subtitles and types, keeping status counts and queue order")
    func searchResults() {
        let jobs = [
            TransferJobRecord(kind: .blobDownload, title: "Café.jpg", state: .running),
            TransferJobRecord(kind: .backupExport, title: "Archive", subtitle: "Cafe", state: .interrupted),
            TransferJobRecord(kind: .blobPreview, title: "Maps.pdf", state: .failed,
                              requiredAccountDIDs: ["did:plc:cafe"], destinationPath: "/cafe/Maps.pdf",
                              errorMessage: "The connection was interrupted."),
            TransferJobRecord(kind: .blobPreview, title: "Cafe.pdf", state: .cancelled)
        ]
        let result = ActivityResults(jobs, search: "  CAFE\n", filter: .attention)
        #expect(result.jobs == [jobs[1]])
        #expect(result.active == 1)
        #expect(result.attention == 2)
        #expect(result.counts == [.all: 3, .active: 1, .attention: 1, .completed: 0, .cancelled: 1])
        #expect(ActivityResults(jobs, search: "Connection", filter: .attention).jobs == [jobs[2]])
        #expect(ActivityResults(jobs, search: "preview", filter: .all).jobs == Array(jobs.suffix(2)))
        #expect(ActivityResults(jobs, search: "  ", filter: .all).jobs == jobs)
        #expect(ActivityResults(jobs, search: "cafe", filter: .completed).jobs.isEmpty)
        #expect(ActivityResults(jobs, search: "missing", filter: .all).counts[.all] == 0)
    }

    @Test("The same Find action remains responsive across changes in progress")
    func stableFind() {
        let find = ActivityFind()
        let first = find.action
        let job = TransferJobRecord(kind: .blobDownload, title: "Notes", state: .running)
        var updated = job
        updated.bytesCompleted = 42
        for transfer in [job, updated] {
            #expect(ActivityResults([transfer], search: "Notes", filter: .active).jobs == [transfer])
            first.perform()
            find.action.perform()
        }
        #expect(find.request == 4)
    }

    @Test("Each transfer appears in exactly one status in addition to All")
    func filterCoverage() {
        for state in TransferState.allCases {
            let job = TransferJobRecord(kind: .custom, title: "Example", state: state)
            let matches = ActivityFilter.allCases.filter { $0.matches(job) }
            #expect(matches.count == 2)
            #expect(matches.contains(.all))
            #expect(matches.contains(.active) == state.isActive)
            #expect(matches.contains(.attention) == (state == .failed || state == .interrupted))
        }
    }

    @Test("Removing access updates a failed row immediately and never retries it under another account")
    func finishedRetryRevocation() async throws {
        let queue = TransferQueue.inMemory()
        let jobID = queue.enqueueAndRun(kind: .blobDownload, title: "Notes", requiredAccountDIDs: ["did:plc:a"]) { _ in
            throw TransferTestError.transientFailure
        }
        await queue.waitForJob(id: jobID)
        let job = try #require(queue.job(id: jobID))
        #expect(job.state == .failed)
        _ = await queue.markAccountsUnavailable(["did:plc:ab"])
        let changed = Mutex(false)
        let eligible = withObservationTracking {
            queue.canRetry(jobID: jobID)
        } onChange: {
            changed.withLock { $0 = true }
        }
        #expect(eligible)
        #expect(job.recoveryHint(canRetry: eligible) == nil)
        _ = await queue.markAccountsUnavailable(["did:plc:a"])
        #expect(changed.withLock { $0 })
        #expect(!queue.canRetry(jobID: jobID))
        let missing = job.missingAccount(in: ["did:plc:ab"])
        #expect(missing)
        #expect(!job.missingAccount(in: ["did:plc:a"]))
        #expect(job.recoveryHint(canRetry: false, accountMissing: missing)?.contains("original account") == true)
        queue.retry(jobID: jobID)
        #expect(queue.job(id: jobID) == job)
    }

    @Test("An interruption explains the next step without offering a replay of one-shot work")
    func recoveryGuidance() {
        var job = TransferJobRecord(kind: .backupExport, title: "Backup", state: .interrupted,
                                    errorMessage: TransferQueue.accountRemovalInterruptionMessage)
        #expect(job.recoveryHint(canRetry: false)?.contains("original account") == true)
        job.errorMessage = TransferStore.relaunchInterruptionMessage
        #expect(job.recoveryHint(canRetry: false)?.contains("Backups") == true)
        job.state = .completed
        #expect(job.recoveryHint(canRetry: false) == nil)
    }

    @Test("Cancelling and clearing a save while its transport drains never leaves a queued message")
    func clearedDownloadFeedback() async {
        let queue = TransferQueue.inMemory()
        let started = AsyncSignal(), release = AsyncSignal()
        let id = queue.enqueueAndRun(kind: .blobDownload, title: "Notes", allowRetry: false) { _ in
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()
        let tracking = BlobDownloadFeedback.tracking(id)
        #expect(tracking.resolved(in: queue) == tracking)
        queue.cancel(jobID: id)
        #expect(tracking.resolved(in: queue) == .cancelled)
        queue.clearFinished()
        #expect(tracking.resolved(in: queue) == .cleared)
        await release.signal()
        await queue.waitForJob(id: id)
        #expect(tracking.resolved(in: queue) == .cleared)
    }

    @Test("An overlapping preview can verify the file without losing the download failure")
    func previewAfterFailedDownload() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let bytes = Data("preview".utf8)
        let repo = ResolvedRepository.fixture
        let locator = BlobLocator(scope: repo.scope, cid: CID.fromBlob(bytes).string)
        let inventory = BlobInventoryStore(
            repository: repo, blobService: InventoryBlobService([nil: .init(cids: [locator.cid])]),
            recordService: ScriptedPublicRepositoryService(pages: [:])
        )
        await inventory.reload()
        let started = AsyncSignal(), release = AsyncSignal()
        let preview = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
            await started.signal()
            await release.wait()
            return BlobPayloadResponse(data: bytes, contentType: "text/plain")
        }, inventory: inventory)
        let pending = Task { try await preview.materializePreview(for: locator, mimeType: "text/plain") }
        await started.wait()
        let queue = TransferQueue.inMemory()
        let save = BlobFileActions(service: BlobPayloadService { _, _ in
            throw TransferTestError.transientFailure
        }, inventory: inventory)
        let id = save.enqueueDownload(locator, title: "Notes", to: folder.root.appendingPathComponent("Notes"), in: queue)
        await queue.waitForJob(id: id)
        let feedback = BlobDownloadFeedback.tracking(id).resolved(in: queue)
        #expect(feedback == .failed(TransferTestError.transientFailure.localizedDescription))
        await release.signal()
        _ = try await pending.value
        #expect(inventory.verifiedSize(for: locator) == Int64(bytes.count))
        queue.clearFinished()
        #expect(feedback.resolved(in: queue) == feedback)
        #expect(feedback.message.contains("Download failed"))
    }

    @Test("Legacy proposed paths never reveal an unrelated file or offer a download retry after relaunch")
    func historicalDownloadActions() throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let existing = try folder.file("original", bytes: Data("original contents".utf8))
        let store = TransferStore(fileURL: folder.root.appendingPathComponent("history.json"))
        let downloads = [TransferState.failed, .running, .cancelled, .interrupted, .completed].map {
            TransferJobRecord(kind: .blobDownload, title: $0.rawValue, state: $0, destinationPath: existing.path)
        }
        try store.save(downloads)
        let queue = TransferQueue(store: store)
        #expect(queue.jobs.count == downloads.count)
        for job in queue.jobs {
            #expect(job.destinationPath == existing.path)
            #expect(!queue.canRetry(jobID: job.id))
            if job.state == .completed {
                #expect(job.activityDestinationPath == existing.path)
                #expect(job.recoveryHint(canRetry: false) == nil)
            } else {
                #expect(job.activityDestinationPath == nil)
                #expect(job.recoveryHint(canRetry: false)?.contains("choose a destination") == true)
            }
        }
        let other = TransferJobRecord(kind: .custom, title: "Other", state: .cancelled, destinationPath: existing.path)
        #expect(other.activityDestinationPath == existing.path)
        #expect(other.recoveryHint(canRetry: false) == nil)
    }

    @Test("canonical TransferState cases encode and decode cleanly")
    func canonicalStatesRoundTrip() throws {
        let expected: [String] = [
            "queued",
            "discovering",
            "waitingForPermission",
            "running",
            "paused",
            "verifying",
            "completed",
            "interrupted",
            "cancelled",
            "failed"
        ]
        #expect(TransferState.allCases.map(\.rawValue) == expected)

        let data = try JSONEncoder().encode(TransferState.allCases)
        let decoded = try JSONDecoder().decode([TransferState].self, from: data)
        #expect(decoded == TransferState.allCases)
    }

    @Test("TransferStore persists atomically and normalizes in-flight jobs on relaunch")
    func storeAtomicPersistenceAndRelaunchNormalization() throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-store-relaunch")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = TransferStore(fileURL: fileURL)
        #expect(try store.load().isEmpty)

        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        let records = TransferState.allCases.enumerated().map { index, state in
            TransferJobRecord(
                id: UUID(),
                kind: .blobDownload,
                title: "job-\(state.rawValue)",
                subtitle: "cid-\(index)",
                state: state,
                requiredAccountDIDs: state == .waitingForPermission ? ["did:plc:alice"] : [],
                bytesCompleted: Int64(index * 10),
                totalBytes: 100,
                destinationPath: state == .completed ? "/tmp/example.png" : nil,
                errorMessage: state == .failed ? "Hash mismatch" : nil,
                createdAt: baseDate.addingTimeInterval(TimeInterval(index)),
                updatedAt: baseDate.addingTimeInterval(TimeInterval(index))
            )
        }

        try store.save(records)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let relaunchDate = baseDate.addingTimeInterval(500)
        let reloaded = try TransferStore(fileURL: fileURL).load(normalizeInFlight: true, now: relaunchDate)
        #expect(reloaded.count == records.count)

        let byTitle = Dictionary(uniqueKeysWithValues: reloaded.map { ($0.title, $0) })

        for normalizedState in [TransferState.queued, .discovering, .running, .paused, .verifying] {
            let record = try #require(byTitle["job-\(normalizedState.rawValue)"])
            #expect(record.state == .interrupted)
            #expect(record.errorMessage == TransferStore.relaunchInterruptionMessage)
            #expect(record.updatedAt == relaunchDate)
        }

        for preservedState in [TransferState.waitingForPermission, .completed, .interrupted, .cancelled, .failed] {
            let record = try #require(byTitle["job-\(preservedState.rawValue)"])
            #expect(record.state == preservedState)
        }

        #expect(byTitle["job-failed"]?.errorMessage == "Hash mismatch")
        #expect(byTitle["job-completed"]?.destinationPath == "/tmp/example.png")
    }

    @Test("enqueueAndRun updates progress, completes with destination URL, and persists to disk")
    func enqueueAndRunCompletesAndPersists() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-complete")
        defer { try? FileManager.default.removeItem(at: root) }

        let destination = root.appendingPathComponent("downloaded.bin")
        let store = TransferStore(fileURL: fileURL)
        let queue = TransferQueue(store: store)

        let jobID = queue.enqueueAndRun(
            kind: .blobDownload,
            title: "avatar.png",
            subtitle: "bafkreiexample",
            requiredAccountDIDs: []
        ) { report in
            report(.discovering, 0, 200)
            report(.running, 100, 200)
            report(.verifying, 200, 200)
            try Data("verified".utf8).write(to: destination, options: [.atomic])
            return destination
        }

        await queue.waitForJob(id: jobID)

        let job = try #require(queue.job(id: jobID))
        #expect(job.state == .completed)
        #expect(job.destinationPath == destination.path)
        #expect(job.errorMessage == nil)
        #expect(queue.activeCount == 0)

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(persisted.count == 1)
        #expect(persisted.first?.id == jobID)
        #expect(persisted.first?.state == .completed)
        #expect(persisted.first?.destinationPath == destination.path)
    }

    @Test("Activity does not announce 100% before a public file finishes saving")
    func publicFileActivityProgress() {
        var job = TransferJobRecord(kind: .blobDownload, title: "File", state: .running,
                                    bytesCompleted: 500, totalBytes: 1_000)
        #expect(job.activityProgress(isPublishing: false) == 0.5)
        #expect(job.activityProgress(isPublishing: true) == nil)
        job.bytesCompleted = 999
        #expect(job.activityProgress(isPublishing: false) == nil)
        job.bytesCompleted = 1_000
        job.state = .verifying
        #expect(job.activityProgress(isPublishing: false) == nil)
        let preview = TransferJobRecord(kind: .blobPreview, title: "Preview", state: .verifying,
                                        bytesCompleted: 1_000, totalBytes: 1_000)
        #expect(preview.activityProgress(isPublishing: false) == 1)
    }

    @Test("Late cancellation preserves an already published file or folder", arguments: [false, true])
    func latePublicFileCancellation(batch: Bool) async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let root = folder.root
        let store = TransferStore(fileURL: root.appendingPathComponent("history.json"))
        let queue = TransferQueue(store: store)
        let first = Data("first".utf8), second = Data("second".utf8)
        let scope = ResolvedRepository.fixture.scope
        let a = CID.fromBlob(first).string, b = CID.fromBlob(second).string
        let actions = BlobFileActions(service: BlobPayloadService { url, _ in
            BlobPayloadResponse(data: url.query?.contains(a) == true ? first : second)
        }, inventory: nil)
        let published = AsyncSignal(), release = AsyncSignal()
        let destination = root.appendingPathComponent(batch ? "Public Files" : "report")
        let id: UUID
        if batch {
            let rows = [a, b].map { cid in
                BlobTableItem(blob: BlobDescriptor(
                    locator: BlobLocator(scope: scope, cid: cid), referenceCount: 0, referenceIndexComplete: false,
                    availability: .unknown, verification: .notVerified
                ))
            }
            let selection = try #require(PublicFileBatch(ids: Set(rows.map(\.id)), rows: rows, scope: scope))
            id = queue.enqueuePublicFile(title: "Two files", subtitle: "Folder") { publication, report in
                let url = try await selection.save(to: root, using: actions, publication: publication, report: report)
                await published.signal()
                await release.wait()
                return url
            }
        } else {
            let locator = BlobLocator(scope: scope, cid: a)
            id = actions.enqueueDownload(locator, title: "report", to: destination, in: queue) { _ in
                await published.signal()
                await release.wait()
            }
        }
        // Also unblock on unexpected I/O failure so a regression fails rather than hanging.
        let finished = Task {
            await queue.waitForJob(id: id)
            await published.signal()
        }
        await published.wait()
        #expect(queue.isPublishing(jobID: id))
        #expect(FileManager.default.fileExists(atPath: destination.path))
        queue.cancel(jobID: id)
        queue.clearFinished()
        #expect(queue.job(id: id)?.state.isActive == true)
        await release.signal()
        await finished.value
        let job = try #require(queue.job(id: id))
        #expect(job.state == .completed)
        #expect(job.activityDestinationPath == destination.path)
        let restored = try #require(try store.load(normalizeInFlight: false).first)
        #expect(restored.id == id && restored.state == .completed)
        #expect(restored.activityDestinationPath == destination.path)
        #expect(!queue.isPublishing(jobID: id))
        #expect(!queue.canRetry(jobID: id))
        let file = batch ? destination.appendingPathComponent(a) : destination
        #expect(try Data(contentsOf: file) == first)
        if batch { #expect(try Data(contentsOf: destination.appendingPathComponent(b)) == second) }
        queue.clearFinished()
        #expect(queue.job(id: id) == nil)
    }

    @Test("Cancelling before publication fences a late save even after clearing history")
    func earlyPublicFileCancellation() async {
        let queue = TransferQueue.inMemory()
        let ready = AsyncSignal(), release = AsyncSignal(), entered = BoolBox()
        let id = queue.enqueuePublicFile(title: "report", subtitle: "File") { publication, _ in
            await ready.signal()
            await release.wait()
            try await publication.begin()
            await entered.set(true)
            throw TransferTestError.transientFailure
        }
        await ready.wait()
        #expect(!queue.isPublishing(jobID: id))
        queue.cancel(jobID: id)
        #expect(queue.job(id: id)?.state == .cancelled)
        queue.clearFinished()
        await release.signal()
        await queue.waitForJob(id: id)
        #expect(await entered.get() == false)
        #expect(queue.job(id: id) == nil)
    }

    @Test("A publication error survives late cancellation and a simultaneous preview stays cancellable")
    func publicFilePublicationFailure() async {
        let queue = TransferQueue.inMemory()
        let ready = AsyncSignal(), release = AsyncSignal(), previewStarted = AsyncSignal()
        let id = queue.enqueuePublicFile(title: "report", subtitle: "File") { publication, _ in
            try await publication.begin()
            await ready.signal()
            await release.wait()
            throw DriveError.cannotWrite
        }
        let preview = queue.enqueueAndRun(kind: .blobPreview, title: "preview") { _ in
            await previewStarted.signal()
            await release.wait()
            return nil
        }
        await ready.wait()
        await previewStarted.wait()
        queue.cancel(jobID: id)
        queue.cancel(jobID: preview)
        #expect(queue.job(id: preview)?.state == .cancelled)
        queue.clearFinished()
        await release.signal()
        await queue.waitForJob(id: id)
        await queue.waitForJob(id: preview)
        #expect(queue.job(id: preview) == nil)
        #expect(queue.job(id: id)?.state == .failed)
        #expect(queue.job(id: id)?.activityDestinationPath == nil)
        #expect(!queue.canRetry(jobID: id))
    }

    @Test("cancel stops an in-flight job and fences late progress or completion updates")
    func cancelFencesLateCallbacks() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-cancel")
        defer { try? FileManager.default.removeItem(at: root) }

        let started = AsyncSignal()
        let cancelled = AsyncSignal()
        let release = AsyncSignal()

        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))
        let jobID = queue.enqueueAndRun(
            kind: .blobDownload,
            title: "large.mov"
        ) { report in
            await started.signal()
            await withTaskCancellationHandler {
                await release.wait()
            } onCancel: {
                Task { await cancelled.signal() }
            }
            // Deliberately attempt stale callbacks after cancellation.
            report(.running, 500, 1_000)
            return URL(fileURLWithPath: "/tmp/should-never-commit.mov")
        }

        await started.wait()
        #expect(queue.activeCount == 1)

        queue.cancel(jobID: jobID)
        await cancelled.wait()
        #expect(queue.job(id: jobID)?.state == .cancelled)

        await release.signal()
        await queue.waitForJob(id: jobID)

        let finalJob = try #require(queue.job(id: jobID))
        #expect(finalJob.state == .cancelled)
        #expect(finalJob.destinationPath == nil)
        #expect(queue.activeCount == 0)
    }

    @Test("retry re-runs a failed job using its stored retry closure and redacts tokens in error text")
    func retrySucceedsAfterFailure() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-retry")
        defer { try? FileManager.default.removeItem(at: root) }

        let counter = AttemptCounter()
        let outputURL = root.appendingPathComponent("backup.atprotodrivebackup")
        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))

        let jobID = queue.enqueueAndRun(
            kind: .backupExport,
            title: "Public Backup"
        ) { report in
            let attempt = await counter.increment()
            report(.running, 10, 100)
            if attempt == 1 {
                throw TransferTestError.leakedTokenFailure
            }
            report(.verifying, 100, 100)
            return outputURL
        }

        await queue.waitForJob(id: jobID)
        let failedJob = try #require(queue.job(id: jobID))
        #expect(failedJob.state == .failed)
        #expect(failedJob.errorMessage?.contains("secret-token-12345") == false)
        #expect(failedJob.errorMessage?.contains("proof.jwt.abc") == false)
        #expect(failedJob.errorMessage?.contains("[redacted]") == true)
        #expect(queue.canRetry(jobID: jobID))

        queue.retry(jobID: jobID)
        await queue.waitForJob(id: jobID)

        let retriedJob = try #require(queue.job(id: jobID))
        #expect(retriedJob.state == .completed)
        #expect(retriedJob.destinationPath == outputURL.path)
        #expect(retriedJob.errorMessage == nil)
    }

    @Test("clearFinished removes completed, failed, and cancelled jobs while keeping active jobs")
    func clearFinishedPreservesActiveJobs() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-clear")
        defer { try? FileManager.default.removeItem(at: root) }

        let started = AsyncSignal()
        let release = AsyncSignal()
        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))

        let completedID = queue.enqueueAndRun(kind: .blobDownload, title: "done.png") { _ in nil }
        await queue.waitForJob(id: completedID)

        let failedID = queue.enqueueAndRun(kind: .blobDownload, title: "failed.png") { _ in
            throw TransferTestError.transientFailure
        }
        await queue.waitForJob(id: failedID)

        let activeID = queue.enqueueAndRun(kind: .blobDownload, title: "in-flight.png") { _ in
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()

        #expect(queue.jobs.count == 3)
        #expect(queue.activeCount == 1)
        #expect(queue.finishedCount == 2)

        queue.clearFinished()

        #expect(queue.jobs.map(\.id) == [activeID])
        #expect(queue.activeCount == 1)

        await release.signal()
        await queue.waitForJob(id: activeID)
        #expect(queue.job(id: activeID)?.state == .completed)
    }

    @Test("markAccountsUnavailable cancels, fences, and parks only exact-account jobs")
    func markAccountsUnavailableParksAndFencesExactAccounts() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-parking")
        defer { try? FileManager.default.removeItem(at: root) }

        let anonStarted = AsyncSignal()
        let anonRelease = AsyncSignal()
        let aliceStarted = AsyncSignal()
        let aliceCancelObserved = AsyncSignal()
        let aliceRelease = AsyncSignal()
        let bobStarted = AsyncSignal()
        let bobRelease = AsyncSignal()

        let store = TransferStore(fileURL: fileURL)
        let queue = TransferQueue(store: store)

        let anonID = queue.enqueueAndRun(
            kind: .blobDownload,
            title: "public.jpg",
            requiredAccountDIDs: []
        ) { _ in
            await anonStarted.signal()
            await anonRelease.wait()
            return nil
        }

        let aliceID = queue.enqueueAndRun(
            kind: .backupExport,
            title: "alice-space-backup",
            requiredAccountDIDs: ["did:plc:alice"]
        ) { report in
            await aliceStarted.signal()
            await withTaskCancellationHandler {
                await aliceRelease.wait()
            } onCancel: {
                Task { await aliceCancelObserved.signal() }
            }
            // Deliberately attempt stale state/result updates while unwinding.
            report(.running, 999, 1_000)
            return URL(fileURLWithPath: "/tmp/stale-alice-backup.atprotodrivebackup")
        }

        let bobID = queue.enqueueAndRun(
            kind: .backupExport,
            title: "bob-space-backup",
            requiredAccountDIDs: ["did:plc:bob"]
        ) { _ in
            await bobStarted.signal()
            await bobRelease.wait()
            return nil
        }

        await anonStarted.wait()
        await aliceStarted.wait()
        await bobStarted.wait()

        let parkingFinished = BoolBox()
        let parkingTask = Task { @MainActor in
            let receipt = await queue.markAccountsUnavailable(["did:plc:alice"])
            await parkingFinished.set(true)
            return receipt
        }

        // Wait until Alice's task has received cancellation, while still holding aliceRelease.
        await aliceCancelObserved.wait()

        // Parking must wait on Alice's termination barrier before returning.
        #expect(await parkingFinished.get() == false)
        #expect(queue.job(id: aliceID)?.state == .interrupted)

        // Release Alice's unwinding task and await the parking receipt.
        await aliceRelease.signal()
        let receipt = await parkingTask.value

        #expect(await parkingFinished.get() == true)
        #expect(receipt.accountDIDs == ["did:plc:alice"])
        #expect(receipt.parkedJobIDs == [aliceID])

        // Alice's job must remain parked/interrupted with stale callbacks fenced and retry closure cleared.
        let aliceJob = try #require(queue.job(id: aliceID))
        #expect(aliceJob.state == .interrupted)
        #expect(aliceJob.destinationPath == nil)
        #expect(aliceJob.bytesCompleted == 0)
        #expect(queue.canRetry(jobID: aliceID) == false)

        // Anonymous and Bob's jobs must remain untouched and active.
        #expect(queue.job(id: anonID)?.state.isActive == true)
        #expect(queue.job(id: bobID)?.state.isActive == true)

        // Persisted JSON on disk must reflect Alice's parked state.
        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        let persistedAlice = try #require(persisted.first { $0.id == aliceID })
        #expect(persistedAlice.state == .interrupted)

        await anonRelease.signal()
        await bobRelease.signal()
        await queue.waitForJob(id: anonID)
        await queue.waitForJob(id: bobID)
    }

    @Test("relaunching TransferQueue normalizes stale in-flight jobs on init")
    func relaunchQueueNormalizesPersistedInFlightJobs() throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-init-relaunch")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = TransferStore(fileURL: fileURL)
        let runningRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "in-flight-before-crash.png",
            state: .running,
            bytesCompleted: 42,
            totalBytes: 100
        )
        try store.save([runningRecord])

        let relaunchedQueue = TransferQueue(store: store)
        #expect(relaunchedQueue.activeCount == 0)
        let job = try #require(relaunchedQueue.job(id: runningRecord.id))
        #expect(job.state == .interrupted)
        #expect(job.errorMessage == TransferStore.relaunchInterruptionMessage)
    }

    @Test("pause and resume preserve job record, fence stale callbacks, and complete on resume")
    func pauseAndResumeTransferJob() async throws {
        let queue = TransferQueue.inMemory()
        let firstStarted = AsyncSignal()
        let firstRelease = AsyncSignal()
        let counter = AttemptCounter()

        let jobID = queue.enqueueAndRun(kind: .backupExport, title: "Large Backup") { report in
            let attempt = await counter.increment()
            if attempt == 1 {
                report(.running, 50, 100)
                await firstStarted.signal()
                await firstRelease.wait()
                return nil
            }
            report(.running, 100, 100)
            return nil
        }

        await firstStarted.wait()
        #expect(queue.canPause(jobID: jobID))

        queue.pause(jobID: jobID)
        #expect(queue.job(id: jobID)?.state == .paused)
        #expect(queue.canResume(jobID: jobID))
        #expect(queue.activeCount == 1)

        await firstRelease.signal()
        await queue.waitForJob(id: jobID)
        #expect(queue.job(id: jobID)?.state == .paused)

        queue.resume(jobID: jobID)
        await queue.waitForJob(id: jobID)
        #expect(queue.job(id: jobID)?.state == .completed)
    }

    @Test("reordering jobs updates manual priority order and persists across store reload")
    func reorderJobsPersistsPriorityOrder() throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-reorder")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = TransferStore(fileURL: fileURL)
        let first = TransferJobRecord(kind: .blobDownload, title: "First", state: .completed)
        let second = TransferJobRecord(kind: .blobDownload, title: "Second", state: .completed)
        let third = TransferJobRecord(kind: .blobDownload, title: "Third", state: .completed)
        try store.save([first, second, third])

        let queue = TransferQueue(store: store)
        let originalOrder = queue.jobs.map(\.id)
        #expect(originalOrder.count == 3)

        queue.reorder(visibleJobIDs: originalOrder, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(queue.jobs.first?.id == originalOrder[2])
        #expect(queue.jobs.map(\.priorityOrder) == [0, 1, 2])

        let reloaded = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(reloaded.map(\.id) == queue.jobs.map(\.id))
    }

    @Test("TransferTelemetry formats throughput and ETA cleanly")
    func transferTelemetryFormatting() {
        let telemetry = TransferTelemetry(bytesPerSecond: 18_400_000, estimatedSecondsRemaining: 14)
        #expect(telemetry.formattedThroughput?.hasSuffix("/s") == true)
        #expect(telemetry.formattedETA == "00:14")

        let longETA = TransferTelemetry(bytesPerSecond: 1_000_000, estimatedSecondsRemaining: 3_665)
        #expect(longETA.formattedETA == "1:01:05")
    }

    private struct SimulatedHTTPStatusError: TransferHTTPStatusError, LocalizedError, Sendable {
        let statusCode: Int
        let message: String

        var transferHTTPStatusCode: Int? { statusCode }
        var errorDescription: String? { message }
    }

    private actor RecordedDelays {
        private var values: [Duration] = []
        func append(_ duration: Duration) { values.append(duration) }
        func snapshot() -> [Duration] { values }
    }

    @Test("Persisted retryDescriptor survives relaunch normalization and replays via registered replayer")
    func persistentRetryDescriptorSurvivesRelaunch() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-retry-relaunch")
        defer { try? FileManager.default.removeItem(at: root) }

        let descriptor = TransferRetryDescriptor(
            operation: .driveSync,
            accountDID: "did:plc:alice",
            sourceLibraryID: "did:plc:alice"
        )
        let inFlight = TransferJobRecord(
            kind: .driveSync,
            title: "Sync My Drive",
            state: .running,
            requiredAccountDIDs: ["did:plc:alice"],
            retryDescriptor: descriptor
        )
        try TransferStore(fileURL: fileURL).save([inFlight])

        // Simulate app relaunch: TransferStore normalizes .running -> .interrupted while keeping retryDescriptor.
        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))
        let restored = try #require(queue.job(id: inFlight.id))
        #expect(restored.state == .interrupted)
        #expect(restored.retryDescriptor == descriptor)
        #expect(!queue.canRetry(jobID: inFlight.id))

        let replayedCount = AttemptCounter()
        queue.registerDescriptorReplayer { candidate, _ in
            guard candidate.operation == .driveSync, candidate.accountDID == "did:plc:alice" else {
                return nil
            }
            return { report in
                _ = await replayedCount.increment()
                report(.running, 10, 10)
                return nil
            }
        }

        #expect(queue.canRetry(jobID: inFlight.id))
        queue.retry(jobID: inFlight.id)
        await queue.waitForJob(id: inFlight.id)

        #expect(queue.job(id: inFlight.id)?.state == .completed)
        #expect(await replayedCount.increment() == 2)
    }

    @Test("Bounded automatic retry backs off exponentially on transient URLError and HTTP 429/5xx")
    func automaticRetryWithExponentialBackoff() async throws {
        let delays = RecordedDelays()
        let attempts = AttemptCounter()
        let policy = TransferRetryPolicy(
            maxAutomaticRetries: 2,
            baseDelay: .milliseconds(100),
            maxDelay: .seconds(1)
        )
        let queue = TransferQueue.inMemory(retryPolicy: policy) { duration in
            await delays.append(duration)
        }

        // Transient URLError then HTTP 503 then success on 3rd attempt (2 automatic retries).
        let successID = queue.enqueueAndRun(kind: .driveSync, title: "Sync") { report in
            let attempt = await attempts.increment()
            if attempt == 1 {
                throw URLError(.networkConnectionLost)
            }
            if attempt == 2 {
                throw SimulatedHTTPStatusError(statusCode: 503, message: "Service Unavailable")
            }
            report(.running, 100, 100)
            return nil
        }
        await queue.waitForJob(id: successID)
        #expect(queue.job(id: successID)?.state == .completed)
        #expect(await delays.snapshot() == [.milliseconds(100), .milliseconds(200)])

        // HTTP 429 exhausting all automatic retries ends in .failed with manual retry available.
        let exhaustedDelays = RecordedDelays()
        let exhaustedAttempts = AttemptCounter()
        let exhaustedQueue = TransferQueue.inMemory(retryPolicy: policy) { duration in
            await exhaustedDelays.append(duration)
        }
        let failedID = exhaustedQueue.enqueueAndRun(kind: .blobUpload, title: "Upload") { _ in
            _ = await exhaustedAttempts.increment()
            throw SimulatedHTTPStatusError(statusCode: 429, message: "Rate limited")
        }
        await exhaustedQueue.waitForJob(id: failedID)
        #expect(exhaustedQueue.job(id: failedID)?.state == .failed)
        #expect(exhaustedQueue.canRetry(jobID: failedID))
        #expect(await exhaustedAttempts.increment() == 4) // 1 initial + 2 retries = 3 prior
        #expect(await exhaustedDelays.snapshot() == [.milliseconds(100), .milliseconds(200)])

        // Non-transient HTTP 403 does not automatically retry.
        let nonTransientDelays = RecordedDelays()
        let nonTransientAttempts = AttemptCounter()
        let nonTransientQueue = TransferQueue.inMemory(retryPolicy: policy) { duration in
            await nonTransientDelays.append(duration)
        }
        let forbiddenID = nonTransientQueue.enqueueAndRun(kind: .blobDownload, title: "Forbidden") { _ in
            _ = await nonTransientAttempts.increment()
            throw SimulatedHTTPStatusError(statusCode: 403, message: "Forbidden")
        }
        await nonTransientQueue.waitForJob(id: forbiddenID)
        #expect(nonTransientQueue.job(id: forbiddenID)?.state == .failed)
        #expect(await nonTransientAttempts.increment() == 2) // 1 prior attempt only
        #expect(await nonTransientDelays.snapshot().isEmpty)
    }

    @Test("markAccountsUnavailable clears persisted retryDescriptor and revokes descriptor replay")
    func markAccountsUnavailableClearsPersistedRetryDescriptor() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-descriptor-revoke")
        defer { try? FileManager.default.removeItem(at: root) }

        let descriptor = TransferRetryDescriptor(
            operation: .driveSync,
            accountDID: "did:plc:removed",
            sourceLibraryID: "did:plc:removed"
        )
        let failedJob = TransferJobRecord(
            kind: .driveSync,
            title: "Sync Removed Account",
            state: .failed,
            requiredAccountDIDs: ["did:plc:removed"],
            retryDescriptor: descriptor
        )
        try TransferStore(fileURL: fileURL).save([failedJob])

        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))
        queue.registerDescriptorReplayer { candidate, _ in
            guard candidate.operation == .driveSync else { return nil }
            return { _ in nil }
        }
        #expect(queue.canRetry(jobID: failedJob.id))

        _ = await queue.markAccountsUnavailable(["did:plc:removed"])
        #expect(!queue.canRetry(jobID: failedJob.id))
        #expect(queue.job(id: failedJob.id)?.retryDescriptor == nil)

        let reloaded = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(reloaded.first(where: { $0.id == failedJob.id })?.retryDescriptor == nil)
    }

    @Test("Full untruncated error messages are preserved with secret redaction and per-item dismiss removes finished rows")
    func fullErrorPreservationAndPerItemDismiss() async throws {
        struct LongSecretError: Error, LocalizedError, Sendable {
            var errorDescription: String? {
                let padding = String(repeating: "diagnostic-detail ", count: 25)
                return "Bearer super-secret-jwt-token failed: \(padding)tail-marker"
            }
        }

        let queue = TransferQueue.inMemory(retryPolicy: .none)
        let jobID = queue.enqueueAndRun(kind: .blobUpload, title: "Long Error Job") { _ in
            throw LongSecretError()
        }
        await queue.waitForJob(id: jobID)

        let message = try #require(queue.job(id: jobID)?.errorMessage)
        #expect(message.count > 300)
        #expect(message.contains("tail-marker"))
        #expect(!message.contains("super-secret-jwt-token"))
        #expect(message.contains("Bearer [REDACTED]"))

        queue.dismiss(jobID: jobID)
        #expect(queue.job(id: jobID) == nil)
    }
}
