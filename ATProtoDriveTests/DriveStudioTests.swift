import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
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

    @Test func jsonNodeExpandAllCollectsOnlyNonEmptyContainers() throws {
        let source = #"{"a":{"nested":[1,2]},"emptyObj":{},"emptyArr":[],"leaf":"ok"}"#
        guard case .tree(let root) = DriveJSONFormatter.parse(source, mode: .tree) else {
            Issue.record("Expected parsed JSON tree")
            return
        }
        #expect(root.allExpandableIDs() == ["$", "$.a", "$.a.nested"])
    }

    @MainActor @Test func draftWordCountTracksWhitespaceAndUnicodeAccurately() {
        let item = DriveItem(name: "notes.md", kind: .file, versions: [])
        let draft = DriveTextDraft(item: item, value: "")
        #expect(draft.wordCount == 0)

        draft.text = "  Hello\tworld\n\nCafé   🪶  third-word "
        #expect(draft.wordCount == 5)

        draft.revert()
        #expect(draft.wordCount == 0)

        draft.text = "SingleWord"
        #expect(draft.wordCount == 1)
        draft.markSaved(item: item, value: "SingleWord")
        #expect(draft.wordCount == 1)
    }

    @Test func quickPreviewClassificationAndZoomMath() {
        let folder = DriveItem(name: "Specs", kind: .folder)
        let image = DriveItem(name: "diagram.png", kind: .file)
        let pdf = DriveItem(name: "handbook.pdf", kind: .file)
        let markdown = DriveItem(name: "README.md", kind: .file)
        let json = DriveItem(name: "manifest.json", kind: .file)
        let swift = DriveItem(name: "App.swift", kind: .file)
        let video = DriveItem(name: "demo.mp4", kind: .file)

        #expect(DriveQuickPreviewKind.classify(item: folder) == .folder)
        #expect(DriveQuickPreviewKind.classify(item: image) == .image)
        #expect(DriveQuickPreviewKind.classify(item: pdf) == .pdf)
        #expect(DriveQuickPreviewKind.classify(item: markdown) == .text(isMarkdown: true, isJSON: false))
        #expect(DriveQuickPreviewKind.classify(item: json) == .text(isMarkdown: false, isJSON: true))
        #expect(DriveQuickPreviewKind.classify(item: swift) == .text(isMarkdown: false, isJSON: false))
        #expect(DriveQuickPreviewKind.classify(item: video) == .quickLook)

        #expect(DriveQuickPreviewKind.image.allowsSpaceToClose)
        #expect(DriveQuickPreviewKind.pdf.allowsSpaceToClose)
        #expect(!DriveQuickPreviewKind.quickLook.allowsSpaceToClose)

        var zoom = DrivePreviewZoom()
        #expect(zoom.isFit)
        #expect(zoom.label == "Fit")

        zoom.toggleFitOrActualSize()
        #expect(zoom.scale == 1.0)
        #expect(zoom.label == "100%")

        zoom.zoomIn()
        #expect(zoom.scale == 1.5)
        #expect(zoom.label == "150%")

        zoom.zoomOut()
        #expect(zoom.scale == 1.0)

        zoom.setCustom(20.0)
        #expect(zoom.scale == DrivePreviewZoom.maxScale)

        zoom.setCustom(0.01)
        #expect(zoom.scale == DrivePreviewZoom.minScale)

        zoom.toggleFitOrActualSize()
        #expect(zoom.scale == 1.0)
        zoom.toggleFitOrActualSize()
        #expect(zoom.isFit)
    }

    @Test func moveTreeNavigatorSupportsFinderArrowsAndBreadcrumbs() throws {
        var catalog = DriveCatalog()
        let projects = try catalog.createFolder(named: "Projects", parent: nil)
        let specs = try catalog.createFolder(named: "Specs", parent: projects)
        let archive = try catalog.createFolder(named: "Archive", parent: specs)
        let file = DriveItem(parent: nil, name: "Notes.md", kind: .file)
        try catalog.insert(file)

        let build = DriveMoveTreeBuild.build(in: catalog, selection: [file.id], rootName: "On My Mac")
        var expanded: Set<String> = [DriveMoveTreeNode.rootID]
        var rows = build.flattenedVisible(expanded: expanded, filter: "")
        #expect(rows.map(\.node.name) == ["On My Mac", "Projects"])

        // Right arrow on collapsed Projects expands it
        let expandedProjects = DriveMoveTreeNavigator.handleRightArrow(
            highlightedID: projects.uuidString,
            in: rows,
            expanded: expanded
        )
        #expect(expandedProjects.handled)
        #expect(expandedProjects.expanded.contains(projects.uuidString))
        #expect(expandedProjects.highlightedID == projects.uuidString)
        expanded = expandedProjects.expanded
        rows = build.flattenedVisible(expanded: expanded, filter: "")
        #expect(rows.map(\.node.name) == ["On My Mac", "Projects", "Specs"])

        // Second right arrow on expanded Projects descends into first child (Specs)
        let descended = DriveMoveTreeNavigator.handleRightArrow(
            highlightedID: projects.uuidString,
            in: rows,
            expanded: expanded
        )
        #expect(descended.handled)
        #expect(descended.highlightedID == specs.uuidString)

        // Expand Specs and descend to leaf Archive
        expanded.insert(specs.uuidString)
        rows = build.flattenedVisible(expanded: expanded, filter: "")
        #expect(rows.map(\.node.name) == ["On My Mac", "Projects", "Specs", "Archive"])

        // Left arrow on leaf Archive jumps up to its parent Specs
        let jumpedParent = DriveMoveTreeNavigator.handleLeftArrow(
            highlightedID: archive.uuidString,
            in: rows,
            expanded: expanded
        )
        #expect(jumpedParent.handled)
        #expect(jumpedParent.highlightedID == specs.uuidString)
        #expect(jumpedParent.expanded == expanded)

        // Left arrow on expanded Specs collapses it
        let collapsedSpecs = DriveMoveTreeNavigator.handleLeftArrow(
            highlightedID: specs.uuidString,
            in: rows,
            expanded: expanded
        )
        #expect(collapsedSpecs.handled)
        #expect(!collapsedSpecs.expanded.contains(specs.uuidString))
        #expect(collapsedSpecs.highlightedID == specs.uuidString)

        // Breadcrumbs format cleanly
        let archiveNode = try #require(rows.first(where: { $0.id == archive.uuidString })?.node)
        #expect(DriveMoveTreeNavigator.breadcrumbSegments(for: archiveNode, rootName: "On My Mac") == ["On My Mac", "Projects", "Specs", "Archive"])
        let rootNode = try #require(build.root)
        #expect(DriveMoveTreeNavigator.breadcrumbSegments(for: rootNode, rootName: "On My Mac") == ["On My Mac"])
    }

    @Test func thumbnailFormatRoutingPDFRenderingAndDeduplication() async throws {
        #expect(DriveThumbnails.formatKind(for: "PNG") == .image)
        #expect(DriveThumbnails.formatKind(for: "heic") == .image)
        #expect(DriveThumbnails.formatKind(for: "pdf") == .pdf)
        #expect(DriveThumbnails.formatKind(for: "mp4") == .video)
        #expect(DriveThumbnails.formatKind(for: "pages") == .quickLook)
        #expect(DriveThumbnails.formatKind(for: "svg") == nil)
        #expect(DriveThumbnails.formatKind(for: "html") == nil)

        let imageTooBig = DriveVersion(size: 17 * 1024 * 1024, blocks: [])
        #expect(!DriveThumbnails.supports(version: imageTooBig, fileExtension: "jpg"))
        #expect(!DriveThumbnails.supports(version: imageTooBig, fileExtension: "pdf"))
        let videoAllowed = DriveVersion(size: 20 * 1024 * 1024, blocks: [])
        #expect(DriveThumbnails.supports(version: videoAllowed, fileExtension: "mp4"))
        let videoTooBig = DriveVersion(size: 33 * 1024 * 1024, blocks: [])
        #expect(!DriveThumbnails.supports(version: videoTooBig, fileExtension: "mp4"))
        let emptyFile = DriveVersion(size: 0, blocks: [])
        #expect(!DriveThumbnails.supports(version: emptyFile, fileExtension: "pdf"))

        // Create a real single-page PDF in memory and verify off-main-thread rendering + caching
        let pdfData = try Self.makeSamplePDFData(width: 612, height: 792)
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let pdfURL = try folder.file("FieldGuide.pdf", bytes: pdfData)
        let imported = try await DriveFiles.importItems([pdfURL], into: nil, catalog: DriveCatalog(), storage: folder.disk)
        let pdfItem = try #require(imported.catalog.items.values.first)

        let loader = DriveThumbnails()
        #expect(DriveThumbnails.supports(pdfItem))
        let rendered = try await loader.image(pdfItem, from: folder.disk)
        let cgImage = try #require(rendered)
        #expect(cgImage.width > 0 && cgImage.width <= 320)
        #expect(cgImage.height == 320)
        #expect(await loader.hasCachedImage(for: pdfItem))

        // Concurrent requests deduplicate cleanly and survive individual caller cancellation
        await loader.clear()
        #expect(!(await loader.hasCachedImage(for: pdfItem)))
        async let first = loader.image(pdfItem, from: folder.disk)
        async let second = loader.image(pdfItem, from: folder.disk)
        let (img1, img2) = try await (first, second)
        #expect(img1 != nil && img2 != nil)
        #expect(await loader.hasCachedImage(for: pdfItem))
    }

    @Test func thumbnailClearDuringInFlightReadDoesNotPoisonFailedVersionsCache() async throws {
        let pdfData = try Self.makeSamplePDFData(width: 400, height: 300)
        let key = DriveFormat.digest(pdfData)
        let version = DriveVersion(size: Int64(pdfData.count), blocks: [key])

        actor GatedReadable: DriveReadable {
            let payload: Data
            let blockKey: String
            var startedContinuation: CheckedContinuation<Void, Never>?
            var releaseContinuation: CheckedContinuation<Void, Never>?
            var hasStarted = false
            var shouldBlockFirst = true
            var isReleased = false

            init(payload: Data, blockKey: String) {
                self.payload = payload
                self.blockKey = blockKey
            }

            func waitForReadStart() async {
                if hasStarted { return }
                await withCheckedContinuation { continuation in
                    startedContinuation = continuation
                }
            }

            func releaseBlockedRead() {
                shouldBlockFirst = false
                isReleased = true
                releaseContinuation?.resume()
                releaseContinuation = nil
            }

            func parts(of version: DriveVersion) async throws -> [DriveBlock] {
                [version.block(blockKey, at: 0)]
            }

            func get(_ block: DriveBlock) async throws -> Data {
                if shouldBlockFirst {
                    shouldBlockFirst = false
                    hasStarted = true
                    startedContinuation?.resume()
                    startedContinuation = nil
                    await withTaskCancellationHandler {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            if isReleased || Task.isCancelled {
                                continuation.resume()
                            } else {
                                releaseContinuation = continuation
                            }
                        }
                    } onCancel: {
                        Task { await self.releaseBlockedRead() }
                    }
                    try Task.checkCancellation()
                }
                return payload
            }
        }

        let readable = GatedReadable(payload: pdfData, blockKey: key)
        let loader = DriveThumbnails()

        let inFlight = Task {
            try await loader.image(version: version, fileExtension: "pdf", from: readable)
        }
        await readable.waitForReadStart()
        await loader.clear()
        await readable.releaseBlockedRead()
        _ = try? await inFlight.value

        // Subsequent request for the exact same version must succeed and cache (never poisoned by clear()).
        let recovered = try await loader.image(version: version, fileExtension: "pdf", from: readable)
        let cgImage = try #require(recovered)
        #expect(cgImage.width == 320)
        #expect(cgImage.height == 240)
    }

    @Test func quickPreviewUTF8BoundaryTruncationHandlesMultiByteScalarsAndPrecomputesLines() throws {
        // Test 2-byte ('é'), 3-byte ('—', '漢'), and 4-byte ('🪶') scalars straddling the cutoff.
        let samples = ["é", "—", "漢", "🪶"]
        for scalar in samples {
            let scalarBytes = Array(scalar.utf8)
            for prefixLen in 1...4 {
                let prefix = String(repeating: "a", count: prefixLen)
                let full = prefix + scalar + "tail"
                let data = Data(full.utf8)
                for cutInside in 1..<scalarBytes.count {
                    let maxBytes = prefixLen + cutInside
                    let decoded = try #require(DriveQuickPreviewText.decodeUTF8Prefix(data, maxBytes: maxBytes))
                    #expect(decoded.truncated)
                    #expect(decoded.text == prefix)
                }
                // Cutting cleanly right after the scalar preserves it intact.
                let exactEnd = prefixLen + scalarBytes.count
                let decodedExact = try #require(DriveQuickPreviewText.decodeUTF8Prefix(data, maxBytes: exactEnd))
                #expect(decodedExact.truncated)
                #expect(decodedExact.text == prefix + scalar)
            }
        }

        // Invalid UTF-8 and NUL-byte binary payloads return nil.
        #expect(DriveQuickPreviewText.decodeUTF8Prefix(Data([0xFF, 0xFE, 0xFD]), maxBytes: 16) == nil)
        #expect(DriveQuickPreviewText.decodeUTF8Prefix(Data("hello\0world".utf8), maxBytes: 64) == nil)

        // Precomputed lines for plain text and formatted JSON avoid main-thread splitting in SwiftUI body.
        let jsonDecoded = try #require(
            DriveQuickPreviewText.decode(data: Data(#"{"b":2,"a":1}"#.utf8), isMarkdown: false, isJSON: true)
        )
        #expect(!jsonDecoded.truncated)
        #expect(jsonDecoded.lines.count >= 4)
        #expect(jsonDecoded.lineCount == jsonDecoded.lines.count)
        #expect(jsonDecoded.formattedJSON != nil)
    }

    @MainActor @Test func visualRenderVerificationForStudioPreviewComparisonAndDialogs() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }
        let library = DriveLibrary(root: folder.root.appendingPathComponent("Drive"), isSample: true)
        try await DriveSample.seed(library.disk)

        // Add a real PNG image + PDF to the seeded disk for Quick Preview verification
        let pngData = try Self.makeSamplePNGData(width: 640, height: 360)
        let pngKey = try await library.disk.store(pngData)
        let pngVersion = DriveVersion(size: Int64(pngData.count), blocks: [pngKey])
        let pngItem = DriveItem(name: "Architecture.png", kind: .file, versions: [pngVersion])
        var catalog = try await library.disk.load()
        try catalog.insert(pngItem)
        _ = try await library.disk.save(catalog)

        let model = DriveBrowser(storage: library.disk, library: library, queue: .inMemory())
        await model.load(synchronize: false)

        let exportDir: URL? = ProcessInfo.processInfo.environment["ATPROTODRIVE_EXPORT_STUDIO_SCREENSHOTS"].map { raw in
            if raw.hasPrefix("/") {
                return URL(fileURLWithPath: raw, isDirectory: true)
            }
            return FileManager.default.temporaryDirectory.appendingPathComponent(raw, isDirectory: true)
        }
        if let exportDir {
            try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        }

        // 1. Document Studio (Split Markdown with unsaved edits) in Dark & Light
        let mdItem = try #require(model.catalog.items.values.first { $0.name == "Reading list.md" })
        let mdDraft = DriveTextDraft(
            item: mdItem,
            value: """
            # North Atlantic Field Notes

            End-to-end encrypted notes synced via **ATProtoDrive** with [Labyrinth](https://catbird.blue).

            ## Checklist
            - Verify `.atdlock` offline recovery kit
            - Confirm Finder File Provider sync state
            - Compare revision history before publishing

            > All drafts remain encrypted locally until explicitly shared.

            ```swift
            let status = DriveStatusPill("Saved", tint: DriveTheme.encryptedGreen)
            ```
            """
        )
        mdDraft.text += "\n\nFinal review scheduled for Friday afternoon."
        let studioView = DriveDocumentStudio(
            model: model,
            draft: mdDraft,
            isExpanded: .constant(false),
            onClose: {}
        )
        try await Self.verifyRenderedSnapshot(
            studioView,
            size: NSSize(width: 1020, height: 640),
            appearance: .darkAqua,
            exportURL: exportDir?.appendingPathComponent("document-studio-dark.png")
        )
        try await Self.verifyRenderedSnapshot(
            studioView,
            size: NSSize(width: 1020, height: 640),
            appearance: .aqua,
            exportURL: exportDir?.appendingPathComponent("document-studio-light.png")
        )

        // 2. Quick Preview Stage (Image with alpha checkerboard & zoom controls) in Dark & Light
        let previewTempFile = folder.root.appendingPathComponent("Architecture.png")
        try pngData.write(to: previewTempFile)
        model.preview = previewTempFile
        let previewView = DriveQuickPreviewStage(
            model: model,
            item: pngItem,
            isExpanded: .constant(false),
            onOpenFolder: { _ in },
            onClose: {}
        )
        try await Self.verifyRenderedSnapshot(
            previewView,
            size: NSSize(width: 860, height: 580),
            appearance: .darkAqua,
            exportURL: exportDir?.appendingPathComponent("quick-preview-dark.png")
        )
        try await Self.verifyRenderedSnapshot(
            previewView,
            size: NSSize(width: 860, height: 580),
            appearance: .aqua,
            exportURL: exportDir?.appendingPathComponent("quick-preview-light.png")
        )

        // 3. Comparison Canvas (Version History Scrubber + Side-by-Side Diff) in Dark & Light
        let briefItem = try #require(model.catalog.items.values.first { $0.name == "Project brief.txt" })
        let comparisonView = DriveComparisonCanvas(
            mode: .versionHistory(briefItem),
            location: "On My Mac · Sample",
            model: model,
            onClose: {}
        )
        try await Self.verifyRenderedSnapshot(
            comparisonView,
            size: NSSize(width: 1080, height: 660),
            appearance: .darkAqua,
            exportURL: exportDir?.appendingPathComponent("comparison-canvas-dark.png")
        )
        try await Self.verifyRenderedSnapshot(
            comparisonView,
            size: NSSize(width: 1080, height: 660),
            appearance: .aqua,
            exportURL: exportDir?.appendingPathComponent("comparison-canvas-light.png")
        )

        // 4. Move Tree Popover (Finder-grade hierarchy + breadcrumbs) in Dark & Light
        let movePopover = DriveMoveTreePopover(model: model, selection: [mdItem.id], onDismiss: {})
            .background(DriveTheme.workspaceCanvas)
        try await Self.verifyRenderedSnapshot(
            movePopover,
            size: NSSize(width: 304, height: 380),
            appearance: .darkAqua,
            exportURL: exportDir?.appendingPathComponent("move-popover-dark.png")
        )
        try await Self.verifyRenderedSnapshot(
            movePopover,
            size: NSSize(width: 304, height: 380),
            appearance: .aqua,
            exportURL: exportDir?.appendingPathComponent("move-popover-light.png")
        )

        // 5. Read-Only Version Comparison Sheet in Dark & Light
        let previousBrief = try #require(DriveTextPreview.comparisonHistory(for: briefItem).first)
        let currentBrief = try #require(briefItem.current)
        let versionSheet = DriveVersionComparison(
            disk: library.disk,
            item: briefItem,
            previous: previousBrief,
            current: currentBrief
        )
        try await Self.verifyRenderedSnapshot(
            versionSheet,
            size: NSSize(width: 720, height: 500),
            appearance: .darkAqua,
            exportURL: exportDir?.appendingPathComponent("version-comparison-dark.png")
        )
        try await Self.verifyRenderedSnapshot(
            versionSheet,
            size: NSSize(width: 720, height: 500),
            appearance: .aqua,
            exportURL: exportDir?.appendingPathComponent("version-comparison-light.png")
        )
    }

    private static func makeSamplePDFData(width: CGFloat, height: CGFloat) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: width, height: height)
        let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(red: 0.08, green: 0.32, blue: 0.68, alpha: 1))
        context.fill(CGRect(x: 48, y: height - 140, width: width - 96, height: 72))
        context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.24, alpha: 1))
        context.fill(CGRect(x: 48, y: 200, width: width - 96, height: 24))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    private static func makeSamplePNGData(width: Int, height: Int) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        let gradient = NSGradient(
            starting: NSColor(calibratedRed: 0.04, green: 0.09, blue: 0.32, alpha: 1),
            ending: NSColor(calibratedRed: 0.13, green: 0.32, blue: 0.65, alpha: 1)
        )
        let card = NSBezierPath(roundedRect: NSRect(x: 48, y: 40, width: width - 96, height: height - 80), xRadius: 24, yRadius: 24)
        gradient?.draw(in: card, angle: -35)
        NSColor(calibratedRed: 0.29, green: 0.77, blue: 0.95, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 160, height: 112), xRadius: 16, yRadius: 16).fill()
        NSColor.white.withAlphaComponent(0.22).setFill()
        NSBezierPath(roundedRect: NSRect(x: 288, y: 120, width: 240, height: 22), xRadius: 6, yRadius: 6).fill()
        NSBezierPath(roundedRect: NSRect(x: 288, y: 158, width: 176, height: 16), xRadius: 6, yRadius: 6).fill()
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    @MainActor
    private static func verifyRenderedSnapshot<V: View>(
        _ rootView: V,
        size: NSSize,
        appearance name: NSAppearance.Name,
        exportURL: URL?
    ) async throws {
        let appearance = try #require(NSAppearance(named: name))
        let wrapped = rootView.frame(width: size.width, height: size.height)
        let host = NSHostingView(rootView: wrapped)
        host.appearance = appearance
        host.frame = NSRect(origin: .zero, size: size)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        // Allow async .task loaders (Markdown parse, image decode, diff compute, move tree build) to settle.
        try await Task.sleep(for: .milliseconds(450))
        host.layoutSubtreeIfNeeded()

        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let pngData = try #require(rep.representation(using: .png, properties: [:]))
        #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
        #expect(pngData.count > 2_000)
        if let exportURL {
            try pngData.write(to: exportURL, options: .atomic)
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

        // Clean draft transitions without confirmation and aligns selection so preview completes cleanly.
        browser.openInlinePreview(for: otherItem)
        #expect(browser.pendingStageTransition == nil)
        #expect(browser.selection == [otherItem.id])
        #expect(browser.stage?.isQuickPreview == true)
        while browser.isPreparingPreview && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(browser.preview != nil)
        #expect(browser.previewState.readyURL == browser.preview)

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

private actor DualSideConcurrencyProbe {
    private var inFlight = 0
    private(set) var maxConcurrent = 0
    private(set) var readCounts: [UUID: Int] = [:]
    private var waiting: CheckedContinuation<Void, Never>?

    func enter(versionID: UUID, waitForPeer: Bool) async {
        readCounts[versionID, default: 0] += 1
        inFlight += 1
        if inFlight > maxConcurrent {
            maxConcurrent = inFlight
        }
        if waitForPeer {
            if inFlight >= 2 {
                waiting?.resume()
                waiting = nil
            } else {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if inFlight >= 2 {
                        continuation.resume()
                    } else {
                        waiting = continuation
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            self.releaseIfWaiting()
                        }
                    }
                }
            }
        }
    }

    func leave() {
        inFlight = max(0, inFlight - 1)
    }

    private func releaseIfWaiting() {
        waiting?.resume()
        waiting = nil
    }

    func count(for versionID: UUID) -> Int {
        readCounts[versionID, default: 0]
    }
}

