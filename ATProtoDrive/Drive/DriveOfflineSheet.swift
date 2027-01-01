import QuickLook
import SwiftUI
import DriveCore

struct DriveOfflineSheet: View {
    @Bindable var model: DriveBrowser
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var removing = false
    @State private var previewURL: URL?
    @State private var previewDirectory: URL?
    @State private var loadingPreviewID: String?
    @State private var previewError: String?
    @State private var blockedPreviewNotice: DrivePreviewTrustPolicy.PreviewBlockedNotice?
    @State private var blockedPreviewTarget: (item: DriveItem, isLocal: Bool)?

    private var hasPerItemConflicts: Bool { !model.offlineConflicts.isEmpty }

    private var isMountedInFinder: Bool {
        if let finderController, !finderController.isDisabled {
            if let teamURI = model.teamDrive?.spaceURI {
                return finderController.isTeamDriveMountedInFinder(teamURI)
            }
            if let accountID = model.account?.id {
                return finderController.isAccountMountedInFinder(accountID)
            }
        }
        return model.isMountedInFinder
    }

    private var driveTitle: String {
        model.teamDrive?.displayTitle ?? "My Drive"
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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerSection

            if let status = model.offlineStatus {
                if hasPerItemConflicts {
                    perItemConflictsView(status: status)
                } else if model.catalogLevelOfflineConflict {
                    catalogLevelConflictView(status: status)
                } else {
                    syncedStatusView(status: status)
                }
            } else {
                enableOfflineView
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: hasPerItemConflicts ? 650 : 470)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(model.busy != nil)
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if old != nil && new == nil { cleanUpPreview() }
        }
        .onDisappear { cleanUpPreview() }
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .fill((model.offlineConflict ? DriveTheme.conflictAmber : DriveTheme.systemAccent).opacity(0.14))
                    .frame(width: 40, height: 40)
                Image(systemName: model.offlineConflict ? "exclamationmark.icloud.fill" : "internaldrive.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(model.offlineConflict ? DriveTheme.conflictAmber : DriveTheme.systemAccent)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(model.offlineConflict ? "Resolve Sync Conflicts" : "\(driveTitle) on This Mac")
                    .font(.title2.bold())
                HStack(spacing: 6) {
                    if let handle = model.account?.handle, !handle.isEmpty {
                        Text(handle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if let status = model.offlineStatus {
                        if model.account?.handle.isEmpty == false {
                            Text("·")
                                .foregroundStyle(.tertiary)
                        }
                        Text("Last synced \(status.lastSync.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func syncedStatusView(status: DriveReplica.Status) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(
                    status.pending ? "Changes pending upload" : "Up to date on this Mac",
                    systemImage: status.pending ? "arrow.triangle.2.circlepath.circle.fill" : "checkmark.circle.fill"
                )
                .font(.callout.weight(.semibold))
                .foregroundStyle(status.pending ? DriveTheme.conflictAmber : DriveTheme.encryptedGreen)
                Spacer()
                if model.isEncrypted {
                    Label("Labyrinth E2EE", systemImage: "lock.shield.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.indigo)
                }
            }

            Text(
                status.pending
                    ? "Your edits are saved locally on this Mac. Sync now to upload them to your Space and other devices."
                    : "All edits on this Mac match the server. Sync now to check for newer changes from other devices."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )

        VStack(alignment: .leading, spacing: 8) {
            Text("Checking the offline copy verifies file contents and downloads missing or damaged parts when available.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isMountedInFinder {
                Text("Finder uses this same local replica for \(driveTitle). Removing the offline copy will unmount it from Finder first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Check and Repair Offline Files") { model.verifyOfflineFiles() }
                    .disabled(model.busy != nil)
                Button(
                    isMountedInFinder ? "Unmount from Finder and Move to Trash…" : "Move Offline Copy to Finder Trash…",
                    role: .destructive
                ) { removing = true }
                    .disabled(status.pending || model.busy != nil)
                    .help(status.pending ? "Sync pending local changes before removing the offline copy" : "Move this Mac’s offline copy to Finder Trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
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
                    Text("Finder uses the same local replica for \(driveTitle). ATProtoDrive will unmount it from Finder first, then move the offline copy to Finder Trash. Your files will stay on the server.")
                } else {
                    Text("The files in your personal Space will stay on the server. You’ll need a connection to open \(driveTitle).")
                }
            }
        }

        if let busy = model.busy {
            ProgressView(busy).controlSize(.small)
        }

        Divider()

        HStack {
            cancel
                .disabled(model.busy != nil)
            Spacer()
            Button("Sync Now") { model.sync() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy != nil)
        }
    }

    @ViewBuilder
    private func catalogLevelConflictView(status: DriveReplica.Status) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Sync paused to protect both copies", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(DriveTheme.conflictAmber)
            Text("The server and this Mac have incompatible catalog changes. Nothing has been overwritten.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Text("“Preserve Library in On My Mac” saves this Mac’s entire offline library into a new folder inside On My Mac, then refreshes \(driveTitle) from the server so you can compare and copy back any edits you want.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(DriveTheme.conflictAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.30), lineWidth: 1)
        )

        if let busy = model.busy {
            ProgressView(busy).controlSize(.small)
        }

        Divider()

        HStack {
            cancel
                .disabled(model.busy != nil)
            Spacer()
            Button("Preserve Library in On My Mac") { model.sync(preserve: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy != nil)
        }
    }

    @ViewBuilder
    private var enableOfflineView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Keep all \(model.catalog.items.count.formatted()) items, previous versions, and Trash in this app so you can open and edit them offline.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Drive syncs this account’s changes when you edit, open, or refresh \(driveTitle). On My Mac stays separate.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(model.isEncrypted
                 ? "Everything synced to your personal Space stays end-to-end encrypted with Labyrinth. Locking \(driveTitle) on this Mac permanently removes the local offline copy and cached previews while keeping your encrypted files on the server."
                 : "The local copy is unencrypted and stays on this Mac after sign-out. Remove it here before signing out if you don’t want to keep it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )

        Divider()

        HStack {
            cancel
                .disabled(model.busy != nil)
            Spacer()
            Button("Keep \(driveTitle) Offline") { model.sync(enable: true) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.busy != nil)
        }
    }

    @ViewBuilder
    private func perItemConflictsView(status: DriveReplica.Status) -> some View {
        let conflicts = model.offlineConflicts
        Text(conflicts.count == 1
             ? "1 item changed on both this Mac and the server. Unaffected files continue syncing normally."
             : "\(conflicts.count.formatted()) items changed on both this Mac and the server. Unaffected files continue syncing normally.")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)

        // Plain-English explanation of resolution outcomes so users never guess where local copies go.
        VStack(alignment: .leading, spacing: 5) {
            resolutionGuideRow(
                label: "Keep Both Copies",
                detail: "Keeps the server’s version in place and saves this Mac’s copy beside it in the same folder with “(Conflicted Copy)” added to its filename.",
                accent: DriveTheme.systemAccent
            )
            resolutionGuideRow(
                label: "Keep This Mac",
                detail: "Uploads this Mac’s copy as the current version (earlier server versions stay in file history).",
                accent: .secondary
            )
            resolutionGuideRow(
                label: "Keep Server",
                detail: "Replaces this Mac’s unsynced edit with the server’s current version.",
                accent: .secondary
            )
        }
        .padding(10)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )

        if conflicts.count > 1 {
            HStack(spacing: 8) {
                Text("Resolve all \(conflicts.count.formatted()) conflicts:")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Keep This Mac") { model.resolveAllConflicts(.keepLocal) }
                    .controlSize(.small)
                Button("Keep Server") { model.resolveAllConflicts(.keepRemote) }
                    .controlSize(.small)
                Button("Keep Both Copies") { model.resolveAllConflicts(.keepBoth) }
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
        .frame(maxHeight: 330)

        if let blocked = blockedPreviewNotice {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(blocked.title)
                        .font(.callout.weight(.medium))
                    Text(blocked.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let target = blockedPreviewTarget {
                    Button("Save to Finder…") {
                        if let directory = DrivePanels.directory("Save Here") {
                            model.exportConflictItem(target.item, isLocal: target.isLocal, to: directory)
                        }
                    }
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        if let previewError {
            Text(previewError)
                .font(.callout)
                .foregroundStyle(DriveTheme.destructiveRed)
        }
        if let problem = model.sheetProblem {
            Text(problem)
                .font(.callout)
                .foregroundStyle(DriveTheme.destructiveRed)
                .textSelection(.enabled)
        }
        if let busy = model.busy {
            ProgressView(busy)
                .controlSize(.small)
        }

        Divider()

        HStack {
            cancel
                .disabled(model.busy != nil)
            Spacer()
            Button("Preserve Library in On My Mac") { model.sync(preserve: true) }
                .disabled(model.busy != nil)
                .help("Save this Mac’s full offline library to a new folder in On My Mac and reload from the server")
            Button("Compare Side by Side…") { model.openOfflineConflicts() }
                .buttonStyle(.borderedProminent)
                .disabled(model.busy != nil)
        }
    }

    private func resolutionGuideRow(label: String, detail: String, accent: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(accent)
                .frame(width: 112, alignment: .leading)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func conflictRow(_ conflict: DriveConflictItem) -> some View {
        let localIsNewer: Bool = {
            guard let localDate = conflict.localModified, let remoteDate = conflict.remoteModified else { return false }
            return localDate > remoteDate
        }()
        let remoteIsNewer: Bool = {
            guard let localDate = conflict.localModified, let remoteDate = conflict.remoteModified else { return false }
            return remoteDate > localDate
        }()
        let sizeDelta: Int64? = {
            guard let localSize = conflict.localSize, let remoteSize = conflict.remoteSize else { return nil }
            return localSize - remoteSize
        }()
        let copyPreviewName = conflict.localItem.map { Self.conflictedCopyPreviewName(for: $0.name) }

        return VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 8) {
                if conflict.isFolder {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                } else if let displayItem = conflict.displayItem {
                    DriveIcon(item: displayItem, size: 18)
                } else {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(conflict.displayName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if conflict.relativePath != conflict.displayName && !conflict.relativePath.isEmpty {
                        Text(conflict.relativePath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 8)

                Text(conflict.reason.label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DriveTheme.conflictAmber.opacity(0.12), in: Capsule())
            }

            HStack(alignment: .top, spacing: 10) {
                versionSummary(
                    title: "This Mac",
                    icon: "laptopcomputer",
                    item: conflict.localItem,
                    modified: conflict.localModified,
                    size: conflict.localSize,
                    sizeDelta: sizeDelta,
                    isNewer: localIsNewer,
                    isLocal: true,
                    conflictID: conflict.id
                )
                versionSummary(
                    title: "Server",
                    icon: "icloud",
                    item: conflict.remoteItem,
                    modified: conflict.remoteModified,
                    size: conflict.remoteSize,
                    sizeDelta: nil,
                    isNewer: remoteIsNewer,
                    isLocal: false,
                    conflictID: conflict.id
                )
            }

            HStack(spacing: 8) {
                if let copyPreviewName {
                    Text("Keep Both saves local copy as “\(copyPreviewName)”")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help("Saves this Mac’s version alongside the server’s file as “\(copyPreviewName)” in the same folder.")
                }
                Spacer(minLength: 6)
                Button("Keep This Mac") {
                    model.resolveConflict(conflict, resolution: .keepLocal)
                }
                .controlSize(.small)
                .help("Keep this Mac’s copy as the current version")
                Button("Keep Server") {
                    model.resolveConflict(conflict, resolution: .keepRemote)
                }
                .controlSize(.small)
                .help("Keep the server’s version and discard this Mac’s unsynced edit")
                Button("Keep Both Copies") {
                    model.resolveConflict(conflict, resolution: .keepBoth)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .help(copyPreviewName.map { "Keep the server’s copy and save this Mac’s copy as “\($0)”" } ?? "Keep both versions in the same folder")
            }
            .disabled(model.busy != nil)
        }
        .padding(12)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func versionSummary(
        title: String,
        icon: String,
        item: DriveItem?,
        modified: Date?,
        size: Int64?,
        sizeDelta: Int64?,
        isNewer: Bool,
        isLocal: Bool,
        conflictID: UUID
    ) -> some View {
        let previewKey = "\(conflictID.uuidString)-\(isLocal ? "local" : "remote")"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Label(title, systemImage: icon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isNewer {
                    Text("Newer")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(DriveTheme.selectionFill, in: Capsule())
                }
            }
            if let item {
                if item.trashedAt != nil {
                    Text("Moved to Trash")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.conflictAmber)
                } else if let size {
                    HStack(spacing: 5) {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption)
                            .monospacedDigit()
                        if let sizeDelta, sizeDelta != 0 {
                            Text("(\(DriveByteDelta.format(sizeDelta)))")
                                .font(.system(.caption2, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(sizeDelta > 0 ? DriveTheme.encryptedGreen : DriveTheme.destructiveRed)
                        }
                    }
                } else if item.isFolder {
                    Text("Folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let modified {
                    Text(modified.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .monospacedDigit()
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
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func openPreview(for item: DriveItem, isLocal: Bool, key: String) {
        previewError = nil
        blockedPreviewNotice = nil
        blockedPreviewTarget = nil
        let origin = model.conflictTrustOrigin(isLocal: isLocal)
        if origin.enforcesPassivePreviewAllowlist,
           !DrivePreviewTrustPolicy.isSafePreviewFileName(item.name, contentType: item.contentType) {
            cleanUpPreview()
            blockedPreviewTarget = (item: item, isLocal: isLocal)
            blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                for: item.name,
                contentType: item.contentType,
                origin: origin
            )
            return
        }
        loadingPreviewID = key
        Task {
            defer { loadingPreviewID = nil }
            do {
                cleanUpPreview()
                let prepared = try await model.prepareConflictPreview(for: item, isLocal: isLocal)
                previewDirectory = prepared.directory
                previewURL = prepared.file
            } catch DriveError.previewFormatNotAllowed {
                blockedPreviewTarget = (item: item, isLocal: isLocal)
                blockedPreviewNotice = DrivePreviewTrustPolicy.blockedNotice(
                    for: item.name,
                    contentType: item.contentType,
                    origin: origin
                )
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
