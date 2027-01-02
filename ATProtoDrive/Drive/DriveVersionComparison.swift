import SwiftUI
import DriveCore

/// The inspector presents this sheet only for small local text versions.
/// No selection, catalog state, or backup changes when the sheet closes.
struct DriveVersionComparison: View {
    let disk: DiskDriveStorage
    let item: DriveItem
    let previous: DriveVersion
    let current: DriveVersion
    @Environment(\.dismiss) private var dismiss
    @State private var selected: DriveVersion?
    @State private var retry = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var earlier: DriveVersion { selected ?? previous }
    private var choices: [DriveVersion] {
        DriveTextPreview.comparisonHistory(for: item)
    }

    private func label(_ version: DriveVersion) -> String {
        let date = version.date.formatted(date: .abbreviated, time: .shortened)
        guard let index = item.versions.firstIndex(where: { $0.id == version.id }) else { return date }
        return "Version \(index + 1) · \(date)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    DriveIcon(item: item, size: 22)
                    Text(item.name)
                        .font(.title2.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    DriveStatusPill("Read only", systemImage: "lock", tint: .secondary)
                }
                HStack(spacing: 10) {
                    if choices.count > 1 {
                        Picker("Earlier version", selection: Binding(get: { earlier }, set: { selected = $0 })) {
                            ForEach(choices) { version in
                                Text(label(version))
                                    .monospacedDigit()
                                    .tag(version)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    } else {
                        Text(label(earlier))
                            .monospacedDigit()
                    }
                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityLabel("compared with")
                    Text("Current · \(current.date.formatted(date: .abbreviated, time: .shortened))")
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    let delta = current.size - earlier.size
                    DriveStatusPill(
                        DriveByteDelta.format(delta),
                        tint: delta > 0
                            ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                            : (delta < 0 ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : .secondary)
                    )
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            .padding(18)
            .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

            DriveHairline(.horizontal)

            ComparisonBody(disk: disk, previous: earlier, current: current, retry: { retry += 1 })
                .id(earlier)
                .id(current)
                .id(retry)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            DriveHairline(.horizontal)

            HStack(spacing: 12) {
                Label("On My Mac", systemImage: "desktopcomputer")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                DriveKeycapHint("⌥⌘↑↓", label: "Jump changes")
                DriveKeycapHint("Esc", label: "Close")
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        }
        .background(DriveTheme.workspaceCanvas)
        .frame(width: 720, height: 500)
        .onExitCommand { dismiss() }
        .focusedSceneValue(\.driveComparisonPresented, true)
    }
}

private struct ComparisonBody: View {
    let disk: DiskDriveStorage
    let previous: DriveVersion
    let current: DriveVersion
    let retry: () -> Void

    private enum Phase {
        case loading, unavailable, tooComplex, ready(DriveTextChanges)
    }

    @State private var phase = Phase.loading

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView("Comparing versions…")
            case .unavailable:
                ContentUnavailableView {
                    Label("Comparison unavailable", systemImage: "doc.questionmark")
                } description: {
                    Text("Both versions must be available on this Mac as readable UTF-8 text.")
                } actions: {
                    Button("Try Again", action: retry)
                }
            case .tooComplex:
                ContentUnavailableView("Too much text to compare", systemImage: "text.alignleft",
                                       description: Text("Try another version or save copies from Version History."))
            case .ready(let changes) where changes.changedBlocks.isEmpty:
                ContentUnavailableView("No text changes", systemImage: "equal.circle",
                                       description: Text("Both versions contain the same text and line endings."))
            case .ready(let changes):
                ComparisonRows(changes: changes)
            }
        }
        .task {
            do {
                let result = try await DriveTextChanges.load(disk: disk, previous: previous, current: current)
                try Task.checkCancellation()
                phase = .ready(result)
            } catch DriveTextChanges.Failure.tooComplex {
                if !Task.isCancelled { phase = .tooComplex }
            } catch {
                if !Task.isCancelled { phase = .unavailable }
            }
        }
    }
}

private struct ComparisonRows: View {
    let changes: DriveTextChanges
    @State private var showWhitespace: Bool
    @State private var changesOnly = false
    @State private var active: Int?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(changes: DriveTextChanges) {
        self.changes = changes
        _showWhitespace = State(initialValue: changes.whitespaceOnly || changes.hasSpacingEdits)
    }

    private func activeHunkRowIDs() -> Set<Int> {
        guard let active, active < changes.changedBlocks.count else { return [] }
        let startID = changes.changedBlocks[active]
        var ids = Set<Int>()
        for row in changes.rows where row.id >= startID {
            guard row.changed else { break }
            ids.insert(row.id)
        }
        return ids
    }

