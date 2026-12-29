import AppKit
import Foundation
import SwiftUI

/// Immutable, deterministic tree model for rendering structured JSON across inspector surfaces.
public struct JSONTreeNode: Identifiable, Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        case object([JSONTreeNode])
        case array([JSONTreeNode])
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    public let id: String
    public let key: String?
    public let value: Value

    public init(id: String, key: String?, value: Value) {
        self.id = id
        self.key = key
        self.value = value
    }

    public var isContainer: Bool {
        switch value {
        case .object, .array: true
        default: false
        }
    }

    public var isExpandable: Bool {
        !children.isEmpty
    }

    public var children: [JSONTreeNode] {
        switch value {
        case .object(let children), .array(let children): children
        default: []
        }
    }

    public var collapsedSummary: String {
        switch value {
        case .object(let children):
            children.count == 1 ? "{1 key}" : "{\(children.count) keys}"
        case .array(let children):
            children.count == 1 ? "[1 item]" : "[\(children.count) items]"
        case .string(let text):
            "\"\(text)\""
        case .number(let number):
            number
        case .bool(let flag):
            flag ? "true" : "false"
        case .null:
            "null"
        }
    }

    /// Lazily formats this node for clipboard copying. Container subtrees are serialized to
    /// sorted, pretty-printed JSON on demand rather than eagerly during parse.
    nonisolated public func serializedCopyString() -> String {
        switch value {
        case .string(let text):
            return text
        case .number(let number):
            return number
        case .bool(let flag):
            return flag ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            let object = toJSONObject()
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(
                      withJSONObject: object,
                      options: [.prettyPrinted, .sortedKeys]
                  ),
                  let text = String(data: data, encoding: .utf8) else {
                return collapsedSummary
            }
            return text
        }
    }

    nonisolated internal func toJSONObject() -> Any {
        switch value {
        case .object(let children):
            var dict: [String: Any] = [:]
            dict.reserveCapacity(children.count)
            for child in children {
                if let key = child.key {
                    dict[key] = child.toJSONObject()
                }
            }
            return dict
        case .array(let children):
            return children.map { $0.toJSONObject() }
        case .string(let text):
            return text
        case .number(let text):
            if let intVal = Int64(text) {
                return NSNumber(value: intVal)
            }
            if let uintVal = UInt64(text) {
                return NSNumber(value: uintVal)
            }
            if let decimal = Decimal(string: text), !decimal.isNaN {
                return NSDecimalNumber(decimal: decimal)
            }
            if let doubleVal = Double(text), doubleVal.isFinite {
                return NSNumber(value: doubleVal)
            }
            return text
        case .bool(let flag):
            return NSNumber(value: flag)
        case .null:
            return NSNull()
        }
    }

    /// Projects visible nodes into a flat list for `LazyVStack` rendering based on `expanded`.
    nonisolated public func flattenedVisibleRows(
        expanded: Set<String>,
        unwrapRootContainer: Bool = true,
        includeEmptyRoot: Bool = true,
        treatEmptyContainersAsExpandable: Bool = false
    ) -> [JSONTreeVisibleRow] {
        var rows: [JSONTreeVisibleRow] = []

        func visit(_ node: JSONTreeNode, depth: Int) {
            let children = node.children
            let isExpandable = treatEmptyContainersAsExpandable ? node.isContainer : !children.isEmpty
            let isExpanded = isExpandable && expanded.contains(node.id)
            rows.append(
                JSONTreeVisibleRow(
                    node: node,
                    depth: depth,
                    isExpandable: isExpandable,
                    isExpanded: isExpanded
                )
            )
            if isExpanded && !children.isEmpty {
                for child in children {
                    visit(child, depth: depth + 1)
                }
            }
        }

        if unwrapRootContainer {
            switch value {
            case .object(let children), .array(let children):
                if !children.isEmpty {
                    for child in children {
                        visit(child, depth: 0)
                    }
                } else if includeEmptyRoot {
                    visit(self, depth: 0)
                }
            default:
                visit(self, depth: 0)
            }
        } else {
            visit(self, depth: 0)
        }

        return rows
    }

    /// Parses a UTF-8 JSON string into a deterministic tree with alphabetically sorted object keys.
    nonisolated public static func parse(rawJSON: String) -> JSONTreeNode? {
        PreparedJSONTree.parse(rawJSON: rawJSON)?.root
    }

    nonisolated public static func allContainerIDs(in root: JSONTreeNode) -> Set<String> {
        var ids = Set<String>()
        func collect(_ node: JSONTreeNode) {
            if node.isContainer {
                ids.insert(node.id)
                for child in node.children {
                    collect(child)
                }
            }
        }
        collect(root)
        return ids
    }

    nonisolated public static func defaultExpandedIDs(in root: JSONTreeNode, maxDepth: Int = 1) -> Set<String> {
        var ids = Set<String>()
        func collect(_ node: JSONTreeNode, depth: Int) {
            guard node.isContainer, depth <= maxDepth else { return }
            ids.insert(node.id)
            for child in node.children {
                collect(child, depth: depth + 1)
            }
        }
        collect(root, depth: 0)
        return ids
    }
    /// Formats this node's value for clipboard export (raw text for scalars, pretty JSON for containers).
    nonisolated public func formattedCopyValue() -> String {
        switch value {
        case .string(let text):
            return text
        case .number(let number):
            return number
        case .bool(let flag):
            return flag ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            let object = toJSONObject()
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(
                      withJSONObject: object,
                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                  ),
                  let text = String(data: data, encoding: .utf8) else {
                return collapsedSummary
            }
            return text
        }
    }

    /// Returns a pruned tree retaining nodes matching `query` (by key, path, or scalar value) and their ancestors.
    nonisolated public func filtered(matching query: String) -> JSONTreeNode? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return self }

        let keyMatches = key?.localizedStandardContains(needle) == true
        let pathMatches = id.localizedStandardContains(needle)

        switch value {
        case .object(let children):
            if keyMatches {
                return self
            }
            let matchingChildren = children.compactMap { $0.filtered(matching: needle) }
            guard !matchingChildren.isEmpty else { return nil }
            return JSONTreeNode(id: id, key: key, value: .object(matchingChildren))
        case .array(let children):
            if keyMatches {
                return self
            }
            let matchingChildren = children.compactMap { $0.filtered(matching: needle) }
            guard !matchingChildren.isEmpty else { return nil }
            return JSONTreeNode(id: id, key: key, value: .array(matchingChildren))
        case .string(let text):
            return (keyMatches || pathMatches || text.localizedStandardContains(needle)) ? self : nil
        case .number(let number):
            return (keyMatches || pathMatches || number.localizedStandardContains(needle)) ? self : nil
        case .bool(let flag):
            let text = flag ? "true" : "false"
            return (keyMatches || pathMatches || text.localizedStandardContains(needle)) ? self : nil
        case .null:
            return (keyMatches || pathMatches || "null".localizedStandardContains(needle)) ? self : nil
        }
    }

    /// Counts matching leaf/key nodes within a tree for a search query.
    nonisolated public static func matchingLeafCount(in root: JSONTreeNode) -> Int {
        switch root.value {
        case .object(let children), .array(let children):
            return children.reduce(0) { $0 + matchingLeafCount(in: $1) }
        case .string, .number, .bool, .null:
            return 1
        }
    }
}

