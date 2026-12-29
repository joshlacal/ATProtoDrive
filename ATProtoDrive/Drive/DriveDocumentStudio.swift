import AppKit
import SwiftUI

enum DriveStudioMode: String, CaseIterable, Identifiable {
    case edit = "Edit"
    case split = "Split"
    case preview = "Preview"
    var id: Self { self }
}

// MARK: - Pure Swift Markdown Parser

enum DriveMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletList([String])
    case orderedList([String])
    case codeBlock(language: String?, code: String)
    case blockquote(String)
    case thematicBreak
}

enum DriveMarkdownLinkPolicy {
    static let allowedSchemes: Set<String> = ["https", "http", "mailto"]

    static func isAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else {
            return false
        }
        return allowedSchemes.contains(scheme)
    }
}

enum DriveRenderedMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case bulletList([AttributedString])
    case orderedList([AttributedString])
    case codeBlock(language: String?, code: String)
    case blockquote(AttributedString)
    case thematicBreak
}

enum DriveMarkdownParser {
    static func parseRendered(_ source: String) -> [DriveRenderedMarkdownBlock] {
        render(parse(source))
    }

    static func render(_ blocks: [DriveMarkdownBlock]) -> [DriveRenderedMarkdownBlock] {
        blocks.map { block in
            switch block {
            case .heading(let level, let text):
                .heading(level: level, text: inlineMarkdown(text))
            case .paragraph(let text):
                .paragraph(inlineMarkdown(text))
            case .bulletList(let items):
                .bulletList(items.map(inlineMarkdown))
            case .orderedList(let items):
                .orderedList(items.map(inlineMarkdown))
            case .codeBlock(let language, let code):
                .codeBlock(language: language, code: code)
            case .blockquote(let text):
                .blockquote(inlineMarkdown(text))
            case .thematicBreak:
                .thematicBreak
            }
        }
    }

    static func inlineAttributedString(_ raw: String) -> AttributedString? {
        guard var attributed = try? AttributedString(
            markdown: raw,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return nil
        }
        let disallowedRanges = attributed.runs[\.link].compactMap { url, range -> Range<AttributedString.Index>? in
            guard let url, !DriveMarkdownLinkPolicy.isAllowed(url) else {
                return nil
            }
            return range
        }
        for range in disallowedRanges {
            attributed[range].link = nil
        }
        return attributed
    }

    private static func inlineMarkdown(_ raw: String) -> AttributedString {
        inlineAttributedString(raw) ?? AttributedString(raw)
    }

    static func parse(_ source: String) -> [DriveMarkdownBlock] {
        let lines = source.components(separatedBy: .newlines)
        var blocks: [DriveMarkdownBlock] = []
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") {
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let current = lines[index]
                    if current.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    codeLines.append(current)
                    index += 1
                }
                blocks.append(.codeBlock(language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Thematic break
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                blocks.append(.thematicBreak)
                index += 1
                continue
            }

            // ATX Heading
            if let heading = parseHeading(trimmed) {
                blocks.append(heading)
                index += 1
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    let body = String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
                    quoteLines.append(body)
                    index += 1
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            // Unordered list
            if isBulletItem(trimmed) {
                var items: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard isBulletItem(candidate) else { break }
                    items.append(String(candidate.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.bulletList(items))
                continue
            }

            // Ordered list
            if let firstText = parseOrderedItem(trimmed) {
                var items: [String] = [firstText]
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard let nextText = parseOrderedItem(candidate) else { break }
                    items.append(nextText)
                    index += 1
                }
                blocks.append(.orderedList(items))
                continue
            }

            // Paragraph
            var paraLines: [String] = []
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty
                    || candidateTrimmed.hasPrefix("```")
                    || candidateTrimmed.hasPrefix(">")
                    || candidateTrimmed == "---" || candidateTrimmed == "***" || candidateTrimmed == "___"
                    || parseHeading(candidateTrimmed) != nil
                    || isBulletItem(candidateTrimmed)
                    || parseOrderedItem(candidateTrimmed) != nil {
                    break
                }
                paraLines.append(candidateTrimmed)
                index += 1
            }
            blocks.append(.paragraph(paraLines.joined(separator: " ")))
        }

