import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let driveArchive = UTType(exportedAs: "blue.catbird.atprotodrive.backup", conformingTo: .data)
}

@MainActor
enum DrivePanels {
    static func directory(_ prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func archive() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "Open Backup"
        panel.allowedContentTypes = [.driveArchive]
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension DriveWorkspace {
    func chooseFiles(replacing id: UUID? = nil, compare: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = id == nil
        panel.allowsMultipleSelection = id == nil
        panel.resolvesAliases = false
        panel.prompt = id == nil ? (model.account == nil ? "Import" : "Upload") : "Add Version"
        if compare {
            panel.prompt = "Compare"
            panel.message = "Select the same files or folders you brought into this folder earlier. You can review changes, including hidden files, before applying them."
        } else if let id, let item = model.catalog.items[id] {
            panel.message = "Choose the new contents of “\(item.name)”. The original version will be kept."
        } else if model.account != nil {
            panel.message = "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading."
        }
        guard panel.runModal() == .OK else { return }
        if compare { model.compareFinderFiles(panel.urls) }
        else { model.importFiles(panel.urls, replacing: id) }
    }

    func saveToFinder() {
        if let url = DrivePanels.directory("Save Here") { model.export(to: url) }
    }

    func open(_ item: DriveItem) {
        guard model.query.section != .trash, model.busy == nil else { return }
        model.selection = [item.id]
        if item.isFolder { navigate(item.id) }
        else if item.fileExtension == DriveArchive.fileExtension { model.dialog = .openBackup(item) }
        else if item.canEditText && !model.readOnly { model.edit(item) }
        else { model.quickLook(item) }
    }

    @ViewBuilder var addActions: some View {
        if model.canAdd {
            Button("New Folder…", systemImage: "folder.badge.plus") { model.dialog = .newFolder }
            Button("New Text Document…", systemImage: "doc.badge.plus") { model.dialog = .document(nil, "") }
            Button(model.account == nil ? "Import…" : "Upload…", systemImage: "arrow.up.doc") { chooseFiles() }
        }
    }

    @ViewBuilder func actions(_ ids: Set<UUID>) -> some View {
        let single = ids.count == 1 ? ids.first.flatMap { model.catalog.items[$0] } : nil
        let starred = ids.allSatisfy { model.catalog.items[$0]?.starred == true }
        if model.query.section == .trash {
            Button("Restore", systemImage: "arrow.uturn.backward") { model.selection = ids; model.trashOrRestore() }
        } else {
            if let single {
                if single.isFolder {
                    Button("Open Folder", systemImage: "folder") { open(single) }
                } else {
                    if single.fileExtension == DriveArchive.fileExtension {
                        Button("Verify or Restore Backup…", systemImage: "lock.open") {
                            model.selection = ids
                            model.dialog = .openBackup(single)
                        }
                    } else {
                        Button("Quick Look", systemImage: "eye") { model.selection = ids; model.quickLook(single) }
                    }
                    if single.canEditText && !model.readOnly {
                        Button("Edit Text…", systemImage: "square.and.pencil") { model.selection = ids; model.edit(single) }
                    }
                    if !model.readOnly {
                        Button("Add Version…", systemImage: "arrow.up.doc") { model.selection = ids; chooseFiles(replacing: single.id) }
                        Button("Version History…", systemImage: "clock.arrow.circlepath") {
                            model.selection = ids
                            model.dialog = .versions(single)
                        }
                    }
                }
            }
            Button("Save to Finder…", systemImage: "square.and.arrow.down") { model.selection = ids; saveToFinder() }
            Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(ids) }
            if model.account != nil {
                Button("Copy to On My Mac", systemImage: "internaldrive") { model.selection = ids; model.copy(to: nil) }
            }
            if !accounts.accounts.isEmpty && (model.account == nil || model.readOnly) {
                Menu("Copy to My Drive", systemImage: "icloud") {
                    ForEach(accounts.accounts) { account in
                        Button(account.handle) { model.selection = ids; model.copy(to: account) }
                    }
                }
            }
            if !model.readOnly && !accounts.accounts.isEmpty {
                Button("Share a Copy…", systemImage: "person.badge.plus") { model.selection = ids; model.dialog = .share }
            }
            Divider()
            Button("Get Info", systemImage: "info.circle") {
                model.selection = ids
                session.isInspectorPresented = true
            }
            if let single {
                if single.parent != model.query.folder || !model.query.term.isEmpty || model.query.section != .files {
                    Button("Show in Folder", systemImage: "folder") { navigate(single.parent, selecting: single.id) }
                }
            }
            if !model.readOnly {
                Button(starred ? "Remove from Starred" : "Add to Starred", systemImage: starred ? "star.slash" : "star") {
                    model.selection = ids
                    model.toggleStars()
                }
                if let single {
                    Button("Rename…", systemImage: "pencil") { model.selection = ids; model.dialog = .rename(single) }
                }
                if model.canAdd {
                    Button("New Folder with Selection…", systemImage: "folder.badge.plus") { model.prepareGroup(ids) }
                }
                Button("Move to…", systemImage: "folder") { model.selection = ids; model.dialog = .move }
                Button("Duplicate", systemImage: "plus.square.on.square") { model.selection = ids; model.duplicate() }
                Divider()
                Button("Move to Trash", systemImage: "trash", role: .destructive) {
                    model.selection = ids
                    model.trashOrRestore()
                }
            }
        }
    }
}

/// Count just the listed files, not nested files or older versions.
struct DriveInspectorSummary {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
    var earlierVersions = 0