/// Flattened visible row projection for rendering a `JSONTreeNode` inside a `LazyVStack`.
public struct JSONTreeVisibleRow: Identifiable, Equatable, Sendable {
    public let node: JSONTreeNode
    public let depth: Int
    public let isExpandable: Bool
    public let isExpanded: Bool

    public var id: String { node.id }

    public init(node: JSONTreeNode, depth: Int, isExpandable: Bool, isExpanded: Bool) {
        self.node = node
        self.depth = depth
        self.isExpandable = isExpandable
        self.isExpanded = isExpanded
    }
}

/// Pre-parsed, immutable `Sendable` JSON tree with single-pass container and expansion indexes.
public struct PreparedJSONTree: Equatable, Sendable {
    public let root: JSONTreeNode
    public let allContainerIDs: Set<String>
    public let allExpandableChildIDs: Set<String>
    public let defaultExpandedIDs: Set<String>
    public let defaultExpandedTopLevelChildIDs: Set<String>

    public init(
        root: JSONTreeNode,
        allContainerIDs: Set<String>,
        allExpandableChildIDs: Set<String>,
        defaultExpandedIDs: Set<String>,
        defaultExpandedTopLevelChildIDs: Set<String>
    ) {
        self.root = root
        self.allContainerIDs = allContainerIDs
        self.allExpandableChildIDs = allExpandableChildIDs
        self.defaultExpandedIDs = defaultExpandedIDs
        self.defaultExpandedTopLevelChildIDs = defaultExpandedTopLevelChildIDs
    }

    /// Parses raw UTF-8 JSON and precomputes all container and default-expansion IDs in one pass.
    nonisolated public static func parse(rawJSON: String, defaultMaxDepth: Int = 1) -> PreparedJSONTree? {
        guard let data = rawJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }

