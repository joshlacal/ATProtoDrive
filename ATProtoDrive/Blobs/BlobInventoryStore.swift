import Foundation
import Observation

public struct BlobInventorySnapshot: Equatable, Sendable {
    public let blobs: [BlobDescriptor]
    public let nextCursor: String?
    public let blobEnumerationComplete: Bool
    public let referenceScanComplete: Bool

    public var isComplete: Bool { blobEnumerationComplete && referenceScanComplete }

    public init(
        blobs: [BlobDescriptor] = [],
        nextCursor: String? = nil,
        blobEnumerationComplete: Bool = false,
        referenceScanComplete: Bool = false
    ) {
        self.blobs = blobs
        self.nextCursor = nextCursor
        self.blobEnumerationComplete = blobEnumerationComplete
        self.referenceScanComplete = referenceScanComplete
    }
}

@MainActor @Observable
public final class BlobInventoryStore {
    public let repository: ResolvedRepository
    public private(set) var snapshot = BlobInventorySnapshot()
    public private(set) var loadState: LoadState<BlobInventorySnapshot> = .idle
    public private(set) var isLoadingPage = false
    public private(set) var appendFailure: BrowserFailure?
    public private(set) var referenceFailure: BrowserFailure?
    public private(set) var isScanningReferences = false
    public private(set) var referenceProgress = BlobReferenceScanProgress()

    public var canLoadMore: Bool {
        snapshot.nextCursor != nil && appendFailure == nil && !isLoadingPage && !loadState.isRefreshFailure
    }
    public var canRetryPage: Bool {
        retryCursor != nil && appendFailure != nil && !isLoadingPage && !loadState.isRefreshFailure
    }

    private let blobService: any PublicBlobServing
    private let recordService: any PublicRepositoryServing
    private let index = BlobReferenceIndex()
    private let pageLimit: Int
    private let maxConcurrentCollections: Int
    private let referenceProgressInterval: Duration
    private var completedCursors = Set<String>()
    private var retryCursor: String?
    private var generation = 0
    private var scanGeneration = 0
    @ObservationIgnored private var referenceTask: Task<Void, Never>?
    private var checks: [BlobLocator: (state: BlobVerificationState, size: Int64?)] = [:]
    private var referenceCache: [BlobLocator: [BlobReferenceOccurrence]] = [:]

    public init(
        repository: ResolvedRepository,
        blobService: any PublicBlobServing,
        recordService: any PublicRepositoryServing,
        pageLimit: Int = 1_000,
        maxConcurrentCollections: Int = PublicRecordInventoryScanner.defaultMaxConcurrentCollections,
        referenceProgressInterval: Duration = PublicRecordInventoryScanner.defaultProgressInterval
    ) {
        precondition((1 ... 1_000).contains(pageLimit))
        self.repository = repository
        self.blobService = blobService
        self.recordService = recordService
        self.pageLimit = pageLimit
        self.maxConcurrentCollections = max(1, maxConcurrentCollections)
        self.referenceProgressInterval = referenceProgressInterval
    }

    public func reload() async {
        cancelReferenceScan()
        generation &+= 1
        let requestGeneration = generation
        let preRequestLoadState = loadState
        let previousForLoadState = preRequestLoadState.snapshot
        isLoadingPage = true
        loadState = .loading(previous: previousForLoadState)
        defer { if generation == requestGeneration { isLoadingPage = false } }
        do {
            let page = try await blobService.listBlobs(in: repository, cursor: nil, limit: pageLimit)
            guard generation == requestGeneration else { return }
            completedCursors.removeAll()
            appendFailure = nil
            retryCursor = nil
            publish(page: page, replacing: true, requestedCursor: nil)
        } catch is CancellationError {
            guard generation == requestGeneration else { return }
            loadState = preRequestLoadState
            if previousForLoadState != nil { republishSnapshot() }
        } catch {
            guard generation == requestGeneration else { return }
            loadState = .failed(previous: loadState.snapshot, failure: .normalize(error))
        }
    }

    public func loadMore() async {
        guard canLoadMore, let cursor = snapshot.nextCursor else { return }
        await requestPage(cursor: cursor)
    }

    public func retryPage() async {
        guard canRetryPage, let cursor = retryCursor else { return }
        await requestPage(cursor: cursor)
    }

    private func requestPage(cursor: String) async {
        let requestGeneration = generation
        isLoadingPage = true
        defer { if generation == requestGeneration { isLoadingPage = false } }
        do {
            let page = try await blobService.listBlobs(in: repository, cursor: cursor, limit: pageLimit)
            guard generation == requestGeneration else { return }
            appendFailure = nil
            retryCursor = nil
            publish(page: page, replacing: false, requestedCursor: cursor)
        } catch is CancellationError {
            return
        } catch {
            guard generation == requestGeneration else { return }
            appendFailure = .normalize(error)
            retryCursor = cursor
        }
    }

