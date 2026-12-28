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

    @Test func markdownLinkPolicyAllowsOnlySafeSchemes() throws {
        let allowed = [
            "https://example.com/docs",
            "http://example.com",
            "mailto:user@example.com",
            "HTTPS://EXAMPLE.COM/Path",
            "HtTp://example.com/page",
            "Mailto:User@Example.com"
        ]
        for raw in allowed {
            let url = try #require(URL(string: raw))
            #expect(DriveMarkdownLinkPolicy.isAllowed(url), "Expected \(raw) to be allowed")
        }

        let disallowed = [
            "file:///etc/passwd",
            "smb://fileserver.local/share",
            "javascript:alert(1)",
            "shortcuts://run-shortcut?name=Exploit",
            "tel:+15551234567",
            "relative/path.md",
            "/etc/passwd",
            "#section",
            "//evil.example/path"
        ]
        for raw in disallowed {
            let url = try #require(URL(string: raw))
            #expect(!DriveMarkdownLinkPolicy.isAllowed(url), "Expected \(raw) to be rejected")
        }
    }

    @Test func inlineAttributedStringSanitizesDisallowedLinksAndPreservesVisibleText() throws {
        let allowedMarkdown = "Visit [Docs](https://example.com), [Legacy](http://example.org), [Upper](HTTPS://EXAMPLE.NET/path), and [Email](Mailto:team@example.com)."
        let allowedAttributed = try #require(DriveMarkdownParser.inlineAttributedString(allowedMarkdown))
        #expect(String(allowedAttributed.characters) == "Visit Docs, Legacy, Upper, and Email.")
        let allowedLinks = allowedAttributed.runs[\.link].compactMap { url, range -> (label: String, destination: String)? in
            guard let url else { return nil }
            return (String(allowedAttributed[range].characters), url.absoluteString)
        }
        #expect(allowedLinks.map(\.label) == ["Docs", "Legacy", "Upper", "Email"])
        #expect(allowedLinks.map { $0.destination.lowercased() } == [
            "https://example.com",
            "http://example.org",
            "https://example.net/path",
            "mailto:team@example.com"
        ])

        let disallowedMarkdown = "Blocked: [Local](file:///etc/passwd), [Share](smb://server/share), [Script](javascript:alert(1)), [Shortcut](shortcuts://run-shortcut?name=Test), [Relative](docs/readme.md), [Root](/etc/passwd), [Anchor](#top)."
        let disallowedAttributed = try #require(DriveMarkdownParser.inlineAttributedString(disallowedMarkdown))
        #expect(String(disallowedAttributed.characters) == "Blocked: Local, Share, Script, Shortcut, Relative, Root, Anchor.")
        let remainingDisallowedLinks = disallowedAttributed.runs[\.link].compactMap(\.0)
        #expect(remainingDisallowedLinks.isEmpty)

        let mixedMarkdown = "Safe [Site](https://example.com) and unsafe [Open](file:///Applications/Calculator.app)."
        let mixedAttributed = try #require(DriveMarkdownParser.inlineAttributedString(mixedMarkdown))
        #expect(String(mixedAttributed.characters) == "Safe Site and unsafe Open.")
        let mixedLinks = mixedAttributed.runs[\.link].compactMap { url, range -> (label: String, destination: String)? in
            guard let url else { return nil }
            return (String(mixedAttributed[range].characters), url.absoluteString)
        }
        #expect(mixedLinks.map(\.label) == ["Site"])
        #expect(mixedLinks.map(\.destination) == ["https://example.com"])

        let malformedMarkdown = "Malformed [broken](not a valid url and [empty]()."
        if let malformedAttributed = DriveMarkdownParser.inlineAttributedString(malformedMarkdown) {
            #expect(malformedAttributed.runs[\.link].compactMap(\.0).isEmpty)
        }
    }

    @Test func parseRenderedSanitizesDisallowedLinksAcrossBlocks() async {
        let source = """
        # [Safe](https://example.com) and [Unsafe](file:///etc/passwd)

        Read [Docs](http://example.org/docs), [Upper](HTTPS://EXAMPLE.NET/path), [Share](smb://server/share), and [Relative](docs/readme.md).

        - [Mail](mailto:team@example.com)
        - [Shortcut](shortcuts://run-shortcut?name=Exploit)

        1. [Web](https://example.com/step)
        2. [Call](tel:+15551234567) and [Anchor](#top)

        > [Contact](Mailto:security@example.com) or [JS](javascript:alert(1))
        """
        let rendered = await Task.detached(priority: .userInitiated) {
            DriveMarkdownParser.parseRendered(source)
        }.value

        #expect(rendered.count == 5)
        guard case .heading(let level, let heading) = rendered[0],
              case .paragraph(let paragraph) = rendered[1],
              case .bulletList(let bullets) = rendered[2],
              case .orderedList(let ordered) = rendered[3],
              case .blockquote(let quote) = rendered[4] else {
            Issue.record("Unexpected rendered block structure")
            return
        }

        func extractedLinks(in attributed: AttributedString) -> [(label: String, destination: String)] {
            attributed.runs[\.link].compactMap { url, range -> (label: String, destination: String)? in
                guard let url else { return nil }
                return (label: String(attributed[range].characters), destination: url.absoluteString.lowercased())
            }
        }

        #expect(level == 1)
        #expect(String(heading.characters) == "Safe and Unsafe")
        let headingLinks = extractedLinks(in: heading)
        #expect(headingLinks.map(\.label) == ["Safe"])
        #expect(headingLinks.map(\.destination) == ["https://example.com"])

        #expect(String(paragraph.characters) == "Read Docs, Upper, Share, and Relative.")
        let paragraphLinks = extractedLinks(in: paragraph)
        #expect(paragraphLinks.map(\.label) == ["Docs", "Upper"])
        #expect(paragraphLinks.map(\.destination) == ["http://example.org/docs", "https://example.net/path"])

        #expect(bullets.count == 2)
        #expect(String(bullets[0].characters) == "Mail")
        let firstBulletLinks = extractedLinks(in: bullets[0])
        #expect(firstBulletLinks.map(\.label) == ["Mail"])
        #expect(firstBulletLinks.map(\.destination) == ["mailto:team@example.com"])
        #expect(String(bullets[1].characters) == "Shortcut")
        #expect(extractedLinks(in: bullets[1]).isEmpty)

        #expect(ordered.count == 2)
        #expect(String(ordered[0].characters) == "Web")
        let firstOrderedLinks = extractedLinks(in: ordered[0])
        #expect(firstOrderedLinks.map(\.label) == ["Web"])
        #expect(firstOrderedLinks.map(\.destination) == ["https://example.com/step"])
        #expect(String(ordered[1].characters) == "Call and Anchor")
        #expect(extractedLinks(in: ordered[1]).isEmpty)

        #expect(String(quote.characters) == "Contact or JS")
        let quoteLinks = extractedLinks(in: quote)
        #expect(quoteLinks.map(\.label) == ["Contact"])
        #expect(quoteLinks.map(\.destination) == ["mailto:security@example.com"])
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

    @MainActor @Test func draftCachesLineCountRevisionsAndByteExactChanges() {
        let item = DriveItem(name: "notes.md", kind: .file, versions: [])
        let draft = DriveTextDraft(item: item, value: "")
        #expect(draft.lineCount == 1)
        #expect(draft.textRevision == 0)
        #expect(draft.savedRevision == 0)
        #expect(!draft.hasTextChanges)
        #expect(!draft.changed)

        draft.text = "first\nsecond\nthird"
        #expect(draft.lineCount == 3)
        #expect(draft.textRevision == 1)
        #expect(draft.hasTextChanges)
        #expect(draft.changed)

        // Assigning identical bytes is a no-op for revision tracking.
        draft.text = "first\nsecond\nthird"
        #expect(draft.textRevision == 1)

        // Trailing newline and CRLF line endings count accurately.
        draft.text = "a\r\nb\r\n"
        #expect(draft.lineCount == 3)
        #expect(draft.textRevision == 2)

        // Multi-byte Unicode scalars and emoji clusters count newlines without grapheme decoding.
        draft.text = "Café\n👩‍💻\n🇺🇸"
        #expect(draft.lineCount == 3)
        #expect(draft.textRevision == 3)

        draft.revert()
        #expect(draft.text == "")
        #expect(draft.lineCount == 1)
        #expect(draft.textRevision == 4)
        #expect(!draft.hasTextChanges)
        #expect(!draft.changed)

        // Canonically equivalent UTF-8 representations with different bytes must stay dirty.
        let unicodeDraft = DriveTextDraft(item: item, value: "Café")
        #expect(unicodeDraft.lineCount == 1)
        #expect(!unicodeDraft.hasTextChanges)
        #expect(!unicodeDraft.changed)

        unicodeDraft.text = "Cafe\u{301}"
        #expect(unicodeDraft.textRevision == 1)
        #expect(unicodeDraft.hasTextChanges)
        #expect(unicodeDraft.changed)

        unicodeDraft.markSaved(item: item, value: "Cafe\u{301}")
        #expect(unicodeDraft.savedRevision == 1)
        #expect(!unicodeDraft.hasTextChanges)
        #expect(!unicodeDraft.changed)
    }

    @Test func markdownParserBuildsSendablePreRenderedBlocksOffMainActor() async {
        let source = """
        # Title with **bold**

        A paragraph with `code` and *emphasis*.

        - Item **one**
        - Item two

        1. First `step`

        > Quoted *text*

        ```json
        {"ok": true}
        ```

        ---
        """

        let rendered = await Task.detached(priority: .userInitiated) {
            DriveMarkdownParser.parseRendered(source)
        }.value

        #expect(rendered.count == 7)
        guard case .heading(let level, let headingText) = rendered[0] else {
            Issue.record("Expected heading block at index 0")
            return
        }
        #expect(level == 1)
        #expect(String(headingText.characters) == "Title with bold")

        guard case .paragraph(let paragraphText) = rendered[1] else {
            Issue.record("Expected paragraph block at index 1")
            return
        }
        #expect(String(paragraphText.characters) == "A paragraph with code and emphasis.")

        guard case .bulletList(let bullets) = rendered[2] else {
            Issue.record("Expected bulletList block at index 2")
            return
        }
        #expect(bullets.map { String($0.characters) } == ["Item one", "Item two"])

        guard case .orderedList(let ordered) = rendered[3] else {
            Issue.record("Expected orderedList block at index 3")
            return
        }
        #expect(ordered.map { String($0.characters) } == ["First step"])

        guard case .blockquote(let quote) = rendered[4] else {
            Issue.record("Expected blockquote block at index 4")
            return
        }
        #expect(String(quote.characters) == "Quoted text")

        #expect(rendered[5] == .codeBlock(language: "json", code: "{\"ok\": true}"))
        #expect(rendered[6] == .thematicBreak)
    }

    @Test func jsonFormatterModeScopedParsingAndFlattenedVisibleRows() throws {
        let source = #"{"b":2,"a":[true,{"nested":"ok"}],"empty":{}}"#

        let formattedResult = DriveJSONFormatter.parse(source, mode: .formatted)
        guard case .formatted(let prettyText) = formattedResult else {
            Issue.record("Expected formatted JSON output")
            return
        }
        #expect(prettyText.contains("\"a\""))
        #expect(prettyText.contains("\"nested\""))

        let treeResult = DriveJSONFormatter.parse(source, mode: .tree)
        guard case .tree(let root) = treeResult else {
            Issue.record("Expected tree JSON output")
            return
        }

        // Collapsed root shows only the root row.
        let collapsedRows = root.flattenedVisible(expanded: [])
        #expect(collapsedRows.map(\.id) == ["$"])
        #expect(collapsedRows[0].depth == 0)
        #expect(collapsedRows[0].isExpandable)
        #expect(!collapsedRows[0].isExpanded)

        // Expanded root shows direct sorted children; empty container is not expandable.
        let rootExpandedRows = root.flattenedVisible(expanded: ["$"])
        #expect(rootExpandedRows.map(\.id) == ["$", "$.a", "$.b", "$.empty"])
        #expect(rootExpandedRows.map(\.depth) == [0, 1, 1, 1])
        let emptyRow = try #require(rootExpandedRows.first(where: { $0.id == "$.empty" }))
        #expect(!emptyRow.isExpandable)

        // Expanding nested array and object reveals their descendants at incremented depths.
        let nestedRows = root.flattenedVisible(expanded: ["$", "$.a", "$.a[1]"])
        #expect(nestedRows.map(\.id) == ["$", "$.a", "$.a[0]", "$.a[1]", "$.a[1].nested", "$.b", "$.empty"])
        #expect(nestedRows.map(\.depth) == [0, 1, 2, 2, 3, 1, 1])

        // Invalid and empty JSON report errors in both modes.
        for mode in DriveJSONPreviewMode.allCases {
            if case .invalid = DriveJSONFormatter.parse(#"{"broken": "#, mode: mode) {
                // expected
            } else {
                Issue.record("Expected invalid JSON error for mode \(mode)")
            }
            if case .invalid = DriveJSONFormatter.parse("   ", mode: mode) {
                // expected
            } else {
                Issue.record("Expected empty JSON error for mode \(mode)")
            }
        }
    }

    @MainActor @Test func dirtyDraftGuardsRevertQuickLookEditPreviewAndClose() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("Original body", named: "README.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let second = try await DriveFiles.text("Second body", named: "Notes.md", parent: nil, catalog: first.catalog, storage: disk)
        let readme = try #require(second.catalog.items.values.first(where: { $0.name == "README.md" }))
        let notes = try #require(second.catalog.items.values.first(where: { $0.name == "Notes.md" }))

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()
        browser.selection = [readme.id]
        browser.edit(readme)

        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected Document Studio stage")
            return
        }
        draft.text = "Unsaved edits"
        browser.recordError("Temporary save failure", in: .studio(saveFailure: true))

        // Revert requires confirmation; canceling preserves edits.
        browser.requestRevertDraft()
        #expect(browser.pendingStageTransition == .revertDraft)
        #expect(draft.text == "Unsaved edits")
        browser.cancelPendingStageTransition()
        #expect(browser.pendingStageTransition == nil)
        #expect(draft.text == "Unsaved edits")

        // Confirming revert restores original text and clears .studio error.
        browser.requestRevertDraft()
        browser.discardAndContinuePendingStageTransition()
        #expect(browser.pendingStageTransition == nil)
        #expect(draft.text == "Original body")
        #expect(!draft.changed)
        #expect(browser.studioProblem == nil)
        #expect(!browser.studioSaveFailed)

        // Dirty again: pressing Space / Quick Look on the SAME active item prompts instead of overwriting stage.
        draft.text = "Edited again"
        #expect(browser.quickLook(readme))
        #expect(browser.pendingStageTransition == .quickLook(readme))
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()
        #expect(draft.text == "Edited again")

        // Edit, openInlinePreview, and closeStage all gate while dirty.
        browser.edit(notes)
        #expect(browser.pendingStageTransition == .edit(notes))
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()

        browser.openInlinePreview(for: notes)
        #expect(browser.pendingStageTransition == .openInlinePreview(notes))
        #expect(browser.stage == .document(draft))
        browser.cancelPendingStageTransition()

        browser.requestCloseStage()
        #expect(browser.pendingStageTransition == .close)
        #expect(browser.stage == .document(draft))
        browser.discardAndContinuePendingStageTransition()
        #expect(browser.stage == nil)
    }

    @MainActor @Test func cleanDraftAndQuickPreviewNeverPromptOnTransitions() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let first = try await DriveFiles.text("Clean body", named: "Clean.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let second = try await DriveFiles.text("Other body", named: "Other.md", parent: nil, catalog: first.catalog, storage: disk)
        let cleanItem = try #require(second.catalog.items.values.first(where: { $0.name == "Clean.md" }))
        let otherItem = try #require(second.catalog.items.values.first(where: { $0.name == "Other.md" }))

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        defer { browser.clearPreview() }
        await browser.load()

        browser.edit(cleanItem)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.stage?.isDirty == false)

        // Clean draft transitions without confirmation.
        browser.openInlinePreview(for: otherItem)
        #expect(browser.pendingStageTransition == nil)
        #expect(browser.stage?.isQuickPreview == true)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Quick preview transitions without confirmation.
        browser.requestCloseStage()
        #expect(browser.pendingStageTransition == nil)
        #expect(browser.stage == nil)
    }

    @MainActor @Test func dirtyDraftGuardsNavigateAndSidebarSourceSwitch() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        var seeded = DriveCatalog()
        let projectsID = try seeded.createFolder(named: "Projects", parent: nil)
        _ = try await disk.save(seeded)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()
        browser.newTextDocument()
        guard case .document(let draft) = browser.stage else {
            Issue.record("Expected new document draft")
            return
        }
        draft.text = "Unsaved note"

        // In-drive folder navigation defers while dirty.
        browser.navigate(to: projectsID, section: .files)
        #expect(browser.pendingStageTransition == .navigate(folder: projectsID, section: .files, selecting: nil))
        #expect(browser.query.folder == nil)
        #expect(browser.stage == .document(draft))

        // Confirming closes stage and completes navigation.
        browser.discardAndContinuePendingStageTransition()
        #expect(browser.stage == nil)
        #expect(browser.query.folder == projectsID)

        // Sidebar source switching defers via BrowserSession.navigationGuard while dirty.
        let session = BrowserSession(selectedSource: .global(.localDrive))
        browser.navigate(to: nil, section: .files)
        browser.newTextDocument()
        guard case .document(let secondDraft) = browser.stage else {
            Issue.record("Expected second draft")
            return
        }
        secondDraft.text = "Keep me safe"

        browser.onSessionNavigation = { [weak session] transition in
            session?.performNavigation(transition)
        }
        session.navigationGuard = BrowserSession.NavigationGuard(ownerID: browser.windowID) { [weak browser] transition in
            guard let browser else { return true }
            return browser.requestSessionNavigation(transition)
        }

        session.selectSource(.global(.recovery))
        #expect(session.selectedSource == .global(.localDrive))
        #expect(browser.pendingStageTransition == .sessionNavigation(.selectSource(.global(.recovery))))
        #expect(browser.stage == .document(secondDraft))

        browser.cancelPendingStageTransition()
        #expect(session.selectedSource == .global(.localDrive))
        #expect(secondDraft.text == "Keep me safe")

        session.goToLocation(.global(.localTrash))
        #expect(session.selectedSource == .global(.localDrive))
        #expect(browser.pendingStageTransition == .sessionNavigation(.goToLocation(.global(.localTrash))))

        browser.discardAndContinuePendingStageTransition()
        #expect(browser.stage == nil)
        #expect(session.selectedSource == .global(.localTrash))

        if session.navigationGuard?.ownerID == browser.windowID {
            session.navigationGuard = nil
        }
        #expect(session.navigationGuard == nil)
    }

    @MainActor @Test func newTextDraftPinsTargetFolderForSaveAndSaveCopy() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        var catalog = DriveCatalog()
        let alphaID = try catalog.createFolder(named: "Alpha", parent: nil)
        let betaID = try catalog.createFolder(named: "Beta", parent: nil)
        _ = try await disk.save(catalog)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()

        // Create draft inside Alpha, then change live query.folder to Beta.
        browser.navigate(to: alphaID, section: .files)
        browser.newTextDocument()
        guard case .document(let alphaDraft) = browser.stage else {
            Issue.record("Expected new document draft in Alpha")
            return
        }
        #expect(alphaDraft.targetFolder == alphaID)
        alphaDraft.name = "AlphaNote.md"
        alphaDraft.text = "Created in Alpha"
        browser.query.folder = betaID

        browser.saveText(alphaDraft.text, name: alphaDraft.filename, id: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let savedAlpha = try #require(browser.catalog.items.values.first(where: { $0.name == "AlphaNote.md" }))
        #expect(savedAlpha.parent == alphaID)

        // Save as Copy also respects pinned targetFolder rather than live query.folder.
        browser.saveTextCopy("Copied from Alpha", name: alphaDraft.name)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let copiedAlpha = try #require(browser.catalog.items.values.first(where: { $0.name == "AlphaNote (2).md" }))
        #expect(copiedAlpha.parent == alphaID)

        // Root-created draft (targetFolder == nil) stays at root even if query.folder changes to Beta.
        browser.closeStage()
        browser.navigate(to: nil, section: .files)
        browser.newTextDocument()
        guard case .document(let rootDraft) = browser.stage else {
            Issue.record("Expected root draft")
            return
        }
        #expect(rootDraft.targetFolder == nil)
        rootDraft.name = "RootNote.md"
        rootDraft.text = "Created at root"
        browser.query.folder = betaID

        browser.saveText(rootDraft.text, name: rootDraft.filename, id: nil)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let savedRoot = try #require(browser.catalog.items.values.first(where: { $0.name == "RootNote.md" }))
        #expect(savedRoot.parent == nil)
    }

    @MainActor @Test func scopedErrorChannelsIsolateWorkspaceStudioPreviewAndSheetErrors() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root)
        let disk = library.disk
        let seeded = try await DriveFiles.text("Initial", named: "Doc.md", parent: nil, catalog: DriveCatalog(), storage: disk)
        let item = try #require(seeded.catalog.items.values.first)

        let browser = DriveBrowser(storage: disk, library: library, queue: .inMemory())
        await browser.load()

        // Sheet error is isolated to sheetProblem and clears when dialog changes or dismisses.
        browser.dialog = .share
        browser.recordError("Share lookup failed", in: .sheet)
        #expect(browser.sheetProblem == "Share lookup failed")
        #expect(browser.workspaceProblem == nil)
        #expect(browser.studioProblem == nil)
        #expect(!browser.studioSaveFailed)
        #expect(browser.previewProblem == nil)

        browser.dialog = .encryption
        #expect(browser.sheetProblem == nil)

        browser.recordError("Keychain error", in: .sheet)
        #expect(browser.sheetProblem == "Keychain error")
        browser.dialog = nil
        #expect(browser.sheetProblem == nil)
        #expect(browser.workspaceProblem == nil)
        #expect(browser.studioProblem == nil)

        // Existing-document save conflict sets studioProblem and studioSaveFailed without polluting workspaceProblem.
        browser.edit(item)
        let deadline = ContinuousClock.now + .seconds(5)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await DriveFiles.text("Remote edit", named: item.name, parent: nil, catalog: seeded.catalog, storage: disk, replacing: item.id)
        browser.saveText("Local edit", name: item.name, id: item.id)
        while browser.busy != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.studioProblem == DriveError.conflict.localizedDescription)
        #expect(browser.studioSaveFailed)
        #expect(browser.workspaceProblem == nil)

        // Clearing studio error and recording an unrelated workspace error does not enable Save as Copy.
        browser.clearError(for: .studio(saveFailure: false))
        #expect(browser.studioProblem == nil)
        #expect(!browser.studioSaveFailed)
        browser.recordError("Background sync paused", in: .workspace)
        #expect(browser.workspaceProblem == "Background sync paused")
        #expect(browser.studioProblem == nil)
        #expect(!browser.studioSaveFailed)

        // Preview errors stay isolated and clear when closing stage.
        browser.recordError("Preview failed", in: .quickPreview)
        #expect(browser.previewProblem == "Preview failed")
        #expect(browser.studioProblem == nil)
        browser.closeStage()
        #expect(browser.previewProblem == nil)
        #expect(browser.studioProblem == nil)
        #expect(!browser.studioSaveFailed)
    }
}
