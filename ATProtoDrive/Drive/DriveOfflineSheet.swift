import QuickLook
import SwiftUI

struct DriveOfflineSheet: View {
    @Bindable var model: DriveBrowser
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var removing = false
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var loadingPreviewID: String?
    @State private var previewError: String?

    private var hasPerItemConflicts: Bool { !model.offlineConflicts.isEmpty }
    private var driveLabel: String { model.teamDrive?.displayTitle ?? "My Drive" }

    private var isMountedInFinder: Bool {
        if let finderController, !finderController.isDisabled {
            if let teamURI = model.teamDrive?.spaceURI {
                return finderController.isMounted(forTeamSpaceURI: teamURI)
            }
            if let accountID = model.account?.id {
                return finderController.isMounted(for: accountID)
            }
        }
        return model.isMountedInFinder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.offlineConflict ? "Resolve sync conflicts" : "\(driveLabel) on this Mac",
                  systemImage: model.offlineConflict ? "exclamationmark.icloud" : "internaldrive")
                .font(.title2.bold())
            Text(model.account?.handle ?? "").foregroundStyle(.secondary)
            if let status = model.offlineStatus {
                Text("Last synced \(status.lastSync.formatted())")
                    .foregroundStyle(.secondary)
                if hasPerItemConflicts {
                    perItemConflictsView
                } else if model.catalogLevelOfflineConflict {
                    Text("The server and this Mac have incompatible changes. Sync has paused to keep both copies intact.")
                    Text("Save this Mac’s entire offline library to a new folder in On My Mac, then refresh \(driveLabel) from the server. You can compare files and copy back the edits you want.")
                    HStack {
                        cancel
                        Spacer()
                        Button("Preserve Library in On My Mac") { model.sync(preserve: true) }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    if status.pending {
                        Text("Your changes are saved on this Mac. Sync to make them available on other devices.")
                    } else {
                        Text("All changes on this Mac were synced. Refresh to check for changes from other devices.")
                    }
                    Text("Checking the offline copy verifies file contents and downloads missing or damaged parts when available.")
                        .foregroundStyle(.secondary)
                    Button("Check and Repair Offline Files") { model.verifyOfflineFiles() }
                    if isMountedInFinder {
                        Text("Finder uses this same local replica for \(driveLabel). Removing the offline copy will unmount it from Finder first.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Button(
                        isMountedInFinder ? "Unmount from Finder and Move to Trash…" : "Move Offline Copy to Finder Trash…",
                        role: .destructive
                    ) { removing = true }
                        .disabled(status.pending || model.busy != nil)
                        .confirmationDialog(
                            isMountedInFinder ? "Unmount from Finder and remove offline copy?" : "Remove this offline copy?",
                            isPresented: $removing
                        ) {
                            if isMountedInFinder {
                                Button("Unmount from Finder and Move to Trash", role: .destructive) {
                                    model.stopKeepingOffline(unmountFromFinder: true)
                                }
                            } else {
                                Button("Move to Finder Trash", role: .destructive) {
                                    model.stopKeepingOffline()
                                }
                            }
                        } message: {
                            if isMountedInFinder {
                                Text("Finder uses the same local replica for \(driveLabel). ATProtoDrive will unmount it from Finder first, then move the offline copy to Finder Trash. Your files will stay on the server.")
                            } else {
                                Text("The files in your personal Space will stay on the server. You’ll need a connection to open \(driveLabel).")
                            }
                        }
                    HStack {
                        cancel
                        Spacer()
                        Button("Sync Now") { model.sync() }.buttonStyle(.borderedProminent)
                    }
                }
            } else {
                Text("Keep all \(model.catalog.items.count) items, previous versions and Trash in this app so you can open and edit them offline.")
                Text("Drive syncs this account’s changes when you edit, open or refresh My Drive. On My Mac stays separate.")
                Text(model.isEncrypted
                     ? "Everything synced to your personal Space stays end-to-end encrypted with Labyrinth. Locking My Drive on this Mac permanently removes the local offline copy and cached previews from this Mac while keeping your encrypted files on the server."
                     : "The local copy is unencrypted and stays on this Mac after sign-out. Remove it here before signing out if you don’t want to keep it.")
                    .foregroundStyle(.secondary)
                HStack {
                    cancel
                    Spacer()
                    Button("Keep My Drive Offline") { model.sync(enable: true) }.buttonStyle(.borderedProminent)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: hasPerItemConflicts ? 620 : 455)
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if old != nil && new == nil { cleanUpPreview() }
        }
        .onDisappear { cleanUpPreview() }
    }

    @ViewBuilder
    private var perItemConflictsView: some View {
        let conflicts = model.offlineConflicts
        Text(conflicts.count == 1
             ? "1 item has conflicting changes on this Mac and the server. Unaffected files continue syncing normally."
             : "\(conflicts.count) items have conflicting changes on this Mac and the server. Unaffected files continue syncing normally.")

        if conflicts.count > 1 {
            HStack(spacing: 8) {
                Text("Resolve all:")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Keep This Mac") { model.resolveAllConflicts(.keepLocal) }
                    .controlSize(.small)
                Button("Keep Server") { model.resolveAllConflicts(.keepRemote) }
                    .controlSize(.small)
                Button("Keep Both") { model.resolveAllConflicts(.keepBoth) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
            .disabled(model.busy != nil)
        }

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(conflicts) { conflict in
                    conflictRow(conflict)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxHeight: 340)

        if let previewError {
            Text(previewError)
                .font(.callout)
                .foregroundStyle(.red)
        }
        if let problem = model.problem {
            Text(problem)
                .font(.callout)
                .foregroundStyle(.red)
        }
        if let busy = model.busy {
            ProgressView(busy)
                .controlSize(.small)
        }

        HStack {
            cancel
                .disabled(model.busy != nil)
            Spacer()
            Button("Preserve Library in On My Mac") { model.sync(preserve: true) }
                .disabled(model.busy != nil)
            Button("Compare Side by Side…") { model.openOfflineConflicts() }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
        }
    }

    private func conflictRow(_ conflict: DriveConflictItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if conflict.isFolder {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.cyan.gradient)
                } else {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                }
                Text(conflict.displayName)
                    .font(.headline)
                    .lineLimit(1)
                if conflict.relativePath != conflict.displayName && !conflict.relativePath.isEmpty {
                    Text(conflict.relativePath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }

            Text(conflict.reason.label)
                .font(.caption)
                .foregroundStyle(.orange)

            HStack(alignment: .top, spacing: 12) {
                versionSummary(
                    title: "This Mac",
                    item: conflict.localItem,
                    modified: conflict.localModified,
                    size: conflict.localSize,
                    isLocal: true,
                    conflictID: conflict.id
                )
                Divider()
                versionSummary(
                    title: "Server",
                    item: conflict.remoteItem,
                    modified: conflict.remoteModified,
                    size: conflict.remoteSize,
                    isLocal: false,
                    conflictID: conflict.id
                )
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Keep This Mac") {
                    model.resolveConflict(conflict, resolution: .keepLocal)
                }
                .controlSize(.small)
                Button("Keep Server") {
                    model.resolveConflict(conflict, resolution: .keepRemote)
                }
                .controlSize(.small)
                Button("Keep Both") {
                    model.resolveConflict(conflict, resolution: .keepBoth)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            .disabled(model.busy != nil)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func versionSummary(
        title: String,
        item: DriveItem?,
        modified: Date?,
        size: Int64?,
        isLocal: Bool,
        conflictID: UUID
    ) -> some View {
        let previewKey = "\(conflictID.uuidString)-\(isLocal ? "local" : "remote")"
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            if let item {
                if item.trashedAt != nil {
                    Text("Moved to Trash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let size {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption)
                        .monospacedDigit()
                } else if item.isFolder {
                    Text("Folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let modified {
                    Text(modified.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !item.isFolder && item.current != nil {
                    Button {
                        openPreview(for: item, isLocal: isLocal, key: previewKey)
                    } label: {
                        if loadingPreviewID == previewKey {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label("Quick Look", systemImage: "eye")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.link)
                    .disabled(loadingPreviewID != nil || model.busy != nil)
                }
            } else {
                Text("Not present")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openPreview(for item: DriveItem, isLocal: Bool, key: String) {
        previewError = nil
        loadingPreviewID = key
        Task {
            defer { loadingPreviewID = nil }
            do {
                cleanUpPreview()
                let prepared = try await model.prepareConflictPreview(for: item, isLocal: isLocal)
                previewDirectory = prepared.directory
                previewURL = prepared.file
            } catch {
                previewError = DriveBrowser.describe(error)
            }
        }
    }

    private func cleanUpPreview() {
        previewURL = nil
        if let dir = previewDirectory {
            try? FileManager.default.removeItem(at: dir)
            previewDirectory = nil
        }
    }

    private var cancel: some View {
        Button(hasPerItemConflicts ? "Close" : "Cancel") { model.dialog = nil }
            .keyboardShortcut(.cancelAction)
    }
}
