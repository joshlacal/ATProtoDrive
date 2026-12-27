import SwiftUI

struct DriveOfflineSheet: View {
    @Bindable var model: DriveBrowser
    @State private var removing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.hasOfflineConflicts ? "Resolve sync conflicts" : "My Drive on this Mac",
                  systemImage: model.hasOfflineConflicts ? "exclamationmark.icloud" : "internaldrive")
                .font(.title2.bold())
            Text(model.account?.handle ?? "").foregroundStyle(.secondary)
            if let status = model.offlineStatus {
                Text("Last synced \(status.lastSync.formatted())")
                if let manifest = model.offlineConflictManifest, !manifest.isEmpty {
                    Text("\(manifest.records.count) \(manifest.records.count == 1 ? "item has" : "items have") conflicting changes between this Mac and the server. Sync has paused to keep both copies intact.")
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(manifest.records) { record in
                                HStack(spacing: 8) {
                                    if record.isFolder {
                                        Image(systemName: "folder.fill")
                                            .foregroundStyle(.cyan.gradient)
                                    } else if let display = record.displayItem {
                                        DriveIcon(item: display, size: 16)
                                    } else {
                                        Image(systemName: "doc").foregroundStyle(.secondary)
                                    }
                                    Text(record.path)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 6)
                                    Text(record.reason.label)
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                                .padding(.vertical, 6)
                                .padding(.horizontal, 8)
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator, lineWidth: 1))

                    Text("Review each file side by side to choose Keep Local, Keep Remote, or Keep Both — or preserve this Mac’s full offline library in On My Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack {
                        cancel
                        Spacer()
                        Button("Preserve Library in On My Mac") { model.sync(preserve: true) }
                        Button("Review Conflicts…") { model.openOfflineConflicts() }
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
                    Button("Move Offline Copy to Finder Trash…", role: .destructive) { removing = true }
                        .disabled(status.pending)
                        .confirmationDialog("Remove this offline copy?", isPresented: $removing) {
                            Button("Move to Finder Trash", role: .destructive) { model.stopKeepingOffline() }
                        } message: {
                            Text("The files in your personal Space will stay on the server. You’ll need a connection to open My Drive.")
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
                     ? "Everything synced to your personal Space stays end-to-end encrypted with Labyrinth. The local offline cache on this Mac is protected by FileVault/sandbox permissions and stays on disk after sign-out."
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
        .padding(24).frame(width: 495)
    }

    private var cancel: some View {
        Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
    }
}
