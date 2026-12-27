import ServiceManagement
import SwiftUI

struct DriveFinderSyncSheet: View {
    @Bindable var model: DriveBrowser
    @Environment(DriveFinderController.self) private var finderController
    @State private var working = false

    private var domainID: String {
        if let team = model.teamDrive {
            return finderController.domainID(forTeamSpaceURI: team.spaceURI)
        }
        return finderController.domainID(for: model.account?.id)
    }

    private var isMounted: Bool {
        if let team = model.teamDrive {
            return finderController.isMounted(forTeamSpaceURI: team.spaceURI)
        }
        return finderController.isMounted(for: model.account?.id)
    }

    private var needsSystemEnablement: Bool {
        let userEnabled = model.teamDrive.map { finderController.isUserEnabled(forTeamSpaceURI: $0.spaceURI) }
            ?? finderController.isUserEnabled(for: model.account?.id)
        return isMounted && finderController.registeredDomainIDs.contains(domainID) && !userEnabled
    }

    private var status: DriveDomainSyncStatus? {
        if let team = model.teamDrive {
            return finderController.status(forTeamSpaceURI: team.spaceURI)
        }
        return finderController.status(for: model.account?.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(model.teamDrive != nil ? "Team Drive in Finder" : (model.account == nil ? "On My Mac in Finder" : "Finder & Background Sync"),
                  systemImage: "folder.badge.gearshape")
                .font(.title2.bold())

            Text(model.teamDrive.map { "\($0.displayTitle) · \($0.groupDID)" } ?? model.account?.handle ?? "Local ATProtoDrive library")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if finderController.isDisabled {
                Text("Finder integration is unavailable in sample and test sessions.")
                    .foregroundStyle(.secondary)
            } else {
                Toggle(isOn: Binding(
                    get: { isMounted },
                    set: { enabled in toggleMount(enabled) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show in Finder")
                            .fontWeight(.medium)
                        Text(model.account == nil
                             ? "Mounts On My Mac in Finder’s sidebar under Cloud Storage."
                             : "Streams files on demand in Finder’s sidebar. Right-click any item in Finder to Keep Downloaded or Remove Download.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(working || finderController.busyDomainIDs.contains(domainID))

                if needsSystemEnablement {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Enable ATProtoDrive in System Settings", systemImage: "exclamationmark.triangle.fill")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.orange)
                        Text("macOS keeps new File Provider locations disabled until you turn them on. Open System Settings → General → Login Items & Extensions → File Providers and enable ATProtoDrive.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("Open Extensions Settings…") {
                                finderController.openExtensionsSettings()
                            }
                            Button("Refresh Status") {
                                Task { await finderController.refresh() }
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                if isMounted {
                    HStack {
                        Button("Open in Finder", systemImage: "folder") {
                            Task { await finderController.openInFinder(domainID: domainID) }
                        }
                        if let team = model.teamDrive, let account = model.account {
                            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                                Task { await finderController.syncNow(teamDrive: team, account: account) }
                            }
                            .disabled(finderController.busyDomainIDs.contains(domainID))
                        } else if model.account != nil {
                            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                                Task { await finderController.syncNow(account: model.account) }
                            }
                            .disabled(finderController.busyDomainIDs.contains(domainID))
                        }
                    }
                }

                if model.account != nil {
                    Divider()

                    Toggle(isOn: Binding(
                        get: { finderController.config.backgroundSyncEnabled },
                        set: { enabled in Task { await finderController.setBackgroundSyncEnabled(enabled) } }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync when ATProtoDrive is closed")
                                .fontWeight(.medium)
                            Text(agentSummary)
                                .font(.callout)
                                .foregroundStyle(finderController.agentStatus == .requiresApproval ? .orange : .secondary)
                        }
                    }

                    if finderController.agentStatus == .requiresApproval {
                        Button("Open Login Items Settings…") {
                            finderController.openLoginItemsSettings()
                        }
                    }

                    HStack {
                        Text("Check for changes every")
                        Spacer()
                        Picker("Check interval", selection: Binding(
                            get: { finderController.config.clampedPollIntervalSeconds },
                            set: { value in Task { await finderController.setPollInterval(value) } }
                        )) {
                            Text("30 seconds").tag(30)
                            Text("1 minute").tag(60)
                            Text("5 minutes").tag(300)
                            Text("15 minutes").tag(900)
                        }
                        .labelsHidden()
                        .frame(width: 140)
                    }

                    HStack {
                        Button(finderController.config.syncPaused ? "Resume Background Sync" : "Pause Background Sync",
                               systemImage: finderController.config.syncPaused ? "play.fill" : "pause.fill") {
                            Task { await finderController.setSyncPaused(!finderController.config.syncPaused) }
                        }
                        Spacer()
                    }

                    Toggle("Show sync status in menu bar", isOn: Binding(
                        get: { finderController.showMenuBarExtra },
                        set: { finderController.showMenuBarExtra = $0 }
                    ))

                    if let status {
                        Divider()
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: status.state.systemImage)
                                    .foregroundStyle(statusColor(for: status.state))
                                Text(status.state.displayLabel)
                                    .fontWeight(.medium)
                                if status.pendingChangesCount > 0 {
                                    Text("· \(status.pendingChangesCount) pending")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let synced = status.lastSyncedAt {
                                Text("Last synced \(synced.formatted())")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            if let checked = status.lastCheckedAt {
                                Text("Last checked \(checked.formatted())")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            if let lastError = status.lastError, !lastError.isEmpty {
                                Text(lastError)
                                    .font(.callout)
                                    .foregroundStyle(.red)
                                    .textSelection(.enabled)
                            }
                            if status.state == .conflict {
                                Button("Resolve Changes…") {
                                    model.dialog = .offline
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            if status.state == .vaultLocked {
                                Text(model.teamDrive != nil
                                     ? "Open this Team Drive in ATProtoDrive and enter its 40-character Labyrinth recovery code to resume Finder sync."
                                     : "Open My Drive in ATProtoDrive and enter your 40-character Labyrinth recovery code to resume Finder sync.")
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }

                if let error = finderController.lastError {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }

            HStack {
                if working || finderController.busyDomainIDs.contains(domainID) {
                    ProgressView().controlSize(.small)
                }
                Spacer()
                Button("Done") { model.dialog = nil }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 470)
        .task { await finderController.refresh() }
    }

    private var agentSummary: String {
        switch finderController.agentStatus {
        case .enabled:
            "Background sync helper is active and keeps Finder updated even after you quit."
        case .requiresApproval:
            "Approval needed in System Settings → General → Login Items."
        case .notRegistered:
            "Helper is not registered yet."
        case .notFound:
            "Helper registration is unavailable in this build location."
        @unknown default:
            "Background sync helper status is unknown."
        }
    }

    private func statusColor(for state: DriveSyncHealthState) -> Color {
        switch state {
        case .upToDate: .green
        case .syncing, .pendingUpload: .accentColor
        case .offline, .paused: .secondary
        case .conflict, .vaultLocked, .authRequired, .error: .orange
        }
    }

    private func toggleMount(_ enabled: Bool) {
        working = true
        Task {
            defer { working = false }
            if let team = model.teamDrive, let account = model.account {
                await finderController.setTeamDriveFinderEnabled(enabled, drive: team, account: account)
            } else if let account = model.account {
                await finderController.setAccountFinderEnabled(enabled, account: account)
            } else {
                await finderController.setLocalDriveEnabled(enabled)
            }
        }
    }
}
