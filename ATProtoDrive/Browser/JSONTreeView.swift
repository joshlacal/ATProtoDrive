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

    /// Formats this node's value for clipboard export (raw text for scalars, pretty JSON for containers).
    public func formattedCopyValue() -> String {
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
    public func filtered(matching query: String) -> JSONTreeNode? {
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
    public static func matchingLeafCount(in root: JSONTreeNode) -> Int {
        switch root.value {
        case .object(let children), .array(let children):
            return children.reduce(0) { $0 + matchingLeafCount(in: $1) }
        case .string, .number, .bool, .null:
            return 1
        }
    }

    private func toJSONObject() -> Any {
        switch value {
        case .object(let children):
            var dict: [String: Any] = [:]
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
        case .number(let number):
            if let intVal = Int(number) { return intVal }
            if let doubleVal = Double(number) { return doubleVal }
            return number
        case .bool(let flag):
            return flag
        case .null:
            return NSNull()
        }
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
    @State private var cachedRoot: JSONTreeNode?
    @State private var parsedForJSON: String?
    @State private var expandedIDs: Set<String> = []
    @State private var filterText = ""
    @State private var isFilterVisible = false
    @State private var copyFeedback: String?
    @FocusState private var isFilterFocused: Bool

    public init(rawJSON: String, onOpenATURI: ((String) -> Void)? = nil) {
        self.rawJSON = rawJSON
        self.onOpenATURI = onOpenATURI
    }

    private var activeRoot: JSONTreeNode? {
        if parsedForJSON == rawJSON {
            return cachedRoot
        }
        return JSONTreeNode.parse(rawJSON: rawJSON)
    }

    private var isFiltering: Bool {
        !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        let root = activeRoot
        let displayedRoot = root.flatMap { isFiltering ? $0.filtered(matching: filterText) : $0 }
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

                if root != nil {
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

                if let root, root.isContainer, !isFiltering {
                    let allIDs = JSONTreeNode.allContainerIDs(in: root)
                    let allExpanded = allIDs.isSubset(of: expandedIDs)
                    Button(allExpanded ? "Collapse All" : "Expand All") {
                        expandedIDs = allExpanded ? [root.id] : allIDs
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

            if root != nil {
                if let displayedRoot {
                    let effectiveExpandedIDs: Binding<Set<String>> = if isFiltering {
                        .constant(JSONTreeNode.allContainerIDs(in: displayedRoot))
                    } else if parsedForJSON == rawJSON {
                        $expandedIDs
                    } else {
                        Binding(
                            get: { JSONTreeNode.defaultExpandedIDs(in: displayedRoot, maxDepth: 1) },
                            set: { expandedIDs = $0 }
                        )
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if case .object(let children) = displayedRoot.value, !children.isEmpty {
                            ForEach(children) { child in
                                JSONTreeRowView(
                                    node: child,
                                    depth: 0,
                                    expandedIDs: effectiveExpandedIDs,
                                    palette: palette,
                                    onOpenATURI: onOpenATURI,
                                    onCopy: { text, label in
                                        copyString(text, feedback: label)
                                    }
                                )
                            }
                        } else if case .array(let children) = displayedRoot.value, !children.isEmpty {
                            ForEach(children) { child in
                                JSONTreeRowView(
                                    node: child,
                                    depth: 0,
                                    expandedIDs: effectiveExpandedIDs,
                                    palette: palette,
                                    onOpenATURI: onOpenATURI,
                                    onCopy: { text, label in
                                        copyString(text, feedback: label)
                                    }
                                )
                            }
                        } else {
                            JSONTreeRowView(
                                node: displayedRoot,
                                depth: 0,
                                expandedIDs: effectiveExpandedIDs,
                                palette: palette,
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
        .onChange(of: rawJSON, initial: true) { _, newValue in
            guard parsedForJSON != newValue else { return }
            let parsed = JSONTreeNode.parse(rawJSON: newValue)
            cachedRoot = parsed
            parsedForJSON = newValue
            expandedIDs = parsed.map { JSONTreeNode.defaultExpandedIDs(in: $0, maxDepth: 1) } ?? []
            filterText = ""
            copyFeedback = nil
        }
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
    let node: JSONTreeNode
    let depth: Int
    @Binding var expandedIDs: Set<String>
    let palette: JSONSyntaxPalette
    let onOpenATURI: ((String) -> Void)?
    let onCopy: (String, String) -> Void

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
                        .foregroundStyle(palette.key)
                        .textSelection(.enabled)
                    Text(":")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }

                valueView
            }
            .padding(.leading, CGFloat(depth) * 12)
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
                    let subtreeIDs = JSONTreeNode.allContainerIDs(in: node)
                    Button("Expand Subtree", systemImage: "chevron.down") {
                        expandedIDs.formUnion(subtreeIDs)
                    }
                    Button("Collapse Subtree", systemImage: "chevron.right") {
                        expandedIDs.subtract(subtreeIDs)
                    }
                }
            }

            if node.isContainer && isExpanded {
                ForEach(node.children) { child in
                    JSONTreeRowView(
                        node: child,
                        depth: depth + 1,
                        expandedIDs: $expandedIDs,
                        palette: palette,
                        onOpenATURI: onOpenATURI,
                        onCopy: onCopy
                    )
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
