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
                HStack {
                    Image(systemName: "doc.text").font(.title2).foregroundStyle(.secondary)
                    Text(item.name).font(.title2.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("Read only").font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    if choices.count > 1 {
                        Picker("Earlier version", selection: Binding(get: { earlier }, set: { selected = $0 })) {
                            ForEach(choices) { version in
                                Text(label(version)).tag(version)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    } else {
                        Text(label(earlier))
                    }
                    Image(systemName: "arrow.right").accessibilityLabel("compared with")
                    Text("Current · \(current.date.formatted(date: .abbreviated, time: .shortened))")
                }
                .foregroundStyle(.secondary)
            }
            .padding(18)
            Divider()
            ComparisonBody(disk: disk, previous: earlier, current: current, retry: { retry += 1 })
                .id(earlier)
                .id(current)
                .id(retry)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Label("On My Mac", systemImage: "desktopcomputer")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .frame(width: 680, height: 480)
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

    init(changes: DriveTextChanges) {
        self.changes = changes
        _showWhitespace = State(initialValue: changes.whitespaceOnly || changes.hasSpacingEdits)
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 12) {
                    Label("\(changes.insertions) added", systemImage: "plus.circle.fill")
                        .foregroundStyle(.green)
                    Label("\(changes.removals) removed", systemImage: "minus.circle.fill")
                        .foregroundStyle(.red)
                    Spacer()
                    Toggle("Changes only", isOn: $changesOnly)
                    Toggle("Show spaces", isOn: $showWhitespace)
                        .help("Show spaces (·), tabs (→), nonbreaking spaces (⍽) and line endings")
                    if !changes.changedBlocks.isEmpty {
                        if let active {
                            Text("\(active + 1) of \(changes.changedBlocks.count)")
                                .monospacedDigit().foregroundStyle(.secondary)
                                .accessibilityLabel("Change \(active + 1) of \(changes.changedBlocks.count)")
                        }
                        navigation(proxy)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(changesOnly ? changes.rows.filter(\.changed) : changes.rows) { row in
                            ComparisonLine(row: row, showWhitespace: showWhitespace)
                                .overlay(alignment: .leading) {
                                    if let active, changes.changedBlocks[active] == row.id {
                                        Rectangle().fill(Color.accentColor).frame(width: 3)
                                    }
                                }
                        }
                    }
                    .padding(.vertical, 8)
                }
                .onChange(of: changesOnly) { active = nil }
            }
        }
    }

    private func jump(to index: Int, with proxy: ScrollViewProxy) {
        active = index
        // A second jump to a single change must still work after scrolling away.
        proxy.scrollTo(changes.changedBlocks[index], anchor: .top)
    }

    private func navigation(_ proxy: ScrollViewProxy) -> some View {
        let count = changes.changedBlocks.count
        return ControlGroup {
            Button("Previous change", systemImage: "chevron.up") {
                jump(to: ((active ?? 0) + count - 1) % count, with: proxy)
            }
            .keyboardShortcut(.upArrow, modifiers: [.option, .command])
            .help("Previous change")
            Button("Next change", systemImage: "chevron.down") {
                jump(to: ((active ?? -1) + 1) % count, with: proxy)
            }
            .keyboardShortcut(.downArrow, modifiers: [.option, .command])
            .help("Next change")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
    }
}

private struct ComparisonLine: View {
    let row: DriveTextChanges.Row
    let showWhitespace: Bool

    private var tint: Color { row.added ? .green : (row.removed ? .red : .secondary) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(row.previousLine.map(String.init) ?? "").frame(width: 34, alignment: .trailing)
            Text(row.currentLine.map(String.init) ?? "").frame(width: 34, alignment: .trailing)
            Text(row.added ? "+" : row.removed ? "−" : " ").foregroundStyle(tint).bold()
            Text(verbatim: row.display(showWhitespace: showWhitespace))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let annotation = row.annotation {
                Text(verbatim: annotation)
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
                    .help("This line looks the same, but its stored characters changed.")
            }
        }
        .font(.system(.body, design: .monospaced))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(tint.opacity(row.changed ? 0.10 : 0))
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
