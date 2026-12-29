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

struct DriveUploadNotice: Equatable, Sendable {
    let message: String
    let systemImage: String

    static func filePickerMessage(isCloud: Bool, isEncrypted: Bool) -> String? {
        guard isCloud else { return nil }
        if isEncrypted {
            return "Files are encrypted before upload. Uploaded folders include hidden files."
        }
        return "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading."
    }

    static func finderUpdateNotice(isCloud: Bool, isEncrypted: Bool) -> DriveUploadNotice? {
        guard isCloud else { return nil }
        if isEncrypted {
            return DriveUploadNotice(
                message: "Files are encrypted before upload. Check hidden files before continuing.",
                systemImage: "lock.shield"
            )
        }
        return DriveUploadNotice(
            message: "Your server can read the files you upload. Check hidden files before continuing.",
            systemImage: "icloud"
        )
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
        } else if let message = DriveUploadNotice.filePickerMessage(isCloud: model.account != nil, isEncrypted: model.isEncrypted) {
            panel.message = message
        }
        guard panel.runModal() == .OK else { return }
        if compare { model.compareFinderFiles(panel.urls) }
        else { model.importFiles(panel.urls, replacing: id) }
    }

    func saveToFinder() {
        if let url = DrivePanels.directory("Save Here") { model.export(to: url) }
    }

    func open(_ item: DriveItem) {
        model.requestRailOpen(item)
    }

    @ViewBuilder var addActions: some View {
        if model.canAdd {
            Button("New Folder…", systemImage: "folder.badge.plus") { model.dialog = .newFolder }
            Button("New Text Document…", systemImage: "doc.badge.plus") { model.requestNewTextDocument() }
            Button(model.account == nil ? "Import…" : "Upload…", systemImage: "arrow.up.doc") { chooseFiles() }
            if model.canPasteFromPasteboard() {
                Divider()
                Button("Paste", systemImage: "doc.on.clipboard") { model.pasteFromPasteboard() }
            }
        }
    }

    @ViewBuilder func actions(_ ids: Set<UUID>) -> some View {
        let single = ids.count == 1 ? ids.first.flatMap { model.catalog.items[$0] } : nil
        let starred = ids.allSatisfy { model.catalog.items[$0]?.starred == true }
        if model.query.section == .trash {
            Button("Restore", systemImage: "arrow.uturn.backward") { model.selection = ids; model.trashOrRestore() }
            if model.canDelete, !ids.isEmpty {
                Divider()
                Button("Delete Permanently…", systemImage: "trash", role: .destructive) {
                    model.selection = ids
                    model.deletion = .items(ids)
                }
            }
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
                        Button("Quick Look", systemImage: "eye") { model.requestQuickLook(single) }
                    }
                    if single.canEditText && !model.readOnly {
                        Button("Edit Text…", systemImage: "square.and.pencil") { model.requestEdit(single) }
                    }
                    if !model.readOnly {
                        Button("Add Version…", systemImage: "arrow.up.doc") { model.selection = ids; chooseFiles(replacing: single.id) }
                        Button("Version History…", systemImage: "clock.arrow.circlepath") {
                            model.selection = ids
                            model.openVersionHistory(single)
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
                if let single, single.isFolder, model.account != nil {
                    if single.isSharedFolder {
                        Button("Manage Shared Folder…", systemImage: "person.2") {
                            model.selection = ids
                            model.dialog = .manageSharedFolder(single)
                        }
                    } else {
                        Button("Share Folder…", systemImage: "folder.badge.person.crop") {
                            model.selection = ids
                            model.dialog = .shareFolder(single)
                        }
                    }
                }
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
                    Button("Rename", systemImage: "pencil") { model.selection = ids; model.beginInlineRename(single, surface: .canvas) }
                }
                if model.canAdd {
                    Button("New Folder with Selection…", systemImage: "folder.badge.plus") { model.prepareGroup(ids) }
                }
                Button("Move to…", systemImage: "folder") { model.selection = ids; model.movePopoverPresented = true }
                Button("Copy", systemImage: "doc.on.doc") { model.selection = ids; model.copySelectionToPasteboard() }
                if model.canAdd && model.canPasteFromPasteboard() {
                    Button("Paste", systemImage: "doc.on.clipboard") { model.pasteFromPasteboard() }
                }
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
