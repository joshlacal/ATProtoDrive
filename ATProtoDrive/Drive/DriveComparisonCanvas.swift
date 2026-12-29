import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Unified inline desktop comparison surface operating in three modes:
/// Version History, Finder Update Review, and Offline Conflict Resolution.
struct DriveComparisonCanvas: View {
    let mode: DriveComparisonMode
    let location: String
    @Bindable var model: DriveBrowser
    var onClose: () -> Void

    // Version History state
    @State private var selectedVersionIndex: Int = 0
    @FocusState private var scrubberFocused: Bool

    // Finder Update state
    @State private var finderSelected: Set<UUID> = []
    @State private var finderFilter = ""
    @State private var activeFinderRowID: UUID?

    // Offline Conflict state
    @State private var resolutions: [UUID: DriveConflictResolution] = [:]
    @State private var activeConflictID: UUID?

    // Server Rollback Repair state
    @State private var rollbackSelected: Set<UUID> = []
    @State private var rollbackFilter = ""
    @State private var activeRollbackID: UUID?
    @State private var rollbackServerCatalog: DriveCatalog?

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
            hairlineHorizontal
            if case .finderUpdate = mode,
               let notice = DriveUploadNotice.finderUpdateNotice(isCloud: model.account != nil, isEncrypted: model.isEncrypted) {
                HStack(spacing: 8) {
                    Image(systemName: notice.systemImage)
                        .foregroundStyle(model.isEncrypted ? Color.green : Color.secondary)
                    Text(notice.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.quaternary.opacity(0.25))
                hairlineHorizontal
            }
            if let problem = model.problem {
                inlineBanner(problem, tint: .red, symbol: "exclamationmark.triangle.fill")
                hairlineHorizontal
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
                .background(.quaternary.opacity(0.4))
                hairlineHorizontal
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
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { seedState() }
        .onChange(of: mode.id) { seedState() }
        .onExitCommand { onClose() }
    }

    private func seedState() {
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
        .background(.quaternary.opacity(0.25))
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
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isActive ? Color.secondary.opacity(0.22) : Color.clear)
                        )
                        .foregroundStyle(isActive ? .primary : (isEnabled ? .secondary : .tertiary))
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled || isActive)
            }
        }
        .padding(3)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 1))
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
                    Label("Save to Finder", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.busy != nil)
                .help("Save this revision to Finder without changing the current version")

                Button("Restore") {
                    restoreSelectedVersion(selectedVersion, of: item)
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
                    selectedVersionIndex -= 1
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.rightArrow) {
                if selectedVersionIndex < versions.count - 1 {
                    selectedVersionIndex += 1
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.return) {
                if selected.id != current.id && !model.readOnly && model.busy == nil {
                    restoreSelectedVersion(selected, of: item)
                    return .handled
                }
                return .ignored
            }

            hairlineHorizontal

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

            hairlineHorizontal

            HStack(spacing: 12) {
                Text("Restoring appends a new current version and preserves all earlier history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Use ← → arrow keys to scrub revisions · Return to restore")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(.quaternary.opacity(0.2))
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
                                .foregroundStyle(.orange)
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
                    .background(.quaternary.opacity(0.25))

                    hairlineHorizontal

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visible) { row in
                                finderManifestRow(row, in: plan)
                                hairlineHorizontal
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

                hairlineVertical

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
        let delta: Int64? = {
            guard let incoming = row.item.current?.size else { return nil }
            if let prev = row.previous?.size { return incoming - prev }
            return incoming
        }()

        return HStack(alignment: .top, spacing: 8) {
            if row.action == .blocked {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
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
                    .foregroundStyle(.cyan.gradient)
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
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(delta > 0 ? Color.green : (delta < 0 ? Color.red : Color.secondary))
                    }
                }

                HStack(spacing: 6) {
                    if row.action == .blocked {
                        Text("File/folder type mismatch")
                            .font(.caption)
                            .foregroundStyle(.orange)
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
        .background(isFocused ? Color.accentColor.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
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
                .foregroundStyle(.green)
        case .version:
            if let previous = row.previous, let file = row.item.current, file.date < previous.date {
                Text("Older copy")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
                    .help("Choosing this file makes the older Finder copy the current version.")
            } else {
                Text("New version")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
        case .blocked:
            Text("Skipped")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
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
                    .foregroundStyle(.orange)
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
                            .foregroundStyle(.orange)
                        Spacer()
                        Text("\(conflicts.count) \(conflicts.count == 1 ? "item" : "items")")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(.quaternary.opacity(0.25))

                    hairlineHorizontal

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(conflicts) { record in
                                conflictManifestRow(record, in: conflicts)
                                hairlineHorizontal
                            }
                        }
                    }
                }
                .frame(width: 312)
                .disabled(model.busy != nil)

                hairlineVertical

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
        let displayPath = record.relativePath.isEmpty ? record.displayName : record.relativePath
        let choiceBinding = Binding<DriveConflictResolution>(
            get: { resolutions[record.id] ?? .keepBoth },
            set: { resolutions[record.id] = $0 }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                if record.isFolder {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.cyan.gradient)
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
                            .foregroundStyle(.orange)
                        if let localSize = record.localVersion?.size, let remoteSize = record.remoteVersion?.size {
                            Text("· \(DriveByteDelta.format(localSize - remoteSize))")
                                .font(.system(.caption, design: .monospaced))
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
        .background(isFocused ? Color.accentColor.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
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
                                .foregroundStyle(.orange)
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

                    hairlineHorizontal

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(visible) { row in
                                rollbackManifestRow(row, in: plan)
                                hairlineHorizontal
                            }
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: rollbackFilter)
                        }
                    }

                    if !plan.lost.isEmpty || !plan.outdated.isEmpty {
                        hairlineHorizontal
                        Text("If another Mac keeps this drive offline, open Drive on that Mac too. It puts back what only it still has.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .frame(width: 312)
                .disabled(model.busy != nil)

                hairlineVertical

                if let row = activeRollbackRow(in: plan) {
                    if row.kind == .lost {
                        ContentUnavailableView {
                            Label("Cannot be recovered", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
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
        return HStack(alignment: .top, spacing: 8) {
            if row.kind == .lost {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(.red)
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
                    .foregroundStyle(.cyan.gradient)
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
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 6) {
                    switch row.kind {
                    case .missing:
                        Text("Will restore from this Mac")
                            .font(.caption)
                            .foregroundStyle(.green)
                    case .outdated:
                        Text("Earlier version available")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    case .lost:
                        Text("Can't be recovered")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isFocused ? Color.accentColor.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            activeRollbackID = row.id
        }
    }

    // MARK: - Structural Helpers

    private var hairlineHorizontal: some View {
        Rectangle()
            .fill(.separator)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    private var hairlineVertical: some View {
        Rectangle()
            .fill(.separator)
            .frame(width: 1)
            .accessibilityHidden(true)
    }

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
        .background(tint.opacity(0.10))
    }
}

// MARK: - Tactile Horizontal Revision Scrubber

private struct RevisionScrubberBar: View {
    let versions: [DriveVersion]
    @Binding var selectedIndex: Int

    private func delta(at index: Int) -> Int64 {
        if index == 0 { return versions[0].size }
        return versions[index].size - versions[index - 1].size
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let count = versions.count
                let horizontalInset: CGFloat = 44
                let usableWidth = max(1, width - horizontalInset * 2)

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
                    // Recessed scrubber track (#2d2d30 in Dark Mode)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.quaternary.opacity(0.65))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator, lineWidth: 1))
                        .frame(height: 24)
                        .position(x: width / 2, y: 34)

                    // Tick marks, floating signed byte deltas, and tabular timestamps
                    ForEach(Array(versions.enumerated()), id: \.element.id) { idx, version in
                        let x = xForIndex(idx)
                        let isSelected = idx == selectedIndex
                        let byteDelta = delta(at: idx)
                        let deltaColor: Color = idx == 0 ? .secondary : (byteDelta > 0 ? .green : (byteDelta < 0 ? .red : .secondary))

                        // Signed delta label floating above track
                        Text(idx == 0 ? ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file) : DriveByteDelta.format(byteDelta))
                            .font(.system(.caption2, design: .monospaced).weight(isSelected ? .semibold : .regular))
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? deltaColor : deltaColor.opacity(0.8))
                            .position(x: x, y: 11)

                        // Tick mark on track
                        Rectangle()
                            .fill(isSelected ? Color.accentColor : Color.secondary.opacity(0.55))
                            .frame(width: isSelected ? 2 : 1, height: isSelected ? 14 : 10)
                            .position(x: x, y: 34)

                        // Tabular timestamp below track
                        Text(idx == count - 1 ? "Current · \(version.date.formatted(date: .omitted, time: .shortened))" : version.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .position(x: x, y: 56)
                    }

                    // System Accent Blue draggable playhead
                    RoundedRectangle(cornerRadius: 3)
                        .fill(DriveTheme.systemAccent)
                        .frame(width: 10, height: 22)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                        )
                        .position(x: xForIndex(selectedIndex), y: 34)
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
            .frame(height: 68)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.18))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Revision timeline scrubber")
        .accessibilityValue("Revision \(selectedIndex + 1) of \(versions.count)")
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

    private var sizeDelta: Int64? {
        guard let left = target.leftVersion?.size, let right = target.rightVersion?.size else { return nil }
        return right - left
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            Rectangle().fill(.separator).frame(height: 1)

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
            await loadComparison()
        }
    }

    private var paneHeader: some View {
        HStack(spacing: 0) {
            sideHeader(title: target.leftTitle, version: target.leftVersion, delta: nil)
            Rectangle().fill(.separator).frame(width: 1)
            sideHeader(title: target.rightTitle, version: target.rightVersion, delta: sizeDelta)
        }
        .frame(height: 36)
        .background(.quaternary.opacity(0.45))
    }

    private func sideHeader(title: String, version: DriveVersion?, delta: Int64?) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.headline)
            Spacer(minLength: 4)
            if let version {
                Text(version.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: version.size, countStyle: .file))
                    .font(.system(.caption, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            } else {
                Text("Not present")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            if let delta {
                Text(DriveByteDelta.format(delta))
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill((delta > 0 ? Color.green : (delta < 0 ? Color.red : Color.secondary)).opacity(0.14))
                    )
                    .foregroundStyle(delta > 0 ? Color.green : (delta < 0 ? Color.red : Color.secondary))
            }
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Text Side-by-Side Diff

    @ViewBuilder
    private func textDiffView(_ diff: DriveSideBySideDiff) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("\(diff.insertions) added", systemImage: "plus.circle.fill")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.green)
                Label("\(diff.removals) removed", systemImage: "minus.circle.fill")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.red)
                Spacer()
                Toggle("Changes only", isOn: $changesOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.2))

            Rectangle().fill(.separator).frame(height: 1)

            let rows = changesOnly ? diff.rows.filter(\.changed) : diff.rows
            if rows.isEmpty {
                ContentUnavailableView("No text differences", systemImage: "equal.circle",
                                       description: Text("Both copies contain identical UTF-8 text."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            HStack(spacing: 0) {
                                diffCell(line: row.leftLine, text: row.leftText, marker: row.leftRemoved ? "−" : " ", tint: row.leftRemoved ? .red : nil)
                                Rectangle().fill(.separator).frame(width: 1)
                                diffCell(line: row.rightLine, text: row.rightText, marker: row.rightAdded ? "+" : " ", tint: row.rightAdded ? .green : nil)
                            }
                        }
                    }
                    .frame(minWidth: 640)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func diffCell(line: Int?, text: String?, marker: String, tint: Color?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.map(String.init) ?? "")
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 36, alignment: .trailing)

            Text(marker)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .foregroundStyle(tint ?? .clear)
                .frame(width: 12)

            Text(verbatim: text ?? "")
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(text == nil ? .tertiary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((tint ?? .clear).opacity(tint == nil ? 0 : 0.11))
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
            Rectangle().fill(.separator).frame(width: 1)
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
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 1))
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
                .frame(maxWidth: 260)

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
            Rectangle().fill(.separator).frame(width: 1)
            folderStage(present: true, title: target.rightTitle)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func folderStage(present: Bool, title: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.cyan.gradient)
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
                .font(.system(.caption, design: .monospaced))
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

        var leftImage: CGImage?
        var rightImage: CGImage?
        if let version = target.leftVersion, let readable = target.leftReadable,
           DriveThumbnails.supports(version: version, fileExtension: target.fileExtension) {
            leftImage = try? await model.thumbnails.image(version: version, fileExtension: target.fileExtension, from: readable)
        }
        if let version = target.rightVersion, let readable = target.rightReadable,
           DriveThumbnails.supports(version: version, fileExtension: target.fileExtension) {
            rightImage = try? await model.thumbnails.image(version: version, fileExtension: target.fileExtension, from: readable)
        }
        guard !Task.isCancelled else { return }
        state = .binary(leftImage: leftImage, rightImage: rightImage)
    }
}
