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

public enum DriveSidebarProjection {
    public static func accountGroup(for destination: AccountDestination) -> AccountSidebarGroup {
        switch destination {
        case .drive, .sharedDrive, .teamDrives, .backups, .activity:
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
        openedRepositories: [OpenedRepositorySummary]
    ) -> [DriveSidebarRow] {
        var result: [DriveSidebarRow] = []

        for section in DriveSection.allCases {
            result.append(DriveSidebarRow(
                source: section.localSource, title: section.rawValue, symbolName: section.icon, section: .library
            ))
        }
        result.append(DriveSidebarRow(source: .global(.recovery), title: "Backups", symbolName: "lock.shield", section: .library))
        result.append(DriveSidebarRow(source: .global(.localActivity), title: "Activity", symbolName: "arrow.up.arrow.down", section: .library))

        // Account sections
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
                for destination in AccountDestination.allCases {
                    let row = rowForAccountDestination(destination, account: account, section: section)
                    result.append(row)
                }
            }
        }

        // Opened & Recent section
        var seenDIDs = Set<String>()
        for repo in openedRepositories {
            if seenDIDs.insert(repo.did).inserted {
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

        // Utilities / Global section
        let utilSection = DriveSidebarSection.utilities
        result.append(DriveSidebarRow(
            source: .global(.openPublicRepository),
            title: "Open Public Repository…",
            subtitle: nil,
            symbolName: "globe",
            section: utilSection
        ))
        result.append(DriveSidebarRow(
            source: .global(.openSpace),
            title: "Open Space by URI…",
            subtitle: nil,
            symbolName: "square.and.arrow.down",
            section: utilSection
        ))

        return result
    }

    private static func rowForAccountDestination(
        _ destination: AccountDestination,
        account: SidebarAccountSummary,
        section: DriveSidebarSection
    ) -> DriveSidebarRow {
        let (title, symbolName): (String, String) = switch destination {
        case .drive:
            ("My Drive", "icloud")
        case .sharedDrive:
            ("Shared with Me", "person.2")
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

public struct DriveSidebarView: View {
    @Bindable var session: BrowserSession
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @State private var expandedDiagnosticsAccountDIDs: Set<String> = []

    public init(session: BrowserSession, recentRepositoryStore: RecentRepositoryStore) {
        self.session = session
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var accountSummaries: [SidebarAccountSummary] {
        let connected = accountStore.accounts.map {
            SidebarAccountSummary(did: $0.id, handle: $0.handle)
        }
        let connectedIDs = Set(connected.map(\.did))
        let disconnected = accountStore.disconnectedAccounts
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
        return connected + disconnected
    }

    private var rows: [DriveSidebarRow] {
        DriveSidebarProjection.rows(
            accounts: accountSummaries,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries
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
                        session.presentOmniPalette(intent: .openPublicRepository)
                    case .global(.openSpace):
                        session.presentOmniPalette(intent: .openSpace)
                    case .global(.addAccount):
                        session.presentOmniPalette(intent: .addAccount)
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
                    let primaryRows = account.isDisconnected
                        ? accountRows
                        : accountRows.filter { row in
                            row.accountDestination.map { DriveSidebarProjection.accountGroup(for: $0) == .primary } ?? true
                        }
                    let diagnosticRows = account.isDisconnected
                        ? []
                        : accountRows.filter { row in
                            row.accountDestination.map { DriveSidebarProjection.accountGroup(for: $0) == .protocolAndDiagnostics } ?? false
                        }
                    Section {
                        ForEach(primaryRows) { row in
                            rowView(for: row)
                            if row.accountDestination == .sharedDrive {
                                syncAndVaultRow(for: account)
                            }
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

            let utilityRows = rows.filter { $0.section == .utilities }
            if !utilityRows.isEmpty {
                Section(header: Text("Utilities")) {
                    ForEach(utilityRows) { row in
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
                Button {
                    session.presentOmniPalette()
                } label: {
                    HStack(spacing: 8) {
                        Label("Go to Location…", systemImage: "arrow.right.circle")
                        Spacer(minLength: 4)
                        Text("⌘K").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .padding(8)
                .help("Go to Location (⌘K)")
            }
            .background(.bar)
        }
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
        DriveSidebarRowView(row: row, dropTarget: session.activeDriveDropTarget)
            .tag(row.source)
    }

    private func syncAndVaultRow(for account: SidebarAccountSummary) -> some View {
        let isActive = session.selectedSource == .account(did: account.did, destination: .drive)
            && (session.activeDriveLens == .offlineSync || session.activeDriveLens == .vault)
        return Button {
            session.requestDriveLens(.offlineSync, for: account.did)
        } label: {
            Label {
                Text("Sync & Vault")
                    .fontWeight(isActive ? .semibold : .regular)
                    .foregroundStyle(isActive ? Color.accentColor : Color.primary)
                    .lineLimit(1)
            } icon: {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(isActive ? Color.indigo : Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .padding(.horizontal, 6)
            .background(
                isActive ? Color.accentColor.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Manage offline sync and Labyrinth encryption vault for \(account.handle.isEmpty ? account.did : account.handle)")
        .accessibilityAddTraits(isActive ? [.isSelected] : [])
    }
}

private struct DriveSidebarRowView: View {
    let row: DriveSidebarRow
    let dropTarget: DriveSidebarDropTarget?
    @State private var isInternalTargeted = false
    @State private var isURLTargeted = false

    private var acceptsInternal: Bool {
        dropTarget?.acceptsInternalDrop(on: row.source) == true
    }

    private var acceptsFiles: Bool {
        dropTarget?.acceptsFileDrop(on: row.source) == true
    }

    private var isDropHighlighted: Bool {
        (isInternalTargeted && acceptsInternal) || (isURLTargeted && acceptsFiles)
    }

    var body: some View {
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
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(
            isDropHighlighted ? Color.driveAccentBlue.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isDropHighlighted ? Color.driveAccentBlue : Color.clear, lineWidth: 1.5)
        )
        .help(row.subtitle ?? row.title)
        .dropDestination(for: DriveDrag.self) { payloads, _ in
            guard let dropTarget, acceptsInternal,
                  let payload = payloads.first,
                  payload.windowID == dropTarget.windowID else { return false }
            return dropTarget.handleInternalDrop(row.source, payload.ids)
        } isTargeted: { targeted in
            isInternalTargeted = targeted && acceptsInternal
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let dropTarget, acceptsFiles,
                  !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            return dropTarget.handleFileDrop(row.source, urls)
        } isTargeted: { targeted in
            isURLTargeted = targeted && acceptsFiles
        }
    }
}