        var allContainerIDs = Set<String>()
        var allExpandableChildIDs = Set<String>()
        var defaultExpandedIDs = Set<String>()
        var defaultExpandedTopLevelChildIDs = Set<String>()

        let root = makeNode(
            from: object,
            key: nil,
            path: "$",
            depth: 0,
            defaultMaxDepth: defaultMaxDepth,
            allContainerIDs: &allContainerIDs,
            allExpandableChildIDs: &allExpandableChildIDs,
            defaultExpandedIDs: &defaultExpandedIDs,
            defaultExpandedTopLevelChildIDs: &defaultExpandedTopLevelChildIDs
        )

        return PreparedJSONTree(
            root: root,
            allContainerIDs: allContainerIDs,
            allExpandableChildIDs: allExpandableChildIDs,
            defaultExpandedIDs: defaultExpandedIDs,
            defaultExpandedTopLevelChildIDs: defaultExpandedTopLevelChildIDs
        )
    }

    /// Parses and indexes raw JSON off `@MainActor`, respecting structured task cancellation.
    nonisolated public static func prepare(
        rawJSON: String,
        defaultMaxDepth: Int = 1
    ) async -> PreparedJSONTree? {
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> PreparedJSONTree? in
            guard !Task.isCancelled else { return nil }
            return PreparedJSONTree.parse(rawJSON: rawJSON, defaultMaxDepth: defaultMaxDepth)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated public func flattenedVisibleRows(
        expanded: Set<String>,
        unwrapRootContainer: Bool = true,
        includeEmptyRoot: Bool = true,
        treatEmptyContainersAsExpandable: Bool = false
    ) -> [JSONTreeVisibleRow] {
        root.flattenedVisibleRows(
            expanded: expanded,
            unwrapRootContainer: unwrapRootContainer,
            includeEmptyRoot: includeEmptyRoot,
            treatEmptyContainersAsExpandable: treatEmptyContainersAsExpandable
        )
    }

    nonisolated private static func makeNode(
        from raw: Any,
        key: String?,
        path: String,
        depth: Int,
        defaultMaxDepth: Int,
        allContainerIDs: inout Set<String>,
        allExpandableChildIDs: inout Set<String>,
        defaultExpandedIDs: inout Set<String>,
        defaultExpandedTopLevelChildIDs: inout Set<String>
    ) -> JSONTreeNode {
        if let dict = raw as? [String: Any] {
            allContainerIDs.insert(path)
            if depth <= defaultMaxDepth {
                defaultExpandedIDs.insert(path)
            }
            let sortedKeys = dict.keys.sorted()
            var children: [JSONTreeNode] = []
            children.reserveCapacity(sortedKeys.count)
            for childKey in sortedKeys {
                children.append(
                    makeNode(
                        from: dict[childKey] as Any,
                        key: childKey,
                        path: "\(path).\(childKey)",
                        depth: depth + 1,
                        defaultMaxDepth: defaultMaxDepth,
                        allContainerIDs: &allContainerIDs,
                        allExpandableChildIDs: &allExpandableChildIDs,
                        defaultExpandedIDs: &defaultExpandedIDs,
                        defaultExpandedTopLevelChildIDs: &defaultExpandedTopLevelChildIDs
                    )
                )
            }
            if !children.isEmpty && depth >= 1 {
                allExpandableChildIDs.insert(path)
                if depth == 1 {
                    defaultExpandedTopLevelChildIDs.insert(path)
                }
            }
            return JSONTreeNode(id: path, key: key, value: .object(children))
        }
        if let array = raw as? [Any] {
            allContainerIDs.insert(path)
            if depth <= defaultMaxDepth {
                defaultExpandedIDs.insert(path)
            }
            var children: [JSONTreeNode] = []
            children.reserveCapacity(array.count)
            for (index, element) in array.enumerated() {
                children.append(
                    makeNode(
                        from: element,
                        key: "[\(index)]",
                        path: "\(path)[\(index)]",
                        depth: depth + 1,
                        defaultMaxDepth: defaultMaxDepth,
                        allContainerIDs: &allContainerIDs,
                        allExpandableChildIDs: &allExpandableChildIDs,
                        defaultExpandedIDs: &defaultExpandedIDs,
                        defaultExpandedTopLevelChildIDs: &defaultExpandedTopLevelChildIDs
                    )
                )
            }
            if !children.isEmpty && depth >= 1 {
                allExpandableChildIDs.insert(path)
                if depth == 1 {
                    defaultExpandedTopLevelChildIDs.insert(path)
                }
            }
            return JSONTreeNode(id: path, key: key, value: .array(children))
        }
        if let string = raw as? String {
            return JSONTreeNode(id: path, key: key, value: .string(string))
        }
        if let number = raw as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return JSONTreeNode(id: path, key: key, value: .bool(number.boolValue))
            }
            return JSONTreeNode(id: path, key: key, value: .number(number.stringValue))
        }
        return JSONTreeNode(id: path, key: key, value: .null)
    }
}

