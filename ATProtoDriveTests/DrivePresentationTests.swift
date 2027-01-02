@testable import DriveCore
#if DEBUG
    import AppKit
    import Petrel
    import PetrelCore
    @preconcurrency import ScreenCaptureKit
    import SwiftUI
    import XCTest
    @testable import ATProtoDrive

    /// Optional native render checks. Only the test directory, test queue and
    /// ephemeral sample are used. Recovery codes are never shown in attachments.
    final class DrivePresentationTests: XCTestCase {
        // Pressing the clear button without first editing the field is what an
        // accessibility client does; a restored search must still be cleared.
        @MainActor
        func testClearButtonResetsARestoredFileSearch() async throws {
            let (session, store) = try await openFixtureRepository()
            let files = try XCTUnwrap(store.blobStore())
            session.navigate(to: .init(source: try XCTUnwrap(session.selectedSource),
                                       components: [.repository(files.repository.scope)],
                                       repositoryDestination: .files))
            await files.reload()
            session.searchPublicFiles("jpeg")

            try await pressSearchClearButton(showing: "jpeg", in: BlobBrowserView(store: files, session: session))

            XCTAssertEqual(session.publicFileSearch, "")
            XCTAssertEqual(session.searchQuery.text, "")
        }

        @MainActor
        func testClearButtonResetsARestoredRecordSearch() async throws {
            let (session, store) = try await openFixtureRepository()
            _ = await store.loadCollection("app.bsky.feed.post")
            let records = try XCTUnwrap(store.recordStore(for: "app.bsky.feed.post"))
            session.searchQuery = SearchQueryParser.parse("second")

            try await pressSearchClearButton(showing: "second", in: PublicRecordTable(store: records, session: session))

            XCTAssertEqual(session.searchQuery.text, "")
        }

        @MainActor
        func testClearButtonStillWorksWithAMouseClick() async throws {
            let (session, store) = try await openFixtureRepository()
            let files = try XCTUnwrap(store.blobStore())
            session.navigate(to: .init(source: try XCTUnwrap(session.selectedSource),
                                       components: [.repository(files.repository.scope)],
                                       repositoryDestination: .files))
            await files.reload()
            session.searchPublicFiles("jpeg")

            try await pressSearchClearButton(
                showing: "jpeg", mouse: true, in: BlobBrowserView(store: files, session: session)
            )

            XCTAssertEqual(session.publicFileSearch, "")
        }

        @MainActor
        private func openFixtureRepository() async throws -> (BrowserSession, PublicRepositoryStore) {
            let store = PublicRepositoryStore(service: FixturePublicRepositoryService(),
                                              blobService: FixturePublicBlobService())
            let session = BrowserSession()
            await PublicRepositoryOpenCoordinator.open(
                .publicIdentifier("fixture.test"), store: store, session: session,
                recents: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
            )
            return (session, store)
        }

        @MainActor
        private func pressSearchClearButton(showing text: String, mouse: Bool = false, in view: some View) async throws {
            let controller = NSHostingController(rootView: NavigationStack { view })
            controller.sceneBridgingOptions = [.all]
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.setContentSize(NSSize(width: 1000, height: 640))
            window.orderBack(nil)
            var found: NSSearchField?
            for _ in 0 ..< 100 where found?.stringValue != text {
                try await Task.sleep(for: .milliseconds(50))
                found = window.toolbar?.items.compactMap { ($0 as? NSSearchToolbarItem)?.searchField }.first
            }
            let field = try XCTUnwrap(found)
            XCTAssertEqual(field.stringValue, text)
            // The clear button is wrapped on a later run loop pass. Wait for that
            // rather than a fixed delay; if it never happens the assertions fail.
            for _ in 0 ..< 100 where !String(describing: (field.cell as? NSSearchFieldCell)?.cancelButtonCell?.target)
                .contains("SearchClearAction") {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNil(field.currentEditor())

            let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
            if mouse {
                let button = cell.cancelButtonRect(forBounds: field.bounds)
                let point = field.convert(NSPoint(x: button.midX, y: button.midY), to: nil)
                let events = try [NSEvent.EventType.leftMouseDown, .leftMouseUp].map { type in
                    try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                    ))
                }
                NSApp.postEvent(events[1], atStart: false)
                window.sendEvent(events[0])
            } else {
                try XCTUnwrap(cell.cancelButtonCell).performClick(field)
            }
            let cleared = await waitUntil(timeout: .seconds(5)) { field.stringValue.isEmpty }
            XCTAssertTrue(cleared, "Search field did not clear within timeout")

            XCTAssertEqual(field.stringValue, "")
        }

        func testInspectorFitsTheAvailableDetailPane() {
            let narrow = DriveInspectorLayout(available: CGSize(width: 510, height: 600))
            XCTAssertTrue(narrow.stacked)
            XCTAssertEqual(narrow.height, 270)
            XCTAssertEqual(narrow.excerptLineLimit, 3)
            XCTAssertTrue(DriveInspectorLayout(available: CGSize(width: 644, height: 800)).stacked)
            let wide = DriveInspectorLayout(available: CGSize(width: 645, height: 600))
            XCTAssertFalse(wide.stacked)
            XCTAssertNil(wide.height)
            XCTAssertEqual(wide.excerptLineLimit, 6)
        }

        func testCurrentFileActionsMoveAboveOnlyTheStackedTextPreview() {
            let narrow = DriveInspectorLayout(available: CGSize(width: 510, height: 620))
            let wide = DriveInspectorLayout(available: CGSize(width: 940, height: 620))
            XCTAssertEqual(narrow.currentActions(hasTextPreview: true, showingPrevious: false), .beforePreview)
            XCTAssertEqual(wide.currentActions(hasTextPreview: true, showingPrevious: false), .belowPreview)
            for layout in [narrow, wide] {
                XCTAssertEqual(layout.currentActions(hasTextPreview: false, showingPrevious: false), .belowPreview)
                XCTAssertEqual(layout.currentActions(hasTextPreview: true, showingPrevious: true), .hidden)
            }
        }

        @MainActor
        func testActivityWindow() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let suite = "ATProtoDrive.Activity." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let queue = TransferQueue.inMemory()
            queue.seedActivitySample()
            let root = MainWindowView(
                session: BrowserSession(selectedSource: .global(.localActivity)),
                publicRepositoryStore: PublicRepositoryStore(service: FixturePublicRepositoryService(),
                                                             blobService: FixturePublicBlobService()),
                recentRepositoryStore: RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
            )
            .defaultAppStorage(preferences)
            .environment(AccountStore(userDefaults: preferences))
            .environment(DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true))
            .environment(BackupStore(rootDirectory: folder.root.appendingPathComponent("Backups")))
            .environment(queue)

            let view = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 720),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            window.appearance = NSAppearance(named: .aqua)
            window.center()
            window.orderBack(nil)
            try await capture(view, name: "Activity Light")
            window.appearance = NSAppearance(named: .darkAqua)
            window.setContentSize(NSSize(width: 620, height: 740))
            try await capture(view, name: "Activity Dark")
        }

        @MainActor
        func testVerifiedPublicFile() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            let suite = "ATProtoDrive.Verified." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let bytes = Data("A public file from the temporary library.".utf8)
            let cid = CID.fromBlob(bytes).string
            let records = FixturePublicRepositoryService()
            let files = InventoryBlobService([nil: .init(cids: [cid, PublicBrowserFixture.blobCIDs[0]])])
            let store = PublicRepositoryStore(service: records, blobService: files)
            let session = BrowserSession(isInspectorPresented: true)
            let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
            await PublicRepositoryOpenCoordinator.open(.publicIdentifier("fixture.test"), store: store, session: session, recents: recents)
            let inventory = try XCTUnwrap(store.blobStore())
            let locator = BlobLocator(scope: inventory.repository.scope, cid: cid)
            session.navigate(to: .init(
                source: try XCTUnwrap(session.selectedSource), components: [.repository(locator.scope)], repositoryDestination: .files
            ))
            await inventory.reload()
            await inventory.scanReferences()
            session.searchPublicFiles("verification:not-verified")
            session.replaceSelection(with: [.blob(locator)])
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1190, height: 790),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let root = MainWindowView(session: session, publicRepositoryStore: store, recentRepositoryStore: recents)
                .defaultAppStorage(preferences)
                .environment(AccountStore(userDefaults: preferences)).environment(TransferQueue.inMemory()).environment(library)
            let view = NSHostingView(rootView: root)
            window.contentView = view
            window.center()
            window.orderBack(nil)
            try await capture(view, name: "Public files before verification")
            XCTAssertEqual(session.primarySelection, .blob(locator))
            let actions = BlobFileActions(service: BlobPayloadService(previewRootDirectory: folder.root) { _, _ in
                BlobPayloadResponse(data: bytes, contentType: "text/plain")
            }, inventory: inventory)
            let result = try await actions.materializePreview(for: locator, mimeType: nil)
            XCTAssertEqual(inventory.blob(for: locator)?.verification, result.verification.state)
            try await capture(view, name: "Public files unverified")
            XCTAssertTrue(session.selectedItemIDs.isEmpty)
            XCTAssertEqual(inventory.snapshot.blobs.filter { session.searchQuery.matches(blob: $0) }.count, 1)
            session.searchPublicFiles(SearchQueryParser.settingVerification(.verified, in: session.publicFileSearch))
            XCTAssertEqual(inventory.snapshot.blobs.filter { session.searchQuery.matches(blob: $0) }.map(\.locator), [locator])
            session.replaceSelection(with: [.blob(locator)])
            try await capture(view, name: "Public file verified")
            XCTAssertEqual(session.primarySelection, .blob(locator))
            session.replaceSelection(with: [])
            session.isInspectorPresented = false
            window.setContentSize(NSSize(width: 740, height: 680))
            session.searchPublicFiles(SearchQueryParser.settingVerification(.failed, in: session.publicFileSearch))
            try await capture(view, name: "Public files failed filter")
            XCTAssertFalse(inventory.snapshot.blobs.contains { session.searchQuery.matches(blob: $0) })
        }

        @MainActor
        func testDriveWindowAndBackupPrompts() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            let suite = "ATProtoDrive.Render." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let accountStore = AccountStore(userDefaults: preferences)
            let backups = BackupStore(rootDirectory: folder.root.appendingPathComponent("Backups"))
            let queue = TransferQueue.inMemory()
            let session = BrowserSession(selectedSource: .global(.localDrive))
            let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
            let publicStore = PublicRepositoryStore(service: FixturePublicRepositoryService(), blobService: FixturePublicBlobService())
            try await DriveSample.seed(library.disk)
            let snapshot = try await library.disk.load()
            XCTAssertEqual(snapshot.items.count, 11)

            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 720),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            preferences.set(false, forKey: "ATProtoDrive.showGrid")
            let root = MainWindowView(session: session, publicRepositoryStore: publicStore, recentRepositoryStore: recents)
                .defaultAppStorage(preferences)
                .environment(accountStore).environment(library).environment(backups).environment(queue)
            let view = NSHostingView(rootView: root)
            window.contentView = view
            window.center()
            window.orderBack(nil)
            try await capture(view, name: "Files")
            preferences.set(true, forKey: "ATProtoDrive.showGrid")
            try await capture(view, name: "Grid")
            preferences.set(false, forKey: "ATProtoDrive.showGrid")
            session.isInspectorPresented = true
            session.selectSource(.global(.localStarred))
            try await capture(view, name: "Starred")
            let shelf = try await library.backups.directory()
            _ = try await DriveArchive.export(.drive(snapshot, library.disk), code: LabyrinthFrames.generateCode(), to: shelf)
            session.isInspectorPresented = false
            session.selectSource(.global(.recovery))
            try await capture(view, name: "Backups")

            // Use a synthetic account and the in-process Petrel test transport.
            // No request or persisted session for an actual account is involved.
            let client = await ATProtoClient(baseURL: try XCTUnwrap(URL(string: "https://example.invalid")))
            let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
            let credentials = SpaceCredentialManager(client: client, resolver: resolver)
            let account = AccountStore.Account(id: "did:plc:abcdefghijklmnopqrstuvwx", handle: "demo.example",
                                               client: client, credentials: credentials, authMode: .publicOAuth)
            let remote = DriveTestSpace().drive()
            _ = try await DriveCopy.transfer(snapshot, from: library.disk, to: remote, catalog: DriveCatalog(), parent: nil)
            let replica = library.replica(for: account.id)
            _ = try await replica.sync(with: remote, owner: account.id, enable: true)
            let cloudSession = BrowserSession(selectedSource: .account(did: account.id, destination: .drive))
            let cloudModel = DriveBrowser(storage: remote, library: library, account: account, queue: queue)
            let personal = DriveWorkspace(session: cloudSession, refreshToken: 0, model: cloudModel)
                .environment(accountStore).environment(backups).defaultAppStorage(preferences)
            let personalView = NSHostingView(rootView: personal)
            window.toolbar = nil
            window.title = "My Drive · Test account"
            window.contentView = personalView
            window.setContentSize(NSSize(width: 900, height: 548))
            try await capture(personalView, name: "Offline My Drive")
            let offlineItem = try XCTUnwrap(cloudModel.visible.first { $0.name == "Project brief.txt" })
            cloudModel.selection = [offlineItem.id]
            cloudSession.isInspectorPresented = true
            XCTAssertNil(DriveTextPreview.localSource(for: offlineItem, in: cloudModel))
            try await capture(personalView, name: "Offline inspector")

            let newLibrary = DriveLibrary(root: folder.root.appendingPathComponent("New"))
            let newHost = DriveV3FakeHost()
            let newDrive = try DriveV3Desk(newHost, in: folder.root).storage()
            let setup = NSHostingView(rootView: DriveWorkspace(session: cloudSession, refreshToken: 0, storage: newDrive,
                                                               library: newLibrary, queue: queue, account: account)
                .environment(accountStore).environment(backups).defaultAppStorage(preferences))
            window.contentView = setup
            window.setContentSize(NSSize(width: 900, height: 548))
            try await capture(setup, name: "Set up My Drive")

            _ = try await newDrive.create(recoveryCode: LabyrinthFrames.generateCode())
            let empty = try await newDrive.load()
            var older = empty
            for var item in snapshot.items.values.sorted(by: {
                snapshot.ancestors(of: $0).count < snapshot.ancestors(of: $1).count
            }) {
                if let first = item.versions.first {
                    item.versions.insert(DriveVersion(date: Date(timeIntervalSinceNow: -120 * 86_400), size: first.size, blocks: first.blocks), at: 0)
                }
                try older.insert(item)
            }
            let some = older.items.values.filter { !$0.isFolder && !older.isTrashed($0) }.map(\.id).sorted { $0.uuidString < $1.uuidString }.prefix(3)
            try older.trash(Set(some))
            _ = try await newDrive.save(older, replacing: empty, from: library.disk) { _, _ in }
            let trashSession = BrowserSession(selectedSource: .account(did: account.id, destination: .drive))
            var trashPath = BrowserPath(source: .account(did: account.id, destination: .drive))
            trashPath.driveSection = DriveSection.trash.rawValue
            trashSession.navigate(to: trashPath)
            let trash = NSHostingView(rootView: DriveWorkspace(session: trashSession, refreshToken: 0, storage: newDrive,
                                                               library: newLibrary, queue: queue, account: account)
                .environment(accountStore).environment(backups).defaultAppStorage(preferences))
            window.contentView = trash
            window.setContentSize(NSSize(width: 900, height: 548))
            try await capture(trash, name: "Trash")

            let deleting = DriveBrowser(storage: newDrive, library: newLibrary, account: account, queue: queue)
            await deleting.load(synchronize: false)
            deleting.showUsage()
            for _ in 0..<200 where deleting.usage == nil || deleting.isMeasuringUsage {
                try await Task.sleep(for: .milliseconds(10))
            }
            let cloudStorage = NSHostingView(rootView: DriveStorageLensView(model: deleting, location: "My Drive", close: {}, reveal: { _ in }))
            window.contentView = cloudStorage
            window.setContentSize(NSSize(width: 900, height: 640))
            try await capture(cloudStorage, name: "Storage of My Drive")
            let old = deleting.versions(olderThan: 90)
            for deletion in [DriveDeletion.trash(Set((0..<12).map { _ in UUID() }), holding: []), .versions(days: 90, old)] {
                deleting.deletion = deletion
                let sheetPresented = await waitUntil(timeout: .seconds(5)) { window.attachedSheet != nil }
                XCTAssertTrue(sheetPresented, "Deletion sheet did not attach for \(deletion.title)")
                XCTAssertNotNil(window.attachedSheet)
                try await capture(cloudStorage, name: deletion.title)
                deleting.deletion = nil
                let sheetDismissed = await waitUntil(timeout: .seconds(5)) { window.attachedSheet == nil }
                XCTAssertTrue(sheetDismissed, "Deletion sheet did not dismiss for \(deletion.title)")
            }

            let offline = newLibrary.replica(for: account.id)
            let backup = await newHost.snapshot()
            let beforeLater = try await newDrive.load()
            var later = beforeLater
            for (id, item) in beforeLater.items where !item.isFolder && !beforeLater.isTrashed(item) {
                try later.rename(id, to: "New " + item.name)
            }
            _ = try await newDrive.save(later, replacing: beforeLater)
            _ = try await offline.sync(with: newDrive, owner: account.id, enable: true)
            await newHost.rollBack(to: backup)
            let behind = NSHostingView(rootView: DriveWorkspace(session: cloudSession, refreshToken: 0, storage: newDrive,
                                                                library: newLibrary, queue: queue, account: account)
                .environment(accountStore).environment(backups).defaultAppStorage(preferences))
            window.contentView = behind
            window.setContentSize(NSSize(width: 900, height: 548))
            try await capture(behind, name: "Older server")
            for (name, library) in [("Repair", newLibrary), ("Repair without a copy", DriveLibrary(root: folder.root.appending(path: "None")))] {
                let model = DriveBrowser(storage: newDrive, library: library, account: account, queue: queue)
                await model.load()
                let settled = await waitUntil(timeout: .seconds(10)) { model.busy == nil }
                XCTAssertTrue(settled, "DriveBrowser remained busy for \(name): \(String(describing: model.busy))")
                XCTAssertTrue(model.rolledBack)
                let repair = NSHostingView(rootView: DriveRepairView(model: model, isSheet: model.loaded))
                window.contentView = repair
                let repairLaidOut = await waitUntil(timeout: .seconds(5)) {
                    repair.layoutSubtreeIfNeeded()
                    return repair.fittingSize.width > 0 && repair.fittingSize.height > 0
                }
                XCTAssertTrue(repairLaidOut, "Repair view did not produce a non-zero fitting size for \(name)")
                window.setContentSize(repair.fittingSize)
                try await capture(repair, name: name)
            }

            let sharedModel = DriveBrowser(storage: remote, library: library, account: account, queue: queue)
            await sharedModel.load(synchronize: false)
            let sharedFolder = try XCTUnwrap(sharedModel.catalog.items.values.first { $0.name == "Design" })
            sharedModel.selection = [sharedFolder.id]
            let sharing = DriveShareSheet(model: sharedModel)
                .environment(accountStore)
            let recipients = NSHostingView(rootView: sharing)
            window.title = "Share"
            window.contentView = recipients
            window.setContentSize(recipients.fittingSize)
            try await capture(recipients, name: "Share a copy")

            let recovery = DriveArchiveSheet(source: nil, library: library, store: backups, queue: queue)
                .environment(accountStore)
            let form = NSHostingView(rootView: recovery)
            window.title = "Backups"
            window.contentView = form
            window.setContentSize(form.fittingSize)
            try await capture(form, name: "Open backup")

            let sampleURL = try XCTUnwrap(DriveRecoveryResources.practice)
            let practice = DriveArchiveSheet(source: nil, library: library, store: backups, queue: queue, initialURL: sampleURL)
                .environment(accountStore)
            let practiceSheet = NSHostingView(rootView: practice)
            window.contentView = practiceSheet
            window.setContentSize(practiceSheet.fittingSize)
            try await capture(practiceSheet, name: "Practice restore")

            let creation = DriveArchiveSheet(source: .drive(snapshot, library.disk), library: library, store: backups, queue: queue)
                .environment(accountStore)
            let sheet = NSHostingView(rootView: creation)
            sheet.frame.size = sheet.fittingSize
            window.contentView = sheet
            window.setContentSize(sheet.fittingSize)
            try await capture(sheet, name: "Create encrypted backup")

            let selected = try XCTUnwrap(snapshot.items.values.first { $0.name == "Design" })
            let subset = try await DriveArchive.selectedItems([selected.id], in: snapshot)
            let selectedForm = DriveArchiveSheet(source: .drive(subset, library.disk), library: library, store: backups,
                                                 queue: queue, isSelection: true).environment(accountStore)
            let selectedSheet = NSHostingView(rootView: selectedForm)
            window.contentView = selectedSheet
            window.setContentSize(selectedSheet.fittingSize)
            try await capture(selectedSheet, name: "Back up selection")

            let note = try folder.file("Design/Color reference.txt", bytes: Data("Updated sample".utf8))
            _ = try folder.file("Design/Sketches/Proposal.txt", bytes: Data("Concept".utf8))
            let conflict = try folder.file("Receipts", bytes: Data("Folder conflict".utf8))
            let comparison = try await DriveFinderUpdate.compare([note.deletingLastPathComponent(), conflict],
                                                                 into: nil, catalog: snapshot)
            let browser = DriveBrowser(storage: library.disk, library: library, queue: queue)
            await browser.load()
            let review = NSHostingView(rootView: DriveFinderUpdateSheet(plan: comparison, model: browser))
            window.title = "Files"
            window.contentView = review
            window.setContentSize(review.fittingSize)
            try await capture(review, name: "Update from Finder")

            browser.showUsage()
            let usage = NSHostingView(rootView: DriveStorageLensView(
                model: browser,
                location: "On My Mac · Sample",
                close: {},
                reveal: { _ in }
            ))
            window.contentView = usage
            window.setContentSize(NSSize(width: 960, height: 680))
            try await capture(usage, name: "Storage")
        }

        @MainActor
        func testFindScrollsWithoutMovingFocusFromSearch() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
            let text = (1...176).map { line in
                [79, 154].contains(line) ? "Chapter \(line) — field notes" : "Chapter \(line) — Observations about birds."
            }.joined(separator: "\n") + "\n"
            let content = Data(text.utf8)
            let key = try await library.disk.store(content)
            let version = DriveVersion(date: Date(), size: Int64(content.count), blocks: [key])
            let item = DriveItem(name: "Bird guide.txt", kind: .file, versions: [version])
            let draft = DriveTextDraft(item: item, value: text)
            let view = NSHostingView(rootView: DriveDocumentEditor(model: model, draft: draft))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.title = "Edit Text"
            window.contentView = view
            window.center()
            window.orderBack(nil)
            @MainActor func first<T: NSView>(_ type: T.Type, in root: NSView, matching: (T) -> Bool) -> T? {
                if let field = root as? T, matching(field) { return field }
                for child in root.subviews {
                    if let found = first(type, in: child, matching: matching) { return found }
                }
                return nil
            }
            let editorReady = await waitUntil(timeout: .seconds(5)) {
                view.layoutSubtreeIfNeeded()
                return first(NSTextView.self, in: view) { !$0.isFieldEditor && $0.isEditable } != nil
            }
            XCTAssertTrue(editorReady, "Document editor NSTextView did not mount within timeout")
            draft.requestFind()
            draft.query = "field"
            let deadline = ContinuousClock.now + .seconds(4)
            while draft.matchCount == nil && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            window.setContentSize(view.fittingSize)
            XCTAssertEqual(draft.matchCount, 2)
            let search = try XCTUnwrap(first(NSTextField.self, in: view) { $0.isEditable })
            let editor = try XCTUnwrap(first(NSTextView.self, in: view) { !$0.isFieldEditor && $0.isEditable })
            search.selectText(nil)
            let field = try XCTUnwrap(search.currentEditor())
            let firstMatch = (text as NSString).range(of: "field")
            let lastMatch = (text as NSString).range(of: "field", options: .backwards)
            for (offset, target) in [lastMatch, firstMatch, lastMatch, firstMatch, lastMatch].enumerated() {
                // Two consecutive commands in one render pass must land on the second result.
                if offset == 0 { draft.requestFind(.next) }
                draft.requestFind(offset == 4 ? .previous : .next)
                let limit = ContinuousClock.now + .seconds(4)
                while editor.selectedRange() != target && ContinuousClock.now < limit {
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(editor.selectedRange(), target, "Wrong selection at step \(offset)")
                // A selected range can be far outside the visible document.
                let visible = window.convertToScreen(editor.convert(editor.visibleRect, to: nil))
                let match = editor.firstRect(forCharacterRange: target, actualRange: nil)
                XCTAssertTrue(visible.intersects(match), "Find selected an offscreen match at step \(offset)")
                XCTAssertTrue(window.firstResponder === field)
                XCTAssertTrue(draft.text.utf8.elementsEqual(text.utf8))
            }
            try await capture(view, name: "Find in long document")
        }

        @MainActor
        func testScopedDriveSearch() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            let suite = "ATProtoDrive.Search." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let session = BrowserSession(selectedSource: .global(.localDrive))
            try await DriveSample.seed(library.disk)
            let catalog = try await library.disk.load()
            let design = try XCTUnwrap(catalog.items.values.first { $0.name == "Design" })
            var path = BrowserPath(source: .global(.localDrive))
            path.driveFolder = design.id
            session.navigate(to: path)
            let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
            let root = DriveWorkspace(session: session, refreshToken: 0, model: model)
                .environment(AccountStore(userDefaults: preferences)).defaultAppStorage(preferences)
            let view = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 540),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.title = "On My Mac · Sample"
            window.contentView = view
            window.center()
            window.orderBack(nil)
            let loaded = await waitUntil(timeout: .seconds(5)) { model.loaded }
            XCTAssertTrue(loaded, "DriveBrowser did not finish loading within timeout")
            XCTAssertTrue(model.loaded)
            // A drive-wide search started in Design includes files in other folders.
            let field = try XCTUnwrap(catalog.items.values.first { $0.name == "Field recordings" })
            model.query.search = "August"
            let source = try XCTUnwrap(model.visible.first)
            XCTAssertEqual(source.parent, field.id)
            model.selection = [source.id]
            model.duplicate()
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while model.busy != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNil(model.problem)
            let copy = try XCTUnwrap(model.selected)
            XCTAssertNotEqual(copy.id, source.id)
            XCTAssertEqual(copy.name, "August checklist (2).txt")
            let saved = try await library.disk.load()
            XCTAssertEqual(saved.items[copy.id]?.parent, field.id)
            XCTAssertEqual(saved.revision, catalog.revision + 1)
            XCTAssertEqual(model.query.folder, design.id)
            try await capture(view, name: "Duplicate beside original")
            model.query.search = ""
            model.query.filter = .documents
            let priorFile = try XCTUnwrap(model.visible.first)
            model.selection = [priorFile.id]
            model.update("Creating folder", reveal: .added) { try [$0.createFolder(named: "Design notes", parent: design.id)] }
            let addedDeadline = ContinuousClock.now + .seconds(5)
            while model.busy != nil, ContinuousClock.now < addedDeadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.hiddenResult?.target.name, "Design notes")
            XCTAssertEqual(model.selection, [priorFile.id])
            window.setContentSize(NSSize(width: 402, height: 520))
            try await capture(view, name: "Added outside this view")
            model.query.clearFilters()
            XCTAssertNil(model.hiddenResult)
            window.setContentSize(NSSize(width: 940, height: 540))

            let sketches = try XCTUnwrap(model.visible.first { $0.name == "Sketches" })
            var nested = path
            nested.driveFolder = sketches.id
            session.navigate(to: nested)
            let navigatedToSketches = await waitUntil(timeout: .seconds(5)) { model.query.folder == sketches.id }
            XCTAssertTrue(navigatedToSketches, "DriveBrowser folder did not navigate to Sketches within timeout")
            XCTAssertEqual(model.query.folder, sketches.id)
            session.requestEnclosingFolder()
            try await capture(view, name: "Enclosing folder list")
            XCTAssertEqual(model.query.folder, design.id)
            XCTAssertEqual(model.selection, [sketches.id])
            session.goBack()
            let wentBack = await waitUntil(timeout: .seconds(5)) { model.query.folder == sketches.id }
            XCTAssertTrue(wentBack, "DriveBrowser folder did not restore Sketches on goBack")
            XCTAssertEqual(model.query.folder, sketches.id)
            session.goForward()
            let wentForward = await waitUntil(timeout: .seconds(5)) { model.query.folder == design.id && model.selection == [sketches.id] }
            XCTAssertTrue(wentForward, "DriveBrowser selection did not restore Sketches on goForward")
            XCTAssertEqual(model.selection, [sketches.id])
            preferences.set(true, forKey: "ATProtoDrive.showGrid")
            session.requestEnclosingFolder()
            try await capture(view, name: "Enclosing folder grid")
            XCTAssertNil(model.query.folder)
            XCTAssertEqual(model.selection, [design.id])
            let count = session.history.count
            session.requestEnclosingFolder()
            await Task.yield()
            RunLoop.main.run(until: Date())
            XCTAssertEqual(session.history.count, count)
            preferences.set(false, forKey: "ATProtoDrive.showGrid")
            model.query.search = "Site outline"
            let site = try XCTUnwrap(model.visible.first)
            model.selection = [site.id]
            session.requestEnclosingFolder()
            try await capture(view, name: "Enclosing folder from search")
            XCTAssertEqual(model.query.folder, design.id)
            XCTAssertEqual(model.selection, [site.id])
            XCTAssertTrue(model.query.term.isEmpty)

            model.query = DriveQuery(folder: design.id, search: ".", filter: .documents, searchInFolder: true)
            XCTAssertEqual(model.visible.count, 2)
            model.selection = Set(model.visible.map(\.id))
            session.isInspectorPresented = true
            try await capture(view, name: "Folder search")
            preferences.set(true, forKey: "ATProtoDrive.showGrid")
            model.query.searchInFolder = false
            window.appearance = NSAppearance(named: .darkAqua)
            try await capture(view, name: "All files grid")
            model.query.criterion = .large
            XCTAssertTrue(model.selection.isEmpty)
            window.setContentSize(NSSize(width: 680, height: 540))
            try await capture(view, name: "Compact filters")

            model.query = DriveQuery()
            preferences.set(false, forKey: "ATProtoDrive.showGrid")
            window.setContentSize(NSSize(width: 940, height: 620))
            let brief = try XCTUnwrap(model.visible.first { $0.name == "Project brief.txt" })
            model.selection = [brief.id]
            try await capture(view, name: "Current version")
            window.setContentSize(NSSize(width: 510, height: 620))
            try await capture(view, name: "Stacked inspector")
            XCTAssertEqual(model.selected?.id, brief.id)
            window.setContentSize(NSSize(width: 940, height: 620))
            try await capture(view, name: "Restored inspector")
            XCTAssertEqual(model.selected?.id, brief.id)
            let designFolder = try XCTUnwrap(model.visible.first { $0.name == "Design" })
            model.selection = [designFolder.id]
            window.appearance = NSAppearance(named: .aqua)
            try await capture(view, name: "Folder inspector")

            let previous = DriveItemDetails(model: model, item: brief, title: "On My Mac · Sample",
                                            layout: DriveInspectorLayout(available: window.contentLayoutRect.size),
                                            openFolder: { _ in }, reveal: { _ in }, showingPrevious: true)
            let comparison = NSHostingView(rootView: VStack(alignment: .leading, spacing: 14) {
                previous
                Spacer()
            }.padding(16).frame(width: 264, height: 580))
            window.contentView = comparison
            window.setContentSize(comparison.fittingSize)
            try await capture(comparison, name: "Previous version")
            let selected = Set(model.visible.filter { !$0.isFolder }.map(\.id))
            let form = DriveDialogView(dialog: .group(selected, parent: nil), model: model)
                .environment(BackupStore(rootDirectory: folder.root.appendingPathComponent("Backups")))
            let group = NSHostingView(rootView: form)
            window.title = "Organize files"
            window.contentView = group
            window.setContentSize(group.fittingSize)
            try await capture(group, name: "New folder with selection")

            model.query = DriveQuery(folder: design.id)
            let prompt = NSHostingView(rootView: DriveFolderPrompt(model: model, location: "On My Mac · Sample") { _ in })
            window.title = "Files"
            window.contentView = prompt
            window.setContentSize(prompt.fittingSize)
            try await capture(prompt, name: "Go to Folder")

            let draft = DriveTextDraft(item: brief, value: "Build a field guide for the birds of the North Atlantic.")
            draft.text += "\n\nFirst review on Friday.\nAdd a checklist for the field team."
            let editor = NSHostingView(rootView: DriveDocumentEditor(model: model, draft: draft))
            window.title = "Edit Text"
            window.contentView = editor
            window.setContentSize(editor.fittingSize)
            try await capture(editor, name: "Document editor")
            draft.requestFind()
            draft.query = "field"
            window.appearance = NSAppearance(named: .darkAqua)
            window.setContentSize(editor.fittingSize)
            let countDeadline = ContinuousClock.now + .seconds(4)
            while draft.matchCount == nil && ContinuousClock.now < countDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await capture(editor, name: "Document find")
            XCTAssertEqual(draft.matchCount, 2)
            XCTAssertNil(draft.matchNumber)
            draft.requestFind(.previous)
            let selectionDeadline = ContinuousClock.now + .seconds(4)
            while draft.matchNumber == nil && ContinuousClock.now < selectionDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try await capture(editor, name: "Document match")
            XCTAssertEqual(draft.matchNumber, 2)
        }

        @MainActor
        func testCompareVersions() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let disk = folder.disk
            var versions: [DriveVersion] = []
            for (index, text) in [
                "North Atlantic field guide",
                "North Atlantic field guide\n\nReview on Friday\nChapter 1 · Sandpipers\nChapter 2 · Gulls",
                "North Atlantic field guide\n\nReview on Thursday\nChapter 1 · Sandpipers\nChapter 2 · Gulls\nChapter 3 · Puffins"
            ].enumerated() {
                let data = Data(text.utf8)
                let key = try await disk.store(data)
                versions.append(DriveVersion(date: Date(timeIntervalSince1970: 1_787_760_000 + Double(index * 86400)),
                                             size: Int64(data.count), blocks: [key]))
            }
            let item = DriveItem(name: "Field guide.txt", kind: .file, versions: versions)
            let view = NSHostingView(rootView: DriveVersionComparison(disk: disk, item: item, previous: versions[1], current: versions[2]))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.title = "Compare Versions"
            window.contentView = view
            window.appearance = NSAppearance(named: .aqua)
            window.center()
            window.orderBack(nil)
            try await capture(view, name: "Compare current")
            window.appearance = NSAppearance(named: .darkAqua)
            try await capture(view, name: "Compare dark")
        }

        @MainActor
        func testRestoreReceipt() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            try await DriveSample.seed(library.disk)
            var catalog = try await library.disk.load()
            let old = try XCTUnwrap(catalog.items.values.first { $0.name == "Old drafts" })
            _ = try catalog.createFolder(named: old.name, parent: nil)
            _ = try await library.disk.save(catalog)
            let session = BrowserSession(selectedSource: .global(.localTrash))
            let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
            let suite = "ATProtoDrive.Restore." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            let root = DriveWorkspace(session: session, refreshToken: 0, model: model)
                .environment(AccountStore(userDefaults: preferences)).defaultAppStorage(preferences)
            let view = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 402, height: 520),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            window.center()
            window.orderBack(nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while !model.loaded && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.visible.map(\.id), [old.id])
            model.selection = [old.id]
            model.trashOrRestore()
            while model.busy != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            let receipt = try XCTUnwrap(model.hiddenResult)
            XCTAssertEqual(receipt.target.name, "Old drafts (2)")
            XCTAssertEqual(receipt.target.id, old.id)
            XCTAssertEqual(receipt.title(in: model.catalog, root: "On My Mac"), "Restored to On My Mac")
            try await capture(view, name: "Restored from Trash")
            window.setContentSize(NSSize(width: 800, height: 540))
            var path = BrowserPath(source: .global(.localDrive))
            path.driveFolder = receipt.target.parent
            path.driveSelection = receipt.target.id
            session.navigate(to: path)
            try await capture(view, name: "Restored item selected")
            XCTAssertEqual(model.selection, [old.id])
            XCTAssertNil(model.hiddenResult)
        }

        @MainActor
        func testMoveByKeyboard() async throws {
            try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
            let folder = try DriveTestDirectory()
            defer { folder.cleanUp() }
            let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
            try await DriveSample.seed(library.disk)
            let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
            await model.load(synchronize: false)
            let file = try XCTUnwrap(model.catalog.items.values.first { $0.name == "Site outline.md" })
            let target = try XCTUnwrap(model.catalog.items.values.first { $0.name == "Sketches" })
            model.query = DriveQuery(folder: file.parent)
            model.selection = [file.id]
            model.dialog = .move
            let form = DriveDialogView(dialog: .move, model: model)
                .environment(BackupStore(rootDirectory: folder.root.appendingPathComponent("Backups")))
            let view = NSHostingView(rootView: form)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.title = "On My Mac · Sample"
            window.contentView = view
            window.center()
            window.orderBack(nil)
            try await capture(view, name: "Move choices")
            // A background test host does not always grant the field initial focus.
            // Target its own editor without bringing the app to the foreground.
            @MainActor func field(in view: NSView) -> NSTextField? {
                if let field = view as? NSTextField, field.isEditable { return field }
                return view.subviews.lazy.compactMap { field(in: $0) }.first
            }
            let search = try XCTUnwrap(field(in: view))
            search.selectText(nil)
            let editor = try XCTUnwrap(search.currentEditor())
            XCTAssertTrue(window.firstResponder === editor)
            func press(_ code: UInt16, _ text: String) throws {
                let event = try XCTUnwrap(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: code == 125 ? [.function, .numericPad] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
                window.sendEvent(event)
            }
            try press(36, "\r")
            try press(125, "\u{F701}")
            await Task.yield()
            RunLoop.main.run(until: Date())
            try press(7, "x")
            try await capture(view, name: "No matching folders")
            XCTAssertEqual(editor.string, "x")
            try press(36, "\r")
            let noMatchSettled = await waitUntil(timeout: .seconds(5)) { model.busy == nil }
            XCTAssertTrue(noMatchSettled, "Move dialog remained busy after pressing Return with no matches")
            XCTAssertEqual(model.catalog.items[file.id]?.parent, file.parent)
            try press(51, "\u{7F}")
            try press(1, "s")
            try press(40, "k")
            let typedSK = await waitUntil(timeout: .seconds(5)) { editor.string == "sk" }
            XCTAssertTrue(typedSK, "Search field did not reflect typed 'sk' query")
            try press(125, "\u{F701}")
            try await capture(view, name: "Move to Sketches")
            XCTAssertEqual(editor.string, "sk")
            try press(36, "\r")
            let moved = await waitUntil(timeout: .seconds(5)) {
                guard model.busy == nil else { return false }
                let saved = try? await library.disk.load()
                return saved?.items[file.id]?.parent == target.id
            }
            XCTAssertTrue(moved, "Keyboard move did not persist file under Sketches within timeout")
            let saved = try await library.disk.load()
            XCTAssertEqual(saved.items[file.id]?.parent, target.id)
        }

        @MainActor
        private func capture(_ view: NSView, name: String) async throws {
            let host = try XCTUnwrap(view.window)
            var matchedWindow: SCWindow?
            let ready = await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(25)) {
                view.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                guard let content = try? await SCShareableContent.currentProcess,
                      let window = content.windows.first(where: { $0.windowID == CGWindowID(host.windowNumber) }),
                      window.frame.width > 0, window.frame.height > 0
                else {
                    return false
                }
                matchedWindow = window
                return true
            }
            XCTAssertTrue(ready, "Fixture window for \(name) did not become shareable within timeout")
            // Capture just the fixture's own window, including native materials and controls.
            let window = try XCTUnwrap(matchedWindow)
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            configuration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            configuration.ignoreShadowsSingleWindow = true
            configuration.showsCursor = false
            configuration.includeChildWindows = true
            let frame = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let image = NSBitmapImageRep(cgImage: frame)
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(data.count, 10_000)
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }
#endif

#if DEBUG
extension DrivePresentationTests {
    @MainActor
    func testLocationPicker() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ATPROTODRIVE_CAPTURE_SAMPLE"] == "1")
        let locations = DriveSidebarProjection.rows(
            accounts: [.init(did: "did:plc:example", handle: "demo.example")],
            openedRepositories: []
        )
        let root = OmniLocationPaletteView(rows: locations, current: .global(.localDrive)) { _ in }
        let view = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: .init(origin: .zero, size: view.fittingSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.center()
        window.orderBack(nil)
        try await capture(view, name: "Go to Location")
    }
}
#endif
