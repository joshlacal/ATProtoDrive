import SwiftUI

public struct SidebarAccountSummary: Hashable, Sendable {
    public let did: String
    public let handle: String
    public let isDisconnected: Bool
    public let disconnectSummary: String?
    public let needsReconnect: Bool

    public init(
        did: String,
        handle: String,
        isDisconnected: Bool = false,
        disconnectSummary: String? = nil,
        needsReconnect: Bool = false
    ) {
        self.did = did
        self.handle = handle
        self.isDisconnected = isDisconnected
        self.disconnectSummary = disconnectSummary
        self.needsReconnect = needsReconnect
    }
}

public enum DriveSidebarSection: Hashable, Sendable {
    case library
    case account(String)
    case openedAndRecent
    case utilities
}

public enum AccountSidebarGroup: Hashable, Sendable {
    case primary
    case protocolAndDiagnostics
}

public struct DriveSidebarRow: Identifiable, Hashable, Sendable {
    public var id: String { source.stableID }
    public let source: BrowserSource
    public let title: String
    public let subtitle: String?
    public let symbolName: String
    public let section: DriveSidebarSection
    let accountHandle: String?

    var locationName: String {
        switch section {
        case .library: "On My Mac"
        case .account(let did): accountHandle ?? did
        case .openedAndRecent: "Public Repository"
        case .utilities: "Utilities"
        }
    }

    public var accountDID: String? {
        guard case .account(let did, _) = source else { return nil }
        return did
    }

    public var accountDestination: AccountDestination? {
        guard case .account(_, let destination) = source else { return nil }
        return destination
    }

    public init(
        source: BrowserSource,
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        section: DriveSidebarSection,
        accountHandle: String? = nil
    ) {
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.section = section
        self.accountHandle = accountHandle
    }
}

public struct DriveSidebarSectionGroup: Identifiable, Hashable, Sendable {
    public let section: DriveSidebarSection
    public let title: String
    public let rows: [DriveSidebarRow]

    public var id: DriveSidebarSection { section }

    public init(section: DriveSidebarSection, title: String, rows: [DriveSidebarRow]) {
        self.section = section
        self.title = title
        self.rows = rows
    }
}

public enum DriveSidebarProjection {
    @MainActor
    public static func accountSummaries(from accountStore: AccountStore) -> [SidebarAccountSummary] {
        accountSummaries(
            connected: accountStore.accounts.map { (id: $0.id, handle: $0.handle) },
            disconnected: accountStore.disconnectedAccounts
        )
    }

    public static func accountSummaries(
        connected: [(id: String, handle: String)],
        disconnected: [AccountStore.DisconnectedAccount]
    ) -> [SidebarAccountSummary] {
        let connectedSummaries = connected.map {
            SidebarAccountSummary(did: $0.id, handle: $0.handle)
        }
        let connectedIDs = Set(connectedSummaries.map(\.did))
        let disconnectedSummaries = disconnected
            .filter { !connectedIDs.contains($0.id) }
            .map {
                SidebarAccountSummary(
                    did: $0.id,
                    handle: $0.handle,
                    isDisconnected: true,
                    disconnectSummary: $0.reason.summaryTitle,
                    needsReconnect: true
                )
            }
        return connectedSummaries + disconnectedSummaries
    }

    public static func groupedRows(from rows: [DriveSidebarRow]) -> [DriveSidebarSectionGroup] {
        var groups: [DriveSidebarSectionGroup] = []
        var indices: [DriveSidebarSection: Int] = [:]
        for row in rows {
            if let index = indices[row.section] {
                let existing = groups[index]
                groups[index] = DriveSidebarSectionGroup(
                    section: existing.section,
                    title: existing.title,
                    rows: existing.rows + [row]
                )
            } else {
                indices[row.section] = groups.count
                groups.append(
                    DriveSidebarSectionGroup(
                        section: row.section,
                        title: row.locationName,
                        rows: [row]
                    )
                )
            }
        }
        return groups
    }

    public static func accountGroup(for destination: AccountDestination) -> AccountSidebarGroup {
        switch destination {
        case .drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault, .teamDrives, .backups, .activity:
            return .primary
        case .overview, .publicRecords, .publicBlobs, .spaces, .privateAppState, .serverAndAccount:
            return .protocolAndDiagnostics
        }
    }