    public func scanReferences() async {
        guard !isScanningReferences else { return }
        referenceTask?.cancel()
        scanGeneration &+= 1
        let requestScanGeneration = scanGeneration
        let requestGeneration = generation
        isScanningReferences = true
        referenceFailure = nil
        referenceProgress = .init()
        let scanner = PublicRecordInventoryScanner(
            service: recordService,
            maxConcurrentCollections: maxConcurrentCollections,
            progressInterval: referenceProgressInterval
        )
        let task = Task { [repository, index] in
            do {
                _ = try await scanner.scan(repository: repository, index: index) { progress in
                    await MainActor.run {
                        guard self.generation == requestGeneration,
                              self.scanGeneration == requestScanGeneration,
                              !Task.isCancelled else { return }
                        if self.referenceProgress != progress {
                            self.referenceProgress = progress
                        }
                    }
                }
                let occurrences = await index.references(in: repository.scope)
                await MainActor.run {
                    guard self.generation == requestGeneration,
                          self.scanGeneration == requestScanGeneration,
                          !Task.isCancelled else { return }
                    self.finishReferenceScan(occurrences)
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.generation == requestGeneration,
                          self.scanGeneration == requestScanGeneration else { return }
                    self.isScanningReferences = false
                }
            } catch {
                await MainActor.run {
                    guard self.generation == requestGeneration,
                          self.scanGeneration == requestScanGeneration else { return }
                    self.referenceFailure = .normalize(error)
                    self.isScanningReferences = false
                }
            }
        }
        referenceTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if generation == requestGeneration && scanGeneration == requestScanGeneration {
            referenceTask = nil
        }
    }

    public func cancelReferenceScan() {
        scanGeneration &+= 1
        referenceTask?.cancel()
        referenceTask = nil
        isScanningReferences = false
    }

    public func references(to locator: BlobLocator) -> [BlobReferenceOccurrence] {
        referenceCache[locator] ?? []
    }

    public func blob(for locator: BlobLocator) -> BlobDescriptor? {
        snapshot.blobs.first { $0.locator == locator }
    }

    func verifiedSize(for locator: BlobLocator) -> Int64? {
        checks[locator]?.size
    }

    // Only a typed payload result or an explicit digest mismatch changes this
    // window's inventory. A queued job's status and byte count are insufficient.
    fileprivate func recordVerification(
        _ outcome: Result<BlobVerificationResult, BlobPayloadError>, for locator: BlobLocator
    ) {
        guard !Task.isCancelled, locator.scope == repository.scope else { return }
        // The action is bound to its original inventory and full locator. A refresh
        // can unload that page even before the first verification completes.
        let state: BlobVerificationState
        switch outcome {
        case .success(let result) where result.cid == locator.cid:
            state = result.state
            checks[locator] = (state, result.byteCount)
        case .failure(let error):
            guard case .cidDigestMismatch(let cid, _, _) = error, cid == locator.cid else { return }
            state = .failed(reason: error.localizedDescription)
            checks[locator] = (state, nil)
        default:
            return
        }
        guard let index = snapshot.blobs.firstIndex(where: { $0.locator == locator }) else { return }
        let old = snapshot.blobs[index]
        guard old.verification != state else { return }
        var blobs = snapshot.blobs
        blobs[index] = BlobDescriptor(
            locator: locator, mimeType: old.mimeType, declaredSize: old.declaredSize,
            referenceCount: old.referenceCount, referenceIndexComplete: old.referenceIndexComplete,
            availability: old.availability, verification: state
        )
        snapshot = .init(
            blobs: blobs, nextCursor: snapshot.nextCursor,
            blobEnumerationComplete: snapshot.blobEnumerationComplete,
            referenceScanComplete: snapshot.referenceScanComplete
        )
        republishSnapshot()
    }

    private func publish(page: BlobCIDPage, replacing: Bool, requestedCursor: String?) {
        if let requestedCursor { completedCursors.insert(requestedCursor) }
        var descriptors = replacing ? [] : snapshot.blobs
        let priorByLocator = Dictionary(uniqueKeysWithValues: snapshot.blobs.map { ($0.locator, $0) })
        let referencesAreCurrent = replacing ? false : snapshot.referenceScanComplete
        var seen = Set(descriptors.map(\.locator))
        for cid in page.cids {
            let locator = BlobLocator(scope: repository.scope, cid: cid)
            guard seen.insert(locator).inserted else { continue }
            let old = priorByLocator[locator]
            let refs = referenceCache[locator] ?? []
            let mimeTypes = Set(refs.compactMap(\.mimeType))
            let sizes = Set(refs.compactMap(\.declaredSize))
            descriptors.append(.init(
                locator: locator,
                mimeType: mimeTypes.count == 1 ? mimeTypes.first : old?.mimeType,
                declaredSize: sizes.count == 1 ? sizes.first : old?.declaredSize,
                referenceCount: refs.count,
                referenceIndexComplete: referencesAreCurrent,
                availability: old?.availability ?? .unknown,
                verification: checks[locator]?.state ?? old?.verification ?? .notVerified
            ))
        }
        let cursorCycle = page.cursor.map { $0 == requestedCursor || completedCursors.contains($0) } ?? false
        let next = cursorCycle ? nil : page.cursor
        if cursorCycle {
            appendFailure = .transport("Blob pagination cursor cycle")
            retryCursor = requestedCursor ?? page.cursor
        }
        snapshot = .init(
            blobs: descriptors, nextCursor: next,
            blobEnumerationComplete: page.cursor == nil,
            referenceScanComplete: referencesAreCurrent
        )
        loadState = .loaded(snapshot)
    }

