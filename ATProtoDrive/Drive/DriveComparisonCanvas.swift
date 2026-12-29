import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure Testable Comparison Layout & Navigation Helpers

enum DriveComparisonHelpers {
    /// Computes which scrubber indices should render full labels so dense histories never overlap.
    static func visibleScrubberLabelIndices(
        count: Int,
        selectedIndex: Int,
        usableWidth: CGFloat,
        minimumSpacing: CGFloat
    ) -> Set<Int> {
        guard count > 0 else { return [] }
        if count == 1 { return [0] }
        let clampedSelected = min(max(0, selectedIndex), count - 1)
        let stepX = usableWidth / CGFloat(count - 1)
        if stepX >= minimumSpacing {
            return Set(0..<count)
        }
        let strideCount = max(1, Int(ceil(minimumSpacing / max(1, stepX))))
        var visible: Set<Int> = [clampedSelected]
        let selectedX = CGFloat(clampedSelected) * stepX

        func canPlace(_ index: Int) -> Bool {
            let x = CGFloat(index) * stepX
            return visible.allSatisfy { other in
                abs(CGFloat(other) * stepX - x) >= minimumSpacing
            }
        }

        if abs(0 - selectedX) >= minimumSpacing {
            visible.insert(0)
        }
        let lastX = CGFloat(count - 1) * stepX
        if abs(lastX - selectedX) >= minimumSpacing {
            visible.insert(count - 1)
        }
        var candidate = strideCount
        while candidate < count - 1 {
            if canPlace(candidate) {
                visible.insert(candidate)
            }
            candidate += strideCount
        }
        return visible
    }

    static func stepHunk(from active: Int?, count: Int, backwards: Bool) -> Int? {
        guard count > 0 else { return nil }
        if backwards {
            return ((active ?? 0) + count - 1) % count
        }
        return ((active ?? -1) + 1) % count
    }
}

/// Unified inline desktop comparison surface operating in four modes:
/// Version History, Finder Update Review, Offline Conflict Resolution, and Server Rollback Repair.
struct DriveComparisonCanvas: View {
    let mode: DriveComparisonMode
    let location: String
    @Bindable var model: DriveBrowser
    var onClose: () -> Void

    // Version History state
    @State private var selectedVersionIndex: Int = 0
    @State private var pendingRestore: PendingVersionRestore?
    @FocusState private var scrubberFocused: Bool

    // Finder Update state
    @State private var finderSelected: Set<UUID> = []
    @State private var finderFilter = ""
    @State private var activeFinderRowID: UUID?
    @State private var hoveredFinderRowID: UUID?

    // Offline Conflict state
    @State private var resolutions: [UUID: DriveConflictResolution] = [:]
    @State private var activeConflictID: UUID?
    @State private var hoveredConflictID: UUID?

    // Server Rollback Repair state
    @State private var rollbackSelected: Set<UUID> = []
    @State private var rollbackFilter = ""
    @State private var activeRollbackID: UUID?
    @State private var hoveredRollbackID: UUID?
    @State private var rollbackServerCatalog: DriveCatalog?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private struct PendingVersionRestore: Identifiable {
        let item: DriveItem
        let version: DriveVersion
        let versionNumber: Int
        var id: UUID { version.id }
    }

    private enum RollbackRowKind: String {
        case missing
        case outdated
        case lost
    }

    private struct RollbackRow: Identifiable {
        let item: DriveItem
        let kind: RollbackRowKind
        var id: UUID { item.id }
    }

    private enum ModeTab: String, CaseIterable, Identifiable {
        case versionHistory = "Version History"
        case finderUpdate = "Finder Update"
        case offlineConflicts = "Offline Conflicts"
        case serverRollback = "Server Repair"
        var id: Self { self }
    }