    public static func isDiagnosticDestination(_ destination: AccountDestination) -> Bool {
        accountGroup(for: destination) == .protocolAndDiagnostics
    }

    static func matching(_ rows: [DriveSidebarRow], query: String) -> [DriveSidebarRow] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return rows }
        // Keep the familiar sidebar order within each group of matches.
        var titles: [DriveSidebarRow] = []
        var contextual: [DriveSidebarRow] = []
        for row in rows {
            if terms.allSatisfy({ row.title.localizedStandardContains($0) }) {
                titles.append(row)
            } else {
                let fields = [row.title, row.locationName, row.subtitle, row.accountDID].compactMap { $0 }
                if terms.allSatisfy({ term in fields.contains(where: { $0.localizedStandardContains(term) }) }) {
                    contextual.append(row)
                }
            }
        }
        return titles + contextual
    }

    public static func rows(
        accounts: [SidebarAccountSummary],
        openedRepositories: [OpenedRepositorySummary],
        showDeveloperTools: Bool = false
    ) -> [DriveSidebarRow] {
        var result: [DriveSidebarRow] = []

        for section in DriveSection.allCases {
            result.append(DriveSidebarRow(
                source: section.localSource, title: section.rawValue, symbolName: section.icon, section: .library
            ))
        }
        result.append(DriveSidebarRow(source: .global(.recovery), title: "Backups & Recovery", symbolName: "lock.shield", section: .library))
        result.append(DriveSidebarRow(source: .global(.localActivity), title: "Activity", symbolName: "arrow.up.arrow.down", section: .library))

        // Account sections: Sync & Vault and Team Drives stay visible in standard mode; protocol/inspection tools gate on Developer Tools.
        let accountDestinations: [AccountDestination] = showDeveloperTools
            ? AccountDestination.sidebarCases
            : [.drive, .driveRecent, .driveStarred, .driveTrash, .sharedDrive, .syncAndVault, .teamDrives, .serverAndAccount]

        for account in accounts {
            let section = DriveSidebarSection.account(account.did)
            if account.isDisconnected {
                result.append(DriveSidebarRow(
                    source: .account(did: account.did, destination: .serverAndAccount),
                    title: "Server & Account",
                    subtitle: account.disconnectSummary ?? "Disconnected · Reconnect required",
                    symbolName: "person.crop.circle.badge.exclamationmark",
                    section: section,
                    accountHandle: account.handle.isEmpty ? nil : account.handle
                ))
            } else {
                for destination in accountDestinations {
                    let row = rowForAccountDestination(destination, account: account, section: section)
                    result.append(row)
                }
            }
        }

        // Opened & Recent section (Developer Tools only)
        if showDeveloperTools {
            var seenDIDs = Set<String>()
            for repo in openedRepositories where seenDIDs.insert(repo.did).inserted {
                let title = (repo.handle?.isEmpty == false) ? repo.handle! : repo.did
                result.append(DriveSidebarRow(
                    source: .openedPublicRepository(did: repo.did),
                    title: title,
                    subtitle: repo.did,
                    symbolName: "externaldrive.connected.to.line.below",
                    section: .openedAndRecent
                ))
            }
        }

        return result
    }

    private static func rowForAccountDestination(
        _ destination: AccountDestination,
        account: SidebarAccountSummary,
        section: DriveSidebarSection
    ) -> DriveSidebarRow {
        let (title, symbolName): (String, String) = switch destination {
        case .drive:
            (DriveSection.files.rawValue, DriveSection.files.icon)
        case .driveRecent:
            (DriveSection.recent.rawValue, DriveSection.recent.icon)
        case .driveStarred:
            (DriveSection.starred.rawValue, DriveSection.starred.icon)
        case .driveTrash:
            (DriveSection.trash.rawValue, DriveSection.trash.icon)
        case .sharedDrive:
            ("Shared with Me", "person.2")
        case .syncAndVault:
            ("Sync & Vault", "lock.shield.fill")
        case .teamDrives:
            ("Team Drives", "person.3")
        case .overview:
            ("Overview", "house")
        case .publicRecords:
            ("Public Records", "doc.text")
        case .publicBlobs:
            ("Public Files", "doc.on.doc")
        case .spaces:
            ("Spaces", "square.stack.3d.up")
        case .privateAppState:
            ("Private App State", "lock")
        case .backups:
            ("Backups", "arrow.clockwise.icloud")
        case .activity:
            ("Activity", "waveform.path.ecg")
        case .serverAndAccount:
            ("Server & Account", "server.rack")
        }

        let subtitle: String? = (account.needsReconnect && destination == .serverAndAccount)
            ? "Reconnect Required"
            : nil

        return DriveSidebarRow(
            source: .account(did: account.did, destination: destination),
            title: title,
            subtitle: subtitle,
            symbolName: symbolName,
            section: section,
            accountHandle: account.handle.isEmpty ? nil : account.handle
        )
    }
}

