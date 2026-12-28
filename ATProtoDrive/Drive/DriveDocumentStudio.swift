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

enum DriveMarkdownParser {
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
}

enum DriveJSONPreviewResult: Sendable, Equatable {
    case valid(prettyText: String, root: DriveJSONNode)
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
            let prettyData: Data
            if JSONSerialization.isValidJSONObject(object) {
                prettyData = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            } else {
                prettyData = data
            }
            let pretty = String(decoding: prettyData, as: UTF8.self)
            let root = buildNode(from: object, key: nil, path: "$")
            return .valid(prettyText: pretty, root: root)
        } catch {
            return .invalid(message: error.localizedDescription)
        }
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
    case ready(insertions: Int, removals: Int, rows: [DriveTextChanges.Row], changedBlocks: [Int], whitespaceOnly: Bool, hasSpacingEdits: Bool)
    case tooComplex

    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.clean, .clean), (.tooComplex, .tooComplex):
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

    private var lineCount: Int {
        guard !draft.text.isEmpty else { return 1 }
        return draft.text.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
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
                        .disabled(draft.validation != nil || model.busy != nil)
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
        .disabled(model.busy != nil && model.busy != "Preparing preview")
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
        .task(id: DiffTaskKey(original: draft.original, current: draft.text)) {
            guard draft.item != nil else {
                diffState = .clean
                return
            }
            if draft.text.utf8.elementsEqual(draft.original.utf8) {
                diffState = .clean
                return
            }
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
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
        let original: String
        let current: String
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
                        text: draft.text,
                        fileExtension: fileExtension,
                        isMarkdown: isMarkdown,
                        isJSON: isJSON
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .preview:
                DriveDocumentPreviewPane(
                    text: draft.text,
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
            Text(lineCount == 1 ? "1 line" : "\(lineCount.formatted()) lines")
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
            if let busy = model.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(busy + "…")
                }
            } else {
                switch diffState {
                case .clean:
                    Text(draft.item == nil ? "Unsaved draft" : "No changes from saved version")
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
    let text: String
    let fileExtension: String
    let isMarkdown: Bool
    let isJSON: Bool

    @State private var markdownBlocks: [DriveMarkdownBlock] = []
    @State private var jsonResult: DriveJSONPreviewResult?
    @State private var jsonTreeMode = true

    var body: some View {
        Group {
            if isMarkdown {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(markdownBlocks.enumerated()), id: \.offset) { _, block in
                            markdownBlockView(block)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
                .environment(\.openURL, OpenURLAction { url in
                    DriveMarkdownLinkPolicy.isAllowed(url) ? .systemAction : .discarded
                })
                .task(id: text) {
                    let source = text
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    let parsed = await Task.detached(priority: .userInitiated) {
                        DriveMarkdownParser.parse(source)
                    }.value
                    guard !Task.isCancelled else { return }
                    markdownBlocks = parsed
                }
            } else if isJSON {
                VStack(spacing: 0) {
                    HStack {
                        Text("JSON Preview")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Picker("JSON display", selection: $jsonTreeMode) {
                            Text("Tree").tag(true)
                            Text("Formatted").tag(false)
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
                    ScrollView {
                        switch jsonResult {
                        case .none:
                            ProgressView()
                                .controlSize(.small)
                                .padding(24)
                        case .invalid(let message):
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
                        case .valid(let prettyText, let root):
                            if jsonTreeMode {
                                DriveJSONTreeRow(node: root, initiallyExpanded: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            } else {
                                Text(verbatim: prettyText)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                            }
                        }
                    }
                }
                .task(id: text) {
                    let source = text
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    let parsed = await Task.detached(priority: .userInitiated) {
                        DriveJSONFormatter.parse(source)
                    }.value
                    guard !Task.isCancelled else { return }
                    jsonResult = parsed
                }
            } else {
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
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func markdownBlockView(_ block: DriveMarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            VStack(alignment: .leading, spacing: 6) {
                inlineMarkdown(content)
                    .font(headingFont(for: level))
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                if level == 1 {
                    Divider()
                }
            }
            .padding(.top, level == 1 ? 2 : 6)

        case .paragraph(let content):
            inlineMarkdown(content)
                .font(.body)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .foregroundStyle(.secondary)
                        inlineMarkdown(entry)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.leading, 6)

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { offset, entry in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(offset + 1).")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        inlineMarkdown(entry)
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
                inlineMarkdown(content)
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

    private func inlineMarkdown(_ raw: String) -> Text {
        if let attributed = DriveMarkdownParser.inlineAttributedString(raw) {
            return Text(attributed)
        }
        return Text(verbatim: raw)
    }
}

private struct DriveJSONTreeRow: View {
    let node: DriveJSONNode
    @State private var expanded: Bool

    init(node: DriveJSONNode, initiallyExpanded: Bool = false) {
        self.node = node
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch node.kind {
            case .object(let children):
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(children) { child in
                            DriveJSONTreeRow(node: child)
                        }
                    }
                    .padding(.leading, 14)
                } label: {
                    HStack(spacing: 6) {
                        if let key = node.key {
                            Text(verbatim: key)
                                .foregroundStyle(.primary)
                        }
                        Text("{\(children.count)}")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .font(.system(.callout, design: .monospaced))
                }
            case .array(let children):
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(children) { child in
                            DriveJSONTreeRow(node: child)
                        }
                    }
                    .padding(.leading, 14)
                } label: {
                    HStack(spacing: 6) {
                        if let key = node.key {
                            Text(verbatim: key)
                                .foregroundStyle(.primary)
                        }
                        Text("[\(children.count)]")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    .font(.system(.callout, design: .monospaced))
                }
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
    }

    private func leafRow(value: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let key = node.key {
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