        return blocks
    }

    private static func parseHeading(_ line: String) -> DriveMarkdownBlock? {
        var hashes = 0
        for char in line {
            if char == "#" { hashes += 1 } else { break }
        }
        guard (1...6).contains(hashes) else { return nil }
        let remainder = line.dropFirst(hashes)
        guard remainder.first == " " else { return nil }
        return .heading(level: hashes, text: String(remainder.dropFirst()).trimmingCharacters(in: .whitespaces))
    }

    private static func isBulletItem(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
    }

    private static func parseOrderedItem(_ line: String) -> String? {
        var digits = 0
        for char in line {
            if char.isNumber { digits += 1 } else { break }
        }
        guard digits > 0 else { return nil }
        let rest = line.dropFirst(digits)
        guard rest.hasPrefix(". ") else { return nil }
        return String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Pure Swift JSON Preview Formatter

enum DriveJSONNodeKind: Sendable, Equatable {
    case object([DriveJSONNode])
    case array([DriveJSONNode])
    case string(String)
    case number(String)
    case bool(Bool)
    case null
}

struct DriveJSONVisibleRow: Identifiable, Sendable, Equatable {
    let node: DriveJSONNode
    let depth: Int
    let isExpandable: Bool
    let isExpanded: Bool

    var id: String { node.id }
}

struct DriveJSONNode: Identifiable, Sendable, Equatable {
    let id: String
    let key: String?
    let kind: DriveJSONNodeKind

    var children: [DriveJSONNode]? {
        switch kind {
        case .object(let items), .array(let items):
            return items
        default:
            return nil
        }
    }

    func flattenedVisible(expanded: Set<String>) -> [DriveJSONVisibleRow] {
        var rows: [DriveJSONVisibleRow] = []
        func visit(_ node: DriveJSONNode, depth: Int) {
            let children = node.children
            let isExpandable = !(children?.isEmpty ?? true)
            let isExpanded = isExpandable && expanded.contains(node.id)
            rows.append(DriveJSONVisibleRow(
                node: node,
                depth: depth,
                isExpandable: isExpandable,
                isExpanded: isExpanded
            ))
            if isExpanded, let children {
                for child in children {
                    visit(child, depth: depth + 1)
                }
            }
        }
        visit(self, depth: 0)
        return rows
    }
}

enum DriveJSONPreviewMode: String, Hashable, Sendable, CaseIterable, Identifiable {
    case tree = "Tree"
    case formatted = "Formatted"
    var id: Self { self }
}

enum DriveJSONPreviewResult: Sendable, Equatable {
    case valid(prettyText: String, root: DriveJSONNode)
    case invalid(message: String)
}

enum DriveJSONModePreviewResult: Sendable, Equatable {
    case tree(DriveJSONNode)
    case formatted(String)
    case invalid(message: String)
}

enum DriveJSONFormatter {
    static func parse(_ source: String) -> DriveJSONPreviewResult {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid(message: "Empty JSON document")
        }
        guard let data = source.data(using: .utf8) else {
            return .invalid(message: "Invalid UTF-8 text")
        }
        do {
            let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let pretty = try formatPretty(object: object, fallbackData: data)
            let root = buildNode(from: object, key: nil, path: "$")
            return .valid(prettyText: pretty, root: root)
        } catch {
            return .invalid(message: error.localizedDescription)
        }
    }

    static func parse(_ source: String, mode: DriveJSONPreviewMode) -> DriveJSONModePreviewResult {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .invalid(message: "Empty JSON document")
        }
        guard let data = source.data(using: .utf8) else {
            return .invalid(message: "Invalid UTF-8 text")
        }
        do {
            let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            switch mode {
            case .tree:
                let root = buildNode(from: object, key: nil, path: "$")
                return .tree(root)
            case .formatted:
                let pretty = try formatPretty(object: object, fallbackData: data)
                return .formatted(pretty)
            }
        } catch {
            return .invalid(message: error.localizedDescription)
        }
    }

    private static func formatPretty(object: Any, fallbackData: Data) throws -> String {
        let prettyData: Data
        if JSONSerialization.isValidJSONObject(object) {
            prettyData = try JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        } else {
            prettyData = fallbackData
        }
        return String(decoding: prettyData, as: UTF8.self)
    }

    private static func buildNode(from value: Any, key: String?, path: String) -> DriveJSONNode {
        if let dict = value as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            let children = sortedKeys.map { k in
                buildNode(from: dict[k] as Any, key: k, path: "\(path).\(k)")
            }
            return DriveJSONNode(id: path, key: key, kind: .object(children))
        }
        if let array = value as? [Any] {
            let children = array.enumerated().map { index, element in
                buildNode(from: element, key: "[\(index)]", path: "\(path)[\(index)]")
            }
            return DriveJSONNode(id: path, key: key, kind: .array(children))
        }
        if let str = value as? String {
            return DriveJSONNode(id: path, key: key, kind: .string(str))
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return DriveJSONNode(id: path, key: key, kind: .bool(number.boolValue))
            }
            return DriveJSONNode(id: path, key: key, kind: .number(number.stringValue))
        }
        return DriveJSONNode(id: path, key: key, kind: .null)
    }
}

