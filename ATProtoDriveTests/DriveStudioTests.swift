import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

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
}
