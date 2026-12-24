import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("Drive navigation, search and transfers")
struct DriveExperienceTests {
    @Test func searchSpansFoldersButNeverReturnsTrash() throws {
        var catalog = DriveCatalog()
        let active = try catalog.createFolder(named: "Travel", parent: nil)
        let archived = try catalog.createFolder(named: "Archive", parent: nil)
        let empty = DriveVersion(size: 0, blocks: [])
        let first = DriveItem(parent: active, name: "Trip 1.txt", kind: .file, date: Date(timeIntervalSince1970: 100), versions: [empty])
        let last = DriveItem(name: "Trip 11.txt", kind: .file, date: Date(timeIntervalSince1970: 200), versions: [empty])
        let photo = DriveItem(parent: active, name: "Trip 2.jpg", kind: .file, date: Date(timeIntervalSince1970: 300), versions: [empty])
        let hidden = DriveItem(parent: archived, name: "Trip 3.txt", kind: .file, versions: [empty])
        for item in [first, last, photo, hidden] { try catalog.insert(item) }
        try catalog.star([first.id, hidden.id], value: true)
        try catalog.trash([archived])
        #expect(DriveQuery().results(in: catalog).map(\.id) == [active, last.id])
        #expect(DriveQuery(section: .starred).results(in: catalog).map(\.id) == [first.id])
        #expect(DriveQuery(section: .trash).results(in: catalog).map(\.id) == [archived])
        #expect(DriveQuery(section: .recent, sort: .date, ascending: false).results(in: catalog).map(\.id) == [photo.id, last.id, first.id])
        #expect(DriveQuery(search: "TRIP").results(in: catalog).map(\.id) == [first.id, photo.id, last.id])
        #expect(DriveQuery(search: "trip", filter: .images).results(in: catalog).map(\.id) == [photo.id])
        #expect(DriveQuery(folder: active, filter: .documents).results(in: catalog).map(\.id) == [first.id])
        let share = try catalog.projection(of: [active, first.id])
        #expect(share.items.count == 3)
        #expect(share.items[first.id]?.parent == active)
        #expect(share.items[hidden.id] == nil)
    }

    @MainActor @Test func driveCommandsReachOnlyTheWindowThatProvidesThem() async {
        let first = BrowserSession(selectedSource: .global(.localDrive))
        let other = BrowserSession(selectedSource: .global(.localDrive))
        let find = first.driveFindAction
        let refresh = first.driveRefreshAction
        first.selectSource(.global(.localTrash))
        find.perform()
        await refresh.perform()
        #expect(first.driveFindToken == 1)
        #expect(first.driveRefreshToken == 1)
        #expect(other.driveFindToken == 0)
        #expect(other.driveRefreshToken == 0)
    }

    @MainActor @Test func driveRootsAreReadyAtSelectionWithoutASecondNavigation() {
        let drive = BrowserSource.global(.localDrive)
        let session = BrowserSession(selectedSource: drive)
        #expect(session.path == BrowserPath(source: drive))
        #expect(session.history == [BrowserPath(source: drive)])
        var inside = BrowserPath(source: drive)
        inside.driveFolder = UUID()
        session.navigate(to: inside)
        #expect(session.canGoBack)
        session.goBack()
        #expect(session.path == BrowserPath(source: drive))
        for source in [BrowserSource.global(.localTrash), .global(.localRecent), .global(.localStarred),
                       .account(did: "did:plc:abcdefghijklmnopqrstuvwx", destination: .sharedDrive)] {
            session.selectSource(source)
            #expect(session.path == BrowserPath(source: source))
            #expect(session.history == [BrowserPath(source: source)])
            #expect(!session.canGoBack && !session.canGoForward)
            session.selectSource(nil)
            session.selectSource(source)
            #expect(session.history.count == 1)
        }
        session.selectSource(.global(.recovery))
        #expect(session.path == nil && session.history.isEmpty)
    }

    @MainActor @Test func navigationAndSelectionAreWindowLocal() throws {
        let a = BrowserSession()
        let b = BrowserSession()
        let root = BrowserPath(source: .global(.localDrive))
        var folder = root
        folder.driveFolder = UUID()
        a.navigate(to: root)
        a.navigate(to: folder)
        b.navigate(to: root)
        #expect(a.canGoBack)
        #expect(!b.canGoBack)
        a.goBack()
        #expect(a.path == root)
        a.goForward()
        #expect(a.path == folder)
        #expect(b.path?.driveFolder == nil)
        let restored = try JSONDecoder().decode(BrowserPath.self, from: JSONEncoder().encode(folder))
        #expect(restored == folder)
    }

    @MainActor @Test func oneShotJobsHaveNoRetryClosuresOrPlaintextMetadata() async throws {
        let queue = TransferQueue.inMemory()
        let secret = try LabyrinthFrames.generateCode()
        let title = "Verify offline backup"
        do {
            let _: Int = try await queue.driveOperation(title, kind: .backupExport) { _ in
                guard !secret.isEmpty else { return 1 }
                throw DriveError.invalidArchive
            }
            Issue.record("Expected verification failure")
        } catch DriveError.invalidArchive {}
        let job = try #require(queue.jobs.first)
        #expect(job.state == .failed)
        #expect(!queue.canRetry(jobID: job.id))
        let data = try JSONEncoder().encode(job)
        #expect(data.range(of: Data(secret.utf8)) == nil)
        #expect(job.destinationPath == nil)
    }

