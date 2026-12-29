import AppKit
import SwiftUI

/// Hierarchical folder node for the anchored Move-to popover.
struct DriveMoveTreeNode: Identifiable, Sendable, Hashable {
    let id: String
    let folder: UUID?
    let name: String
    let path: String
    let depth: Int
    let isSelectable: Bool
    let children: [DriveMoveTreeNode]

    static let rootID = "root"
}

/// Flattened visible row produced from a `DriveMoveTreeNode` hierarchy for keyboard and list rendering.
struct DriveMoveTreeRow: Identifiable, Sendable, Hashable {
    let node: DriveMoveTreeNode
    let hasChildren: Bool
    let isExpanded: Bool

    var id: String { node.id }
}

/// Pure Finder-style keyboard navigation logic for `DriveMoveTreePopover`.
enum DriveMoveTreeNavigator {
    struct NavigationOutcome: Equatable, Sendable {
        let expanded: Set<String>
        let highlightedID: String?
        let handled: Bool
    }

    static func step(
        from highlightedID: String?,
        by delta: Int,
        in rows: [DriveMoveTreeRow]
    ) -> String? {
        guard !rows.isEmpty else { return nil }
        let currentIndex = highlightedID.flatMap { id in rows.firstIndex(where: { $0.id == id }) }
        let nextIndex: Int
        if let currentIndex {
            nextIndex = min(max(0, currentIndex + delta), rows.count - 1)
        } else {
            nextIndex = delta > 0 ? 0 : rows.count - 1
        }
        return rows[nextIndex].id
    }

    /// Finder outline behavior for `→`: expand collapsed folder, or descend to its first child if already expanded.
    static func handleRightArrow(
        highlightedID: String?,
        in rows: [DriveMoveTreeRow],
        expanded: Set<String>
    ) -> NavigationOutcome {
        guard let highlightedID,
              let index = rows.firstIndex(where: { $0.id == highlightedID }) else {
            return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
        }
        let row = rows[index]
        guard row.hasChildren else {
            return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
        }
        if !row.isExpanded {
            var nextExpanded = expanded
            nextExpanded.insert(row.id)
            return NavigationOutcome(expanded: nextExpanded, highlightedID: highlightedID, handled: true)
        }
        let nextIndex = index + 1
        if nextIndex < rows.count && rows[nextIndex].node.depth == row.node.depth + 1 {
            return NavigationOutcome(expanded: expanded, highlightedID: rows[nextIndex].id, handled: true)
        }
        return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
    }

    /// Finder outline behavior for `←`: collapse expanded folder, or jump up to its parent folder.
    static func handleLeftArrow(
        highlightedID: String?,
        in rows: [DriveMoveTreeRow],
        expanded: Set<String>
    ) -> NavigationOutcome {
        guard let highlightedID,
              let index = rows.firstIndex(where: { $0.id == highlightedID }) else {
            return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
        }
        let row = rows[index]
        if row.hasChildren && row.isExpanded {
            var nextExpanded = expanded
            nextExpanded.remove(row.id)
            return NavigationOutcome(expanded: nextExpanded, highlightedID: highlightedID, handled: true)
        }
        guard row.node.depth > 0 else {
            return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
        }
        let parentDepth = row.node.depth - 1
        for candidateIndex in stride(from: index - 1, through: 0, by: -1) {
            if rows[candidateIndex].node.depth == parentDepth {
                return NavigationOutcome(expanded: expanded, highlightedID: rows[candidateIndex].id, handled: true)
            }
        }
        return NavigationOutcome(expanded: expanded, highlightedID: highlightedID, handled: false)
    }

    static func breadcrumbSegments(for node: DriveMoveTreeNode, rootName: String) -> [String] {
        guard node.folder != nil else { return [rootName] }
        let parts = node.path.split(separator: "/").map(String.init)
        return [rootName] + parts
    }
}

