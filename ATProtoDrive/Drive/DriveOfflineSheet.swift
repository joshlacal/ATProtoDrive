import SwiftUI

struct DriveOfflineSheet: View {
    @Bindable var model: DriveBrowser
    @State private var removing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.offlineConflict ? "Resolve changes" : "My Drive on this Mac",
                  systemImage: model.offlineConflict ? "exclamationmark.icloud" : "internaldrive")
                .font(.title2.bold())
            Text(model.account?.handle ?? "").foregroundStyle(.secondary)
            if let status = model.offlineStatus {
                Text("Last synced \(status.lastSync.formatted())")
                if model.offlineConflict {
                    Text("The server and this Mac have incompatible changes. Sync has paused to keep both copies intact.")
                    Text("Save this Mac’s entire offline library to a new folder in On My Mac, then refresh My Drive from the server. You can compare files and copy back the edits you want.")
                    HStack {
                        cancel
                        Spacer()
                        Button("Keep Both Copies") { model.sync(preserve: true) }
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
        .padding(24).frame(width: 455)
    }

    private var cancel: some View {
        Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
    }
}
