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
    @Bindable var session: BrowserSession
    var onRegisterTransfer: BackupsView.RegisterTransferHandler? = nil
    var refreshToken: Int = 0

    private struct BackupRequest: Identifiable {
        let id = UUID()
        let source: DriveArchive.Source
        let accounts: Set<String>
    }

    @State private var creating: BackupRequest?
    private struct RecoveryRequest: Identifiable {
        let id = UUID()
        let url: URL?
    }

    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(\.scenePhase) private var scenePhase
    @State private var recovering: RecoveryRequest?
    @State private var backups = [DriveBackupShelf.Entry]()
    @State private var listingProblem: String?
    @State private var problem: String?
    @State private var loadingCloudBackupDID: String?
    @State private var isDropTargeted = false

    private var connectedAccounts: [AccountStore.Account] {
        accountStore?.accounts ?? []
    }

    var body: some View {
        VStack(spacing: 0) {
            hubSectionBar
            Divider()
            Group {
                switch session.recoveryTab {
                case .encryptedArchives:
                    encryptedArchivesContent
                case .repositorySnapshots:
                    BackupsView(
                        accountDID: session.recoveryAccountDID,
                        backupStore: store,
                        onRegisterTransfer: onRegisterTransfer,
                        refreshToken: refreshToken,
                        embedsInHub: true,
                        driveLibrary: library,
                        transferQueue: queue,
                        onSelectAccountDID: { did in
                            session.recoveryAccountDID = did
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Backups & Recovery")
        .task(id: refreshToken) { await store.reload() }
        .task(id: library.backupGeneration) {
            do {
                backups = try await library.backups.list()
                listingProblem = nil
            } catch is CancellationError {}
            catch { listingProblem = DriveBrowser.describe(error) }
        }
        .onChange(of: scenePhase) { if scenePhase == .active { library.backupsChanged() } }
        .sheet(item: $creating) { request in
            DriveArchiveSheet(
                source: request.source,
                library: library,
                store: store,
                queue: queue,
                accounts: request.accounts
            )
        }
        .sheet(item: $recovering) { request in
            DriveArchiveSheet(source: nil, library: library, store: store, queue: queue, initialURL: request.url) {
                session.selectSource(.global(.localDrive))
            }
        }
    }

    private var hubSectionBar: some View {
        HStack(spacing: 12) {
            Picker("Backups & Recovery Section", selection: $session.recoveryTab) {
                ForEach(RecoveryHubTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 360)
            .accessibilityIdentifier("recovery.hubTab")

            Spacer(minLength: 8)

            Label(
                session.recoveryTab == .encryptedArchives
                    ? "Encrypted (.atdlock)"
                    : "Unencrypted (.atprotodrivebackup)",
                systemImage: session.recoveryTab == .encryptedArchives ? "lock.fill" : "lock.open"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(session.recoveryTab == .encryptedArchives ? Color.indigo : Color.orange)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var encryptedArchivesContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 16) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.indigo.gradient)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Encrypted Archives")
                            .font(.title2.bold())
                        Text("Create encrypted .atdlock archives from Local Drive, any connected account's Cloud Drive, or Finder. Recover on any Mac with your Labyrinth recovery code.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: 10) {
                    if connectedAccounts.isEmpty {
                        Button("Back Up Local Drive…", systemImage: "lock.doc") {
                            backUpLocalDrive()
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Menu {
                            Button("On My Mac (Local Drive)…", systemImage: "laptopcomputer") {
                                backUpLocalDrive()
                            }
                            Divider()
                            Section("Cloud Drives") {
                                ForEach(connectedAccounts, id: \.id) { account in
                                    Button(cloudDriveMenuLabel(for: account), systemImage: "icloud") {
                                        backUpCloudDrive(account: account)
                                    }
                                }
                            }
                        } label: {
                            Label(
                                loadingCloudBackupDID == nil ? "Back Up Drive…" : "Opening Cloud Drive…",
                                systemImage: "lock.doc"
                            )
                        }
                        .menuStyle(.button)
                        .buttonStyle(.borderedProminent)
                        .fixedSize()
                        .disabled(loadingCloudBackupDID != nil)
                        .help("Create an encrypted .atdlock archive from Local Drive or a connected account's Cloud Drive")
                    }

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
                            creating = BackupRequest(source: .finder(panel.urls), accounts: [])
                        }
                    }

                    Button("Verify or Restore…", systemImage: "arrow.counterclockwise") {
                        recovering = RecoveryRequest(url: nil)
                    }

                    if loadingCloudBackupDID != nil {
                        ProgressView()
                            .controlSize(.small)
                    }
                }

                dropVerifyStage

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

                if let problem {
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.red)
                }

                Divider()
                localBackups
            }
            .padding(28)
            .frame(maxWidth: 780, alignment: .leading)
        }
        .dropDestination(for: URL.self) { urls, _ in
            handleDroppedArchive(urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    private func cloudDriveMenuLabel(for account: AccountStore.Account) -> String {
        let name = account.handle.isEmpty ? account.id : "@\(account.handle)"
        return "My Drive — \(name)…"
    }

    private func backUpLocalDrive() {
        Task {
            do {
                problem = nil
                creating = try await BackupRequest(source: .drive(library.disk.load(), library.disk), accounts: [])
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func backUpCloudDrive(account: AccountStore.Account) {
        Task {
            problem = nil
            loadingCloudBackupDID = account.id
            defer { loadingCloudBackupDID = nil }
            do {
                let storage = try await library.cloudDrive(for: account)
                let catalog = try await storage.load()
                creating = BackupRequest(source: .drive(catalog, storage), accounts: [account.id])
            } catch is CancellationError {
                return
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private var dropVerifyStage: some View {
        HStack(spacing: 14) {
            Image(systemName: isDropTargeted ? "lock.open.fill" : "arrow.down.doc.fill")
                .font(.title2)
                .foregroundStyle(.indigo.gradient)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                Text(isDropTargeted ? "Release to verify .atdlock archive" : "Drop an .atdlock archive to verify integrity offline")
                    .font(.body.weight(.medium))
                Text("Drive backups include file contents, version history, folders, and Trash. Verification runs locally without sign-in.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isDropTargeted ? Color.indigo.opacity(0.12) : Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    isDropTargeted ? Color.indigo : Color.indigo.opacity(0.38),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6])
                )
        }
        .animation(.easeInOut(duration: 0.15), value: isDropTargeted)
        .dropDestination(for: URL.self) { urls, _ in
            handleDroppedArchive(urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    private func handleDroppedArchive(_ urls: [URL]) -> Bool {
        guard let url = urls.first(where: { DriveArchive.OpenFile($0) != nil }) else {
            return false
        }
        problem = nil
        recovering = RecoveryRequest(url: url)
        return true
    }

    private var localBackups: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(library.isSample ? "Encrypted Archives in Temporary Library" : "Encrypted Archives on This Mac")
                    .font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { library.backupsChanged() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Text("Choose Other Locations when saving to keep an encrypted copy here. Keep a second copy on another device in case you lose this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let listingProblem {
                Text(listingProblem)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            if backups.isEmpty && listingProblem == nil {
                Text("No saved .atdlock backups in this folder yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(backups.enumerated()), id: \.element.id) { index, entry in
                        HStack(spacing: 12) {
                            Image(systemName: "lock.doc.fill")
                                .font(.title2)
                                .foregroundStyle(.indigo.gradient)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.url.lastPathComponent)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                HStack(spacing: 8) {
                                    Text(entry.modified.formatted(date: .abbreviated, time: .shortened))
                                    Text("·")
                                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                    if let verification = entry.verification {
                                        let unit = verification.kind == .drive ? "item" : "record"
                                        Text("·")
                                        Label(
                                            "Verified \(verification.verifiedAt.formatted(.relative(presentation: .named))) · \(verification.itemCount) \(unit)\(verification.itemCount == 1 ? "" : "s")",
                                            systemImage: "checkmark.circle.fill"
                                        )
                                        .foregroundStyle(.green)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                            }
                            Spacer(minLength: 10)
                            Button("Reveal in Finder", systemImage: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Reveal in Finder")
                            Button("Verify or Restore…") {
                                recovering = RecoveryRequest(url: entry.url)
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 10)

                        if index < backups.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
    }
}
