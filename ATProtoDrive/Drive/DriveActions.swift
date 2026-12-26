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

struct DriveInspector: View {
    @Bindable var model: DriveBrowser
    let title: String
    let reveal: (DriveItem) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let item = model.selected {
                    DriveThumbnail(model: model, item: item, size: 100).id(item.current?.id).frame(maxWidth: .infinity)
                    Text(item.name).font(.title3.bold()).textSelection(.enabled)
                    Text(item.typeLabel).foregroundStyle(.secondary)
                    Divider()
                    if item.isFolder {
                        let children = model.catalog.items.values.filter { $0.parent == item.id && $0.trashedAt == nil }
                        LabeledContent("Items", value: children.count.formatted())
                    } else {
                        LabeledContent("Size", value: item.displaySize)
                        LabeledContent("Versions", value: item.versions.count.formatted())
                    }
                    LabeledContent("Created", value: item.created.formatted(date: .abbreviated, time: .omitted))
                    LabeledContent("Modified", value: item.modified.formatted(date: .abbreviated, time: .omitted))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Location").foregroundStyle(.secondary)
                        Text(([title] + model.catalog.ancestors(of: item).map(\.name)).joined(separator: "  ›  "))
                            .textSelection(.enabled)
                    }
                    Divider()
                    if model.query.section == .trash {
                        Button("Restore", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
                    } else {
                        if model.query.showsLocation {
                            Button("Show in Folder", systemImage: "folder") { reveal(item) }
                        }
                        if !item.isFolder {
                            Button("Quick Look", systemImage: "eye") { model.quickLook(item) }
                            if !model.readOnly {
                                Button("Version History…", systemImage: "clock.arrow.circlepath") { model.dialog = .versions(item) }
                            }
                        }
                        if !model.readOnly {
                            Button(item.starred ? "Remove from Starred" : "Add to Starred", systemImage: item.starred ? "star.slash" : "star") {
                                model.toggleStars()
                            }
                        }
                    }
                } else {
                    let allVisible = model.selection.isEmpty
                    let items = allVisible ? model.visible : model.visible.filter { model.selection.contains($0.id) }
                    let files = items.filter { !$0.isFolder }
                    let folders = items.count - files.count
                    let size = files.reduce(Int64(0)) { $0 + ($1.current?.size ?? 0) }
                    let previous = files.reduce(0) { $0 + max(0, $1.versions.count - 1) }
                    Image(systemName: allVisible ? "folder" : "doc.on.doc")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text(allVisible ? "In This View" : "\(items.count) selected").font(.title3.bold())
                    LabeledContent("Files", value: files.count.formatted())
                    LabeledContent("Folders", value: folders.formatted())
                    LabeledContent("File size", value: size == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    if previous > 0 {
                        LabeledContent("Earlier versions", value: previous.formatted())
                    }
                    if folders > 0 || previous > 0 {
                        Text("Size counts only the files listed here, excluding earlier versions and folder contents.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Divider()
                    if allVisible {
                        Text(items.isEmpty ? "File details will appear here when you select an item." : "Select a file to see its details and version history.")
                            .foregroundStyle(.secondary)
                    } else if model.query.section == .trash {
                        Button("Restore Selection", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
                    } else {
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
            .disabled(model.busy != nil)
            .padding(18)
        }
    }
}
