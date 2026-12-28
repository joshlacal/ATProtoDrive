//
//  SpacesBrowserView.swift
//  ATProtoDrive
//

import Foundation
import Petrel
import SwiftUI

public struct SpacesBrowserView: View {
    public let accountDID: String
    @Binding public var pendingOpenSpaceURI: String?
    public let refreshToken: Int
    public let session: BrowserSession?

    @Environment(AccountStore.self) private var accountStore
    @State private var selectedSpaceID: SpaceItem.ID?
    @State private var selectedRepo: RepoEntry?
    @State private var searchText: String = ""
    @FocusState private var isSearchFocused: Bool
    @State private var showingCreateSpace = false
    @State private var showingOpenSpace = false
    @State private var spaceToDelete: SpaceItem?
    @State private var actionError: String?

    public init(
        accountDID: String,
        pendingOpenSpaceURI: Binding<String?> = .constant(nil),
        refreshToken: Int = 0,
        session: BrowserSession? = nil
    ) {
        self.accountDID = accountDID
        self._pendingOpenSpaceURI = pendingOpenSpaceURI
        self.refreshToken = refreshToken
        self.session = session
    }

    public var body: some View {
        if let account = accountStore.account(for: accountDID) {
            let model = accountStore.spaceModel(for: accountDID)
            let filteredSpaces = Self.filterSpaces(model.spaces, query: searchText)
            let selectedSpace = selectedSpaceID.flatMap { id in
                model.spaces.first(where: { $0.id == id })
            }

            VStack(spacing: 0) {
                spacesToolbar(
                    account: account,
                    model: model,
                    selectedSpace: selectedSpace,
                    selectedRepo: selectedRepo
                )

                Divider()

                if let selectedSpace {
                    if let activeRepo = selectedRepo {
                        RecordTableView(
                            space: selectedSpace,
                            repo: activeRepo,
                            account: account,
                            refreshToken: refreshToken,
                            session: session,
                            onBack: nil
                        )
                        .id("\(selectedSpace.id)-\(activeRepo.did)")
                    } else {
                        SpaceDetailView(
                            space: selectedSpace,
                            account: account,
                            selectedRepo: $selectedRepo,
                            refreshToken: refreshToken
                        ) {
                            selectedSpaceID = nil
                            selectedRepo = nil
                            session?.inspectedSpaceRecord = nil
                        }
                        .id(selectedSpace.id)
                    }
                } else {
                    spacesListContent(
                        account: account,
                        model: model,
                        filteredSpaces: filteredSpaces
                    )
                }
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(NSColor.windowBackgroundColor))
            .navigationTitle(selectedSpace?.skey ?? "Spaces")
            .task(id: "\(account.id)-\(refreshToken)") {
                await model.load(account: account)
                reconcileSelection(in: model.spaces)
            }
            .onChange(of: accountDID) { _, _ in
                selectedSpaceID = nil
                selectedRepo = nil
                searchText = ""
                session?.inspectedSpaceRecord = nil
            }
            .onChange(of: selectedSpaceID) { oldValue, newValue in
                if oldValue != newValue {
                    selectedRepo = nil
                    session?.inspectedSpaceRecord = nil
                }
            }
            .onChange(of: selectedRepo) { oldValue, newValue in
                if oldValue != newValue, newValue == nil {
                    session?.inspectedSpaceRecord = nil
                }
            }
            .onChange(of: pendingOpenSpaceURI) { _, _ in
                reconcileSelection(in: model.spaces)
            }
            .onDisappear {
                session?.inspectedSpaceRecord = nil
            }
            .sheet(isPresented: $showingCreateSpace) {
                CreateSpaceSheet(account: account) { createdRef in
                    Task {
                        await model.load(account: account)
                        if let createdItem = model.spaces.first(where: { $0.ref.uriString() == createdRef.uriString() }) {
                            selectedSpaceID = createdItem.id
                            selectedRepo = nil
                            session?.inspectedSpaceRecord = nil
                        }
                    }
                }
            }
            .sheet(isPresented: $showingOpenSpace) {
                OpenSpaceSheet(account: account) { openedItem in
                    selectedSpaceID = openedItem.id
                    selectedRepo = nil
                    session?.inspectedSpaceRecord = nil
                }
            }
            .confirmationDialog(
                "Delete Space",
                isPresented: Binding(
                    get: { spaceToDelete != nil },
                    set: { if !$0 { spaceToDelete = nil } }
                ),
                presenting: spaceToDelete
            ) { space in
                Button("Delete \"\(space.skey)\"", role: .destructive) {
                    guard !space.isDriveBackingSpace else { return }
                    Task {
                        do {
                            try await model.deleteSpace(space: space, account: account)
                            if selectedSpaceID == space.id {
                                selectedSpaceID = nil
                                selectedRepo = nil
                                session?.inspectedSpaceRecord = nil
                            }
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { space in
                Text("Are you sure you want to delete space \"\(space.skey)\"? This action is irreversible.")
            }
            .alert(
                "Space Action Error",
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
        } else {
            ContentUnavailableView(
                "Account Disconnected",
                systemImage: "person.crop.circle.badge.exclamationmark",
                description: Text("The requested account is not available.")
            )
            .navigationTitle("Spaces")
        }
    }

    nonisolated public static func filterSpaces(_ spaces: [SpaceItem], query: String) -> [SpaceItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return spaces }
        return spaces.filter { space in
            space.skey.localizedStandardContains(trimmed) ||
                space.spaceType.localizedStandardContains(trimmed) ||
                space.authorityDID.localizedStandardContains(trimmed) ||
                space.ref.uriString().localizedStandardContains(trimmed)
        }
    }

    private func reconcileSelection(in spaces: [SpaceItem]) {
        if let pendingURI = pendingOpenSpaceURI,
           let matched = spaces.first(where: { $0.ref.uriString() == pendingURI }) {
            selectedSpaceID = matched.id
            selectedRepo = nil
            session?.inspectedSpaceRecord = nil
            pendingOpenSpaceURI = nil
            return
        }
        if let currentID = selectedSpaceID, !spaces.contains(where: { $0.id == currentID }) {
            selectedSpaceID = nil
            selectedRepo = nil
            session?.inspectedSpaceRecord = nil
        }
    }

    @ViewBuilder
    private func spacesToolbar(
        account: AccountStore.Account,
        model: SpaceListModel,
        selectedSpace: SpaceItem?,
        selectedRepo: RepoEntry?
    ) -> some View {
        VStack(spacing: 10) {
            // Row 1: Primary action pills + capsule search field
            HStack(spacing: 10) {
                Button {
                    showingCreateSpace = true
                } label: {
                    Label("New Space", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help("Create New Space…")

                Button {
                    showingOpenSpace = true
                } label: {
                    Label("Open Space…", systemImage: "link.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Open Space by URI…")

                Spacer(minLength: 8)

                if selectedSpace == nil {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("Filter spaces…", text: $searchText)
                            .textFieldStyle(.plain)
                            .focused($isSearchFocused)
                            .onExitCommand {
                                searchText = ""
                                isSearchFocused = false
                            }
                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Label("Clear", systemImage: "xmark.circle.fill")
                            }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 9)
                    .frame(minWidth: 100, idealWidth: 212, maxWidth: 260)
                    .background(.quaternary.opacity(0.65), in: .capsule)
                    .overlay(
                        Capsule()
                            .strokeBorder(isSearchFocused ? Color.accentColor : .clear, lineWidth: 2)
                    )
                }
            }

            // Row 2: Breadcrumb drill-down trail + count/status
            HStack(spacing: 8) {
                spacesBreadcrumbs(selectedSpace: selectedSpace, selectedRepo: selectedRepo)

                Spacer(minLength: 4)

                if model.isLoading {
                    ProgressView()
                        .controlSize(.small)
                }

                if selectedSpace == nil {
                    Text("\(model.spaces.count) \(model.spaces.count == 1 ? "space" : "spaces")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func spacesBreadcrumbs(
        selectedSpace: SpaceItem?,
        selectedRepo: RepoEntry?
    ) -> some View {
        HStack(spacing: 6) {
            if selectedSpace == nil {
                Text("Spaces")
                    .font(.headline)
            } else {
                Button("Spaces") {
                    self.selectedRepo = nil
                    selectedSpaceID = nil
                    session?.inspectedSpaceRecord = nil
                }
                .font(.headline)
                .lineLimit(1)
            }

            if let selectedSpace {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                if selectedRepo == nil {
                    Text(selectedSpace.skey)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Button(selectedSpace.skey) {
                        self.selectedRepo = nil
                        session?.inspectedSpaceRecord = nil
                    }
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                }
            }

            if let selectedRepo {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)

                Text(selectedRepo.did)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    @ViewBuilder
    private func spacesListContent(
        account: AccountStore.Account,
        model: SpaceListModel,
        filteredSpaces: [SpaceItem]
    ) -> some View {
        VStack(spacing: 0) {
            // Inline error banner when spaces already exist
            if let error = model.error, !model.spaces.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Retry") {
                        Task { await model.load(account: account) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            if model.isLoading && model.spaces.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading spaces…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error, model.spaces.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.red)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        Task { await model.load(account: account) }
                    }
                    .buttonStyle(.bordered)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.spaces.isEmpty {
                ContentUnavailableView {
                    Label("No Spaces Yet", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Create a permissioned Space or open one by its at:space/ URI.")
                } actions: {
                    HStack(spacing: 8) {
                        Button("New Space…") {
                            showingCreateSpace = true
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Open Space by URI…") {
                            showingOpenSpace = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredSpaces.isEmpty {
                ContentUnavailableView.search(text: searchText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSpaces) { space in
                            Button {
                                selectedSpaceID = space.id
                                selectedRepo = nil
                                session?.inspectedSpaceRecord = nil
                            } label: {
                                SpaceListRow(space: space)
                                    .padding(.horizontal, 18)
                                    .frame(minHeight: 48)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                ContextMenuEntriesView(
                                    items: RecordMenuDescriptors.spaceRowMenu(
                                        for: space,
                                        onDelete: {
                                            guard !space.isDriveBackingSpace else { return }
                                            spaceToDelete = space
                                        }
                                    )
                                )
                                if model.isCustomSpace(space, accountDID: account.id) && !space.isOwnAuthority {
                                    Divider()
                                    Button(role: .destructive) {
                                        model.removeCustomSpace(space, accountDID: account.id)
                                        if selectedSpaceID == space.id {
                                            selectedSpaceID = nil
                                            selectedRepo = nil
                                            session?.inspectedSpaceRecord = nil
                                        }
                                    } label: {
                                        Label("Remove Saved Reference", systemImage: "bookmark.slash")
                                    }
                                }
                            }

                            Divider()
                                .padding(.leading, 18)
                        }
                    }
                }
            }
        }
    }
}

private struct SpaceListRow: View {
    let space: SpaceItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: space.isOwnAuthority ? "folder.fill" : "folder.fill.badge.person.crop")
                .font(.title3)
                .foregroundStyle(space.isOwnAuthority ? Color.cyan.gradient : Color.indigo.gradient)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(space.skey)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if space.isDriveBackingSpace {
                        Label("Protected Drive Space", systemImage: "lock.shield")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.8), in: Capsule())
                    }
                    if !space.isOwnAuthority {
                        Text("Shared")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(space.spaceType)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if let repoRev = space.repoRev, !repoRev.isEmpty {
                Text(repoRev)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 6)
    }
}

public struct OpenSpaceDestinationView: View {
    @Environment(AccountStore.self) private var accountStore
    public var onOpened: (_ accountDID: String, _ space: SpaceItem) -> Void
    public var onAddAccount: () -> Void

    @State private var selectedAccountDID: String = ""
    @State private var uriString: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?

    public init(
        onOpened: @escaping (_ accountDID: String, _ space: SpaceItem) -> Void,
        onAddAccount: @escaping () -> Void
    ) {
        self.onOpened = onOpened
        self.onAddAccount = onAddAccount
    }

    private var activeAccount: AccountStore.Account? {
        if let matched = accountStore.account(for: selectedAccountDID) {
            return matched
        }
        return accountStore.activeAccount ?? accountStore.accounts.first
    }

    public var body: some View {
        Group {
            if accountStore.accounts.isEmpty {
                ContentUnavailableView {
                    Label("Sign In to Open a Space", systemImage: "person.badge.key")
                } description: {
                    Text("Opening a permissioned Space requires a connected ATProto account.")
                } actions: {
                    Button("Add Account…", action: onAddAccount)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 20) {
                    VStack(spacing: 6) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("Open Space by URI")
                            .font(.title2.bold())
                        Text("Enter a permissioned Space URI to verify access and browse its writers and records.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Form {
                        if accountStore.accounts.count > 1 {
                            Picker("Account", selection: $selectedAccountDID) {
                                ForEach(accountStore.accounts) { account in
                                    Text(account.handle.isEmpty ? account.id : account.handle)
                                        .tag(account.id)
                                }
                            }
                        } else if let onlyAccount = activeAccount {
                            LabeledContent("Account", value: onlyAccount.handle.isEmpty ? onlyAccount.id : onlyAccount.handle)
                        }

                        TextField(
                            "Space URI",
                            text: $uriString,
                            prompt: Text("at:space/did:plc:.../space.swan.drive/self")
                        )
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .onSubmit {
                            Task { await submit() }
                        }
                    }
                    .formStyle(.grouped)
                    .frame(maxWidth: 540, maxHeight: 190)

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 520)
                    }

                    HStack(spacing: 12) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Button("Open Space") {
                            Task { await submit() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSubmitting || activeAccount == nil || uriString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    if selectedAccountDID.isEmpty, let initial = activeAccount {
                        selectedAccountDID = initial.id
                    }
                }
            }
        }
        .navigationTitle("Open Space by URI")
    }

    private func submit() async {
        guard let account = activeAccount else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let model = accountStore.spaceModel(for: account.id)
            let opened = try await model.openSpace(uriString: uriString, account: account)
            uriString = ""
            onOpened(account.id, opened)
        } catch {
            if let openError = error as? OpenSpaceError {
                errorMessage = openError.errorDescription
            } else if let xrpc = error as? ATProtoXRPCError {
                errorMessage = xrpc.errorDescription ?? xrpc.error
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}