    var body: some View {
        ScrollViewReader { proxy in
            let highlightedIDs = activeHunkRowIDs()
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    DriveStatusPill(
                        "+\(changes.insertions.formatted()) added",
                        tint: DriveTheme.Diff.addedInk(colorScheme: colorScheme)
                    )
                    DriveStatusPill(
                        "−\(changes.removals.formatted()) removed",
                        tint: DriveTheme.Diff.removedInk(colorScheme: colorScheme)
                    )
                    Spacer()
                    Toggle("Changes only", isOn: $changesOnly)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                    Toggle("Show spaces", isOn: $showWhitespace)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .font(.caption)
                        .help("Show spaces (·), tabs (→), nonbreaking spaces (⍽) and line endings")
                    if !changes.changedBlocks.isEmpty {
                        if let active {
                            Text("\(active + 1) of \(changes.changedBlocks.count)")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Change \(active + 1) of \(changes.changedBlocks.count)")
                        }
                        navigation(proxy)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))

                DriveHairline(.horizontal)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(changesOnly ? changes.rows.filter(\.changed) : changes.rows) { row in
                            ComparisonLine(
                                row: row,
                                showWhitespace: showWhitespace,
                                isActiveHunk: highlightedIDs.contains(row.id)
                            )
                            .id(row.id)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .background(DriveTheme.inputSurface)
                .onChange(of: changesOnly) { active = nil }
            }
        }
    }

    private func jump(to index: Int, with proxy: ScrollViewProxy) {
        active = index
        // A second jump to a single change must still work after scrolling away.
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            proxy.scrollTo(changes.changedBlocks[index], anchor: .top)
        }
    }

    private func navigation(_ proxy: ScrollViewProxy) -> some View {
        let count = changes.changedBlocks.count
        return ControlGroup {
            Button("Previous change", systemImage: "chevron.up") {
                jump(to: ((active ?? 0) + count - 1) % count, with: proxy)
            }
            .keyboardShortcut(.upArrow, modifiers: [.option, .command])
            .help("Previous change (⌥⌘↑)")
            Button("Next change", systemImage: "chevron.down") {
                jump(to: ((active ?? -1) + 1) % count, with: proxy)
            }
            .keyboardShortcut(.downArrow, modifiers: [.option, .command])
            .help("Next change (⌥⌘↓)")
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
        .fixedSize()
    }
}

private struct ComparisonLine: View {
    let row: DriveTextChanges.Row
    let showWhitespace: Bool
    let isActiveHunk: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var accentInk: Color {
        row.added
            ? DriveTheme.Diff.addedInk(colorScheme: colorScheme)
            : (row.removed ? DriveTheme.Diff.removedInk(colorScheme: colorScheme) : .secondary)
    }

    private var rowFill: Color {
        row.added
            ? DriveTheme.Diff.addedFill(colorScheme: colorScheme, contrast: contrast)
            : (row.removed ? DriveTheme.Diff.removedFill(colorScheme: colorScheme, contrast: contrast) : .clear)
    }

    private var gutterFill: Color {
        row.added
            ? DriveTheme.Diff.addedGutterFill(colorScheme: colorScheme, contrast: contrast)
            : (row.removed
                ? DriveTheme.Diff.removedGutterFill(colorScheme: colorScheme, contrast: contrast)
                : DriveTheme.Diff.gutterSurface(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(row.previousLine.map(String.init) ?? "")
                    .frame(width: 34, alignment: .trailing)
                    .monospacedDigit()
                Text(row.currentLine.map(String.init) ?? "")
                    .frame(width: 34, alignment: .trailing)
                    .monospacedDigit()
            }
            .font(DriveTheme.Typography.monoCaption)
            .foregroundStyle(row.changed ? accentInk : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxHeight: .infinity, alignment: .topTrailing)
            .background(gutterFill)

            DriveHairline(.vertical)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(row.added ? "+" : row.removed ? "−" : " ")
                    .font(DriveTheme.Typography.monoBody.weight(.semibold))
                    .foregroundStyle(accentInk)
                    .frame(width: 12)
                Text(verbatim: row.display(showWhitespace: showWhitespace))
                    .font(DriveTheme.Typography.monoBody)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let annotation = row.annotation {
                    Text(verbatim: annotation)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(
                            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                        .help("This line looks the same, but its stored characters changed.")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(rowFill)
        .overlay(alignment: .leading) {
            if isActiveHunk {
                Rectangle().fill(DriveTheme.systemAccent).frame(width: 3)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibleText)
    }

    private var accessibleText: String {
        var content = row.text.isEmpty ? "Blank line" : row.text
        if showWhitespace || row.endingChanged { content += ". \(row.endingName)" }
        if let scalar = row.alternateSpelling { content += ". Unicode \(scalar)" }
        if let line = row.currentLine {
            return row.added ? "Added line \(line). \(content)" : "Line \(line). \(content)"
        }
        return "Removed line \(row.previousLine ?? 0). \(content)"
    }
}
