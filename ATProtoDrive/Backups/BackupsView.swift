//
//  BackupsView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Petrel
import SwiftUI

@MainActor @Observable
private final class BackupsFind {
    private(set) var request = 0
    @ObservationIgnored lazy var action = BrowserFocusSearchAction { [weak self] in
        self?.request &+= 1
    }
}

public struct BackupsView: View {
    public typealias RegisterTransferHandler = @MainActor @Sendable (
        _ title: String,
        _ subtitle: String?,
        _ accountDIDs: Set<String>,
        _ work: @escaping @Sendable (@escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL?
    ) -> Void

    public enum ScopeFilter: String, CaseIterable, Identifiable, Sendable {
        case thisAccount = "This Account"
        case allLocal = "All Local"

        public var id: String { rawValue }
    }

    private struct BrowseRequest: Identifiable {
        let id = UUID()
        let package: BackupPackageSummary
        let compareMode: Bool?
    }

    public let accountDID: String?
    public let backupStore: BackupStore
    public let onRegisterTransfer: RegisterTransferHandler?
    public let refreshToken: Int
    public let embedsInHub: Bool
    public let onSelectAccountDID: (@MainActor (String?) -> Void)?

    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(DriveLibrary.self) private var environmentDriveLibrary: DriveLibrary?
    @Environment(TransferQueue.self) private var environmentTransferQueue: TransferQueue?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let explicitDriveLibrary: DriveLibrary?
    private let explicitTransferQueue: TransferQueue?

    @State private var selectedAccountDID: String?
    @State private var encryptedExport: BackupPackageSummary?
    @State private var scopeFilter: ScopeFilter = .allLocal
    @State private var searchQuery: String = ""
    @State private var find = BackupsFind()
    @FocusState private var isSearchFocused: Bool
    @State private var browsing: BrowseRequest?
    @State private var showingSpaceBackupStrip = false
    @State private var packageToTrash: BackupPackageSummary?
    @State private var hoveredPackageID: UUID?
    @State private var actionError: String?
    @State private var localBusyMessage: String?
    @State private var transientStatus: String?
    @State private var transientStatusTask: Task<Void, Never>?

    public init(
        accountDID: String? = nil,
        backupStore: BackupStore,
        onRegisterTransfer: RegisterTransferHandler? = nil,
        refreshToken: Int = 0,
        embedsInHub: Bool = false,
        transferQueue: TransferQueue? = nil,
        onSelectAccountDID: (@MainActor (String?) -> Void)? = nil
    ) {
        self.init(
            accountDID: accountDID,
            backupStore: backupStore,
            onRegisterTransfer: onRegisterTransfer,
            refreshToken: refreshToken,
            embedsInHub: embedsInHub,
            driveLibrary: nil,
            transferQueue: transferQueue,
            onSelectAccountDID: onSelectAccountDID
        )
    }

    init(
        accountDID: String? = nil,
        backupStore: BackupStore,
        onRegisterTransfer: RegisterTransferHandler? = nil,
        refreshToken: Int = 0,
        embedsInHub: Bool = false,
        driveLibrary: DriveLibrary?,
        transferQueue: TransferQueue? = nil,
        onSelectAccountDID: (@MainActor (String?) -> Void)? = nil
    ) {
        self.accountDID = accountDID
        self.backupStore = backupStore
        self.onRegisterTransfer = onRegisterTransfer
        self.refreshToken = refreshToken
        self.embedsInHub = embedsInHub
        self.explicitDriveLibrary = driveLibrary
        self.explicitTransferQueue = transferQueue
        self.onSelectAccountDID = onSelectAccountDID
        self._selectedAccountDID = State(initialValue: accountDID)
    }

    private var connectedAccounts: [AccountStore.Account] {
        accountStore?.accounts ?? []
    }

    private var effectiveAccountDID: String? {
        if let selectedAccountDID, !selectedAccountDID.isEmpty {
            return selectedAccountDID
        }
        return connectedAccounts.first?.id
    }

    private var account: AccountStore.Account? {
        effectiveAccountDID.flatMap { accountStore?.account(for: $0) }
    }

    private var allAccountPackages: [BackupPackageSummary] {
        guard let did = effectiveAccountDID else { return [] }
        return backupStore.packages(forAccountDID: did)
    }

    private var allOtherLocalPackages: [BackupPackageSummary] {
        guard let did = effectiveAccountDID else { return backupStore.packages }
        return backupStore.otherPackages(excludingAccountDID: did)
    }

    private var accountPackages: [BackupPackageSummary] {
        filterPackages(allAccountPackages)
    }

    private var otherLocalPackages: [BackupPackageSummary] {
        filterPackages(allOtherLocalPackages)
    }

    private var accountSelectionBinding: Binding<String> {
        Binding(
            get: { effectiveAccountDID ?? "" },
            set: { newValue in
                let normalized = newValue.isEmpty ? nil : newValue
                selectedAccountDID = normalized
            }
        )
    }

    private var canFocusSearch: Bool {
        browsing == nil
            && !showingSpaceBackupStrip
            && packageToTrash == nil
            && actionError == nil
            && encryptedExport == nil
    }

    private func filterPackages(_ source: [BackupPackageSummary]) -> [BackupPackageSummary] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return source }
        return source.filter { package in
            let manifest = package.manifest
            return manifest.displayTarget.localizedStandardContains(trimmed)
                || manifest.did.localizedStandardContains(trimmed)
                || manifest.originLabel.localizedStandardContains(trimmed)
                || (manifest.handle?.localizedStandardContains(trimmed) ?? false)
                || (manifest.commitRev?.localizedStandardContains(trimmed) ?? false)
                || manifest.carSHA256.localizedStandardContains(trimmed)
                || (manifest.isSpaceBackup ? "STAR" : "CAR").localizedStandardContains(trimmed)
        }
    }

    public var body: some View {
        Group {
            if let browsing {
                LocalBackupBrowserView(
                    package: browsing.package,
                    backupStore: backupStore,
                    service: backupStore.service,
                    initialCompareMode: browsing.compareMode,
                    onBack: {
                        self.browsing = nil
                    }
                )
            } else {
                backupsListContent
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle("Backups & Recovery")
        .task(id: "\(effectiveAccountDID ?? "none")-\(refreshToken)") {
            await backupStore.reload()
        }
        .onChange(of: accountDID) { _, newValue in
            selectedAccountDID = newValue
            browsing = nil
        }
        .onChange(of: selectedAccountDID) { _, newValue in
            browsing = nil
            onSelectAccountDID?(newValue)
        }
        .onDisappear {
            transientStatusTask?.cancel()
            transientStatusTask = nil
        }
        .sheet(item: $encryptedExport) { package in
            if let activeLibrary = explicitDriveLibrary ?? environmentDriveLibrary,
               let activeQueue = explicitTransferQueue ?? environmentTransferQueue {
                DriveArchiveSheet(
                    source: .repository(package, backupStore.service),
                    library: activeLibrary,
                    store: backupStore,
                    queue: activeQueue
                )
            }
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
                        try await backupStore.trash(package: package)
                        if browsing?.package.id == package.id {
                            browsing = nil
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { package in
            Text(
                "Move \"\(package.packageURL.lastPathComponent)\" to the macOS Trash? This only removes the local backup package on this Mac and does not modify your remote repository."
            )
        }
        .alert(
            "Backup Action Error",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            if let actionError {
                Text(actionError)
            }
        }
    }

    private var backupsListContent: some View {
        VStack(spacing: 0) {
            workspaceHeader
            Divider()

            if showingSpaceBackupStrip, let account, let accountStore {
                InlineSpaceBackupTargetBar(
                    account: account,
                    spaceModel: accountStore.spaceModel(for: account.id),
                    isBackupInProgress: backupStore.isCreatingBackup,
                    onCancel: {
                        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                            showingSpaceBackupStrip = false
                        }
                    },
                    onStartBackup: { space, repo in
                        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                            showingSpaceBackupStrip = false
                        }
                        startSpaceBackup(space: space, repo: repo, account: account)
                    }
                )
                .id(account.id)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                Divider()
            }

            unencryptedNoticeBanner
            Divider()

            if backupStore.isCreatingBackup || localBusyMessage != nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(localBusyMessage ?? "Creating verified backup package…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                .padding(.vertical, 8)
                .background(DriveTheme.subtleSurfaceFill)
                Divider()
            }

            if let storeError = backupStore.error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(storeError)
                        .font(.caption)
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                    Spacer()
                    Button("Dismiss") {
                        backupStore.clearError()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                .padding(.vertical, 8)
                .driveBannerSurface(tint: DriveTheme.destructiveRed, cornerRadius: 0)
                Divider()
            }

            if backupStore.isLoading && backupStore.packages.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Scanning local backups…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visiblePackagesIsEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        if !accountPackages.isEmpty {
                            backupSection(
                                title: "Account Snapshots",
                                packages: accountPackages
                            )
                        }

                        if (effectiveAccountDID == nil || scopeFilter == .allLocal) && !otherLocalPackages.isEmpty {
                            backupSection(
                                title: effectiveAccountDID == nil ? "Local Repository Snapshots" : "Other Local Snapshots",
                                packages: otherLocalPackages
                            )
                        }
                    }
                    .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                    .padding(.vertical, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func backupSection(title: String, packages: [BackupPackageSummary]) -> some View {
        let totalBytes = packages.reduce(Int64(0)) { $0 + $1.manifest.carByteCount }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                Text("\(packages.count) \(packages.count == 1 ? "snapshot" : "snapshots") · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
            }

            VStack(spacing: 0) {
                ForEach(Array(packages.enumerated()), id: \.element.id) { index, package in
                    backupRow(package)
                    if index < packages.count - 1 {
                        Divider()
                            .padding(.leading, 48)
                    }
                }
            }
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        }
    }

    private var visiblePackagesIsEmpty: Bool {
        if effectiveAccountDID == nil {
            return otherLocalPackages.isEmpty
        }
        switch scopeFilter {
        case .thisAccount:
            return accountPackages.isEmpty
        case .allLocal:
            return accountPackages.isEmpty && otherLocalPackages.isEmpty
        }
    }

    private var unencryptedNoticeBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.open.trianglebadge.exclamationmark")
                .foregroundStyle(DriveTheme.conflictAmber)
            Text("Unencrypted format (.atprotodrivebackup): Repository and Space snapshots are stored unencrypted on this Mac. Use Encrypt Copy… to create an encrypted .atdlock archive before moving a copy off this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 8)
        .driveBannerSurface(tint: DriveTheme.conflictAmber, cornerRadius: 0)
    }

    private var workspaceHeader: some View {
        let missingSelectedDID: String? = {
            guard let did = effectiveAccountDID,
                  !connectedAccounts.contains(where: { $0.id == did }) else { return nil }
            return did
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Repository Snapshots")
                        .font(.title2.bold())
                    Text("Create and inspect verified CAR & STAR .atprotodrivebackup packages for any connected account.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .layoutPriority(1)

                Spacer(minLength: 8)

                if !connectedAccounts.isEmpty || missingSelectedDID != nil {
                    Picker("Account", selection: accountSelectionBinding) {
                        ForEach(connectedAccounts, id: \.id) { connected in
                            Text(connected.handle.isEmpty ? connected.id : "@\(connected.handle)")
                                .tag(connected.id)
                        }
                        if let missingSelectedDID {
                            Text(missingSelectedDID).tag(missingSelectedDID)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 180)
                    .help("Choose target account for repository and Space snapshots")
                    .accessibilityIdentifier("backups.accountSelector")
                }

                Button {
                    startPublicBackup()
                } label: {
                    Label("Back Up Repo", systemImage: "arrow.down.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(backupStore.isCreatingBackup || effectiveAccountDID == nil)
                .help("Create an unencrypted .atprotodrivebackup snapshot of the selected account's public repository")

                Button {
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        showingSpaceBackupStrip.toggle()
                    }
                } label: {
                    Label("Back Up Space…", systemImage: "externaldrive.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(backupStore.isCreatingBackup || account == nil)
                .help("Create an unencrypted .atprotodrivebackup snapshot of a permissioned Space")

                Button {
                    Task { await backupStore.reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(backupStore.isLoading)
                .help("Refresh Repository Snapshots")
                .accessibilityLabel("Refresh Repository Snapshots")
            }

            HStack(spacing: 10) {
                if effectiveAccountDID != nil {
                    Picker("Filter", selection: $scopeFilter) {
                        Text("This Account (\(allAccountPackages.count))").tag(ScopeFilter.thisAccount)
                        Text("All Local (\(backupStore.packages.count))").tag(ScopeFilter.allLocal)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 244)
                }

                if let transientStatus {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.encryptedGreen)
                        Text(transientStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("Filter DIDs, handles, revs, SHA-256…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .focused($isSearchFocused)
                        .onExitCommand {
                            searchQuery = ""
                            isSearchFocused = false
                        }
                    if !searchQuery.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            searchQuery = ""
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 9)
                .frame(minWidth: 160, idealWidth: 230, maxWidth: 280)
                .background(DriveTheme.elevatedControlFill, in: .capsule)
                .overlay(Capsule().strokeBorder(isSearchFocused ? DriveTheme.systemAccent : .clear, lineWidth: 2))
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 12)
        .driveChromeBackground(.header)
        .focusedSceneValue(\.browserFocusSearchAction, canFocusSearch ? find.action : nil)
        .onChange(of: find.request) { _, _ in
            guard canFocusSearch else { return }
            isSearchFocused = true
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView {
                Label("No Matching Snapshots", systemImage: "magnifyingglass")
            } description: {
                Text("No local repository snapshots matched “\(searchQuery)”.")
            } actions: {
                Button("Clear Filter") {
                    searchQuery = ""
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No Repository Snapshots Yet", systemImage: "archivebox")
            } description: {
                Text(
                    effectiveAccountDID == nil
                        ? "Connect an ATProto account to create verified offline .atprotodrivebackup snapshots of public repositories or permissioned Spaces."
                        : "Create a verified offline .atprotodrivebackup snapshot of your public repository or any permissioned Space. Snapshots are unencrypted and can be promoted to encrypted .atdlock archives with Encrypt Copy…."
                )
            } actions: {
                HStack(spacing: 10) {
                    Button("Back Up Public Repository") {
                        startPublicBackup()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(backupStore.isCreatingBackup || effectiveAccountDID == nil)

                    Button("Back Up Space…") {
                        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                            showingSpaceBackupStrip = true
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(backupStore.isCreatingBackup || account == nil)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func backupRow(_ package: BackupPackageSummary) -> some View {
        let report = backupStore.verificationReports[package.id]
        let isVerifying = backupStore.verifyingPackageIDs.contains(package.id)
        let isHovered = hoveredPackageID == package.id
        let canCompare = backupStore.timelinePackages(matching: package).count > 1
        let formatBadge = package.manifest.isSpaceBackup ? "STAR" : "CAR"
        let shortSHA = String(package.manifest.carSHA256.prefix(10))

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: package.manifest.isSpaceBackup ? "externaldrive.fill" : "globe")
                    .font(.title3)
                    .foregroundStyle(
                        package.manifest.isSpaceBackup
                            ? AnyShapeStyle(DriveTheme.vaultIndigoGradient)
                            : AnyShapeStyle(DriveTheme.folderCyanGradient)
                    )
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(package.manifest.displayTarget)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(formatBadge)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .driveRecessedSurface(cornerRadius: 4, bordered: false)

                        verificationStatus(for: package, report: report, isVerifying: isVerifying)
                    }

                    HStack(spacing: 6) {
                        Text(package.manifest.isSpaceBackup ? "Writer: \(package.manifest.did)" : package.manifest.did)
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

                        if let rev = package.manifest.commitRev, !rev.isEmpty {
                            Text("·").foregroundStyle(.tertiary)
                            Text("rev \(rev)")
                                .font(.system(.caption2, design: .monospaced))
                        }

                        if !shortSHA.isEmpty {
                            Text("·").foregroundStyle(.tertiary)
                            Button {
                                copyToPasteboard(package.manifest.carSHA256, notice: "Copied SHA-256 digest")
                            } label: {
                                Text("sha256:\(shortSHA)…")
                                    .font(.system(.caption2, design: .monospaced))
                            }
                            .buttonStyle(.plain)
                            .help("Click to copy full SHA-256: \(package.manifest.carSHA256)")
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
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if canCompare {
                        Button {
                            browsing = BrowseRequest(package: package, compareMode: true)
                        } label: {
                            Label("Compare", systemImage: "arrow.left.arrow.right")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Compare against another snapshot")
                    }

                    Button {
                        backupStore.revealInFinder(package: package)
                    } label: {
                        Image(systemName: "folder")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Reveal in Finder")
                    .accessibilityLabel("Reveal \(package.manifest.displayTarget) in Finder")

                    Button {
                        exportCopy(package)
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Export Copy…")
                    .accessibilityLabel("Export copy of \(package.manifest.displayTarget)")

                    Button {
                        encryptedExport = package
                    } label: {
                        Image(systemName: "lock")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Encrypt Copy…")
                    .accessibilityLabel("Encrypt copy of \(package.manifest.displayTarget)")

                    Menu {
                        Button {
                            Task { await verifyPackage(package, policy: .onlineCryptographic) }
                        } label: {
                            Label("Verify Integrity (Online)", systemImage: "checkmark.shield")
                        }
                        .disabled(isVerifying)

                        Button {
                            Task { await verifyPackage(package, policy: .offlineStructuralOnly) }
                        } label: {
                            Label("Verify Offline (Structure Only)", systemImage: "shield")
                        }
                        .disabled(isVerifying)

                        Divider()

                        if canCompare {
                            Button {
                                browsing = BrowseRequest(package: package, compareMode: true)
                            } label: {
                                Label("Compare Snapshots", systemImage: "arrow.left.arrow.right")
                            }
                        }

                        Button {
                            encryptedExport = package
                        } label: {
                            Label("Encrypt Copy…", systemImage: "lock")
                        }

                        Button {
                            backupStore.revealInFinder(package: package)
                        } label: {
                            Label("Reveal in Finder", systemImage: "folder")
                        }

                        Button {
                            exportCopy(package)
                        } label: {
                            Label("Export Copy…", systemImage: "square.and.arrow.up")
                        }

                        Button {
                            copyToPasteboard(package.manifest.carSHA256, notice: "Copied SHA-256 digest")
                        } label: {
                            Label("Copy Archive SHA-256", systemImage: "doc.on.doc")
                        }

                        Divider()

                        Button(role: .destructive) {
                            packageToTrash = package
                        } label: {
                            Label("Move to Trash", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Backup actions")
                    .accessibilityLabel("Backup actions")
                }
            }

            if let report, report.tier == .structurallyVerifiedOffline, !report.notices.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.notices, id: \.self) { notice in
                        Label(notice, systemImage: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                }
                .padding(.leading, 36)
            }

            if let report, !report.isValid, !report.issues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(report.issues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }
                }
                .padding(.leading, 36)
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
            Button {
                browsing = BrowseRequest(package: package, compareMode: false)
            } label: {
                Label("Inspect Offline", systemImage: "doc.text.magnifyingglass")
            }

            if canCompare {
                Button {
                    browsing = BrowseRequest(package: package, compareMode: true)
                } label: {
                    Label("Compare Snapshots", systemImage: "arrow.left.arrow.right")
                }
            }

            Button {
                Task { await verifyPackage(package, policy: .onlineCryptographic) }
            } label: {
                Label("Verify Integrity (Online)", systemImage: "checkmark.shield")
            }

            Button {
                Task { await verifyPackage(package, policy: .offlineStructuralOnly) }
            } label: {
                Label("Verify Offline (Structure Only)", systemImage: "shield")
            }

            Divider()

            Button {
                backupStore.revealInFinder(package: package)
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }

            Button("Encrypt Copy…", systemImage: "lock") { encryptedExport = package }

            Button {
                exportCopy(package)
            } label: {
                Label("Export Copy…", systemImage: "square.and.arrow.up")
            }

            Button {
                copyToPasteboard(package.manifest.carSHA256, notice: "Copied SHA-256 digest")
            } label: {
                Label("Copy Archive SHA-256", systemImage: "doc.on.doc")
            }

            Divider()

            Button(role: .destructive) {
                packageToTrash = package
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func verificationStatus(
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
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.encryptedGreen)
            case .structurallyVerifiedOffline where report.isValid:
                Label("Offline Intact", systemImage: "checkmark.shield")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.conflictAmber)
            default:
                Label("Integrity Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
        } else if package.manifest.isCryptographicallyVerifiedInManifest {
            Label("Verified", systemImage: "checkmark.seal")
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.encryptedGreen)
        } else if package.manifest.effectiveVerificationTier == .structurallyVerifiedOffline {
            Label("Offline Structural", systemImage: "checkmark.shield")
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.conflictAmber)
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Actions

    private func exportCopy(_ package: BackupPackageSummary) {
        Task {
            do {
                if let url = try await backupStore.exportToFolder(package: package) {
                    showTransientStatus("Exported \(url.lastPathComponent)")
                }
            } catch is CancellationError {
                return
            } catch {
                actionError = error.localizedDescription
            }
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

    private func startPublicBackup() {
        guard let targetDID = effectiveAccountDID else { return }
        let knownHandle = account?.handle
        let store = backupStore
        let title = "Public Repo Backup"
        let subtitle = knownHandle.map { "@\($0)" } ?? targetDID

        let work: @Sendable (@escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL? = { progress in
            let resolved = try await DIDDocumentPDSResolver.shared.resolvePDS(for: targetDID)
            let summary = try await store.createPublicBackup(
                did: resolved.did,
                handle: (knownHandle?.isEmpty == false) ? knownHandle : resolved.declaredHandle,
                pdsURL: resolved.pdsURL,
                progressHandler: progress
            )
            return summary.packageURL
        }

        if let onRegisterTransfer {
            onRegisterTransfer(title, subtitle, Set([targetDID]), work)
        } else {
            Task {
                localBusyMessage = "Backing up public repository for \(subtitle)…"
                defer { localBusyMessage = nil }
                do {
                    _ = try await work { _, _ in }
                } catch is CancellationError {
                    return
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func startSpaceBackup(space: SpaceItem, repo: RepoEntry, account: AccountStore.Account) {
        let store = backupStore
        let title = "Space Backup: \(space.skey)"
        let subtitle = "\(space.ref.uriString()) (\(repo.did))"

        let work: @Sendable (@escaping @Sendable (Int64, Int64?) -> Void) async throws -> URL? = { progress in
            let summary = try await store.createSpaceBackup(
                space: space,
                repo: repo,
                account: account,
                progressHandler: progress
            )
            return summary.packageURL
        }

        if let onRegisterTransfer {
            onRegisterTransfer(title, subtitle, Set([account.id]), work)
        } else {
            Task {
                localBusyMessage = "Backing up Space \"\(space.skey)\"…"
                defer { localBusyMessage = nil }
                do {
                    _ = try await work { _, _ in }
                } catch is CancellationError {
                    return
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func verifyPackage(
        _ package: BackupPackageSummary,
        policy: BackupVerificationPolicy = .onlineCryptographic
    ) async {
        do {
            _ = try await backupStore.verify(package: package, policy: policy)
        } catch {
            actionError = error.localizedDescription
        }
    }
}

// MARK: - Inline Space Backup Target Strip

private struct InlineSpaceBackupTargetBar: View {
    let account: AccountStore.Account
    let spaceModel: SpaceListModel
    let isBackupInProgress: Bool
    let onCancel: () -> Void
    let onStartBackup: (_ space: SpaceItem, _ repo: RepoEntry) -> Void

    @State private var selectedSpaceID: SpaceItem.ID?
    @State private var detailModel = SpaceDetailModel()
    @State private var selectedWriterDID = ""

    private var selectedSpace: SpaceItem? {
        guard let selectedSpaceID else { return nil }
        return spaceModel.spaces.first(where: { $0.id == selectedSpaceID })
    }

    private var availableWriters: [RepoEntry] {
        if !detailModel.repos.isEmpty {
            return detailModel.repos
        }
        if let space = selectedSpace {
            if let own = space.ownRepoEntry {
                return [own]
            }
            return [RepoEntry(did: account.id, rev: space.repoRev ?? "", hash: space.repoDataHash ?? "")]
        }
        return []
    }

    private var selectedRepo: RepoEntry? {
        if let match = availableWriters.first(where: { $0.did == selectedWriterDID }) {
            return match
        }
        return availableWriters.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)

                Text("Back Up Permissioned Space")
                    .font(.headline)

                if spaceModel.isLoading {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer(minLength: 8)

                Button {
                    Task {
                        await spaceModel.load(account: account)
                        if selectedSpaceID == nil {
                            selectedSpaceID = spaceModel.spaces.first?.id
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(spaceModel.isLoading)
                .help("Refresh Spaces")
                .accessibilityLabel("Refresh Spaces")

                Button("Cancel", role: .cancel) {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button("Start Backup") {
                    guard let space = selectedSpace, let repo = selectedRepo else { return }
                    onStartBackup(space, repo)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
                .disabled(isBackupInProgress || selectedSpace == nil || selectedRepo == nil)
            }

            if spaceModel.isLoading && spaceModel.spaces.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading Spaces for @\(account.handle)…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if spaceModel.spaces.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "square.stack.3d.up")
                        .foregroundStyle(.secondary)
                    Text("No permissioned Spaces were found for this account yet. Open or create a Space first, or refresh.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    HStack(spacing: 6) {
                        Text("Space")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker("Space", selection: $selectedSpaceID) {
                            ForEach(spaceModel.spaces) { space in
                                Text("\(space.skey) — \(space.spaceType)")
                                    .tag(Optional(space.id))
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(maxWidth: 280)
                    }

                    if selectedSpace != nil {
                        HStack(spacing: 6) {
                            Text("Writer")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            if detailModel.isLoading {
                                HStack(spacing: 5) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text("Loading writers…")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } else if availableWriters.count > 1 {
                                Picker("Writer Repository", selection: $selectedWriterDID) {
                                    ForEach(availableWriters) { writer in
                                        Text(writer.did == account.id ? "\(writer.did) (Your Repo)" : writer.did)
                                            .tag(writer.did)
                                    }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .frame(maxWidth: 320)
                            } else if let onlyWriter = availableWriters.first {
                                Text(onlyWriter.did == account.id ? "\(onlyWriter.did) (Your Repo)" : onlyWriter.did)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }

                if let space = selectedSpace {
                    Text(space.ref.uriString())
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }

            if let listError = spaceModel.error {
                Label(listError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }

            if let detailError = detailModel.error {
                Label(detailError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.conflictAmber)
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 12)
        .background(DriveTheme.subtleSurfaceFill)
        .onExitCommand {
            onCancel()
        }
        .task(id: account.id) {
            if spaceModel.spaces.isEmpty {
                await spaceModel.load(account: account)
            }
            if selectedSpaceID == nil {
                selectedSpaceID = spaceModel.spaces.first?.id
            }
        }
        .task(id: selectedSpaceID) {
            guard let space = selectedSpace else { return }
            selectedWriterDID = account.id
            await detailModel.load(space: space, account: account)
            if !detailModel.repos.contains(where: { $0.did == selectedWriterDID }),
               let first = detailModel.repos.first {
                selectedWriterDID = first.did
            }
        }
    }
}
