#if DEBUG
import Foundation
import Petrel

public enum FixtureReadiness: Equatable, Sendable {
    case idle, loading, ready
    case failed(BrowserFailure)

    public var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

public enum PublicBrowserFixture {
    public static let did = "did:plc:4hqjfn7m6n5hno3doamuhgef"
    static let pdsURL = URL(string: "https://fixture.invalid")!

    // The records declare the expected content IDs independently of the bytes
    // on disk. A missing or changed resource must fail the ordinary verification.
    fileprivate struct SampleFile: Sendable {
        let name: String
        let fileExtension: String
        let mimeType: String
        let size: Int
        let cid: String
    }

    fileprivate static let files = [
        SampleFile(name: "Harbour", fileExtension: "jpg", mimeType: "image/jpeg", size: 246405,
                   cid: "bafkreicsnkqxg7mgszsr2q5rmauyvvzrxn7rfxrowoqdex4xnkzo6yieai"),
        SampleFile(name: "Harbour", fileExtension: "mp4", mimeType: "video/mp4", size: 196290,
                   cid: "bafkreihkwleix7n3rxd652wxvh75zyq4qr4cn3rsibpd5ms7ye76ldong4"),
        SampleFile(name: "ATProtoDrive guide", fileExtension: "pdf", mimeType: "application/pdf", size: 585403,
                   cid: "bafkreie5ob3u2hfadzzbk65ap4qw5jad5nnhm3nktppffilxjftdm54iey")
    ]
    public static let blobCIDs = files.map(\.cid)

    static let payloadService = BlobPayloadService { url, progress in
        for file in files {
            let expected = try BlobPayloadService.buildPublicGetBlobURL(did: did, pdsURL: pdsURL, cid: file.cid)
            guard url == expected else { continue }
            let local = Bundle.main.url(forResource: file.name, withExtension: file.fileExtension)
                ?? Bundle.allBundles.lazy
                    .compactMap { $0.url(forResource: file.name, withExtension: file.fileExtension) }
                    .first
            guard let local else {
                throw BlobPayloadError.blobNotFound(cid: file.cid)
            }
            let bytes = try Data(contentsOf: local)
            progress(Int64(bytes.count), Int64(file.size))
            return BlobPayloadResponse(data: bytes, contentType: file.mimeType)
        }
        throw BlobPayloadError.transportError("This file is outside the offline sample.")
    }

    public static let accounts: [SidebarAccountSummary] = []

    @MainActor
    public static func bootstrap(
        session: BrowserSession,
        repositoryStore: PublicRepositoryStore,
        recentRepositoryStore: RecentRepositoryStore,
        showPublicFiles: Bool = false,
        timeout: Duration = .seconds(2)
    ) async throws {
        let workTask = Task { @MainActor in
            await PublicRepositoryOpenCoordinator.open(
                .publicIdentifier("fixture.test"),
                store: repositoryStore,
                session: session,
                recents: recentRepositoryStore
            )
            try Task.checkCancellation()
            if showPublicFiles {
                try await openPublicFile(session: session, store: repositoryStore)
                return
            }
            await PublicRepositoryOpenCoordinator.openCollection(
                "app.bsky.feed.post",
                store: repositoryStore,
                session: session
            )
            try Task.checkCancellation()
            guard let store = repositoryStore.recordStore(for: "app.bsky.feed.post"),
                  let first = store.rows.first,
                  let repository = repositoryStore.state.snapshot?.repository else {
                throw BrowserFailure.decodeFailure(endpoint: "fixture.bootstrap", statusCode: 200)
            }
            let item = PublicRecordItem(record: first, repository: repository)
            session.replaceSelection(with: [item.reference])
        }

        let timeoutTask = Task {
            try await Task.sleep(for: timeout)
            workTask.cancel()
            throw BrowserFailure.transport("Fixture readiness timed out")
        }

        do {
            try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        try await timeoutTask.value
                    }
                    group.addTask {
                        try await workTask.value
                    }
                    _ = try await group.next()
                    group.cancelAll()
                    timeoutTask.cancel()
                    workTask.cancel()
                }
            } onCancel: {
                timeoutTask.cancel()
                workTask.cancel()
            }
        } catch is CancellationError {
            timeoutTask.cancel()
            workTask.cancel()
            throw CancellationError()
        } catch {
            timeoutTask.cancel()
            workTask.cancel()
            throw error
        }
    }

    /// Start on a file with references to two different records, ready to follow one and return.
    @MainActor
    private static func openPublicFile(session: BrowserSession, store: PublicRepositoryStore) async throws {
        guard let source = session.selectedSource, let files = store.blobStore() else {
            throw BrowserFailure.decodeFailure(endpoint: "fixture.files", statusCode: 200)
        }
        await files.reload()
        try Task.checkCancellation()
        await files.loadMore()
        try Task.checkCancellation()
        await files.scanReferences()
        try Task.checkCancellation()
        guard files.snapshot.isComplete,
              let photo = files.snapshot.blobs.first(where: { $0.mimeType == "image/jpeg" }),
              !files.references(to: photo.locator).isEmpty else {
            throw BrowserFailure.decodeFailure(endpoint: "fixture.references", statusCode: 200)
        }
        session.navigate(to: .init(
            source: source, components: [.repository(files.repository.scope)], repositoryDestination: .files
        ))
        session.searchPublicFiles("mime:image/jpeg")
        session.replaceSelection(with: [.blob(photo.locator)])
        session.isInspectorPresented = true
    }
}