/// Result of constructing the valid folder tree for a given selection.
struct DriveMoveTreeBuild: Sendable {
    let token = UUID()
    let root: DriveMoveTreeNode?
    let conflictingName: String?
    let selectableCount: Int

    static func build(
        in catalog: DriveCatalog,
        index: DriveCatalogIndex? = nil,
        selection: Set<UUID>,
        rootName: String
    ) -> Self {
        guard !selection.isEmpty else {
            return Self(root: nil, conflictingName: nil, selectableCount: 0)
        }
        let resolvedIndex = index ?? DriveCatalogIndex(catalog: catalog)
        var sources: [DriveItem] = []
        sources.reserveCapacity(selection.count)
        for id in selection {
            guard let item = catalog.items[id] else {
                return Self(root: nil, conflictingName: nil, selectableCount: 0)
            }
            if !resolvedIndex.ancestors(of: item).contains(where: { selection.contains($0.id) }) {
                sources.append(item)
            }
        }
        sources.sort { $0.id.uuidString < $1.id.uuidString }
        guard !sources.isEmpty, !sources.contains(where: { resolvedIndex.isTrashed($0) }) else {
            return Self(root: nil, conflictingName: nil, selectableCount: 0)
        }
        var names = Set<String>()
        for source in sources {
            guard names.insert(DriveFormat.nameKey(source.name)).inserted else {
                return Self(root: nil, conflictingName: source.name, selectableCount: 0)
            }
        }
        let parents = Set(sources.map(\.parent))
        let singleLocation = parents.count == 1

        var selectableTotal = 0
        func makeChildren(of parentID: UUID?, parentPath: String, depth: Int) -> [DriveMoveTreeNode] {
            let folders = resolvedIndex.folderChildren(of: parentID)
                .filter { !selection.contains($0.id) }
                .sorted { lhs, rhs in
                    let order = lhs.name.localizedStandardCompare(rhs.name)
                    return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
                }
            return folders.map { folder in
                let path = parentPath.isEmpty ? folder.name : "\(parentPath)/\(folder.name)"
                let canSelect = !(singleLocation && parents.contains(folder.id))
                if canSelect { selectableTotal += 1 }
                let nested = makeChildren(of: folder.id, parentPath: path, depth: depth + 1)
                return DriveMoveTreeNode(
                    id: folder.id.uuidString,
                    folder: folder.id,
                    name: folder.name,
                    path: path,
                    depth: depth,
                    isSelectable: canSelect,
                    children: nested
                )
            }
        }

        let rootSelectable = !singleLocation || !parents.contains(nil)
        if rootSelectable { selectableTotal += 1 }
        let topFolders = makeChildren(of: nil, parentPath: "", depth: 1)
        let rootNode = DriveMoveTreeNode(
            id: DriveMoveTreeNode.rootID,
            folder: nil,
            name: rootName,
            path: rootName,
            depth: 0,
            isSelectable: rootSelectable,
            children: topFolders
        )
        return Self(root: rootNode, conflictingName: nil, selectableCount: selectableTotal)
    }

