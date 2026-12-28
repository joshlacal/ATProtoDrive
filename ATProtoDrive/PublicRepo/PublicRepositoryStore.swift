import Foundation
import Observation

@MainActor @Observable
public final class PublicRepositoryStore {
    private enum LoadOutcome: Sendable {
        case success(RepositoryDescription)
        case failure(BrowserFailure)
        case cancelled
    }

    public private(set) var state: LoadState<RepositoryDescription> = .idle
    public private(set) var target: RepositoryTarget?
    public var cachedCollectionCount: Int { recordStores.count }
    public var repositoryService: any PublicRepositoryServing { service }

    private let service: any PublicRepositoryServing
    private let blobService: any PublicBlobServing
    private var blobStores: [RepositoryScope: BlobInventoryStore] = [:]
    private var recordStores: [String: PublicRecordStore] = [:]
    private var generation: UInt64 = 0
    private var activeLoad: Task<LoadOutcome, Never>?

    public init(service: any PublicRepositoryServing, blobService: any PublicBlobServing = PublicBlobService()) {
        self.service = service
        self.blobService = blobService
    }

    public func open(target newTarget: RepositoryTarget) async {
        let changed = target != newTarget
        if changed {
            for store in blobStores.values { store.cancelReferenceScan() }
            blobStores.removeAll()
            target = newTarget
            recordStores.removeAll()
            state = .idle
        }
        await load(target: newTarget, preserveSnapshot: !changed)
    }

    public func refresh() async {
        guard let target else { return }
        await load(target: target, preserveSnapshot: true)
    }

    private func load(target requestedTarget: RepositoryTarget, preserveSnapshot: Bool) async {
        let preRequestState = state
        generation &+= 1
        let requestGeneration = generation
        activeLoad?.cancel()
        let previous = preserveSnapshot ? state.snapshot : nil
        state = .loading(previous: previous)
        let service = self.service
        let task = Task<LoadOutcome, Never> {
            do {
                let resolved = try await service.resolve(target: requestedTarget)
                return .success(try await service.describe(resolved))
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .failure(BrowserFailure.normalize(error))
            }
        }
        activeLoad = task
        let outcome = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard generation == requestGeneration, target == requestedTarget else { return }
        switch outcome {
        case .success(let description): state = .loaded(description)
        case .failure(let failure): state = .failed(previous: previous, failure: failure)
        case .cancelled: state = preRequestState
        }
    }

    public func recordStore(for collection: String) -> PublicRecordStore? {
        guard let repository = state.snapshot?.repository else { return nil }
        let key = "\(repository.scope.stableID)|collection|\(collection)"
        if let existing = recordStores[key] { return existing }
        let store = PublicRecordStore(
            service: service,
            repository: repository,
            collection: collection
        )
        recordStores[key] = store
        return store
    }

    public func loadCollection(_ collection: String) async -> PublicRecordStore? {
        guard let store = recordStore(for: collection) else { return nil }
        switch store.state {
        case .idle, .failed:
            await store.loadFirstPage()
        case .loading, .loaded:
            break
        }
        return store
    }

    public func record(for reference: ResourceReference) -> RecordRow? {
        guard case .record(let locator) = reference else { return nil }
        let key = "\(locator.scope.stableID)|collection|\(locator.collection)"
        return recordStores[key]?.rows.first {
            $0.uri == locator.uri && $0.cid == locator.cid
        }
    }

    /// The reference scan covers pages the browser may never have loaded.
    /// Read only the linked version without advancing the collection cursor.
    func referencedRecord(_ locator: RecordLocator) async throws -> RecordRow {
        guard let repository = state.snapshot?.repository,
              repository.scope == locator.scope else { throw CancellationError() }
        if let cached = record(for: .record(locator)) { return cached }

        let requestGeneration = generation
        let row = try await service.getRecord(
            in: repository, collection: locator.collection, rkey: locator.rkey, cid: locator.cid
        )
        try Task.checkCancellation()
        guard generation == requestGeneration,
              state.snapshot?.repository.scope == locator.scope else { throw CancellationError() }
        guard row.uri == locator.uri, row.collection == locator.collection,
              row.rkey == locator.rkey, row.cid == locator.cid else {
            throw BrowserFailure.notFound(resource: locator.uri)
        }
        return row
    }

    /// Resolves a cross-referenced `at://` record URI (same-repo or external public repo)
    /// for inline inspection inside the right-hand inspector stack.
    func referencedRecord(uri: String, cid: String? = nil) async throws -> (row: RecordRow, locator: RecordLocator, repository: ResolvedRepository) {
        guard let parsed = ParsedATURI.parse(uri) else {
            throw BrowserFailure.notFound(resource: uri)
        }

        let targetRepository: ResolvedRepository
        if let current = state.snapshot?.repository,
           current.did == parsed.authority || current.handle == parsed.authority {
            targetRepository = current
        } else {
            targetRepository = try await service.resolve(target: .publicIdentifier(parsed.authority))
        }

        try Task.checkCancellation()
        let row = try await service.getRecord(
            in: targetRepository,
            collection: parsed.collection,
            rkey: parsed.rkey,
            cid: cid?.isEmpty == true ? nil : cid
        )
        try Task.checkCancellation()

        let locator = RecordLocator(
            scope: targetRepository.scope,
            uri: row.uri,
            collection: row.collection,
            rkey: row.rkey,
            cid: row.cid
        )
        return (row, locator, targetRepository)
    }

    public func blobStore(for scope: RepositoryScope? = nil) -> BlobInventoryStore? {
        guard let repository = state.snapshot?.repository,
              scope == nil || scope == repository.scope else { return nil }
        if let existing = blobStores[repository.scope] { return existing }
        let store = BlobInventoryStore(repository: repository, blobService: blobService, recordService: service)
        blobStores[repository.scope] = store
        return store
    }
}
