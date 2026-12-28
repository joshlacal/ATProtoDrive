import Foundation
import Testing
@testable import ATProtoDrive

struct DriveStudioTests {
    @Test func markdownParserHandlesHeadingsListsCodeBlocksAndBlockquotes() {
        let source = """
        # Release Notes — v2.4.0

        ## Highlights
        - Added incremental snapshot diffing.
        - Improved APFS clone speed.

        1. First step
        2. Second step

        > Encrypted at rest with AES-256-GCM.

        ```swift
        let version = 2
        ```

        ---

        Final paragraph line.
        """
        let blocks = DriveMarkdownParser.parse(source)
        #expect(blocks == [
            .heading(level: 1, text: "Release Notes — v2.4.0"),
            .heading(level: 2, text: "Highlights"),
            .bulletList(["Added incremental snapshot diffing.", "Improved APFS clone speed."]),
            .orderedList(["First step", "Second step"]),
            .blockquote("Encrypted at rest with AES-256-GCM."),
            .codeBlock(language: "swift", code: "let version = 2"),
            .thematicBreak,
            .paragraph("Final paragraph line.")
        ])
    }

    @Test func jsonFormatterFormatsValidJSONAndReportsErrors() {
        let valid = DriveJSONFormatter.parse(#"{"b":2,"a":[true,"ok",null]}"#)
        switch valid {
        case .valid(let prettyText, let root):
            #expect(prettyText.contains("\"a\""))
            #expect(prettyText.contains("\"b\" : 2") || prettyText.contains("\"b\": 2"))
            if case .object(let children) = root.kind {
                #expect(children.map(\.key) == ["a", "b"])
            } else {
                Issue.record("Expected root JSON object")
            }
        case .invalid(let message):
            Issue.record("Expected valid JSON, got error: \(message)")
        }

        let invalid = DriveJSONFormatter.parse(#"{"broken": "#)
        if case .valid = invalid {
            Issue.record("Expected invalid JSON result")
        }
    }

    @Test func moveTreeBuildsHierarchyExcludesTrashedAndSelectedDescendantsAndFilters() throws {
        var catalog = DriveCatalog()
        let projects = try catalog.createFolder(named: "Projects", parent: nil)
        let specs = try catalog.createFolder(named: "Specs", parent: projects)
        let nested = try catalog.createFolder(named: "Nested", parent: specs)
        let archive = try catalog.createFolder(named: "Archive", parent: nil)
        let trashed = try catalog.createFolder(named: "Old", parent: nil)
        try catalog.trash([trashed])

        let build = DriveMoveTreeBuild.build(in: catalog, selection: [specs], rootName: "On My Mac")
        #expect(build.conflictingName == nil)
        let root = try #require(build.root)
        #expect(root.isSelectable) // specs is inside Projects, so root is a valid destination

        // Trashed folder and selected folder + its descendant must be excluded.
        let allExpanded: Set<String> = [DriveMoveTreeNode.rootID, projects.uuidString, archive.uuidString]
        let rows = build.flattenedVisible(expanded: allExpanded, filter: "")
        let folderIDs = Set(rows.compactMap(\.node.folder))
        #expect(folderIDs.contains(projects))
        #expect(folderIDs.contains(archive))
        #expect(!folderIDs.contains(specs))
        #expect(!folderIDs.contains(nested))
        #expect(!folderIDs.contains(trashed))

        // Projects is the current parent of specs, so it is shown as non-selectable container.
        let projectsRow = try #require(rows.first(where: { $0.node.folder == projects }))
        #expect(!projectsRow.node.isSelectable)

        // Filtering auto-expands matching branches.
        let filtered = build.flattenedVisible(expanded: [], filter: "Arch")
        #expect(filtered.map(\.node.name) == ["On My Mac", "Archive"])
    }

    @MainActor @Test func draftMarkSavedAndRevertTrackDirtyState() {
        let item = DriveItem(name: "notes.md", kind: .file, versions: [])
        let draft = DriveTextDraft(item: item, value: "# Hello")
        #expect(!draft.changed)
        draft.text = "# Hello\nWorld"
        #expect(draft.changed)

        draft.revert()
        #expect(!draft.changed)
        #expect(draft.text == "# Hello")

        draft.text = "# Updated"
        #expect(draft.changed)
        draft.markSaved(item: item, value: "# Updated")
        #expect(!draft.changed)
    }

    @MainActor @Test func inlineStudioSaveKeepsStageOpenAndUpdatesBaseline() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let seeded = try await DriveFiles.text("# Draft", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let item = try #require(seeded.catalog.items.values.first)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.selection = [item.id]
        browser.edit(item)

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(browser.dialog == nil)
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected inline Document Studio stage")
            return
        }
        #expect(draft.text == "# Draft")
        draft.text = "# Draft v2\nUpdated"
        #expect(draft.changed)

        browser.saveText(draft.text, name: draft.filename, id: draft.item?.id)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Studio remains open with clean baseline and incremented version count.
        #expect(browser.stage == .document(draft))
        #expect(!draft.changed)
        #expect(draft.item?.versions.count == 2)

        browser.closeStage()
        #expect(browser.stage == nil)
    }

    @MainActor @Test func dirtyDraftGuardsEditQuickLookNewDocumentAndRailSpaceOnActiveItem() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("# Draft", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let readme = try #require(first.catalog.items.values.first)
        let second = try await DriveFiles.text("# Notes", named: "NOTES.md", parent: nil, catalog: first.catalog, storage: disk)
        let notes = try #require(second.selection.first.flatMap { second.catalog.items[$0] })

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.requestEdit(readme)

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected inline Document Studio stage")
            return
        }
        draft.text = "# Draft with unsaved changes"
        #expect(browser.stage?.isDirty == true)

        // Guard edit of another document
        browser.requestEdit(notes)
        #expect(browser.pendingStageTransition == .edit(notes))
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()
        #expect(browser.pendingStageTransition == nil)

        // Guard Quick Look of another document
        #expect(browser.requestQuickLook(notes))
        #expect(browser.pendingStageTransition == .quickLook(notes))
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()

        // Guard New -> Text Document…
        browser.requestNewTextDocument()
        #expect(browser.pendingStageTransition == .newTextDocument)
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()

        // Guard pressing Space on the currently edited active item
        browser.requestRailSpace(readme)
        #expect(browser.pendingStageTransition == .railSpace(readme))
        #expect(browser.stage == .document(draft))

        // Discarding completes the pending Quick-Preview transition
        browser.discardAndContinuePendingStageTransition()
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.pendingStageTransition == nil)
        #expect(browser.stage == .quickPreview(readme))
        browser.closeStage()
    }

    @MainActor @Test func saveAndContinuePersistsDraftBeforeCompletingStageTransition() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("# Draft", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let readme = try #require(first.catalog.items.values.first)
        let second = try await DriveFiles.text("# Notes", named: "NOTES.md", parent: nil, catalog: first.catalog, storage: disk)
        let notes = try #require(second.selection.first.flatMap { second.catalog.items[$0] })

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.requestEdit(readme)

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected Document Studio stage for README.md")
            return
        }
        draft.text = "# Saved before switching"
        browser.requestEdit(notes)
        #expect(browser.pendingStageTransition == .edit(notes))

        browser.saveAndContinuePendingStageTransition()
        while (browser.busy != nil || browser.stage?.itemID != notes.id) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(browser.pendingStageTransition == nil)
        #expect(browser.stage?.itemID == notes.id)
        #expect(browser.catalog.items[readme.id]?.versions.count == 2)
        browser.closeStage()
    }

    @MainActor @Test func requestNewTextDocumentReplacesCleanEditorStageImmediately() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let seeded = try await DriveFiles.text("# Clean", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let readme = try #require(seeded.catalog.items.values.first)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.requestEdit(readme)

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.stage?.isDirty == false)

        browser.requestNewTextDocument()
        #expect(browser.pendingStageTransition == nil)
        guard case .document(let newDraft) = browser.stage else {
            Issue.record("Expected fresh untitled Document Studio stage")
            return
        }
        #expect(newDraft.item == nil)
        #expect(newDraft.text.isEmpty)
        browser.closeStage()
    }

    @MainActor @Test func dirtyDraftInterceptsSidebarSourceSwitchViaBrowserSession() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let seeded = try await DriveFiles.text("# Draft", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let readme = try #require(seeded.catalog.items.values.first)

        let session = BrowserSession(selectedSource: .global(.localDrive))
        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        browser.onSessionNavigation = { [weak session] transition in
            session?.performNavigation(transition)
        }
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: browser.windowID) { [weak browser] transition in
            guard let browser else { return true }
            return browser.requestSessionNavigation(transition)
        }

        await browser.load()
        browser.requestEdit(readme)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected Document Studio stage")
            return
        }
        draft.text = "# Unsaved before sidebar switch"

        // Switching sidebar source is intercepted while dirty
        session.selectSource(.global(.recovery))
        #expect(session.selectedSource == .global(.localDrive))
        #expect(browser.pendingStageTransition == .sessionNavigation(.selectSource(.global(.recovery))))
        #expect(browser.stage == .document(draft))

        // Cancelling keeps both the source and dirty draft intact
        browser.cancelPendingStageTransition()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(browser.stage == .document(draft))

        // Confirming discard closes the stage and completes the source switch
        session.selectSource(.global(.recovery))
        browser.discardAndContinuePendingStageTransition()
        #expect(browser.stage == nil)
        #expect(browser.pendingStageTransition == nil)
        #expect(session.selectedSource == .global(.recovery))
    }

    @MainActor @Test func dirtyNewDocumentInNestedFolderGuardsSidebarGoToLocation() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk

        var catalog = DriveCatalog()
        let projectsID = try catalog.createFolder(named: "Projects", parent: nil)
        let notesID = try catalog.createFolder(named: "Notes", parent: projectsID)
        _ = try await disk.save(catalog)

        let session = BrowserSession(selectedSource: .global(.localDrive))
        var nestedPath = BrowserPath(source: .global(.localDrive))
        nestedPath.driveFolder = notesID
        nestedPath.driveSection = DriveSection.files.rawValue
        session.navigate(to: nestedPath)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: notesID, section: .files)

        browser.onSessionNavigation = { [weak session] transition in
            session?.performNavigation(transition)
        }
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: browser.windowID) { [weak browser] transition in
            guard let browser else { return true }
            return browser.requestSessionNavigation(transition)
        }

        browser.requestNewTextDocument()
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected new Document Studio draft")
            return
        }
        draft.name = "Plan.md"
        draft.text = "Unsaved nested draft"
        #expect(browser.stage?.isDirty == true)

        let originalHistory = session.history
        let originalIndex = session.historyIndex

        // Real sidebar path (`DriveSidebarView` -> `session.goToLocation`) across local destinations
        for destination: BrowserSource in [
            .global(.localRecent),
            .global(.localStarred),
            .global(.localTrash),
            .global(.localDrive)
        ] {
            session.goToLocation(destination)
            #expect(session.selectedSource == .global(.localDrive))
            #expect(session.path == nestedPath)
            #expect(session.history == originalHistory)
            #expect(session.historyIndex == originalIndex)
            #expect(browser.query.folder == notesID)
            #expect(browser.query.section == .files)
            #expect(browser.pendingStageTransition == .sessionNavigation(.goToLocation(destination)))
            #expect(browser.stage == .document(draft))

            // Cancel keeps original source, folder, history and dirty draft intact
            browser.cancelPendingStageTransition()
            #expect(browser.pendingStageTransition == nil)
            #expect(session.selectedSource == .global(.localDrive))
            #expect(session.path == nestedPath)
            #expect(session.history == originalHistory)
            #expect(session.historyIndex == originalIndex)
            #expect(browser.query.folder == notesID)
            #expect(browser.query.section == .files)
            #expect(browser.stage == .document(draft))
            #expect(draft.text == "Unsaved nested draft")
        }

        // Save & Continue saves into the original nested folder, then completes goToLocation preserving history
        session.goToLocation(.global(.localRecent))
        #expect(browser.pendingStageTransition == .sessionNavigation(.goToLocation(.global(.localRecent))))
        browser.saveAndContinuePendingStageTransition()

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let savedItem = try #require(browser.catalog.items.values.first { $0.name == "Plan.md" })
        #expect(savedItem.parent == notesID)
        #expect(browser.stage == nil)
        #expect(browser.pendingStageTransition == nil)
        #expect(session.selectedSource == .global(.localRecent))
        #expect(session.path == BrowserPath(source: .global(.localRecent)))
        #expect(session.history == originalHistory + [BrowserPath(source: .global(.localRecent))])
        #expect(session.historyIndex == originalHistory.count)
        #expect(session.canGoBack)
    }

    @MainActor @Test func dirtyDraftGuardsCrossSourceBackAndForwardNavigation() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk

        var catalog = DriveCatalog()
        let notesID = try catalog.createFolder(named: "Notes", parent: nil)
        _ = try await disk.save(catalog)

        // Build cross-source history: [Recent, On My Mac/Notes, Starred] positioned at On My Mac/Notes
        let session = BrowserSession(selectedSource: .global(.localRecent))
        var nestedPath = BrowserPath(source: .global(.localDrive))
        nestedPath.driveFolder = notesID
        nestedPath.driveSection = DriveSection.files.rawValue
        session.navigate(to: nestedPath)
        session.goToLocation(.global(.localStarred))
        session.goBack()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(session.path == nestedPath)
        #expect(session.historyIndex == 1)
        #expect(session.canGoBack)
        #expect(session.canGoForward)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.navigate(to: notesID, section: .files)

        browser.onSessionNavigation = { [weak session] transition in
            session?.performNavigation(transition)
        }
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: browser.windowID) { [weak browser] transition in
            guard let browser else { return true }
            return browser.requestSessionNavigation(transition)
        }

        browser.requestNewTextDocument()
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected new Document Studio draft")
            return
        }
        draft.text = "Unsaved cross-source history draft"

        let originalHistory = session.history

        // Cross-source Back is intercepted before mutating historyIndex or selectedSource
        session.goBack()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(session.path == nestedPath)
        #expect(session.history == originalHistory)
        #expect(session.historyIndex == 1)
        #expect(browser.query.folder == notesID)
        #expect(browser.pendingStageTransition == .sessionNavigation(.goBack))
        #expect(browser.stage == .document(draft))

        browser.cancelPendingStageTransition()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(session.historyIndex == 1)
        #expect(browser.stage == .document(draft))

        // Cross-source Forward is intercepted before mutating historyIndex or selectedSource
        session.goForward()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(session.path == nestedPath)
        #expect(session.history == originalHistory)
        #expect(session.historyIndex == 1)
        #expect(browser.query.folder == notesID)
        #expect(browser.pendingStageTransition == .sessionNavigation(.goForward))
        #expect(browser.stage == .document(draft))

        // Confirming discard closes stage and advances Forward cleanly without mutating history array
        browser.discardAndContinuePendingStageTransition()
        #expect(browser.stage == nil)
        #expect(browser.pendingStageTransition == nil)
        #expect(session.selectedSource == .global(.localStarred))
        #expect(session.path == BrowserPath(source: .global(.localStarred)))
        #expect(session.history == originalHistory)
        #expect(session.historyIndex == 2)
    }
}