    private var activeTab: ModeTab {
        switch mode {
        case .versionHistory: .versionHistory
        case .finderUpdate: .finderUpdate
        case .offlineConflicts: .offlineConflicts
        case .serverRollback: .serverRollback
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            DriveHairline(.horizontal)
            if let problem = model.problem {
                inlineBanner(problem, tint: DriveTheme.destructiveRed, symbol: "exclamationmark.triangle.fill")
                DriveHairline(.horizontal)
            }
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
                .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
                DriveHairline(.horizontal)
            }

            switch mode {
            case .versionHistory(let item):
                versionHistoryBody(item)
            case .finderUpdate(let plan):
                finderUpdateBody(plan)
            case .offlineConflicts(let conflicts):
                offlineConflictsBody(conflicts)
            case .serverRollback(let plan):
                serverRollbackBody(plan)
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .onAppear { seedState() }
        .onChange(of: mode.id) { seedState() }
        .onExitCommand { onClose() }
        .alert(
            pendingRestore.map { "Restore Revision v\($0.versionNumber)?" } ?? "Restore Revision?",
            isPresented: Binding(
                get: { pendingRestore != nil },
                set: { if !$0 { pendingRestore = nil } }
            ),
            presenting: pendingRestore
        ) { pending in
            Button("Cancel", role: .cancel) {
                pendingRestore = nil
            }
            Button("Restore Version") {
                pendingRestore = nil
                restoreSelectedVersion(pending.version, of: pending.item)
            }
            .keyboardShortcut(.defaultAction)
        } message: { pending in
            let date = pending.version.date.formatted(date: .abbreviated, time: .shortened)
            let size = ByteCountFormatter.string(fromByteCount: pending.version.size, countStyle: .file)
            Text("This appends revision v\(pending.versionNumber) (\(date), \(size)) as the new current version (v\(pending.item.versions.count + 1)). All earlier revisions remain preserved.")
        }
    }

    private func seedState() {
        pendingRestore = nil
        switch mode {
        case .versionHistory(let item):
            let count = item.versions.count
            selectedVersionIndex = count >= 2 ? count - 2 : max(0, count - 1)
            scrubberFocused = true
        case .finderUpdate(let plan):
            finderSelected = plan.additions
            finderFilter = ""
            activeFinderRowID = plan.rows.first(where: { $0.action == .version })?.id ?? plan.rows.first?.id
        case .offlineConflicts(let conflicts):
            var defaults = [UUID: DriveConflictResolution]()
            for record in conflicts {
                defaults[record.id] = .keepBoth
            }
            resolutions = defaults
            activeConflictID = conflicts.first?.id
        case .serverRollback(let plan):
            rollbackSelected = plan.selectableIDs
            rollbackFilter = ""
            activeRollbackID = plan.missing.first?.id ?? plan.outdated.first?.id ?? plan.lost.first?.id
            rollbackServerCatalog = try? plan.server.catalog()
        }
    }

    // MARK: - Top Breadcrumb & Mode Bar

    private var headerBar: some View {
        HStack(spacing: 12) {
            Button {
                onClose()
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Return to file browser (Esc)")

            breadcrumbTrail
                .layoutPriority(1)

            Spacer(minLength: 8)

            modeIndicator

            Spacer(minLength: 8)

            headerActions
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private var breadcrumbTrail: some View {
        let segments = breadcrumbSegments
        return HStack(spacing: 5) {
            ForEach(Array(segments.enumerated()), id: \.offset) { idx, segment in
                if idx > 0 {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(segment)
                    .font(idx == segments.count - 1 ? .headline : .callout)
                    .foregroundStyle(idx == segments.count - 1 ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var breadcrumbSegments: [String] {
        switch mode {
        case .versionHistory(let item):
            return [location] + model.catalog.ancestors(of: item).map(\.name) + [item.name]
        case .finderUpdate(let plan):
            var parts = [location]
            if let folderID = model.query.folder, let folder = model.catalog.items[folderID] {
                parts += model.catalog.ancestors(of: folder).map(\.name) + [folder.name]
            }
            if let row = activeFinderRow(in: plan) {
                parts.append(row.item.name)
            } else {
                parts.append("Update from Finder")
            }
            return parts
        case .offlineConflicts(let conflicts):
            var parts = [location, "Offline Conflicts"]
            if let record = activeConflictRecord(in: conflicts) {
                parts.append(record.relativePath.isEmpty ? record.displayName : record.relativePath)
            }
            return parts
        case .serverRollback(let plan):
            var parts = [location, "Server Repair"]
            if let row = activeRollbackRow(in: plan) {
                parts.append(row.item.name)
            }
            return parts
        }
    }

    private var modeIndicator: some View {
        HStack(spacing: 2) {
            ForEach(ModeTab.allCases) { tab in
                let isActive = tab == activeTab
                let isEnabled = isTabAvailable(tab)
                Button {
                    switchToTab(tab)
                } label: {
                    Text(tab.rawValue)
                        .font(.callout.weight(isActive ? .semibold : .regular))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                .fill(isActive ? DriveTheme.inactiveSelectionFill(colorScheme: colorScheme) : Color.clear)
                        )
                        .foregroundStyle(isActive ? .primary : (isEnabled ? .secondary : .tertiary))
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled || isActive)
            }
        }
        .padding(3)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }

    private func isTabAvailable(_ tab: ModeTab) -> Bool {
        switch tab {
        case .versionHistory:
            if case .versionHistory = mode { return true }
            if let selected = model.selected, !selected.isFolder { return true }
            return false
        case .finderUpdate:
            if case .finderUpdate = mode { return true }
            return false
        case .offlineConflicts:
            if case .offlineConflicts = mode { return true }
            return model.hasOfflineConflicts
        case .serverRollback:
            if case .serverRollback = mode { return true }
            return model.rolledBack
        }
    }

    private func switchToTab(_ tab: ModeTab) {
        switch tab {
        case .versionHistory:
            if let selected = model.selected, !selected.isFolder {
                model.openVersionHistory(selected)
            }
        case .finderUpdate:
            break
        case .offlineConflicts:
            model.openOfflineConflicts()
        case .serverRollback:
            model.openServerRollbackRepair()
        }
    }

    @ViewBuilder
    private var headerActions: some View {
        switch mode {
        case .versionHistory(let item):
            let versions = item.versions
            let clamped = min(max(0, selectedVersionIndex), max(0, versions.count - 1))
            let selectedVersion = versions.isEmpty ? nil : versions[clamped]
            let isCurrent = selectedVersion?.id == item.current?.id

            if let selectedVersion, !model.readOnly {
                Button {
                    if let url = DrivePanels.directory("Save This Version") {
                        model.exportVersion(selectedVersion, of: item, to: url)
                    }
                } label: {
                    Label("Save to Finder…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.busy != nil)
                .help("Save this revision to Finder without changing the current version")

                Button("Restore…") {
                    requestRestore(selectedVersion, number: clamped + 1, of: item)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isCurrent || model.busy != nil)
                .help(isCurrent ? "This revision is already the current version" : "Append this revision as the new current version (Return)")
            }

        case .finderUpdate(let plan):
            let selectable = plan.selectable
            if selectable.isEmpty {
                Button("Done") { onClose() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button("Apply Changes") {
                    model.applyFinderUpdate(plan, selected: finderSelected)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(finderSelected.isEmpty || model.busy != nil)
            }

        case .offlineConflicts(let conflicts):
            Button("Preserve Library in On My Mac…") {
                model.sync(preserve: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(model.busy != nil)
            .help("Save this Mac’s full offline library to On My Mac and refresh My Drive from the server")

            if !conflicts.isEmpty {
                Button("Resolve Sync") {
                    model.resolveOfflineConflicts(resolutions)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy != nil)
            }

        case .serverRollback(let plan):
            if plan.comparesFiles {
                Button("Repair Selected from This Mac") {
                    model.repair(selectedIDs: rollbackSelected)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy != nil || (rollbackSelected.isEmpty && !plan.selectableIDs.isEmpty))
                .help("Restore the checked items from this Mac to your server")
            } else {
                Button("Open the Server's Copy") {
                    model.repair()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy != nil)
            }
        }
    }

    private func requestRestore(_ version: DriveVersion, number: Int, of item: DriveItem) {
        guard !model.readOnly, version.id != item.current?.id, model.busy == nil else { return }
        pendingRestore = PendingVersionRestore(item: item, version: version, versionNumber: number)
    }

    private func restoreSelectedVersion(_ version: DriveVersion, of item: DriveItem) {
        guard !model.readOnly, version.id != item.current?.id, model.busy == nil else { return }
        model.update("Restoring version") { catalog in
            try catalog.restoreVersion(version.id, of: item.id)
            return [item.id]
        }
    }

    // MARK: - Mode 1: Version History

    @ViewBuilder
    private func versionHistoryBody(_ item: DriveItem) -> some View {
        let versions = item.versions
        if versions.isEmpty {
            ContentUnavailableView("No saved versions", systemImage: "clock.arrow.circlepath",
                                   description: Text("This file has no recorded revisions yet."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let clamped = min(max(0, selectedVersionIndex), versions.count - 1)
            let selected = versions[clamped]
            let current = item.current ?? selected

            RevisionScrubberBar(
                versions: versions,
                selectedIndex: Binding(
                    get: { clamped },
                    set: { selectedVersionIndex = $0 }
                )
            )
            .focusable()
            .focused($scrubberFocused)
            .onKeyPress(.leftArrow) {
                if selectedVersionIndex > 0 {
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        selectedVersionIndex -= 1
                    }
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.rightArrow) {
                if selectedVersionIndex < versions.count - 1 {
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        selectedVersionIndex += 1
                    }
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.return) {
                if selected.id != current.id && !model.readOnly && model.busy == nil {
                    requestRestore(selected, number: clamped + 1, of: item)
                    return .handled
                }
                return .ignored
            }

            DriveHairline(.horizontal)

            let leftLabel = selected.id == current.id
                ? "Current (v\(clamped + 1))"
                : "Revision v\(clamped + 1)"
            let rightLabel = "Current (v\(versions.count))"

            SideBySideDiffPane(
                model: model,
                target: ComparisonTarget(
                    id: "\(item.id.uuidString)-\(selected.id.uuidString)-\(current.id.uuidString)",
                    fileName: item.name,
                    fileExtension: item.fileExtension,
                    contentType: item.contentType,
                    isFolder: item.isFolder,
                    canEditText: item.canEditText && selected.size <= Int64(DriveSideBySideDiff.maximumBytes) && current.size <= Int64(DriveSideBySideDiff.maximumBytes),
                    leftTitle: leftLabel,
                    leftVersion: selected,
                    leftReadable: model.storage,
                    rightTitle: rightLabel,
                    rightVersion: current,
                    rightReadable: model.storage
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            DriveHairline(.horizontal)

            HStack(spacing: 12) {
                Text("Restoring appends a new current version and preserves all earlier history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                DriveKeycapHint("← →", label: "Scrub")
                DriveKeycapHint("⌥⌘↑↓", label: "Changes")
                if !model.readOnly {
                    DriveKeycapHint("↩", label: "Restore")
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 7)
            .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        }
    }

    // MARK: - Mode 2: Finder Update Review

    private func activeFinderRow(in plan: DriveFinderUpdate) -> DriveFinderUpdate.Row? {
        if let activeFinderRowID, let found = plan.rows.first(where: { $0.id == activeFinderRowID }) {
            return found
        }
        return plan.rows.first
    }

    private func visibleFinderRows(in plan: DriveFinderUpdate) -> [DriveFinderUpdate.Row] {
        let term = finderFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return plan.rows }
        return plan.rows.filter { plan.path(of: $0).localizedCaseInsensitiveContains(term) }
    }

    @ViewBuilder
    private func finderUpdateBody(_ plan: DriveFinderUpdate) -> some View {
        if plan.rows.isEmpty {
            ContentUnavailableView("Up to date", systemImage: "checkmark.circle",
                                   description: Text("All selected Finder items already match this folder."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let visible = visibleFinderRows(in: plan)
            let additions = plan.additions
            let selectable = plan.selectable

            HStack(spacing: 0) {
                // Slim non-alternating manifest rail
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Manifest")
                                .font(.headline)
                            Spacer()
                            Text("\(additions.count) new · \(selectable.count - additions.count) changed")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        if plan.skipped > 0 {
                            Label("\(plan.skipped) skipped due to name/type collision", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(DriveTheme.conflictAmber)
                        }
                        TextField("Filter by path", text: $finderFilter)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        HStack(spacing: 6) {
                            Button("All") { finderSelected = selectable }
                            Button("Only New") { finderSelected = additions }
                            Button("None") { finderSelected.removeAll() }
                            Spacer()
                            Text("\(finderSelected.count) selected")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .controlSize(.small)
                    }
                    .padding(12)
                    .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                    DriveHairline(.horizontal)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visible) { row in
                                finderManifestRow(row, in: plan)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: finderFilter)
                        }
                    }
                }
                .frame(width: 304)
                .disabled(model.busy != nil)

                DriveHairline(.vertical)

                // Right comparison stage
                if let row = activeFinderRow(in: plan) {
                    let incomingVersion = row.item.current
                    let existingVersion = row.previous
                    let textEligible = row.item.canEditText &&
                        (existingVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes) &&
                        (incomingVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes)

                    SideBySideDiffPane(
                        model: model,
                        target: ComparisonTarget(
                            id: "finder-\(row.id.uuidString)-\(incomingVersion?.id.uuidString ?? "none")",
                            fileName: row.item.name,
                            fileExtension: row.item.fileExtension,
                            contentType: row.item.contentType,
                            isFolder: row.item.isFolder,
                            canEditText: textEligible,
                            leftTitle: existingVersion == nil ? "Not in Drive" : "Current in Drive",
                            leftVersion: existingVersion,
                            leftReadable: existingVersion == nil ? nil : model.storage,
                            rightTitle: "Incoming from Finder",
                            rightVersion: incomingVersion,
                            rightReadable: incomingVersion == nil ? nil : plan.incomingReadable
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Select a file to compare", systemImage: "doc.text.magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func finderManifestRow(_ row: DriveFinderUpdate.Row, in plan: DriveFinderUpdate) -> some View {
        let path = plan.path(of: row)
        let isFocused = activeFinderRow(in: plan)?.id == row.id
        let isHovered = hoveredFinderRowID == row.id
        let delta: Int64? = {
            guard let incoming = row.item.current?.size else { return nil }
            if let prev = row.previous?.size { return incoming - prev }
            return incoming
        }()

        return HStack(alignment: .top, spacing: 8) {
            if row.action == .blocked {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .frame(width: 16, height: 18)
            } else {
                Toggle(path, isOn: Binding(
                    get: { finderSelected.contains(row.id) },
                    set: { value in
                        if value { finderSelected.insert(row.id) } else { finderSelected.remove(row.id) }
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
                    Text(path)
                        .font(.body.weight(isFocused ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                    Spacer(minLength: 4)
                    if let delta {
                        Text(DriveByteDelta.format(delta))
                            .font(DriveTheme.Typography.monoCaption)
                            .monospacedDigit()
                            .foregroundStyle(
                                delta > 0
                                    ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                                    : (delta < 0 ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : Color.secondary)
                            )
                    }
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
                    } else {
                        Text("Empty folder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    finderActionBadge(row)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isFocused ? DriveTheme.selectionFill : (isHovered ? DriveTheme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredFinderRowID = row.id
            } else if hoveredFinderRowID == row.id {
                hoveredFinderRowID = nil
            }
        }
        .onTapGesture {
            activeFinderRowID = row.id
        }
    }

    @ViewBuilder
    private func finderActionBadge(_ row: DriveFinderUpdate.Row) -> some View {
        switch row.action {
        case .add:
            Text("New")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.Diff.addedInk(colorScheme: colorScheme))
        case .version:
            if let previous = row.previous, let file = row.item.current, file.date < previous.date {
                Text("Older copy")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .help("Choosing this file makes the older Finder copy the current version.")
            } else {
                Text("New version")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.systemAccent)
            }
        case .blocked:
            Text("Skipped")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
        }
    }

    // MARK: - Mode 3: Offline Conflict Resolution

    private func activeConflictRecord(in conflicts: [DriveConflictItem]) -> DriveConflictItem? {
        if let activeConflictID, let found = conflicts.first(where: { $0.id == activeConflictID }) {
            return found
        }
        return conflicts.first
    }

    @ViewBuilder
    private func offlineConflictsBody(_ conflicts: [DriveConflictItem]) -> some View {
        if conflicts.isEmpty && model.catalogLevelOfflineConflict {
            ContentUnavailableView {
                Label("Incompatible catalog changes", systemImage: "exclamationmark.icloud")
                    .foregroundStyle(DriveTheme.conflictAmber)
            } description: {
                Text("The server and this Mac have incompatible changes. Sync has paused to keep both copies intact. Save this Mac’s offline library to a new folder in On My Mac, then refresh \(location) from the server.")
            } actions: {
                Button("Preserve Library in On My Mac") {
                    model.sync(preserve: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if conflicts.isEmpty {
            ContentUnavailableView("No offline conflicts", systemImage: "checkmark.icloud",
                                   description: Text("This Mac and the server are ready to sync cleanly."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 0) {
                // Slim non-alternating conflict manifest rail
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Label("Conflicts", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundStyle(DriveTheme.conflictAmber)
                        Spacer()
                        DriveStatusPill("\(conflicts.count) \(conflicts.count == 1 ? "item" : "items")")
                    }
                    .padding(12)
                    .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                    DriveHairline(.horizontal)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(conflicts) { record in
                                conflictManifestRow(record, in: conflicts)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                }
                .frame(width: 312)
                .disabled(model.busy != nil)

                DriveHairline(.vertical)

                if let record = activeConflictRecord(in: conflicts) {
                    let display = record.displayItem
                    let localSize = record.localVersion?.size ?? 0
                    let remoteSize = record.remoteVersion?.size ?? 0
                    let canDiffText = (display?.canEditText ?? false) &&
                        localSize <= Int64(DriveSideBySideDiff.maximumBytes) &&
                        remoteSize <= Int64(DriveSideBySideDiff.maximumBytes)

                    SideBySideDiffPane(
                        model: model,
                        target: ComparisonTarget(
                            id: "conflict-\(record.id.uuidString)-\(record.localVersion?.id.uuidString ?? "none")-\(record.remoteVersion?.id.uuidString ?? "none")",
                            fileName: display?.name ?? record.displayName,
                            fileExtension: display?.fileExtension ?? "",
                            contentType: display?.contentType ?? .data,
                            isFolder: record.isFolder,
                            canEditText: canDiffText,
                            leftTitle: "Local (This Mac)",
                            leftVersion: record.localVersion,
                            leftReadable: record.localVersion == nil ? nil : model.storage,
                            rightTitle: "Remote (Server)",
                            rightVersion: record.remoteVersion,
                            rightReadable: record.remoteVersion == nil ? nil : model.remoteStorage
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Select a conflict to inspect", systemImage: "exclamationmark.icloud")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func conflictManifestRow(_ record: DriveConflictItem, in conflicts: [DriveConflictItem]) -> some View {
        let isFocused = activeConflictRecord(in: conflicts)?.id == record.id
        let isHovered = hoveredConflictID == record.id
        let displayPath = record.relativePath.isEmpty ? record.displayName : record.relativePath
        let choiceBinding = Binding<DriveConflictResolution>(
            get: { resolutions[record.id] ?? .keepBoth },
            set: { resolutions[record.id] = $0 }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if record.isFolder {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                        .frame(width: 18, height: 18)
                } else if let display = record.displayItem {
                    DriveIcon(item: display, size: 18)
                } else {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayPath)
                        .font(.body.weight(isFocused ? .semibold : .regular))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(displayPath)
                    HStack(spacing: 6) {
                        Text(record.reason.label)
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                        if let localSize = record.localVersion?.size, let remoteSize = record.remoteVersion?.size {
                            Text("· \(DriveByteDelta.format(localSize - remoteSize))")
                                .font(DriveTheme.Typography.monoCaption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }

            Picker("Resolution for \(displayPath)", selection: choiceBinding) {
                ForEach(DriveConflictResolution.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isFocused ? DriveTheme.selectionFill : (isHovered ? DriveTheme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredConflictID = record.id
            } else if hoveredConflictID == record.id {
                hoveredConflictID = nil
            }
        }
        .onTapGesture {
            activeConflictID = record.id
        }
    }

    // MARK: - Mode 4: Server Rollback Repair

    private func allRollbackRows(in plan: DriveRepair) -> [RollbackRow] {
        plan.missing.map { RollbackRow(item: $0, kind: .missing) }
            + plan.outdated.map { RollbackRow(item: $0, kind: .outdated) }
            + plan.lost.map { RollbackRow(item: $0, kind: .lost) }
    }

    private func visibleRollbackRows(in plan: DriveRepair) -> [RollbackRow] {
        let rows = allRollbackRows(in: plan)
        let term = rollbackFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return rows }
        return rows.filter { $0.item.name.localizedStandardContains(term) }
    }

    private func activeRollbackRow(in plan: DriveRepair) -> RollbackRow? {
        let rows = allRollbackRows(in: plan)
        if let activeRollbackID, let found = rows.first(where: { $0.id == activeRollbackID }) {
            return found
        }
        return rows.first
    }

    @ViewBuilder
    private func serverRollbackBody(_ plan: DriveRepair) -> some View {
        if !plan.comparesFiles {
            ContentUnavailableView {
                Label("Your server has an older copy", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            } description: {
                Text(plan.summary + " If another Mac keeps this drive offline, open Drive on that Mac too. It puts back what only it still has.")
            } actions: {
                Button("Open the Server's Copy") {
                    model.repair()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if plan.missing.isEmpty && plan.outdated.isEmpty && plan.lost.isEmpty {
            ContentUnavailableView {
                Label("Server copy matches this Mac", systemImage: "checkmark.circle")
            } description: {
                Text(plan.summary)
            } actions: {
                Button("Repair from This Mac") {
                    model.repair()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let visible = visibleRollbackRows(in: plan)
            let selectable = plan.selectableIDs
            let missingIDs = Set(plan.missing.map(\.id))

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("Server Rollback", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                                .font(.headline)
                                .foregroundStyle(DriveTheme.conflictAmber)
                            Spacer()
                            Text("\(plan.missing.count) missing · \(plan.outdated.count) outdated")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        Text(plan.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        TextField("Filter by filename", text: $rollbackFilter)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        HStack(spacing: 6) {
                            Button("All") { rollbackSelected = selectable }
                            if !plan.outdated.isEmpty {
                                Button("Missing Only") { rollbackSelected = missingIDs }
                            }
                            Button("None") { rollbackSelected.removeAll() }
                            Spacer()
                            Text("\(rollbackSelected.count) selected")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .controlSize(.small)
                    }
                    .padding(12)
                    .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                    DriveHairline(.horizontal)

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visible) { row in
                                rollbackManifestRow(row, in: plan)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: rollbackFilter)
                        }
                    }

                    if !plan.lost.isEmpty || !plan.outdated.isEmpty {
                        DriveHairline(.horizontal)
                        Text("If another Mac keeps this drive offline, open Drive on that Mac too. It puts back what only it still has.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .frame(width: 312)
                .disabled(model.busy != nil)

                DriveHairline(.vertical)

                if let row = activeRollbackRow(in: plan) {
                    if row.kind == .lost {
                        ContentUnavailableView {
                            Label("Cannot be recovered", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(DriveTheme.destructiveRed)
                        } description: {
                            Text("Neither the server nor this Mac holds a readable copy of “\(row.item.name)”. If another Mac keeps this drive offline, open Drive there to recover it.")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let serverItem = rollbackServerCatalog?.items[row.item.id]
                        let repairedItem = plan.catalog.items[row.item.id] ?? plan.localCatalog?.items[row.item.id] ?? row.item
                        let serverVersion = serverItem?.current
                        let localVersion = repairedItem.current
                        let textEligible = repairedItem.canEditText &&
                            (serverVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes) &&
                            (localVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes)

                        SideBySideDiffPane(
                            model: model,
                            target: ComparisonTarget(
                                id: "rollback-\(row.id.uuidString)-\(serverVersion?.id.uuidString ?? "none")-\(localVersion?.id.uuidString ?? "none")",
                                fileName: repairedItem.name,
                                fileExtension: repairedItem.fileExtension,
                                contentType: repairedItem.contentType,
                                isFolder: repairedItem.isFolder,
                                canEditText: textEligible,
                                leftTitle: serverVersion == nil ? "Server Copy (Missing)" : "Server Copy",
                                leftVersion: serverVersion,
                                leftReadable: serverVersion == nil ? nil : model.remoteStorage,
                                rightTitle: row.kind == .outdated ? "This Mac (Earlier Version)" : "This Mac (Will Restore)",
                                rightVersion: localVersion,
                                rightReadable: localVersion == nil ? nil : model.storage
                            )
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ContentUnavailableView("Select an item to inspect", systemImage: "doc.text.magnifyingglass")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func rollbackManifestRow(_ row: RollbackRow, in plan: DriveRepair) -> some View {
        let isFocused = activeRollbackRow(in: plan)?.id == row.id
        let isHovered = hoveredRollbackID == row.id
        return HStack(alignment: .top, spacing: 8) {
            if row.kind == .lost {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .frame(width: 16, height: 18)
                    .help("This item cannot be recovered from this Mac")
            } else {
                Toggle(row.item.name, isOn: Binding(
                    get: { rollbackSelected.contains(row.id) },
                    set: { checked in
                        if checked { rollbackSelected.insert(row.id) } else { rollbackSelected.remove(row.id) }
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
                    Text(row.item.name)
                        .font(.body.weight(isFocused ? .semibold : .regular))
                        .foregroundStyle(row.kind == .lost ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.item.name)
                    Spacer(minLength: 4)
                    if !row.item.isFolder, let size = row.item.current?.size {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(DriveTheme.Typography.monoCaption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 6) {
                    switch row.kind {
                    case .missing:
                        Text("Will restore from this Mac")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.Diff.addedInk(colorScheme: colorScheme))
                    case .outdated:
                        Text("Earlier version available")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    case .lost:
                        Text("Can't be recovered")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isFocused ? DriveTheme.selectionFill : (isHovered ? DriveTheme.hoverFill : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredRollbackID = row.id
            } else if hoveredRollbackID == row.id {
                hoveredRollbackID = nil
            }
        }
        .onTapGesture {
            activeRollbackID = row.id
        }
    }

    // MARK: - Structural Helpers

    private func inlineBanner(_ message: String, tint: Color, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(message).font(.callout).textSelection(.enabled)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { model.problem = nil }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(
            DriveTheme.bannerFill(
                for: tint,
                colorScheme: colorScheme,
                contrast: contrast,
                reduceTransparency: reduceTransparency
            )
        )
    }
}

// MARK: - Tactile Horizontal Revision Scrubber

private struct RevisionScrubberBar: View {
    let versions: [DriveVersion]
    @Binding var selectedIndex: Int

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private func delta(at index: Int) -> Int64 {
        if index == 0 { return versions[0].size }
        return versions[index].size - versions[index - 1].size
    }

    var body: some View {
        let clampedSelected = min(max(0, selectedIndex), max(0, versions.count - 1))
        let activeVersion = versions[clampedSelected]
        let activeDelta = delta(at: clampedSelected)

        VStack(spacing: 4) {
            HStack(spacing: 8) {
                DriveStatusPill(
                    clampedSelected == versions.count - 1
                        ? "Current · v\(clampedSelected + 1)"
                        : "Revision v\(clampedSelected + 1) of \(versions.count)",
                    tint: clampedSelected == versions.count - 1 ? DriveTheme.encryptedGreen : DriveTheme.systemAccent
                )
                Text(activeVersion.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text("·").foregroundStyle(.tertiary)
                Text(ByteCountFormatter.string(fromByteCount: activeVersion.size, countStyle: .file))
                    .font(DriveTheme.Typography.monoCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if clampedSelected > 0 {
                    Text(DriveByteDelta.format(activeDelta))
                        .font(DriveTheme.Typography.monoCaption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(
                            activeDelta > 0
                                ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                                : (activeDelta < 0 ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : .secondary)
                        )
                }
                Spacer(minLength: 0)
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let count = versions.count
                let horizontalInset: CGFloat = 68
                let usableWidth = max(1, width - horizontalInset * 2)
                let visibleDateIndices = DriveComparisonHelpers.visibleScrubberLabelIndices(
                    count: count,
                    selectedIndex: clampedSelected,
                    usableWidth: usableWidth,
                    minimumSpacing: 118
                )
                let visibleDeltaIndices = DriveComparisonHelpers.visibleScrubberLabelIndices(
                    count: count,
                    selectedIndex: clampedSelected,
                    usableWidth: usableWidth,
                    minimumSpacing: 64
                )

                let xForIndex: (Int) -> CGFloat = { idx in
                    guard count > 1 else { return width / 2 }
                    return horizontalInset + (CGFloat(idx) / CGFloat(count - 1)) * usableWidth
                }

                let indexForX: (CGFloat) -> Int = { x in
                    guard count > 1 else { return 0 }
                    let ratio = min(max(0, (x - horizontalInset) / usableWidth), 1)
                    return Int((ratio * CGFloat(count - 1)).rounded())
                }

                ZStack(alignment: .leading) {
                    // Recessed scrubber track
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .fill(DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                        )
                        .frame(height: 22)
                        .position(x: width / 2, y: 31)

                    // Tick marks, collision-free signed byte deltas, and tabular timestamps
                    ForEach(Array(versions.enumerated()), id: \.element.id) { idx, version in
                        let x = xForIndex(idx)
                        let isSelected = idx == clampedSelected
                        let byteDelta = delta(at: idx)
                        let deltaColor: Color = idx == 0
                            ? .secondary
                            : (byteDelta > 0
                                ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                                : (byteDelta < 0 ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : .secondary))

                        if visibleDeltaIndices.contains(idx) {
                            Text(idx == 0 ? ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file) : DriveByteDelta.format(byteDelta))
                                .font(DriveTheme.Typography.monoCaption2.weight(isSelected ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? deltaColor : deltaColor.opacity(0.8))
                                .position(x: x, y: 9)
                        }

                        Rectangle()
                            .fill(isSelected ? DriveTheme.systemAccent : Color.secondary.opacity(0.5))
                            .frame(width: isSelected ? 2 : 1, height: isSelected ? 14 : 9)
                            .position(x: x, y: 31)

                        if visibleDateIndices.contains(idx) {
                            let labelX = min(max(72, x), max(72, width - 72))
                            Text(idx == count - 1 ? "Current" : version.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2.weight(isSelected ? .medium : .regular))
                                .monospacedDigit()
                                .foregroundStyle(isSelected ? .primary : .secondary)
                                .lineLimit(1)
                                .position(x: labelX, y: 52)
                        }
                    }

                    // System Accent Blue draggable playhead
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DriveTheme.systemAccent)
                        .frame(width: 10, height: 20)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(DriveTheme.onAccentForeground.opacity(0.35), lineWidth: 1)
                        )
                        .position(x: xForIndex(clampedSelected), y: 31)
                        .animation(DriveTheme.Motion.quick(reduceMotion: reduceMotion), value: clampedSelected)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let next = indexForX(value.location.x)
                            if next != selectedIndex {
                                selectedIndex = next
                            }
                        }
                )
            }
            .frame(height: 62)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Revision timeline scrubber")
        .accessibilityValue("Revision \(clampedSelected + 1) of \(versions.count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                if selectedIndex < versions.count - 1 { selectedIndex += 1 }
            case .decrement:
                if selectedIndex > 0 { selectedIndex -= 1 }
            @unknown default:
                break
            }
        }
    }
}

// MARK: - Side-by-Side Diff Pane

private struct ComparisonTarget {
    let id: String
    let fileName: String
    let fileExtension: String
    let contentType: UTType
    let isFolder: Bool
    let canEditText: Bool
    let leftTitle: String
    let leftVersion: DriveVersion?
    let leftReadable: (any DriveReadable)?
    let rightTitle: String
    let rightVersion: DriveVersion?
    let rightReadable: (any DriveReadable)?
}

private struct SideBySideDiffPane: View {
    let model: DriveBrowser
    let target: ComparisonTarget

    private enum ContentState {
        case loading
        case text(DriveSideBySideDiff)
        case binary(leftImage: CGImage?, rightImage: CGImage?)
        case folder
    }

    @State private var state: ContentState = .loading
    @State private var changesOnly = false
    @State private var activeHunkIndex: Int?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var sizeDelta: Int64? {
        guard let left = target.leftVersion?.size, let right = target.rightVersion?.size else { return nil }
        return right - left
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            DriveHairline(.horizontal)

            Group {
                switch state {
                case .loading:
                    ProgressView("Loading comparison…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                case .folder:
                    folderComparisonView

                case .text(let diff):
                    textDiffView(diff)

                case .binary(let leftImage, let rightImage):
                    binaryComparisonView(leftImage: leftImage, rightImage: rightImage)
                }
            }
        }
        .task(id: target.id) {
            activeHunkIndex = nil
            await loadComparison()
        }
    }

    private var paneHeader: some View {
        HStack(spacing: 0) {
            sideHeader(title: target.leftTitle, version: target.leftVersion, delta: nil)
            DriveHairline(.vertical)
            sideHeader(title: target.rightTitle, version: target.rightVersion, delta: sizeDelta)
        }
        .frame(height: 36)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private func sideHeader(title: String, version: DriveVersion?, delta: Int64?) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let version {
                Text(version.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                    .font(DriveTheme.Typography.monoCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Text("Not present")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if let delta {
                DriveStatusPill(
                    DriveByteDelta.format(delta),
                    tint: delta > 0
                        ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                        : (delta < 0 ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : .secondary)
                )
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Text Side-by-Side Diff

    @ViewBuilder
    private func textDiffView(_ diff: DriveSideBySideDiff) -> some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    DriveStatusPill(
                        "+\(diff.insertions.formatted()) added",
                        tint: DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                    )
                    DriveStatusPill(
                        "−\(diff.removals.formatted()) removed",
                        tint: DriveTheme.Diff.removedInk(colorScheme: colorScheme)
                    )
                    Spacer(minLength: 0)
                    Toggle("Changes only", isOn: $changesOnly)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                    if !diff.changedRowIDs.isEmpty {
                        if let activeHunkIndex, activeHunkIndex < diff.changedRowIDs.count {
                            Text("\(activeHunkIndex + 1) of \(diff.changedRowIDs.count)")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        ControlGroup {
                            Button("Previous change", systemImage: "chevron.up") {
                                jump(to: DriveComparisonHelpers.stepHunk(from: activeHunkIndex, count: diff.changedRowIDs.count, backwards: true), in: diff, proxy: proxy)
                            }
                            .keyboardShortcut(.upArrow, modifiers: [.option, .command])
                            .help("Previous change (⌥⌘↑)")
                            Button("Next change", systemImage: "chevron.down") {
                                jump(to: DriveComparisonHelpers.stepHunk(from: activeHunkIndex, count: diff.changedRowIDs.count, backwards: false), in: diff, proxy: proxy)
                            }
                            .keyboardShortcut(.downArrow, modifiers: [.option, .command])
                            .help("Next change (⌥⌘↓)")
                        }
                        .labelStyle(.iconOnly)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                DriveHairline(.horizontal)

                let rows = changesOnly ? diff.rows.filter(\.changed) : diff.rows
                let activeRowID = activeHunkIndex.flatMap { idx in
                    idx < diff.changedRowIDs.count ? diff.changedRowIDs[idx] : nil
                }

                if rows.isEmpty {
                    ContentUnavailableView("No text differences", systemImage: "equal.circle",
                                           description: Text("Both copies contain identical UTF-8 text."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { geo in
                        let halfWidth = max(320, (geo.size.width - 1) / 2)
                        ScrollView([.vertical, .horizontal]) {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(rows) { row in
                                    let isActiveHunk = activeRowID == row.id
                                    HStack(alignment: .top, spacing: 0) {
                                        diffCell(
                                            line: row.leftLine,
                                            text: row.leftText,
                                            marker: row.leftRemoved ? "−" : " ",
                                            kind: row.leftRemoved ? .removed : (row.leftText == nil ? .empty : .unchanged),
                                            isActiveHunk: isActiveHunk
                                        )
                                        .frame(minWidth: halfWidth, maxWidth: halfWidth, maxHeight: .infinity, alignment: .topLeading)

                                        DriveHairline(.vertical)

                                        diffCell(
                                            line: row.rightLine,
                                            text: row.rightText,
                                            marker: row.rightAdded ? "+" : " ",
                                            kind: row.rightAdded ? .added : (row.rightText == nil ? .empty : .unchanged),
                                            isActiveHunk: false
                                        )
                                        .frame(minWidth: halfWidth, maxWidth: halfWidth, maxHeight: .infinity, alignment: .topLeading)
                                    }
                                    .fixedSize(horizontal: false, vertical: true)
                                    .id(row.id)
                                }
                            }
                            .padding(.vertical, 6)
                        }
                        .background(DriveTheme.inputSurface)
                    }
                    .onChange(of: changesOnly) { activeHunkIndex = nil }
                }
            }
        }
    }

    private func jump(to index: Int?, in diff: DriveSideBySideDiff, proxy: ScrollViewProxy) {
        guard let index, index < diff.changedRowIDs.count else { return }
        activeHunkIndex = index
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            proxy.scrollTo(diff.changedRowIDs[index], anchor: .top)
        }
    }

    private enum DiffCellKind {
        case unchanged
        case added
        case removed
        case empty
    }

    private func diffCell(
        line: Int?,
        text: String?,
        marker: String,
        kind: DiffCellKind,
        isActiveHunk: Bool
    ) -> some View {
        let accentInk: Color = switch kind {
        case .added: DriveTheme.Diff.addedInk(colorScheme: colorScheme)
        case .removed: DriveTheme.Diff.removedInk(colorScheme: colorScheme)
        case .unchanged, .empty: .secondary
        }
        let bodyFill: Color = switch kind {
        case .added: DriveTheme.Diff.addedFill(colorScheme: colorScheme, contrast: contrast)
        case .removed: DriveTheme.Diff.removedFill(colorScheme: colorScheme, contrast: contrast)
        case .empty: DriveTheme.Diff.emptySlotFill(colorScheme: colorScheme)
        case .unchanged: .clear
        }
        let gutterFill: Color = switch kind {
        case .added: DriveTheme.Diff.addedGutterFill(colorScheme: colorScheme, contrast: contrast)
        case .removed: DriveTheme.Diff.removedGutterFill(colorScheme: colorScheme, contrast: contrast)
        case .empty: DriveTheme.Diff.emptySlotFill(colorScheme: colorScheme)
        case .unchanged: DriveTheme.Diff.gutterSurface(colorScheme: colorScheme, reduceTransparency: reduceTransparency)
        }

        let displayText: String = {
            guard let text, !text.isEmpty else { return " " }
            return text
        }()

        return HStack(alignment: .top, spacing: 0) {
            Text(line.map(String.init) ?? "")
                .font(DriveTheme.Typography.monoCaption)
                .monospacedDigit()
                .foregroundStyle(kind == .added || kind == .removed ? accentInk : Color(nsColor: .tertiaryLabelColor))
                .frame(width: 40, alignment: .trailing)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxHeight: .infinity, alignment: .topTrailing)
                .background(gutterFill)

            DriveHairline(.vertical)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .font(DriveTheme.Typography.monoCallout.weight(.semibold))
                    .foregroundStyle(kind == .added || kind == .removed ? accentInk : .clear)
                    .frame(width: 12)

                Text(verbatim: displayText)
                    .font(DriveTheme.Typography.monoCallout)
                    .foregroundStyle(text == nil ? .tertiary : .primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(bodyFill)
        .overlay(alignment: .leading) {
            if isActiveHunk {
                Rectangle().fill(DriveTheme.systemAccent).frame(width: 3)
            }
        }
    }

    // MARK: - Binary / Large File Paired Preview Stage

    private func binaryComparisonView(leftImage: CGImage?, rightImage: CGImage?) -> some View {
        HStack(spacing: 0) {
            binaryStage(
                title: target.leftTitle,
                version: target.leftVersion,
                readable: target.leftReadable,
                image: leftImage
            )
            DriveHairline(.vertical)
            binaryStage(
                title: target.rightTitle,
                version: target.rightVersion,
                readable: target.rightReadable,
                image: rightImage
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func binaryStage(title: String, version: DriveVersion?, readable: (any DriveReadable)?, image: CGImage?) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 12)
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 280, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: target.contentType))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 84, height: 84)
                    .opacity(version == nil ? 0.35 : 1.0)
            }

            if let version {
                VStack(spacing: 6) {
                    metadataRow("Size", ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                    metadataRow("Modified", version.date.formatted(date: .abbreviated, time: .shortened))
                    metadataRow("Blocks", "\(version.blocks?.count ?? version.blockCount)")
                    if let first = version.blocks?.first {
                        metadataRow("Digest", String(first.prefix(16)) + "…")
                    }
                }
                .padding(12)
                .frame(maxWidth: 276)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )

                if let readable {
                    Button("Quick Look", systemImage: "eye") {
                        model.quickLookVersion(version, named: target.fileName, from: readable)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                }
            } else {
                Text("No copy on this side")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var folderComparisonView: some View {
        HStack(spacing: 0) {
            folderStage(present: target.leftVersion != nil || target.leftTitle != "Not in Drive", title: target.leftTitle)
            DriveHairline(.vertical)
            folderStage(present: true, title: target.rightTitle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func folderStage(present: Bool, title: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(DriveTheme.folderCyanGradient)
                .frame(width: 72, height: 72)
                .opacity(present ? 1 : 0.35)
            Text(target.fileName)
                .font(.headline)
            Text(present ? "Folder" : "Not present")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func metadataRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(DriveTheme.Typography.monoCaption)
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
    }

    // MARK: - Async Loader

    private func loadComparison() async {
        state = .loading
        if target.isFolder {
            state = .folder
            return
        }

        if target.canEditText {
            do {
                let leftString: String
                if let version = target.leftVersion, let readable = target.leftReadable {
                    let data = try await DriveFiles.read(version, from: readable, maximum: DriveSideBySideDiff.maximumBytes)
                    guard let decoded = String(data: data, encoding: .utf8) else { throw DriveTextChanges.Failure.unavailable }
                    leftString = decoded
                } else {
                    leftString = ""
                }

                let rightString: String
                if let version = target.rightVersion, let readable = target.rightReadable {
                    let data = try await DriveFiles.read(version, from: readable, maximum: DriveSideBySideDiff.maximumBytes)
                    guard let decoded = String(data: data, encoding: .utf8) else { throw DriveTextChanges.Failure.unavailable }
                    rightString = decoded
                } else {
                    rightString = ""
                }

                try Task.checkCancellation()
                let diff = try await Task.detached(priority: .userInitiated) {
                    try DriveSideBySideDiff(left: leftString, right: rightString)
                }.value
                try Task.checkCancellation()
                state = .text(diff)
                return
            } catch is CancellationError {
                return
            } catch {
                // Fall through cleanly to paired binary/metadata preview stage.
            }
        }

        let thumbnails = model.thumbnails
        let fileExtension = target.fileExtension
        let leftVersion = target.leftVersion
        let leftReadable = target.leftReadable
        let rightVersion = target.rightVersion
        let rightReadable = target.rightReadable

        async let leftImage = Self.loadThumbnail(
            version: leftVersion,
            fileExtension: fileExtension,
            from: leftReadable,
            using: thumbnails
        )
        async let rightImage = Self.loadThumbnail(
            version: rightVersion,
            fileExtension: fileExtension,
            from: rightReadable,
            using: thumbnails
        )

        let (resolvedLeft, resolvedRight) = await (leftImage, rightImage)
        guard !Task.isCancelled else { return }
        state = .binary(leftImage: resolvedLeft, rightImage: resolvedRight)
    }

    nonisolated private static func loadThumbnail(
        version: DriveVersion?,
        fileExtension: String,
        from readable: (any DriveReadable)?,
        using thumbnails: DriveThumbnails
    ) async -> CGImage? {
        guard let version, let readable,
              DriveThumbnails.supports(version: version, fileExtension: fileExtension) else {
            return nil
        }
        return try? await thumbnails.image(version: version, fileExtension: fileExtension, from: readable)
    }
}
