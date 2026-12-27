import AppKit
import Petrel
import SwiftUI

enum SharedTeamsSegment: String, CaseIterable, Identifiable, Hashable {
    case teamDrives = "Team Drives"
    case sharedWithMe = "Shared with Me"
    case sharedByMe = "Shared by Me"

    var id: String { rawValue }
}

enum SharedTeamsSort: String, CaseIterable, Identifiable, Hashable {
    case name = "Name"
    case owner = "Owner / Team"
    case modified = "Date Modified"
    case size = "Size"

    var id: String { rawValue }
}

/// Unified `Shared & Teams` workspace combining Labyrinth-encrypted Atmosphere Groups Team Drives,
/// `Shared with Me`, and `Shared by Me` inside the Finder-native two-row toolbar, inset 38pt table,
/// inline right-hand Access & Policy Inspector, and pinned bottom status bar.
struct SharedTeamsWorkspaceView: View {
    let account: AccountStore.Account
    @Bindable var session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue
    let initialSegment: SharedTeamsSegment
    let openTeamDrive: (TeamDriveSummary) -> Void
    let openSharedSpace: (SpaceRef) -> Void

    @Environment(AccountStore.self) private var accounts
    @AppStorage("ATProtoDrive.showGrid") private var showGrid = false
    @FocusState private var searching: Bool

    @State private var segment: SharedTeamsSegment
    @State private var searchText = ""
    @State private var sortBy: SharedTeamsSort = .name
    @State private var sortAscending = true
    @State private var selectedRowID: String?
    @State private var dropTargetedDriveID: String?
    @State private var compactControls = false
    @State private var showOpenAddress = false
    @State private var showNewTeamDrive = false
    @State private var didInitializeInspector = false

    init(
        account: AccountStore.Account,
        session: BrowserSession,
        refreshToken: Int,
        library: DriveLibrary,
        queue: TransferQueue,
        initialSegment: SharedTeamsSegment = .teamDrives,
        openTeamDrive: @escaping (TeamDriveSummary) -> Void,
        openSharedSpace: @escaping (SpaceRef) -> Void
    ) {
        self.account = account
        self.session = session
        self.refreshToken = refreshToken
        self.library = library
        self.queue = queue
        self.initialSegment = initialSegment
        self.openTeamDrive = openTeamDrive
        self.openSharedSpace = openSharedSpace
        _segment = State(initialValue: initialSegment)
    }

    private var spaceList: SpaceListModel {
        accounts.spaceModel(for: account.id)
    }

    private var teamModel: DriveV3TeamDriveModel {
        accounts.teamDriveModel(for: account.id)
    }

    private var filteredTeamDrives: [TeamDriveSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = teamModel.teamDrives.filter { drive in
            guard !query.isEmpty else { return true }
            return drive.displayName.localizedStandardContains(query)
                || drive.ownerLabel.localizedStandardContains(query)
                || drive.groupDID.localizedStandardContains(query)
        }
        return base.sorted { lhs, rhs in
            let ordered: Bool
            switch sortBy {
            case .name:
                ordered = lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            case .owner:
                ordered = lhs.ownerLabel.localizedStandardCompare(rhs.ownerLabel) == .orderedAscending
            case .modified:
                ordered = (lhs.modifiedAt ?? .distantPast) < (rhs.modifiedAt ?? .distantPast)
            case .size:
                ordered = (lhs.totalBytes ?? -1) < (rhs.totalBytes ?? -1)
            }
            return sortAscending ? ordered : !ordered
        }
    }

