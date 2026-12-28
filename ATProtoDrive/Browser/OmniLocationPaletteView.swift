import Petrel
import SwiftUI

struct OmniLocationPaletteOverlay: View {
    let session: BrowserSession
    let publicRepositoryStore: PublicRepositoryStore
    let recentRepositoryStore: RecentRepositoryStore
    @Environment(AccountStore.self) private var accountStore
    @AppStorage(BrowserPreferences.showDeveloperToolsKey) private var showDeveloperTools = false

    var body: some View {
        let connected = accountStore.accounts.map {
            SidebarAccountSummary(did: $0.id, handle: $0.handle)
        }
        let connectedIDs = Set(connected.map(\.did))
        let reconnectRequired = accountStore.reconnectRequiredAccounts
            .filter { !connectedIDs.contains($0.id) }
            .map {
                SidebarAccountSummary(did: $0.id, handle: $0.handle, needsReconnect: true)
            }
        let accounts = connected + reconnectRequired
        let locations = DriveSidebarProjection.rows(
            accounts: accounts,
            openedRepositories: session.openedPublicRepositories + recentRepositoryStore.entries,
            showDeveloperTools: showDeveloperTools || session.forceDeveloperTools
        )

        ZStack(alignment: .top) {
            Color.black.opacity(0.42)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    session.dismissOmniPalette()
                }

            OmniLocationPaletteView(
                rows: locations,
                current: session.selectedSource,
                intent: session.omniPaletteIntent,
                resolver: ATProtoIdentifierResolver(repositoryService: publicRepositoryStore.repositoryService),
                accounts: accountStore.accounts,
                defaultAccountDID: defaultSpaceAccountDID,
                onSelectLocation: { source in
                    session.dismissOmniPalette()
                    session.goToLocation(source)
                },
                onOpenPublicRepository: { identifier in
                    try await openPublicRepository(identifier)
                },
                onSignInAccount: { handle in
                    try await signInAccount(handle)
                },
                onOpenSpace: { uriString, account in
                    try await openSpace(uriString: uriString, account: account)
                },
                onDismiss: {
                    session.dismissOmniPalette()
                }
            )
            .padding(.top, 96)
            .padding(.horizontal, 24)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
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

    private func openSpace(uriString: String, account: AccountStore.Account) async throws -> OmniPaletteActionCompletion? {
        let model = accountStore.spaceModel(for: account.id)
        let opened = try await model.openSpace(uriString: uriString, account: account)
        return {
            session.pendingOpenSpaceURI = opened.ref.uriString()
            session.dismissOmniPalette()
            session.selectSource(.account(did: account.id, destination: .spaces))
        }
    }
}

public struct OmniLocationPaletteView: View {
    let rows: [DriveSidebarRow]
    let current: BrowserSource?
    let accounts: [AccountStore.Account]
    let onSelectLocation: (BrowserSource) -> Void
    let onOpenPublicRepository: @MainActor (String) async throws -> OmniPaletteActionCompletion?
    let onSignInAccount: @MainActor (String) async throws -> OmniPaletteActionCompletion?
    let onOpenSpace: @MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion?
    let onDismiss: () -> Void

    @State private var model: OmniPaletteModel
    @FocusState private var isInputFocused: Bool