    func flattenedVisible(expanded: Set<String>, filter: String) -> [DriveMoveTreeRow] {
        guard let root else { return [] }
        var query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        while query.last == "/" && query != "/" { query.removeLast() }

        if query.isEmpty {
            var rows: [DriveMoveTreeRow] = []
            func visit(_ node: DriveMoveTreeNode) {
                let hasChildren = !node.children.isEmpty
                let isExpanded = expanded.contains(node.id)
                rows.append(DriveMoveTreeRow(node: node, hasChildren: hasChildren, isExpanded: isExpanded))
                if hasChildren && isExpanded {
                    for child in node.children { visit(child) }
                }
            }
            visit(root)
            return rows
        }

        func matches(_ node: DriveMoveTreeNode) -> Bool {
            if query == "/" { return node.folder == nil }
            if query.hasPrefix("/") {
                return node.folder != nil
                    && ("/" + node.path).range(of: query, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }
            return node.name.localizedStandardContains(query) || node.path.localizedStandardContains(query)
        }

        var rows: [DriveMoveTreeRow] = []
        @discardableResult
        func visitFiltered(_ node: DriveMoveTreeNode) -> Bool {
            let selfMatches = matches(node)
            var childRows: [DriveMoveTreeRow] = []
            var anyChildMatches = false
            for child in node.children {
                let beforeCount = rows.count
                let matched = visitFiltered(child)
                if matched {
                    anyChildMatches = true
                    childRows.append(contentsOf: rows[beforeCount...])
                }
                rows.removeSubrange(beforeCount...)
            }
            guard selfMatches || anyChildMatches else { return false }
            let hasChildren = !node.children.isEmpty
            rows.append(DriveMoveTreeRow(node: node, hasChildren: hasChildren, isExpanded: anyChildMatches))
            rows.append(contentsOf: childRows)
            return true
        }
        visitFiltered(root)
        return rows
    }
}

/// Anchored hierarchical folder-tree popover for moving selected files without a modal sheet.
struct DriveMoveTreePopover: View {
    @Bindable var model: DriveBrowser
    let selection: Set<UUID>
    let onDismiss: () -> Void

    @State private var filter = ""
    @State private var build: DriveMoveTreeBuild?
    @State private var expanded: Set<String> = [DriveMoveTreeNode.rootID]
    @State private var visibleRows: [DriveMoveTreeRow] = []
    @State private var visibleRowsKey: VisibleRowsKey?
    @State private var highlightedID: String?
    @State private var hoveredID: String?
    @FocusState private var filterFocused: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private struct SourceKey: Equatable {
        let revision: Int
        let selection: Set<UUID>
    }

    private struct VisibleRowsKey: Equatable {
        let buildToken: UUID
        let expanded: Set<String>
        let filter: String
    }

    private var rootName: String {
        if model.account != nil { return "My Drive" }
        return model.library.isSample ? "On My Mac · Sample" : "On My Mac"
    }

    var body: some View {
        let rows = visibleRows
        let activeRow = highlightedID.flatMap { id in rows.first(where: { $0.id == id }) }
        let canConfirm = activeRow?.node.isSelectable == true && !model.hasModalOperation

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Move to Folder")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if selection.count > 1 {
                    DriveStatusPill("\(selection.count) items")
                } else if let id = selection.first, let item = model.catalog.items[id] {
                    Text(item.name)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 140, alignment: .trailing)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(filterFocused ? DriveTheme.systemAccent : .secondary)
                TextField("Filter folders…", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($filterFocused)
                    .disabled(build?.conflictingName != nil)
                    .accessibilityLabel("Filter destination folders")
                if !filter.isEmpty {
                    Button("Clear", systemImage: "xmark.circle.fill") {
                        filter = ""
                        filterFocused = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
            )
            .driveFocusRing(filterFocused, cornerRadius: DriveTheme.Radius.control)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)

            DriveHairline(.horizontal)

            ScrollViewReader { proxy in
                Group {
                    if let conflict = build?.conflictingName {
                        VStack(spacing: 6) {
                            Image(systemName: "doc.on.doc")
                                .font(.title3)
                                .foregroundStyle(DriveTheme.conflictAmber)
                            Text("Selected items share a name")
                                .font(.callout.weight(.medium))
                            Text(verbatim: conflict)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                        .padding(16)
                    } else if build == nil {
                        ProgressView()
                            .controlSize(.small)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    } else if build?.selectableCount == 0 {
                        VStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("No other folders")
                                .font(.callout.weight(.medium))
                            Text("Create another folder before moving these items.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                        .padding(16)
                    } else if rows.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("No matching folders")
                                .font(.callout.weight(.medium))
                            Text("Try another folder name or path.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 160)
                        .padding(16)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(rows) { row in
                                    treeRow(row)
                                        .id(row.id)
                                }
                            }
                            .padding(6)
                        }
                        .frame(minHeight: 150, maxHeight: 248)
                        .onChange(of: highlightedID) { _, id in
                            if let id {
                                withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                                    proxy.scrollTo(id)
                                }
                            }
                        }
                    }
                }
            }