    private func sharedSpaces(owned: Bool) -> [SpaceItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = spaceList.spaces.filter {
            $0.accountDID == account.id
                && $0.isOwnAuthority == owned
                && $0.spaceType == SpaceDriveStorage.shareType
        }.filter { space in
            guard !query.isEmpty else { return true }
            let owner = teamModel.formattedHandle(for: space.authorityDID, fallbackAccount: account)
            return space.skey.localizedStandardContains(query)
                || owner.localizedStandardContains(query)
                || space.authorityDID.localizedStandardContains(query)
        }
        return base.sorted { lhs, rhs in
            let lhsOwner = teamModel.formattedHandle(for: lhs.authorityDID, fallbackAccount: account)
            let rhsOwner = teamModel.formattedHandle(for: rhs.authorityDID, fallbackAccount: account)
            let lhsName = owned ? "Shared Copy · \(lhs.skey.prefix(8))" : lhsOwner
            let rhsName = owned ? "Shared Copy · \(rhs.skey.prefix(8))" : rhsOwner
            let ordered: Bool
            switch sortBy {
            case .name, .size, .modified:
                ordered = lhsName.localizedStandardCompare(rhsName) == .orderedAscending
            case .owner:
                ordered = lhsOwner.localizedStandardCompare(rhsOwner) == .orderedAscending
            }
            return sortAscending ? ordered : !ordered
        }
    }

    private var inspectorTarget: DriveAccessInspectorTarget? {
        guard let selectedRowID else { return nil }
        switch segment {
        case .teamDrives:
            if let drive = teamModel.teamDrives.first(where: { $0.id == selectedRowID }) {
                return .teamDrive(drive)
            }
        case .sharedWithMe:
            if let space = sharedSpaces(owned: false).first(where: { $0.id == selectedRowID }) {
                return .sharedSpace(space)
            }
        case .sharedByMe:
            if let space = sharedSpaces(owned: true).first(where: { $0.id == selectedRowID }) {
                return .sharedSpace(space)
            }
        }
        return nil
    }

    private var selectedTeamDrive: TeamDriveSummary? {
        guard segment == .teamDrives else { return nil }
        if let selectedRowID, let match = filteredTeamDrives.first(where: { $0.id == selectedRowID }) {
            return match
        }
        return filteredTeamDrives.first
    }

    private var visibleItemCount: Int {
        switch segment {
        case .teamDrives: filteredTeamDrives.count
        case .sharedWithMe: sharedSpaces(owned: false).count
        case .sharedByMe: sharedSpaces(owned: true).count
        }
    }