    init(_ items: [DriveItem]) {
        for item in items {
            if item.isFolder {
                folders += 1
            } else {
                files += 1
                bytes += item.current?.size ?? 0
                earlierVersions += max(0, item.versions.count - 1)
            }
        }
    }

    var displaySize: String {
        bytes == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct DriveInfoRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

struct DriveInspector: View {
    let model: DriveBrowser
    let title: String
    let openFolder: (DriveItem) -> Void
    let reveal: (DriveItem) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let item = model.selected {
                    DriveItemDetails(model: model, item: item, title: title, openFolder: openFolder, reveal: reveal)
                        .id(item)
                } else {
                    let allVisible = model.selection.isEmpty
                    let items = allVisible ? model.visible : model.visible.filter { model.selection.contains($0.id) }
                    let totals = DriveInspectorSummary(items)
                    HStack(spacing: 10) {
                        Image(systemName: allVisible ? "folder.fill" : "doc.on.doc.fill")
                            .font(.title)
                            .foregroundStyle(.cyan.gradient)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(allVisible ? "In This View" : "Selection").font(.headline)
                            Text(items.count == 1 ? "1 item" : "\(items.count.formatted()) items")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if items.isEmpty {
                        Text("File details will appear here when you select an item.")
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 10) {
                            DriveInfoRow("Files", totals.files.formatted())
                            DriveInfoRow("Folders", totals.folders.formatted())
                            DriveInfoRow("File size", totals.displaySize)
                            if totals.earlierVersions > 0 {
                                DriveInfoRow("Earlier versions", totals.earlierVersions.formatted())
                            }
                        }
                        if totals.folders > 0 || totals.earlierVersions > 0 {
                            Text("Size counts only the files listed here, excluding earlier versions and folder contents.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                        if allVisible {
                            Text("Select a file to see its details and version history.")
                                .foregroundStyle(.secondary)
                            Button("Select All", systemImage: "checkmark.circle") {
                                model.selection = Set(model.visible.map(\.id))
                            }
                        } else {
                            selectionActions
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.busy != nil)
            .padding(16)
        }
        .id(model.selected?.id)
    }

    @ViewBuilder private var selectionActions: some View {
        if model.query.section == .trash {
            if !model.readOnly {
                Button("Restore Selection", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(model.selection) }
                if !model.readOnly {
                    if model.canAdd {
                        Button("New Folder with Selection…", systemImage: "folder.badge.plus") {
                            model.prepareGroup(model.selection)
                        }
                    }
                    Button("Move to…", systemImage: "folder") { model.dialog = .move }
                    Button(model.selectedAreStarred ? "Remove from Starred" : "Add to Starred",
                           systemImage: model.selectedAreStarred ? "star.slash" : "star") { model.toggleStars() }
                }
            }
        }
    }
}

struct DriveItemDetails: View {
    let model: DriveBrowser
    let item: DriveItem
    let title: String
    let openFolder: (DriveItem) -> Void
    let reveal: (DriveItem) -> Void
    @State var showingPrevious = false

    private var previous: DriveVersion? {
        guard let version = item.versions.dropLast().last, DriveTextPreview.supports(item, version: version) else { return nil }
        return version
    }

    var body: some View {
        let trash = model.query.section == .trash
        HStack(spacing: 10) {
            DriveIcon(item: item, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name).font(.headline).textSelection(.enabled)
                    .lineLimit(3).truncationMode(.middle).help(item.name)
                Text(item.typeLabel).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if !model.readOnly && !trash {
                Button {
                    model.toggleStars()
                } label: {
                    Image(systemName: item.starred ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(item.starred ? Color.yellow : Color.secondary)
                        .frame(width: 24, height: 28)
                }
                .buttonStyle(.plain)
                .help(item.starred ? "Remove from Starred" : "Add to Starred")
                .accessibilityLabel(item.starred ? "Remove from Starred" : "Add to Starred")
            }
        }
        if let disk = DriveTextPreview.localSource(for: item, in: model), let current = item.current {
            VStack(spacing: 8) {
                if previous != nil {
                    Picker("Preview version", selection: $showingPrevious) {
                        Text("Current").tag(false)
                        Text("Previous").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                let version = showingPrevious ? previous ?? current : current
                DriveExcerpt(disk: disk, version: version)
                    .id(version)
            }
        } else if !trash && DriveThumbnails.supports(item) && (model.storage is DiskDriveStorage || model.offlineStatus != nil) {
            DriveThumbnail(model: model, item: item, size: 112).frame(maxWidth: .infinity)
        }
        if !trash {
            actions
        } else if !model.readOnly {
            Button("Restore", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
        }
        Divider()
        VStack(spacing: 10) {
            if item.isFolder {
                let children = model.catalog.items.values.filter { $0.parent == item.id && $0.trashedAt == nil }
                let summary = DriveInspectorSummary(children)
                DriveInfoRow("Files", summary.files.formatted())
                DriveInfoRow("Folders", summary.folders.formatted())
            } else {
                DriveInfoRow("Current size", item.displaySize)
                DriveInfoRow("Versions", item.versions.count.formatted())
            }
            DriveInfoRow("Created", item.created.formatted(date: .abbreviated, time: .omitted))
            DriveInfoRow("Modified", item.modified.formatted(date: .abbreviated, time: .omitted))
        }
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            Text("Location").foregroundStyle(.secondary)
            Text(([title] + model.catalog.ancestors(of: item).map(\.name)).joined(separator: "  ›  "))
                .textSelection(.enabled)
            if !trash && model.query.showsLocation {
                Button("Show in Folder", systemImage: "folder") { reveal(item) }.buttonStyle(.link)
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if item.isFolder {
            Button("Open Folder", systemImage: "folder") { openFolder(item) }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                if item.fileExtension == DriveArchive.fileExtension {
                    Button("Verify or Restore…", systemImage: "lock.open") { model.dialog = .openBackup(item) }
                } else if !showingPrevious {
                    HStack(spacing: 8) {
                        Button("Quick Look", systemImage: "eye") { model.quickLook(item) }
                        if item.canEditText && !model.readOnly {
                            Button("Edit Text…", systemImage: "pencil") { model.edit(item) }
                        }
                    }
                }
                if !model.readOnly {
                    Button("Version History…", systemImage: "clock.arrow.circlepath") { model.dialog = .versions(item) }
                        .buttonStyle(.link)
                        .help("Save an earlier version to Finder or restore it as a new version")
                }
            }
        }
    }
}

private struct DriveExcerpt: View {
    let disk: DiskDriveStorage
    let version: DriveVersion
    @State private var preview: DriveTextPreview?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading {
                ProgressView().controlSize(.small)
            } else if let preview, !preview.text.isEmpty {
                Text(verbatim: preview.text)
                    .font(.callout.monospaced())
                    .lineLimit(6)
                    .textSelection(.enabled)
            } else {
                Text(preview == nil ? "Preview unavailable" : "Empty document")
                    .foregroundStyle(.secondary)
            }
            Text(version.date.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .task {
            let result = await disk.inspectorPreview(version)
            guard !Task.isCancelled else { return }
            preview = result
            loading = false
        }
    }
}
