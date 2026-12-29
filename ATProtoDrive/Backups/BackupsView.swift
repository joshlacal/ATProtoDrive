//
//  BackupsView.swift
//  ATProtoDrive
//

import Foundation
import Petrel
import SwiftUI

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

    public let accountDID: String
    public let backupStore: BackupStore
    public let onRegisterTransfer: RegisterTransferHandler?
    public let refreshToken: Int

    @Environment(AccountStore.self) private var accountStore: AccountStore?

    @Environment(DriveLibrary.self) private var driveLibrary
    @Environment(TransferQueue.self) private var driveQueue
    @State private var encryptedExport: BackupPackageSummary?
    @State private var scopeFilter: ScopeFilter = .allLocal
    @State private var browsingPackage: BackupPackageSummary?
    @State private var showingSpaceBackupSheet: Bool = false
    @State private var packageToTrash: BackupPackageSummary?
    @State private var actionError: String?
    @State private var localBusyMessage: String?

    public init(
        accountDID: String,
        backupStore: BackupStore,
        onRegisterTransfer: RegisterTransferHandler? = nil,
        refreshToken: Int = 0
    ) {
        self.accountDID = accountDID
        self.backupStore = backupStore
        self.onRegisterTransfer = onRegisterTransfer
        self.refreshToken = refreshToken
    }

    private var account: AccountStore.Account? {
        accountStore?.account(for: accountDID)
    }

    private var accountPackages: [BackupPackageSummary] {
        backupStore.packages(forAccountDID: accountDID)
    }

    private var otherLocalPackages: [BackupPackageSummary] {
        backupStore.otherPackages(excludingAccountDID: accountDID)
    }

    public var body: some View {
        Group {
            if let browsingPackage {
                LocalBackupBrowserView(
                    package: browsingPackage,
                    backupStore: backupStore,
                    service: backupStore.service,
                    onBack: {
                        self.browsingPackage = nil
                    }
                )
            } else {
                backupsListContent
            }
        }
        .navigationTitle("Backups")
        .task(id: "\(accountDID)-\(refreshToken)") {
            await backupStore.reload()
        }
        .onChange(of: accountDID) { _, _ in
            browsingPackage = nil
        }
        .sheet(item: $encryptedExport) { package in
            DriveArchiveSheet(source: .repository(package, backupStore.service),
                              library: driveLibrary, store: backupStore, queue: driveQueue)
        }
        .sheet(isPresented: $showingSpaceBackupSheet) {
            if let account, let accountStore {
                SpaceBackupPickerSheet(
                    account: account,
                    spaceModel: accountStore.spaceModel(for: accountDID)
                ) { space, repo in
                    startSpaceBackup(space: space, repo: repo, account: account)
                }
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
                        if browsingPackage?.id == package.id {
                            browsingPackage = nil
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

            if backupStore.isCreatingBackup || localBusyMessage != nil {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(localBusyMessage ?? "Creating verified backup package…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                Divider()
            }

            if let storeError = backupStore.error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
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
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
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
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !accountPackages.isEmpty {
                            sectionHeader("Account Backups", count: accountPackages.count)
                            ForEach(Array(accountPackages.enumerated()), id: \.element.id) { index, package in
                                backupRow(package)
                                if index < accountPackages.count - 1 || (scopeFilter == .allLocal && !otherLocalPackages.isEmpty) {
                                    Divider()
                                }
                            }
                        }

                        if scopeFilter == .allLocal && !otherLocalPackages.isEmpty {
                            sectionHeader("Other Local Backups", count: otherLocalPackages.count)
                            ForEach(Array(otherLocalPackages.enumerated()), id: \.element.id) { index, package in
                                backupRow(package)
                                if index < otherLocalPackages.count - 1 {
                                    Divider()
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.headline)
            Text("\(count)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
        }
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    private var visiblePackagesIsEmpty: Bool {
        switch scopeFilter {
        case .thisAccount:
            return accountPackages.isEmpty
        case .allLocal:
            return backupStore.packages.isEmpty
        }
    }

    private var workspaceHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Repository Backups")
                    .font(.title2.bold())
                Text("Local .atprotodrivebackup snapshots are unencrypted. Use Encrypt Copy… before moving off this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            Picker("Filter", selection: $scopeFilter) {
                ForEach(ScopeFilter.allCases) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 184)

            Button {
                startPublicBackup()
            } label: {
                Label("Back Up Repo", systemImage: "arrow.down.doc")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(backupStore.isCreatingBackup)
            .help("Back Up Public Repository")

            Button {
                showingSpaceBackupSheet = true
            } label: {
                Label("Back Up Space…", systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(backupStore.isCreatingBackup || account == nil)

            Button {
                Task { await backupStore.reload() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(backupStore.isLoading)
            .help("Refresh Backups")
            .accessibilityLabel("Refresh Backups")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Local Backups Yet", systemImage: "archivebox")
        } description: {
            Text(
                "Create a verified offline backup of your public repository or any permissioned Space. Each .atprotodrivebackup package includes the raw repository archive, SHA-256 manifest, and an offline searchable record index."
            )
        } actions: {
            HStack(spacing: 10) {
                Button("Back Up Public Repository") {
                    startPublicBackup()
                }
                .buttonStyle(.borderedProminent)
                .disabled(backupStore.isCreatingBackup)

                Button("Back Up Space…") {
                    showingSpaceBackupSheet = true
                }
                .buttonStyle(.bordered)
                .disabled(backupStore.isCreatingBackup || account == nil)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func backupRow(_ package: BackupPackageSummary) -> some View {
        let report = backupStore.verificationReports[package.id]
        let isVerifying = backupStore.verifyingPackageIDs.contains(package.id)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: package.manifest.isSpaceBackup ? "externaldrive.fill" : "globe")
                    .font(.title3)
                    .foregroundStyle(package.manifest.isSpaceBackup ? AnyShapeStyle(Color.indigo.gradient) : AnyShapeStyle(Color.secondary))
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(package.manifest.displayTarget)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(package.manifest.shortOriginBadge)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        verificationStatus(for: package, report: report, isVerifying: isVerifying)
                    }

                    HStack(spacing: 6) {
                        Text(package.manifest.isSpaceBackup ? "Writer: \(package.manifest.did)" : package.manifest.did)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text(package.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))

                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text("\(package.manifest.recordCount) \(package.manifest.recordCount == 1 ? "record" : "records")")

                        Text("·")
                            .foregroundStyle(.tertiary)

                        Text(ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file))

                        if let rev = package.manifest.commitRev, !rev.isEmpty {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            Text("rev \(rev)")
                                .font(.system(.caption2, design: .monospaced))
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                }

                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    Button("Inspect Offline") {
                        browsingPackage = package
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Menu {
                        Button {
                            Task { await verifyPackage(package, policy: .onlineCryptographic) }
                        } label: {
                            Label("Verify Integrity", systemImage: "checkmark.shield")
                        }
                        .disabled(isVerifying)

                        Button {
                            Task { await verifyPackage(package, policy: .offlineStructuralOnly) }
                        } label: {
                            Label("Verify Offline (Structure Only)", systemImage: "shield")
                        }
                        .disabled(isVerifying)

                        Divider()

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
                            Task {
                                do {
                                    _ = try await backupStore.exportToFolder(package: package)
                                } catch is CancellationError {
                                    return
                                } catch {
                                    actionError = error.localizedDescription
                                }
                            }
                        } label: {
                            Label("Export Copy…", systemImage: "square.and.arrow.up")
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
        .contextMenu {
            Button {
                browsingPackage = package
            } label: {
                Label("Inspect Offline", systemImage: "doc.text.magnifyingglass")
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

            Button {
                backupStore.revealInFinder(package: package)
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }

            Button("Encrypt Copy…", systemImage: "lock") { encryptedExport = package }

            Button {
                Task {
                    do {
                        _ = try await backupStore.exportToFolder(package: package)
                    } catch is CancellationError {
                        return
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            } label: {
                Label("Export Copy…", systemImage: "square.and.arrow.up")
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

    // MARK: - Actions

    private func startPublicBackup() {
        let targetDID = accountDID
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

// MARK: - Space Backup Picker Sheet

private struct SpaceBackupPickerSheet: View {
    let account: AccountStore.Account
    let spaceModel: SpaceListModel
    let onStartBackup: (_ space: SpaceItem, _ repo: RepoEntry) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var selectedSpaceID: SpaceItem.ID?
    @State private var detailModel = SpaceDetailModel()
    @State private var selectedWriterDID: String = ""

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
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Back Up Permissioned Space")
                    .font(.title3.bold())
                Text(
                    "Choose a Space and writer repository to fetch via Space endpoints, verify its STAR archive, and save a local .atprotodrivebackup package."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if spaceModel.isLoading && spaceModel.spaces.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading Spaces for @\(account.handle)…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 140)
            } else if spaceModel.spaces.isEmpty {
                ContentUnavailableView(
                    "No Spaces Loaded",
                    systemImage: "square.stack.3d.up",
                    description: Text("No permissioned Spaces were found for this account yet. Open or create a Space first, or refresh.")
                )
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                Divider()

                Form {
                    Picker("Space", selection: $selectedSpaceID) {
                        ForEach(spaceModel.spaces) { space in
                            Text("\(space.skey) — \(space.spaceType)")
                                .tag(Optional(space.id))
                        }
                    }

                    if let space = selectedSpace {
                        LabeledContent("Space URI") {
                            Text(space.ref.uriString())
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }

                        if detailModel.isLoading {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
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
                        } else if let onlyWriter = availableWriters.first {
                            LabeledContent("Writer Repository") {
                                Text(onlyWriter.did == account.id ? "\(onlyWriter.did) (Your Repo)" : onlyWriter.did)
                                    .font(.system(.caption, design: .monospaced))
                            }
                        }

                        if let detailError = detailModel.error {
                            Label(detailError, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(DriveTheme.conflictAmber)
                        }
                    }
                }
                .formStyle(.columns)

                Spacer(minLength: 0)
                Divider()
            }

            HStack {
                Button("Refresh Spaces") {
                    Task {
                        await spaceModel.load(account: account)
                        if selectedSpaceID == nil {
                            selectedSpaceID = spaceModel.spaces.first?.id
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(spaceModel.isLoading)

                Spacer()

                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Create Space Backup") {
                    guard let space = selectedSpace, let repo = selectedRepo else { return }
                    dismiss()
                    onStartBackup(space, repo)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(selectedSpace == nil || selectedRepo == nil)
            }
        }
        .padding(20)
        .frame(width: 540, height: 390)
        .task {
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