// MARK: - Diff Summary State

private enum DriveStudioDiffState: Equatable {
    case clean
    case loading
    case ready(insertions: Int, removals: Int, rows: [DriveTextChanges.Row], changedBlocks: [Int], whitespaceOnly: Bool, hasSpacingEdits: Bool)
    case tooComplex

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.clean, .clean), (.loading, .loading), (.tooComplex, .tooComplex):
            return true
        case (.ready(let li, let lr, let lrows, _, _, _), .ready(let ri, let rr, let rrows, _, _, _)):
            return li == ri && lr == rr && lrows.count == rrows.count
        default:
            return false
        }
    }
}

// MARK: - Inline Document Studio

struct DriveDocumentStudio: View {
    @Bindable var model: DriveBrowser
    @Bindable var draft: DriveTextDraft
    @Binding var isExpanded: Bool
    let onClose: () -> Void

    @State private var mode: DriveStudioMode
    @State private var showingDiff = false
    @State private var finding = false
    @State private var showMovePopover = false
    @State private var selection: TextSelection?
    @State private var viewport = DriveFindViewport.Target()
    @State private var names = DriveNameLookup()
    @State private var diffState: DriveStudioDiffState = .clean
    @State private var lastDiffShown = false
    @FocusState private var focus: Field?

    private enum Field { case name, body, find }

    private var fileExtension: String {
        (draft.filename as NSString).pathExtension.lowercased()
    }

    private var isMarkdown: Bool {
        fileExtension == "md" || fileExtension == "markdown"
    }

    private var isJSON: Bool {
        fileExtension == "json"
    }

    init(model: DriveBrowser, draft: DriveTextDraft, isExpanded: Binding<Bool>, onClose: @escaping () -> Void) {
        self.model = model
        self.draft = draft
        self._isExpanded = isExpanded
        self.onClose = onClose
        let ext = (draft.filename as NSString).pathExtension.lowercased()
        let initialMode: DriveStudioMode
        if model.readOnly {
            initialMode = .preview
        } else if ext == "md" || ext == "markdown" || ext == "json" {
            initialMode = .split
        } else {
            initialMode = .edit
        }
        _mode = State(initialValue: initialMode)
    }

