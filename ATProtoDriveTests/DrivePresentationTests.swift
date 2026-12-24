#if DEBUG
    import AppKit
    import Petrel
    @preconcurrency import ScreenCaptureKit
    import SwiftUI
    import XCTest
    @testable import ATProtoDrive

    /// Optional native render checks. Only the test directory, test queue and
    /// ephemeral sample are used. Recovery codes are never shown in attachments.
    final class DrivePresentationTests: XCTestCase {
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
            let personal = DriveWorkspace(session: cloudSession, refreshToken: 0, storage: remote,
                                          library: library, queue: queue, account: account)
                .environment(accountStore).environment(backups).defaultAppStorage(preferences)
            let personalView = NSHostingView(rootView: personal)
            window.toolbar = nil
            window.title = "My Drive · Test account"
            window.contentView = personalView
            window.setContentSize(NSSize(width: 900, height: 548))
            try await capture(personalView, name: "Offline My Drive")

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
            let cloudUsage = try await DriveUsage.measure(deleting.catalog)
            let cloudStorage = NSHostingView(rootView: DriveUsageSheet(catalog: deleting.catalog, location: "My Drive", usage: cloudUsage,
                                                                       model: deleting, reveal: { _ in }))
            window.contentView = cloudStorage
            window.setContentSize(cloudStorage.fittingSize)
            try await capture(cloudStorage, name: "Storage of My Drive")
            let old = deleting.versions(olderThan: 90)
            for deletion in [DriveDeletion.trash(Set((0..<12).map { _ in UUID() }), holding: []), .versions(days: 90, old)] {
                deleting.deletion = deletion
                try await Task.sleep(for: .milliseconds(600))
                XCTAssertNotNil(window.attachedSheet)
                try await capture(cloudStorage, name: deletion.title)
                deleting.deletion = nil
                try await Task.sleep(for: .milliseconds(600))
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
                while model.busy != nil { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertTrue(model.rolledBack)
                let repair = NSHostingView(rootView: DriveRepairView(model: model, isSheet: model.loaded))
                window.contentView = repair
                try await Task.sleep(for: .milliseconds(400))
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

            let report = try await DriveUsage.measure(snapshot)
            let usage = NSHostingView(rootView: DriveUsageSheet(catalog: snapshot, location: "On My Mac · Sample", usage: report, reveal: { _ in }))
            window.contentView = usage
            window.setContentSize(NSSize(width: 524, height: 568))
            try await capture(usage, name: "Storage")
        }

        @MainActor
        private func capture(_ view: NSView, name: String) async throws {
            // Allow the SwiftUI task to load its catalog and AppKit to lay out table rows.
            try await Task.sleep(for: .milliseconds(450))
            let host = try XCTUnwrap(view.window)
            // Capture just the fixture's own window, including native materials and controls.
            let content = try await SCShareableContent.currentProcess
            let window = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(host.windowNumber) })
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
