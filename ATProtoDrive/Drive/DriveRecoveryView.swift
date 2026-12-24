import AppKit
import SwiftUI

enum DriveRecoveryResources {
    static let guide = Bundle.main.url(forResource: "ATProtoDrive guide", withExtension: "pdf")
    static let practice = Bundle.main.url(forResource: "Practice", withExtension: DriveArchive.fileExtension)

    // Public synthetic data only. A copy from Finder, even with the same name,
    // always follows the ordinary recovery flow and requires an entered code.
    static func practiceCode(for url: URL?) -> String? {
        guard let url, url == practice else { return nil }
        return "20LC ZD9E E37Z W3DN TV6M E8H6 TKNT D46N C9P1 2TJQ"
    }

    @MainActor static func openGuide() {
        guard let guide, NSWorkspace.shared.open(guide) else {
            let alert = NSAlert()
            alert.messageText = "The recovery guide could not open."
            alert.informativeText = "Open the PDF in your offline recovery kit or try a fresh copy of ATProtoDrive."
            alert.runModal()
            return
        }
    }
}

struct DriveRecoveryView: View {
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    let session: BrowserSession
    @State private var exporting: BackupPackageSummary?
    @State private var browsing: BackupPackageSummary?
    private struct BackupRequest: Identifiable {
        let id = UUID()
        let source: DriveArchive.Source
    }

    @State private var creating: BackupRequest?
    private struct RecoveryRequest: Identifiable {
        let id = UUID()
        let url: URL?
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var recovering: RecoveryRequest?
    @State private var backups = [DriveBackupShelf.Entry]()
    @State private var listingProblem: String?
    @State private var problem: String?

    var body: some View {
        Group {
            if let browsing {
                LocalBackupBrowserView(package: browsing, backupStore: store, service: store.service, onBack: { self.browsing = nil })
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        HStack(spacing: 16) {
                            Image(systemName: "lock.shield.fill").font(.system(size: 44)).foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Encrypted Backups").font(.title.bold())
                                Text("Recover files on any Mac with a backup and its Labyrinth recovery code.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        HStack(spacing: 12) {
                            Button("Back Up Local Files…", systemImage: "lock.doc") {
                                Task {
                                    do {
                                        problem = nil
                                        creating = try await BackupRequest(source: .drive(library.disk.load(), library.disk))
                                    } catch { problem = DriveBrowser.describe(error) }
                                }
                            }.buttonStyle(.borderedProminent)
                            Button("Back Up from Finder…", systemImage: "folder.badge.plus") {
                                let panel = NSOpenPanel()
                                panel.canChooseFiles = true
                                panel.canChooseDirectories = true
                                panel.allowsMultipleSelection = true
                                panel.resolvesAliases = false
                                panel.prompt = "Choose"
                                panel.message = "Choose files and folders to encrypt directly. Folders include hidden files. Aliases, symbolic links and packages are unsupported."
                                if panel.runModal() == .OK {
                                    problem = nil
                                    creating = BackupRequest(source: .finder(panel.urls))
                                }
                            }
                            Button("Verify or Restore…", systemImage: "arrow.counterclockwise") { recovering = RecoveryRequest(url: nil) }
                        }
                        Text("Drive backups contain file contents, version history, folders and Trash. To back up cloud files, open My Drive and choose Backups.")
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 20) {
                            Button("Practice Restore…", systemImage: "checkmark.shield") {
                                recovering = RecoveryRequest(url: DriveRecoveryResources.practice)
                            }
                            .disabled(DriveRecoveryResources.practice == nil)
                            .help("Try an eight-item sample without a personal backup or code")
                            Button("Files and Recovery Guide", systemImage: "book") {
                                DriveRecoveryResources.openGuide()
                            }
                        }
                        .buttonStyle(.link)
                        if let problem { Text(problem).foregroundStyle(.red) }
                        Divider()
                        localBackups
                        Divider()
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Local Repository Backups").font(.title3.bold())
                            Text("These packages are unencrypted. They contain records and may omit referenced files. Export an encrypted copy before moving one off this Mac.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if store.packages.isEmpty {
                            Text("No repository backups on this Mac.").foregroundStyle(.secondary)
                        }
                        ForEach(store.packages) { package in
                            HStack {
                                Image(systemName: "externaldrive").foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(package.manifest.handle ?? package.manifest.did).fontWeight(.medium).lineLimit(1)
                                    Text(package.manifest.createdAt.formatted()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Browse") { browsing = package }
                                Button("Encrypt Copy…", systemImage: "lock") { exporting = package }
                            }
                            Divider()
                        }
                    }
                    .padding(28)
                    .frame(maxWidth: 760, alignment: .leading)
                }
            }
        }
        .navigationTitle("Backups")
        .task { store.reload() }
        .task(id: library.backupGeneration) {
            do {
                backups = try await library.backups.list()
                listingProblem = nil
            } catch is CancellationError {}
            catch { listingProblem = DriveBrowser.describe(error) }
        }
        .onChange(of: scenePhase) { if scenePhase == .active { library.backupsChanged() } }
        .sheet(item: $creating) { request in
            DriveArchiveSheet(source: request.source, library: library, store: store, queue: queue)
        }
        .sheet(item: $recovering) { request in
            DriveArchiveSheet(source: nil, library: library, store: store, queue: queue, initialURL: request.url) {
                session.selectSource(.global(.localDrive))
            }
        }
        .sheet(item: $exporting) { package in
            DriveArchiveSheet(source: .repository(package, store.service), library: library, store: store, queue: queue)
        }
    }

    private var localBackups: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(library.isSample ? "Backups in Temporary Library" : "Backups on This Mac")
                    .font(.title3.bold())
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { library.backupsChanged() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Text("Choose Other Locations when saving to keep an encrypted copy here. Keep a second copy on another device in case you lose this Mac.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let listingProblem { Text(listingProblem).foregroundStyle(.red) }
            ForEach(backups) { entry in
                HStack(spacing: 12) {
                    Image(systemName: "lock.doc.fill").font(.title2).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(entry.modified.formatted() + "  ·  " + ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Reveal in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                    }
                    .labelStyle(.iconOnly).help("Reveal in Finder")
                    Button("Verify or Restore…") { recovering = RecoveryRequest(url: entry.url) }
                }
            }
        }
    }
}