    var body: some View {
        let nameInput = DriveNameLookup.Input(name: draft.filename)
        let checkedName = names.result(for: nameInput.name)

        VStack(spacing: 0) {
            studioHeader(nameInput: nameInput, checkedName: checkedName)
            Divider()

            if draft.item == nil, draft.validation == nil, case .occupied(let suggestion) = checkedName {
                HStack(spacing: 8) {
                    Label("That name is already in use. Drive will save this as “\(suggestion)”.", systemImage: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.quaternary.opacity(0.3))
                Divider()
            }

            if let problem = draft.validation ?? model.problem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if !model.readOnly && model.problem != nil && draft.item != nil {
                        Button("Save as Copy") {
                            model.saveTextCopy(draft.text, name: draft.name)
                        }
                        .controlSize(.small)
                        .disabled(draft.validation != nil || model.isMutatingDocument(draft.item?.id) || model.hasModalOperation)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(.quaternary.opacity(0.45))
                Divider()
            }

            if finding && !showingDiff {
                findBar
                Divider()
            }

            mainStageContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            studioFooter
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .disabled(model.isMutatingDocument(draft.item?.id) || model.hasModalOperation)
        .focusedSceneValue(\.driveTextDraft, draft)
        .onAppear {
            if !model.readOnly {
                focus = draft.item == nil ? .name : .body
            }
        }
        .onChange(of: draft.findRequest) {
            let actions = draft.takeFindActions()
            guard !actions.isEmpty else { return }
            if showingDiff { showingDiff = false }
            if mode == .preview && !model.readOnly { mode = .split }
            showFind()
            for action in actions where action != .show {
                find(backwards: action == .previous)
            }
        }
        .task(id: DiffTaskKey(
            draftID: ObjectIdentifier(draft),
            textRevision: draft.textRevision,
            savedRevision: draft.savedRevision,
            showingDiff: showingDiff
        )) {
            guard showingDiff else {
                lastDiffShown = false
                diffState = .clean
                return
            }
            let openedDiff = !lastDiffShown
            lastDiffShown = true
            guard draft.item != nil, draft.hasTextChanges else {
                diffState = .clean
                return
            }
            if openedDiff {
                diffState = .loading
            } else {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            let previous = draft.original
            let current = draft.text
            let computed = await Task.detached(priority: .utility) { () -> DriveStudioDiffState in
                do {
                    let changes = try DriveTextChanges(previous: previous, current: current)
                    return .ready(
                        insertions: changes.insertions,
                        removals: changes.removals,
                        rows: changes.rows,
                        changedBlocks: changes.changedBlocks,
                        whitespaceOnly: changes.whitespaceOnly,
                        hasSpacingEdits: changes.hasSpacingEdits
                    )
                } catch DriveTextChanges.Failure.tooComplex {
                    return .tooComplex
                } catch {
                    return .clean
                }
            }.value
            guard !Task.isCancelled else { return }
            diffState = computed
        }
    }

    private struct DiffTaskKey: Equatable {
        let draftID: ObjectIdentifier
        let textRevision: Int
        let savedRevision: Int
        let showingDiff: Bool
    }

    // MARK: - Header

    private func studioHeader(nameInput: DriveNameLookup.Input, checkedName: DriveNameReview.Result?) -> some View {
        HStack(spacing: 10) {
            if let item = draft.item {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.name)
                if model.readOnly {
                    Text("Read-only")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if draft.changed {
                    Text("Edited")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                TextField("Document name", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(maxWidth: 200)
                    .focused($focus, equals: .name)
                    .accessibilityLabel("Document name")
                    .task(id: nameInput) {
                        await names.update(nameInput, catalog: model.catalog, folder: model.query.folder)
                    }
                    .onSubmit { focus = .body }
            }

            if !showingDiff {
                if model.readOnly {
                    Picker("View mode", selection: $mode) {
                        Text("Source").tag(DriveStudioMode.edit)
                        Text("Preview").tag(DriveStudioMode.preview)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 128)
                } else {
                    Picker("Editor mode", selection: $mode) {
                        ForEach(DriveStudioMode.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 172)
                }
            }

            Spacer(minLength: 6)

            if draft.item != nil && !model.readOnly {
                Button {
                    showingDiff.toggle()
                } label: {
                    Text("Diff")
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                .tint(showingDiff ? Color.accentColor : nil)
                .help("Compare working edits against the last saved version")
            }

            if !showingDiff {
                Button("Find in Document", systemImage: "magnifyingglass") {
                    if mode == .preview && !model.readOnly { mode = .split }
                    showFind()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Find in Document (⌘F)")
            }

            if !model.readOnly, let item = draft.item, model.query.section != .trash {
                Button("Move to…", systemImage: "folder") {
                    showMovePopover = true
                }
                .controlSize(.small)
                .help("Move document to another folder")
                .popover(isPresented: $showMovePopover, arrowEdge: .bottom) {
                    DriveMoveTreePopover(model: model, selection: [item.id]) {
                        showMovePopover = false
                    }
                }
            }

            if !model.readOnly && draft.item != nil && draft.changed {
                Button("Revert") {
                    draft.revert()
                    model.problem = nil
                }
                .controlSize(.small)
                .help("Discard unsaved edits and revert to the last saved version")
            }

            if !model.readOnly {
                if model.problem != nil && draft.item != nil {
                    Button("Save as Copy") {
                        model.saveTextCopy(draft.text, name: draft.name)
                    }
                    .controlSize(.small)
                    .disabled(draft.validation != nil)
                }

                Button(draft.item == nil ? "Create" : "Save Version") {
                    model.saveText(draft.text, name: draft.filename, id: draft.item?.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!draft.canSave || (draft.item == nil && checkedName == nil))
            }

            Button {
                isExpanded.toggle()
            } label: {
                Image(systemName: isExpanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .buttonStyle(.borderless)
            .help(isExpanded ? "Show File List" : "Expand Stage")
            .accessibilityLabel(isExpanded ? "Show File List" : "Expand Stage")

            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close Document Studio")
            .accessibilityLabel("Close Document Studio")
        }
        .padding(.horizontal, 14)
        .frame(height: 42)
        .background(.quaternary.opacity(0.25))
    }

    // MARK: - Find Bar

    private var findBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Find in document", text: $draft.query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($focus, equals: .find)
                .accessibilityLabel("Find in document")
                .onSubmit { find() }
                .task(id: draft.searchRevision) {
                    guard !draft.query.isEmpty else { return }
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    await draft.countMatches()
                }
            if let status = draft.findStatus {
                Text(status)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Group {
                Button("Previous Match", systemImage: "chevron.up") { find(backwards: true) }
                    .help("Previous Match (⇧⌘G)")
                Button("Next Match", systemImage: "chevron.down") { find() }
                    .help("Next Match (⌘G or Return)")
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)
            .disabled(draft.query.isEmpty || draft.noMatch)
            Button("Done") {
                draft.endFind()
                finding = false
                if !model.readOnly { focus = .body }
            }
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.2))
        .onDisappear {
            if finding { draft.endFind() }
        }
    }

    // MARK: - Main Stage Body

    @ViewBuilder
    private var mainStageContent: some View {
        if showingDiff {
            DriveInlineDiffView(diffState: diffState)
        } else {
            switch mode {
            case .edit:
                sourceEditorPane
            case .split:
                HStack(spacing: 0) {
                    sourceEditorPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Rectangle()
                        .fill(.separator)
                        .frame(width: 1)
                        .accessibilityHidden(true)
                    DriveDocumentPreviewPane(
                        draft: draft,
                        textRevision: draft.textRevision,
                        fileExtension: fileExtension,
                        isMarkdown: isMarkdown,
                        isJSON: isJSON
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .preview:
                DriveDocumentPreviewPane(
                    draft: draft,
                    textRevision: draft.textRevision,
                    fileExtension: fileExtension,
                    isMarkdown: isMarkdown,
                    isJSON: isJSON
                )
            }
        }
    }

    @ViewBuilder
    private var sourceEditorPane: some View {
        if model.readOnly {
            ScrollView {
                Text(verbatim: draft.text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.45))
        } else {
            TextEditor(text: $draft.text, selection: $selection)
                .font(.system(.body, design: .monospaced))
                .focused($focus, equals: .body)
                .accessibilityLabel("Document text")
                .background(DriveFindViewport(target: viewport).allowsHitTesting(false))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.45))
        }
    }

    // MARK: - Footer

    private var studioFooter: some View {
        HStack(spacing: 12) {
            Text("\(draft.text.utf8.count.formatted()) bytes · UTF-8")
                .monospacedDigit()
            Text("·")
            Text(draft.lineCount == 1 ? "1 line" : "\(draft.lineCount.formatted()) lines")
                .monospacedDigit()
            if let item = draft.item {
                Text("·")
                Text("Version \(item.versions.count)")
                    .monospacedDigit()
            } else {
                Text("·")
                Text("New document")
            }
            Spacer(minLength: 0)
            if let busy = model.isMutatingDocument(draft.item?.id) ? (model.activeMutationLabel ?? "Saving") : model.modalBusy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(busy + "…")
                }
            } else if !showingDiff {
                if draft.item == nil {
                    Text("Unsaved draft")
                } else {
                    Text(draft.changed ? "Modified from saved version" : "No changes from saved version")
                }
            } else {
                switch diffState {
                case .clean:
                    Text(draft.item == nil ? "Unsaved draft" : "No changes from saved version")
                case .loading:
                    Text("Comparing changes…")
                case .tooComplex:
                    Text(draft.changed ? "Modified (diff unavailable)" : "No changes from saved version")
                case .ready(let insertions, let removals, _, _, _, _):
                    if insertions == 0 && removals == 0 {
                        Text(draft.changed ? "Line endings or encoding changed" : "No changes from saved version")
                    } else {
                        Text("+\(insertions.formatted()) -\(removals.formatted()) lines from saved version")
                            .monospacedDigit()
                    }
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 26)
        .background(.quaternary.opacity(0.25))
    }

    private func showFind() {
        finding = true
        focus = .find
    }

    private func find(backwards: Bool = false) {
        draft.navigateFind(backwards: backwards) { range in
            selection = TextSelection(range: range)
            viewport.reveal(NSRange(range, in: draft.text))
        }
    }
}

// MARK: - Inline Diff View

private struct DriveInlineDiffView: View {
    let diffState: DriveStudioDiffState
    @State private var changesOnly = false
    @State private var showWhitespace = false

    var body: some View {
        switch diffState {
        case .clean:
            ContentUnavailableView(
                "No changes from saved version",
                systemImage: "equal.circle",
                description: Text("Edit the document to compare line-by-line changes against the last saved version.")
            )
        case .loading:
            ProgressView("Comparing changes…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .tooComplex:
            ContentUnavailableView(
                "Too much text to diff inline",
                systemImage: "text.alignleft",
                description: Text("Inline diff supports documents up to 64 KiB and 1,024 lines.")
            )
        case .ready(let insertions, let removals, let rows, _, _, _):
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Label("\(insertions.formatted()) added", systemImage: "plus.circle.fill")
                        .foregroundStyle(.green)
                        .monospacedDigit()
                    Label("\(removals.formatted()) removed", systemImage: "minus.circle.fill")
                        .foregroundStyle(.red)
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    Toggle("Changes only", isOn: $changesOnly)
                        .controlSize(.small)
                    Toggle("Show spaces", isOn: $showWhitespace)
                        .controlSize(.small)
                }
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.2))
                Divider()
                let displayed = changesOnly ? rows.filter(\.changed) : rows
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(displayed) { row in
                            diffRow(row)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func diffRow(_ row: DriveTextChanges.Row) -> some View {
        let tint: Color = row.added ? .green : (row.removed ? .red : .secondary)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(row.previousLine.map(String.init) ?? "")
                .frame(width: 32, alignment: .trailing)
                .monospacedDigit()
            Text(row.currentLine.map(String.init) ?? "")
                .frame(width: 32, alignment: .trailing)
                .monospacedDigit()
            Text(row.added ? "+" : row.removed ? "−" : " ")
                .foregroundStyle(tint)
                .bold()
            Text(verbatim: row.display(showWhitespace: showWhitespace))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(.callout, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 3)
        .background(tint.opacity(row.changed ? 0.11 : 0))
    }
}

// MARK: - Rendered Preview Pane (Markdown, JSON, Plain Text)

private struct DriveDocumentPreviewPane: View {
    let draft: DriveTextDraft
    let textRevision: Int
    let fileExtension: String
    let isMarkdown: Bool
    let isJSON: Bool

    @State private var markdownBlocks: [DriveRenderedMarkdownBlock] = []
    @State private var lastMarkdownKey: PreviewRevisionKey?
    @State private var jsonMode: DriveJSONPreviewMode = .tree
    @State private var jsonResult: DriveJSONModePreviewResult?
    @State private var lastJSONKey: PreviewRevisionKey?
    @State private var expandedJSONNodes: Set<String> = ["$"]
    @State private var plainText: String?
    @State private var lastPlainTextKey: PreviewRevisionKey?

    private struct PreviewRevisionKey: Equatable {
        let draftID: ObjectIdentifier
        let revision: Int
    }

    private struct JSONTaskKey: Equatable {
        let draftID: ObjectIdentifier
        let revision: Int
        let mode: DriveJSONPreviewMode
    }

    private var revisionKey: PreviewRevisionKey {
        PreviewRevisionKey(draftID: ObjectIdentifier(draft), revision: textRevision)
    }

    var body: some View {
        Group {
            if isMarkdown {
                DriveMarkdownPreviewBody(blocks: markdownBlocks)
                    .task(id: revisionKey) {
                        let key = revisionKey
                        let shouldDebounce = lastMarkdownKey?.draftID == key.draftID && lastMarkdownKey != nil
                        if lastMarkdownKey?.draftID != key.draftID {
                            markdownBlocks = []
                        }
                        if shouldDebounce {
                            do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                        }
                        let source = draft.text
                        let parsed = await Task.detached(priority: .userInitiated) {
                            DriveMarkdownParser.parseRendered(source)
                        }.value
                        guard !Task.isCancelled else { return }
                        lastMarkdownKey = key
                        markdownBlocks = parsed
                    }
            } else if isJSON {
                VStack(spacing: 0) {
                    HStack {
                        Text("JSON Preview")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Picker("JSON display", selection: $jsonMode) {
                            Text("Tree").tag(DriveJSONPreviewMode.tree)
                            Text("Formatted").tag(DriveJSONPreviewMode.formatted)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.mini)
                        .frame(width: 136)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.quaternary.opacity(0.18))
                    Divider()
                    DriveJSONPreviewBody(
                        mode: jsonMode,
                        result: jsonResult,
                        expanded: $expandedJSONNodes
                    )
                }
                .task(id: JSONTaskKey(draftID: ObjectIdentifier(draft), revision: textRevision, mode: jsonMode)) {
                    let key = PreviewRevisionKey(draftID: ObjectIdentifier(draft), revision: textRevision)
                    let mode = jsonMode
                    let switchedDraft = lastJSONKey?.draftID != key.draftID
                    let shouldDebounce = !switchedDraft && lastJSONKey != nil && lastJSONKey?.revision != key.revision
                    if switchedDraft {
                        jsonResult = nil
                        expandedJSONNodes = ["$"]
                    }
                    if shouldDebounce {
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                    let source = draft.text
                    let parsed = await Task.detached(priority: .userInitiated) {
                        DriveJSONFormatter.parse(source, mode: mode)
                    }.value
                    guard !Task.isCancelled else { return }
                    lastJSONKey = key
                    jsonResult = parsed
                }
            } else {
                DrivePlainTextPreviewBody(
                    text: plainText ?? "",
                    fileExtension: fileExtension
                )
                .task(id: revisionKey) {
                    let key = revisionKey
                    let shouldDebounce = lastPlainTextKey?.draftID == key.draftID && lastPlainTextKey != nil
                    if shouldDebounce {
                        do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    lastPlainTextKey = key
                    plainText = draft.text
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct DrivePlainTextPreviewBody: View {
    let text: String
    let fileExtension: String

    var body: some View {
        ScrollView {
            Text(verbatim: text.isEmpty ? "Empty document" : text)
                .font(fileExtension == "txt" ? .body : .system(.callout, design: .monospaced))
                .foregroundStyle(text.isEmpty ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
        }
    }
}

private struct DriveMarkdownPreviewBody: View {
    let blocks: [DriveRenderedMarkdownBlock]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(blocks.indices, id: \.self) { index in
                    markdownBlockView(blocks[index])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
        }
        .environment(\.openURL, OpenURLAction { url in
            DriveMarkdownLinkPolicy.isAllowed(url) ? .systemAction : .discarded
        })
    }

    @ViewBuilder
    private func markdownBlockView(_ block: DriveRenderedMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            VStack(alignment: .leading, spacing: 6) {
                Text(content)
                    .font(headingFont(for: level))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                if level == 1 {
                    Divider()
                }
            }
            .padding(.top, level == 1 ? 2 : 6)

        case .paragraph(let content):
            Text(content)
                .font(.body)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        Text(items[index])
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 6)

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1).")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(items[index])
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 6)

        case .codeBlock(let language, let code):
            VStack(alignment: .leading, spacing: 4) {
                if let language {
                    Text(language)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(verbatim: code)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 6))

        case .blockquote(let content):
            HStack(spacing: 10) {
                Rectangle()
                    .fill(.separator)
                    .frame(width: 3)
                Text(content)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.vertical, 2)

        case .thematicBreak:
            Divider()
                .padding(.vertical, 4)
        }
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1: .title.bold()
        case 2: .title3.weight(.semibold)
        case 3: .headline
        default: .subheadline.weight(.semibold)
        }
    }
}

private struct DriveJSONPreviewBody: View {
    let mode: DriveJSONPreviewMode
    let result: DriveJSONModePreviewResult?
    @Binding var expanded: Set<String>

    var body: some View {
        ScrollView {
            switch (mode, result) {
            case (_, .invalid(let message)):
                VStack(alignment: .leading, spacing: 8) {
                    Label("Invalid JSON", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.headline)
                    Text(message)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            case (.tree, .tree(let root)):
                DriveJSONTreeView(root: root, expanded: $expanded)
            case (.formatted, .formatted(let prettyText)):
                Text(verbatim: prettyText)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            default:
                ProgressView()
                    .controlSize(.small)
                    .padding(24)
            }
        }
    }
}

private struct DriveJSONTreeView: View {
    let root: DriveJSONNode
    @Binding var expanded: Set<String>

    var body: some View {
        let rows = root.flattenedVisible(expanded: expanded)
        LazyVStack(alignment: .leading, spacing: 3) {
            ForEach(rows) { row in
                DriveJSONVisibleRowView(row: row) {
                    if expanded.contains(row.id) {
                        expanded.remove(row.id)
                    } else {
                        expanded.insert(row.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}

private struct DriveJSONVisibleRowView: View {
    let row: DriveJSONVisibleRow
    let onToggle: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            if row.isExpandable {
                Button(action: onToggle) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.isExpanded ? "Collapse \(row.node.key ?? "node")" : "Expand \(row.node.key ?? "node")")
                .accessibilityValue(row.isExpanded ? "Expanded" : "Collapsed")
            } else {
                Spacer().frame(width: 14)
            }

            switch row.node.kind {
            case .object(let children):
                containerLabel(badge: "{\(children.count)}")
            case .array(let children):
                containerLabel(badge: "[\(children.count)]")
            case .string(let value):
                leafRow(value: "\"\(value)\"", color: .cyan)
            case .number(let value):
                leafRow(value: value, color: .orange)
            case .bool(let value):
                leafRow(value: value ? "true" : "false", color: .purple)
            case .null:
                leafRow(value: "null", color: .secondary)
            }
        }
        .padding(.leading, CGFloat(row.depth) * 14)
    }

    @ViewBuilder
    private func containerLabel(badge: String) -> some View {
        let label = HStack(spacing: 6) {
            if let key = row.node.key {
                Text(verbatim: key)
                    .foregroundStyle(.primary)
            }
            Text(badge)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .font(.system(.callout, design: .monospaced))

        if row.isExpandable {
            Button(action: onToggle) {
                label
            }
            .buttonStyle(.plain)
        } else {
            label
        }
    }

    private func leafRow(value: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let key = row.node.key {
                Text(verbatim: "\(key):")
                    .foregroundStyle(.secondary)
            }
            Text(verbatim: value)
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
        .font(.system(.callout, design: .monospaced))
    }
}
