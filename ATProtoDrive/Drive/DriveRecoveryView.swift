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
    @Environment(AccountStore.self) private var accountStore: AccountStore?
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
    @State private var isDropTargeted = false

    // Freshness & scheduled backups state
    @State private var localFreshness: DriveBackupFreshness?
    @State private var scheduleConfig = DriveScheduledBackupConfig()
    @State private var showingScheduleSetupSheet = false
    @State private var pendingGeneratedCode = ""
    @State private var confirmedCodeSaved = false
    @State private var copiedSetupCode = false
    @State private var isRunningScheduledBackup = false

    // Trash confirmations
    @State private var entryToTrash: DriveBackupShelf.Entry?
    @State private var packageToTrash: BackupPackageSummary?

    private let sharedConfigStore = DriveSharedConfigStore()
    private let scheduledKeyStore = KeychainDriveScheduledBackupKeyStore()

    var body: some View {
        Group {
            if let browsing {
                LocalBackupBrowserView(package: browsing, backupStore: store, service: store.service, onBack: { self.browsing = nil })
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        HStack(spacing: 16) {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(.indigo.gradient)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Encrypted Backups")
                                    .font(.title2.bold())
                                Text("Recover files on any Mac with a backup and its Labyrinth recovery code.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        freshnessBanner

                        HStack(spacing: 10) {
                            Button("Back Up Local Files…", systemImage: "lock.doc") {
                                Task {
                                    do {
                                        problem = nil
                                        creating = try await BackupRequest(source: .drive(library.disk.load(), library.disk))
                                    } catch { problem = DriveBrowser.describe(error) }
                                }
                            }
                            .buttonStyle(.borderedProminent)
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
                            Button("Verify or Restore…", systemImage: "arrow.counterclockwise") {
                                recovering = RecoveryRequest(url: nil)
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
                        scheduledBackupsSection
                        Divider()
                        localBackups
                        Divider()
                        localRepositoryBackups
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
        }
        .navigationTitle("Backups")
        .task {
            await store.reload()
            scheduleConfig = sharedConfigStore.loadScheduledBackupConfig()
            await refreshFreshness()
        }
        .task(id: library.backupGeneration) {
            do {
                backups = try await library.backups.list()
                listingProblem = nil
            } catch is CancellationError {}
            catch { listingProblem = DriveBrowser.describe(error) }
            scheduleConfig = sharedConfigStore.loadScheduledBackupConfig()
            await refreshFreshness()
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
        .sheet(isPresented: $showingScheduleSetupSheet) {
            scheduledBackupSetupSheet
        }
        .confirmationDialog(
            "Move Encrypted Backup to Trash",
            isPresented: Binding(
                get: { entryToTrash != nil },
                set: { if !$0 { entryToTrash = nil } }
            ),
            presenting: entryToTrash
        ) { entry in
            Button("Move to Trash", role: .destructive) {
                Task {
                    do {
                        try await library.backups.delete(entry: entry)
                        library.backupsChanged()
                    } catch {
                        problem = DriveBrowser.describe(error)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Move “\(entry.url.lastPathComponent)” to Finder Trash? You can still recover it from Trash until you empty Trash.")
        }
        .confirmationDialog(
            "Move Backup to Trash",
            isPresented: Binding(
                get: { packageToTrash != nil },
                set: { if !$0 { packageToTrash = nil } }
            ),
            presenting: packageToTrash
        ) { package in
            Button("Move to Trash", role: .destructive) {
                Task {
                    do {
                        try await store.trash(package: package)
                        if browsing?.id == package.id {
                            browsing = nil
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        problem = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { package in
            Text(
                "Move \"\(package.packageURL.lastPathComponent)\" to the macOS Trash? This only removes the local backup package on this Mac and does not modify your remote repository."
            )
        }
    }

    @ViewBuilder
    private var freshnessBanner: some View {
        if let freshness = localFreshness {
            HStack(spacing: 12) {
                Image(systemName: freshness.hasUnbackedUpChanges ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(freshness.hasUnbackedUpChanges ? Color.orange : Color.green)
                VStack(alignment: .leading, spacing: 2) {
                    if let lastBackupAt = freshness.lastBackupAt {
                        Text(freshness.hasUnbackedUpChanges
                             ? "On My Mac has changes since the last backup"
                             : "On My Mac backup is up to date")
                            .font(.callout.weight(.medium))
                        Text("Last backed up \(lastBackupAt.formatted(.relative(presentation: .named))) (\(lastBackupAt.formatted(date: .abbreviated, time: .shortened)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("On My Mac has not been backed up yet")
                            .font(.callout.weight(.medium))
                        Text("Create a manual backup or enable scheduled backups to protect your files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                (freshness.hasUnbackedUpChanges ? Color.orange : Color.green).opacity(0.08),
                in: RoundedRectangle(cornerRadius: 8)
            )
        }
    }

    private var scheduledBackupsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Scheduled Backups")
                        .font(.headline)
                    Text("Opt-in encrypted snapshots run automatically in the background via ATProtoDriveSyncAgent when files change.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("Enable Scheduled Backups", isOn: Binding(
                    get: { scheduleConfig.isEnabled && scheduleConfig.recoveryCodeConfirmed },
                    set: { newValue in
                        if newValue {
                            beginEnableScheduledBackups()
                        } else {
                            disableScheduledBackups()
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel("Enable Scheduled Backups")
            }

            if scheduleConfig.isEnabled && scheduleConfig.recoveryCodeConfirmed {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        Picker("Cadence", selection: Binding(
                            get: { scheduleConfig.cadence },
                            set: { cadence in
                                updateSchedule { $0.cadence = cadence }
                            }
                        )) {
                            ForEach(DriveBackupCadence.allCases) { cadence in
                                Text(cadence.displayLabel).tag(cadence)
                            }
                        }
                        .frame(maxWidth: 220)

                        Stepper(
                            "Keep last \(scheduleConfig.clampedRetentionLimit) scheduled \(scheduleConfig.clampedRetentionLimit == 1 ? "snapshot" : "snapshots")",
                            value: Binding(
                                get: { scheduleConfig.clampedRetentionLimit },
                                set: { limit in
                                    updateSchedule { $0.retentionLimit = limit }
                                }
                            ),
                            in: DriveScheduledBackupConfig.minRetentionLimit...DriveScheduledBackupConfig.maxRetentionLimit
                        )
                    }
                    .font(.callout)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Libraries")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 16) {
                            Toggle("On My Mac", isOn: Binding(
                                get: { scheduleConfig.targetLibraryIDs.contains(DriveScheduledBackupConfig.localLibraryID) },
                                set: { include in
                                    updateSchedule { config in
                                        if include {
                                            config.targetLibraryIDs.insert(DriveScheduledBackupConfig.localLibraryID)
                                        } else {
                                            config.targetLibraryIDs.remove(DriveScheduledBackupConfig.localLibraryID)
                                        }
                                    }
                                }
                            ))
                            if let accounts = accountStore?.accounts {
                                ForEach(accounts) { account in
                                    Toggle("My Drive · \(account.handle)", isOn: Binding(
                                        get: { scheduleConfig.targetLibraryIDs.contains(account.id) },
                                        set: { include in
                                            updateSchedule { config in
                                                if include {
                                                    config.targetLibraryIDs.insert(account.id)
                                                } else {
                                                    config.targetLibraryIDs.remove(account.id)
                                                }
                                            }
                                        }
                                    ))
                                }
                            }
                        }
                        .font(.callout)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Destination Folder")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(scheduleConfig.destinationFolderPath ?? "Backups on This Mac (Default Shelf)")
                                .font(.callout)
                                .foregroundStyle(scheduleConfig.destinationFolderPath == nil ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            if scheduleConfig.destinationFolderPath != nil {
                                Button("Use Default") {
                                    updateSchedule { $0.destinationFolderPath = nil }
                                }
                                .controlSize(.small)
                            }
                            Button("Choose Folder…") {
                                let panel = NSOpenPanel()
                                panel.canChooseFiles = false
                                panel.canChooseDirectories = true
                                panel.canCreateDirectories = true
                                panel.allowsMultipleSelection = false
                                panel.prompt = "Choose"
                                panel.message = "Choose a local folder for scheduled encrypted backups."
                                if panel.runModal() == .OK, let url = panel.url {
                                    let chosenPath = url.path
                                    updateSchedule { $0.destinationFolderPath = chosenPath }
                                }
                            }
                            .controlSize(.small)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            runScheduledBackupNow()
                        } label: {
                            if isRunningScheduledBackup {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Back Up Now", systemImage: "clock.arrow.circlepath")
                            }
                        }
                        .controlSize(.small)
                        .disabled(isRunningScheduledBackup || scheduleConfig.targetLibraryIDs.isEmpty)

                        if let lastRunAt = scheduleConfig.lastRunAt {
                            Text("Last scheduled check \(lastRunAt.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Manual .atdlock backups are never pruned automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let scheduleError = scheduleConfig.lastError, !scheduleError.isEmpty {
                        Text(scheduleError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(14)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var scheduledBackupSetupSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.title2)
                    .foregroundStyle(.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Save Your Scheduled Backup Recovery Code")
                        .font(.headline)
                    Text("This 40-character Labyrinth recovery code unlocks your scheduled .atdlock snapshots on any Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(pendingGeneratedCode)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))

                Button(copiedSetupCode ? "Copied to Clipboard" : "Copy Recovery Code", systemImage: copiedSetupCode ? "checkmark" : "doc.on.doc") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(pendingGeneratedCode, forType: .string)
                    copiedSetupCode = true
                }
                .controlSize(.small)
            }

            Toggle("I have saved this 40-character recovery code in a safe place", isOn: $confirmedCodeSaved)
                .font(.callout)

            Text("After confirmation, the key is stored in the shared macOS Keychain so ATProtoDriveSyncAgent can encrypt scheduled snapshots unattended.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") {
                    pendingGeneratedCode = ""
                    confirmedCodeSaved = false
                    copiedSetupCode = false
                    showingScheduleSetupSheet = false
                }
                Button("Enable Scheduled Backups") {
                    confirmAndEnableScheduledBackups()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!confirmedCodeSaved || pendingGeneratedCode.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 500)
    }

    private func beginEnableScheduledBackups() {
        do {
            problem = nil
            if scheduleConfig.recoveryCodeConfirmed,
               let existing = try scheduledKeyStore.recoveryCode(),
               !existing.isEmpty {
                updateSchedule {
                    $0.isEnabled = true
                    $0.recoveryCodeConfirmed = true
                }
                return
            }
            pendingGeneratedCode = try LabyrinthFrames.generateCode()
            confirmedCodeSaved = false
            copiedSetupCode = false
            showingScheduleSetupSheet = true
        } catch {
            problem = DriveBrowser.describe(error)
        }
    }

    private func confirmAndEnableScheduledBackups() {
        let codeToStore = pendingGeneratedCode
        guard confirmedCodeSaved, !codeToStore.isEmpty else { return }
        do {
            try scheduledKeyStore.setRecoveryCode(codeToStore)
            pendingGeneratedCode = ""
            confirmedCodeSaved = false
            copiedSetupCode = false
            showingScheduleSetupSheet = false
            updateSchedule {
                $0.recoveryCodeConfirmed = true
                $0.isEnabled = true
                $0.lastError = nil
            }
        } catch {
            problem = DriveBrowser.describe(error)
        }
    }

    private func disableScheduledBackups() {
        updateSchedule { $0.isEnabled = false }
    }

    private func updateSchedule(_ mutate: @escaping @Sendable (inout DriveScheduledBackupConfig) -> Void) {
        Task {
            do {
                let updated = try await sharedConfigStore.updateScheduledBackupConfig(mutate)
                scheduleConfig = updated
                DriveSignalLedger(root: sharedConfigStore.root).record(.configDidChange, scope: .global)
            } catch {
                problem = DriveBrowser.describe(error)
            }
        }
    }

    private func runScheduledBackupNow() {
        guard !isRunningScheduledBackup else { return }
        isRunningScheduledBackup = true
        problem = nil
        let runner = DriveScheduledBackupRunner(
            configStore: sharedConfigStore,
            keyStore: scheduledKeyStore,
            libraryRoot: library.disk.root
        )
        Task {
            defer { isRunningScheduledBackup = false }
            let outcome = await runner.runIfDue(force: true)
            scheduleConfig = sharedConfigStore.loadScheduledBackupConfig()
            if let errors = outcome?.errorsByLibrary, !errors.isEmpty {
                problem = errors.values.sorted().joined(separator: " ")
            }
            library.backupsChanged()
        }
    }

    private func refreshFreshness() async {
        do {
            let catalog = try await library.disk.load()
            let digest = DriveFormat.digest(try catalog.encoded())
            localFreshness = await library.backups.freshness(
                for: DriveScheduledBackupConfig.localLibraryID,
                currentRevision: catalog.revision,
                currentDigest: digest
            )
        } catch {
            localFreshness = nil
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
                Text(library.isSample ? "Backups in Temporary Library" : "Backups on This Mac")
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
                                HStack(spacing: 6) {
                                    Text(entry.url.lastPathComponent)
                                        .font(.body.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if entry.origin == .scheduled {
                                        Text("Scheduled")
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(.indigo)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.indigo.opacity(0.12), in: Capsule())
                                    }
                                }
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
                            Button("Move to Trash", systemImage: "trash", role: .destructive) {
                                entryToTrash = entry
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .help("Move to Trash")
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

    private var localRepositoryBackups: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Local Repository Backups")
                    .font(.headline)
                Text("These packages are unencrypted. They contain records and may omit referenced files. Export an encrypted copy before moving one off this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if store.packages.isEmpty {
                Text("No repository backups on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.packages.enumerated()), id: \.element.id) { index, package in
                        let report = store.verificationReports[package.id]
                        let isVerifying = store.verifyingPackageIDs.contains(package.id)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 12) {
                                Image(systemName: package.manifest.isSpaceBackup ? "externaldrive" : "globe")
                                    .font(.title3)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(package.manifest.displayTarget)
                                            .font(.body.weight(.medium))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text("·")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                        repositoryVerificationStatus(for: package, report: report, isVerifying: isVerifying)
                                    }
                                    HStack(spacing: 6) {
                                        Text(package.manifest.did)
                                            .font(.system(.caption, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text("·")
                                        Text(package.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        Text("·")
                                        Text("\(package.manifest.recordCount) \(package.manifest.recordCount == 1 ? "record" : "records")")
                                        if let rev = package.manifest.commitRev, !rev.isEmpty {
                                            Text("·")
                                            Text("rev \(rev)")
                                                .font(.system(.caption2, design: .monospaced))
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 10)
                                Button("Inspect Offline") {
                                    browsing = package
                                }
                                .controlSize(.small)
                                Menu {
                                    Button("Verify Integrity", systemImage: "checkmark.shield") {
                                        verifyRepositoryPackage(package, policy: .onlineCryptographic)
                                    }
                                    .disabled(isVerifying)

                                    Button("Verify Offline (Structure Only)", systemImage: "shield") {
                                        verifyRepositoryPackage(package, policy: .offlineStructuralOnly)
                                    }
                                    .disabled(isVerifying)

                                    Divider()

                                    Button("Encrypt Copy…", systemImage: "lock") {
                                        exporting = package
                                    }
                                    Button("Reveal in Finder", systemImage: "folder") {
                                        store.revealInFinder(package: package)
                                    }
                                    Button("Export Copy…", systemImage: "square.and.arrow.up") {
                                        Task {
                                            do {
                                                problem = nil
                                                _ = try await store.exportToFolder(package: package)
                                            } catch is CancellationError {
                                                return
                                            } catch {
                                                problem = error.localizedDescription
                                            }
                                        }
                                    }

                                    Divider()

                                    Button("Move to Trash", systemImage: "trash", role: .destructive) {
                                        packageToTrash = package
                                    }
                                } label: {
                                    Image(systemName: "ellipsis.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .help("More actions")
                            }

                            if let report, report.tier == .structurallyVerifiedOffline, !report.notices.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(report.notices, id: \.self) { notice in
                                        Label(notice, systemImage: "info.circle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .padding(.leading, 36)
                            }

                            if let report, !report.isValid, !report.issues.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(report.issues, id: \.self) { issue in
                                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                                            .font(.caption2)
                                            .foregroundStyle(.red)
                                    }
                                }
                                .padding(.leading, 36)
                            }
                        }
                        .padding(.vertical, 10)

                        if index < store.packages.count - 1 {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func verifyRepositoryPackage(
        _ package: BackupPackageSummary,
        policy: BackupVerificationPolicy
    ) {
        Task {
            do {
                problem = nil
                _ = try await store.verify(package: package, policy: policy)
            } catch is CancellationError {
                return
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func repositoryVerificationStatus(
        for package: BackupPackageSummary,
        report: BackupVerificationReport?,
        isVerifying: Bool
    ) -> some View {
        if isVerifying {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Verifying…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if let report {
            switch report.tier {
            case .cryptographicallyVerified where report.isValid:
                Label("Verified", systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            case .structurallyVerifiedOffline where report.isValid:
                Label("Offline Intact", systemImage: "checkmark.shield")
                    .font(.caption)
                    .foregroundStyle(.orange)
            default:
                Label("Integrity Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } else if package.manifest.isCryptographicallyVerifiedInManifest {
            Label("Verified", systemImage: "checkmark.seal")
                .font(.caption)
                .foregroundStyle(.green)
        } else if package.manifest.effectiveVerificationTier == .structurallyVerifiedOffline {
            Label("Offline Structural", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
