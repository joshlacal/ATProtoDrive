import AppKit
import SwiftUI

struct DriveMenuBarView: View {
    @Environment(DriveFinderController.self) private var finderController
    @Environment(AccountStore.self) private var accountStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("ATProtoDrive · \(finderController.aggregateHealthState.displayLabel)")
                .font(.headline)
            Text(agentSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)

        Divider()

        if finderController.config.localDriveEnabled {
            Button("Open On My Mac in Finder", systemImage: "internaldrive") {
                Task { await finderController.openInFinder(domainID: DriveDomainDescriptor.localDomainRawID) }
            }
        }

        let enabledDIDs = finderController.config.enabledAccountDIDs.sorted()
        let enabledTeams = finderController.config.enabledTeamDrives.sorted { $0.displayName < $1.displayName }
        if !enabledDIDs.isEmpty || !enabledTeams.isEmpty {
            ForEach(enabledDIDs, id: \.self) { did in
                let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: did)
                let handle = accountStore.account(for: did)?.handle
                    ?? finderController.config.accountHandles[did]
                    ?? String(did.suffix(8))
                let state = finderController.statuses[domainID]?.state ?? .upToDate

                Button("Open \(handle) in Finder (\(state.displayLabel))", systemImage: state.systemImage) {
                    Task { await finderController.openInFinder(domainID: domainID) }
                }
            }
            ForEach(enabledTeams) { team in
                let domainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: team.spaceURI)
                let state = finderController.statuses[domainID]?.state ?? .upToDate

                Button("Open \(team.displayName) in Finder (\(state.displayLabel))", systemImage: state.systemImage) {
                    Task { await finderController.openInFinder(domainID: domainID) }
                }
            }
        } else if !finderController.config.localDriveEnabled {
            Text("No drives mounted in Finder")
                .foregroundStyle(.secondary)
        }

        Divider()

        Button("Sync All Now", systemImage: "arrow.triangle.2.circlepath") {
            Task { await finderController.syncAllNow(accounts: accountStore.accounts) }
        }
        .disabled(enabledDIDs.isEmpty && enabledTeams.isEmpty)

        Button(finderController.config.syncPaused ? "Resume Background Sync" : "Pause Background Sync",
               systemImage: finderController.config.syncPaused ? "play.fill" : "pause.fill") {
            Task { await finderController.setSyncPaused(!finderController.config.syncPaused) }
        }

        Divider()

        Button("Open ATProtoDrive") {
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
                window.makeKeyAndOrderFront(nil)
            } else {
                openWindow(id: "main")
            }
        }

        if finderController.hasDisabledMountedDomains {
            Button("Enable File Provider in Settings…") {
                finderController.openExtensionsSettings()
            }
        }

        if finderController.agentStatus == .requiresApproval {
            Button("Open Login Items Settings…") {
                finderController.openLoginItemsSettings()
            }
        }

        Divider()

        Button("Quit ATProtoDrive") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q")
    }

    private var agentSubtitle: String {
        switch finderController.agentStatus {
        case .enabled: "Background sync active when closed"
        case .requiresApproval: "Background helper needs approval"
        default: finderController.config.backgroundSyncEnabled ? "Background sync ready" : "Background sync off"
        }
    }
}
