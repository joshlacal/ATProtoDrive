import SwiftUI
import DriveCore

enum DriveFinderUpdateNotice: Equatable, Sendable {
    case encrypted
    case unencrypted

    var message: String {
        switch self {
        case .encrypted:
            "Files and folder names are encrypted on this Mac before upload. Check hidden files before continuing."
        case .unencrypted:
            "The server can read uploaded files. Check hidden files before continuing, or turn on end-to-end encryption."
        }
    }

    var systemImage: String {
        switch self {
        case .encrypted: "lock.shield.fill"
        case .unencrypted: "exclamationmark.triangle"
        }
    }

    static func resolve(hasAccount: Bool, isEncrypted: Bool, isTeamDrive: Bool = false) -> Self? {
        guard hasAccount else { return nil }
        return (isEncrypted || isTeamDrive) ? .encrypted : .unencrypted
    }
}

/// Pure filtering, categorization, breadcrumb, and hidden-row selection accounting
/// for reviewed Finder Updates so UI counters remain exact under search and filter pills.
enum DriveFinderUpdateReviewModel {
    enum FilterCategory: String, CaseIterable, Identifiable, Sendable {
        case all = "All"
        case new = "New"
        case modified = "Modified"
        case olderCopy = "Older Copy"
        case blocked = "Blocked"

        var id: String { rawValue }
    }

    struct CategoryCounts: Equatable, Sendable {
        let all: Int
        let new: Int
        let modified: Int
        let olderCopy: Int
        let blocked: Int

        func count(for category: FilterCategory) -> Int {
            switch category {
            case .all: all
            case .new: new
            case .modified: modified
            case .olderCopy: olderCopy
            case .blocked: blocked
            }
        }
    }

    struct SelectionSummary: Equatable, Sendable {
        let totalRows: Int
        let visibleRows: Int
        let totalSelected: Int
        let visibleSelected: Int
        let hiddenSelected: Int
        let selectedIncomingBytes: Int64
    }

    nonisolated static func category(for row: DriveFinderUpdate.Row) -> FilterCategory {
        switch row.action {
        case .add:
            return .new
        case .blocked:
            return .blocked
        case .version:
            if let previous = row.previous, let incoming = row.item.current, incoming.date < previous.date {
                return .olderCopy
            }
            return .modified
        }
    }

    nonisolated static func categoryCounts(in rows: [DriveFinderUpdate.Row]) -> CategoryCounts {
        var newCount = 0
        var modifiedCount = 0
        var olderCount = 0
        var blockedCount = 0
        for row in rows {
            switch category(for: row) {
            case .new: newCount += 1
            case .modified: modifiedCount += 1
            case .olderCopy: olderCount += 1
            case .blocked: blockedCount += 1
            case .all: break
            }
        }
        return CategoryCounts(
            all: rows.count,
            new: newCount,
            modified: modifiedCount,
            olderCopy: olderCount,
            blocked: blockedCount
        )
    }

    nonisolated static func filteredRows(
        in plan: DriveFinderUpdate,
        category: FilterCategory,
        query: String
    ) -> [DriveFinderUpdate.Row] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return plan.rows.filter { row in
            if category != .all && Self.category(for: row) != category {
                return false
            }
            if trimmed.isEmpty { return true }
            return plan.path(of: row).localizedStandardContains(trimmed)
        }
    }

    nonisolated static func splitBreadcrumb(path: String) -> (name: String, parentBreadcrumb: String?) {
        let parts = path.components(separatedBy: " / ").filter { !$0.isEmpty }
        guard let name = parts.last else { return (path, nil) }
        guard parts.count > 1 else { return (name, nil) }
        return (name, parts.dropLast().joined(separator: " › "))
    }

    nonisolated static func selectionSummary(
        in plan: DriveFinderUpdate,
        visibleRows: [DriveFinderUpdate.Row],
        selected: Set<UUID>
    ) -> SelectionSummary {
        let validSelected = selected.intersection(plan.selectable)
        let visibleIDs = Set(visibleRows.map(\.id))
        let visibleSelected = validSelected.intersection(visibleIDs).count
        let hiddenSelected = validSelected.count - visibleSelected
        let bytes = plan.rows.reduce(Int64(0)) { sum, row in
            guard validSelected.contains(row.id) else { return sum }
            return sum + (row.item.current?.size ?? 0)
        }
        return SelectionSummary(
            totalRows: plan.rows.count,
            visibleRows: visibleRows.count,
            totalSelected: validSelected.count,
            visibleSelected: visibleSelected,
            hiddenSelected: hiddenSelected,
            selectedIncomingBytes: bytes
        )
    }
}

