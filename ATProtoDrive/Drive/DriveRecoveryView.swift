import AppKit
import DriveCore
import SwiftUI

enum DriveRecoveryResources {
    static let guide = resourceURL(forResource: "ATProtoDrive guide", withExtension: "pdf")
    static let practice = resourceURL(forResource: "Practice", withExtension: DriveArchive.fileExtension)

    private static func resourceURL(forResource name: String, withExtension ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }
        return Bundle.allBundles.lazy
            .compactMap { $0.url(forResource: name, withExtension: ext) }
            .first
    }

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

public enum RecoveryHubTab: String, CaseIterable, Identifiable, Hashable, Sendable, Codable {
    case encryptedArchives = "Encrypted Archives"
    case repositorySnapshots = "Repository Snapshots"

    public var id: String { rawValue }
}

struct DriveRecoveryView: View {
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    let session: BrowserSession
    let onRegisterTransfer: BackupsView.RegisterTransferHandler?
    let refreshToken: Int
    private let externalTab: Binding<RecoveryHubTab>?
    private let externalAccountDID: Binding<String?>?

    private struct BackupRequest: Identifiable {
        let id = UUID()
        let source: DriveArchive.Source
        let accounts: Set<String>
    }

    private struct RecoveryRequest: Identifiable {
        let id = UUID()
        let url: URL?
    }

    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localTab: RecoveryHubTab
    @State private var localAccountDID: String?
    @State private var creating: BackupRequest?
    @State private var recovering: RecoveryRequest?
    @State private var backups = [DriveBackupShelf.Entry]()
    @State private var teamDrives = [TeamDrivesModel.AccountTeamDrive]()
    @State private var archiveToTrash: DriveBackupShelf.Entry?
    @State private var listingProblem: String?
    @State private var problem: String?
    @State private var loadingCloudBackupDID: String?
    @State private var isDropTargeted = false
    @State private var hoveredBackupID: URL?
    @State private var transientStatus: String?
    @State private var transientStatusTask: Task<Void, Never>?
    @State private var localFreshness: DriveBackupFreshness?
    @State private var scheduleConfig = DriveScheduledBackupConfig()
    @State private var isCheckingFreshness = false

    private let sharedConfigStore = DriveSharedConfigStore()

    init(
        library: DriveLibrary,
        store: BackupStore,
        queue: TransferQueue,
        session: BrowserSession,
        onRegisterTransfer: BackupsView.RegisterTransferHandler? = nil,
        refreshToken: Int = 0,
        initialTab: RecoveryHubTab = .encryptedArchives,
        tab: Binding<RecoveryHubTab>? = nil,
        initialAccountDID: String? = nil,
        accountDID: Binding<String?>? = nil
    ) {
        self.library = library
        self.store = store
        self.queue = queue
        self.session = session
        self.onRegisterTransfer = onRegisterTransfer
        self.refreshToken = refreshToken
        self.externalTab = tab
        self.externalAccountDID = accountDID
        self._localTab = State(initialValue: tab?.wrappedValue ?? initialTab)
        self._localAccountDID = State(initialValue: accountDID?.wrappedValue ?? initialAccountDID)
    }

    private var connectedAccounts: [AccountStore.Account] {
        accountStore?.accounts ?? []
    }

    private var disconnectedOfflineAccounts: [AccountStore.DisconnectedAccount] {
        let connectedIDs = Set(connectedAccounts.map(\.id))
        return (accountStore?.disconnectedAccounts ?? []).filter {
            !connectedIDs.contains($0.id) && library.hasOfflineReplica(for: $0.id)
        }
    }

    private var tabBinding: Binding<RecoveryHubTab> {
        externalTab ?? $localTab
    }

    private var selectedTab: RecoveryHubTab {
        tabBinding.wrappedValue
    }

    private var accountDIDBinding: Binding<String?> {
        externalAccountDID ?? $localAccountDID
    }

