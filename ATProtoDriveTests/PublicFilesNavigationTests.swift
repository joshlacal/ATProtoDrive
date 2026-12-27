import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Public Files navigation")
@MainActor
struct PublicFilesNavigationTests {
    @Test("live public file enumeration", .enabled(if: ProcessInfo.processInfo.environment["ATPROTODRIVE_LIVE_PUBLIC_SMOKE"] == "1"))
    func livePublicFiles() async throws {
        let service = PublicRepositoryService()
        let resolved = try await service.resolve(target: .publicIdentifier("bsky.app"))
        let description = try await service.describe(resolved)
        let page = try await PublicBlobService().listBlobs(in: description.repository, cursor: nil, limit: 5)
        #expect(!page.cids.isEmpty)
        #expect(page.cids.count <= 5)
        print("LIVE_PUBLIC_FILES did=\(resolved.did) pds=\(resolved.pdsURL) count=\(page.cids.count)")
    }

    @Test("files and records retain their destination in history and clear incompatible selection")
    func typedHistory() throws {
        let session = BrowserSession()
        let scope = RepositoryScope.publicRepository(did: PublicBrowserFixture.did, pdsURL: URL(string: "https://fixture.invalid")!)
        let records = BrowserPath(source: .account(did: PublicBrowserFixture.did, destination: .publicRecords), components: [.repository(scope)])
        let files = BrowserPath(source: .account(did: PublicBrowserFixture.did, destination: .publicBlobs), components: [.repository(scope)], repositoryDestination: .files)
        session.navigate(to: records)
        session.navigate(to: files)
        session.replaceSelection(with: [.blob(.init(scope: scope, cid: PublicBrowserFixture.blobCIDs[0]))])
        session.searchQuery = .init(text: "image")
        session.goBack()
        #expect(session.path == records)
        #expect(session.selectedSource == records.source)
        #expect(session.selectedReferences.isEmpty)
        #expect(session.searchQuery.text.isEmpty)
        session.goForward()
        #expect(session.path == files)
        #expect(session.selectedSource == files.source)
        #expect(try JSONDecoder().decode(BrowserPath.self, from: JSONEncoder().encode(files)) == files)
    }

