import AppKit
import Foundation
import Testing
@testable import ATProtoDrive

actor NeverCompletingPublicRepositoryService: PublicRepositoryServing {
    func resolve(target: RepositoryTarget) async throws -> ResolvedRepository {
        try await Task.sleep(for: .seconds(60))
        throw BrowserFailure.unsupported("Unexpected fixture operation")
    }

    func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        throw BrowserFailure.unsupported("Unexpected fixture operation")
    }

    func listRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryRecordPage {
        throw BrowserFailure.unsupported("Unexpected fixture operation")
    }

    func getRecord(
        in repository: ResolvedRepository,
        collection: String,
        rkey: String,
        cid: String?
    ) async throws -> RecordRow {
        throw BrowserFailure.unsupported("Unexpected fixture operation")
    }
}

@MainActor
final class BrowserFixtureScene {
    let session = BrowserSession()
    let repositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    private(set) var readiness: FixtureReadiness = .idle

    init(service: any PublicRepositoryServing, recents: RecentRepositoryStore) {
        repositoryStore = PublicRepositoryStore(service: service)
        recentRepositoryStore = recents
    }

    func bootstrap(timeout: Duration) async throws {
        readiness = .loading
        do {
            try await PublicBrowserFixture.bootstrap(
                session: session,
                repositoryStore: repositoryStore,
                recentRepositoryStore: recentRepositoryStore,
                timeout: timeout
            )
            readiness = .ready
        } catch is CancellationError {
            readiness = .idle
            throw CancellationError()
        } catch {
            let failure = BrowserFailure.normalize(error)
            readiness = .failed(failure)
            throw failure
        }
    }
}

@Suite("Public browser fixture")
struct PublicBrowserFixtureTests {
    // Positive fixture tests share @MainActor with hundreds of concurrent tests in the full suite,
    // so give them a realistic bounded test-only deadline while leaving the app's 2s default intact.
    private static let positiveBootstrapTimeout: Duration = .seconds(15)