/// Subtle trailing Finder mount/sync indicator for sidebar Drive rows.
struct DriveSidebarFinderBadge: Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case subtle
        case active
        case warning
        case error
    }

    let symbolName: String
    let tone: Tone
    let helpText: String

    static func resolve(
        mounted: Bool,
        needsEnablement: Bool,
        paused: Bool,
        state: DriveSyncHealthState?,
        pendingCount: Int
    ) -> DriveSidebarFinderBadge? {
        guard mounted else { return nil }
        if needsEnablement {
            return DriveSidebarFinderBadge(
                symbolName: "exclamationmark.triangle.fill",
                tone: .warning,
                helpText: "Enable ATProtoDrive under System Settings → File Providers"
            )
        }
        let effectiveState: DriveSyncHealthState? = paused ? .paused : state
        switch effectiveState {
        case .conflict:
            return DriveSidebarFinderBadge(
                symbolName: "exclamationmark.icloud.fill",
                tone: .warning,
                helpText: "Sync conflict in Finder — open to resolve"
            )
        case .vaultLocked:
            return DriveSidebarFinderBadge(
                symbolName: "lock.icloud.fill",
                tone: .warning,
                helpText: "Unlock Labyrinth vault to resume Finder sync"
            )
        case .authRequired:
            return DriveSidebarFinderBadge(
                symbolName: "person.crop.circle.badge.exclamationmark",
                tone: .warning,
                helpText: "Reconnect account to resume Finder sync"
            )
        case .error:
            return DriveSidebarFinderBadge(
                symbolName: "exclamationmark.circle.fill",
                tone: .error,
                helpText: "Finder sync error"
            )
        case .syncing, .pendingUpload:
            let detail = pendingCount > 0 ? " (\(pendingCount) pending)" : ""
            return DriveSidebarFinderBadge(
                symbolName: "icloud.and.arrow.up",
                tone: .active,
                helpText: "Syncing with Finder\(detail)"
            )
        case .paused:
            return DriveSidebarFinderBadge(
                symbolName: "pause.circle",
                tone: .subtle,
                helpText: "Mounted in Finder (sync paused)"
            )
        case .offline, .limited:
            return DriveSidebarFinderBadge(
                symbolName: "icloud.slash",
                tone: .subtle,
                helpText: "Mounted in Finder (offline)"
            )
        case .upToDate, .none:
            return DriveSidebarFinderBadge(
                symbolName: "externaldrive.badge.checkmark",
                tone: .subtle,
                helpText: "Mounted in Finder"
            )
        }
    }
}

public struct DriveSidebarView: View {
    @Bindable var session: BrowserSession
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @Environment(DriveAppCoordinator.self) private var appCoordinator: DriveAppCoordinator?
    @Environment(\.openSettings) private var openSettings
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false
    @State private var expandedDiagnosticsAccountDIDs: Set<String> = []