struct DriveFinderUpdateSheet: View {
    private enum DiffPreviewState: Sendable {
        case idle
        case loading
        case textDiff(DriveSideBySideDiff)
        case textNew(String)
        case binaryOrTooLarge(String)
        case failed(String)
    }

    let plan: DriveFinderUpdate
    @Bindable var model: DriveBrowser

    @State private var selected: Set<UUID> = []
    @State private var activeRowID: UUID?
    @State private var filterCategory: DriveFinderUpdateReviewModel.FilterCategory = .all
    @State private var searchQuery = ""
    @State private var previewState: DiffPreviewState = .idle
    @State private var previewRowKey: String?
    @FocusState private var searchFocused: Bool

    private var location: String {
        if let team = model.teamDrive {
            return team.displayTitle
        }
        return model.account.map { "My Drive · \($0.handle)" }
            ?? (model.library.isSample ? "On My Mac · Sample" : "On My Mac")
    }

    private var counts: DriveFinderUpdateReviewModel.CategoryCounts {
        DriveFinderUpdateReviewModel.categoryCounts(in: plan.rows)
    }

    private var visibleRows: [DriveFinderUpdate.Row] {
        DriveFinderUpdateReviewModel.filteredRows(in: plan, category: filterCategory, query: searchQuery)
    }

    private var selectionSummary: DriveFinderUpdateReviewModel.SelectionSummary {
        DriveFinderUpdateReviewModel.selectionSummary(in: plan, visibleRows: visibleRows, selected: selected)
    }