private struct JSONSyntaxPalette {
    let key: Color
    let string: Color
    let number: Color
    let boolean: Color
    let null: Color

    init(colorScheme: ColorScheme) {
        if colorScheme == .dark {
            self.key = Color(red: 0.43, green: 0.80, blue: 0.98)
            self.string = Color(red: 0.46, green: 0.86, blue: 0.56)
            self.number = Color(red: 1.0, green: 0.72, blue: 0.36)
            self.boolean = Color(red: 0.78, green: 0.62, blue: 1.0)
            self.null = .secondary
        } else {
            self.key = Color(red: 0.04, green: 0.42, blue: 0.64)
            self.string = Color(red: 0.10, green: 0.52, blue: 0.24)
            self.number = Color(red: 0.72, green: 0.36, blue: 0.02)
            self.boolean = Color(red: 0.46, green: 0.20, blue: 0.74)
            self.null = .secondary
        }
    }
}

/// Interactive, collapsible, syntax-tinted SF Mono JSON tree view for `BrowserInspectorView`.
public struct JSONTreeView: View {
    public let rawJSON: String
    public let onOpenATURI: ((String) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var preparedTree: PreparedJSONTree?
    @State private var preparedForRawJSON: String?
    @State private var expandedIDs: Set<String> = []
    @State private var filterText = ""
    @State private var isFilterVisible = false
    @State private var copyFeedback: String?
    @FocusState private var isFilterFocused: Bool

    public init(rawJSON: String, onOpenATURI: ((String) -> Void)? = nil) {
        self.rawJSON = rawJSON
        self.onOpenATURI = onOpenATURI
    }

    private var activeTree: PreparedJSONTree? {
        preparedForRawJSON == rawJSON ? preparedTree : nil
    }

    private var isFiltering: Bool {
        !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        let tree = activeTree
        let displayedRoot = tree.flatMap { isFiltering ? $0.root.filtered(matching: filterText) : $0.root }
        let palette = JSONSyntaxPalette(colorScheme: colorScheme)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("JSON")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                if let copyFeedback {
                    Label(copyFeedback, systemImage: "checkmark")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
                if tree != nil {
                    Button {
                        isFilterVisible.toggle()
                        if isFilterVisible {
                            isFilterFocused = true
                        } else {
                            filterText = ""
                        }
                    } label: {
                        Image(systemName: isFilterVisible || isFiltering ? "magnifyingglass.circle.fill" : "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(isFilterVisible || isFiltering ? DriveTheme.systemAccent : .secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Filter JSON keys and values")
                    .accessibilityLabel("Filter JSON")
                }

                if let tree, tree.root.isContainer, !isFiltering {
                    let allIDs = tree.allContainerIDs
                    let allExpanded = allIDs.isSubset(of: expandedIDs)
                    Button(allExpanded ? "Collapse All" : "Expand All") {
                        expandedIDs = allExpanded ? [tree.root.id] : allIDs
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Button {
                    copyString(rawJSON, feedback: "Copied JSON")
                } label: {
                    Label(copyFeedback == "Copied JSON" ? "Copied" : "Copy", systemImage: copyFeedback == "Copied JSON" ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copyFeedback == "Copied JSON" ? DriveTheme.encryptedGreen : DriveTheme.systemAccent)
                }
                .buttonStyle(.plain)
                .help("Copy raw JSON to clipboard")
            }

            if isFilterVisible {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Filter keys or values…", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.system(.caption, design: .monospaced))
                        .focused($isFilterFocused)
                        .onExitCommand {
                            if !filterText.isEmpty {
                                filterText = ""
                            } else {
                                isFilterVisible = false
                            }
                        }
                    if isFiltering, let displayedRoot {
                        Text("\(JSONTreeNode.matchingLeafCount(in: displayedRoot))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    if !filterText.isEmpty {
                        Button {
                            filterText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear JSON filter")
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(DriveTheme.elevatedControlFill, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(isFilterFocused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider, lineWidth: isFilterFocused ? 1.5 : 1)
                )
            }

            if preparedForRawJSON != rawJSON {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Parsing JSON…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            } else if let tree {
                if let displayedRoot {
                    let rows: [JSONTreeVisibleRow] = if isFiltering {
                        displayedRoot.flattenedVisibleRows(
                            expanded: JSONTreeNode.allContainerIDs(in: displayedRoot),
                            unwrapRootContainer: true,
                            includeEmptyRoot: true,
                            treatEmptyContainersAsExpandable: true
                        )
                    } else {
                        tree.flattenedVisibleRows(
                            expanded: expandedIDs,
                            unwrapRootContainer: true,
                            includeEmptyRoot: true,
                            treatEmptyContainersAsExpandable: true
                        )
                    }
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(rows) { row in
                            JSONTreeRowView(
                                row: row,
                                palette: palette,
                                onToggle: { toggleExpanded(row.id) },
                                onExpandSubtree: { expandSubtree(row.node) },
                                onCollapseSubtree: { collapseSubtree(row.node) },
                                onOpenATURI: onOpenATURI,
                                onCopy: { text, label in
                                    copyString(text, feedback: label)
                                }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        DriveTheme.subtleSurfaceFill,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text("No keys or values match “\(filterText)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        DriveTheme.subtleSurfaceFill,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                }
            } else {
                ScrollView(.horizontal) {
                    Text(rawJSON)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                }
                .background(
                    DriveTheme.subtleSurfaceFill,
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            }
        }
        .task(id: rawJSON) {
            let targetJSON = rawJSON
            guard preparedForRawJSON != targetJSON else { return }
            let prepared = await PreparedJSONTree.prepare(rawJSON: targetJSON, defaultMaxDepth: 1)
            guard !Task.isCancelled, rawJSON == targetJSON else { return }
            preparedTree = prepared
            preparedForRawJSON = targetJSON
            expandedIDs = prepared?.defaultExpandedIDs ?? []
            filterText = ""
            copyFeedback = nil
        }
    }

    private func toggleExpanded(_ id: String) {
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
    }

    private func expandSubtree(_ node: JSONTreeNode) {
        expandedIDs.formUnion(JSONTreeNode.allContainerIDs(in: node))
    }

    private func collapseSubtree(_ node: JSONTreeNode) {
        expandedIDs.subtract(JSONTreeNode.allContainerIDs(in: node))
    }

    private func copyString(_ value: String, feedback: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copyFeedback = feedback
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copyFeedback == feedback {
                copyFeedback = nil
            }
        }
    }
}

private struct JSONTreeRowView: View {
    let row: JSONTreeVisibleRow
    let palette: JSONSyntaxPalette
    let onToggle: () -> Void
    let onExpandSubtree: () -> Void
    let onCollapseSubtree: () -> Void
    let onOpenATURI: ((String) -> Void)?
    let onCopy: (String, String) -> Void

    private var node: JSONTreeNode { row.node }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if row.isExpandable {
                Button(action: onToggle) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.isExpanded ? "Collapse \(node.key ?? "node")" : "Expand \(node.key ?? "node")")
            } else {
                Spacer()
                    .frame(width: 12, height: 1)
            }

            if let key = node.key {
                Text(key)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .foregroundStyle(palette.key)
                    .textSelection(.enabled)
                Text(":")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            valueView
        }
        .padding(.leading, CGFloat(row.depth) * 12)
        .contextMenu {
            Button("Copy Value", systemImage: "doc.on.doc") {
                onCopy(node.formattedCopyValue(), "Copied value")
            }
            Button("Copy Path", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                onCopy(node.id, "Copied path")
            }
            if let key = node.key {
                Button("Copy Key", systemImage: "key") {
                    onCopy(key, "Copied key")
                }
            }
            if node.isContainer {
                Divider()
                Button("Expand Subtree", systemImage: "chevron.down", action: onExpandSubtree)
                Button("Collapse Subtree", systemImage: "chevron.right", action: onCollapseSubtree)
            }
        }
    }

    @ViewBuilder
    private var valueView: some View {
        switch node.value {
        case .object, .array:
            Button(action: onToggle) {
                Text(node.collapsedSummary)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        case .string(let text):
            if let onOpenATURI, ParsedATURI.parse(text) != nil {
                Button {
                    onOpenATURI(text)
                } label: {
                    HStack(spacing: 4) {
                        Text("\"\(text)\"")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(DriveTheme.systemAccent)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "arrow.right.circle")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.systemAccent)
                    }
                }
                .buttonStyle(.plain)
                .help("Inspect referenced record \(text)")
            } else {
                Text("\"\(text)\"")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(palette.string)
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .number(let number):
            Text(number)
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(palette.number)
                .textSelection(.enabled)
        case .bool(let flag):
            Text(flag ? "true" : "false")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(palette.boolean)
                .textSelection(.enabled)
        case .null:
            Text("null")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(palette.null)
                .textSelection(.enabled)
        }
    }
}
