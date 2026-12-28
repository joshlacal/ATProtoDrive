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
}
