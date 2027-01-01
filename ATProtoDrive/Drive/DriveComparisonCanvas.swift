import AppKit
import CoreGraphics
import Observation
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

    /// Predicts the sibling filename produced by `DriveReplica.applyResolution(.keepBoth)`
    /// so conflict rows explain in plain English where the local copy will land.
    nonisolated static func conflictedCopyPreviewName(for original: String) -> String {
        let ext = (original as NSString).pathExtension
        let suffix = ext.isEmpty ? "" : "." + ext
        let stem = (original as NSString).deletingPathExtension
        let tag = " (Conflicted Copy)"
        let preserveExtension = stem.prefix(1).utf8.count + tag.utf8.count + suffix.utf8.count <= 255
        let ending = tag + (preserveExtension ? suffix : "")
        var base = preserveExtension ? stem : original
        while !base.isEmpty && base.utf8.count + ending.utf8.count > 255 {
            base.removeLast()
        }
        return (base.isEmpty ? "Conflicted Copy" : base) + ending
    }
}

/// Unified inline desktop comparison surface operating in four modes:
/// Version History, Finder Update Review, Offline Conflict Resolution, and Server Rollback Repair.
struct DriveComparisonCanvas: View {
    let mode: DriveComparisonMode
    let location: String
    @Bindable var model: DriveBrowser
    var onClose: () -> Void

    @State private var session = DriveComparisonSession()

    // Version History state
    @State private var pendingRestore: PendingVersionRestore?
    @FocusState private var scrubberFocused: Bool

