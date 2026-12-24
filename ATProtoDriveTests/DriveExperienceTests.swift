import Foundation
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
}