    @MainActor @Test func activityListsOnlyPersistentRecoveryDestinations() async throws {
        let queue = TransferQueue.inMemory()
        let url = URL(fileURLWithPath: "/tmp/Drive/Private document.atdlock")
        let opened = try await queue.driveOperation("Opening encrypted backup") { _ in url }
        #expect(opened == url)
        let temporary = try #require(queue.jobs.first)
        #expect(temporary.destinationPath == nil)
        #expect(try JSONEncoder().encode(temporary).range(of: Data("Private document".utf8)) == nil)
        _ = try await queue.driveOperation("Saving backup", recordDestination: true) { _ in url }
        let saved = try #require(queue.jobs.first(where: { $0.id != temporary.id }))
        #expect(saved.destinationPath == url.path)
    }

    @MainActor @Test func cancellationParksExactAccountAndDoesNotPublish() async throws {
        let queue = TransferQueue.inMemory()
        let did = "did:plc:abcdefghijklmnopqrstuvwx"
        let (events, signal) = AsyncStream<UUID>.makeStream()
        let operation = Task {
            try await queue.driveOperation("Uploading files", accounts: [did], onStart: { signal.yield($0) }) { _ in
                try await Task.sleep(for: .seconds(30))
                return 42
            }
        }
        var iterator = events.makeAsyncIterator()
        let first = await iterator.next()
        let jobID = try #require(first)
        let unrelated = await queue.markAccountsUnavailable(["did:plc:other"])
        #expect(unrelated.parkedJobIDs.isEmpty)
        let receipt = await queue.markAccountsUnavailable([did])
        #expect(receipt.parkedJobIDs == [jobID])
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(queue.job(id: jobID)?.state == .interrupted)
        #expect(!queue.canRetry(jobID: jobID))
    }

