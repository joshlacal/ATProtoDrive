import AppKit
import Foundation
import SwiftUI

/// Immutable, deterministic tree model for rendering structured JSON in `BrowserInspectorView`.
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

    /// Parses a UTF-8 JSON string into a deterministic tree with alphabetically sorted object keys.
    public static func parse(rawJSON: String) -> JSONTreeNode? {
        guard let data = rawJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return makeNode(from: object, key: nil, path: "$")
    }

    public static func allContainerIDs(in root: JSONTreeNode) -> Set<String> {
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

    public static func defaultExpandedIDs(in root: JSONTreeNode, maxDepth: Int = 1) -> Set<String> {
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

    private static func makeNode(from raw: Any, key: String?, path: String) -> JSONTreeNode {
        if let dict = raw as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            let children = sortedKeys.map { childKey in
                makeNode(from: dict[childKey] as Any, key: childKey, path: "\(path).\(childKey)")
            }
            return JSONTreeNode(id: path, key: key, value: .object(children))
        }
        if let array = raw as? [Any] {
            let children = array.enumerated().map { index, element in
                makeNode(from: element, key: "[\(index)]", path: "\(path)[\(index)]")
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

    @State private var expandedIDs: Set<String> = []
    @State private var initializedForJSON: String?
    @State private var copiedJSON = false

    public init(rawJSON: String, onOpenATURI: ((String) -> Void)? = nil) {
        self.rawJSON = rawJSON
        self.onOpenATURI = onOpenATURI
    }

    private var rootNode: JSONTreeNode? {
        JSONTreeNode.parse(rawJSON: rawJSON)
    }

    public var body: some View {
        let root = rootNode
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("JSON")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer(minLength: 0)
                if let root, root.isContainer {
                    let allIDs = JSONTreeNode.allContainerIDs(in: root)
                    let allExpanded = allIDs.isSubset(of: expandedIDs)
                    Button(allExpanded ? "Collapse" : "Expand") {
                        expandedIDs = allExpanded ? [root.id] : allIDs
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

            if let root {
                VStack(alignment: .leading, spacing: 4) {
                    if case .object(let children) = root.value, !children.isEmpty {
                        ForEach(children) { child in
                            JSONTreeRowView(node: child, depth: 0, expandedIDs: $expandedIDs, onOpenATURI: onOpenATURI)
                        }
                    } else if case .array(let children) = root.value, !children.isEmpty {
                        ForEach(children) { child in
                            JSONTreeRowView(node: child, depth: 0, expandedIDs: $expandedIDs, onOpenATURI: onOpenATURI)
                        }
                    } else {
                        JSONTreeRowView(node: root, depth: 0, expandedIDs: $expandedIDs, onOpenATURI: onOpenATURI)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onAppear {
                    initializeExpansionIfNeeded(for: root)
                }
                .onChange(of: rawJSON) { _, _ in
                    if let updated = JSONTreeNode.parse(rawJSON: rawJSON) {
                        expandedIDs = JSONTreeNode.defaultExpandedIDs(in: updated, maxDepth: 1)
                        initializedForJSON = rawJSON
                    }
                }
            } else {
                ScrollView(.horizontal) {
                    Text(rawJSON)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func initializeExpansionIfNeeded(for root: JSONTreeNode) {
        guard initializedForJSON != rawJSON else { return }
        expandedIDs = JSONTreeNode.defaultExpandedIDs(in: root, maxDepth: 1)
        initializedForJSON = rawJSON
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
    let node: JSONTreeNode
    let depth: Int
    @Binding var expandedIDs: Set<String>
    let onOpenATURI: ((String) -> Void)?

    private var isExpanded: Bool {
        expandedIDs.contains(node.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if node.isContainer {
                    Button {
                        if isExpanded {
                            expandedIDs.remove(node.id)
                        } else {
                            expandedIDs.insert(node.id)
                        }
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12, height: 12)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "Collapse \(node.key ?? "node")" : "Expand \(node.key ?? "node")")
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
            .padding(.leading, CGFloat(depth) * 12)

            if node.isContainer && isExpanded {
                ForEach(node.children) { child in
                    JSONTreeRowView(node: child, depth: depth + 1, expandedIDs: $expandedIDs, onOpenATURI: onOpenATURI)
                }
            }
        }
    }

    @ViewBuilder
    private var valueView: some View {
        switch node.value {
        case .object, .array:
            Button {
                if isExpanded {
                    expandedIDs.remove(node.id)
                } else {
                    expandedIDs.insert(node.id)
                }
            } label: {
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
