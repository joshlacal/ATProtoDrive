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

    @Test("Account scope filter restricts displayed jobs and status counts to All Accounts, Local Only, or a specific DID")
    func accountScopeFiltering() {
        let localRunning = TransferJobRecord(kind: .backupExport, title: "Creating and verifying backup", state: .running)
        let aliceFailed = TransferJobRecord(
            kind: .backupExport,
            title: "Public Repo Backup",
            state: .failed,
            requiredAccountDIDs: ["did:plc:alice"]
        )
        let bobCompleted = TransferJobRecord(
            kind: .blobDownload,
            title: "Photo.jpg",
            state: .completed,
            requiredAccountDIDs: ["did:plc:bob"]
        )
        let jobs = [localRunning, aliceFailed, bobCompleted]

        let all = ActivityResults(jobs, search: "", filter: .all, accountScope: .allAccounts)
        #expect(all.jobs == jobs)
        #expect(all.counts == [.all: 3, .active: 1, .completed: 1, .attention: 1, .cancelled: 0])
        #expect(all.active == 1)
        #expect(all.attention == 1)
        #expect(all.completed == 1)

        let local = ActivityResults(jobs, search: "", filter: .all, accountScope: .localOnly)
        #expect(local.jobs == [localRunning])
        #expect(local.counts == [.all: 1, .active: 1, .completed: 0, .attention: 0, .cancelled: 0])
        #expect(local.active == 1)
        #expect(local.attention == 0)

        let alice = ActivityResults(jobs, search: "", filter: .all, accountScope: .account("did:plc:alice"))
        #expect(alice.jobs == [aliceFailed])
        #expect(alice.counts == [.all: 1, .active: 0, .completed: 0, .attention: 1, .cancelled: 0])
        #expect(alice.attention == 1)

        let bob = ActivityResults(jobs, search: "", filter: .completed, accountScope: .account("did:plc:bob"))
        #expect(bob.jobs == [bobCompleted])
        #expect(bob.counts == [.all: 1, .active: 0, .completed: 1, .attention: 0, .cancelled: 0])
        #expect(bob.completed == 1)

        let statusSorted = ActivityResults(jobs, search: "", filter: .all, accountScope: .allAccounts, sortOrder: .status)
        #expect(statusSorted.jobs == [localRunning, aliceFailed, bobCompleted])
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
        #expect(job.recoveryHint(canRetry: false)?.contains("Backups & Recovery") == true)
        #expect(job.recoveryHint(canRetry: false)?.contains("Encrypted Archives") == true)
        let repoJob = TransferJobRecord(kind: .backupExport, title: "Public Repo Backup", state: .failed)
        #expect(repoJob.recoveryHint(canRetry: false)?.contains("Backups & Recovery") == true)
        #expect(repoJob.recoveryHint(canRetry: false)?.contains("Repository Snapshots") == true)
        let spaceJob = TransferJobRecord(
            kind: .backupExport,
            title: "Archive Export",
            subtitle: "at:space/did:plc:alice/blue.catbird.drive/main",
            state: .interrupted
        )
        #expect(spaceJob.recoveryHint(canRetry: false)?.contains("Repository Snapshots") == true)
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
    func reorderJobsPersistsPriorityOrder() async throws {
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

        await queue.flushPersistence()
        let reloaded = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(reloaded.map(\.id) == queue.jobs.map(\.id))
    }

    @Test("async restore performs a single off-main read and writes back only when normalization occurred")
    func asyncRestoreSinglePassAndConditionalWriteBack() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-single-pass")
        defer { try? FileManager.default.removeItem(at: root) }

        let completedRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "already-done.png",
            state: .completed
        )
        try TransferStore(fileURL: fileURL).save([completedRecord])

        let cleanProbe = TransferStoreIOProbe()
        let cleanStore = TransferStore(
            fileURL: fileURL,
            readData: { url in
                cleanProbe.recordRead(onMainThread: Thread.isMainThread)
                return try TransferStore.defaultReadData(from: url)
            },
            writeData: { data, url in
                cleanProbe.recordWrite(onMainThread: Thread.isMainThread)
                try TransferStore.defaultWriteData(data, to: url)
            }
        )

        let cleanQueue = TransferQueue(store: cleanStore, restoreOnInit: false)
        #expect(cleanProbe.snapshot.readCount == 0)
        #expect(cleanProbe.snapshot.writeCount == 0)

        await cleanQueue.restore()
        await cleanQueue.flushPersistence()

        let cleanSnapshot = cleanProbe.snapshot
        #expect(cleanSnapshot.readCount == 1)
        #expect(cleanSnapshot.writeCount == 0)
        #expect(!cleanSnapshot.readOnMainThread)
        #expect(cleanQueue.jobs.map(\.id) == [completedRecord.id])

        // Now persist an in-flight job and verify single read + single off-main write-back.
        let runningRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "in-flight.png",
            state: .running
        )
        try TransferStore(fileURL: fileURL).save([completedRecord, runningRecord])

        let dirtyProbe = TransferStoreIOProbe()
        let dirtyStore = TransferStore(
            fileURL: fileURL,
            readData: { url in
                dirtyProbe.recordRead(onMainThread: Thread.isMainThread)
                return try TransferStore.defaultReadData(from: url)
            },
            writeData: { data, url in
                dirtyProbe.recordWrite(onMainThread: Thread.isMainThread)
                try TransferStore.defaultWriteData(data, to: url)
            }
        )

        let dirtyQueue = TransferQueue(store: dirtyStore, restoreOnInit: false)
        await dirtyQueue.restore()
        await dirtyQueue.flushPersistence()

        let dirtySnapshot = dirtyProbe.snapshot
        #expect(dirtySnapshot.readCount == 1)
        #expect(dirtySnapshot.writeCount == 1)
        #expect(!dirtySnapshot.readOnMainThread)
        #expect(!dirtySnapshot.writeOnMainThread)
        #expect(dirtyQueue.job(id: runningRecord.id)?.state == .interrupted)

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(persisted.first { $0.id == runningRecord.id }?.state == .interrupted)
    }

    @Test("early enqueued jobs are preserved and merged when async restore finishes")
    func earlyEnqueueMergedWithAsyncRestore() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-early-merge")
        defer { try? FileManager.default.removeItem(at: root) }

        let persistedRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "historical.png",
            state: .completed,
            createdAt: Date(timeIntervalSince1970: 1_750_000_000),
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        try TransferStore(fileURL: fileURL).save([persistedRecord])

        let queue = TransferQueue(
            store: TransferStore(fileURL: fileURL),
            restoreOnInit: false
        )
        let started = AsyncSignal()
        let release = AsyncSignal()
        let earlyID = queue.enqueueAndRun(kind: .blobDownload, title: "early-user-action.png") { _ in
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()

        // Async restore must merge historical records without clobbering the early job.
        await queue.restore()
        #expect(Set(queue.jobs.map(\.id)) == Set([earlyID, persistedRecord.id]))
        #expect(queue.job(id: earlyID)?.state.isActive == true)

        await release.signal()
        await queue.waitForJob(id: earlyID)

        let onDisk = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(Set(onDisk.map(\.id)) == Set([earlyID, persistedRecord.id]))
        #expect(onDisk.first { $0.id == earlyID }?.state == .completed)
    }

    @Test("PublicFileBatch progress transitions coalesce into bounded off-main background writes")
    func publicFileBatchCoalescesBackgroundWrites() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let fileURL = folder.root.appendingPathComponent("history.json")
        let probe = TransferStoreIOProbe()
        let store = TransferStore(
            fileURL: fileURL,
            readData: { url in
                probe.recordRead(onMainThread: Thread.isMainThread)
                return try TransferStore.defaultReadData(from: url)
            },
            writeData: { data, url in
                probe.recordWrite(onMainThread: Thread.isMainThread)
                try TransferStore.defaultWriteData(data, to: url)
            }
        )

        let queue = TransferQueue(
            store: store,
            restoreOnInit: false,
            coalesceInterval: .milliseconds(500)
        )
        await queue.restore()

        let scope = ResolvedRepository.fixture.scope
        let payloads: [(cid: String, data: Data)] = (0..<8).map { index in
            let data = Data("payload-\(index)".utf8)
            return (CID.fromBlob(data).string, data)
        }
        let byCID = Dictionary(uniqueKeysWithValues: payloads.map { ($0.cid, $0.data) })
        let rows = payloads.map { item in
            BlobTableItem(blob: BlobDescriptor(
                locator: BlobLocator(scope: scope, cid: item.cid),
                referenceCount: 0,
                referenceIndexComplete: false,
                availability: .unknown,
                verification: .notVerified
            ))
        }
        let batch = try #require(PublicFileBatch(ids: Set(rows.map(\.id)), rows: rows, scope: scope))
        let actions = BlobFileActions(service: BlobPayloadService { url, _ in
            let cid = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?
                .first(where: { $0.name == "cid" })?
                .value ?? ""
            return BlobPayloadResponse(data: byCID[cid] ?? Data())
        }, inventory: nil)

        let jobID = batch.enqueue(in: queue, to: folder.root, using: actions)
        await queue.waitForJob(id: jobID)

        let snapshot = probe.snapshot
        #expect(!snapshot.writeOnMainThread)
        // Uncoalesced 8-file batch would trigger 2*8 + 2 = 18 writes; coalesced writes stay bounded.
        #expect(snapshot.writeCount <= 4)

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(persisted.first?.id == jobID)
        #expect(persisted.first?.state == .completed)
    }

    @Test("out-of-order immediate write flushes newer pending debounced snapshot immediately without waiting for timer")
    func immediateWriteNotDelayedByNewerDebouncedRevision() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-actor-hop-race")
        defer { try? FileManager.default.removeItem(at: root) }

        let probe = TransferStoreIOProbe()
        let store = TransferStore(
            fileURL: fileURL,
            readData: { url in
                probe.recordRead(onMainThread: Thread.isMainThread)
                return try TransferStore.defaultReadData(from: url)
            },
            writeData: { data, url in
                probe.recordWrite(onMainThread: Thread.isMainThread)
                try TransferStore.defaultWriteData(data, to: url)
            }
        )
        let persistence = TransferPersistenceActor(store: store, coalesceInterval: .seconds(10))

        let completedJob = TransferJobRecord(kind: .blobDownload, title: "terminal.bin", state: .completed)
        let runningJob = TransferJobRecord(kind: .blobDownload, title: "running.bin", state: .running)

        // Newer non-terminal debounced revision 2 arrives on the actor before older immediate revision 1.
        let debouncedOutcome = await persistence.enqueueWrite(
            jobs: [completedJob, runningJob],
            revision: 2,
            immediate: false,
            onDebouncedWrite: { _ in }
        )
        #expect(debouncedOutcome == nil)
        #expect(probe.snapshot.writeCount == 0)

        // Earlier immediate write (revision 1) arrives next: must immediately flush pending revision 2
        // instead of dropping the immediate flag and sleeping 10 seconds.
        let immediateOutcome = await persistence.enqueueWrite(
            jobs: [completedJob],
            revision: 1,
            immediate: true,
            onDebouncedWrite: { _ in }
        )
        #expect(immediateOutcome?.writtenRevision == 2)
        #expect(immediateOutcome?.errorMessage == nil)
        #expect(probe.snapshot.writeCount == 1)
        #expect(!probe.snapshot.writeOnMainThread)

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(Set(persisted.map(\.id)) == Set([completedJob.id, runningJob.id]))
    }

    @Test("TransferTelemetry formats throughput and ETA cleanly")
    func transferTelemetryFormatting() {
        let telemetry = TransferTelemetry(bytesPerSecond: 18_400_000, estimatedSecondsRemaining: 14)
        #expect(telemetry.formattedThroughput?.hasSuffix("/s") == true)
        #expect(telemetry.formattedETA == "00:14")

        let longETA = TransferTelemetry(bytesPerSecond: 1_000_000, estimatedSecondsRemaining: 3_665)
        #expect(longETA.formattedETA == "1:01:05")
    }

    @Test("clearCompleted removes only completed jobs and dismiss removes one finished job")
    func clearCompletedAndDismissBehavior() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-clear-completed")
        defer { try? FileManager.default.removeItem(at: root) }

        let started = AsyncSignal()
        let release = AsyncSignal()
        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))

        let completedID = queue.enqueueAndRun(kind: .backupExport, title: "done.atdlock") { _ in nil }
        await queue.waitForJob(id: completedID)

        let failedID = queue.enqueueAndRun(kind: .blobDownload, title: "failed.bin") { _ in
            throw TransferTestError.transientFailure
        }
        await queue.waitForJob(id: failedID)

        let activeID = queue.enqueueAndRun(kind: .blobDownload, title: "running.bin") { _ in
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()

        #expect(queue.completedCount == 1)
        #expect(queue.attentionCount == 1)
        #expect(queue.activeCount == 1)

        // dismiss ignores active jobs
        queue.dismiss(jobID: activeID)
        #expect(queue.job(id: activeID) != nil)

        // clearCompleted removes only completed while keeping failed and active
        queue.clearCompleted()
        #expect(queue.job(id: completedID) == nil)
        #expect(queue.job(id: failedID)?.state == .failed)
        #expect(queue.job(id: activeID)?.state.isActive == true)
        #expect(queue.completedCount == 0)
        #expect(queue.attentionCount == 1)

        // dismiss removes a single finished job and persists
        queue.dismiss(jobID: failedID)
        #expect(queue.job(id: failedID) == nil)
        #expect(queue.attentionCount == 0)

        await queue.flushPersistence()
        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(persisted.map(\.id) == [activeID])

        await release.signal()
        await queue.waitForJob(id: activeID)
    }

    @Test("updatePhase records live phase text and item counters and clears on completion")
    func updatePhaseAndItemProgressLifecycle() async throws {
        let queue = TransferQueue.inMemory()
        let started = AsyncSignal()
        let release = AsyncSignal()

        let jobID = queue.enqueueAndRun(kind: .backupExport, title: "Archive.atdlock") { report in
            report(.running, 512, 1_024)
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()

        queue.updatePhase("Verifying encrypted backup", for: jobID, itemsCompleted: 3, totalItems: 8)
        let activeJob = try #require(queue.job(id: jobID))
        #expect(activeJob.effectivePhaseLabel == "Verifying encrypted backup")
        #expect(activeJob.itemProgressLabel == "3 of 8 items")

        await release.signal()
        await queue.waitForJob(id: jobID)

        let completedJob = try #require(queue.job(id: jobID))
        #expect(completedJob.state == .completed)
        #expect(completedJob.phaseDescription == nil)
        #expect(completedJob.effectivePhaseLabel == "Completed")
        #expect(completedJob.itemProgressLabel == "8 items")
    }

    @Test("ActivityResults tracks relaunch interruptions and applies deterministic sort orders")
    func activityResultsSortingAndRelaunchCounts() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let smallOld = TransferJobRecord(
            kind: .blobDownload,
            title: "Alpha.txt",
            state: .completed,
            bytesCompleted: 100,
            totalBytes: 100,
            createdAt: base,
            updatedAt: base
        )
        let relaunch = TransferJobRecord(
            kind: .backupExport,
            title: "Beta.atdlock",
            state: .interrupted,
            bytesCompleted: 500,
            totalBytes: 5_000,
            errorMessage: TransferStore.relaunchInterruptionMessage,
            createdAt: base.addingTimeInterval(10),
            updatedAt: base.addingTimeInterval(30)
        )
        let activeLarge = TransferJobRecord(
            kind: .blobDownload,
            title: "Gamma.mov",
            state: .running,
            bytesCompleted: 2_000,
            totalBytes: 20_000,
            createdAt: base.addingTimeInterval(20),
            updatedAt: base.addingTimeInterval(20),
            phaseDescription: "Verifying blocks"
        )

        let jobs = [smallOld, relaunch, activeLarge]
        #expect(relaunch.isRelaunchInterrupted)
        #expect(!smallOld.isRelaunchInterrupted)

        let defaultOrder = ActivityResults(jobs, search: "", filter: .all, sortOrder: .queueOrder)
        #expect(defaultOrder.jobs.map(\.id) == [smallOld.id, relaunch.id, activeLarge.id])
        #expect(defaultOrder.relaunchInterrupted == 1)
        #expect(defaultOrder.completed == 1)

        let newest = ActivityResults(jobs, search: "", filter: .all, sortOrder: .newestFirst)
        #expect(newest.jobs.map(\.id) == [relaunch.id, activeLarge.id, smallOld.id])

        let byStatus = ActivityResults(jobs, search: "", filter: .all, sortOrder: .status)
        #expect(byStatus.jobs.map(\.id) == [activeLarge.id, relaunch.id, smallOld.id])

        let bySize = ActivityResults(jobs, search: "", filter: .all, sortOrder: .largestFirst)
        #expect(bySize.jobs.map(\.id) == [activeLarge.id, relaunch.id, smallOld.id])

        // Search also matches live phase descriptions
        let phaseMatch = ActivityResults(jobs, search: "Verifying blocks", filter: .all)
        #expect(phaseMatch.jobs.map(\.id) == [activeLarge.id])
    }

    @Test("effectivePhaseLabel ignores stale phaseDescription when non-active or paused, and markAccountsUnavailable clears it")
    func stalePhaseDescriptionClearedAndIgnoredWhenInactiveOrParked() async throws {
        // Non-active / relaunch-normalized record with leftover phaseDescription must report its terminal state
        let relaunchWithStalePhase = TransferJobRecord(
            kind: .backupExport,
            title: "Backup.atdlock",
            state: .interrupted,
            errorMessage: TransferStore.relaunchInterruptionMessage,
            phaseDescription: "Encrypting backup"
        )
        #expect(relaunchWithStalePhase.effectivePhaseLabel == "Interrupted")

        // Paused record with active phaseDescription reports Paused
        let pausedWithPhase = TransferJobRecord(
            kind: .backupExport,
            title: "Paused.atdlock",
            state: .paused,
            phaseDescription: "Encrypting backup"
        )
        #expect(pausedWithPhase.effectivePhaseLabel == "Paused")

        // markAccountsUnavailable clears phaseDescription and parks job as Interrupted
        let queue = TransferQueue.inMemory()
        let started = AsyncSignal()
        let release = AsyncSignal()
        let jobID = queue.enqueueAndRun(
            kind: .backupExport,
            title: "Space Backup",
            requiredAccountDIDs: ["did:plc:alice"]
        ) { report in
            report(.running, 100, 1_000)
            await started.signal()
            await release.wait()
            return nil
        }
        await started.wait()

        queue.updatePhase("Encrypting backup", for: jobID)
        #expect(queue.job(id: jobID)?.effectivePhaseLabel == "Encrypting backup")

        let parking = Task { @MainActor in
            await queue.markAccountsUnavailable(["did:plc:alice"])
        }
        await release.signal()
        _ = await parking.value

        let parked = try #require(queue.job(id: jobID))
        #expect(parked.state == .interrupted)
        #expect(parked.phaseDescription == nil)
        #expect(parked.effectivePhaseLabel == "Interrupted")
    }

    @Test("Persisted TransferRetryDescriptor survives relaunch normalization and replays via registered replayer")
    func persistedRetryDescriptorSurvivesRelaunchAndReplays() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-descriptor-relaunch")
        defer { try? FileManager.default.removeItem(at: root) }

        let descriptor: TransferRetryDescriptor = .driveVerifyOffline(
            accountDID: "did:plc:alice",
            teamSpaceURI: nil
        )
        let persistedRecord = TransferJobRecord(
            kind: .custom,
            title: "Checking offline files",
            state: .running,
            requiredAccountDIDs: ["did:plc:alice"],
            retryDescriptor: descriptor
        )
        try TransferStore(fileURL: fileURL).save([persistedRecord])

        let relaunched = TransferQueue(store: TransferStore(fileURL: fileURL))
        let normalized = try #require(relaunched.job(id: persistedRecord.id))
        #expect(normalized.state == .interrupted)
        #expect(normalized.retryDescriptor == descriptor)
        #expect(!relaunched.canRetry(jobID: persistedRecord.id))

        let replayed = AsyncSignal()
        relaunched.registerDescriptorReplayer { record in
            guard record.retryDescriptor == descriptor else { return nil }
            return { report in
                report(.running, 1, 1)
                await replayed.signal()
                return nil
            }
        }

        #expect(relaunched.canRetry(jobID: persistedRecord.id))
        relaunched.retry(jobID: persistedRecord.id)
        await replayed.wait()
        await relaunched.waitForJob(id: persistedRecord.id)

        #expect(relaunched.job(id: persistedRecord.id)?.state == .completed)
    }

    @Test("Bounded automatic retry backs off on transient URLError and HTTP 429/5xx but skips HTTP 403")
    func boundedAutomaticRetryBackoffAndNonTransientSkip() async throws {
        struct MockHTTPError: TransferHTTPStatusError, LocalizedError {
            let status: Int
            var transferHTTPStatusCode: Int? { status }
            var errorDescription: String? { "HTTP \(status)" }
        }

        let delays = Mutex<[Duration]>([])
        let queue = TransferQueue.inMemory(sleep: { duration in
            delays.withLock { $0.append(duration) }
        })

        let attempts = Mutex(0)
        let policy = TransferRetryPolicy(
            maxAutomaticRetries: 2,
            baseDelay: .milliseconds(100),
            maxDelay: .seconds(1)
        )
        let transientJobID = queue.enqueueAndRun(
            kind: .custom,
            title: "Transient upload",
            allowRetry: true,
            retryPolicy: policy
        ) { _ in
            let current = attempts.withLock { value -> Int in
                value += 1
                return value
            }
            if current == 1 {
                throw URLError(.timedOut)
            }
            if current == 2 {
                throw MockHTTPError(status: 503)
            }
            return nil
        }
        await queue.waitForJob(id: transientJobID)

        #expect(queue.job(id: transientJobID)?.state == .completed)
        #expect(attempts.withLock { $0 } == 3)
        #expect(delays.withLock { $0 } == [.milliseconds(100), .milliseconds(200)])

        // Non-transient HTTP 403 must not auto-retry.
        let forbiddenAttempts = Mutex(0)
        let forbiddenJobID = queue.enqueueAndRun(
            kind: .custom,
            title: "Forbidden upload",
            allowRetry: true,
            retryPolicy: policy
        ) { _ in
            forbiddenAttempts.withLock { $0 += 1 }
            throw MockHTTPError(status: 403)
        }
        await queue.waitForJob(id: forbiddenJobID)

        #expect(queue.job(id: forbiddenJobID)?.state == .failed)
        #expect(forbiddenAttempts.withLock { $0 } == 1)
    }

    @Test("markAccountsUnavailable clears persisted retryDescriptor for removed accounts")
    func markAccountsUnavailableClearsPersistedRetryDescriptor() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-clear-descriptor")
        defer { try? FileManager.default.removeItem(at: root) }

        let descriptor: TransferRetryDescriptor = .driveOfflineSync(
            accountDID: "did:plc:alice",
            teamSpaceURI: nil,
            enable: false,
            preserve: false
        )
        let failedRecord = TransferJobRecord(
            kind: .custom,
            title: "Syncing My Drive",
            state: .failed,
            requiredAccountDIDs: ["did:plc:alice"],
            retryDescriptor: descriptor
        )
        try TransferStore(fileURL: fileURL).save([failedRecord])

        let queue = TransferQueue(store: TransferStore(fileURL: fileURL))
        queue.registerDescriptorReplayer { _ in { _ in nil } }
        #expect(queue.canRetry(jobID: failedRecord.id))

        _ = await queue.markAccountsUnavailable(["did:plc:alice"])
        #expect(queue.job(id: failedRecord.id)?.retryDescriptor == nil)
        #expect(!queue.canRetry(jobID: failedRecord.id))

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        #expect(persisted.first?.retryDescriptor == nil)
    }

    @Test("redactedErrorMessage preserves full error text without 300-character truncation while redacting tokens")
    func redactedErrorMessageUntruncated() {
        struct LongTokenError: LocalizedError {
            var errorDescription: String? {
                let padding = String(repeating: "a", count: 350)
                return "Authorization Bearer secretToken123 and DPoP dpopSecret456 failed: \(padding)"
            }
        }
        let message = TransferQueue.redactedErrorMessage(for: LongTokenError())
        #expect(message.count > 350)
        #expect(!message.contains("secretToken123"))
        #expect(!message.contains("dpopSecret456"))
        #expect(message.contains("Bearer [redacted]"))
        #expect(message.contains("DPoP [redacted]"))
    }

    @Test("Version export replay requires one item and the exact requested version while keeping older-version and normal exports working")
    func versionExportReplayRequiresExactVersionAndSingleItem() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-version-export")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "TransferQueueTests.versionExport.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = DriveLibrary(root: root.appendingPathComponent("library", isDirectory: true))
        let accountStore = AccountStore(userDefaults: defaults)

        let first = try await DriveFiles.text("v1 older content", named: "Notes.txt", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let itemID = try #require(first.selection.first)
        let v1ID = try #require(first.catalog.items[itemID]?.current?.id)
        let second = try await DriveFiles.text("v2 current content", named: "Notes.txt", parent: nil, catalog: first.catalog, storage: library.disk, replacing: itemID)
        let other = try await DriveFiles.text("other file", named: "Other.txt", parent: nil, catalog: second.catalog, storage: library.disk)
        let otherID = try #require(other.selection.first)

        // Control 1: available older version exports that exact older version.
        let olderDest = root.appendingPathComponent("older-export", isDirectory: true)
        try FileManager.default.createDirectory(at: olderDest, withIntermediateDirectories: true)
        let olderRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "Save version to Finder",
            state: .failed,
            retryDescriptor: .driveExport(
                accountDID: nil,
                teamSpaceURI: nil,
                itemIDs: [itemID],
                destinationDirectoryPath: olderDest.path,
                versionID: v1ID
            )
        )
        let store = TransferStore(fileURL: fileURL)
        try store.save([olderRecord])

        let olderQueue = TransferQueue(store: store)
        olderQueue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)
        #expect(olderQueue.canRetry(jobID: olderRecord.id))
        olderQueue.retry(jobID: olderRecord.id)
        await olderQueue.waitForJob(id: olderRecord.id)

        let completedOlder = try #require(olderQueue.job(id: olderRecord.id))
        #expect(completedOlder.state == .completed)
        let olderPath = try #require(completedOlder.destinationPath)
        #expect(try String(contentsOfFile: olderPath, encoding: .utf8) == "v1 older content")

        // Control 2: normal export with no versionID exports the current version.
        let currentDest = root.appendingPathComponent("current-export", isDirectory: true)
        try FileManager.default.createDirectory(at: currentDest, withIntermediateDirectories: true)
        let currentRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "Exporting Notes.txt",
            state: .failed,
            retryDescriptor: .driveExport(
                accountDID: nil,
                teamSpaceURI: nil,
                itemIDs: [itemID],
                destinationDirectoryPath: currentDest.path,
                versionID: nil
            )
        )
        try store.save([currentRecord])

        let currentQueue = TransferQueue(store: store)
        currentQueue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)
        #expect(currentQueue.canRetry(jobID: currentRecord.id))
        currentQueue.retry(jobID: currentRecord.id)
        await currentQueue.waitForJob(id: currentRecord.id)

        let completedCurrent = try #require(currentQueue.job(id: currentRecord.id))
        #expect(completedCurrent.state == .completed)
        let currentPath = try #require(completedCurrent.destinationPath)
        #expect(try String(contentsOfFile: currentPath, encoding: .utf8) == "v2 current content")

        // Regression A: versionID with multiple itemIDs must fail with no export.
        let multiDest = root.appendingPathComponent("multi-version-export", isDirectory: true)
        try FileManager.default.createDirectory(at: multiDest, withIntermediateDirectories: true)
        let multiRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "Save version to Finder",
            state: .failed,
            retryDescriptor: .driveExport(
                accountDID: nil,
                teamSpaceURI: nil,
                itemIDs: [itemID, otherID],
                destinationDirectoryPath: multiDest.path,
                versionID: v1ID
            )
        )
        try store.save([multiRecord])

        let multiQueue = TransferQueue(store: store)
        multiQueue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)
        multiQueue.retry(jobID: multiRecord.id)
        await multiQueue.waitForJob(id: multiRecord.id)

        let failedMulti = try #require(multiQueue.job(id: multiRecord.id))
        #expect(failedMulti.state == .failed)
        #expect(failedMulti.destinationPath == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: multiDest.path).isEmpty)

        // Regression B: removing the requested version before replay must fail with no export.
        let latest = try await library.disk.load()
        var pruned = latest
        try pruned.removeVersions([v1ID], of: itemID)
        _ = try await library.disk.save(pruned, replacing: latest)

        let missingDest = root.appendingPathComponent("missing-version-export", isDirectory: true)
        try FileManager.default.createDirectory(at: missingDest, withIntermediateDirectories: true)
        let missingRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "Save version to Finder",
            state: .failed,
            retryDescriptor: .driveExport(
                accountDID: nil,
                teamSpaceURI: nil,
                itemIDs: [itemID],
                destinationDirectoryPath: missingDest.path,
                versionID: v1ID
            )
        )
        try store.save([missingRecord])

        let missingQueue = TransferQueue(store: store)
        missingQueue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)
        missingQueue.retry(jobID: missingRecord.id)
        await missingQueue.waitForJob(id: missingRecord.id)

        let failedMissing = try #require(missingQueue.job(id: missingRecord.id))
        #expect(failedMissing.state == .failed)
        #expect(failedMissing.destinationPath == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: missingDest.path).isEmpty)
    }

    @Test("canRetry and retryableCount exclude unsupported restored Team Space descriptors while preserving in-memory retry")
    func canRetryReconcilesUnsupportedTeamSpaceAndPreservesInMemoryRetry() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-team-space-retry")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "TransferQueueTests.teamSpaceRetry.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = DriveLibrary(root: root.appendingPathComponent("library", isDirectory: true))
        let accountStore = AccountStore(userDefaults: defaults)

        let teamDescriptor: TransferRetryDescriptor = .driveExport(
            accountDID: "did:plc:alice",
            teamSpaceURI: "at://did:plc:team/space/main",
            itemIDs: [UUID()],
            destinationDirectoryPath: root.path,
            versionID: nil
        )
        let restoredTeamRecord = TransferJobRecord(
            kind: .blobDownload,
            title: "Exporting Team Report.pdf",
            state: .failed,
            requiredAccountDIDs: ["did:plc:alice"],
            retryDescriptor: teamDescriptor
        )
        let store = TransferStore(fileURL: fileURL)
        try store.save([restoredTeamRecord])

        let queue = TransferQueue(store: store)
        queue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)

        #expect(!queue.canRetry(jobID: restoredTeamRecord.id))
        #expect(queue.retryableCount == 0)
        queue.retry(jobID: restoredTeamRecord.id)
        #expect(queue.job(id: restoredTeamRecord.id)?.state == .failed)

        // In-memory retry remains available when the original operation closure is still present.
        let counter = AttemptCounter()
        let inMemoryID = queue.enqueueAndRun(
            kind: .blobDownload,
            title: "Exporting Team Spec.pdf",
            requiredAccountDIDs: ["did:plc:alice"],
            allowRetry: true,
            retryDescriptor: teamDescriptor,
            retryPolicy: .none
        ) { _ in
            let attempt = await counter.increment()
            if attempt == 1 {
                throw TransferTestError.transientFailure
            }
            return nil
        }
        await queue.waitForJob(id: inMemoryID)

        #expect(queue.job(id: inMemoryID)?.state == .failed)
        #expect(queue.canRetry(jobID: inMemoryID))
        #expect(!queue.canRetry(jobID: restoredTeamRecord.id))
        #expect(queue.retryableCount == 1)

        queue.retryAllRetryable()
        await queue.waitForJob(id: inMemoryID)

        #expect(queue.job(id: inMemoryID)?.state == .completed)
        #expect(queue.job(id: restoredTeamRecord.id)?.state == .failed)
    }

    @Test("Finder comparisons are non-replayable on both manual retry and relaunch when no review surface exists")
    func finderComparisonIsNotReplayableOnManualRetryOrRelaunch() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-finder-compare")
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "TransferQueueTests.finderCompare.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = DriveLibrary(root: root.appendingPathComponent("library", isDirectory: true))
        let accountStore = AccountStore(userDefaults: defaults)

        let sourceFile = root.appendingPathComponent("Draft.txt")
        try Data("draft".utf8).write(to: sourceFile)

        // Relaunch: persisted driveFinderCompare record must not be replayable or falsely completed.
        let compareDescriptor: TransferRetryDescriptor = .driveFinderCompare(
            accountDID: nil,
            teamSpaceURI: nil,
            sourcePaths: [sourceFile.path],
            folderID: nil
        )
        let persistedCompare = TransferJobRecord(
            kind: .custom,
            title: "Comparing Finder files",
            state: .failed,
            retryDescriptor: compareDescriptor
        )
        let store = TransferStore(fileURL: fileURL)
        try store.save([persistedCompare])

        let queue = TransferQueue(store: store)
        queue.registerDriveDescriptorReplayer(library: library, accountStore: accountStore)

        #expect(DriveTransferReplayer.operation(for: compareDescriptor, library: library, accountStore: accountStore) == nil)
        #expect(!queue.canRetry(jobID: persistedCompare.id))
        #expect(queue.retryableCount == 0)
        queue.retry(jobID: persistedCompare.id)
        #expect(queue.job(id: persistedCompare.id)?.state == .failed)

        // Manual retry: DriveBrowser.compareFinderFiles uses allowRetry: false so no stale closure replays.
        var startedJobID: UUID?
        do {
            _ = try await queue.driveOperation(
                "Comparing Finder files",
                allowRetry: false,
                onStart: { startedJobID = $0 }
            ) { _ -> Int in
                throw TransferTestError.transientFailure
            }
            Issue.record("Expected comparison operation to fail")
        } catch {
            // Expected failure.
        }
        let manualJobID = try #require(startedJobID)
        #expect(queue.job(id: manualJobID)?.state == .failed)
        #expect(queue.job(id: manualJobID)?.retryDescriptor == nil)
        #expect(!queue.canRetry(jobID: manualJobID))
        #expect(queue.retryableCount == 0)
        queue.retry(jobID: manualJobID)
        #expect(queue.job(id: manualJobID)?.state == .failed)
    }

    @Test("markAccountsUnavailable before initial restore clears persisted descriptors, preserves unaffected jobs, and keeps cancellation fence")
    func markAccountsUnavailableBeforeInitialRestoreClearsPersistedDescriptors() async throws {
        let (root, fileURL) = try Self.makeTempStoreURL(prefix: "transfer-queue-remove-before-restore")
        defer { try? FileManager.default.removeItem(at: root) }

        let aliceDescriptor: TransferRetryDescriptor = .driveOfflineSync(
            accountDID: "did:plc:alice",
            teamSpaceURI: nil,
            enable: false,
            preserve: false
        )
        let bobDescriptor: TransferRetryDescriptor = .driveOfflineSync(
            accountDID: "did:plc:bob",
            teamSpaceURI: nil,
            enable: false,
            preserve: false
        )
        let aliceFailed = TransferJobRecord(
            kind: .custom,
            title: "Syncing Alice Drive",
            state: .failed,
            requiredAccountDIDs: ["did:plc:alice"],
            retryDescriptor: aliceDescriptor
        )
        let bobFailed = TransferJobRecord(
            kind: .custom,
            title: "Syncing Bob Drive",
            state: .failed,
            requiredAccountDIDs: ["did:plc:bob"],
            retryDescriptor: bobDescriptor
        )
        let store = TransferStore(fileURL: fileURL)
        try store.save([aliceFailed, bobFailed])

        let queue = TransferQueue(store: store, restoreOnInit: false)
        queue.registerDescriptorReplayer { _ in { _ in nil } }

        // Enqueue an active Alice job before initial restore to verify the synchronous cancellation fence.
        let aliceStarted = AsyncSignal()
        let aliceCancelObserved = AsyncSignal()
        let aliceRelease = AsyncSignal()
        let aliceActiveID = queue.enqueueAndRun(
            kind: .custom,
            title: "Active Alice Upload",
            requiredAccountDIDs: ["did:plc:alice"],
            allowRetry: true,
            retryDescriptor: aliceDescriptor
        ) { _ in
            await aliceStarted.signal()
            await withTaskCancellationHandler {
                await aliceRelease.wait()
            } onCancel: {
                Task { await aliceCancelObserved.signal() }
            }
            return nil
        }
        await aliceStarted.wait()

        let parkingFinished = BoolBox()
        let parkingTask = Task { @MainActor in
            let receipt = await queue.markAccountsUnavailable(["did:plc:alice"])
            await parkingFinished.set(true)
            return receipt
        }

        await aliceCancelObserved.wait()
        #expect(await parkingFinished.get() == false)
        #expect(queue.job(id: aliceActiveID)?.state == .interrupted)

        await aliceRelease.signal()
        let receipt = await parkingTask.value
        #expect(receipt.parkedJobIDs == [aliceActiveID])

        // Re-running restore and flushPersistence must keep Alice's descriptor cleared and Bob's intact.
        await queue.restore()
        await queue.flushPersistence()

        #expect(queue.job(id: aliceFailed.id)?.retryDescriptor == nil)
        #expect(!queue.canRetry(jobID: aliceFailed.id))
        #expect(queue.job(id: bobFailed.id)?.retryDescriptor == bobDescriptor)
        #expect(queue.canRetry(jobID: bobFailed.id))

        let persisted = try TransferStore(fileURL: fileURL).load(normalizeInFlight: false)
        let persistedAliceFailed = try #require(persisted.first { $0.id == aliceFailed.id })
        let persistedBobFailed = try #require(persisted.first { $0.id == bobFailed.id })
        let persistedAliceActive = try #require(persisted.first { $0.id == aliceActiveID })
        #expect(persistedAliceFailed.retryDescriptor == nil)
        #expect(persistedBobFailed.retryDescriptor == bobDescriptor)
        #expect(persistedAliceActive.state == .interrupted)
        #expect(persistedAliceActive.retryDescriptor == nil)
    }
}

private final class TransferStoreIOProbe: Sendable {
    struct Snapshot: Sendable {
        var readCount = 0
        var writeCount = 0
        var readOnMainThread = false
        var writeOnMainThread = false
    }

    private let state = Mutex(Snapshot())

    func recordRead(onMainThread: Bool) {
        state.withLock {
            $0.readCount += 1
            if onMainThread {
                $0.readOnMainThread = true
            }
        }
    }

    func recordWrite(onMainThread: Bool) {
        state.withLock {
            $0.writeCount += 1
            if onMainThread {
                $0.writeOnMainThread = true
            }
        }
    }

    var snapshot: Snapshot {
        state.withLock { $0 }
    }
}