    @Test("Following an unlisted reference reads the exact version and preserves the loaded page")
    func laterPageReference() async throws {
        let store = PublicRepositoryStore(
            service: FixturePublicRepositoryService(fullFirstPage: true),
            blobService: FixturePublicBlobService()
        )
        await store.open(target: .publicIdentifier("fixture.test"))
        let loaded = await store.loadCollection("app.bsky.feed.post")
        let records = try #require(loaded)
        let firstPage = records.rows
        let cursor = try #require(records.nextCursor)
        let files = try #require(store.blobStore())
        await files.reload()
        await files.scanReferences()
        let jpeg = try #require(files.snapshot.blobs.first { $0.mimeType == "image/jpeg" })
        let hit = try #require(files.references(to: jpeg.locator).first { $0.record.rkey == "third" })
        let link = hit.record
        #expect(store.record(for: .record(link)) == nil)
        let row = try await store.referencedRecord(link)
        #expect(row.uri == link.uri)
        #expect(row.cid == link.cid)
        #expect(records.rows == firstPage)
        #expect(records.nextCursor == cursor)
        #expect(records.completedCursors.isEmpty)

        let outdated = RecordLocator(
            scope: link.scope, uri: link.uri, collection: link.collection,
            rkey: link.rkey, cid: try #require(firstPage.first?.cid)
        )
        await #expect(throws: BrowserFailure.notFound(resource: link.uri)) {
            _ = try await store.referencedRecord(outdated)
        }
        let foreign = RecordLocator(
            scope: ResolvedRepository.secondFixture.scope, uri: link.uri,
            collection: link.collection, rkey: link.rkey, cid: link.cid
        )
        await #expect(throws: CancellationError.self) {
            _ = try await store.referencedRecord(foreign)
        }
    }

    @Test("Opening a cached reference works without another network request")
    func cachedReference() async throws {
        let collection = "app.bsky.feed.post"
        let row = RecordRow.fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/\(collection)/one", collection: collection
        )
        let service = ScriptedPublicRepositoryService(pages: [nil: .init(records: [row], cursor: nil)])
        let store = PublicRepositoryStore(service: service)
        await store.open(target: .publicIdentifier("alice.test"))
        _ = await store.loadCollection(collection)
        await service.fail(with: .offline)
        let locator = RecordLocator(
            scope: ResolvedRepository.fixture.scope, uri: row.uri,
            collection: collection, rkey: row.rkey, cid: row.cid
        )
        let result = try await store.referencedRecord(locator)
        #expect(result == row)
        #expect(await service.requestedCursors == [nil])
    }

    @Test("anonymous files paginate, scan references and return to records without account state")
    func fixtureFiles() async throws {
        let repositoryStore = PublicRepositoryStore(service: FixturePublicRepositoryService(), blobService: FixturePublicBlobService())
        let session = BrowserSession()
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        await PublicRepositoryOpenCoordinator.open(.publicIdentifier("fixture.test"), store: repositoryStore, session: session, recents: recents)
        let repository = try #require(repositoryStore.state.snapshot?.repository)
        let source = try #require(session.selectedSource)
        session.navigate(to: .init(source: source, components: [.repository(repository.scope)], repositoryDestination: .files))
        let files = try #require(repositoryStore.blobStore())
        await files.reload()
        #expect(files.snapshot.blobs.count == 2)
        #expect(!files.snapshot.referenceScanComplete)
        await files.loadMore()
        #expect(files.snapshot.blobs.count == 3)
        await files.scanReferences()
        #expect(files.snapshot.isComplete)
        let jpeg = try #require(files.snapshot.blobs.first { $0.locator.cid == PublicBrowserFixture.blobCIDs[0] })
        #expect(jpeg.mimeType == "image/jpeg")
        #expect(jpeg.referenceCount == 2)
        #expect(jpeg.availability == .unknown)
        #expect(jpeg.verification == .notVerified)
        let reference = try #require(files.references(to: jpeg.locator).first)
        #expect(reference.jsonPointer == "/attachment")
        let search = SearchQueryParser.settingVerification(.notVerified, in: #"mime:"image/jpeg"  jpeg"#)
        session.searchPublicFiles(search)
        let selection = ResourceReference.blob(jpeg.locator)
        session.replaceSelection(with: [selection])
        await PublicRepositoryOpenCoordinator.openCollection(reference.record.collection, store: repositoryStore, session: session)
        #expect(session.selectedReferences.isEmpty)
        #expect(session.searchQuery == SearchQuery())
        #expect(session.path?.repositoryDestination == .records)
        #expect(session.path?.components.last == .collection(scope: repository.scope, collection: reference.record.collection))
        session.goBack()
        #expect(session.path?.repositoryDestination == .files)
        #expect(repositoryStore.blobStore() === files)
        #expect(session.publicFileSearch == search)
        #expect(session.searchQuery == SearchQueryParser.parse(search))
        #expect(session.restorePublicFileSelection(from: files) == selection.stableID)
        #expect(session.primarySelection == selection)
        session.replaceSelection(with: [])
        #expect(session.restorePublicFileSelection(from: files) == nil)
        #expect(session.selectedReferences.isEmpty)
    }

    @Test("Forward restores only surviving files and a new visit does not inherit the old search")
    func revisitFiles() async throws {
        let store = PublicRepositoryStore(
            service: FixturePublicRepositoryService(), blobService: FixturePublicBlobService()
        )
        await store.open(target: .publicIdentifier("fixture.test"))
        let files = try #require(store.blobStore())
        let repo = files.repository
        let source = BrowserSource.openedPublicRepository(did: repo.did)
        let root = BrowserPath(source: source, components: [.repository(repo.scope)])
        let path = BrowserPath(source: source, components: root.components, repositoryDestination: .files)
        let session = BrowserSession()
        session.navigate(to: root)
        session.navigate(to: path)
        await files.reload()
        let first = try #require(files.snapshot.blobs.first)
        await files.loadMore()
        let last = try #require(files.snapshot.blobs.last)
        let search = SearchQueryParser.settingVerification(.notVerified, in: "kind:file  owner:\"\(repo.did)\"")
        session.searchPublicFiles(search)
        session.replaceSelection(with: [.blob(first.locator), .blob(last.locator)])
        session.goBack()
        await files.reload()
        session.goForward()
        #expect(session.publicFileSearch == search)
        #expect(session.searchQuery.verificationValues == ["not-verified"])
        let expected = ResourceReference.blob(first.locator)
        #expect(session.restorePublicFileSelection(from: files) == expected.stableID)
        #expect(session.selectedItemIDs == [expected.stableID])
        session.goBack()
        session.navigate(to: path)
        #expect(session.publicFileSearch.isEmpty)
        #expect(session.restorePublicFileSelection(from: files) == nil)
        #expect(session.selectedReferences.isEmpty)
    }
}