    private var selectedAccountDID: String? {
        accountDIDBinding.wrappedValue
    }

    private var totalArchiveBytes: Int64 {
        backups.reduce(0) { $0 + $1.size }
    }

    private var teamDriveReloadKey: String {
        "\(refreshToken)|\(connectedAccounts.map(\.id).joined(separator: ","))"
    }

    var body: some View {
        VStack(spacing: 0) {
            hubSectionBar
            Divider()
            Group {
                switch selectedTab {
                case .encryptedArchives:
                    encryptedArchivesContent
                case .repositorySnapshots:
                    BackupsView(
                        accountDID: selectedAccountDID,
                        backupStore: store,
                        onRegisterTransfer: onRegisterTransfer,
                        refreshToken: refreshToken,
                        embedsInHub: true,
                        driveLibrary: library,
                        transferQueue: queue,
                        onSelectAccountDID: { did in
                            accountDIDBinding.wrappedValue = did
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle("Backups & Recovery")
        .task(id: refreshToken) { await store.reload() }
        .task(id: teamDriveReloadKey) {
            guard !connectedAccounts.isEmpty else {
                teamDrives = []
                return
            }
            teamDrives = await TeamDrivesModel.discoverDrives(for: connectedAccounts)
        }
        .task(id: library.backupGeneration) {
            await refreshEncryptedBackupsAndFreshness()
        }
        .onChange(of: scenePhase) { if scenePhase == .active { library.backupsChanged() } }
        .onDisappear {
            transientStatusTask?.cancel()
            transientStatusTask = nil
        }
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
            DriveArchiveSheet(source: nil, library: library, store: store, queue: queue, initialURL: request.url) { destination in
                session.selectSource(destination)
            }
        }
        .confirmationDialog(
            "Move Encrypted Archive to Trash",
            isPresented: Binding(
                get: { archiveToTrash != nil },
                set: { if !$0 { archiveToTrash = nil } }
            ),
            presenting: archiveToTrash
        ) { entry in
            Button("Move to Trash", role: .destructive) {
                trashArchive(entry)
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(
                "Move \"\(entry.url.lastPathComponent)\" to the macOS Trash? This only removes the archive on this Mac and does not modify your Drive files."
            )
        }
    }

    private var hubSectionBar: some View {
        let isEncrypted = selectedTab == .encryptedArchives
        let badgeTint: Color = isEncrypted ? .indigo : DriveTheme.conflictAmber

        return HStack(spacing: 12) {
            Picker("Backups & Recovery Section", selection: tabBinding) {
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
                isEncrypted ? "Encrypted (.atdlock)" : "Unencrypted (.atprotodrivebackup)",
                systemImage: isEncrypted ? "lock.fill" : "lock.open"
            )
            .font(.caption.weight(.medium))
            .foregroundStyle(badgeTint)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(badgeTint.opacity(0.11), in: Capsule())
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var encryptedArchivesContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerSection
                backupFreshnessBanner
                actionStrip
                dropVerifyStage
                secondaryLinksRow
                backupScheduleSection

                if let transientStatus {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text(transientStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                }

                if let problem {
                    errorBanner(problem) { self.problem = nil }
                }

                Divider()
                localBackups
            }
            .padding(28)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .background(DriveTheme.workspaceCanvas)
        .dropDestination(for: URL.self) { urls, _ in
            handleDroppedArchive(urls)
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    // MARK: - Header & Primary Actions

    private var headerSection: some View {
        HStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.indigo.opacity(0.14))
                    .frame(width: 52, height: 52)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.indigo.opacity(0.32), lineWidth: 1)
                    )
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text("Encrypted Archives")
                    .font(.title2.bold())
                Text("Create encrypted .atdlock archives from Local Drive, My Drive, a disconnected account's offline copy, Team Shared Drives, or Finder. Recover on any Mac with your Labyrinth recovery code.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var actionStrip: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                primaryActionButtons
            }
            VStack(alignment: .leading, spacing: 8) {
                primaryActionButtons
            }
        }
    }

    @ViewBuilder
    private var primaryActionButtons: some View {
        if connectedAccounts.isEmpty && disconnectedOfflineAccounts.isEmpty {
            Button {
                backUpLocalDrive()
            } label: {
                Label("Back Up Local Drive…", systemImage: "lock.doc.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        } else {
            Menu {
                Button("On My Mac (Local Drive)…", systemImage: "laptopcomputer") {
                    backUpLocalDrive()
                }
                if !connectedAccounts.isEmpty {
                    Divider()
                    Section("Cloud Drives") {
                        ForEach(connectedAccounts, id: \.id) { account in
                            Button(cloudDriveMenuLabel(for: account), systemImage: "icloud") {
                                backUpCloudDrive(account: account)
                            }
                        }
                    }
                }
                if !disconnectedOfflineAccounts.isEmpty {
                    Divider()
                    Section("Offline Copies (Disconnected)") {
                        ForEach(disconnectedOfflineAccounts, id: \.id) { account in
                            Button(offlineCopyMenuLabel(for: account), systemImage: "icloud.slash") {
                                backUpOfflineReplica(account: account)
                            }
                        }
                    }
                }
                if !teamDrives.isEmpty {
                    Divider()
                    Section("Team Shared Drives") {
                        ForEach(teamDrives) { entry in
                            Button(teamDriveMenuLabel(for: entry), systemImage: "folder.badge.person.crop") {
                                backUpTeamDrive(entry)
                            }
                        }
                    }
                }
            } label: {
                Label(
                    loadingCloudBackupDID == nil ? "Back Up Drive…" : "Opening Drive…",
                    systemImage: "lock.doc.fill"
                )
            }
            .menuStyle(.button)
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .fixedSize()
            .disabled(loadingCloudBackupDID != nil)
            .help("Create an encrypted .atdlock archive from Local Drive, a connected My Drive, an offline copy, or a Team Shared Drive")
        }

        Button {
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
        } label: {
            Label("Back Up from Finder…", systemImage: "folder.badge.plus")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)

        Button {
            recovering = RecoveryRequest(url: nil)
        } label: {
            Label("Verify or Restore…", systemImage: "arrow.counterclockwise")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)

        if loadingCloudBackupDID != nil {
            ProgressView()
                .controlSize(.small)
        }
    }

    private func cloudDriveMenuLabel(for account: AccountStore.Account) -> String {
        let name = account.handle.isEmpty ? account.id : "@\(account.handle)"
        return "My Drive — \(name)…"
    }

    private func offlineCopyMenuLabel(for account: AccountStore.DisconnectedAccount) -> String {
        let name = account.handle.isEmpty ? account.id : "@\(account.handle)"
        return "Offline Copy — \(name)…"
    }

    private func teamDriveMenuLabel(for entry: TeamDrivesModel.AccountTeamDrive) -> String {
        let title = entry.drive.metadata.displayTitle
        if connectedAccounts.count > 1 {
            let name = entry.accountHandle.isEmpty ? entry.accountDID : "@\(entry.accountHandle)"
            return "\(title) — \(name)…"
        }
        return "\(title)…"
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

    private func backUpOfflineReplica(account: AccountStore.DisconnectedAccount) {
        Task {
            problem = nil
            loadingCloudBackupDID = account.id
            defer { loadingCloudBackupDID = nil }
            do {
                let replica = library.replica(for: account.id)
                let catalog = try await replica.load()
                creating = BackupRequest(source: .drive(catalog, replica), accounts: [])
            } catch is CancellationError {
                return
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func backUpTeamDrive(_ entry: TeamDrivesModel.AccountTeamDrive) {
        guard let account = connectedAccounts.first(where: { $0.id == entry.accountDID }) else {
            problem = "Sign in to the account for \(entry.drive.metadata.displayTitle) before creating a backup."
            return
        }
        Task {
            problem = nil
            loadingCloudBackupDID = entry.id
            defer { loadingCloudBackupDID = nil }
            do {
                let storage = try TeamDrivesModel().makeStorage(for: entry.drive.metadata, account: account)
                let catalog = try await storage.load()
                creating = BackupRequest(source: .drive(catalog, storage), accounts: [account.id])
            } catch is CancellationError {
                return
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func trashArchive(_ entry: DriveBackupShelf.Entry) {
        Task {
            do {
                problem = nil
                try await library.backups.trash(entry)
                if recovering?.url == entry.url {
                    recovering = nil
                }
                library.backupsChanged()
                showTransientStatus("Moved \(entry.url.lastPathComponent) to Trash")
            } catch is CancellationError {
                return
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private var secondaryLinksRow: some View {
        HStack(spacing: 20) {
            Button {
                recovering = RecoveryRequest(url: DriveRecoveryResources.practice)
            } label: {
                Label("Practice Restore…", systemImage: "checkmark.shield")
            }
            .disabled(DriveRecoveryResources.practice == nil)
            .help("Try an eight-item sample without a personal backup or code")

            Button {
                DriveRecoveryResources.openGuide()
            } label: {
                Label("Files and Recovery Guide", systemImage: "book")
            }
            .help("Open the offline 5-page ATProtoDrive recovery guide PDF")
        }
        .font(.callout.weight(.medium))
        .buttonStyle(.link)
        .foregroundStyle(DriveTheme.systemAccent)
    }

    private func errorBanner(_ message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DriveTheme.destructiveRed)
                .padding(.top, 1)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Dismiss", action: onDismiss)
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.destructiveRed.opacity(0.32), lineWidth: 1)
        )
    }

    // MARK: - Drop Verify Stage

    private var dropVerifyStage: some View {
        HStack(spacing: 14) {
            Image(systemName: isDropTargeted ? "lock.open.fill" : "arrow.down.doc.fill")
                .font(.title2)
                .foregroundStyle(DriveTheme.vaultIndigoGradient)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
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
            isDropTargeted ? Color.indigo.opacity(0.14) : DriveTheme.subtleSurfaceFill,
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
        )
        .overlay {
            RoundedRectangle(cornerRadius: DriveTheme.Radius.tile)
                .strokeBorder(
                    isDropTargeted ? Color.indigo : Color.indigo.opacity(0.36),
                    style: StrokeStyle(lineWidth: isDropTargeted ? 2 : 1, dash: [6])
                )
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isDropTargeted)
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

    // MARK: - Encrypted .atdlock Shelf

    private var localBackups: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(library.isSample ? "Encrypted Archives in Temporary Library" : "Encrypted Archives on This Mac")
                    .font(.headline)

                if !backups.isEmpty {
                    Text("\(backups.count) \(backups.count == 1 ? "archive" : "archives") · \(ByteCountFormatter.string(fromByteCount: totalArchiveBytes, countStyle: .file))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer()

                if !backups.isEmpty {
                    Button {
                        NSWorkspace.shared.open(library.backups.root)
                    } label: {
                        Label("Open Folder", systemImage: "folder")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open encrypted backups folder in Finder")
                }

                Button("Refresh", systemImage: "arrow.clockwise") {
                    library.backupsChanged()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Refresh encrypted archives")
                .accessibilityLabel("Refresh encrypted archives")
            }

            Text("Default backups save here automatically. Keep a second copy on another device in case you lose this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let listingProblem {
                errorBanner(listingProblem) { self.listingProblem = nil }
            }

            if backups.isEmpty && listingProblem == nil {
                HStack(spacing: 10) {
                    Image(systemName: "lock.doc")
                        .foregroundStyle(.tertiary)
                    Text("No saved .atdlock backups in this folder yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            } else if !backups.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(backups.enumerated()), id: \.element.id) { index, entry in
                        encryptedBackupRow(entry)
                        if index < backups.count - 1 {
                            Divider()
                                .padding(.leading, 48)
                        }
                    }
                }
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            }
        }
    }

    private func encryptedBackupRow(_ entry: DriveBackupShelf.Entry) -> some View {
        let isHovered = hoveredBackupID == entry.id

        return HStack(spacing: 12) {
            Image(systemName: "lock.doc.fill")
                .font(.title2)
                .foregroundStyle(DriveTheme.vaultIndigoGradient)
                .frame(width: 26, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.url.lastPathComponent)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.url.lastPathComponent)

                HStack(spacing: 6) {
                    Text(entry.modified.formatted(date: .abbreviated, time: .shortened))
                    Text("·").foregroundStyle(.tertiary)
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                        .font(.system(.caption, design: .monospaced))
                    Text("·").foregroundStyle(.tertiary)
                    if let verification = entry.verification {
                        let unit = verification.kind == .drive ? "item" : "record"
                        Label(
                            "Verified \(verification.verifiedAt.formatted(.relative(presentation: .named))) · \(verification.itemCount) \(unit)\(verification.itemCount == 1 ? "" : "s")",
                            systemImage: "checkmark.circle.fill"
                        )
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    } else {
                        Label("Not yet verified", systemImage: "shield")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            }

            Spacer(minLength: 10)

            HStack(spacing: 8) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                } label: {
                    Image(systemName: "folder")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal \(entry.url.lastPathComponent) in Finder")

                Button("Verify or Restore…") {
                    recovering = RecoveryRequest(url: entry.url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Menu {
                    Button("Reveal in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                    }
                    Button("Copy Filename", systemImage: "doc.on.doc") {
                        copyToPasteboard(entry.url.lastPathComponent, notice: "Copied backup filename")
                    }
                    Divider()
                    Button("Move to Trash", systemImage: "trash", role: .destructive) {
                        archiveToTrash = entry
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Archive actions")
                .accessibilityLabel("Archive actions for \(entry.url.lastPathComponent)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(isHovered ? DriveTheme.hoverFill : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredBackupID = entry.id
            } else if hoveredBackupID == entry.id {
                hoveredBackupID = nil
            }
        }
        .onTapGesture(count: 2) {
            recovering = RecoveryRequest(url: entry.url)
        }
        .contextMenu {
            Button("Verify or Restore…", systemImage: "arrow.counterclockwise") {
                recovering = RecoveryRequest(url: entry.url)
            }
            Button("Reveal in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            }
            Button("Copy Filename", systemImage: "doc.on.doc") {
                copyToPasteboard(entry.url.lastPathComponent, notice: "Copied backup filename")
            }
            Divider()
            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                archiveToTrash = entry
            }
        }
    }

    // MARK: - Freshness & Reminder Schedule

    private var backupFreshnessBanner: some View {
        let isLocalOverdue = scheduleConfig.overdueLibraryIDs.contains(DriveScheduledBackupConfig.localLibraryID)
        let hasChanges = localFreshness?.hasUnbackedUpChanges ?? true
        let lastBackupAt = localFreshness?.lastBackupAt

        let iconName: String
        let tint: Color
        let title: String
        let detail: String

        if let lastBackupAt, !hasChanges && !isLocalOverdue {
            iconName = "checkmark.shield.fill"
            tint = DriveTheme.encryptedGreen
            title = "On My Mac is backed up"
            detail = "Latest encrypted backup matches your current catalog (\(lastBackupAt.formatted(.relative(presentation: .named))))."
        } else if let lastBackupAt {
            iconName = isLocalOverdue ? "clock.badge.exclamationmark" : "exclamationmark.shield"
            tint = DriveTheme.conflictAmber
            title = isLocalOverdue ? "Encrypted backup overdue" : "Unbacked-up changes in On My Mac"
            detail = "Last backup was \(lastBackupAt.formatted(.relative(presentation: .named))). Create a fresh encrypted backup to include recent changes."
        } else {
            iconName = "shield.lefthalf.filled"
            tint = .secondary
            title = "No local encrypted backup recorded yet"
            detail = "Create an encrypted .atdlock backup with a fresh 40-character Labyrinth recovery code."
        }

        return HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundStyle(tint)
                .frame(width: 24, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if hasChanges || isLocalOverdue || lastBackupAt == nil {
                Button("Back Up Now…") {
                    backUpLocalDrive()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(
                    (isLocalOverdue ? DriveTheme.conflictAmber.opacity(0.45) : DriveTheme.hairlineDivider),
                    lineWidth: 1
                )
        )
    }

    private var backupScheduleSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label("Backup Freshness Reminders", systemImage: "calendar.badge.clock")
                    .font(.callout.weight(.semibold))
                Spacer()
                Toggle(
                    "Enable backup reminders",
                    isOn: Binding(
                        get: { scheduleConfig.isEnabled },
                        set: { enabled in
                            updateSchedule { $0.isEnabled = enabled }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            Text("Monitor your libraries in the background and flag when an encrypted backup is overdue. Encrypted .atdlock archives always generate a fresh 40-character offline Labyrinth recovery code and never save backup codes to Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if scheduleConfig.isEnabled {
                HStack(spacing: 14) {
                    Picker(
                        "Cadence",
                        selection: Binding(
                            get: { scheduleConfig.cadence },
                            set: { cadence in
                                updateSchedule { $0.cadence = cadence }
                            }
                        )
                    ) {
                        ForEach(DriveBackupCadence.allCases) { cadence in
                            Text(cadence.displayLabel).tag(cadence)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 200)

                    Spacer(minLength: 8)

                    Button {
                        runFreshnessCheckNow()
                    } label: {
                        Label(
                            isCheckingFreshness ? "Checking…" : "Check Freshness Now",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isCheckingFreshness)
                }

                if let lastCheckedAt = scheduleConfig.lastCheckedAt {
                    Text("Last checked \(lastCheckedAt.formatted(.relative(presentation: .named)))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if let lastError = scheduleConfig.lastError, !lastError.isEmpty {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                }
            }
        }
        .padding(14)
        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func refreshEncryptedBackupsAndFreshness() async {
        do {
            backups = try await library.backups.list()
            listingProblem = nil
        } catch is CancellationError {
            return
        } catch {
            listingProblem = DriveBrowser.describe(error)
        }

        scheduleConfig = sharedConfigStore.loadScheduledBackupConfig()

        if let catalog = try? await library.disk.load(),
           let digest = try? DriveFormat.digest(catalog.encoded()) {
            localFreshness = await library.backups.freshness(
                for: DriveScheduledBackupConfig.localLibraryID,
                currentRevision: catalog.revision,
                currentDigest: digest
            )
        }
    }

    private func updateSchedule(_ mutate: @escaping @Sendable (inout DriveScheduledBackupConfig) -> Void) {
        Task {
            do {
                let updated = try await sharedConfigStore.updateScheduledBackupConfig(mutate)
                scheduleConfig = updated
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func runFreshnessCheckNow() {
        guard !isCheckingFreshness else { return }
        isCheckingFreshness = true
        let monitor = DriveScheduledBackupMonitor(
            configStore: sharedConfigStore,
            libraryRoot: library.disk.root
        )
        Task {
            defer { isCheckingFreshness = false }
            _ = await monitor.evaluateIfEnabled(force: true)
            await refreshEncryptedBackupsAndFreshness()
            showTransientStatus("Updated backup freshness status")
        }
    }

    private func copyToPasteboard(_ value: String, notice: String) {
        PasteboardHelper.copyString(value)
        showTransientStatus(notice)
    }

    private func showTransientStatus(_ message: String) {
        transientStatusTask?.cancel()
        transientStatus = message
        transientStatusTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            if transientStatus == message {
                transientStatus = nil
            }
        }
    }
}