            DriveHairline(.horizontal)

            VStack(alignment: .leading, spacing: 6) {
                if let activeRow {
                    breadcrumbView(for: activeRow.node)
                } else {
                    Text("Choose a destination folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    DriveKeycapHint("↑↓←→", label: "Navigate")
                    Spacer(minLength: 0)
                    Button("Cancel") { onDismiss() }
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    Button("Move") {
                        if let activeRow, activeRow.node.isSelectable {
                            confirmMove(to: activeRow.node)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!canConfirm)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        }
        .frame(width: 304)
        .background(reduceTransparency ? DriveTheme.workspaceCanvas : Color.clear)
        .onAppear {
            filterFocused = true
        }
        .onExitCommand {
            onDismiss()
        }
        .onKeyPress(.downArrow) {
            moveHighlight(by: 1, in: rows)
        }
        .onKeyPress(.upArrow) {
            moveHighlight(by: -1, in: rows)
        }
        .onKeyPress(.rightArrow) {
            guard filter.isEmpty else { return .ignored }
            let outcome = DriveMoveTreeNavigator.handleRightArrow(
                highlightedID: highlightedID,
                in: rows,
                expanded: expanded
            )
            guard outcome.handled else { return .ignored }
            expanded = outcome.expanded
            highlightedID = outcome.highlightedID
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard filter.isEmpty else { return .ignored }
            let outcome = DriveMoveTreeNavigator.handleLeftArrow(
                highlightedID: highlightedID,
                in: rows,
                expanded: expanded
            )
            guard outcome.handled else { return .ignored }
            expanded = outcome.expanded
            highlightedID = outcome.highlightedID
            return .handled
        }
        .onKeyPress(.return) {
            guard let activeRow else { return .ignored }
            if activeRow.node.isSelectable {
                confirmMove(to: activeRow.node)
                return .handled
            }
            if activeRow.hasChildren && filter.isEmpty {
                toggleExpanded(activeRow.id)
                return .handled
            }
            return .ignored
        }
        .task(id: SourceKey(revision: model.catalog.revision, selection: selection)) {
            let catalog = model.catalog
            let index = model.catalogIndex
            let ids = selection
            let rootTitle = rootName
            let currentFolder = model.query.folder
            let built = await Task.detached(priority: .userInitiated) {
                DriveMoveTreeBuild.build(in: catalog, index: index, selection: ids, rootName: rootTitle)
            }.value
            guard !Task.isCancelled else { return }
            build = built
            var initialExpanded: Set<String> = [DriveMoveTreeNode.rootID]
            if let currentFolder, let folderItem = catalog.items[currentFolder] {
                for ancestor in index.ancestors(of: folderItem) {
                    initialExpanded.insert(ancestor.id.uuidString)
                }
                initialExpanded.insert(currentFolder.uuidString)
            }
            expanded = initialExpanded
            updateVisibleRows(for: built, expanded: initialExpanded, filter: filter, preservingHighlight: false)
        }
        .onChange(of: filter) {
            updateVisibleRows(for: build, expanded: expanded, filter: filter, preservingHighlight: true)
        }
        .onChange(of: expanded) {
            updateVisibleRows(for: build, expanded: expanded, filter: filter, preservingHighlight: true)
        }
    }

    private func breadcrumbView(for node: DriveMoveTreeNode) -> some View {
        let segments = DriveMoveTreeNavigator.breadcrumbSegments(for: node, rootName: rootName)
        return HStack(spacing: 4) {
            if !node.isSelectable {
                Image(systemName: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("Already in this folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    Text(segment)
                        .font(.caption.weight(idx == segments.count - 1 ? .medium : .regular))
                        .foregroundStyle(idx == segments.count - 1 ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .help(segments.joined(separator: " › "))
    }

    private func updateVisibleRows(
        for built: DriveMoveTreeBuild?,
        expanded: Set<String>,
        filter: String,
        preservingHighlight: Bool
    ) {
        guard let built else {
            visibleRowsKey = nil
            visibleRows = []
            highlightedID = nil
            return
        }
        let key = VisibleRowsKey(buildToken: built.token, expanded: expanded, filter: filter)
        guard visibleRowsKey != key else { return }
        visibleRowsKey = key
        let rows = built.flattenedVisible(expanded: expanded, filter: filter)
        visibleRows = rows
        if preservingHighlight, let current = highlightedID, rows.contains(where: { $0.id == current }) {
            return
        }
        highlightedID = rows.first(where: { $0.node.isSelectable })?.id ?? rows.first?.id
    }

    private func treeRow(_ row: DriveMoveTreeRow) -> some View {
        let isHighlighted = highlightedID == row.id
        let isHovered = hoveredID == row.id
        let isRoot = row.node.folder == nil
        return HStack(spacing: 5) {
            if row.hasChildren {
                Button {
                    toggleExpanded(row.id)
                    filterFocused = true
                } label: {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isHighlighted ? DriveTheme.onAccentSecondaryForeground : Color.secondary)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.isExpanded ? "Collapse \(row.node.name)" : "Expand \(row.node.name)")
                .accessibilityValue(row.isExpanded ? "Expanded" : "Collapsed")
            } else {
                Spacer().frame(width: 14)
            }

            Image(systemName: isRoot ? (model.account == nil ? "laptopcomputer" : "icloud") : "folder.fill")
                .font(.callout)
                .foregroundStyle(
                    isHighlighted
                        ? AnyShapeStyle(DriveTheme.onAccentForeground)
                        : (isRoot ? AnyShapeStyle(DriveTheme.systemAccent) : AnyShapeStyle(DriveTheme.folderCyanGradient))
                )
                .frame(width: 16)

            Text(row.node.name)
                .font(.callout)
                .fontWeight(isHighlighted ? .medium : .regular)
                .foregroundStyle(
                    isHighlighted
                        ? DriveTheme.onAccentForeground
                        : (row.node.isSelectable ? Color.primary : Color.secondary)
                )
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if !row.node.isSelectable {
                Text("Current")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isHighlighted ? DriveTheme.onAccentSecondaryForeground : Color.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        isHighlighted
                            ? Color.white.opacity(0.18)
                            : DriveTheme.subtleSurfaceFill,
                        in: Capsule()
                    )
            }
        }
        .padding(.leading, CGFloat(row.node.depth) * 14 + 4)
        .padding(.trailing, 8)
        .frame(height: 27)
        .background(
            isHighlighted
                ? AnyShapeStyle(DriveTheme.systemAccent)
                : (isHovered ? AnyShapeStyle(DriveTheme.hoverFill) : AnyShapeStyle(Color.clear)),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
        )
        .contentShape(.rect)
        .onHover { hovering in
            if hovering {
                hoveredID = row.id
            } else if hoveredID == row.id {
                hoveredID = nil
            }
        }
        .onTapGesture(count: 2) {
            if row.node.isSelectable {
                confirmMove(to: row.node)
            } else if row.hasChildren {
                toggleExpanded(row.id)
                filterFocused = true
            }
        }
        .onTapGesture {
            highlightedID = row.id
            filterFocused = true
        }
    }

    private func toggleExpanded(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }

    private func moveHighlight(by delta: Int, in rows: [DriveMoveTreeRow]) -> KeyPress.Result {
        guard let next = DriveMoveTreeNavigator.step(from: highlightedID, by: delta, in: rows) else {
            return .ignored
        }
        highlightedID = next
        return .handled
    }

    private func confirmMove(to node: DriveMoveTreeNode) {
        guard node.isSelectable else { return }
        let ids = selection
        let destination = node.folder
        onDismiss()
        model.moveItems(ids, into: destination)
    }
}
