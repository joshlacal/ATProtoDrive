import AppKit
import SwiftUI
import UniformTypeIdentifiers
import DriveCore

extension UTType {
    static let driveArchive = UTType(exportedAs: "blue.catbird.atprotodrive.backup", conformingTo: .data)
}

@MainActor
enum DrivePanels {
    nonisolated static func uploadPickerMessage(
        hasAccount: Bool,
        isEncrypted: Bool,
        isTeamDrive: Bool
    ) -> String? {
        guard hasAccount else { return nil }
        if isEncrypted || isTeamDrive {
            return "Files are encrypted on this Mac before upload. Uploaded folders include hidden files."
        }
        return "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading."
    }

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

/// Resolves the live `~/Library/CloudStorage/...` URL through `DriveFinderController`
/// so all File Provider URL lookups share one cached, testable seam.
@MainActor
enum DriveFinderURLBridge {
    static func userVisibleURL(
        using finderController: DriveFinderController?,
        domainID: String,
        itemID: UUID?
    ) async -> URL? {
        guard let finderController, !finderController.isDisabled else { return nil }
        return await finderController.userVisibleURL(domainID: domainID, itemID: itemID)
    }
}

extension DriveWorkspace {
    var activeFinderDomainID: String? {
        guard let finderController, !finderController.isDisabled,
              !model.readOnly, !(model.account == nil && model.library.isSample)
        else { return nil }
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.domainID(forTeamSpaceURI: teamURI)
        }
        return finderController.domainID(for: model.account?.id)
    }