public actor FixturePublicRepositoryService: PublicRepositoryServing {
    private let fullFirstPage: Bool

    public init(fullFirstPage: Bool = false) {
        self.fullFirstPage = fullFirstPage
    }

    public func resolve(target: RepositoryTarget) async throws -> ResolvedRepository {
        .init(
            did: PublicBrowserFixture.did,
            handle: "fixture.test",
            pdsURL: PublicBrowserFixture.pdsURL,
            connectedAccountDID: nil,
            handleIsCorrect: true
        )
    }

    public func describe(_ repository: ResolvedRepository) async throws -> RepositoryDescription {
        .init(repository: repository, collections: ["app.bsky.feed.post", "com.example.drive.file"])
    }

    public func listRecords(
        in repository: ResolvedRepository,
        collection: String,
        cursor: String?,
        limit: Int,
        reverse: Bool
    ) async throws -> RepositoryRecordPage {
        guard collection == "app.bsky.feed.post" else {
            return .init(records: [
                .fixtureValue(repository: repository, collection: collection, rkey: "unknown", type: "com.example.drive.file")
            ], cursor: nil)
        }
        switch cursor {
        case nil:
            // Keep the last row offscreen so a search can start before auto-pagination.
            if fullFirstPage {
                let records = (0..<limit).map { index in
                    RecordRow.fixtureValue(
                        repository: repository, collection: collection,
                        rkey: "sample-\(index)", type: collection
                    )
                }
                return .init(records: records, cursor: "fixture-page-2+/=")
            }
            return .init(records: [
                .fixtureValue(repository: repository, collection: collection, rkey: "first", type: collection),
                .fixtureValue(repository: repository, collection: collection, rkey: "second", type: collection)
            ], cursor: "fixture-page-2+/=")
        case "fixture-page-2+/=":
            return .init(records: [
                .fixtureValue(repository: repository, collection: collection, rkey: "third", type: collection)
            ], cursor: "fixture-terminal-empty")
        case "fixture-terminal-empty":
            return .init(records: [], cursor: nil)
        default:
            throw BrowserFailure.invalidIdentifier(cursor ?? "nil")
        }
    }

    public func getRecord(
        in repository: ResolvedRepository,
        collection: String,
        rkey: String,
        cid: String?
    ) async throws -> RecordRow {
        .fixtureValue(repository: repository, collection: collection, rkey: rkey, type: collection)
    }
}

private extension RecordRow {
    static func fixtureValue(
        repository: ResolvedRepository,
        collection: String,
        rkey: String,
        type: String
    ) -> Self {
        let cidByKey = [
            "first": "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a",
            "second": "bafyreif7h6gxlc6kpxthfclr3vkqffn4yixoqmmqr7m2kq4xfacgjnlvhm",
            "third": "bafyreid7qjxf7f4pszgnjj6x7v7dcxpehbxvqfxvlazmnhp26g5qbgzxqe",
            "unknown": "bafyreiblkecirw3zwuqmm7hru77pgxzn2wexvi2kkqbpicrqrqhri7ne2u"
        ]
        let blobIndex = ["first": 0, "second": 1, "third": 0, "unknown": 2][rkey] ?? 0
        let file = PublicBrowserFixture.files[blobIndex]
        let mime = file.mimeType
        let size = file.size
        let blobCID = file.cid
        let blobJSON = "{\"$type\":\"blob\",\"ref\":{\"$link\":\"\(blobCID)\"},\"mimeType\":\"\(mime)\",\"size\":\(size)}"
        return .init(
            uri: "at://\(repository.did)/\(collection)/\(rkey)",
            collection: collection,
            rkey: rkey,
            cid: cidByKey[rkey] ?? "bafyreifxe4xz3d6bcj47ctgoq7tnifjzrcqsnfcqghzcte7pfssbhzuoee",
            json: "{\n  \"$type\": \"\(type)\",\n  \"name\": \"\(rkey.capitalized)\",\n  \"attachment\": \(blobJSON)\n}",
            blobEntries: [.init(cid: blobCID, mimeType: mime, size: size)],
            origin: .publicRepository(did: repository.did)
        )
    }
}

public actor FixturePublicBlobService: PublicBlobServing {
    public init() {}

    public func listBlobs(in repository: ResolvedRepository, cursor: String?, limit: Int) async throws -> BlobCIDPage {
        guard repository.did == PublicBrowserFixture.did,
              repository.pdsURL == PublicBrowserFixture.pdsURL else {
            throw BrowserFailure.unsupported("Only the fixture repository is available in demo mode.")
        }
        switch cursor {
        case nil:
            return .init(cids: Array(PublicBrowserFixture.blobCIDs.prefix(2)), cursor: "files-page-2+/=")
        case "files-page-2+/=":
            return .init(cids: Array(PublicBrowserFixture.blobCIDs.suffix(2)))
        default:
            throw BrowserFailure.invalidIdentifier(cursor ?? "")
        }
    }
}
#endif
