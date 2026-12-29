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

    private struct BackupRequest: Identifiable {
        let id = UUID()
        let source: DriveArchive.Source
    }

    private struct RecoveryRequest: Identifiable {
        let id = UUID()
        let url: URL?
    }

    private struct BrowseRequest: Identifiable {
        let id = UUID()
        let package: BackupPackageSummary
        let compareMode: Bool?
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var exporting: BackupPackageSummary?
    @State private var browsing: BrowseRequest?
    @State private var creating: BackupRequest?
    @State private var recovering: RecoveryRequest?
    @State private var backups = [DriveBackupShelf.Entry]()
    @State private var listingProblem: String?
    @State private var problem: String?
    @State private var isDropTargeted = false
    @State private var hoveredBackupID: URL?
    @State private var hoveredPackageID: UUID?
    @State private var transientStatus: String?
    @State private var transientStatusTask: Task<Void, Never>?

    private var totalArchiveBytes: Int64 {
        backups.reduce(0) { $0 + $1.size }
    }

    var body: some View {
        Group {
            if let browsing {
                LocalBackupBrowserView(
                    package: browsing.package,
                    backupStore: store,
                    service: store.service,
                    initialCompareMode: browsing.compareMode,
                    onBack: { self.browsing = nil }
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        headerSection
                        actionStrip
                        dropVerifyStage
                        secondaryLinksRow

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
                        Divider()
                        localRepositoryBackups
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
        }
        .navigationTitle("Backups")
        .task { await store.reload() }
        .task(id: library.backupGeneration) {
            do {
                backups = try await library.backups.list()
                listingProblem = nil
            } catch is CancellationError {}
            catch { listingProblem = DriveBrowser.describe(error) }
        }
        .onChange(of: scenePhase) { if scenePhase == .active { library.backupsChanged() } }
        .onDisappear {
            transientStatusTask?.cancel()
            transientStatusTask = nil
        }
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
                Text("Encrypted Backups")
                    .font(.title2.bold())
                Text("Recover files on any Mac with an .atdlock backup and its Labyrinth recovery code.")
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
        Button {
            Task {
                do {
                    problem = nil
                    creating = try await BackupRequest(source: .drive(library.disk.load(), library.disk))
                } catch { problem = DriveBrowser.describe(error) }
            }
        } label: {
            Label("Back Up Local Files…", systemImage: "lock.doc.fill")
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)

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
                creating = BackupRequest(source: .finder(panel.urls))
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
                Text(library.isSample ? "Backups in Temporary Library" : "Backups on This Mac")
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
                .help("Refresh encrypted backups")
            }

            Text("Choose Other Locations when saving to keep an encrypted copy here. Keep a second copy on another device in case you lose this Mac.")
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
            Divider()
            Button("Copy Filename", systemImage: "doc.on.doc") {
                copyToPasteboard(entry.url.lastPathComponent, notice: "Copied backup filename")
            }
        }
    }

    // MARK: - Local Repository Backups

    private var localRepositoryBackups: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Local Repository Backups")
                    .font(.headline)
                if !store.packages.isEmpty {
                    Text("\(store.packages.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await store.reload() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(store.isLoading)
                .help("Refresh repository backups")
            }

            Text("These .atprotodrivebackup packages are unencrypted. They contain records and may omit referenced files. Export an encrypted copy before moving one off this Mac.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if store.packages.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "archivebox")
                        .foregroundStyle(.tertiary)
                    Text("No repository backups on this Mac.")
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
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(store.packages.enumerated()), id: \.element.id) { index, package in
                        repositoryPackageRow(package)
                        if index < store.packages.count - 1 {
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

    private func repositoryPackageRow(_ package: BackupPackageSummary) -> some View {
        let isHovered = hoveredPackageID == package.id
        let canCompare = store.timelinePackages(matching: package).count > 1
        let report = store.verificationReports[package.id]
        let formatBadge = package.manifest.isSpaceBackup ? "STAR" : "CAR"
        let shortHash = String(package.manifest.carSHA256.prefix(10))

        return HStack(spacing: 12) {
            Image(systemName: package.manifest.isSpaceBackup ? "externaldrive.fill" : "globe")
                .font(.title3)
                .foregroundStyle(
                    package.manifest.isSpaceBackup
                        ? AnyShapeStyle(DriveTheme.vaultIndigoGradient)
                        : AnyShapeStyle(DriveTheme.folderCyanGradient)
                )
                .frame(width: 26, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(package.manifest.displayTarget)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(formatBadge)
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))

                    repositoryVerificationBadge(for: package, report: report)
                }

                HStack(spacing: 6) {
                    Text(package.manifest.did)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("·").foregroundStyle(.tertiary)
                    Text(package.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(package.manifest.recordCount) \(package.manifest.recordCount == 1 ? "record" : "records")")
                    Text("·").foregroundStyle(.tertiary)
                    Text(ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file))
                        .font(.system(.caption, design: .monospaced))
                    if !shortHash.isEmpty {
                        Text("·").foregroundStyle(.tertiary)
                        Text("sha256:\(shortHash)…")
                            .font(.system(.caption2, design: .monospaced))
                            .help("SHA-256: \(package.manifest.carSHA256)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                Button("Inspect") {
                    browsing = BrowseRequest(package: package, compareMode: false)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if canCompare {
                    Button {
                        browsing = BrowseRequest(package: package, compareMode: true)
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Compare with another snapshot")
                    .accessibilityLabel("Compare snapshots for \(package.manifest.displayTarget)")
                }

                Button {
                    store.revealInFinder(package: package)
                } label: {
                    Image(systemName: "folder")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal \(package.manifest.displayTarget) backup in Finder")

                Button {
                    exporting = package
                } label: {
                    Image(systemName: "lock")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Encrypt Copy…")
                .accessibilityLabel("Encrypt copy of \(package.manifest.displayTarget)")

                Menu {
                    Button("Inspect Offline", systemImage: "doc.text.magnifyingglass") {
                        browsing = BrowseRequest(package: package, compareMode: false)
                    }
                    if canCompare {
                        Button("Compare Snapshots", systemImage: "arrow.left.arrow.right") {
                            browsing = BrowseRequest(package: package, compareMode: true)
                        }
                    }
                    Divider()
                    Button("Encrypt Copy…", systemImage: "lock") {
                        exporting = package
                    }
                    Button("Export Copy…", systemImage: "square.and.arrow.up") {
                        Task {
                            do {
                                if let exported = try await store.exportToFolder(package: package) {
                                    showTransientStatus("Exported \(exported.lastPathComponent)")
                                }
                            } catch is CancellationError {
                                return
                            } catch {
                                problem = error.localizedDescription
                            }
                        }
                    }
                    Button("Reveal in Finder", systemImage: "folder") {
                        store.revealInFinder(package: package)
                    }
                    Button("Copy Archive SHA-256", systemImage: "doc.on.doc") {
                        copyToPasteboard(package.manifest.carSHA256, notice: "Copied SHA-256 digest")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")
                .accessibilityLabel("Backup actions")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
        .background(isHovered ? DriveTheme.hoverFill : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredPackageID = package.id
            } else if hoveredPackageID == package.id {
                hoveredPackageID = nil
            }
        }
        .onTapGesture(count: 2) {
            browsing = BrowseRequest(package: package, compareMode: false)
        }
        .contextMenu {
            Button("Inspect Offline", systemImage: "doc.text.magnifyingglass") {
                browsing = BrowseRequest(package: package, compareMode: false)
            }
            if canCompare {
                Button("Compare Snapshots", systemImage: "arrow.left.arrow.right") {
                    browsing = BrowseRequest(package: package, compareMode: true)
                }
            }
            Button("Encrypt Copy…", systemImage: "lock") {
                exporting = package
            }
            Button("Reveal in Finder", systemImage: "folder") {
                store.revealInFinder(package: package)
            }
            Button("Copy Archive SHA-256", systemImage: "doc.on.doc") {
                copyToPasteboard(package.manifest.carSHA256, notice: "Copied SHA-256 digest")
            }
        }
    }

    @ViewBuilder
    private func repositoryVerificationBadge(
        for package: BackupPackageSummary,
        report: BackupVerificationReport?
    ) -> some View {
        if let report {
            switch report.tier {
            case .cryptographicallyVerified where report.isValid:
                Label("Verified", systemImage: "checkmark.seal.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.encryptedGreen)
            case .structurallyVerifiedOffline where report.isValid:
                Label("Offline Intact", systemImage: "checkmark.shield")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
            default:
                Label("Integrity Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
        } else if package.manifest.isCryptographicallyVerifiedInManifest {
            Label("Verified", systemImage: "checkmark.seal")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.encryptedGreen)
        } else if package.manifest.effectiveVerificationTier == .structurallyVerifiedOffline {
            Label("Offline Structural", systemImage: "checkmark.shield")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func copyToPasteboard(_ value: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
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