    var isMountedInFinder: Bool {
        guard let finderController, !finderController.isDisabled,
              !model.readOnly, !(model.account == nil && model.library.isSample)
        else { return false }
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.isMounted(forTeamSpaceURI: teamURI)
        }
        return finderController.isMounted(for: model.account?.id)
    }

    var isFinderDomainUserEnabled: Bool {
        guard let finderController, !finderController.isDisabled,
              !model.readOnly, !(model.account == nil && model.library.isSample)
        else { return false }
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.isUserEnabled(forTeamSpaceURI: teamURI)
        }
        return finderController.isUserEnabled(for: model.account?.id)
    }

    var currentFinderSyncStatus: DriveDomainSyncStatus? {
        guard let finderController, !finderController.isDisabled, isMountedInFinder else { return nil }
        if let teamURI = model.teamDrive?.spaceURI {
            return finderController.status(forTeamSpaceURI: teamURI)
        }
        return finderController.status(for: model.account?.id)
    }

    var currentFinderIsPaused: Bool {
        guard let finderController, !finderController.isDisabled, model.account != nil else { return false }
        return finderController.isPaused(accountDID: model.account?.id)
    }

    nonisolated static func uploadPanelMessage(isEncrypted: Bool, isTeamDrive: Bool = false) -> String {
        DrivePanels.uploadPickerMessage(hasAccount: true, isEncrypted: isEncrypted, isTeamDrive: isTeamDrive)
            ?? "The server can read these files. Uploaded folders include hidden files. Use Backups to encrypt a folder before uploading."
    }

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
        } else if let message = DrivePanels.uploadPickerMessage(
            hasAccount: model.account != nil,
            isEncrypted: model.isEncrypted,
            isTeamDrive: model.teamDrive != nil
        ) {
            panel.message = message
        }
        guard panel.runModal() == .OK else { return }
        if compare { model.compareFinderFiles(panel.urls) }
        else { model.importFiles(panel.urls, replacing: id) }
    }

    func saveToFinder() {
        if let url = DrivePanels.directory("Save Here") { model.export(to: url) }
    }

    func revealInFinderOrSave(_ ids: Set<UUID> = []) {
        if isMountedInFinder, let finderController, let domainID = activeFinderDomainID {
            let targetID: UUID? = ids.count == 1 ? ids.first : (ids.isEmpty ? model.query.folder : nil)
            Task {
                let revealed = await finderController.revealItemInFinderIfMounted(domainID: domainID, itemID: targetID)
                guard !revealed else { return }
                if !ids.isEmpty {
                    model.selection = ids
                }
                if !model.selection.isEmpty {
                    saveToFinder()
                }
            }
            return
        }
        if !ids.isEmpty {
            model.selection = ids
        }
        guard !model.selection.isEmpty else { return }
        saveToFinder()
    }

    func openWithDefaultApp(_ item: DriveItem) {
        guard !item.isFolder,
              model.query.section != .trash,
              item.fileExtension != DriveArchive.fileExtension,
              !model.hasModalOperation else { return }
        if model.isDisconnectedOfflineMode && !model.isItemLocallyAvailable(item) {
            model.recordError(DriveError.offline.localizedDescription, in: .workspace)
            return
        }

        if isMountedInFinder, isFinderDomainUserEnabled, let domainID = activeFinderDomainID {
            let controller = finderController
            Task {
                if let url = await DriveFinderURLBridge.userVisibleURL(
                    using: controller,
                    domainID: domainID,
                    itemID: item.id
                ) {
                    NSWorkspace.shared.open(url)
                    return
                }
                openReadOnlyCopyInDefaultApp(item)
            }
            return
        }
        openReadOnlyCopyInDefaultApp(item)
    }

    private func openReadOnlyCopyInDefaultApp(_ item: DriveItem) {
        if let version = item.current, version.size > DriveFormat.maximumQuickLookBytes {
            model.problem = "This file is too large to open as a temporary copy. Save it to Finder to open it."
            return
        }
        let snapshot = model.catalog
        let storage = model.storage
        let trustOrigin = model.trustOrigin
        let quarantine = model.quarantineApplier
        let browser = model
        Task {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ATD-open-with-\(UUID().uuidString)", isDirectory: true)
            do {
                let exportedURL: URL = try await Task.detached(priority: .userInitiated) {
                    let subset = try snapshot.projection(of: [item.id])
                    if subset.byteCount > DriveFormat.maximumQuickLookBytes {
                        throw DriveError.previewTooLarge
                    }
                    _ = try subset.validateExpansion(maximumExpandedBytes: DriveFormat.maximumQuickLookBytes)
                    try DiskDriveStorage.makePrivateDirectory(directory)
                    let exported = try await DriveFiles.export(
                        subset,
                        from: storage,
                        to: directory,
                        trustOrigin: trustOrigin,
                        applyQuarantine: quarantine,
                        maximumExpandedBytes: DriveFormat.maximumQuickLookBytes
                    )
                    try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: exported.path)
                    return exported
                }.value
                NSWorkspace.shared.open(exportedURL)
                browser.notice = "Opened a read-only copy of “\(item.name)” in its default app."
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: directory)
                return
            } catch {
                try? FileManager.default.removeItem(at: directory)
                browser.problem = DriveBrowser.describe(error)
            }
        }
    }

    func canonicalDrivePath(for ids: Set<UUID>) -> String {
        if ids.count == 1, let id = ids.first, let item = model.catalog.items[id] {
            let ancestors = model.catalogIndex.ancestors(of: item).map(\.name)
            return ([location] + ancestors + [item.name]).joined(separator: "/")
        }
        if !ids.isEmpty {
            let paths = ids.compactMap { id -> String? in
                guard let item = model.catalog.items[id] else { return nil }
                let ancestors = model.catalogIndex.ancestors(of: item).map(\.name)
                return ([location] + ancestors + [item.name]).joined(separator: "/")
            }.sorted()
            if !paths.isEmpty {
                return paths.joined(separator: "\n")
            }
        }
        if let folderID = model.query.folder, let folder = model.catalog.items[folderID] {
            let ancestors = model.catalogIndex.ancestors(of: folder).map(\.name)
            return ([location] + ancestors + [folder.name]).joined(separator: "/")
        }
        return location
    }

    func copyPath(for ids: Set<UUID>) {
        let fallbackPath = canonicalDrivePath(for: ids)
        if isMountedInFinder, isFinderDomainUserEnabled, let domainID = activeFinderDomainID, ids.count <= 1 {
            let targetID = ids.first ?? model.query.folder
            let browser = model
            let controller = finderController
            Task {
                if let url = await DriveFinderURLBridge.userVisibleURL(
                    using: controller,
                    domainID: domainID,
                    itemID: targetID
                ) {
                    _ = PasteboardHelper.copyString(url.path)
                    browser.notice = "Copied Finder path to clipboard"
                } else {
                    _ = PasteboardHelper.copyString(fallbackPath)
                    browser.notice = "Copied path to clipboard"
                }
            }
            return
        }
        _ = PasteboardHelper.copyString(fallbackPath)
        model.notice = "Copied path to clipboard"
    }

    func deepLinkURL(for ids: Set<UUID>) -> URL? {
        let domainID: String = if let teamURI = model.teamDrive?.spaceURI {
            DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamURI)
        } else if let did = model.account?.id {
            DriveDomainDescriptor.domainRawID(forAccountDID: did)
        } else {
            DriveDomainDescriptor.localDomainRawID
        }
        let singleItem = ids.count == 1 ? ids.first.flatMap { model.catalog.items[$0] } : nil
        let folderID = singleItem?.parent ?? model.query.folder
        let section = model.query.section == .files ? nil : model.query.section.rawValue.lowercased()
        return DriveDeepLink.revealURL(
            domainID: domainID,
            accountDID: model.account?.id,
            teamSpaceURI: model.teamDrive?.spaceURI,
            folderID: folderID,
            itemID: singleItem?.id,
            section: section
        )
    }

    func copyDeepLink(for ids: Set<UUID>) {
        guard let url = deepLinkURL(for: ids) else { return }
        _ = PasteboardHelper.copyString(url.absoluteString)
        model.notice = "Copied ATProtoDrive link"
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
                Button("Paste", systemImage: "doc.on.clipboard") {
                    _ = model.pasteFromPasteboard()
                    refreshPasteboardChangeCount()
                }
            }
        }
        if isMountedInFinder {
            Divider()
            Button("Open Folder in Finder", systemImage: "folder") {
                revealInFinderOrSave([])
            }
        }
    }

    @ViewBuilder func actions(_ ids: Set<UUID>) -> some View {
        let single = ids.count == 1 ? ids.first.flatMap { model.catalog.items[$0] } : nil
        let starred = ids.allSatisfy { model.catalog.items[$0]?.starred == true }
        if model.query.section == .trash {
            if !model.readOnly {
                Button("Restore", systemImage: "arrow.uturn.backward") { model.selection = ids; model.trashOrRestore() }
                if model.canDelete, !ids.isEmpty {
                    Divider()
                    Button("Delete Permanently…", systemImage: "trash", role: .destructive) {
                        model.selection = ids
                        model.deletion = .items(ids)
                    }
                }
            } else {
                Button("Get Info", systemImage: "info.circle") {
                    model.selection = ids
                    session.isInspectorPresented = true
                }
                Button("Copy Path", systemImage: "doc.on.clipboard") {
                    copyPath(for: ids)
                }
            }
        } else {
            let selectionHasUncached = model.selectionContainsUncachedItems(ids)
            if let single {
                if single.isFolder {
                    Button("Open Folder", systemImage: "folder") { open(single) }
                } else {
                    let itemUnavailableOffline = model.isDisconnectedOfflineMode && !model.isItemLocallyAvailable(single)
                    if single.fileExtension == DriveArchive.fileExtension {
                        Button("Verify or Restore Backup…", systemImage: "lock.open") {
                            model.selection = ids
                            model.dialog = .openBackup(single)
                        }
                        .disabled(itemUnavailableOffline)
                    } else {
                        Button("Quick Look", systemImage: "eye") { model.requestQuickLook(single) }
                            .disabled(itemUnavailableOffline)
                        Button("Open With Default App", systemImage: "arrow.up.forward.app") {
                            openWithDefaultApp(single)
                        }
                        .disabled(itemUnavailableOffline)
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
            if isMountedInFinder {
                Button("Reveal in Finder", systemImage: "folder") {
                    revealInFinderOrSave(ids)
                }
            }
            if model.supportsOfflinePinning {
                let offlineState = model.offlineSelectionState(for: ids)
                if offlineState.canKeepOffline || offlineState.canFreeUpSpace {
                    Divider()
                    if offlineState.canKeepOffline {
                        Button("Keep Offline", systemImage: "pin") {
                            model.setOfflinePinned(true, for: ids)
                        }
                        .disabled(model.busy != nil)
                    }
                    if offlineState.canFreeUpSpace {
                        Button("Free Up Space", systemImage: "icloud.and.arrow.down") {
                            model.setOfflinePinned(false, for: ids)
                        }
                        .disabled(model.busy != nil)
                    }
                }
            }
            Button(isMountedInFinder ? "Save Copy to Finder…" : "Save to Finder…", systemImage: "square.and.arrow.down") {
                model.selection = ids
                saveToFinder()
            }
            .disabled(selectionHasUncached)
            Button("Back Up Selection…", systemImage: "lock.doc") { model.backUpSelection(ids) }
                .disabled(selectionHasUncached)
            if model.account != nil || model.isDisconnectedOfflineMode {
                Button("Copy to On My Mac", systemImage: "internaldrive") { model.selection = ids; model.copy(to: nil) }
                    .disabled(selectionHasUncached)
            }
            if !accounts.accounts.isEmpty && (model.account == nil || model.readOnly) {
                Menu("Copy to My Drive", systemImage: "icloud") {
                    ForEach(accounts.accounts) { account in
                        Button(account.handle) { model.selection = ids; model.copy(to: account) }
                    }
                }
                .disabled(selectionHasUncached)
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
            Button("Copy Path", systemImage: "doc.on.clipboard") {
                copyPath(for: ids)
            }
            Button("Copy ATProtoDrive Link", systemImage: "link") {
                copyDeepLink(for: ids)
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
                Button("Copy", systemImage: "doc.on.doc") {
                    model.selection = ids
                    _ = model.copySelectionToPasteboard()
                    refreshPasteboardChangeCount()
                }
                if model.canAdd && model.canPasteFromPasteboard() {
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        _ = model.pasteFromPasteboard()
                        refreshPasteboardChangeCount()
                    }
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