    // Hover states
    @State private var hoveredFinderRowID: UUID?
    @State private var hoveredConflictID: UUID?
    @State private var hoveredRollbackID: UUID?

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
            if let problem = model.sheetProblem {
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
        .onAppear {
            session.configureIfNeeded(for: mode)
            if case .versionHistory = mode {
                scrubberFocused = true
            }
        }
        .onChange(of: mode.id) {
            pendingRestore = nil
            session.configure(for: mode)
            if case .versionHistory = mode {
                scrubberFocused = true
            }
        }
        .onDisappear {
            session.reset()
        }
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
        case .finderUpdate:
            var parts = [location]
            if let folderID = model.query.folder, let folder = model.catalog.items[folderID] {
                parts += model.catalog.ancestors(of: folder).map(\.name) + [folder.name]
            }
            if let row = session.activeFinderRow {
                parts.append(row.item.name)
            } else {
                parts.append("Update from Finder")
            }
            return parts
        case .offlineConflicts:
            var parts = [location, "Offline Conflicts"]
            if let record = session.activeConflictRecord {
                parts.append(record.relativePath.isEmpty ? record.displayName : record.relativePath)
            }
            return parts
        case .serverRollback:
            var parts = [location, "Server Repair"]
            if let row = session.activeRollbackRow {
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
            let clamped = session.committedVersionIndex(count: versions.count)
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
            let selectable = session.finderSelectable
            if selectable.isEmpty {
                Button("Done") { onClose() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button("Apply Changes") {
                    model.applyFinderUpdate(plan, selected: session.finderSelected)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(session.finderSelected.isEmpty || model.busy != nil)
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
                    model.resolveOfflineConflicts(session.resolutions)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy != nil)
            }

        case .serverRollback(let plan):
            if plan.comparesFiles {
                Button("Repair Selected from This Mac") {
                    model.repair(selectedIDs: session.rollbackSelected)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.busy != nil || (session.rollbackSelected.isEmpty && !session.rollbackSelectableIDs.isEmpty))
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
            let committedIndex = session.committedVersionIndex(count: versions.count)
            let displayedIndex = session.displayedVersionIndex(count: versions.count)
            let selected = versions[committedIndex]
            let current = item.current ?? selected

            RevisionScrubberBar(
                versions: versions,
                displayedIndex: displayedIndex,
                onScrubChange: { index in
                    session.updateScrubIndex(index, count: versions.count)
                },
                onScrubEnd: { index in
                    session.endScrub(at: index, count: versions.count)
                },
                onCommitIndex: { index in
                    session.commitVersionIndex(index, count: versions.count)
                }
            )
            .focusable()
            .focused($scrubberFocused)
            .onKeyPress(.leftArrow) {
                if session.stepVersion(by: -1, count: versions.count) {
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.rightArrow) {
                if session.stepVersion(by: 1, count: versions.count) {
                    return .handled
                }
                return .ignored
            }
            .onKeyPress(.return) {
                if selected.id != current.id && !model.readOnly && model.busy == nil {
                    requestRestore(selected, number: committedIndex + 1, of: item)
                    return .handled
                }
                return .ignored
            }

            DriveHairline(.horizontal)

            let leftLabel = selected.id == current.id
                ? "Current (v\(committedIndex + 1))"
                : "Revision v\(committedIndex + 1)"
            let rightLabel = "Current (v\(versions.count))"

            SideBySideDiffPane(
                model: model,
                session: session,
                target: DriveComparisonTarget(
                    id: "\(item.id.uuidString)-\(selected.id.uuidString)-\(current.id.uuidString)",
                    fileName: item.name,
                    fileExtension: item.fileExtension,
                    contentType: item.contentType,
                    isFolder: item.isFolder,
                    canEditText: item.canEditText && selected.size <= Int64(DriveSideBySideDiff.maximumBytes) && current.size <= Int64(DriveSideBySideDiff.maximumBytes),
                    leftTitle: leftLabel,
                    leftVersion: selected,
                    leftReadable: model.storage,
                    leftStorageIdentity: .primaryStorage,
                    rightTitle: rightLabel,
                    rightVersion: current,
                    rightReadable: model.storage,
                    rightStorageIdentity: .primaryStorage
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

    @ViewBuilder
    private func finderUpdateBody(_ plan: DriveFinderUpdate) -> some View {
        @Bindable var session = session
        if plan.rows.isEmpty {
            ContentUnavailableView("Up to date", systemImage: "checkmark.circle",
                                   description: Text("All selected Finder items already match this folder."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let visible = session.visibleFinderRows
            let additions = session.finderAdditions
            let selectable = session.finderSelectable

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
                        TextField("Filter by path", text: $session.finderFilter)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                        HStack(spacing: 6) {
                            Button("All") { session.finderSelected = selectable }
                            Button("Only New") { session.finderSelected = additions }
                            Button("None") { session.finderSelected.removeAll() }
                            Spacer()
                            Text("\(session.finderSelected.count) selected")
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
                                finderManifestRow(row)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: session.finderFilter)
                        }
                    }
                }
                .frame(width: 304)
                .disabled(model.busy != nil)

                DriveHairline(.vertical)

                // Right comparison stage
                if let row = session.activeFinderRow {
                    let incomingVersion = row.item.current
                    let existingVersion = row.previous
                    let textEligible = row.item.canEditText &&
                        (existingVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes) &&
                        (incomingVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes)

                    SideBySideDiffPane(
                        model: model,
                        session: session,
                        target: DriveComparisonTarget(
                            id: "finder-\(row.id.uuidString)-\(incomingVersion?.id.uuidString ?? "none")",
                            fileName: row.item.name,
                            fileExtension: row.item.fileExtension,
                            contentType: row.item.contentType,
                            isFolder: row.item.isFolder,
                            canEditText: textEligible,
                            leftTitle: existingVersion == nil ? "Not in Drive" : "Current in Drive",
                            leftVersion: existingVersion,
                            leftReadable: existingVersion == nil ? nil : model.storage,
                            leftStorageIdentity: .primaryStorage,
                            rightTitle: "Incoming from Finder",
                            rightVersion: incomingVersion,
                            rightReadable: incomingVersion == nil ? nil : plan.incomingReadable,
                            rightStorageIdentity: .finderIncoming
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

    private func finderManifestRow(_ row: DriveFinderUpdate.Row) -> some View {
        let path = session.finderPath(for: row.id)
        let isFocused = session.activeFinderRow?.id == row.id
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
                    get: { session.finderSelected.contains(row.id) },
                    set: { value in
                        if value { session.finderSelected.insert(row.id) } else { session.finderSelected.remove(row.id) }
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
            session.activeFinderRowID = row.id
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
                                conflictManifestRow(record)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                }
                .frame(width: 312)
                .disabled(model.busy != nil)

                DriveHairline(.vertical)

                if let record = session.activeConflictRecord {
                    let display = record.displayItem
                    let localSize = record.localVersion?.size ?? 0
                    let remoteSize = record.remoteVersion?.size ?? 0
                    let canDiffText = (display?.canEditText ?? false) &&
                        localSize <= Int64(DriveSideBySideDiff.maximumBytes) &&
                        remoteSize <= Int64(DriveSideBySideDiff.maximumBytes)

                    SideBySideDiffPane(
                        model: model,
                        session: session,
                        target: DriveComparisonTarget(
                            id: "conflict-\(record.id.uuidString)-\(record.localVersion?.id.uuidString ?? "none")-\(record.remoteVersion?.id.uuidString ?? "none")",
                            fileName: display?.name ?? record.displayName,
                            fileExtension: display?.fileExtension ?? "",
                            contentType: display?.contentType ?? .data,
                            isFolder: record.isFolder,
                            canEditText: canDiffText,
                            leftTitle: "Local (This Mac)",
                            leftVersion: record.localVersion,
                            leftReadable: record.localVersion == nil ? nil : model.storage,
                            leftStorageIdentity: .primaryStorage,
                            rightTitle: "Remote (Server)",
                            rightVersion: record.remoteVersion,
                            rightReadable: record.remoteVersion == nil ? nil : model.remoteStorage,
                            rightStorageIdentity: .remoteStorage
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

    private func conflictManifestRow(_ record: DriveConflictItem) -> some View {
        let isFocused = session.activeConflictRecord?.id == record.id
        let isHovered = hoveredConflictID == record.id
        let displayPath = record.relativePath.isEmpty ? record.displayName : record.relativePath
        let choiceBinding = Binding<DriveConflictResolution>(
            get: { session.resolutions[record.id] ?? .keepBoth },
            set: { session.resolutions[record.id] = $0 }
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
            session.activeConflictID = record.id
        }
    }

    // MARK: - Mode 4: Server Rollback Repair

    @ViewBuilder
    private func serverRollbackBody(_ plan: DriveRepair) -> some View {
        @Bindable var session = session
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
            let visible = session.visibleRollbackRows
            let selectable = session.rollbackSelectableIDs
            let missingIDs = session.rollbackMissingIDs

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

                        TextField("Filter by filename", text: $session.rollbackFilter)
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)

                        HStack(spacing: 6) {
                            Button("All") { session.rollbackSelected = selectable }
                            if !plan.outdated.isEmpty {
                                Button("Missing Only") { session.rollbackSelected = missingIDs }
                            }
                            Button("None") { session.rollbackSelected.removeAll() }
                            Spacer()
                            Text("\(session.rollbackSelected.count) selected")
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
                                rollbackManifestRow(row)
                                DriveHairline(.horizontal)
                            }
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: session.rollbackFilter)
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

                if let row = session.activeRollbackRow {
                    if row.kind == .lost {
                        ContentUnavailableView {
                            Label("Cannot be recovered", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(DriveTheme.destructiveRed)
                        } description: {
                            Text("Neither the server nor this Mac holds a readable copy of “\(row.item.name)”. If another Mac keeps this drive offline, open Drive there to recover it.")
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let serverItem = session.rollbackServerCatalog?.items[row.item.id]
                        let repairedItem = plan.catalog.items[row.item.id] ?? plan.localCatalog?.items[row.item.id] ?? row.item
                        let serverVersion = serverItem?.current
                        let localVersion = repairedItem.current
                        let textEligible = repairedItem.canEditText &&
                            (serverVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes) &&
                            (localVersion?.size ?? 0) <= Int64(DriveSideBySideDiff.maximumBytes)

                        SideBySideDiffPane(
                            model: model,
                            session: session,
                            target: DriveComparisonTarget(
                                id: "rollback-\(row.id.uuidString)-\(serverVersion?.id.uuidString ?? "none")-\(localVersion?.id.uuidString ?? "none")",
                                fileName: repairedItem.name,
                                fileExtension: repairedItem.fileExtension,
                                contentType: repairedItem.contentType,
                                isFolder: repairedItem.isFolder,
                                canEditText: textEligible,
                                leftTitle: serverVersion == nil ? "Server Copy (Missing)" : "Server Copy",
                                leftVersion: serverVersion,
                                leftReadable: serverVersion == nil ? nil : model.remoteStorage,
                                leftStorageIdentity: .remoteStorage,
                                rightTitle: row.kind == .outdated ? "This Mac (Earlier Version)" : "This Mac (Will Restore)",
                                rightVersion: localVersion,
                                rightReadable: localVersion == nil ? nil : model.storage,
                                rightStorageIdentity: .primaryStorage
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

    private func rollbackManifestRow(_ row: DriveComparisonSession.RollbackRow) -> some View {
        let isFocused = session.activeRollbackRow?.id == row.id
        let isHovered = hoveredRollbackID == row.id
        return HStack(alignment: .top, spacing: 8) {
            if row.kind == .lost {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .frame(width: 16, height: 18)
                    .help("This item cannot be recovered from this Mac")
            } else {
                Toggle(row.item.name, isOn: Binding(
                    get: { session.rollbackSelected.contains(row.id) },
                    set: { checked in
                        if checked { session.rollbackSelected.insert(row.id) } else { session.rollbackSelected.remove(row.id) }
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
            session.activeRollbackID = row.id
        }
    }

    // MARK: - Structural Helpers

    private func inlineBanner(_ message: String, tint: Color, symbol: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(message).font(.callout).textSelection(.enabled)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { model.clearError(for: .sheet) }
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
    let displayedIndex: Int
    let onScrubChange: (Int) -> Void
    let onScrubEnd: (Int) -> Void
    let onCommitIndex: (Int) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private func delta(at index: Int) -> Int64 {
        if index == 0 { return versions[0].size }
        return versions[index].size - versions[index - 1].size
    }

    var body: some View {
        let clampedSelected = min(max(0, displayedIndex), max(0, versions.count - 1))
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
                            onScrubChange(indexForX(value.location.x))
                        }
                        .onEnded { value in
                            onScrubEnd(indexForX(value.location.x))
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
                if clampedSelected < versions.count - 1 { onCommitIndex(clampedSelected + 1) }
            case .decrement:
                if clampedSelected > 0 { onCommitIndex(clampedSelected - 1) }
            @unknown default:
                break
            }
        }
    }
}

// MARK: - Comparison Session, Bounded Caches & Concurrent Loader

/// Identifies the storage source backing one side of a comparison so cached
/// decoded payloads never collide across distinct local, remote, or Finder sources.
enum DriveComparisonStorageIdentity: Hashable, Sendable {
    case primaryStorage
    case remoteStorage
    case finderIncoming
    case custom(String)
}

/// Immutable, `Sendable` description of the two sides currently compared in `SideBySideDiffPane`.
struct DriveComparisonTarget: Sendable {
    let id: String
    let fileName: String
    let fileExtension: String
    let contentType: UTType
    let isFolder: Bool
    let canEditText: Bool
    let leftTitle: String
    let leftVersion: DriveVersion?
    let leftReadable: (any DriveReadable)?
    let leftStorageIdentity: DriveComparisonStorageIdentity
    let rightTitle: String
    let rightVersion: DriveVersion?
    let rightReadable: (any DriveReadable)?
    let rightStorageIdentity: DriveComparisonStorageIdentity
}

/// Deterministic LRU cache for decoded UTF-8 comparison payloads bounded by total UTF-8 byte cost.
struct DriveComparisonTextCache: Sendable {
    struct Key: Hashable, Sendable {
        let versionID: UUID
        let storage: DriveComparisonStorageIdentity
    }

    let maxBytes: Int
    private var entries: [Key: String] = [:]
    private var order: [Key] = []
    private(set) var totalBytes: Int = 0

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    mutating func value(forKey key: Key) -> String? {
        guard let value = entries[key] else { return nil }
        promote(key)
        return value
    }

    mutating func insert(_ value: String, forKey key: Key) {
        let cost = value.utf8.count
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.utf8.count
            removeFromOrder(key)
        }
        guard cost <= maxBytes else { return }
        entries[key] = value
        order.append(key)
        totalBytes += cost
        evictIfNeeded()
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    private mutating func promote(_ key: Key) {
        removeFromOrder(key)
        order.append(key)
    }

    private mutating func removeFromOrder(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
    }

    private mutating func evictIfNeeded() {
        while totalBytes > maxBytes, !order.isEmpty {
            let oldest = order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalBytes -= removed.utf8.count
            }
        }
    }
}

/// Deterministic LRU cache for computed `DriveSideBySideDiff` results bounded by entry count.
struct DriveComparisonDiffCache: Sendable {
    struct Key: Hashable, Sendable {
        let leftVersionID: UUID?
        let leftStorage: DriveComparisonStorageIdentity
        let rightVersionID: UUID?
        let rightStorage: DriveComparisonStorageIdentity

        init(
            leftVersionID: UUID?,
            leftStorage: DriveComparisonStorageIdentity = .primaryStorage,
            rightVersionID: UUID?,
            rightStorage: DriveComparisonStorageIdentity = .primaryStorage
        ) {
            self.leftVersionID = leftVersionID
            self.leftStorage = leftStorage
            self.rightVersionID = rightVersionID
            self.rightStorage = rightStorage
        }
    }

    let maxEntries: Int
    private var entries: [Key: DriveSideBySideDiff] = [:]
    private var order: [Key] = []

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    init(maxEntries: Int = 8) {
        self.maxEntries = max(0, maxEntries)
    }

    mutating func value(forKey key: Key) -> DriveSideBySideDiff? {
        guard let value = entries[key] else { return nil }
        promote(key)
        return value
    }

    mutating func insert(_ diff: DriveSideBySideDiff, forKey key: Key) {
        guard maxEntries > 0 else { return }
        if entries[key] != nil {
            entries[key] = diff
            promote(key)
            return
        }
        entries[key] = diff
        order.append(key)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
    }

    private mutating func promote(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }
}

/// `@MainActor` coordinator owned by `DriveComparisonCanvas` for the active comparison mode.
/// Holds precomputed O(1) manifest projections, throttled revision-scrub state, concurrent
/// dual-side comparison loading, and bounded in-memory caches released on mode change or dismissal.
@MainActor
@Observable
final class DriveComparisonSession {
    typealias TextReader = @Sendable (DriveVersion, any DriveReadable, Int) async throws -> String
    typealias ThumbnailLoader = @Sendable (DriveVersion, String, any DriveReadable) async throws -> CGImage?

    static let defaultScrubDwell: Duration = .milliseconds(150)

    enum RollbackRowKind: String, Sendable {
        case missing
        case outdated
        case lost
    }

    struct RollbackRow: Identifiable, Sendable {
        let item: DriveItem
        let kind: RollbackRowKind
        var id: UUID { item.id }
    }

    enum ContentState {
        case loading
        case text(DriveSideBySideDiff)
        case binary(leftImage: CGImage?, rightImage: CGImage?)
        case folder
    }

    // MARK: - Version History state

    private(set) var selectedVersionIndex: Int = 0
    private(set) var scrubbingVersionIndex: Int?

    // MARK: - Finder Update state & precomputed projections

    var finderSelected: Set<UUID> = []
    var activeFinderRowID: UUID?
    var finderFilter: String = "" {
        didSet {
            guard finderFilter != oldValue else { return }
            recomputeVisibleFinderRows()
        }
    }
    private(set) var finderRows: [DriveFinderUpdate.Row] = []
    private(set) var finderPathByID: [UUID: String] = [:]
    private(set) var finderRowByID: [UUID: DriveFinderUpdate.Row] = [:]
    private(set) var finderAdditions: Set<UUID> = []
    private(set) var finderSelectable: Set<UUID> = []
    private(set) var visibleFinderRows: [DriveFinderUpdate.Row] = []

    // MARK: - Offline Conflict state & precomputed projections

    var resolutions: [UUID: DriveConflictResolution] = [:]
    var activeConflictID: UUID?
    private(set) var conflictItems: [DriveConflictItem] = []
    private(set) var conflictByID: [UUID: DriveConflictItem] = [:]

    // MARK: - Server Rollback Repair state & precomputed projections

    var rollbackSelected: Set<UUID> = []
    var activeRollbackID: UUID?
    var rollbackFilter: String = "" {
        didSet {
            guard rollbackFilter != oldValue else { return }
            recomputeVisibleRollbackRows()
        }
    }
    private(set) var allRollbackRows: [RollbackRow] = []
    private(set) var rollbackRowByID: [UUID: RollbackRow] = [:]
    private(set) var rollbackSelectableIDs: Set<UUID> = []
    private(set) var rollbackMissingIDs: Set<UUID> = []
    private(set) var visibleRollbackRows: [RollbackRow] = []
    private(set) var rollbackServerCatalog: DriveCatalog?

    // MARK: - Comparison stage state

    private(set) var contentState: ContentState = .loading
    private(set) var isLoadingComparison: Bool = false
    private(set) var loadedTargetID: String?

    var isInitialLoading: Bool {
        if case .loading = contentState { return true }
        return false
    }

    // MARK: - Private coordination & bounded caches

    @ObservationIgnored private var configuredModeID: String?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var scrubDwellTask: Task<Void, Never>?
    @ObservationIgnored private var textCache: DriveComparisonTextCache
    @ObservationIgnored private var diffCache: DriveComparisonDiffCache
    @ObservationIgnored private let textReader: TextReader
    @ObservationIgnored private let injectedThumbnailLoader: ThumbnailLoader?
    @ObservationIgnored private let scrubDwellDuration: Duration

    init(
        maxTextCacheBytes: Int = 16 * 1024 * 1024,
        maxDiffCacheEntries: Int = 8,
        scrubDwellDuration: Duration = DriveComparisonSession.defaultScrubDwell,
        textReader: @escaping TextReader = DriveComparisonSession.defaultReadUTF8Text,
        thumbnailLoader: ThumbnailLoader? = nil
    ) {
        self.textCache = DriveComparisonTextCache(maxBytes: maxTextCacheBytes)
        self.diffCache = DriveComparisonDiffCache(maxEntries: maxDiffCacheEntries)
        self.scrubDwellDuration = scrubDwellDuration
        self.textReader = textReader
        self.injectedThumbnailLoader = thumbnailLoader
    }

    func configureIfNeeded(for mode: DriveComparisonMode) {
        guard configuredModeID != mode.id else { return }
        configure(for: mode)
    }

    func configure(for mode: DriveComparisonMode) {
        reset()
        configuredModeID = mode.id

        switch mode {
        case .versionHistory(let item):
            let count = item.versions.count
            selectedVersionIndex = count >= 2 ? count - 2 : max(0, count - 1)
            scrubbingVersionIndex = nil

        case .finderUpdate(let plan):
            var paths = [UUID: String](minimumCapacity: plan.rows.count)
            var byID = [UUID: DriveFinderUpdate.Row](minimumCapacity: plan.rows.count)
            var additions = Set<UUID>()
            var selectable = Set<UUID>()
            for row in plan.rows {
                paths[row.id] = plan.path(of: row)
                byID[row.id] = row
                if row.action == .add { additions.insert(row.id) }
                if row.action != .blocked { selectable.insert(row.id) }
            }
            finderRows = plan.rows
            finderPathByID = paths
            finderRowByID = byID
            finderAdditions = additions
            finderSelectable = selectable
            finderSelected = additions
            finderFilter = ""
            visibleFinderRows = plan.rows
            activeFinderRowID = plan.rows.first(where: { $0.action == .version })?.id ?? plan.rows.first?.id

        case .offlineConflicts(let conflicts):
            var byID = [UUID: DriveConflictItem](minimumCapacity: conflicts.count)
            var defaults = [UUID: DriveConflictResolution](minimumCapacity: conflicts.count)
            for record in conflicts {
                byID[record.id] = record
                defaults[record.id] = .keepBoth
            }
            conflictItems = conflicts
            conflictByID = byID
            resolutions = defaults
            activeConflictID = conflicts.first?.id

        case .serverRollback(let plan):
            let totalCount = plan.missing.count + plan.outdated.count + plan.lost.count
            var rows = [RollbackRow]()
            rows.reserveCapacity(totalCount)
            var byID = [UUID: RollbackRow](minimumCapacity: totalCount)
            var missingIDs = Set<UUID>()
            var selectableIDs = Set<UUID>()
            for item in plan.missing {
                let row = RollbackRow(item: item, kind: .missing)
                rows.append(row)
                byID[row.id] = row
                missingIDs.insert(row.id)
                selectableIDs.insert(row.id)
            }
            for item in plan.outdated {
                let row = RollbackRow(item: item, kind: .outdated)
                rows.append(row)
                byID[row.id] = row
                selectableIDs.insert(row.id)
            }
            for item in plan.lost {
                let row = RollbackRow(item: item, kind: .lost)
                rows.append(row)
                byID[row.id] = row
            }
            allRollbackRows = rows
            rollbackRowByID = byID
            rollbackMissingIDs = missingIDs
            rollbackSelectableIDs = selectableIDs
            rollbackSelected = selectableIDs
            rollbackFilter = ""
            visibleRollbackRows = rows
            activeRollbackID = rows.first?.id
            rollbackServerCatalog = try? plan.server.catalog()
        }
    }

    func reset() {
        loadGeneration &+= 1
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        configuredModeID = nil

        selectedVersionIndex = 0
        scrubbingVersionIndex = nil

        finderSelected.removeAll(keepingCapacity: false)
        activeFinderRowID = nil
        finderFilter = ""
        finderRows.removeAll(keepingCapacity: false)
        finderPathByID.removeAll(keepingCapacity: false)
        finderRowByID.removeAll(keepingCapacity: false)
        finderAdditions.removeAll(keepingCapacity: false)
        finderSelectable.removeAll(keepingCapacity: false)
        visibleFinderRows.removeAll(keepingCapacity: false)

        resolutions.removeAll(keepingCapacity: false)
        activeConflictID = nil
        conflictItems.removeAll(keepingCapacity: false)
        conflictByID.removeAll(keepingCapacity: false)

        rollbackSelected.removeAll(keepingCapacity: false)
        activeRollbackID = nil
        rollbackFilter = ""
        allRollbackRows.removeAll(keepingCapacity: false)
        rollbackRowByID.removeAll(keepingCapacity: false)
        rollbackSelectableIDs.removeAll(keepingCapacity: false)
        rollbackMissingIDs.removeAll(keepingCapacity: false)
        visibleRollbackRows.removeAll(keepingCapacity: false)
        rollbackServerCatalog = nil

        contentState = .loading
        isLoadingComparison = false
        loadedTargetID = nil

        clearCaches()
    }

    func clearCaches() {
        textCache.clear()
        diffCache.clear()
    }

    var cachedTextCount: Int { textCache.count }
    var cachedTextBytes: Int { textCache.totalBytes }
    var cachedDiffCount: Int { diffCache.count }

    func committedVersionIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, selectedVersionIndex), count - 1)
    }

    func displayedVersionIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        let raw = scrubbingVersionIndex ?? selectedVersionIndex
        return min(max(0, raw), count - 1)
    }

    func updateScrubIndex(_ index: Int, count: Int) {
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        let currentDisplay = scrubbingVersionIndex ?? selectedVersionIndex
        if scrubbingVersionIndex == nil || clamped != currentDisplay {
            scrubbingVersionIndex = clamped
            scrubDwellTask?.cancel()
            let dwell = scrubDwellDuration
            scrubDwellTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: dwell)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if self.selectedVersionIndex != clamped {
                    self.selectedVersionIndex = clamped
                }
            }
        }
    }

    func endScrub(at index: Int, count: Int) {
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        scrubbingVersionIndex = nil
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        if selectedVersionIndex != clamped {
            selectedVersionIndex = clamped
        }
    }

    func commitVersionIndex(_ index: Int, count: Int) {
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        scrubbingVersionIndex = nil
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        if selectedVersionIndex != clamped {
            selectedVersionIndex = clamped
        }
    }

    @discardableResult
    func stepVersion(by delta: Int, count: Int) -> Bool {
        guard count > 0 else { return false }
        let current = committedVersionIndex(count: count)
        let next = current + delta
        guard (0..<count).contains(next) else { return false }
        commitVersionIndex(next, count: count)
        return true
    }

    var activeFinderRow: DriveFinderUpdate.Row? {
        if let activeFinderRowID, let found = finderRowByID[activeFinderRowID] {
            return found
        }
        return finderRows.first
    }

    func finderPath(for rowID: UUID) -> String {
        finderPathByID[rowID] ?? ""
    }

    var activeConflictRecord: DriveConflictItem? {
        if let activeConflictID, let found = conflictByID[activeConflictID] {
            return found
        }
        return conflictItems.first
    }

    var activeRollbackRow: RollbackRow? {
        if let activeRollbackID, let found = rollbackRowByID[activeRollbackID] {
            return found
        }
        return allRollbackRows.first
    }

    private func recomputeVisibleFinderRows() {
        let term = finderFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty {
            visibleFinderRows = finderRows
        } else {
            visibleFinderRows = finderRows.filter { row in
                (finderPathByID[row.id] ?? row.item.name).localizedCaseInsensitiveContains(term)
            }
        }
    }

    private func recomputeVisibleRollbackRows() {
        let term = rollbackFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty {
            visibleRollbackRows = allRollbackRows
        } else {
            visibleRollbackRows = allRollbackRows.filter { $0.item.name.localizedStandardContains(term) }
        }
    }

    func loadComparison(for target: DriveComparisonTarget, thumbnails: DriveThumbnails? = nil) async {
        loadGeneration &+= 1
        let generation = loadGeneration

        if target.isFolder {
            contentState = .folder
            isLoadingComparison = false
            loadedTargetID = target.id
            return
        }

        if target.canEditText {
            let diffKey = DriveComparisonDiffCache.Key(
                leftVersionID: target.leftVersion?.id,
                leftStorage: target.leftStorageIdentity,
                rightVersionID: target.rightVersion?.id,
                rightStorage: target.rightStorageIdentity
            )

            if let cachedDiff = diffCache.value(forKey: diffKey) {
                contentState = .text(cachedDiff)
                isLoadingComparison = false
                loadedTargetID = target.id
                return
            }

            isLoadingComparison = true

            do {
                let leftKey = target.leftVersion.map {
                    DriveComparisonTextCache.Key(versionID: $0.id, storage: target.leftStorageIdentity)
                }
                let rightKey = target.rightVersion.map {
                    DriveComparisonTextCache.Key(versionID: $0.id, storage: target.rightStorageIdentity)
                }
                let cachedLeft = leftKey.flatMap { textCache.value(forKey: $0) }
                let cachedRight = rightKey.flatMap { textCache.value(forKey: $0) }
                let reader = textReader

                let leftString: String
                let rightString: String

                if let leftKey, leftKey == rightKey, cachedLeft == nil,
                   let version = target.leftVersion, let readable = target.leftReadable {
                    let decoded = try await Self.resolveTextSide(
                        cached: nil,
                        version: version,
                        readable: readable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    leftString = decoded
                    rightString = decoded
                } else {
                    async let leftFetch = Self.resolveTextSide(
                        cached: cachedLeft,
                        version: target.leftVersion,
                        readable: target.leftReadable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    async let rightFetch = Self.resolveTextSide(
                        cached: cachedRight,
                        version: target.rightVersion,
                        readable: target.rightReadable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    (leftString, rightString) = try await (leftFetch, rightFetch)
                }

                try Task.checkCancellation()
                guard generation == loadGeneration else { return }

                if let leftKey, cachedLeft == nil, target.leftReadable != nil {
                    textCache.insert(leftString, forKey: leftKey)
                }
                if let rightKey, cachedRight == nil, target.rightReadable != nil, rightKey != leftKey {
                    textCache.insert(rightString, forKey: rightKey)
                }

                let diff = try await Self.computeDiff(left: leftString, right: rightString)
                try Task.checkCancellation()
                guard generation == loadGeneration else { return }

                diffCache.insert(diff, forKey: diffKey)
                contentState = .text(diff)
                isLoadingComparison = false
                loadedTargetID = target.id
                return
            } catch is CancellationError {
                if generation == loadGeneration {
                    isLoadingComparison = false
                }
                return
            } catch {
                guard !Task.isCancelled, generation == loadGeneration else { return }
            }
        } else {
            isLoadingComparison = true
        }

        let activeThumbnailLoader: ThumbnailLoader?
        if let injectedThumbnailLoader {
            activeThumbnailLoader = injectedThumbnailLoader
        } else if let thumbnails {
            activeThumbnailLoader = { version, fileExtension, readable in
                try await thumbnails.image(version: version, fileExtension: fileExtension, from: readable)
            }
        } else {
            activeThumbnailLoader = nil
        }

        async let leftImageTask = Self.resolveThumbnailSide(
            version: target.leftVersion,
            fileExtension: target.fileExtension,
            readable: target.leftReadable,
            loader: activeThumbnailLoader
        )
        async let rightImageTask = Self.resolveThumbnailSide(
            version: target.rightVersion,
            fileExtension: target.fileExtension,
            readable: target.rightReadable,
            loader: activeThumbnailLoader
        )
        let (leftImage, rightImage) = await (leftImageTask, rightImageTask)

        guard !Task.isCancelled, generation == loadGeneration else { return }
        contentState = .binary(leftImage: leftImage, rightImage: rightImage)
        isLoadingComparison = false
        loadedTargetID = target.id
    }

    nonisolated static func defaultReadUTF8Text(
        _ version: DriveVersion,
        _ readable: any DriveReadable,
        _ maximumBytes: Int
    ) async throws -> String {
        let data = try await DriveFiles.read(version, from: readable, maximum: maximumBytes)
        try Task.checkCancellation()
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw DriveTextChanges.Failure.unavailable
        }
        return decoded
    }

    nonisolated private static func resolveTextSide(
        cached: String?,
        version: DriveVersion?,
        readable: (any DriveReadable)?,
        maximumBytes: Int,
        reader: TextReader
    ) async throws -> String {
        if let cached { return cached }
        guard let version, let readable else { return "" }
        return try await reader(version, readable, maximumBytes)
    }

    nonisolated private static func computeDiff(left: String, right: String) async throws -> DriveSideBySideDiff {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try DriveSideBySideDiff(left: left, right: right)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated private static func resolveThumbnailSide(
        version: DriveVersion?,
        fileExtension: String,
        readable: (any DriveReadable)?,
        loader: ThumbnailLoader?
    ) async -> CGImage? {
        guard let version, let readable, let loader,
              DriveThumbnails.supports(version: version, fileExtension: fileExtension) else {
            return nil
        }
        return try? await loader(version, fileExtension, readable)
    }
}

// MARK: - Side-by-Side Diff Pane

private struct SideBySideDiffPane: View {
    let model: DriveBrowser
    let session: DriveComparisonSession
    let target: DriveComparisonTarget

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
                switch session.contentState {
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
            .overlay(alignment: .topTrailing) {
                if session.isLoadingComparison && !session.isInitialLoading {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Updating…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                        in: Capsule()
                    )
                    .overlay(Capsule().strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1))
                    .padding(10)
                }
            }
        }
        .task(id: target.id) {
            activeHunkIndex = nil
            await session.loadComparison(for: target, thumbnails: model.thumbnails)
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

                let rows = changesOnly ? diff.changedRows : diff.rows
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

                if let readable, target.fileExtension != DriveArchive.fileExtension {
                    Button("Quick Look", systemImage: "eye") {
                        let overrideOrigin: DriveTrustOrigin?
                        if case .offlineConflicts = model.comparison, title == target.rightTitle {
                            overrideOrigin = model.conflictTrustOrigin(isLocal: false)
                        } else {
                            overrideOrigin = nil
                        }
                        model.quickLookVersion(
                            version,
                            named: target.fileName,
                            from: readable,
                            trustOrigin: overrideOrigin
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.hasModalOperation)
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
}