    private func finishReferenceScan(_ occurrences: [BlobReferenceOccurrence]) {
        referenceCache = Dictionary(grouping: occurrences, by: \.blob)
            .mapValues { $0.sorted { ($0.record.uri, $0.jsonPointer) < ($1.record.uri, $1.jsonPointer) } }
        var byLocator = Dictionary(uniqueKeysWithValues: snapshot.blobs.map { ($0.locator, $0) })
        for (locator, refs) in referenceCache {
            guard let old = byLocator[locator] else { continue }
            let mimeTypes = Set(refs.compactMap(\.mimeType))
            let sizes = Set(refs.compactMap(\.declaredSize))
            byLocator[locator] = .init(
                locator: locator,
                mimeType: mimeTypes.count == 1 ? mimeTypes.first : nil,
                declaredSize: sizes.count == 1 ? sizes.first : nil,
                referenceCount: refs.count,
                referenceIndexComplete: true,
                availability: old.availability,
                verification: old.verification
            )
        }
        for locator in Array(byLocator.keys) where referenceCache[locator] == nil {
            guard let old = byLocator[locator] else { continue }
            byLocator[locator] = .init(
                locator: locator, mimeType: nil, declaredSize: nil,
                referenceCount: 0, referenceIndexComplete: true,
                availability: old.availability, verification: old.verification
            )
        }
        snapshot = .init(
            blobs: byLocator.values.sorted { $0.locator.cid < $1.locator.cid },
            nextCursor: snapshot.nextCursor,
            blobEnumerationComplete: snapshot.blobEnumerationComplete,
            referenceScanComplete: true
        )
        republishSnapshot()
        isScanningReferences = false
        referenceFailure = nil
    }

    private func republishSnapshot() {
        switch loadState {
        case .failed(_, let failure):
            loadState = .failed(previous: snapshot, failure: failure)
        case .loading:
            loadState = .loading(previous: snapshot)
        case .idle, .loaded:
            loadState = .loaded(snapshot)
        }
    }
}

// Activity can retry a transfer after its window closes. Keep the original
// inventory weakly bound to this action, independent of the current selection.
struct BlobFileActions: Sendable {
    let service: BlobPayloadService
    weak var inventory: BlobInventoryStore?

    func materializePreview(
        for locator: BlobLocator, mimeType: String?, onProgress: TransferProgressHandler? = nil
    ) async throws -> BlobPreviewResult {
        try await track(locator) {
            let result = try await service.materializePreview(for: locator, mimeType: mimeType, onProgress: onProgress)
            return (result, result.verification)
        }
    }

    func verifiedPayload(_ locator: BlobLocator, onProgress: TransferProgressHandler?) async throws -> VerifiedBlobPayload {
        try await track(locator) {
            let payload = try await service.fetchVerifiedBlob(locator, onProgress: onProgress)
            return (payload, payload.verification)
        }
    }

    /// The Save panel approved one write. A later retry needs a new choice, and
    /// the selected path may refer to an older file until this write succeeds.
    @MainActor @discardableResult
    func enqueueDownload(
        _ locator: BlobLocator, title: String, to destination: URL, in queue: TransferQueue,
        onVerified: (@Sendable (BlobVerificationResult) async -> Void)? = nil
    ) -> UUID {
        queue.enqueuePublicFile(title: title, subtitle: locator.cid) { publication, report in
            let result = try await downloadBlob(locator, to: destination, publication: publication, onProgress: report)
            await onVerified?(result.verification)
            return result.destinationURL
        }
    }

    func downloadBlob(
        _ locator: BlobLocator, to destination: URL,
        publication: PublicFilePublication? = nil, onProgress: TransferProgressHandler? = nil
    ) async throws -> BlobDownloadResult {
        try await track(locator) {
            let result = try await service.downloadBlob(
                locator, to: destination, publication: publication, onProgress: onProgress
            )
            return (result, result.verification)
        }
    }

    private func track<Value: Sendable>(
        _ locator: BlobLocator, operation: () async throws -> (Value, BlobVerificationResult)
    ) async throws -> Value {
        do {
            let (result, verification) = try await operation()
            await inventory?.recordVerification(.success(verification), for: locator)
            return result
        } catch let error as BlobPayloadError {
            await inventory?.recordVerification(.failure(error), for: locator)
            throw error
        }
    }
}

private extension LoadState {
    var isRefreshFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
