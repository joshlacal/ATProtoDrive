import Petrel
import SwiftUI

struct OmniLocationPaletteOverlay: View {
    let session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @Environment(DriveLibrary.self) private var driveLibrary
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let accounts = DriveSidebarProjection.accountSummaries(from: accountStore)
        let effectiveShowDeveloperTools = showDeveloperTools || session.forceDeveloperTools
        let locations = DriveSidebarProjection.rows(
            accounts: accounts,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries,
            showDeveloperTools: effectiveShowDeveloperTools
        )

        ZStack(alignment: .top) {
            Color.black.opacity(colorScheme == .dark ? 0.44 : 0.20)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    session.dismissOmniPalette()
                }

            OmniLocationPaletteView(
                rows: locations,
                current: session.selectedSource,
                intent: session.omniPaletteIntent,
                showDeveloperTools: effectiveShowDeveloperTools,
                resolver: ATProtoIdentifierResolver(repositoryService: publicRepositoryStore.repositoryService),
                driveSearcher: driveLibrary.searchIndex,
                accounts: accountStore.accounts,
                defaultAccountDID: defaultSpaceAccountDID,
                onSelectLocation: { source in
                    session.dismissOmniPalette()
                    session.goToLocation(source)
                },
                onSelectDriveFile: { match in
                    session.dismissOmniPalette()
                    session.navigate(to: match.targetPath)
                },
                onOpenPublicRepository: { identifier in
                    try await openPublicRepository(identifier)
                },
                onSignInAccount: { handle in
                    try await signInAccount(handle)
                },
                onOpenSpace: { uriString, account in
                    try await openSpace(
                        uriString: uriString,
                        account: account,
                        intent: session.omniPaletteIntent,
                        showDeveloperTools: effectiveShowDeveloperTools,
                        forceDiagnostics: false
                    )
                },
                onInspectSpaceDiagnostics: { uriString, account in
                    try await openSpace(
                        uriString: uriString,
                        account: account,
                        intent: session.omniPaletteIntent,
                        showDeveloperTools: effectiveShowDeveloperTools,
                        forceDiagnostics: true
                    )
                },
                onIntentChange: { nextIntent in
                    session.omniPaletteIntent = nextIntent
                },
                onDismiss: {
                    session.dismissOmniPalette()
                }
            )
            .padding(.top, 84)
            .padding(.horizontal, 24)
        }
        .task {
            await driveLibrary.ensureLocalIndexLoaded()
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.985, anchor: .top)))
    }

    private var defaultSpaceAccountDID: String {
        if case .account(let did, _) = session.selectedSource,
           accountStore.account(for: did) != nil {
            return did
        }
        return accountStore.activeAccount?.id ?? accountStore.accounts.first?.id ?? ""
    }

    private func openPublicRepository(_ identifier: String) async throws -> OmniPaletteActionCompletion? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let target = RepositoryTarget.publicIdentifier(trimmed)
        let previousTarget = publicRepositoryStore.target
        await PublicRepositoryOpenCoordinator.open(
            target,
            store: publicRepositoryStore,
            session: session,
            recents: recentRepositoryStore
        )

        try Task.checkCancellation()
        guard publicRepositoryStore.target == target else { return nil }

        switch publicRepositoryStore.state {
        case .loaded:
            return {
                session.dismissOmniPalette()
            }
        case .failed(_, let failure):
            if let previousTarget, previousTarget != target {
                await PublicRepositoryOpenCoordinator.restorePreviousTarget(
                    previousTarget,
                    store: publicRepositoryStore,
                    session: session
                )
            }
            throw failure
        case .idle, .loading:
            return nil
        }
    }

    private func signInAccount(_ handle: String) async throws -> OmniPaletteActionCompletion? {
        let trimmed = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let previousIDs = Set(accountStore.accounts.map(\.id))
        try await accountStore.signIn(handle: trimmed)

        let normalizedHandle = trimmed.lowercased()
        let authenticated = accountStore.accounts.first(where: { !previousIDs.contains($0.id) })
            ?? accountStore.accounts.first(where: { $0.handle.lowercased() == normalizedHandle })
            ?? accountStore.activeAccount

        return {
            session.dismissOmniPalette()
            if let authenticated {
                session.goToLocation(.account(did: authenticated.id, destination: .drive))
            }
        }
    }

    private func openSpace(
        uriString: String,
        account: AccountStore.Account,
        intent: OmniPaletteIntent = .general,
        showDeveloperTools: Bool = false,
        forceDiagnostics: Bool = false
    ) async throws -> OmniPaletteActionCompletion? {
        let model = accountStore.spaceModel(for: account.id)
        let opened = try await model.openSpace(uriString: uriString, account: account)
        let route = DriveSpaceURIRouter.resolve(opened)
        let shouldForceDiagnostics = forceDiagnostics || (showDeveloperTools && intent == .openSpace)
        return {
            session.dismissOmniPalette()
            if !shouldForceDiagnostics, case .teamDrives(let spaceURI) = route.destination {
                TeamDriveLocalStore.addCustomSpaceURI(spaceURI, for: account.id)
            }
            DriveSpaceURIRouter.apply(
                route,
                accountDID: account.id,
                to: session,
                forceDiagnostics: shouldForceDiagnostics
            )
        }
    }
}