    private var totalItemCount: Int {
        switch segment {
        case .teamDrives: teamModel.teamDrives.count
        case .sharedWithMe:
            spaceList.spaces.filter { $0.accountDID == account.id && !$0.isOwnAuthority && $0.spaceType == SpaceDriveStorage.shareType }.count
        case .sharedByMe:
            spaceList.spaces.filter { $0.accountDID == account.id && $0.isOwnAuthority && $0.spaceType == SpaceDriveStorage.shareType }.count
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let layout = DriveInspectorLayout(available: proxy.size)
            let split = layout.stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            split {
                VStack(spacing: 0) {
                    toolbar
                    Divider()
                    if let error = teamModel.error ?? spaceList.error {
                        errorBanner(error)
                    }
                    contentArea
                    Divider()
                    statusBar
                }
                .frame(minWidth: DriveInspectorLayout.fileMinimum, maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChange(for: Bool.self) { $0.size.width < 680 } action: { compactControls = $0 }

                if session.isInspectorPresented {
                    Rectangle()
                        .fill(.separator)
                        .frame(width: layout.stacked ? nil : 1, height: layout.stacked ? 1 : nil)
                        .accessibilityHidden(true)
                    inspectorPane
                        .frame(width: layout.stacked ? nil : DriveAccessInspectorView.defaultWidth, height: layout.height)
                }
            }
            .onAppear {
                if !didInitializeInspector {
                    didInitializeInspector = true
                    if !layout.stacked {
                        session.isInspectorPresented = true
                    }
                }
            }
        }
        .navigationTitle("Shared & Teams")
        .navigationSubtitle(account.handle)
        .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
        .onChange(of: session.driveFindToken) { searching = true }
        .onChange(of: segment) { _, _ in
            selectDefaultRowIfNeeded()
        }
        .task(id: refreshToken) {
            await spaceList.load(account: account)
            await teamModel.loadTeamDrives(account: account, spaceList: spaceList)
            for space in spaceList.spaces where space.accountDID == account.id && space.spaceType == SpaceDriveStorage.shareType {
                teamModel.resolveHandleIfNeeded(for: space.authorityDID, account: account)
            }
            selectDefaultRowIfNeeded()
        }
    }

    // MARK: - Two-Row Finder Toolbar

    private var toolbar: some View {
        VStack(spacing: 12) {
            HStack(spacing: compactControls ? 6 : 10) {
                Button {
                    showNewTeamDrive = true
                } label: {
                    if compactControls {
                        Label("New", systemImage: "plus").labelStyle(.iconOnly)
                    } else {
                        Label("New", systemImage: "plus")
                    }
                }
                .buttonStyle(.borderedProminent)
                .help("Create a new Labyrinth-encrypted Team Drive")
                .popover(isPresented: $showNewTeamDrive, arrowEdge: .bottom) {
                    NewTeamDrivePopover(
                        account: account,
                        teamModel: teamModel,
                        spaceList: spaceList,
                        onCreated: { created in
                            showNewTeamDrive = false
                            segment = .teamDrives
                            selectedRowID = created.id
                            openTeamDrive(created)
                        },
                        onCancel: { showNewTeamDrive = false }
                    )
                }

                Button {
                    uploadToSelectedTeamDrive()
                } label: {
                    if compactControls {
                        Label("Upload", systemImage: "arrow.up.doc").labelStyle(.iconOnly)
                    } else {
                        Label("Upload", systemImage: "arrow.up.doc")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(selectedTeamDrive == nil)
                .help(selectedTeamDrive.map { "Upload files to \($0.displayName)" } ?? "Select a Team Drive to upload files")

                Button {
                    showOpenAddress = true
                } label: {
                    if compactControls {
                        Label("Open Address", systemImage: "link").labelStyle(.iconOnly)
                    } else {
                        Label("Open Address", systemImage: "link")
                    }
                }
                .buttonStyle(.bordered)
                .help("Open a shared copy by pasting an at:space/ address")
                .popover(isPresented: $showOpenAddress, arrowEdge: .bottom) {
                    DriveOpenAddressPopover(
                        account: account,
                        spaceList: spaceList,
                        onOpen: { ref in
                            showOpenAddress = false
                            openSharedSpace(ref)
                        },
                        onCancel: { showOpenAddress = false }
                    )
                }

                Spacer(minLength: 4)

                Picker("View", selection: $segment) {
                    ForEach(SharedTeamsSegment.allCases) { seg in
                        Text(seg.rawValue).tag(seg)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search \(segment.rawValue)", text: $searchText)
                        .textFieldStyle(.plain)
                        .focused($searching)
                        .onExitCommand { searchText = ""; searching = false }
                    if !searchText.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { searchText = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 9)
                .frame(minWidth: 110, idealWidth: 196, maxWidth: 240)
                .background(.quaternary.opacity(0.65), in: .capsule)
                .overlay(Capsule().strokeBorder(searching ? Color.accentColor : .clear, lineWidth: 2))
            }
            .controlSize(compactControls ? .small : .regular)

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text("Shared & Teams")
                        .font(.headline)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(segment.rawValue)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Menu {
                    Picker("Sort by", selection: $sortBy) {
                        ForEach(SharedTeamsSort.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    Divider()
                    Button(sortAscending ? "Sort Descending" : "Sort Ascending",
                           systemImage: sortAscending ? "arrow.down" : "arrow.up") {
                        sortAscending.toggle()
                    }
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Picker("Layout", selection: $showGrid) {
                    Image(systemName: "list.bullet").tag(false).accessibilityLabel("List")
                    Image(systemName: "square.grid.2x2").tag(true).accessibilityLabel("Grid")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 68)
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: - Content Area

    @ViewBuilder
    private var contentArea: some View {
        switch segment {
        case .teamDrives:
            if teamModel.isLoading && teamModel.teamDrives.isEmpty {
                ProgressView("Loading Team Drives…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredTeamDrives.isEmpty {
                ContentUnavailableView {
                    Label(searchText.isEmpty ? "No Team Drives" : "No Matching Team Drives", systemImage: "person.3")
                } description: {
                    Text(searchText.isEmpty
                         ? "Create a Labyrinth-encrypted Team Drive backed by Atmosphere Groups to collaborate privately."
                         : "Try a different search term or switch tabs.")
                } actions: {
                    if searchText.isEmpty {
                        Button("New Team Drive") { showNewTeamDrive = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showGrid {
                teamDrivesGrid(filteredTeamDrives)
            } else {
                teamDrivesTable(filteredTeamDrives)
            }

        case .sharedWithMe:
            let rows = sharedSpaces(owned: false)
            if spaceList.isLoading && rows.isEmpty {
                ProgressView("Loading Shared Copies…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailableView {
                    Label("Nothing Shared with You Yet", systemImage: "person.2")
                } description: {
                    Text("Use Open Address in the toolbar to open a shared Space copy sent by another account.")
                } actions: {
                    Button("Open Address…") { showOpenAddress = true }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showGrid {
                sharedSpacesGrid(rows, owned: false)
            } else {
                sharedSpacesTable(rows, owned: false)
            }

        case .sharedByMe:
            let rows = sharedSpaces(owned: true)
            if spaceList.isLoading && rows.isEmpty {
                ProgressView("Loading Shared Copies…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailableView {
                    Label("No Shared Copies", systemImage: "person.badge.plus")
                } description: {
                    Text("Select files in My Drive and choose Share a Copy to share read-only snapshots.")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showGrid {
                sharedSpacesGrid(rows, owned: true)
            } else {
                sharedSpacesTable(rows, owned: true)
            }
        }
    }

    // MARK: - Inset 38pt File Tables

    private func teamDrivesTable(_ drives: [TeamDriveSummary]) -> some View {
        VStack(spacing: 0) {
            tableHeader(ownerColumnTitle: "Team / Authority")
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(drives) { drive in
                        teamDriveRow(drive)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    private func teamDriveRow(_ drive: TeamDriveSummary) -> some View {
        let isSelected = selectedRowID == drive.id
        let isDropTarget = dropTargetedDriveID == drive.id
        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.cyan.gradient)
                VStack(alignment: .leading, spacing: 1) {
                    Text(drive.displayName)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text("\(drive.memberCount) \(drive.memberCount == 1 ? "member" : "members")")
                        if let itemCount = drive.itemCount {
                            Text("· \(itemCount) \(itemCount == 1 ? "item" : "items")")
                        }
                        if drive.isEncrypted {
                            Image(systemName: "lock.shield.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
            }
            .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)

            Text(drive.ownerLabel)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 150, alignment: .leading)

            Text(drive.modifiedAt?.formatted(date: .abbreviated, time: .shortened) ?? "—")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)

            Text(drive.formattedSize)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 82, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 38)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [5, 3]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedRowID = drive.id
            openTeamDrive(drive)
        }
        .onTapGesture(count: 1) {
            selectedRowID = drive.id
        }
        .contextMenu {
            Button("Open Team Drive", systemImage: "folder") { openTeamDrive(drive) }
            Button("Inspect Access & Policy", systemImage: "sidebar.right") {
                selectedRowID = drive.id
                session.isInspectorPresented = true
            }
            Divider()
            Button("Copy Space Address", systemImage: "doc.on.doc") {
                _ = PasteboardHelper.copyString(drive.spaceRef.uriString())
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            Task { await teamModel.uploadFinderURLs(urls, to: drive, account: account, queue: queue) }
            return true
        } isTargeted: { targeted in
            dropTargetedDriveID = targeted ? drive.id : (dropTargetedDriveID == drive.id ? nil : dropTargetedDriveID)
        }
        .dropDestination(for: DriveDrag.self) { payloads, _ in
            guard let payload = payloads.first, !payload.ids.isEmpty else { return false }
            let sourceStorage: (any DriveStorage)?
            if let sourceAccountID = payload.sourceAccountID,
               let sourceAccount = accounts.account(for: sourceAccountID) {
                sourceStorage = try? DriveSpaces(account: sourceAccount).personal()
            } else {
                sourceStorage = library.disk
            }
            guard let sourceStorage else { return false }
            Task { await teamModel.uploadDriveItems(payload.ids, from: sourceStorage, to: drive, account: account, queue: queue) }
            return true
        } isTargeted: { targeted in
            dropTargetedDriveID = targeted ? drive.id : (dropTargetedDriveID == drive.id ? nil : dropTargetedDriveID)
        }
    }

    private func sharedSpacesTable(_ spaces: [SpaceItem], owned: Bool) -> some View {
        VStack(spacing: 0) {
            tableHeader(ownerColumnTitle: owned ? "Space Key" : "Shared By")
            Divider()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(spaces) { space in
                        sharedSpaceRow(space, owned: owned)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        }
    }

    private func sharedSpaceRow(_ space: SpaceItem, owned: Bool) -> some View {
        let isSelected = selectedRowID == space.id
        let ownerDisplay = teamModel.formattedHandle(for: space.authorityDID, fallbackAccount: account)
        let title = owned ? "Shared Copy · \(space.skey.prefix(8))" : ownerDisplay
        let isSaved = spaceList.isCustomSpace(space, accountDID: account.id)
        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.person.crop")
                    .font(.system(size: 19))
                    .foregroundStyle(.indigo.gradient)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(owned ? "Read-only copy" : (isSaved ? "Read only · Saved" : "Read only"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)

            Text(owned ? String(space.skey.prefix(12)) : ownerDisplay)
                .font(owned ? .callout.monospaced() : .callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 150, alignment: .leading)

            Text("—")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 130, alignment: .leading)

            Text("—")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 38)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selectedRowID = space.id
            openSharedSpace(space.ref)
        }
        .onTapGesture(count: 1) {
            selectedRowID = space.id
        }
        .onAppear {
            teamModel.resolveHandleIfNeeded(for: space.authorityDID, account: account)
        }
        .contextMenu {
            Button("Open Shared Copy", systemImage: "folder") { openSharedSpace(space.ref) }
            Button("Inspect Access", systemImage: "sidebar.right") {
                selectedRowID = space.id
                session.isInspectorPresented = true
            }
            Divider()
            Button("Copy Space Address", systemImage: "doc.on.doc") {
                _ = PasteboardHelper.copyString(space.ref.uriString())
            }
            if !owned && isSaved {
                Button("Forget Saved Address", systemImage: "bookmark.slash", role: .destructive) {
                    spaceList.removeCustomSpace(space, accountDID: account.id)
                    Task { await spaceList.load(account: account) }
                }
            }
        }
    }

    private func tableHeader(ownerColumnTitle: String) -> some View {
        HStack(spacing: 12) {
            columnHeader("Name", sort: .name, alignment: .leading)
                .frame(minWidth: 180, maxWidth: .infinity, alignment: .leading)
            columnHeader(ownerColumnTitle, sort: .owner, alignment: .leading)
                .frame(width: 150, alignment: .leading)
            columnHeader("Date Modified", sort: .modified, alignment: .leading)
                .frame(width: 130, alignment: .leading)
            columnHeader("Size", sort: .size, alignment: .trailing)
                .frame(width: 82, alignment: .trailing)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 7)
        .background(.bar.opacity(0.5))
    }

    private func columnHeader(_ title: String, sort: SharedTeamsSort, alignment: Alignment) -> some View {
        Button {
            if sortBy == sort {
                sortAscending.toggle()
            } else {
                sortBy = sort
                sortAscending = true
            }
        } label: {
            HStack(spacing: 4) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(sortBy == sort ? .primary : .secondary)
                if sortBy == sort {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Grid Mode

    private func teamDrivesGrid(_ drives: [TeamDriveSummary]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 14)], spacing: 14) {
                ForEach(drives) { drive in
                    let isSelected = selectedRowID == drive.id
                    VStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(.cyan.gradient)
                        VStack(spacing: 2) {
                            Text(drive.displayName)
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            Text("\(drive.memberCount) \(drive.memberCount == 1 ? "member" : "members")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        selectedRowID = drive.id
                        openTeamDrive(drive)
                    }
                    .onTapGesture(count: 1) {
                        selectedRowID = drive.id
                    }
                }
            }
            .padding(18)
        }
    }

    private func sharedSpacesGrid(_ spaces: [SpaceItem], owned: Bool) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 14)], spacing: 14) {
                ForEach(spaces) { space in
                    let isSelected = selectedRowID == space.id
                    let owner = teamModel.formattedHandle(for: space.authorityDID, fallbackAccount: account)
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.person.crop")
                            .font(.system(size: 42))
                            .foregroundStyle(.indigo.gradient)
                        VStack(spacing: 2) {
                            Text(owned ? "Copy · \(space.skey.prefix(8))" : owner)
                                .font(.callout.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                            Text("Read only")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        selectedRowID = space.id
                        openSharedSpace(space.ref)
                    }
                    .onTapGesture(count: 1) {
                        selectedRowID = space.id
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - Right-hand Inspector Pane

    @ViewBuilder
    private var inspectorPane: some View {
        if let target = inspectorTarget {
            DriveAccessInspectorView(
                target: target,
                account: account,
                teamModel: teamModel,
                spaceList: spaceList
            )
            .id(target.id)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "person.2.fill")
                        .font(.title)
                        .foregroundStyle(.indigo.gradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Access & Policy").font(.headline)
                        Text("No selection").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Divider()
                Text("Select a Team Drive or shared copy to inspect members, roles, encryption status, and copy its Space address.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.background)
        }
    }

    // MARK: - Pinned Bottom Status Bar

    private var statusBar: some View {
        let activeJob = queue.jobs.first(where: { $0.state.isActive })
        let totalBytes = teamModel.teamDrives.compactMap(\.totalBytes).reduce(Int64(0), +)
        return HStack(spacing: 12) {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(visibleItemCount == 1 ? "1 item" : "\(visibleItemCount.formatted()) items")
                    .monospacedDigit()
            } else {
                Text("\(visibleItemCount.formatted()) of \(totalItemCount.formatted()) items")
                    .monospacedDigit()
            }

            if let activeJob {
                Divider().frame(height: 12)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(activeJob.title)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if let notice = teamModel.transferNotice {
                Divider().frame(height: 12)
                Label(notice, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)

            if segment == .teamDrives {
                Label("Encrypted", systemImage: "lock.shield.fill")
                    .foregroundStyle(.green)
            } else {
                Label("Read only", systemImage: "eye")
                    .foregroundStyle(.secondary)
            }

            if totalBytes > 0 && segment == .teamDrives {
                Divider().frame(height: 12)
                Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.bar)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
    }

    private func selectDefaultRowIfNeeded() {
        if inspectorTarget != nil { return }
        switch segment {
        case .teamDrives:
            selectedRowID = filteredTeamDrives.first?.id
        case .sharedWithMe:
            selectedRowID = sharedSpaces(owned: false).first?.id
        case .sharedByMe:
            selectedRowID = sharedSpaces(owned: true).first?.id
        }
    }

    private func uploadToSelectedTeamDrive() {
        guard let drive = selectedTeamDrive else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.prompt = "Upload"
        panel.message = "Files uploaded to “\(drive.displayName)” are end-to-end encrypted with Labyrinth before leaving this Mac."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        Task { await teamModel.uploadFinderURLs(urls, to: drive, account: account, queue: queue) }
    }
}

// MARK: - On-Demand Open Address Popover

struct DriveOpenAddressPopover: View {
    let account: AccountStore.Account
    let spaceList: SpaceListModel
    let onOpen: (SpaceRef) -> Void
    let onCancel: () -> Void

    @State private var address = ""
    @State private var saveToShared = true
    @State private var isOpening = false
    @State private var errorMessage: String?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Open Shared Address", systemImage: "link")
                .font(.headline)
            Text("Paste an at:space/ address from the sender. Only accounts with permission can open the files.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("at:space/did:plc:…/blue.catbird.drive.share/…", text: $address)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .focused($fieldFocused)
                .disabled(isOpening)
                .onChange(of: address) { errorMessage = nil }
                .onSubmit { openAddress() }
            Toggle("Remember address in Shared with Me on this Mac", isOn: $saveToShared)
                .font(.callout)
                .disabled(isOpening)
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                if isOpening { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Open") { openAddress() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isOpening)
            }
        }
        .padding(18)
        .frame(width: 400)
        .onAppear { fieldFocused = true }
    }

    private func openAddress() {
        let normalized = LegacySpaceURI.normalized(address.trimmingCharacters(in: .whitespacesAndNewlines))
        do {
            let ref = try SpaceRef(uriString: normalized)
            let storage = try DriveSpaces(account: account).openShare(ref.uriString())
            errorMessage = nil
            if saveToShared {
                isOpening = true
                Task {
                    defer { isOpening = false }
                    try? await spaceList.openSpace(
                        uriString: ref.uriString(),
                        accountDID: account.id,
                        credentialTransport: { targetRef in
                            guard targetRef == ref else { throw DriveError.invalidLocation }
                            _ = try await storage.load()
                        }
                    )
                    onOpen(ref)
                }
            } else {
                onOpen(ref)
            }
        } catch {
            errorMessage = "Enter a valid at:space/ address for a shared ATProtoDrive copy."
        }
    }
}

// MARK: - New Team Drive Popover

struct NewTeamDrivePopover: View {
    let account: AccountStore.Account
    let teamModel: DriveV3TeamDriveModel
    let spaceList: SpaceListModel
    let onCreated: (TeamDriveSummary) -> Void
    let onCancel: () -> Void

    @State private var name = ""
    @State private var includeReadOnlyRole = false
    @State private var recoveryCode = ""
    @State private var confirmedSaved = false
    @State private var copiedCode = false
    @State private var isCreating = false
    @State private var errorMessage: String?
    @FocusState private var nameFocused: Bool

    private var selectedRoles: [SpaceGroupRoleGrant] {
        var roles: Set<TeamDriveRole> = [.admin, .member]
        if includeReadOnlyRole { roles.insert(.readOnly) }
        return DriveV3TeamDriveModel.policyGrants(for: roles)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.indigo.gradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Team Drive").font(.headline)
                    Text("Private Atmosphere Group · Labyrinth E2EE")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("Team Drive name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .disabled(isCreating)

            Toggle("Include Read-only member role in policy", isOn: $includeReadOnlyRole)
                .font(.callout)
                .disabled(isCreating)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Labyrinth Recovery Code")
                    .font(.subheadline.weight(.semibold))
                Text("Every file, folder name, and index revision is encrypted before upload. Save this recovery code in a secure vault.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(recoveryCode)
                    .font(.caption.monospaced())
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                    .textSelection(.enabled)
                HStack {
                    Button(copiedCode ? "Copied" : "Copy Code", systemImage: copiedCode ? "checkmark" : "doc.on.doc") {
                        _ = SecurePasteboard.copySecret(recoveryCode)
                        copiedCode = true
                    }
                    .controlSize(.small)
                    Spacer()
                }
                Toggle("I saved this 40-character recovery code", isOn: $confirmedSaved)
                    .font(.callout)
                    .disabled(isCreating)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                if isCreating { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isCreating)
                Button("Create Team Drive") { createDrive() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        isCreating
                            || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || recoveryCode.isEmpty
                            || !confirmedSaved
                    )
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear {
            nameFocused = true
            if recoveryCode.isEmpty {
                recoveryCode = (try? DriveSpaceCipher.generateRecoveryCode()) ?? ""
            }
        }
    }

    private func createDrive() {
        guard !isCreating else { return }
        isCreating = true
        errorMessage = nil
        let targetName = name
        let roles = selectedRoles
        let code = recoveryCode
        Task {
            defer { isCreating = false }
            do {
                let summary = try await teamModel.createTeamDrive(
                    name: targetName,
                    account: account,
                    roles: roles,
                    recoveryCode: code,
                    spaceList: spaceList
                )
                onCreated(summary)
            } catch {
                errorMessage = DriveBrowser.describe(error)
            }
        }
    }
}