    @MainActor
    @Test("Offline sample bytes, media types and hashes agree with the public records")
    func localPublicFiles() async throws {
        let store = PublicRepositoryStore(
            service: FixturePublicRepositoryService(), blobService: FixturePublicBlobService()
        )
        try await PublicBrowserFixture.bootstrap(
            session: BrowserSession(), repositoryStore: store,
            recentRepositoryStore: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence()),
            showPublicFiles: true,
            timeout: Self.positiveBootstrapTimeout
        )
        let inventory = try #require(store.blobStore())
        let service = PublicBrowserFixture.payloadService
        let blobs = inventory.snapshot.blobs
        #expect(Set(blobs.compactMap(\.mimeType)) == ["image/jpeg", "application/pdf", "video/mp4"])
        for blob in blobs {
            let result = try await service.fetchVerifiedBlob(blob.locator)
            #expect(result.contentType == blob.mimeType)
            #expect(result.data.count == blob.declaredSize)
            #expect(result.verification.state == .hashVerified(sha256: result.verification.sha256Hex))
            if blob.mimeType == "image/jpeg" {
                #expect(NSImage(data: result.data)?.isValid == true)
            }
        }
    }

    @Test("A sample content ID on a different repository cannot load local bytes")
    func sampleIsScopedToFixture() async throws {
        let url = try #require(URL(string: "https://other.invalid"))
        let locator = BlobLocator(
            scope: .publicRepository(did: PublicBrowserFixture.did, pdsURL: url),
            cid: PublicBrowserFixture.blobCIDs[0]
        )
        await #expect(throws: BlobPayloadError.transportError("This file is outside the offline sample.")) {
            _ = try await PublicBrowserFixture.payloadService.fetchVerifiedBlob(locator)
        }
    }

    @MainActor
    @Test("The Public Files sample can follow a reference and return to its selected JPEG")
    func publicFilesReturn() async throws {
        let store = PublicRepositoryStore(
            service: FixturePublicRepositoryService(), blobService: FixturePublicBlobService()
        )
        let session = BrowserSession()
        try await PublicBrowserFixture.bootstrap(
            session: session, repositoryStore: store,
            recentRepositoryStore: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence()),
            showPublicFiles: true,
            timeout: Self.positiveBootstrapTimeout
        )
        let files = try #require(store.blobStore())
        let photo = try #require(files.snapshot.blobs.first { $0.mimeType == "image/jpeg" })
        #expect(files.snapshot.blobs.count == 3)
        #expect(files.references(to: photo.locator).map { $0.record.rkey }.sorted() == ["first", "third"])
        #expect(session.isInspectorPresented)
        #expect(session.primarySelection == .blob(photo.locator))
        #expect(session.publicFileSearch == "mime:image/jpeg")
        await PublicRepositoryOpenCoordinator.openCollection("app.bsky.feed.post", store: store, session: session)
        #expect(session.path?.repositoryDestination == .records)
        #expect(session.searchQuery == SearchQuery())
        session.goBack()
        #expect(session.path?.repositoryDestination == .files)
        #expect(session.publicFileSearch == "mime:image/jpeg")
        #expect(session.restorePublicFileSelection(from: files) != nil)
        #expect(session.primarySelection == .blob(photo.locator))
    }

    @MainActor
    @Test("one app-scoped fixture service drives isolated, bounded scene state")
    func fixtureTraversal() async throws {
        let service = FixturePublicRepositoryService()
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let first = BrowserFixtureScene(service: service, recents: recents)
        let second = BrowserFixtureScene(service: service, recents: recents)
        try await first.bootstrap(timeout: Self.positiveBootstrapTimeout)
        #expect(PublicBrowserFixture.accounts.isEmpty)
        #expect(first.readiness == .ready)
        #expect(second.readiness == .idle)
        #expect(second.repositoryStore.target == nil)
        #expect(recents.entries.map(\.did) == [PublicBrowserFixture.did])
        let description = try #require(first.repositoryStore.state.snapshot)
        #expect(description.collections == ["app.bsky.feed.post", "com.example.drive.file"])
        let records = try #require(first.repositoryStore.recordStore(for: "app.bsky.feed.post"))
        while records.canLoadMore { await records.loadNextPage() }
        #expect(records.rows.map(\.rkey) == ["first", "second", "third"])
        #expect(first.session.primarySelection?.stableID.contains(description.repository.scope.stableID) == true)
    }

    @MainActor
    @Test("A record search stays on the same query as more pages arrive")
    func searchLaterPage() async throws {
        let service = FixturePublicRepositoryService(fullFirstPage: true)
        let repository = try await service.resolve(target: .publicIdentifier("fixture.test"))
        let store = PublicRecordStore(service: service, repository: repository, collection: "app.bsky.feed.post")
        let query = SearchQuery(text: "third", tokens: [.kind("record")])
        func results() -> PublicRecordSurfaceState {
            PublicRecordPresentation.surface(rows: store.rows, repository: repository, query: query)
        }

        await store.loadFirstPage()
        #expect(store.rows.count == 100)
        #expect(results() == .noMatches)
        #expect(RecordPageStatus(store) == .more)
        await store.loadNextPage()
        guard case .rows(let matches) = results() else {
            Issue.record("Expected a match on the second page")
            return
        }
        #expect(matches.map(\.record.rkey) == ["third"])
        #expect(RecordPageStatus(store) == .more)
        await store.loadNextPage()
        #expect(RecordPageStatus(store) == .end)
        #expect(results() == .rows(matches))
    }

    @MainActor
    @Test("fixture bootstrap times out with a visible typed failure")
    func fixtureTimeout() async {
        let service = NeverCompletingPublicRepositoryService()
        let scene = BrowserFixtureScene(
            service: service,
            recents: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        )
        await #expect(throws: BrowserFailure.transport("Fixture readiness timed out")) {
            try await scene.bootstrap(timeout: .milliseconds(20))
        }
        #expect(scene.readiness.isFailure)
    }

    @MainActor
    @Test("cancelled fixture bootstrap resets readiness to idle")
    func fixtureCancellation() async {
        let service = NeverCompletingPublicRepositoryService()
        let scene = BrowserFixtureScene(
            service: service,
            recents: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        )
        let task = Task { @MainActor in
            try await scene.bootstrap(timeout: .seconds(10))
        }
        task.cancel()
        _ = try? await task.value
        #expect(scene.readiness == .idle)
    }

    @MainActor
    @Test("cancelled open leaves repository store in pre-request state")
    func cancelledOpenLeavesStateUntouched() async {
        let service = NeverCompletingPublicRepositoryService()
        let store = PublicRepositoryStore(service: service)
        if case .idle = store.state {
            #expect(true)
        } else {
            Issue.record("Expected store state to be idle initially")
        }
        let task = Task { @MainActor in
            await store.open(target: .publicIdentifier("fixture.test"))
        }
        task.cancel()
        await task.value
        if case .idle = store.state {
            #expect(true)
        } else {
            Issue.record("Expected store state to remain idle after cancelled open")
        }
    }
}