public struct OmniLocationPaletteView: View {
    let rows: [DriveSidebarRow]
    let current: BrowserSource?
    let showDeveloperTools: Bool
    let accounts: [AccountStore.Account]
    let onSelectLocation: (BrowserSource) -> Void
    let onSelectDriveFile: (OmniDriveFileMatch) -> Void
    let onOpenPublicRepository: @MainActor (String) async throws -> OmniPaletteActionCompletion?
    let onSignInAccount: @MainActor (String) async throws -> OmniPaletteActionCompletion?
    let onOpenSpace: @MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion?
    let onInspectSpaceDiagnostics: (@MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion?)?
    let onIntentChange: ((OmniPaletteIntent) -> Void)?
    let onDismiss: () -> Void

    @State private var model: OmniPaletteModel
    @State private var hoveredRowID: OmniPaletteRowID?
    @FocusState private var isInputFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        rows: [DriveSidebarRow],
        current: BrowserSource?,
        intent: OmniPaletteIntent = .general,
        showDeveloperTools: Bool = false,
        resolver: any ATProtoIdentifierResolving = ATProtoIdentifierResolver(),
        driveSearcher: (any OmniDriveFileSearching)? = nil,
        accounts: [AccountStore.Account] = [],
        defaultAccountDID: String = "",
        onSelectLocation: @escaping (BrowserSource) -> Void,
        onSelectDriveFile: @escaping (OmniDriveFileMatch) -> Void = { _ in },
        onOpenPublicRepository: @escaping @MainActor (String) async throws -> OmniPaletteActionCompletion? = { _ in nil },
        onSignInAccount: @escaping @MainActor (String) async throws -> OmniPaletteActionCompletion? = { _ in nil },
        onOpenSpace: @escaping @MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion? = { _, _ in nil },
        onInspectSpaceDiagnostics: (@MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion?)? = nil,
        onIntentChange: ((OmniPaletteIntent) -> Void)? = nil,
        onDismiss: @escaping () -> Void = {}
    ) {
        self.rows = rows
        self.current = current
        self.showDeveloperTools = showDeveloperTools
        self.accounts = accounts
        self.onSelectLocation = onSelectLocation
        self.onSelectDriveFile = onSelectDriveFile
        self.onOpenPublicRepository = onOpenPublicRepository
        self.onSignInAccount = onSignInAccount
        self.onOpenSpace = onOpenSpace
        self.onInspectSpaceDiagnostics = onInspectSpaceDiagnostics
        self.onIntentChange = onIntentChange
        self.onDismiss = onDismiss

        let initialModel = OmniPaletteModel(
            rows: rows,
            intent: intent,
            showDeveloperTools: showDeveloperTools,
            resolver: resolver,
            driveSearcher: driveSearcher
        )
        initialModel.selectedSpaceAccountDID = defaultAccountDID.isEmpty
            ? (accounts.first?.id ?? "")
            : defaultAccountDID
        _model = State(initialValue: initialModel)
    }

    private var activeSpaceAccount: AccountStore.Account? {
        if let matched = accounts.first(where: { $0.id == model.selectedSpaceAccountDID }) {
            return matched
        }
        return accounts.first
    }

    private var panelShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    private var panelBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
    }

    private var panelShadowColor: Color {
        Color.black.opacity(colorScheme == .dark ? 0.48 : 0.18)
    }

    public var body: some View {
        let driveFiles = model.matchingDriveFiles
        let groups = model.groupedLocationSections
        let actions = model.resolutionActions
        let highlighted = model.effectiveHighlightedRowID

        VStack(spacing: 0) {
            inputHeader
            if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                quickIntentStrip
                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)
            }
            resultsList(driveFiles: driveFiles, groups: groups, actions: actions, highlighted: highlighted)
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
            footerBar
        }
        .frame(width: 580)
        .background {
            if reduceTransparency {
                panelShape.fill(DriveTheme.workspaceCanvas)
            } else {
                panelShape.fill(.ultraThickMaterial)
            }
        }
        .clipShape(panelShape)
        .overlay(
            panelShape
                .strokeBorder(panelBorderColor, lineWidth: 1)
        )
        .shadow(color: panelShadowColor, radius: 28, x: 0, y: 14)
        .background {
            // Single window-level shortcut receivers so Esc never double-fires while busy
            // and Cmd+Return triggers secondary OAuth sign-in cleanly.
            ZStack {
                Button("") {
                    handleEscape()
                }
                .keyboardShortcut(.cancelAction)

                if let handle = model.signInHandleForShortcut, !model.isBusy {
                    Button("") {
                        startSignIn(handle: handle)
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        .onKeyPress(.upArrow) {
            guard !model.isBusy else { return .ignored }
            model.moveSelection(delta: -1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !model.isBusy else { return .ignored }
            model.moveSelection(delta: 1)
            return .handled
        }
        .onChange(of: rows) { _, newRows in
            model.updateRows(newRows)
        }
        .onChange(of: showDeveloperTools) { _, newValue in
            model.updateShowDeveloperTools(newValue)
        }
        .onAppear {
            isInputFocused = true
        }
        .onDisappear {
            model.cancelPendingResolution()
            model.cancelActiveAction()
        }
    }

    private var inputHeader: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: intentSymbol(for: model.activeIntent))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isInputFocused ? intentAccent(for: model.activeIntent) : .secondary)
                    .frame(width: 20)

                TextField(
                    model.activeIntent.placeholder(showDeveloperTools: showDeveloperTools),
                    text: Binding(
                        get: { model.query },
                        set: { model.handleQueryChange($0) }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(size: 17, weight: .regular))
                .autocorrectionDisabled()
                .disabled(model.isBusy)
                .focused($isInputFocused)
                .onSubmit {
                    commitHighlightedRow()
                }
                .accessibilityLabel("Omni-Palette Search")
                .accessibilityHint(
                    showDeveloperTools
                        ? "Type a location, ATProto handle, DID, Bluesky URL, or Space URI. Use arrow keys to navigate and Return to open."
                        : "Type a Drive location, ATProto handle, or paste a share link. Use arrow keys to navigate and Return to open."
                )

                if let note = model.extractedIdentifierNote {
                    Text(note)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(DriveTheme.selectionFill, in: Capsule())
                        .lineLimit(1)
                }

                if model.resolutionState.isResolving {
                    ProgressView()
                        .controlSize(.small)
                }

                if !model.query.isEmpty, !model.isBusy {
                    Button {
                        model.handleQueryChange("")
                        isInputFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear")
                    .accessibilityLabel("Clear Search")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)

            Rectangle()
                .fill(isInputFocused ? intentAccent(for: model.activeIntent).opacity(0.85) : DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }

    private var quickIntentStrip: some View {
        HStack(spacing: 6) {
            ForEach(model.visibleIntents, id: \.self) { intent in
                switch intent {
                case .general:
                    intentChip("All Locations", intent: .general, symbol: "magnifyingglass")
                case .openPublicRepository:
                    intentChip("Public Repo", intent: .openPublicRepository, symbol: "globe")
                case .openSpace:
                    intentChip("Open Space", intent: .openSpace, symbol: "square.stack.3d.up")
                case .addAccount:
                    intentChip("Sign In", intent: .addAccount, symbol: "person.badge.key")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DriveTheme.subtleSurfaceFill)
    }

    private func intentChip(_ title: String, intent: OmniPaletteIntent, symbol: String) -> some View {
        let active = model.activeIntent == intent
        let chipShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return Button {
            model.selectIntent(intent)
            onIntentChange?(intent)
            isInputFocused = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption2.weight(active ? .semibold : .medium))
                Text(title)
                    .font(.caption.weight(active ? .semibold : .medium))
            }
            .foregroundStyle(active ? DriveTheme.systemAccent : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                active ? DriveTheme.selectionFill : DriveTheme.subtleSurfaceFill,
                in: chipShape
            )
            .overlay(
                chipShape
                    .strokeBorder(
                        active ? DriveTheme.systemAccent.opacity(0.5) : DriveTheme.hairlineDivider,
                        lineWidth: 1
                    )
            )
            .clipShape(chipShape)
            .contentShape(chipShape)
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func intentSymbol(for intent: OmniPaletteIntent) -> String {
        switch intent {
        case .general: "magnifyingglass"
        case .openPublicRepository: "globe"
        case .openSpace: "square.stack.3d.up"
        case .addAccount: "key"
        }
    }

    private func intentAccent(for intent: OmniPaletteIntent) -> Color {
        switch intent {
        case .openSpace: .indigo
        default: DriveTheme.systemAccent
        }
    }

    private func resultsList(
        driveFiles: [OmniDriveFileMatch],
        groups: [OmniLocationGroup],
        actions: [OmniResolutionAction],
        highlighted: OmniPaletteRowID?
    ) -> some View {
        let hasQuery = !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showsFilesSection = !driveFiles.isEmpty || (hasQuery && model.omittedLockedWorkspaceCount > 0)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !actions.isEmpty, model.activeIntent != .general {
                        resolutionSection(actions: actions, highlighted: highlighted)
                        if showsFilesSection || !groups.isEmpty {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .padding(.vertical, 4)
                        }
                    }

                    if showsFilesSection {
                        driveFilesSection(files: driveFiles, highlighted: highlighted)
                        if !groups.isEmpty {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                        }
                    }

                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                        }
                        sectionHeader(group.title, count: group.rows.count)
                        VStack(spacing: 2) {
                            ForEach(group.rows) { row in
                                let rowID = OmniPaletteRowID.location(row.source)
                                locationRow(row, selected: highlighted == rowID, hovered: hoveredRowID == rowID)
                                    .id(rowID)
                                    .onHover { isHovering in
                                        hoveredRowID = isHovering ? rowID : (hoveredRowID == rowID ? nil : hoveredRowID)
                                    }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }

                    if !actions.isEmpty, model.activeIntent == .general {
                        if showsFilesSection || !groups.isEmpty {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .padding(.vertical, 2)
                        }
                        resolutionSection(actions: actions, highlighted: highlighted)
                    }

                    if driveFiles.isEmpty && groups.isEmpty && actions.isEmpty {
                        emptyResultsView
                    }
                }
            }
            .frame(maxHeight: 356)
            .onChange(of: highlighted) { _, newValue in
                if let newValue {
                    if reduceMotion {
                        proxy.scrollTo(newValue, anchor: .center)
                    } else {
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(newValue, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func driveFilesSection(
        files: [OmniDriveFileMatch],
        highlighted: OmniPaletteRowID?
    ) -> some View {
        sectionHeader("Files & Folders", count: files.count)
        if !files.isEmpty {
            VStack(spacing: 2) {
                ForEach(files) { match in
                    let rowID = OmniPaletteRowID.driveFile(match.id)
                    driveFileRow(match, selected: highlighted == rowID, hovered: hoveredRowID == rowID)
                        .id(rowID)
                        .onHover { isHovering in
                            hoveredRowID = isHovering ? rowID : (hoveredRowID == rowID ? nil : hoveredRowID)
                        }
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, model.omittedLockedWorkspaceCount > 0 ? 4 : 8)
        }
        if model.omittedLockedWorkspaceCount > 0 {
            HStack(spacing: 5) {
                Image(systemName: "lock")
                    .font(.system(size: 10, weight: .medium))
                Text(model.omittedLockedWorkspaceCount == 1
                     ? "1 locked vault excluded from search"
                     : "\(model.omittedLockedWorkspaceCount) locked vaults excluded from search")
                    .font(.system(size: 11))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
    }

    private func driveFileRow(_ match: OmniDriveFileMatch, selected: Bool, hovered: Bool) -> some View {
        Button {
            onSelectDriveFile(match)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: match.symbolName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(match.isFolder ? DriveTheme.systemAccent : .secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(match.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Text(match.provenanceSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if match.matchedByContent {
                    Text("Matches content")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if selected {
                    keycap("↵")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .contentShape(Rectangle())
            .background(
                rowBackground(selected: selected, hovered: hovered),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    .strokeBorder(selected ? DriveTheme.systemAccent.opacity(0.35) : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .help("\(match.name) — \(match.provenanceSubtitle)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func resolutionSection(
        actions: [OmniResolutionAction],
        highlighted: OmniPaletteRowID?
    ) -> some View {
        sectionHeader(showDeveloperTools ? "Live ATProto Resolution" : "Direct Action", count: actions.count)
        VStack(spacing: 2) {
            ForEach(actions) { action in
                resolutionActionRow(action, selected: highlighted == action.id, hovered: hoveredRowID == action.id)
                    .id(action.id)
                    .onHover { isHovering in
                        hoveredRowID = isHovering ? action.id : (hoveredRowID == action.id ? nil : hoveredRowID)
                    }
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)

        if case .spaceURI(let reference) = model.detectedIdentifier {
            spaceAccountSelectorRow(reference: reference)
        }
    }

    private func sectionHeader(_ title: String, count: Int? = nil) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer(minLength: 0)
            if let count, count > 0 {
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 5)
    }

    private func locationRow(_ row: DriveSidebarRow, selected: Bool, hovered: Bool) -> some View {
        Button {
            onSelectLocation(row.source)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: row.symbolName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(iconColor(for: row))
                    .frame(width: 20)

                Text(row.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if row.accountDestination == .spaces {
                    Text("Space")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.indigo)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.indigo.opacity(0.14), in: Capsule())
                } else {
                    Text(row.locationName)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if row.source == current {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(DriveTheme.systemAccent)
                        .accessibilityLabel("Current location")
                }

                Spacer(minLength: 8)

                if let rightMono = monospacedIdentifier(for: row) {
                    Text(rightMono)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 210, alignment: .trailing)
                }

                if selected {
                    keycap("↵")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .contentShape(Rectangle())
            .background(
                rowBackground(selected: selected, hovered: hovered),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    .strokeBorder(selected ? DriveTheme.systemAccent.opacity(0.35) : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .help(row.accountDID ?? row.subtitle ?? row.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func rowBackground(selected: Bool, hovered: Bool) -> Color {
        if selected { return DriveTheme.selectionFill }
        if hovered { return DriveTheme.hoverFill }
        return .clear
    }

    @ViewBuilder
    private func resolutionActionRow(_ action: OmniResolutionAction, selected: Bool, hovered: Bool) -> some View {
        switch action {
        case .openPublicRepository(let identifier, let resolved):
            Button {
                startOpenPublicRepository(identifier: resolved?.did ?? identifier)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(selected ? DriveTheme.systemAccent : .secondary)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Open Public Repository")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if resolved != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(DriveTheme.encryptedGreen)
                                    .help("Resolved on ATProto network")
                            }
                        }

                        Text(repositorySubtitle(identifier: identifier, resolved: resolved))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 10)

                    if selected {
                        keycap("↵")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    rowBackground(selected: selected, hovered: hovered),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .strokeBorder(selected ? DriveTheme.systemAccent.opacity(0.35) : .clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
            .accessibilityAddTraits(selected ? .isSelected : [])

        case .signInAccount(let handle, let resolved):
            Button {
                startSignIn(handle: handle)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "key")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selected ? DriveTheme.systemAccent : .secondary)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sign In as \(handle)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let resolved {
                            Text("\(resolved.compactDID) · \(resolved.pdsHost)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Authenticate with OAuth")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 10)

                    if selected {
                        keycap("↵")
                    } else {
                        keycap("⌘↵")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    rowBackground(selected: selected, hovered: hovered),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .strokeBorder(selected ? DriveTheme.systemAccent.opacity(0.35) : .clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
            .accessibilityAddTraits(selected ? .isSelected : [])

        case .openSpace(let reference):
            let route = DriveSpaceURIRouter.resolve(reference)
            let destination = OmniSpaceDestination.resolve(
                spaceType: reference.spaceType,
                authorityDID: reference.authorityDID,
                canonicalURI: reference.canonicalURI,
                accountDID: activeSpaceAccount?.id ?? model.selectedSpaceAccountDID,
                intent: model.activeIntent,
                showDeveloperTools: showDeveloperTools
            )
            let presentation = spaceRowPresentation(for: destination, reference: reference)
            let effectiveIsDrive = route.destination.isDriveDestination
                && !(showDeveloperTools && model.activeIntent == .openSpace)
            let symbolName = effectiveIsDrive ? route.symbolName : presentation.symbolName
            let title = effectiveIsDrive ? route.actionTitle : presentation.title
            let destinationLabel = effectiveIsDrive ? route.destinationLabel : "Spaces"
            let usesVaultGradient = !effectiveIsDrive && presentation.usesVaultGradient
            Button {
                startOpenSpace(reference: reference)
            } label: {
                HStack(spacing: 10) {
                    if usesVaultGradient {
                        Image(systemName: symbolName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(DriveTheme.vaultIndigoGradient)
                            .frame(width: 20)
                    } else {
                        Image(systemName: symbolName)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(selected ? DriveTheme.systemAccent : .secondary)
                            .frame(width: 20)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(destinationLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(effectiveIsDrive ? DriveTheme.systemAccent : .indigo)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (effectiveIsDrive ? DriveTheme.selectionFill : Color.indigo.opacity(0.14)),
                                    in: Capsule()
                                )
                            if reference.isLegacyConverted {
                                Text("Legacy URI")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(DriveTheme.conflictAmber)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(DriveTheme.conflictAmber.opacity(0.14), in: Capsule())
                            }
                        }

                        Text(presentation.subtitle)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 10)

                    if selected, activeSpaceAccount != nil {
                        keycap("↵")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    rowBackground(selected: selected, hovered: hovered),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .strokeBorder(
                            selected
                                ? (presentation.usesVaultGradient ? Color.indigo.opacity(0.45) : DriveTheme.systemAccent.opacity(0.35))
                                : .clear,
                            lineWidth: 1
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy || activeSpaceAccount == nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    private func spaceRowPresentation(
        for destination: OmniSpaceDestination,
        reference: SpaceURIReference
    ) -> (symbolName: String, title: String, subtitle: String, usesVaultGradient: Bool) {
        switch destination {
        case .sharedDrive:
            return (
                symbolName: "folder.badge.person.crop",
                title: "Open in Shared with Me",
                subtitle: "Shared copy · \(reference.authorityDID)",
                usesVaultGradient: false
            )
        case .teamDrives:
            return (
                symbolName: "person.3.fill",
                title: "Open in Team Drives",
                subtitle: "Team Drive · \(reference.authorityDID)",
                usesVaultGradient: false
            )
        case .personalDrive:
            return (
                symbolName: "folder.fill",
                title: "Open in My Drive",
                subtitle: "My Drive · \(reference.authorityDID)",
                usesVaultGradient: false
            )
        case .rawSpacesInspector:
            return (
                symbolName: "square.stack.3d.up.fill",
                title: "Open Space \(reference.skey)",
                subtitle: "\(reference.spaceType) · \(reference.authorityDID)",
                usesVaultGradient: true
            )
        }
    }

    @ViewBuilder
    private func spaceAccountSelectorRow(reference: SpaceURIReference) -> some View {
        let route = DriveSpaceURIRouter.resolve(reference)
        let showDiagnosticsAction = route.destination.isDriveDestination
            && activeSpaceAccount != nil
            && onInspectSpaceDiagnostics != nil
        if accounts.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 12))
                    .foregroundStyle(DriveTheme.conflictAmber)
                Text(
                    showDeveloperTools
                        ? "Sign in to an ATProto account first to open a permissioned Space."
                        : "Sign in to an ATProto account first to open this Drive link."
                )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        } else if accounts.count > 1 || showDiagnosticsAction {
            @Bindable var bindableModel = model
            HStack(spacing: 8) {
                if accounts.count > 1 {
                    Text(showDeveloperTools ? "Open Space as" : "Open with account")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("Account", selection: $bindableModel.selectedSpaceAccountDID) {
                        ForEach(accounts) { account in
                            Text(account.handle.isEmpty ? account.id : account.handle)
                                .tag(account.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                }
                Spacer(minLength: 8)
                if showDiagnosticsAction {
                    Button {
                        startInspectSpaceDiagnostics(reference: reference)
                    } label: {
                        Label("Inspect in Spaces Diagnostics", systemImage: "square.stack.3d.up")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(model.isBusy)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    private var emptyResultsView: some View {
        VStack(spacing: 10) {
            Image(systemName: model.detectedIdentifier != nil ? "exclamationmark.magnifyingglass" : "magnifyingglass")
                .font(.title2)
                .foregroundStyle(.tertiary)

            VStack(spacing: 4) {
                Text(emptyResultsTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)

                if case .invalidSpaceURI = model.detectedIdentifier {
                    if showDeveloperTools {
                        Text("Expected format:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("at:space/{authorityDID}/{spaceType}/{skey}")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Text("Check that the pasted ATProtoDrive share link or Team Drive address is complete.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else if let notice = model.developerToolsRequiredMessage {
                    Text(notice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else if showDeveloperTools {
                    Text("Type a sidebar destination, handle, DID, Bluesky URL, or at:space/ URI.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                } else {
                    Text("Type a Drive location like My Drive, Shared with Me, or Team Drives, or paste an ATProtoDrive share link.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }

            if model.developerToolsRequiredMessage == nil {
                if showDeveloperTools {
                    HStack(spacing: 8) {
                        exampleChip("bsky.app")
                        exampleChip("at:space/")
                    }
                } else {
                    HStack(spacing: 8) {
                        exampleChip("Shared with Me")
                        exampleChip("Team Drives")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.vertical, 28)
    }

    private var emptyResultsTitle: String {
        if model.developerToolsRequiredMessage != nil {
            return "Developer Tools Required"
        }
        if model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Jump Anywhere in ATProtoDrive"
        }
        return "No Matching Locations"
    }

    private func exampleChip(_ sample: String) -> some View {
        Button {
            model.handleQueryChange(sample)
            isInputFocused = true
        } label: {
            Text(sample)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .help("Try \(sample)")
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if model.isSigningIn {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for OAuth sign-in for \(model.signingInHandle ?? "account")…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Cancel") {
                    cancelActiveAction()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DriveTheme.systemAccent)
            } else if model.isOpeningRepository || model.isOpeningSpace {
                ProgressView()
                    .controlSize(.small)
                Text(model.isOpeningSpace ? (showDeveloperTools ? "Opening Space…" : "Opening in Drive…") : "Opening Public Repository…")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Cancel") {
                    cancelActiveAction()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            } else if let error = model.activeInlineError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(DriveTheme.destructiveRed)
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(DriveTheme.destructiveRed)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(error)
                Spacer(minLength: 8)
                Button("Esc Close") {
                    handleEscape()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    footerHint(keys: "↑↓", label: "Navigate")
                    footerHint(keys: "↵", label: "Open")
                    if model.signInHandleForShortcut != nil {
                        footerHint(keys: "⌘↵", label: "Sign In")
                    }
                }
                Spacer(minLength: 8)
                Button {
                    handleEscape()
                } label: {
                    HStack(spacing: 5) {
                        keycap("esc")
                        Text("Close")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(DriveTheme.subtleSurfaceFill)
    }

    private func footerHint(keys: String, label: String) -> some View {
        HStack(spacing: 4) {
            keycap(keys)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private func keycap(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12), lineWidth: 1)
            )
    }

    private func iconColor(for row: DriveSidebarRow) -> Color {
        switch row.section {
        case .library:
            return Color.cyan
        case .account:
            if row.accountDestination == .spaces { return Color.indigo }
            return DriveTheme.systemAccent
        case .openedAndRecent:
            return Color.cyan
        case .utilities:
            return .secondary
        }
    }

    private func monospacedIdentifier(for row: DriveSidebarRow) -> String? {
        if row.section == .openedAndRecent, let did = row.subtitle, !did.isEmpty {
            return did
        }
        if case .account(let did) = row.section,
           row.accountDestination == .publicRecords || row.accountDestination == .spaces {
            return did
        }
        return nil
    }

    private func repositorySubtitle(identifier: String, resolved: ResolvedRepository?) -> String {
        if let resolved {
            return "\(resolved.compactDID) · \(resolved.pdsHost)"
        }
        if model.resolutionState.isResolving {
            return "Resolving \(identifier)…"
        }
        return identifier
    }

    // MARK: - Actions

    private func commitHighlightedRow() {
        guard !model.isBusy, let highlighted = model.effectiveHighlightedRowID else { return }
        switch highlighted {
        case .driveFile(let id):
            if let match = model.matchingDriveFiles.first(where: { $0.id == id }) {
                onSelectDriveFile(match)
            }
        case .location(let source):
            onSelectLocation(source)
        case .openPublicRepository(let identifier):
            let resolvedDID = model.resolutionState.resolvedRepository?.did
            startOpenPublicRepository(identifier: resolvedDID ?? identifier)
        case .signInAccount(let handle):
            startSignIn(handle: handle)
        case .openSpace:
            if case .spaceURI(let ref) = model.detectedIdentifier {
                startOpenSpace(reference: ref)
            }
        }
    }

    private func startOpenPublicRepository(identifier: String) {
        let perform = onOpenPublicRepository
        model.runAction(.openPublicRepository) {
            try await perform(identifier)
        }
    }

    private func startSignIn(handle: String) {
        let perform = onSignInAccount
        model.runAction(
            .signIn(handle: handle),
            operation: {
                try await perform(handle)
            },
            errorMessage: { error in
                switch error {
                case DriveOAuthError.userCancelled, is CancellationError:
                    return DriveOAuthError.userCancelled.errorDescription
                default:
                    return "Sign-in failed: \(error.localizedDescription)"
                }
            }
        )
    }

    private func startOpenSpace(reference: SpaceURIReference) {
        guard !model.isBusy else { return }
        guard let account = activeSpaceAccount else {
            model.footerError = "Sign in to an ATProto account first to open Spaces."
            return
        }
        let perform = onOpenSpace
        model.runAction(
            .openSpace,
            operation: {
                try await perform(reference.canonicalURI, account)
            },
            errorMessage: { error in
                switch error {
                case is CancellationError:
                    return nil
                case let openError as OpenSpaceError:
                    return openError.errorDescription
                case let xrpc as ATProtoXRPCError:
                    return xrpc.errorDescription ?? xrpc.error
                default:
                    return error.localizedDescription
                }
            }
        )
    }

    private func startInspectSpaceDiagnostics(reference: SpaceURIReference) {
        guard !model.isBusy, let perform = onInspectSpaceDiagnostics else { return }
        guard let account = activeSpaceAccount else {
            model.footerError = "Sign in to an ATProto account first to open Spaces."
            return
        }
        model.runAction(
            .openSpace,
            operation: {
                try await perform(reference.canonicalURI, account)
            },
            errorMessage: { error in
                switch error {
                case is CancellationError:
                    return nil
                case let openError as OpenSpaceError:
                    return openError.errorDescription
                case let xrpc as ATProtoXRPCError:
                    return xrpc.errorDescription ?? xrpc.error
                default:
                    return error.localizedDescription
                }
            }
        )
    }

    private func cancelActiveAction() {
        model.cancelActiveAction()
        isInputFocused = true
    }

    private func handleEscape() {
        if model.isBusy {
            cancelActiveAction()
        } else {
            onDismiss()
        }
    }
}