    public init(
        rows: [DriveSidebarRow],
        current: BrowserSource?,
        intent: OmniPaletteIntent = .general,
        resolver: any ATProtoIdentifierResolving = ATProtoIdentifierResolver(),
        accounts: [AccountStore.Account] = [],
        defaultAccountDID: String = "",
        onSelectLocation: @escaping (BrowserSource) -> Void,
        onOpenPublicRepository: @escaping @MainActor (String) async throws -> OmniPaletteActionCompletion? = { _ in nil },
        onSignInAccount: @escaping @MainActor (String) async throws -> OmniPaletteActionCompletion? = { _ in nil },
        onOpenSpace: @escaping @MainActor (String, AccountStore.Account) async throws -> OmniPaletteActionCompletion? = { _, _ in nil },
        onDismiss: @escaping () -> Void = {}
    ) {
        self.rows = rows
        self.current = current
        self.accounts = accounts
        self.onSelectLocation = onSelectLocation
        self.onOpenPublicRepository = onOpenPublicRepository
        self.onSignInAccount = onSignInAccount
        self.onOpenSpace = onOpenSpace
        self.onDismiss = onDismiss

        let initialModel = OmniPaletteModel(rows: rows, intent: intent, resolver: resolver)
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

    public var body: some View {
        let matches = model.matchingLocations
        let actions = model.resolutionActions
        let highlighted = model.effectiveHighlightedRowID

        VStack(spacing: 0) {
            inputHeader
            resultsList(matches: matches, actions: actions, highlighted: highlighted)
            Divider()
            footerBar
        }
        .frame(width: 560)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 28, x: 0, y: 14)
        .background {
            // Invisible shortcut receiver for Cmd+Return secondary OAuth sign-in action
            if let handle = model.signInHandleForShortcut, !model.isBusy {
                Button("") {
                    startSignIn(handle: handle)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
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
        .onExitCommand {
            handleEscape()
        }
        .onChange(of: rows) { _, newRows in
            model.updateRows(newRows)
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
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isInputFocused ? Color.driveAccentBlue : .secondary)

                TextField(
                    model.intent.placeholder,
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
                .accessibilityHint("Type a location, ATProto handle, DID, or Space URI. Use arrow keys to navigate and Return to open.")

                if model.resolutionState.isResolving {
                    ProgressView()
                        .controlSize(.small)
                }

                if !model.query.isEmpty, !model.isBusy {
                    Button {
                        model.handleQueryChange("")
                        isInputFocused = true
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .semibold))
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
                .fill(isInputFocused ? Color.driveAccentBlue.opacity(0.85) : Color.primary.opacity(0.1))
                .frame(height: 1)
        }
    }

    private func resultsList(
        matches: [DriveSidebarRow],
        actions: [OmniResolutionAction],
        highlighted: OmniPaletteRowID?
    ) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !matches.isEmpty {
                        sectionHeader("Locations")
                        VStack(spacing: 2) {
                            ForEach(matches) { row in
                                let rowID = OmniPaletteRowID.location(row.source)
                                locationRow(row, selected: highlighted == rowID)
                                    .id(rowID)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                    }

                    if !matches.isEmpty && !actions.isEmpty {
                        Divider()
                            .padding(.vertical, 2)
                    }

                    if !actions.isEmpty {
                        sectionHeader("Live ATProto Resolution")
                        VStack(spacing: 2) {
                            ForEach(actions) { action in
                                resolutionActionRow(action, selected: highlighted == action.id)
                                    .id(action.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)

                        if case .spaceURI = model.detectedIdentifier {
                            spaceAccountSelectorRow
                        }
                    }

                    if matches.isEmpty && actions.isEmpty {
                        emptyResultsView
                    }
                }
            }
            .frame(maxHeight: 340)
            .onChange(of: highlighted) { _, newValue in
                if let newValue {
                    proxy.scrollTo(newValue, anchor: .center)
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)
    }

    private func locationRow(_ row: DriveSidebarRow, selected: Bool) -> some View {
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

                Text(row.locationName)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if row.source == current {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(Color.driveAccentBlue)
                        .accessibilityLabel("Current location")
                }

                Spacer(minLength: 8)

                if let rightMono = monospacedIdentifier(for: row) {
                    Text(rightMono)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if selected {
                    keycap("Return")
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .contentShape(Rectangle())
            .background(
                selected ? Color.driveAccentBlue.opacity(0.18) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .help(row.accountDID ?? row.subtitle ?? row.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func resolutionActionRow(_ action: OmniResolutionAction, selected: Bool) -> some View {
        switch action {
        case .openPublicRepository(let identifier, let resolved):
            Button {
                startOpenPublicRepository(identifier: resolved?.did ?? identifier)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(selected ? Color.driveAccentBlue : .secondary)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Public Repository")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(repositorySubtitle(identifier: identifier, resolved: resolved))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 10)

                    if selected {
                        keycap("Return")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    selected ? Color.driveAccentBlue.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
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
                        .foregroundStyle(selected ? Color.driveAccentBlue : .secondary)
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
                        }
                    }

                    Spacer(minLength: 10)

                    if selected {
                        keycap("Return")
                    } else {
                        Text("Cmd+Return")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    selected ? Color.driveAccentBlue.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy)
            .accessibilityAddTraits(selected ? .isSelected : [])

        case .openSpace(let reference):
            Button {
                startOpenSpace(reference: reference)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color.indigo)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Space \(reference.skey)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text("\(reference.spaceType) · \(reference.authorityDID)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 10)

                    if selected, activeSpaceAccount != nil {
                        keycap("Return")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                .background(
                    selected ? Color.driveAccentBlue.opacity(0.18) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled(model.isBusy || activeSpaceAccount == nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }

    @ViewBuilder
    private var spaceAccountSelectorRow: some View {
        if accounts.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("Sign in to an ATProto account first to open a permissioned Space.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        } else if accounts.count > 1 {
            @Bindable var bindableModel = model
            HStack(spacing: 8) {
                Text("Open Space as")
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
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
        }
    }

    private var emptyResultsView: some View {
        VStack(spacing: 6) {
            Text("No Matching Locations")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
            Text("Enter a sidebar name, ATProto handle, DID, or at:space/ URI.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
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
                .foregroundStyle(Color.driveAccentBlue)
            } else if model.isOpeningRepository || model.isOpeningSpace {
                ProgressView()
                    .controlSize(.small)
                Text(model.isOpeningSpace ? "Opening Space…" : "Opening Public Repository…")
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
                    .foregroundStyle(.red)
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                Button("Esc Close") {
                    handleEscape()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            } else {
                Text(keyboardHintsText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Esc Close") {
                    handleEscape()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
        .background(Color.black.opacity(0.18))
    }

    private var keyboardHintsText: String {
        if model.signInHandleForShortcut != nil {
            return "Up/Down Navigate · Return Open · Cmd+Return Sign In"
        }
        return "Up/Down Navigate · Return Open"
    }

    private func keycap(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
            )
    }

    private func iconColor(for row: DriveSidebarRow) -> Color {
        switch row.section {
        case .library:
            return Color.cyan
        case .account:
            if row.accountDestination == .spaces { return Color.indigo }
            return Color.driveAccentBlue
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
