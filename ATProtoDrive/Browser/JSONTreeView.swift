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

/// Interactive, collapsible, syntax-tinted SF Mono JSON tree view for `BrowserInspectorView`.
public struct JSONTreeView: View {
    public let rawJSON: String
    public let onOpenATURI: ((String) -> Void)?

    @State private var preparedTree: PreparedJSONTree?
    @State private var preparedForRawJSON: String?
    @State private var expandedIDs: Set<String> = []
    @State private var copiedJSON = false

    public init(rawJSON: String, onOpenATURI: ((String) -> Void)? = nil) {
        self.rawJSON = rawJSON
        self.onOpenATURI = onOpenATURI
    }

    private var activeTree: PreparedJSONTree? {
        preparedForRawJSON == rawJSON ? preparedTree : nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("JSON")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer(minLength: 0)
                if let tree = activeTree, tree.root.isContainer {
                    let allIDs = tree.allContainerIDs
                    let allExpanded = allIDs.isSubset(of: expandedIDs)
                    Button(allExpanded ? "Collapse" : "Expand") {
                        expandedIDs = allExpanded ? [tree.root.id] : allIDs
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Button {
                    copyRawJSON()
                } label: {
                    Label(copiedJSON ? "Copied" : "Copy JSON", systemImage: copiedJSON ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .help("Copy raw JSON to clipboard")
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
            } else if let tree = preparedTree {
                let rows = tree.flattenedVisibleRows(
                    expanded: expandedIDs,
                    unwrapRootContainer: true,
                    includeEmptyRoot: true,
                    treatEmptyContainersAsExpandable: true
                )
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(rows) { row in
                        JSONTreeRowView(
                            row: row,
                            onToggle: { toggleExpanded(row.id) },
                            onOpenATURI: onOpenATURI
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal) {
                    Text(rawJSON)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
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
        }
    }

    private func toggleExpanded(_ id: String) {
        if expandedIDs.contains(id) {
            expandedIDs.remove(id)
        } else {
            expandedIDs.insert(id)
        }
    }

    private func copyRawJSON() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawJSON, forType: .string)
        copiedJSON = true
        let captured = rawJSON
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if rawJSON == captured {
                copiedJSON = false
            }
        }
    }
}

private struct JSONTreeRowView: View {
    let row: JSONTreeVisibleRow
    let onToggle: () -> Void
    let onOpenATURI: ((String) -> Void)?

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
                    .foregroundStyle(.cyan)
                    .textSelection(.enabled)
                Text(":")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            valueView
        }
        .padding(.leading, CGFloat(row.depth) * 12)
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
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.leading)
                        Image(systemName: "arrow.right.circle")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
                .help("Inspect referenced record \(text)")
            } else {
                Text("\"\(text)\"")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.green)
                    .lineLimit(4)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .number(let number):
            Text(number)
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.orange)
                .textSelection(.enabled)
        case .bool(let flag):
            Text(flag ? "true" : "false")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.purple)
                .textSelection(.enabled)
        case .null:
            Text("null")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}
