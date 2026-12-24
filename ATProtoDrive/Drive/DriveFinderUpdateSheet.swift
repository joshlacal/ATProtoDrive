import SwiftUI

struct DriveFinderUpdateSheet: View {
    let plan: DriveFinderUpdate
    @Bindable var model: DriveBrowser
    @State private var selected: Set<UUID>
    @State private var filter = ""
    private let additions: Set<UUID>
    private let selectable: Set<UUID>

    init(plan: DriveFinderUpdate, model: DriveBrowser) {
        self.plan = plan
        self.model = model
        let new = plan.additions
        additions = new
        selectable = plan.selectable
        _selected = State(initialValue: new)
    }

    private var visible: [DriveFinderUpdate.Row] {
        let term = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return plan.rows }
        return plan.rows.filter { plan.path(of: $0).localizedCaseInsensitiveContains(term) }
    }

    private var location: String {
        let base = model.account.map { "My Drive · \($0.handle)" } ?? "On My Mac"
        guard let folder = model.query.folder.flatMap({ model.catalog.items[$0] }) else { return base }
        return ([base] + model.catalog.ancestors(of: folder).map(\.name) + [folder.name]).joined(separator: " / ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath").font(.largeTitle).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Update from Finder").font(.title2.weight(.semibold))
                    Text(location).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(location)
                }
            }
            Text("Drive matches names within each folder. Check the changes you want. Older versions stay available and nothing is deleted.")
                .fixedSize(horizontal: false, vertical: true)
            if model.account != nil {
                Label("Your server can read the files you upload. Check hidden files before continuing.", systemImage: "icloud")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(additions.count) new · \(selectable.count - additions.count) changed · \(plan.unchanged) unchanged")
                    .font(.headline).monospacedDigit()
                Spacer()
                if plan.skipped > 0 {
                    Label("\(plan.skipped) skipped", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).help("A file and a folder have the same name. Conflicting paths and their contents are left alone.")
                }
            }
            if plan.rows.isEmpty {
                ContentUnavailableView("Up to date", systemImage: "checkmark.circle",
                                       description: Text("All selected items already match this folder."))
            } else {
                VStack(spacing: 8) {
                    HStack {
                        TextField("Filter by path", text: $filter).textFieldStyle(.roundedBorder)
                        Button("All") { selected = selectable }
                        Button("Only New") { selected = additions }
                        Button("None") { selected.removeAll() }
                    }
                    List(visible) { row in
                        compareRow(row)
                    }
                    .listStyle(.bordered(alternatesRowBackgrounds: true))
                    .overlay {
                        if visible.isEmpty { ContentUnavailableView.search(text: filter) }
                    }
                }
                .disabled(model.busy != nil)
            }
            if let problem = model.problem {
                Text(problem).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
            if let busy = model.busy {
                if let progress = model.progress, let total = progress.totalBytes, total > 0 {
                    ProgressView(busy, value: Double(progress.bytesCompleted), total: Double(total))
                } else { ProgressView(busy).controlSize(.small) }
            }
            Divider()
            HStack {
                Text("\(selected.count) selected").monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                if model.busy != nil {
                    Button("Cancel Update") { model.cancel() }.keyboardShortcut(.cancelAction)
                } else if selectable.isEmpty {
                    Button("Done") { model.dialog = nil }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                    Button("Apply Changes") { model.applyFinderUpdate(plan, selected: selected) }
                        .keyboardShortcut(.defaultAction).disabled(selected.isEmpty)
                }
            }
        }
        .padding(22)
        .frame(width: 618, height: 526)
        .interactiveDismissDisabled(model.busy != nil)
    }

    private func compareRow(_ row: DriveFinderUpdate.Row) -> some View {
        let path = plan.path(of: row)
        return HStack(spacing: 10) {
            if row.action == .blocked {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            } else {
                Toggle(path, isOn: Binding(get: { selected.contains(row.id) }, set: { value in
                    if value { selected.insert(row.id) } else { selected.remove(row.id) }
                }))
                .labelsHidden().toggleStyle(.checkbox)
            }
            Image(systemName: row.item.isFolder ? "folder.fill" : "doc")
                .foregroundStyle(row.item.isFolder ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(path).lineLimit(1).truncationMode(.middle).help(path)
                if row.action == .blocked {
                    Text("A file and a folder have the same name.").foregroundStyle(.secondary).font(.caption)
                } else if let file = row.item.current {
                    let bytes = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
                    Text("\(bytes) · \(file.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Empty folder").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)
            switch row.action {
            case .add: Text("New").foregroundStyle(.secondary)
            case .version:
                if let previous = row.previous, let file = row.item.current, file.date < previous.date {
                    Text("Older copy").foregroundStyle(.orange).help("Choosing this file makes the older Finder copy the current version.")
                } else {
                    Text("New version").foregroundStyle(.tint)
                }
            case .blocked: Text("Skipped").foregroundStyle(.secondary)
            }
        }.padding(.vertical, 3)
    }
}