    @MainActor @Test func secondWindowCannotReplaceAnOpenDraft() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("original", named: "Essay.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let item = try #require(first.catalog.items.values.first)
        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.dialog = .document(item, "original")
        let other = try await DriveFiles.text("other window", named: item.name, parent: nil, catalog: first.catalog,
                                              storage: disk, replacing: item.id)
        library.changed()
        await browser.refreshIfNeeded()
        #expect(browser.catalog == first.catalog)
        browser.saveText("my draft", name: item.name, id: item.id)
        let clock = ContinuousClock()
        let timeout = clock.now.advanced(by: .seconds(10))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem == DriveError.conflict.localizedDescription)
        #expect(browser.dialog != nil)
        #expect(try await disk.load() == other.catalog)
        browser.saveTextCopy("my draft", name: item.name)
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        let recovered = try await disk.load()
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        #expect(recovered.items[item.id] == other.catalog.items[item.id])
        let copy = try #require(recovered.items.values.first(where: { $0.name == "Essay (2).md" })?.current)
        #expect(try await DriveFiles.read(copy, from: disk, maximum: 20) == Data("my draft".utf8))
        #expect(browser.visible.count == 2)
    }

    @Test func tableHeaderOrderingMatchesMenuAndGrid() {
        var query = DriveQuery()
        query.sortOrder = [DriveOrder(field: .size, order: .reverse)]
        #expect(query.sort == .size)
        #expect(!query.ascending)
        query.sort = .date
        query.ascending = true
        #expect(query.sortOrder == [DriveOrder(field: .date)])
    }

    @MainActor @Test func savingAnOldVersionToFinderLeavesHistoryAndCurrentBytesUntouched() async throws {
        let folder = try DriveTestDirectory(), target = try DriveTestDirectory()
        defer { folder.cleanUp(); target.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let first = try await DriveFiles.text("draft", named: "Story.md", parent: nil, catalog: DriveCatalog(), storage: library.disk)
        let id = try #require(first.selection.first)
        let latest = try await DriveFiles.text("published", named: "Story.md", parent: nil, catalog: first.catalog, storage: library.disk, replacing: id)
        let item = try #require(latest.catalog.items[id])
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await browser.load()
        browser.dialog = .versions(item)
        browser.exportVersion(item.versions[0], of: item, to: target.root)
        let clock = ContinuousClock()
        let timeout = clock.now.advanced(by: .seconds(10))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem == nil)
        #expect(browser.dialog == nil)
        #expect(try Data(contentsOf: target.root.appendingPathComponent("Story.md")) == Data("draft".utf8))
        #expect(try await library.disk.load() == latest.catalog)
        #expect(try await DriveFiles.read(item.versions[1], from: library.disk, maximum: 20) == Data("published".utf8))
    }

    // MARK: Storage v3

    @MainActor private func finish(_ browser: DriveBrowser) async throws {
        let clock = ContinuousClock(), timeout = clock.now.advanced(by: .seconds(30))
        while browser.busy != nil && clock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.busy == nil)
    }

    @MainActor @Test func aFailedImportShowsWhatArrived() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        _ = try await storage.create(recoveryCode: code)
        let browser = DriveBrowser(storage: storage, library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        let urls = try (0..<300).map { try folder.file("File \($0).txt", bytes: Data("file \($0)".utf8)) }

        let applies = DriveV3Count(), lost = URLError(.notConnectedToInternet)
        await host.beforeEachApply { if await applies.next() > 2 { throw lost } }
        browser.importFiles(urls)
        try await finish(browser)
        let arrived = await host.stored(.item).count
        #expect(arrived > 0 && arrived < 300)
        #expect(browser.problem == "Saved \(arrived) of 300 items. \(lost.localizedDescription)")
        #expect(browser.visible.count == arrived)

        // The rest can follow without starting over.
        await host.beforeEachApply(nil)
        let shown = Set(browser.visible.map(\.name))
        browser.importFiles(urls.filter { !shown.contains($0.lastPathComponent) })
        try await finish(browser)
        #expect(browser.problem == nil)
        #expect(browser.visible.count == 300)
    }

    @MainActor @Test func itemsFromANewerAppAreMentioned() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        _ = try await storage.create(recoveryCode: code)
        let browser = DriveBrowser(storage: storage, library: DriveLibrary(root: folder.root.appending(path: "Library")), queue: .inMemory())
        await browser.load()
        #expect(browser.newerItemsNote == nil)

        let author = try await DriveV3Author(host, code: code)
        func link() -> DriveV3Entry {
            let id = UUID()
            return .unknown(id: id, plain: Data(#"{"id":"\#(id.uuidString)","kind":"link"}"#.utf8))
        }
        try await author.put([link()])
        await browser.load()
        #expect(browser.newerItemsNote == "1 item was made with a newer version of ATProtoDrive. Update the app to see it.")
        try await author.put([link()])
        await browser.load()
        #expect(browser.newerItemsNote == "2 items were made with a newer version of ATProtoDrive. Update the app to see them.")
    }

    @MainActor @Test func aWaitSaysWhenItEnds() throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let browser = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        #expect(browser.busyLabel == nil)
        browser.busy = "Uploading files"
        #expect(browser.busyLabel == "Uploading files")
        let until = Date.now.addingTimeInterval(600)
        library.setWaiting(until, for: nil)
        #expect(browser.busyLabel == "Waiting for your server until \(DriveError.time(until))")
        library.setWaiting(nil, for: nil)
        #expect(browser.busyLabel == "Uploading files")
    }

    @MainActor @Test func syncGoesOnByItselfAfterALimit() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let owner = "did:plc:alice", host = DriveV3FakeHost(), desk = try DriveV3Desk(host, in: folder.root)
        let storage = try DriveV3Storage(store: desk.mac.store(DriveV3PacedHost(host, policy: .wait { _ in })), vaultStore: desk.mac.vaults,
                                         journal: DriveV3Journal(file: desk.journalFile), known: nil)
        _ = try await storage.create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        let library = DriveLibrary(root: folder.root.appending(path: "Library")), replica = library.replica(for: owner)
        let before = try await replica.sync(with: storage, owner: owner, enable: true).catalog
        _ = try await DriveFiles.text("mine", named: "Mine.txt", parent: nil, catalog: before, storage: replica)

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: owner, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory())
        await host.limit("apply", headers: ["retry-after": "2"])
        await browser.load()
        for _ in 0..<400 where browser.problem == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(browser.problem?.contains("Drive will continue") == true && browser.offlineStatus?.pending == true)
        for _ in 0..<1_000 where browser.offlineStatus?.pending != false { try await Task.sleep(for: .milliseconds(10)) }
        #expect(browser.offlineStatus?.pending == false && browser.problem == nil)
        #expect(await host.stored(.item).count == 1)
    }

    @MainActor @Test func droppedEditsAreNamedUntilDismissed() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let owner = "did:plc:alice"
        let host = DriveV3FakeHost(), code = try DriveSpaceCipher.generateRecoveryCode()
        let storage = try DriveV3Desk(host, in: folder.root).storage()
        let empty = try await storage.create(recoveryCode: code)
        let made = try await DriveFiles.text("one", named: "One.txt", parent: nil, catalog: empty, storage: storage)
        let id = try #require(made.selection.first)

        let library = DriveLibrary(root: folder.root.appending(path: "Library")), replica = library.replica(for: owner)
        let before = try await replica.sync(with: storage, owner: owner, enable: true, downloadAllBlocks: false).catalog
        var draft = before
        try draft.rename(id, to: "Mine.txt")
        _ = try await replica.save(draft, replacing: before)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [id])

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: owner, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory())
        await browser.load()
        try await finish(browser)
        #expect(browser.droppedNote == "The latest version of Mine.txt is no longer on the server or on this Mac, so it could not be kept.")
        await browser.dismissDropped()
        #expect(browser.droppedNote == nil)
        #expect(try await replica.snapshot()?.dropped.isEmpty == true)
    }
}