    private var activeRow: DriveFinderUpdate.Row? {
        if let activeRowID, let row = visibleRows.first(where: { $0.id == activeRowID }) {
            return row
        }
        if let activeRowID, let row = plan.rows.first(where: { $0.id == activeRowID }) {
            return row
        }
        return visibleRows.first ?? plan.rows.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let busy = model.busy {
                HStack(spacing: 10) {
                    if let progress = model.progress, let total = progress.totalBytes, total > 0 {
                        ProgressView(busy, value: Double(progress.bytesCompleted), total: Double(total))
                    } else {
                        ProgressView(busy).controlSize(.small)
                    }
                    Spacer()
                    Button("Cancel") { model.cancel() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.4))
                Divider()
            }

            if plan.rows.isEmpty {
                ContentUnavailableView(
                    "Up to Date",
                    systemImage: "checkmark.circle.fill",
                    description: Text("All \(plan.unchanged.formatted()) selected Finder \(plan.unchanged == 1 ? "item already matches" : "items already match") \(location).")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    manifestRail
                        .frame(width: 376)
                        .disabled(model.busy != nil)

                    Divider()

                    detailInspectorPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            Divider()
            footerBar
        }
        .frame(minWidth: 920, idealWidth: 960, minHeight: 580, idealHeight: 620)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(model.busy != nil)
        .onAppear {
            selected = plan.additions
            activeRowID = plan.rows.first(where: { $0.action == .version })?.id ?? plan.rows.first?.id
        }
        .onExitCommand {
            if searchFocused {
                if !searchQuery.isEmpty {
                    searchQuery = ""
                } else {
                    searchFocused = false
                }
            } else if model.busy == nil {
                model.dialog = nil
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .fill(DriveTheme.selectionFill)
                    .frame(width: 34, height: 34)
                Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(DriveTheme.systemAccent)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Review Finder Update")
                        .font(.headline)
                    Text(location)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                        .overlay(Capsule().strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))
                }
                Text(headerSubtitle)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            if plan.unchanged > 0 {
                Text("\(plan.unchanged.formatted()) unchanged")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(DriveTheme.workspaceCanvas)
    }

    private var headerSubtitle: String {
        var parts: [String] = []
        if counts.new > 0 { parts.append("\(counts.new.formatted()) new") }
        if counts.modified > 0 { parts.append("\(counts.modified.formatted()) modified") }
        if counts.olderCopy > 0 { parts.append("\(counts.olderCopy.formatted()) older copy") }
        if counts.blocked > 0 { parts.append("\(counts.blocked.formatted()) blocked") }
        if parts.isEmpty { return "No changes found from Finder." }
        return parts.joined(separator: " · ") + " · Choose which Finder items to apply."
    }

    // MARK: - Left Manifest Rail

    private var manifestRail: some View {
        let visible = visibleRows
        let summary = selectionSummary
        let selectableVisible = Set(visible.filter { $0.action != .blocked }.map(\.id))
        let isFiltered = filterCategory != .all || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Filter by filename or path", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($searchFocused)
                    if !searchQuery.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") {
                            searchQuery = ""
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(DriveTheme.elevatedControlFill, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(searchFocused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider, lineWidth: searchFocused ? 2 : 1)
                )

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(DriveFinderUpdateReviewModel.FilterCategory.allCases) { category in
                            let count = counts.count(for: category)
                            if category == .all || count > 0 || filterCategory == category {
                                categoryFilterPill(category, count: count)
                            }
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button("All") {
                        selected = plan.selectable
                    }
                    .help("Select all \(plan.selectable.count) applicable items")

                    Button("Only New") {
                        selected = plan.additions
                    }
                    .disabled(plan.additions.isEmpty)
                    .help("Select only the \(plan.additions.count) new items")

                    if isFiltered && !selectableVisible.isEmpty && !selectableVisible.isSubset(of: selected) {
                        Button("Shown") {
                            selected.formUnion(selectableVisible)
                        }
                        .help("Add all \(selectableVisible.count) visible items to your selection")
                    }

                    Button("None") {
                        selected.removeAll()
                    }
                    .disabled(selected.isEmpty)

                    Spacer(minLength: 4)

                    Text(selectionCounterLabel(summary: summary, isFiltered: isFiltered))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(summary.hiddenSelected > 0 ? DriveTheme.conflictAmber : .secondary)
                        .lineLimit(1)
                }
                .controlSize(.small)

                if plan.skipped > 0 {
                    Label("\(plan.skipped.formatted()) \(plan.skipped == 1 ? "item blocked" : "items blocked") by file/folder type collision", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                }

                if let notice = DriveFinderUpdateNotice.resolve(
                    hasAccount: model.account != nil,
                    isEncrypted: model.isEncrypted,
                    isTeamDrive: model.teamDrive != nil
                ) {
                    Label(notice.message, systemImage: notice.systemImage)
                        .font(.caption)
                        .foregroundStyle(notice == .encrypted ? DriveTheme.encryptedGreen : DriveTheme.conflictAmber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .background(DriveTheme.subtleSurfaceFill)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Divider()
                        }
                        manifestRow(row)
                    }
                }
            }
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView {
                        Label("No Matching Changes", systemImage: "line.3.horizontal.decrease.circle")
                    } description: {
                        Text("No rows match the current filter. \(summary.hiddenSelected > 0 ? "\(summary.hiddenSelected.formatted()) selected items are hidden." : "")")
                    } actions: {
                        Button("Reset Filters") {
                            filterCategory = .all
                            searchQuery = ""
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func selectionCounterLabel(summary: DriveFinderUpdateReviewModel.SelectionSummary, isFiltered: Bool) -> String {
        if summary.hiddenSelected > 0 {
            return "\(summary.totalSelected.formatted()) selected (\(summary.hiddenSelected.formatted()) hidden)"
        }
        if isFiltered {
            return "\(summary.visibleSelected.formatted()) of \(summary.visibleRows.formatted()) shown"
        }
        return "\(summary.totalSelected.formatted()) of \(plan.selectable.count.formatted()) selected"
    }

    private func categoryFilterPill(_ category: DriveFinderUpdateReviewModel.FilterCategory, count: Int) -> some View {
        let isSelected = filterCategory == category
        let tint = categoryTint(category)
        return Button {
            filterCategory = category
        } label: {
            HStack(spacing: 4) {
                Text(category.rawValue)
                Text("\(count.formatted())")
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? tint : .secondary)
            }
            .font(.caption.weight(isSelected ? .semibold : .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isSelected ? tint.opacity(0.14) : DriveTheme.inputSurface.opacity(0.7))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? tint.opacity(0.6) : DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func manifestRow(_ row: DriveFinderUpdate.Row) -> some View {
        let fullPath = plan.path(of: row)
        let split = DriveFinderUpdateReviewModel.splitBreadcrumb(path: fullPath)
        let category = DriveFinderUpdateReviewModel.category(for: row)
        let isFocused = activeRow?.id == row.id
        let delta: Int64? = {
            guard let incoming = row.item.current?.size else { return nil }
            if let prev = row.previous?.size { return incoming - prev }
            return incoming
        }()

        return HStack(alignment: .top, spacing: 9) {
            if row.action == .blocked {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .frame(width: 16, height: 18)
                    .help("Blocked by a file/folder type collision")
            } else {
                Toggle(fullPath, isOn: Binding(
                    get: { selected.contains(row.id) },
                    set: { checked in
                        if checked { selected.insert(row.id) } else { selected.remove(row.id) }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.checkbox)
            }

            if row.item.isFolder {
                Image(systemName: "folder.fill")
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                    .frame(width: 18, height: 18)
            } else {
                DriveIcon(item: row.item, size: 18)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(split.name)
                        .font(.body.weight(isFocused ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    statusPill(for: category)
                }

                if let parentBreadcrumb = split.parentBreadcrumb {
                    Text(parentBreadcrumb)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                HStack(spacing: 6) {
                    if row.action == .blocked {
                        Text("File/folder type mismatch")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    } else if let file = row.item.current {
                        Text("\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)) · \(file.date.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("Empty folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    if row.action != .blocked, let delta {
                        Text(DriveByteDelta.format(delta))
                            .font(.system(.caption2, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(delta > 0 ? DriveTheme.encryptedGreen : (delta < 0 ? DriveTheme.destructiveRed : .secondary))
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isFocused ? DriveTheme.selectionFill : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            activeRowID = row.id
        }
    }

    private func categoryTint(_ category: DriveFinderUpdateReviewModel.FilterCategory) -> Color {
        switch category {
        case .all: DriveTheme.systemAccent
        case .new: DriveTheme.encryptedGreen
        case .modified: DriveTheme.systemAccent
        case .olderCopy: DriveTheme.conflictAmber
        case .blocked: DriveTheme.destructiveRed
        }
    }

    private func statusPill(for category: DriveFinderUpdateReviewModel.FilterCategory) -> some View {
        let tint = categoryTint(category)
        return Text(category.rawValue)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: - Right Detail & Diff Preview

    @ViewBuilder
    private var detailInspectorPane: some View {
        if let row = activeRow {
            let fullPath = plan.path(of: row)
            let split = DriveFinderUpdateReviewModel.splitBreadcrumb(path: fullPath)
            let category = DriveFinderUpdateReviewModel.category(for: row)
            let taskKey = "\(row.id.uuidString)-\(row.item.current?.id.uuidString ?? "none")"

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        if row.item.isFolder {
                            Image(systemName: "folder.fill")
                                .font(.title2)
                                .foregroundStyle(DriveTheme.folderCyanGradient)
                        } else {
                            DriveIcon(item: row.item, size: 28)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(split.name)
                                    .font(.title3.bold())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                statusPill(for: category)
                            }
                            Text(split.parentBreadcrumb ?? "Root of \(location)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }

                    actionExplanationCard(for: row, category: category)

                    HStack(alignment: .top, spacing: 10) {
                        versionComparisonCard(
                            title: "Current in Drive",
                            icon: "internaldrive",
                            version: row.previous,
                            isFolder: row.item.isFolder,
                            isMissing: row.previous == nil && row.action == .add,
                            isNewer: {
                                guard let prev = row.previous, let incoming = row.item.current else { return false }
                                return prev.date > incoming.date
                            }()
                        )
                        versionComparisonCard(
                            title: "Incoming from Finder",
                            icon: "folder.badge.plus",
                            version: row.item.current,
                            isFolder: row.item.isFolder,
                            isMissing: false,
                            isNewer: {
                                guard let prev = row.previous, let incoming = row.item.current else { return row.action == .add }
                                return incoming.date > prev.date
                            }()
                        )
                    }

                    diffPreviewSection(for: row)
                }
                .padding(18)
            }
            .task(id: taskKey) {
                await loadPreview(for: row, key: taskKey)
            }
        } else {
            ContentUnavailableView("Select a Finder Item", systemImage: "doc.text.magnifyingglass")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func actionExplanationCard(
        for row: DriveFinderUpdate.Row,
        category: DriveFinderUpdateReviewModel.FilterCategory
    ) -> some View {
        let (icon, tint, message): (String, Color, String) = switch category {
        case .new:
            ("plus.circle.fill", DriveTheme.encryptedGreen, "Adds this Finder item into \(location). Existing files in this folder remain unchanged.")
        case .modified:
            ("arrow.triangle.2.circlepath", DriveTheme.systemAccent, "Saves the incoming Finder copy as the newest version. The existing Drive version stays in version history.")
        case .olderCopy:
            ("exclamationmark.triangle.fill", DriveTheme.conflictAmber, "Warning: This Finder copy has an older modification date than the current version in Drive. Selecting it makes the older Finder copy the current version (preserving the newer version in history).")
        case .blocked:
            ("xmark.octagon.fill", DriveTheme.destructiveRed, "Cannot be applied because \(location) already has a \(row.item.isFolder ? "file" : "folder") with the same name. Rename one of them to resolve this collision.")
        case .all:
            ("info.circle", .secondary, "")
        }

        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.callout)
                .foregroundStyle(tint)
                .padding(.top, 1)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(11)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(tint.opacity(0.25), lineWidth: 1)
        )
    }

    private func versionComparisonCard(
        title: String,
        icon: String,
        version: DriveVersion?,
        isFolder: Bool,
        isMissing: Bool,
        isNewer: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Label(title, systemImage: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isNewer {
                    Text("Newer")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(DriveTheme.selectionFill, in: Capsule())
                }
            }

            if isMissing {
                Text("Not yet in Drive")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if isFolder {
                Text("Folder")
                    .font(.callout.weight(.medium))
            } else if let version {
                Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                    .font(.system(.callout, design: .monospaced).weight(.medium))
                    .monospacedDigit()
                Text(version.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Text("Unavailable")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func diffPreviewSection(for row: DriveFinderUpdate.Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Content Preview")
                    .font(.callout.weight(.semibold))
                Spacer()
                if case .textDiff(let diff) = previewState {
                    HStack(spacing: 8) {
                        Text("+\(diff.insertions.formatted())")
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text("−\(diff.removals.formatted())")
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .monospacedDigit()
                }
            }

            switch previewState {
            case .idle, .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading comparison preview…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))

            case .textDiff(let diff):
                VStack(alignment: .leading, spacing: 0) {
                    let previewRows = Array(diff.rows.prefix(120))
                    ForEach(previewRows) { diffRow in
                        diffPreviewLineRow(diffRow)
                    }
                    if diff.rows.count > 120 {
                        Text("Showing first 120 of \(diff.rows.count.formatted()) diff lines.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(8)
                    }
                }
                .padding(.vertical, 4)
                .background(DriveTheme.inputSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))

            case .textNew(let text):
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .textSelection(.enabled)
                    .background(DriveTheme.inputSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))

            case .binaryOrTooLarge(let note):
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(RoundedRectangle(cornerRadius: DriveTheme.Radius.card).strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1))

            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.destructiveRed.opacity(0.08), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            }
        }
    }

    @ViewBuilder
    private func diffPreviewLineRow(_ diffRow: DriveSideBySideDiff.Row) -> some View {
        if diffRow.leftRemoved && diffRow.rightAdded {
            diffSingleLine(
                leftNumber: diffRow.leftLine.map(String.init) ?? "",
                rightNumber: "",
                marker: "−",
                markerColor: DriveTheme.destructiveRed,
                rowFill: DriveTheme.destructiveRed.opacity(0.11),
                lineText: diffRow.leftText ?? ""
            )
            diffSingleLine(
                leftNumber: "",
                rightNumber: diffRow.rightLine.map(String.init) ?? "",
                marker: "+",
                markerColor: DriveTheme.encryptedGreen,
                rowFill: DriveTheme.encryptedGreen.opacity(0.11),
                lineText: diffRow.rightText ?? ""
            )
        } else {
            let marker: String = diffRow.rightAdded ? "+" : (diffRow.leftRemoved ? "−" : " ")
            let markerColor: Color = diffRow.rightAdded
                ? DriveTheme.encryptedGreen
                : (diffRow.leftRemoved ? DriveTheme.destructiveRed : Color.secondary.opacity(0.6))
            let rowFill: Color = diffRow.rightAdded
                ? DriveTheme.encryptedGreen.opacity(0.11)
                : (diffRow.leftRemoved ? DriveTheme.destructiveRed.opacity(0.11) : Color.clear)
            diffSingleLine(
                leftNumber: diffRow.leftLine.map(String.init) ?? "",
                rightNumber: diffRow.rightLine.map(String.init) ?? "",
                marker: marker,
                markerColor: markerColor,
                rowFill: rowFill,
                lineText: diffRow.rightText ?? diffRow.leftText ?? ""
            )
        }
    }

    private func diffSingleLine(
        leftNumber: String,
        rightNumber: String,
        marker: String,
        markerColor: Color,
        rowFill: Color,
        lineText: String
    ) -> some View {
        HStack(spacing: 8) {
            Text(leftNumber)
                .frame(width: 30, alignment: .trailing)
                .foregroundStyle(.tertiary)
            Text(rightNumber)
                .frame(width: 30, alignment: .trailing)
                .foregroundStyle(.tertiary)
            Text(marker)
                .frame(width: 10, alignment: .center)
                .foregroundStyle(markerColor)
            Text(lineText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.system(.caption, design: .monospaced))
        .monospacedDigit()
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(rowFill)
    }

    private func loadPreview(for row: DriveFinderUpdate.Row, key: String) async {
        previewRowKey = key
        if row.item.isFolder {
            previewState = .binaryOrTooLarge("Folders do not have a text diff preview.")
            return
        }
        guard row.item.canEditText else {
            previewState = .binaryOrTooLarge("Binary file — compare file sizes and timestamps above before applying.")
            return
        }
        let maxPreviewBytes = min(DriveSideBySideDiff.maximumBytes, 256 * 1024)
        if let incoming = row.item.current, incoming.size > Int64(maxPreviewBytes) {
            previewState = .binaryOrTooLarge("File is larger than 256 KB; inline text diff preview is omitted for responsiveness.")
            return
        }
        if let previous = row.previous, previous.size > Int64(maxPreviewBytes) {
            previewState = .binaryOrTooLarge("Existing version is larger than 256 KB; inline text diff preview is omitted.")
            return
        }

        previewState = .loading
        do {
            let incomingData: Data
            if let incoming = row.item.current {
                incomingData = try await plan.readIncoming(incoming, maximum: maxPreviewBytes)
            } else {
                incomingData = Data()
            }
            try Task.checkCancellation()

            let existingData: Data?
            if let previous = row.previous {
                existingData = try await DriveFiles.read(previous, from: model.storage, maximum: maxPreviewBytes)
                try Task.checkCancellation()
            } else {
                existingData = nil
            }

            let computed: DiffPreviewState = try await Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                guard let incomingText = String(data: incomingData, encoding: .utf8) else {
                    return .binaryOrTooLarge("Incoming file is not UTF-8 text.")
                }
                if let existingData {
                    guard let existingText = String(data: existingData, encoding: .utf8) else {
                        return .binaryOrTooLarge("Existing file is not UTF-8 text.")
                    }
                    try Task.checkCancellation()
                    let diff = try DriveSideBySideDiff(left: existingText, right: incomingText)
                    try Task.checkCancellation()
                    return .textDiff(diff)
                } else {
                    let clipped = incomingText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                        .prefix(60)
                        .joined(separator: "\n")
                    try Task.checkCancellation()
                    return .textNew(clipped.isEmpty ? "(Empty file)" : clipped)
                }
            }.value

            try Task.checkCancellation()
            guard previewRowKey == key else { return }
            previewState = computed
        } catch is CancellationError {
            return
        } catch {
            guard previewRowKey == key else { return }
            previewState = .failed(DriveBrowser.describe(error))
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        let summary = selectionSummary
        return HStack(spacing: 12) {
            if summary.totalSelected > 0 {
                HStack(spacing: 6) {
                    Text("\(summary.totalSelected.formatted()) \(summary.totalSelected == 1 ? "item" : "items") selected")
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(ByteCountFormatter.string(fromByteCount: summary.selectedIncomingBytes, countStyle: .file))
                        .font(.system(.callout, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if summary.hiddenSelected > 0 {
                        Text("(\(summary.hiddenSelected.formatted()) hidden by current filter)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
            } else {
                Text("Select at least one Finder item to apply.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            Button("Cancel") {
                model.dialog = nil
            }
            .keyboardShortcut(.cancelAction)
            .disabled(model.busy != nil)

            Button(summary.totalSelected == 1 ? "Apply 1 Update" : "Apply \(summary.totalSelected.formatted()) Updates") {
                model.applyFinderUpdate(plan, selected: selected.intersection(plan.selectable))
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(summary.totalSelected == 0 || model.busy != nil)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(DriveTheme.workspaceCanvas)
    }
}