    public init(session: BrowserSession, recentRepositoryStore: RecentRepositoryStore) {
        self.session = session
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var effectiveShowDeveloperTools: Bool {
        showDeveloperTools || session.forceDeveloperTools
    }

    private var accountSummaries: [SidebarAccountSummary] {
        DriveSidebarProjection.accountSummaries(from: accountStore)
    }

    private var rows: [DriveSidebarRow] {
        DriveSidebarProjection.rows(
            accounts: accountSummaries,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries,
            showDeveloperTools: effectiveShowDeveloperTools
        )
    }

    public var body: some View {
        let rows = rows
        List(selection: Binding(
            get: { session.selectedSource },
            set: { newSource in
                guard newSource != session.selectedSource else { return }
                if let newSource {
                    switch newSource {
                    case .global(.openPublicRepository):
                        session.isOpenPublicRepositorySheetPresented = true
                    case .global(.openSpace):
                        session.isOpenSpaceSheetPresented = true
                    case .global(.addAccount):
                        session.isAddAccountSheetPresented = true
                    default:
                        session.goToLocation(newSource)
                    }
                } else {
                    session.selectSource(nil)
                }
            }
        )) {
            Section("On My Mac") {
                ForEach(rows.filter { $0.section == .library }) { row in
                    rowView(for: row)
                }
            }

            // Accounts section: inline sign-in when empty, grouped rows per account when connected
            if accountSummaries.isEmpty {
                Section {
                    Button {
                        session.isAddAccountSheetPresented = true
                    } label: {
                        Label("Sign In to ATProto", systemImage: "person.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .padding(.vertical, 2)
                } header: {
                    accountsHeader(title: "Accounts", showAddButton: true)
                }
            } else {
                ForEach(Array(accountSummaries.enumerated()), id: \.element.did) { index, account in
                    let accountRows = rows.filter { $0.section == .account(account.did) }
                    let primaryRows = (account.isDisconnected || !effectiveShowDeveloperTools)
                        ? accountRows
                        : accountRows.filter { row in
                            row.accountDestination.map { DriveSidebarProjection.accountGroup(for: $0) == .primary } ?? true
                        }
                    let diagnosticRows = (account.isDisconnected || !effectiveShowDeveloperTools)
                        ? []
                        : accountRows.filter { row in
                            row.accountDestination.map { DriveSidebarProjection.accountGroup(for: $0) == .protocolAndDiagnostics } ?? false
                        }
                    Section {
                        ForEach(primaryRows) { row in
                            rowView(for: row)
                        }
                        if !diagnosticRows.isEmpty {
                            DisclosureGroup(
                                "Protocol & Diagnostics",
                                isExpanded: diagnosticsExpansionBinding(for: account.did)
                            ) {
                                ForEach(diagnosticRows) { row in
                                    rowView(for: row)
                                }
                            }
                        }
                    } header: {
                        accountsHeader(
                            title: account.handle.isEmpty ? account.did : account.handle,
                            isDisconnected: account.isDisconnected,
                            needsReconnect: account.needsReconnect,
                            showAddButton: index == 0
                        )
                    }
                }
            }

            let recentRows = rows.filter { $0.section == .openedAndRecent }
            if !recentRows.isEmpty {
                Section(header: Text("Opened & Recent")) {
                    ForEach(recentRows) { row in
                        rowView(for: row)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: session.selectedSource, initial: true) { _, selectedSource in
            if case .account(let did, let destination) = selectedSource,
               DriveSidebarProjection.isDiagnosticDestination(destination) {
                expandedDiagnosticsAccountDIDs.insert(did)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                VStack(spacing: 2) {
                    sidebarActionButton(title: "Add Account…", systemImage: "person.badge.plus") {
                        session.isAddAccountSheetPresented = true
                    }
                    if effectiveShowDeveloperTools {
                        sidebarActionButton(title: "Open Public Repository…", systemImage: "globe") {
                            session.isOpenPublicRepositorySheetPresented = true
                        }
                        sidebarActionButton(title: "Open Space by URI…", systemImage: "square.and.arrow.down") {
                            session.isOpenSpaceSheetPresented = true
                        }
                    }
                    Button {
                        session.presentOmniPalette()
                    } label: {
                        HStack(spacing: 8) {
                            Label("Go to Location…", systemImage: "arrow.right.circle")
                            Spacer(minLength: 4)
                            Text("⌘K").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Go to Location (⌘K)")
                }
                .padding(8)
            }
            .background(.bar)
        }
    }

    @ViewBuilder
    private func sidebarActionButton(
        title: String,
        systemImage: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Label(title, systemImage: systemImage)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(title)
    }

    @ViewBuilder
    private func accountsHeader(
        title: String,
        isDisconnected: Bool = false,
        needsReconnect: Bool = false,
        showAddButton: Bool
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            if isDisconnected || needsReconnect {
                Label(
                    isDisconnected ? "Disconnected" : "Reconnect Required",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.orange)
                .labelStyle(.titleAndIcon)
            }
            if showAddButton {
                Button {
                    session.isAddAccountSheetPresented = true
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help("Sign In to ATProto Account…")
                .accessibilityLabel("Add ATProto Account")
            }
        }
    }

    private func diagnosticsExpansionBinding(for accountDID: String) -> Binding<Bool> {
        Binding(
            get: { expandedDiagnosticsAccountDIDs.contains(accountDID) },
            set: { isExpanded in
                if isExpanded {
                    expandedDiagnosticsAccountDIDs.insert(accountDID)
                } else {
                    expandedDiagnosticsAccountDIDs.remove(accountDID)
                }
            }
        )
    }

    @ViewBuilder
    private func rowView(for row: DriveSidebarRow) -> some View {
        let finderInfo = finderRowInfo(for: row)
        DriveSidebarRowView(
            row: row,
            transferRouter: session.sidebarTransferRouter,
            dropTarget: session.activeDriveDropTarget,
            finderBadge: finderInfo?.badge,
            onOpenInFinder: finderInfo?.openInFinder,
            onOpenFinderSettings: finderInfo != nil ? {
                appCoordinator?.prepareSettings(tab: .finder)
                openSettings()
            } : nil
        )
        .tag(row.source)
    }

    private struct SidebarFinderRowInfo {
        let badge: DriveSidebarFinderBadge?
        let openInFinder: (() -> Void)?
    }

    private func finderRowInfo(for row: DriveSidebarRow) -> SidebarFinderRowInfo? {
        guard let finderController, !finderController.isDisabled else { return nil }
        switch row.source {
        case .global(.localDrive):
            let domainID = finderController.domainID(for: nil)
            let mounted = finderController.isMounted(for: nil)
            let needsEnable = mounted
                && finderController.registeredDomainIDs.contains(domainID)
                && !finderController.isUserEnabled(for: nil)
            let badge = DriveSidebarFinderBadge.resolve(
                mounted: mounted,
                needsEnablement: needsEnable,
                paused: false,
                state: nil,
                pendingCount: 0
            )
            return SidebarFinderRowInfo(
                badge: badge,
                openInFinder: mounted ? {
                    Task { await finderController.openInFinder(domainID: domainID) }
                } : nil
            )
        case .account(let did, .drive):
            let domainID = finderController.domainID(for: did)
            let mounted = finderController.isMounted(for: did)
            let needsEnable = mounted
                && finderController.registeredDomainIDs.contains(domainID)
                && !finderController.isUserEnabled(for: did)
            let status = finderController.status(for: did)
            let paused = finderController.isPaused(accountDID: did)
            let badge = DriveSidebarFinderBadge.resolve(
                mounted: mounted,
                needsEnablement: needsEnable,
                paused: paused,
                state: status?.state,
                pendingCount: status?.pendingChangesCount ?? 0
            )
            return SidebarFinderRowInfo(
                badge: badge,
                openInFinder: mounted ? {
                    Task { await finderController.openInFinder(domainID: domainID) }
                } : nil
            )
        default:
            return nil
        }
    }
}

private struct DriveSidebarRowView: View {
    let row: DriveSidebarRow
    let transferRouter: DriveSidebarTransferRouter?
    let dropTarget: DriveSidebarDropTarget?
    var finderBadge: DriveSidebarFinderBadge?
    var onOpenInFinder: (() -> Void)?
    var onOpenFinderSettings: (() -> Void)?
    @State private var isInternalTargeted = false
    @State private var isURLTargeted = false

    private var acceptsInternal: Bool {
        if let transferRouter {
            return transferRouter.acceptsInternalDrop(on: row.source)
        }
        return dropTarget?.acceptsInternalDrop(on: row.source) == true
    }

    private var acceptsFiles: Bool {
        if let transferRouter {
            return transferRouter.acceptsFileDrop(on: row.source)
        }
        return dropTarget?.acceptsFileDrop(on: row.source) == true
    }

    private var activeDropFeedback: DriveSidebarDropFeedback {
        if isInternalTargeted && acceptsInternal {
            if let transferRouter {
                return transferRouter.internalDropFeedback(for: row.source)
            }
            switch row.source {
            case .global(.localTrash), .account(_, .driveTrash):
                return .trash
            case .global(.localStarred), .account(_, .driveStarred):
                return .star
            default:
                return .move
            }
        }
        if isURLTargeted && acceptsFiles {
            return transferRouter?.fileDropFeedback(for: row.source) ?? .importFiles
        }
        return .none
    }

    private var dropHighlightFill: Color {
        switch activeDropFeedback {
        case .none:
            return Color.clear
        case .trash:
            return DriveTheme.destructiveRed.opacity(0.14)
        case .move, .star, .copy, .importFiles:
            return DriveTheme.selectionFill
        }
    }

    private var dropHighlightStroke: Color {
        switch activeDropFeedback {
        case .none:
            return Color.clear
        case .trash:
            return DriveTheme.destructiveRed
        case .move, .star, .copy, .importFiles:
            return DriveTheme.systemAccent
        }
    }

    private var rowHelpText: String {
        if let subtitle = row.subtitle, !subtitle.isEmpty {
            return "\(row.title) — \(subtitle)"
        }
        switch row.source {
        case .account(_, .sharedDrive):
            return "Shared with Me (Read-only)"
        case .openedPublicRepository:
            return "\(row.title) (Read-only)"
        default:
            return row.title
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitle = row.subtitle, subtitle != row.title {
                        Text(subtitle)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } icon: {
                Image(systemName: row.symbolName)
            }
            if activeDropFeedback.showsCopyBadge {
                Spacer(minLength: 4)
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white)
                    .frame(width: 16, height: 16)
                    .background(DriveTheme.encryptedGreen, in: Circle())
                    .accessibilityLabel(activeDropFeedback == .importFiles ? "Import files" : "Copy items")
            } else if activeDropFeedback == .star {
                Spacer(minLength: 4)
                Image(systemName: "star.fill")
                    .font(.caption2)
                    .foregroundStyle(DriveTheme.starGold)
                    .accessibilityLabel("Star items")
            } else if activeDropFeedback == .trash {
                Spacer(minLength: 4)
                Image(systemName: "trash.fill")
                    .font(.caption2)
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .accessibilityLabel("Move to Trash")
            } else if let finderBadge {
                Spacer(minLength: 4)
                Image(systemName: finderBadge.symbolName)
                    .font(.caption2)
                    .foregroundStyle(badgeColor(for: finderBadge.tone))
                    .help(finderBadge.helpText)
                    .accessibilityLabel(finderBadge.helpText)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(
            dropHighlightFill,
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(dropHighlightStroke, lineWidth: 1.5)
        )
        .help(rowHelpText)
        .modifier(DriveSidebarFinderContextMenu(
            onOpenInFinder: onOpenInFinder,
            onOpenFinderSettings: onOpenFinderSettings
        ))
        .dropDestination(for: DriveDrag.self) { payloads, _ in
            guard acceptsInternal, let payload = payloads.first else { return false }
            if let transferRouter {
                return transferRouter.handleDragDrop(destination: row.source, payload: payload)
            }
            return dropTarget?.handleDragDrop(row.source, payload) ?? false
        } isTargeted: { targeted in
            isInternalTargeted = targeted && acceptsInternal
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard acceptsFiles, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            if let transferRouter {
                return transferRouter.handleFileDrop(destination: row.source, urls: urls)
            }
            return dropTarget?.handleFileDrop(row.source, urls) ?? false
        } isTargeted: { targeted in
            isURLTargeted = targeted && acceptsFiles
        }
    }

    private func badgeColor(for tone: DriveSidebarFinderBadge.Tone) -> Color {
        switch tone {
        case .subtle: .secondary
        case .active: DriveTheme.systemAccent
        case .warning: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        }
    }
}

private struct DriveSidebarFinderContextMenu: ViewModifier {
    let onOpenInFinder: (() -> Void)?
    let onOpenFinderSettings: (() -> Void)?

    func body(content: Content) -> some View {
        if onOpenInFinder != nil || onOpenFinderSettings != nil {
            content.contextMenu {
                if let onOpenInFinder {
                    Button("Open in Finder", systemImage: "folder", action: onOpenInFinder)
                }
                if let onOpenFinderSettings {
                    Button("Finder & Sync Settings…", systemImage: "gearshape", action: onOpenFinderSettings)
                }
            }
        } else {
            content
        }
    }
}
