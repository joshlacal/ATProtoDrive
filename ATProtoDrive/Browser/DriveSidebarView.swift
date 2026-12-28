import SwiftUI

public struct SidebarAccountSummary: Hashable, Sendable {
    public let did: String
    public let handle: String

    public init(did: String, handle: String) {
        self.did = did
        self.handle = handle
    }
}

public enum DriveSidebarSection: Hashable, Sendable {
    case library
    case account(String)
    case openedAndRecent
    case utilities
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
            for destination in AccountDestination.allCases {
                let row = rowForAccountDestination(destination, account: account, section: section)
                result.append(row)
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
        result.append(DriveSidebarRow(
            source: .global(.addAccount),
            title: "Add Account…",
            subtitle: nil,
            symbolName: "person.badge.plus",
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
            ("Shared & Teams", "person.2")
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

        return DriveSidebarRow(
            source: .account(did: account.did, destination: destination),
            title: title,
            subtitle: nil,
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
    @Environment(TransferQueue.self) private var transferQueue: TransferQueue?
    @Environment(DriveLibrary.self) private var driveLibrary: DriveLibrary?
    @State private var expandedTeamDriveAccounts: Set<String> = []
    @State private var dropTargetedTeamURI: String?
    @State private var newTeamDriveAccountID: String?

    public init(session: BrowserSession, recentRepositoryStore: RecentRepositoryStore) {
        self.session = session
        self.recentRepositoryStore = recentRepositoryStore
    }

    private var accountSummaries: [SidebarAccountSummary] {
        accountStore.accounts.map {
            SidebarAccountSummary(did: $0.id, handle: $0.handle)
        }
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
                    session.goToLocation(newSource)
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

            // Group by account if any
            ForEach(accountSummaries, id: \.did) { accountSummary in
                let accountRows = rows.filter { $0.section == .account(accountSummary.did) }
                Section(header: Text(accountSummary.handle.isEmpty ? accountSummary.did : accountSummary.handle)) {
                    ForEach(accountRows) { row in
                        rowView(for: row)
                        if row.accountDestination == .sharedDrive,
                           let account = accountStore.account(for: accountSummary.did) {
                            teamDrivesDisclosure(for: account)
                        }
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                Button {
                    session.isLocationPickerPresented = true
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
    private func teamDrivesDisclosure(for account: AccountStore.Account) -> some View {
        let teamModel = accountStore.teamDriveModel(for: account.id)
        let spaceList = accountStore.spaceModel(for: account.id)
        let isExpanded = Binding<Bool>(
            get: { !expandedTeamDriveAccounts.contains(account.id) },
            set: { expanded in
                if expanded {
                    expandedTeamDriveAccounts.remove(account.id)
                } else {
                    expandedTeamDriveAccounts.insert(account.id)
                }
            }
        )

        DisclosureGroup(isExpanded: isExpanded) {
            ForEach(teamModel.teamDrives) { drive in
                teamDriveSidebarRow(drive, account: account, teamModel: teamModel)
            }
            Button {
                newTeamDriveAccountID = account.id
            } label: {
                Label("New Team Drive", systemImage: "plus")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .padding(.vertical, 2)
            .popover(
                isPresented: Binding(
                    get: { newTeamDriveAccountID == account.id },
                    set: { if !$0 { newTeamDriveAccountID = nil } }
                ),
                arrowEdge: .trailing
            ) {
                NewTeamDrivePopover(
                    account: account,
                    teamModel: teamModel,
                    spaceList: spaceList,
                    onCreated: { created in
                        newTeamDriveAccountID = nil
                        openTeamDrive(created, accountID: account.id)
                    },
                    onCancel: { newTeamDriveAccountID = nil }
                )
            }
        } label: {
            Label("Team Drives", systemImage: "person.3")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .task(id: account.id) {
            if teamModel.teamDrives.isEmpty {
                await teamModel.loadTeamDrives(account: account, spaceList: spaceList)
            }
        }
    }

    private func teamDriveSidebarRow(
        _ drive: TeamDriveSummary,
        account: AccountStore.Account,
        teamModel: DriveV3TeamDriveModel
    ) -> some View {
        let isActive = session.path?.source == .account(did: account.id, destination: .sharedDrive)
            && session.path?.driveTeamURI == drive.id
        let isDropTarget = dropTargetedTeamURI == drive.id
        return Button {
            openTeamDrive(drive, accountID: account.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.cyan.gradient)
                Text(drive.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                if drive.isEncrypted {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isActive ? Color.accentColor.opacity(0.18) : Color.clear)
            )
            .overlay {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: 5)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(drive.displayName) · \(drive.memberCount) \(drive.memberCount == 1 ? "member" : "members")")
        .dropDestination(for: URL.self) { urls, _ in
            guard let transferQueue, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            Task { await teamModel.uploadFinderURLs(urls, to: drive, account: account, queue: transferQueue) }
            return true
        } isTargeted: { targeted in
            dropTargetedTeamURI = targeted ? drive.id : (dropTargetedTeamURI == drive.id ? nil : dropTargetedTeamURI)
        }
        .dropDestination(for: DriveDrag.self) { payloads, _ in
            guard let transferQueue, let payload = payloads.first, !payload.ids.isEmpty else { return false }
            let sourceStorage: (any DriveStorage)?
            if let sourceAccountID = payload.sourceAccountID,
               let sourceAccount = accountStore.account(for: sourceAccountID) {
                sourceStorage = try? DriveSpaces(account: sourceAccount).personal()
            } else {
                sourceStorage = driveLibrary?.disk
            }
            guard let sourceStorage else { return false }
            Task {
                await teamModel.uploadDriveItems(
                    payload.ids,
                    from: sourceStorage,
                    to: drive,
                    account: account,
                    queue: transferQueue
                )
            }
            return true
        } isTargeted: { targeted in
            dropTargetedTeamURI = targeted ? drive.id : (dropTargetedTeamURI == drive.id ? nil : dropTargetedTeamURI)
        }
    }

    private func openTeamDrive(_ drive: TeamDriveSummary, accountID: String) {
        let source: BrowserSource = .account(did: accountID, destination: .sharedDrive)
        var path = BrowserPath(source: source)
        path.driveTeamURI = drive.id
        session.navigate(to: path)
    }

    @ViewBuilder
    private func rowView(for row: DriveSidebarRow) -> some View {
        DriveSidebarRowView(row: row, dropTarget: session.activeDriveDropTarget)
            .tag(row.source)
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
