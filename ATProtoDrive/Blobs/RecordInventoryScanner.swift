import Foundation
import Petrel

public struct RecordInventoryScanReceipt: Equatable, Sendable {
    public let scope: RepositoryScope
    public let collectionsScanned: Int
    public let recordsScanned: Int
    public let referencesFound: Int

    public init(scope: RepositoryScope, collectionsScanned: Int, recordsScanned: Int, referencesFound: Int) {
        self.scope = scope
        self.collectionsScanned = collectionsScanned
        self.recordsScanned = recordsScanned
        self.referencesFound = referencesFound
    }
}

public struct PublicRecordInventoryScanner: Sendable {
    public static let defaultMaxConcurrentCollections = 4
    public static let defaultProgressInterval: Duration = .milliseconds(50)

    private let service: any PublicRepositoryServing
    private let maxConcurrentCollections: Int
    private let progressInterval: Duration

    public init(
        service: any PublicRepositoryServing,
        maxConcurrentCollections: Int = PublicRecordInventoryScanner.defaultMaxConcurrentCollections,
        progressInterval: Duration = PublicRecordInventoryScanner.defaultProgressInterval
    ) {
        self.service = service
        self.maxConcurrentCollections = max(1, maxConcurrentCollections)
        self.progressInterval = progressInterval
    }

    public func scan(
        repository: ResolvedRepository,
        index: BlobReferenceIndex,
        progress: @escaping @Sendable (BlobReferenceScanProgress) async -> Void
    ) async throws -> RecordInventoryScanReceipt {
        try Task.checkCancellation()
        let description = try await service.describe(repository)
        guard description.repository.did == repository.did else {
            throw BrowserFailure.identityMismatch(expected: repository.did, actual: description.repository.did)
        }
        guard description.repository.pdsURL == repository.pdsURL else {
            throw BrowserFailure.identityMismatch(
                expected: repository.pdsURL.absoluteString,
                actual: description.repository.pdsURL.absoluteString
            )
        }

        let staging = BlobReferenceIndex()
        let tracker = ScanProgressTracker(interval: progressInterval, emit: progress)
        let collections = description.collections

        if !collections.isEmpty {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var nextCollectionIndex = 0
                let initialWorkers = min(maxConcurrentCollections, collections.count)

                for _ in 0..<initialWorkers {
                    let collection = collections[nextCollectionIndex]
                    nextCollectionIndex += 1
                    group.addTask {
                        try await scanCollection(
                            collection,
                            repository: repository,
                            staging: staging,
                            tracker: tracker
                        )
                    }
                }

                while try await group.next() != nil {
                    try Task.checkCancellation()
                    if nextCollectionIndex < collections.count {
                        let collection = collections[nextCollectionIndex]
                        nextCollectionIndex += 1
                        group.addTask {
                            try await scanCollection(
                                collection,
                                repository: repository,
                                staging: staging,
                                tracker: tracker
                            )
                        }
                    }
                }
            }
        }

        try Task.checkCancellation()
        let totals = await tracker.finish()
        try Task.checkCancellation()
        let staged = await staging.references(in: repository.scope)
        try Task.checkCancellation()
        try await index.replace(scope: repository.scope, with: staged)
        return .init(
            scope: repository.scope,
            collectionsScanned: totals.collectionsScanned,
            recordsScanned: totals.recordsScanned,
            referencesFound: totals.referencesFound
        )
    }

    private func scanCollection(
        _ collection: String,
        repository: ResolvedRepository,
        staging: BlobReferenceIndex,
        tracker: ScanProgressTracker
    ) async throws {
        var cursor: String?
        var consumed = Set<String>()
        repeat {
            try Task.checkCancellation()
            if let cursor, !consumed.insert(cursor).inserted {
                throw BrowserFailure.transport("Record pagination cursor cycle in \(collection)")
            }
            let page = try await service.listDecodedRecords(
                in: repository, collection: collection, cursor: cursor, limit: 100, reverse: false
            )
            var pageBatch: [(record: RecordLocator, occurrences: [BlobReferenceOccurrence])] = []
            pageBatch.reserveCapacity(page.records.count)
            var pageReferences = 0

            for row in page.records {
                try Task.checkCancellation()
                guard row.collection == collection else {
                    throw BrowserFailure.identityMismatch(expected: collection, actual: row.collection)
                }
                guard row.uri.hasPrefix("at://\(repository.did)/\(collection)/") else {
                    throw BrowserFailure.identityMismatch(
                        expected: "at://\(repository.did)/\(collection)/…",
                        actual: row.uri
                    )
                }
                if case .publicRepository(let did) = row.origin, did != repository.did {
                    throw BrowserFailure.identityMismatch(expected: repository.did, actual: did)
                }
                let record = RecordLocator(
                    scope: repository.scope, uri: row.uri, collection: row.collection,
                    rkey: row.rkey, cid: row.cid
                )
                let occurrences = try BlobReferenceScanner.scan(value: row.value, record: record)
                pageBatch.append((record: record, occurrences: occurrences))
                pageReferences += occurrences.count
            }

            if !pageBatch.isEmpty {
                await staging.replaceReferences(batch: pageBatch)
            }
            cursor = page.cursor
            if !pageBatch.isEmpty || cursor == nil {
                await tracker.advance(
                    collectionsDelta: cursor == nil ? 1 : 0,
                    recordsDelta: pageBatch.count,
                    referencesDelta: pageReferences
                )
            }
        } while cursor != nil
    }
}

private actor ScanProgressTracker {
    private var collectionsScanned = 0
    private var recordsScanned = 0
    private var referencesFound = 0
    private var lastEmitted: ContinuousClock.Instant?
    private var lastEmittedProgress = BlobReferenceScanProgress()
    private var isEmitting = false
    private var pendingEmit: BlobReferenceScanProgress?
    private let clock = ContinuousClock()
    private let interval: Duration
    private let emit: @Sendable (BlobReferenceScanProgress) async -> Void

    init(
        interval: Duration,
        emit: @escaping @Sendable (BlobReferenceScanProgress) async -> Void
    ) {
        self.interval = interval
        self.emit = emit
    }

    func advance(
        collectionsDelta: Int = 0,
        recordsDelta: Int = 0,
        referencesDelta: Int = 0
    ) async {
        collectionsScanned += collectionsDelta
        recordsScanned += recordsDelta
        referencesFound += referencesDelta
        let current = BlobReferenceScanProgress(
            collectionsScanned: collectionsScanned,
            recordsScanned: recordsScanned,
            referencesFound: referencesFound
        )
        let now = clock.now
        if let lastEmitted, lastEmitted.duration(to: now) < interval {
            return
        }
        guard current != lastEmittedProgress else { return }
        await drainEmit(current)
    }

    func finish() async -> (collectionsScanned: Int, recordsScanned: Int, referencesFound: Int) {
        let current = BlobReferenceScanProgress(
            collectionsScanned: collectionsScanned,
            recordsScanned: recordsScanned,
            referencesFound: referencesFound
        )
        if current != lastEmittedProgress {
            await drainEmit(current)
        }
        return (collectionsScanned, recordsScanned, referencesFound)
    }

    private func drainEmit(_ next: BlobReferenceScanProgress) async {
        if isEmitting {
            pendingEmit = next
            return
        }
        isEmitting = true
        defer { isEmitting = false }
        var candidate: BlobReferenceScanProgress? = next
        while let value = candidate {
            pendingEmit = nil
            guard !Task.isCancelled else { return }
            lastEmitted = clock.now
            lastEmittedProgress = value
            await emit(value)
            candidate = pendingEmit
        }
    }
}