private actor SuspendGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if released { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if released {
                cont.resume()
            } else {
                continuation = cont
            }
        }
    }

    func open() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@Suite("Comparison coordinator, caches, and concurrent loading")
struct DriveComparisonSessionTests {
    private static func makeTinyImage() -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        return context.makeImage()
    }

    // MARK: - Bounded Cache Tests

    @Test func textCacheEnforcesByteBudgetAndLRUEviction() {
        var cache = DriveComparisonTextCache(maxBytes: 10)
        let k1 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let k2 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let k3 = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)
        let oversized = DriveComparisonTextCache.Key(versionID: UUID(), storage: .primaryStorage)

        cache.insert("aaaa", forKey: k1)
        cache.insert("bbbb", forKey: k2)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)

        // Touch k1 so k2 becomes the least recently used entry.
        #expect(cache.value(forKey: k1) == "aaaa")

        // Inserting k3 (4 bytes) exceeds 10 bytes and must evict k2, keeping k1 and k3.
        cache.insert("cccc", forKey: k3)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)
        #expect(cache.value(forKey: k2) == nil)
        #expect(cache.value(forKey: k1) == "aaaa")
        #expect(cache.value(forKey: k3) == "cccc")

        // Entry larger than the total budget is rejected without evicting valid entries.
        cache.insert(String(repeating: "x", count: 11), forKey: oversized)
        #expect(cache.value(forKey: oversized) == nil)
        #expect(cache.count == 2)
        #expect(cache.totalBytes == 8)

        cache.clear()
        #expect(cache.isEmpty)
        #expect(cache.totalBytes == 0)
    }

    @Test func diffCacheEnforcesEntryCapAndLRUEviction() throws {
        var cache = DriveComparisonDiffCache(maxEntries: 2)
        let d1 = try DriveSideBySideDiff(left: "a\n", right: "b\n")
        let d2 = try DriveSideBySideDiff(left: "c\n", right: "d\n")
        let d3 = try DriveSideBySideDiff(left: "e\n", right: "f\n")

        let k1 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())
        let k2 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())
        let k3 = DriveComparisonDiffCache.Key(leftVersionID: UUID(), rightVersionID: UUID())

        cache.insert(d1, forKey: k1)
        cache.insert(d2, forKey: k2)
        #expect(cache.count == 2)

        // Access k1 so k2 becomes LRU.
        #expect(cache.value(forKey: k1)?.rows == d1.rows)

        cache.insert(d3, forKey: k3)
        #expect(cache.count == 2)
        #expect(cache.value(forKey: k2) == nil)
        #expect(cache.value(forKey: k1)?.rows == d1.rows)
        #expect(cache.value(forKey: k3)?.rows == d3.rows)

        cache.clear()
        #expect(cache.isEmpty)
    }

    // MARK: - Manifest Indexing Tests

    @Test @MainActor func finderUpdateManifestIndexingAndFiltering() async throws {
        let incomingDir = try DriveTestDirectory()
        let libraryDir = try DriveTestDirectory()
        defer { incomingDir.cleanUp(); libraryDir.cleanUp() }

        var catalog = DriveCatalog()
        let folder = try catalog.createFolder(named: "Docs", parent: nil)
        let existing = try await DriveFiles.text("v1", named: "Notes.txt", parent: folder, catalog: catalog, storage: libraryDir.disk)
        var updatedCatalog = existing.catalog
        _ = try updatedCatalog.createFolder(named: "Clash", parent: folder)

        let root = incomingDir.root.appendingPathComponent("Docs")
        _ = try incomingDir.file("Docs/Notes.txt", bytes: Data("v2".utf8))
        _ = try incomingDir.file("Docs/Sub/Readme.md", bytes: Data("hello".utf8))
        _ = try incomingDir.file("Docs/Clash", bytes: Data("file-vs-folder".utf8))

        let plan = try await DriveFinderUpdate.compare([root], into: nil, catalog: updatedCatalog)
        let session = DriveComparisonSession()
        session.configure(for: .finderUpdate(plan))

        #expect(session.finderRows.count == plan.rows.count)
        #expect(session.finderRowByID.count == plan.rows.count)
        #expect(session.finderPathByID.count == plan.rows.count)
        #expect(session.finderAdditions == plan.additions)
        #expect(session.finderSelectable == plan.selectable)
        #expect(session.finderSelected == plan.additions)
        #expect(session.activeFinderRow?.action == .version)
        #expect(session.visibleFinderRows.count == plan.rows.count)

        for row in plan.rows {
            #expect(session.finderPath(for: row.id) == plan.path(of: row))
            #expect(session.finderRowByID[row.id]?.id == row.id)
        }

        session.finderFilter = "readme"
        #expect(session.visibleFinderRows.count == 1)
        #expect(session.visibleFinderRows.first?.item.name == "Readme.md")

        session.finderFilter = ""
        #expect(session.visibleFinderRows.count == plan.rows.count)

        if let readmeRow = plan.rows.first(where: { $0.item.name == "Readme.md" }) {
            session.activeFinderRowID = readmeRow.id
            #expect(session.activeFinderRow?.id == readmeRow.id)
        }
    }

    @Test @MainActor func offlineConflictsManifestIndexing() {
        let firstItem = DriveItem(name: "Report.txt", kind: .file, versions: [DriveVersion(size: 10, blocks: [])])
        let secondItem = DriveItem(name: "Budget.csv", kind: .file, versions: [DriveVersion(size: 20, blocks: [])])
        let c1 = DriveConflictItem(
            id: firstItem.id,
            relativePath: "Work/Report.txt",
            reason: .concurrentEdit,
            localItem: firstItem,
            remoteItem: firstItem
        )
        let c2 = DriveConflictItem(
            id: secondItem.id,
            relativePath: "Finance/Budget.csv",
            reason: .nameCollision,
            localItem: secondItem,
            remoteItem: secondItem
        )

        let session = DriveComparisonSession()
        session.configure(for: .offlineConflicts([c1, c2]))

        #expect(session.conflictByID.count == 2)
        #expect(session.conflictByID[c1.id] == c1)
        #expect(session.conflictByID[c2.id] == c2)
        #expect(session.resolutions[c1.id] == .keepBoth)
        #expect(session.resolutions[c2.id] == .keepBoth)
        #expect(session.activeConflictRecord?.id == c1.id)

        session.activeConflictID = c2.id
        #expect(session.activeConflictRecord?.id == c2.id)
    }

    @Test @MainActor func serverRollbackManifestIndexingAndFiltering() {
        let missing = DriveItem(name: "Alpha.txt", kind: .file, versions: [DriveVersion(size: 12, blocks: [])])
        let outdated = DriveItem(name: "Beta.txt", kind: .file, versions: [DriveVersion(size: 24, blocks: [])])
        let lost = DriveItem(name: "Gamma.txt", kind: .file, versions: [DriveVersion(size: 36, blocks: [])])
        let serverState = DriveV3State(sequence: 1, rev: nil, entries: [:], hashes: [:])
        let plan = DriveRepair(
            missing: [missing],
            lost: [lost],
            outdated: [outdated],
            catalog: DriveCatalog(revision: 2, items: [missing.id: missing, outdated.id: outdated]),
            server: serverState,
            localRevision: 2,
            localCatalog: DriveCatalog(revision: 2, items: [missing.id: missing, outdated.id: outdated, lost.id: lost])
        )

        let session = DriveComparisonSession()
        session.configure(for: .serverRollback(plan))

        #expect(session.allRollbackRows.map(\.kind) == [.missing, .outdated, .lost])
        #expect(session.rollbackRowByID.count == 3)
        #expect(session.rollbackMissingIDs == [missing.id])
        #expect(session.rollbackSelectableIDs == [missing.id, outdated.id])
        #expect(session.rollbackSelected == [missing.id, outdated.id])
        #expect(session.activeRollbackRow?.id == missing.id)
        #expect(session.visibleRollbackRows.count == 3)

        session.rollbackFilter = "beta"
        #expect(session.visibleRollbackRows.map(\.id) == [outdated.id])

        session.rollbackFilter = ""
        #expect(session.visibleRollbackRows.count == 3)

        session.activeRollbackID = lost.id
        #expect(session.activeRollbackRow?.kind == .lost)
    }

    // MARK: - Scrub Settlement Tests

    @Test @MainActor func scrubSettlementCommitsOnDwellAndDragEndWithoutIntermediateThrashing() async {
        let session = DriveComparisonSession(scrubDwellDuration: .milliseconds(40))

        // Rapid drag across intermediate ticks updates only the live visual playhead.
        session.updateScrubIndex(1, count: 10)
        session.updateScrubIndex(3, count: 10)
        session.updateScrubIndex(6, count: 10)
        #expect(session.displayedVersionIndex(count: 10) == 6)
        #expect(session.committedVersionIndex(count: 10) == 0)

        // Dwelling past 40 ms commits the settled revision once.
        try? await Task.sleep(for: .milliseconds(90))
        #expect(session.committedVersionIndex(count: 10) == 6)

        // Drag-end commits immediately without waiting for the dwell timer.
        session.updateScrubIndex(8, count: 10)
        #expect(session.committedVersionIndex(count: 10) == 6)
        session.endScrub(at: 9, count: 10)
        #expect(session.committedVersionIndex(count: 10) == 9)
        #expect(session.scrubbingVersionIndex == nil)

        // Arrow key step commits immediately and cancels any pending dwell timer.
        session.updateScrubIndex(2, count: 10)
        #expect(session.stepVersion(by: -1, count: 10))
        #expect(session.committedVersionIndex(count: 10) == 8)
        try? await Task.sleep(for: .milliseconds(90))
        #expect(session.committedVersionIndex(count: 10) == 8)
    }

    // MARK: - Concurrent Loading, Caching, and Cancellation Tests

    @Test @MainActor func concurrentDualSideTextLoadingAndVersionHistoryCacheReuse() async {
        let probe = DualSideConcurrencyProbe()
        let v1 = DriveVersion(size: 5, blocks: [])
        let v2 = DriveVersion(size: 5, blocks: [])
        let current = DriveVersion(size: 7, blocks: [])
        let payloads: [UUID: String] = [
            v1.id: "one\n",
            v2.id: "two\n",
            current.id: "current\n"
        ]

        let session = DriveComparisonSession(
            textReader: { version, _, _ in
                let waitForPeer = version.id == v1.id || version.id == current.id
                await probe.enter(versionID: version.id, waitForPeer: waitForPeer)
                defer { Task { await probe.leave() } }
                return payloads[version.id] ?? ""
            }
        )

        let readable = DriveNoContents()
        let target1 = DriveComparisonTarget(
            id: "vh-v1-current",
            fileName: "Doc.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Revision v1",
            leftVersion: v1,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Current",
            rightVersion: current,
            rightReadable: readable,
            rightStorageIdentity: .primaryStorage
        )

        await session.loadComparison(for: target1)
        #expect(await probe.maxConcurrent == 2)
        #expect(await probe.count(for: v1.id) == 1)
        #expect(await probe.count(for: current.id) == 1)
        #expect(session.loadedTargetID == target1.id)
        if case .text(let diff) = session.contentState {
            #expect(diff.insertions == 1)
            #expect(diff.removals == 1)
        } else {
            Issue.record("Expected text diff contentState")
        }

        // Switching to v2 vs current must reuse cached `current` with zero redundant reads.
        let target2 = DriveComparisonTarget(
            id: "vh-v2-current",
            fileName: "Doc.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Revision v2",
            leftVersion: v2,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Current",
            rightVersion: current,
            rightReadable: readable,
            rightStorageIdentity: .primaryStorage
        )
        await session.loadComparison(for: target2)
        #expect(await probe.count(for: v2.id) == 1)
        #expect(await probe.count(for: current.id) == 1)

        // Revisiting v1 vs current hits the diff cache with zero additional storage reads.
        await session.loadComparison(for: target1)
        #expect(await probe.count(for: v1.id) == 1)
        #expect(await probe.count(for: current.id) == 1)
        #expect(session.cachedDiffCount == 2)
        #expect(session.cachedTextCount == 3)

        // Resetting clears all caches.
        session.reset()
        #expect(session.cachedTextCount == 0)
        #expect(session.cachedTextBytes == 0)
        #expect(session.cachedDiffCount == 0)
    }

    @Test @MainActor func concurrentDualSideThumbnailLoading() async throws {
        let probe = DualSideConcurrencyProbe()
        let leftVersion = DriveVersion(size: 512, blocks: [])
        let rightVersion = DriveVersion(size: 768, blocks: [])
        let sampleImage = try #require(Self.makeTinyImage())

        let session = DriveComparisonSession(
            thumbnailLoader: { version, _, _ in
                await probe.enter(versionID: version.id, waitForPeer: true)
                defer { Task { await probe.leave() } }
                return sampleImage
            }
        )

        let readable = DriveNoContents()
        let target = DriveComparisonTarget(
            id: "binary-dual",
            fileName: "Photo.png",
            fileExtension: "png",
            contentType: .png,
            isFolder: false,
            canEditText: false,
            leftTitle: "Left",
            leftVersion: leftVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: rightVersion,
            rightReadable: readable,
            rightStorageIdentity: .remoteStorage
        )

        await session.loadComparison(for: target)
        #expect(await probe.maxConcurrent == 2)
        if case .binary(let leftImg, let rightImg) = session.contentState {
            #expect(leftImg != nil)
            #expect(rightImg != nil)
        } else {
            Issue.record("Expected binary contentState")
        }
    }

    @Test @MainActor func supersededLoadCancellationDoesNotOverwriteNewerState() async {
        let slowGate = SuspendGate()
        let slowVersion = DriveVersion(size: 4, blocks: [])
        let fastVersion = DriveVersion(size: 4, blocks: [])

        let session = DriveComparisonSession(
            textReader: { version, _, _ in
                if version.id == slowVersion.id {
                    await slowGate.wait()
                    try Task.checkCancellation()
                    return "stale\n"
                }
                return "fresh\n"
            }
        )

        let readable = DriveNoContents()
        let slowTarget = DriveComparisonTarget(
            id: "slow-target",
            fileName: "Slow.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Left",
            leftVersion: slowVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: nil,
            rightReadable: nil,
            rightStorageIdentity: .primaryStorage
        )
        let fastTarget = DriveComparisonTarget(
            id: "fast-target",
            fileName: "Fast.txt",
            fileExtension: "txt",
            contentType: .plainText,
            isFolder: false,
            canEditText: true,
            leftTitle: "Left",
            leftVersion: fastVersion,
            leftReadable: readable,
            leftStorageIdentity: .primaryStorage,
            rightTitle: "Right",
            rightVersion: nil,
            rightReadable: nil,
            rightStorageIdentity: .primaryStorage
        )

        let slowTask = Task { @MainActor in
            await session.loadComparison(for: slowTarget)
        }
        await Task.yield()

        // Newer load starts and completes while slowTask is still suspended.
        await session.loadComparison(for: fastTarget)
        #expect(session.loadedTargetID == fastTarget.id)

        // Even if slowTask is released (cancelled or uncancelled), generation fencing prevents stale overwrite.
        slowTask.cancel()
        await slowGate.open()
        await slowTask.value

        #expect(session.loadedTargetID == fastTarget.id)
        if case .text(let diff) = session.contentState {
            #expect(diff.rows.first?.leftText == "fresh")
        } else {
            Issue.record("Expected fresh text diff to remain active")
        }
    }

    @MainActor
    private final class MockOriginalWindowDelegate: NSObject, NSWindowDelegate {
        var didBecomeMainCount = 0
        var shouldCloseResult = true

        func windowDidBecomeMain(_ notification: Notification) {
            didBecomeMainCount += 1
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            shouldCloseResult
        }
    }

    @MainActor
    @Test func browserSessionAggregatesUnsavedStudioEditsAcrossBothStudios() {
        let session = BrowserSession()
        #expect(!session.hasUnsavedStudioEdits)
        #expect(session.unsavedStudioDraftDescriptor() == nil)

        var documentDirty = false
        let ownerID = UUID()
        session.documentStudioHook = BrowserSession.DocumentStudioHook(
            ownerID: ownerID,
            isDirty: { documentDirty },
            canSave: { true },
            displayTitle: { "Notes.md" },
            isNewDocument: { false },
            save: {
                documentDirty = false
                return true
            },
            discard: {
                documentDirty = false
            }
        )
        #expect(!session.hasUnsavedStudioEdits)

        documentDirty = true
        #expect(session.hasUnsavedStudioEdits)
        let docDescriptor = session.unsavedStudioDraftDescriptor()
        #expect(docDescriptor?.title == "Notes.md")
        #expect(docDescriptor?.isRecordStudio == false)
        #expect(docDescriptor?.canSave == true)

        documentDirty = false
        #expect(!session.hasUnsavedStudioEdits)

        let recordStudio = RecordStudioSession.forCreating(
            defaultCollection: "app.bsky.feed.post",
            diffDebounceNanoseconds: 0
        )
        session.registerActiveStudio(
            recordStudio,
            onSave: {
                recordStudio.markSaved(cid: "bafy-test", uri: "at://did:plc:test/app.bsky.feed.post/1", rkey: "1")
                return true
            },
            onClose: {}
        )
        #expect(!session.hasUnsavedStudioEdits)

        recordStudio.updateRawJSON("{\"$type\":\"app.bsky.feed.post\",\"text\":\"unsaved edit\"}")
        #expect(session.hasUnsavedStudioEdits)
        let recordDescriptor = session.unsavedStudioDraftDescriptor()
        #expect(recordDescriptor?.isRecordStudio == true)
        #expect(recordDescriptor?.canSave == true)

        session.unregisterActiveStudio(recordStudio)
        #expect(!session.hasUnsavedStudioEdits)
    }

    @MainActor
    @Test func forwardingWindowCloseDelegateAllowsCleanAndGuardsDirtyCloseFlows() async {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let originalDelegate = MockOriginalWindowDelegate()
        let session = BrowserSession()
        var closedCount = 0
        let proxy = ForwardingWindowCloseDelegate(
            session: session,
            originalDelegate: originalDelegate,
            onProgrammaticClose: { _ in
                closedCount += 1
            }
        )
        window.delegate = proxy

        // Selector forwarding preserves SwiftUI's original window delegate callbacks.
        #expect(proxy.responds(to: #selector(NSWindowDelegate.windowDidBecomeMain(_:))))
        #expect(proxy.forwardingTarget(for: #selector(NSWindowDelegate.windowDidBecomeMain(_:))) as? MockOriginalWindowDelegate === originalDelegate)
        #expect(proxy.windowShouldClose(window) == true)

        // Dirty Document Studio draft with cancel keeps window open.
        var isDirty = true
        var canSave = true
        var saveShouldSucceed = false
        session.documentStudioHook = BrowserSession.DocumentStudioHook(
            ownerID: UUID(),
            isDirty: { isDirty },
            canSave: { canSave },
            displayTitle: { "Spec.md" },
            isNewDocument: { false },
            save: {
                if saveShouldSucceed {
                    isDirty = false
                    return true
                }
                return false
            },
            discard: {
                isDirty = false
            }
        )

        func waitForPromptCompletion() async {
            for _ in 0..<200 where proxy.isHandlingClosePrompt {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        proxy.promptHandler = { _, reason, _ in
            #expect(reason == .closeWindow)
            return .cancel
        }
        #expect(proxy.windowShouldClose(window) == false)
        await waitForPromptCompletion()
        #expect(closedCount == 0)
        #expect(isDirty == true)
        #expect(!proxy.isHandlingClosePrompt)

        // Save failure cancels close and keeps edits intact.
        proxy.promptHandler = { _, _, _ in .save }
        #expect(proxy.windowShouldClose(window) == false)
        await waitForPromptCompletion()
        #expect(closedCount == 0)
        #expect(isDirty == true)

        // Read-only / invalid draft (`canSave == false`) rejects save and stays open.
        canSave = false
        proxy.promptHandler = { descriptor, _, _ in
            #expect(!descriptor.canSave)
            return .save
        }
        #expect(proxy.windowShouldClose(window) == false)
        await waitForPromptCompletion()
        #expect(closedCount == 0)
        #expect(isDirty == true)

        // Save success clears dirty state and closes programmatically.
        canSave = true
        saveShouldSucceed = true
        proxy.promptHandler = { descriptor, _, _ in
            #expect(descriptor.canSave)
            return .save
        }
        #expect(proxy.windowShouldClose(window) == false)
        await waitForPromptCompletion()
        #expect(closedCount == 1)
        #expect(isDirty == false)

        // Discard flow clears dirty state and closes programmatically.
        isDirty = true
        proxy.promptHandler = { _, _, _ in .discard }
        #expect(proxy.windowShouldClose(window) == false)
        await waitForPromptCompletion()
        #expect(closedCount == 2)
        #expect(isDirty == false)
    }

    @MainActor
    @Test func mainWindowLifecycleAnchorSyncsDocumentEditedAndRestoresDelegate() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let originalDelegate = MockOriginalWindowDelegate()
        window.delegate = originalDelegate

        let session = BrowserSession()
        let coordinator = DriveAppCoordinator()
        let anchor = MainWindowLifecycleAnchorNSView()
        anchor.session = session
        anchor.appCoordinator = coordinator
        anchor.isDocumentEdited = true

        window.contentView?.addSubview(anchor)
        anchor.applyToWindow()

        #expect(window.isDocumentEdited == true)
        #expect(window.delegate is ForwardingWindowCloseDelegate)

        anchor.isDocumentEdited = false
        anchor.applyToWindow()
        #expect(window.isDocumentEdited == false)

        anchor.detachFromWindow()
        #expect(window.isDocumentEdited == false)
        #expect(window.delegate as? MockOriginalWindowDelegate === originalDelegate)
    }

    @MainActor
    @Test func applicationShouldTerminateGuardsMultipleDirtyWindowsSequentially() async {
        let coordinator = DriveAppCoordinator()
        let firstSession = BrowserSession()
        let secondSession = BrowserSession()
        let firstID = UUID()
        let secondID = UUID()
        coordinator.registerWindow(id: firstID, session: firstSession, window: nil)
        coordinator.registerWindow(id: secondID, session: secondSession, window: nil)

        // Clean windows terminate immediately.
        var cleanReply: Bool?
        let cleanDecision = coordinator.handleApplicationShouldTerminate(
            prompt: { _, _, _ in .cancel },
            reply: { cleanReply = $0 }
        )
        #expect(cleanDecision == .terminateNow)
        #expect(cleanReply == nil)

        // Two dirty windows prompt sequentially; cancelling on the second aborts quit.
        var firstDirty = true
        var secondDirty = true
        firstSession.documentStudioHook = BrowserSession.DocumentStudioHook(
            ownerID: UUID(),
            isDirty: { firstDirty },
            canSave: { true },
            displayTitle: { "First.md" },
            isNewDocument: { false },
            save: {
                firstDirty = false
                return true
            },
            discard: { firstDirty = false }
        )
        secondSession.documentStudioHook = BrowserSession.DocumentStudioHook(
            ownerID: UUID(),
            isDirty: { secondDirty },
            canSave: { true },
            displayTitle: { "Second.md" },
            isNewDocument: { false },
            save: {
                secondDirty = false
                return true
            },
            discard: { secondDirty = false }
        )

        var promptedTitles: [String] = []
        let cancelReply = await withCheckedContinuation { continuation in
            let decision = coordinator.handleApplicationShouldTerminate(
                prompt: { descriptor, reason, _ in
                    #expect(reason == .terminateApplication)
                    promptedTitles.append(descriptor.title)
                    return descriptor.title == "First.md" ? .save : .cancel
                },
                reply: { shouldTerminate in
                    continuation.resume(returning: shouldTerminate)
                }
            )
            #expect(decision == .terminateLater)
        }
        #expect(cancelReply == false)
        #expect(promptedTitles == ["First.md", "Second.md"])
        #expect(firstDirty == false)
        #expect(secondDirty == true)

        // Second quit attempt prompts only the remaining dirty window and allows quit on discard.
        promptedTitles.removeAll()
        let proceedReply = await withCheckedContinuation { continuation in
            let decision = coordinator.handleApplicationShouldTerminate(
                prompt: { descriptor, _, _ in
                    promptedTitles.append(descriptor.title)
                    return .discard
                },
                reply: { shouldTerminate in
                    continuation.resume(returning: shouldTerminate)
                }
            )
            #expect(decision == .terminateLater)
        }
        #expect(proceedReply == true)
        #expect(promptedTitles == ["Second.md"])
        #expect(secondDirty == false)
    }

    @MainActor
    @Test func studioDraftRecoveryStoreWritesRestoresAndClearsLifecycle() throws {
        // Test and fixture environments disable the default Application Support recovery store.
        let testDefault = StudioDraftRecoveryStore.makeDefault(
            environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]
        )
        #expect(!testDefault.isEnabled)
        let fixtureDefault = StudioDraftRecoveryStore.makeDefault(
            environment: ["ATPROTODRIVE_FIXTURE_MODE": "drive"]
        )
        #expect(!fixtureDefault.isEnabled)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ATProtoDrive-RecoveryTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = StudioDraftRecoveryStore(directory: tempDir, debounceNanoseconds: 0)
        #expect(store.isEnabled)

        // Document Studio recovery lifecycle.
        let item = DriveItem(parent: nil, name: "Plan.md", kind: .file, date: Date())
        let draft = DriveTextDraft(item: item, value: "original body", recoveryStore: store)
        #expect(draft.pendingRecoverySnapshot == nil)
        draft.text = "unsaved edits before crash"
        let savedDocSnapshot = try #require(store.loadSnapshot(forKey: draft.recoveryKey))
        #expect(savedDocSnapshot.content == "unsaved edits before crash")

        let reopenedDraft = DriveTextDraft(item: item, value: "original body", recoveryStore: store)
        #expect(reopenedDraft.pendingRecoverySnapshot?.content == "unsaved edits before crash")
        reopenedDraft.restoreRecoveredDraft()
        #expect(reopenedDraft.text == "unsaved edits before crash")
        #expect(reopenedDraft.pendingRecoverySnapshot == nil)

        reopenedDraft.markSaved(item: item, value: reopenedDraft.text)
        #expect(store.loadSnapshot(forKey: reopenedDraft.recoveryKey) == nil)

        reopenedDraft.text = "another unsaved edit"
        #expect(store.loadSnapshot(forKey: reopenedDraft.recoveryKey) != nil)
        reopenedDraft.revert()
        #expect(store.loadSnapshot(forKey: reopenedDraft.recoveryKey) == nil)

        // Record Studio recovery lifecycle.
        let recordURI = "at://did:plc:example/app.bsky.feed.post/3ktest"
        let initialJSON = "{\"$type\":\"app.bsky.feed.post\",\"text\":\"hello\"}"
        let recordSession = RecordStudioSession(
            collection: "app.bsky.feed.post",
            rkey: "3ktest",
            isEditing: true,
            baseCID: "bafy-initial",
            recordURI: recordURI,
            initialJSON: initialJSON,
            diffDebounceNanoseconds: 0,
            recoveryStore: store
        )
        let editedJSON = "{\"$type\":\"app.bsky.feed.post\",\"text\":\"recovered text\"}"
        recordSession.updateRawJSON(editedJSON)
        let savedRecordSnapshot = try #require(store.loadSnapshot(forKey: recordSession.recoveryKey))
        #expect(savedRecordSnapshot.content == editedJSON)

        let reopenedRecord = RecordStudioSession(
            collection: "app.bsky.feed.post",
            rkey: "3ktest",
            isEditing: true,
            baseCID: "bafy-initial",
            recordURI: recordURI,
            initialJSON: initialJSON,
            diffDebounceNanoseconds: 0,
            recoveryStore: store
        )
        #expect(reopenedRecord.pendingRecoverySnapshot?.content == editedJSON)
        reopenedRecord.restoreRecoveredDraft()
        #expect(reopenedRecord.workingJSON == editedJSON)

        reopenedRecord.markSaved(cid: "bafy-saved")
        #expect(store.loadSnapshot(forKey: reopenedRecord.recoveryKey) == nil)

        reopenedRecord.updateRawJSON("{\"$type\":\"app.bsky.feed.post\",\"text\":\"discard me\"}")
        #expect(store.loadSnapshot(forKey: reopenedRecord.recoveryKey) != nil)
        reopenedRecord.requestTransition { }
        reopenedRecord.confirmPendingTransition()
        #expect(store.loadSnapshot(forKey: reopenedRecord.recoveryKey) == nil)
    }
}
