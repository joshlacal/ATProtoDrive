//
//  SpacesBrowserView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Petrel
import SwiftUI

public struct SpacesBrowserView: View {
    public let accountDID: String
    @Binding public var pendingOpenSpaceURI: String?
    public let refreshToken: Int
    public let session: BrowserSession?

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedSpaceID: SpaceItem.ID?
    @State private var selectedRepo: RepoEntry?
    @State private var searchText: String = ""
    @FocusState private var isSearchFocused: Bool
    @State private var searchFocusTrigger = BrowserSearchFocusTrigger()
    @State private var showingCreateSpace = false
    @State private var spaceToDelete: SpaceItem?
    @State private var actionError: String?
    @State private var hoveredSpaceID: SpaceItem.ID?
    @State private var copiedSpaceURI: String?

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

                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)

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
            .background(DriveTheme.workspaceCanvas)
            .navigationTitle(selectedSpace?.skey ?? "Spaces")
            .focusedSceneValue(
                \.browserFocusSearchAction,
                (selectedSpace != nil || showingCreateSpace || spaceToDelete != nil || actionError != nil)
                    ? nil
                    : searchFocusTrigger.action
            )
            .onChange(of: searchFocusTrigger.request) { _, _ in
                guard selectedSpace == nil,
                      !showingCreateSpace,
                      spaceToDelete == nil,
                      actionError == nil else { return }
                isSearchFocused = true
            }
            .onChange(of: session?.driveFindToken) { _, _ in
                if selectedSpace == nil, !showingCreateSpace, spaceToDelete == nil, actionError == nil {
                    isSearchFocused = true
                }
            }
            .task(id: "\(account.id)-\(refreshToken)") {
                await model.load(account: account)
                reconcileSelection(in: model.spaces)
            }
            .onChange(of: accountDID) { _, _ in
                selectedSpaceID = nil
                selectedRepo = nil
                searchText = ""
                showingCreateSpace = false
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
                    selectedSpaceID = nil
                    self.selectedRepo = nil
                    session?.inspectedSpaceRecord = nil
                    withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                        showingCreateSpace = true
                    }
                } label: {
                    Label("New Space", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .help("Create New Space")

                Button {
                    session?.presentOmniPalette(intent: .openSpace)
                } label: {
                    Label("Open Space…", systemImage: "link.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .help("Open Space by URI (⌘K)")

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
                    .background(DriveTheme.elevatedControlFill, in: .capsule)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isSearchFocused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider.opacity(0.6),
                                lineWidth: isSearchFocused ? 2 : 1
                            )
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
            if showingCreateSpace {
                InlineCreateSpaceBand(
                    account: account,
                    onCancel: {
                        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                            showingCreateSpace = false
                        }
                    },
                    onCreated: { createdRef in
                        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                            showingCreateSpace = false
                        }
                        Task {
                            await model.load(account: account)
                            if let createdItem = model.spaces.first(where: { $0.ref.uriString() == createdRef.uriString() }) {
                                selectedSpaceID = createdItem.id
                                selectedRepo = nil
                                session?.inspectedSpaceRecord = nil
                            }
                        }
                    }
                )
                .id(account.id)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))

                DriveHairline()
            }

            // Inline error banner when spaces already exist
            if let error = model.error, !model.spaces.isEmpty {
                InlineErrorBanner(message: error, actionTitle: "Retry") {
                    Task { await model.load(account: account) }
                }
            }

            if model.isLoading && model.spaces.isEmpty {
                ProgressView("Loading spaces…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = model.error, model.spaces.isEmpty {
                ContentUnavailableView {
                    Label("Couldn’t Load Spaces", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") {
                        Task { await model.load(account: account) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.spaces.isEmpty {
                ContentUnavailableView {
                    Label("No Spaces Yet", systemImage: "square.stack.3d.up")
                } description: {
                    Text("Create a permissioned Space or open one by its at:space/ URI.")
                } actions: {
                    HStack(spacing: 8) {
                        Button("New Space") {
                            withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                                showingCreateSpace = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Open Space by URI…") {
                            session?.presentOmniPalette(intent: .openSpace)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredSpaces.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Spaces", systemImage: "magnifyingglass")
                } description: {
                    Text("No spaces match “\(searchText)”.")
                } actions: {
                    Button("Clear Filter") {
                        searchText = ""
                        isSearchFocused = true
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filteredSpaces) { space in
                            let isHovered = hoveredSpaceID == space.id
                            let uri = space.ref.uriString()
                            HStack(spacing: 8) {
                                Button {
                                    selectedSpaceID = space.id
                                    selectedRepo = nil
                                    session?.inspectedSpaceRecord = nil
                                } label: {
                                    SpaceListRow(space: space)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if isHovered || copiedSpaceURI == uri {
                                    Button {
                                        PasteboardHelper.copyString(uri)
                                        copiedSpaceURI = uri
                                        Task {
                                            try? await Task.sleep(for: .seconds(1.5))
                                            if copiedSpaceURI == uri {
                                                copiedSpaceURI = nil
                                            }
                                        }
                                    } label: {
                                        Image(systemName: copiedSpaceURI == uri ? "checkmark" : "link")
                                            .font(.caption)
                                            .foregroundStyle(copiedSpaceURI == uri ? DriveTheme.encryptedGreen : .secondary)
                                            .frame(width: 24, height: 24)
                                    }
                                    .buttonStyle(.plain)
                                    .help(copiedSpaceURI == uri ? "Copied Space URI" : "Copy Space URI")
                                    .accessibilityLabel(copiedSpaceURI == uri ? "Copied Space URI" : "Copy Space URI")
                                }
                            }
                            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                            .frame(minHeight: 50)
                            .background(isHovered ? DriveTheme.hoverFill : .clear)
                            .onHover { hovering in
                                hoveredSpaceID = hovering ? space.id : (hoveredSpaceID == space.id ? nil : hoveredSpaceID)
                            }
                            .contextMenu {
                                ContextMenuEntriesView(
                                    items: RecordMenuDescriptors.spaceRowMenu(
                                        for: space,
                                        onDelete: deleteSpaceMenuHandler(for: space)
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

                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .padding(.leading, DriveTheme.Spacing.toolbarHorizontal)
                                .accessibilityHidden(true)
                        }
                    }
                }

                spacesStatusBar(total: model.spaces, filteredCount: filteredSpaces.count)
            }
        }
    }

    private func deleteSpaceMenuHandler(for space: SpaceItem) -> (@MainActor @Sendable () -> Void)? {
        guard !space.isDriveBackingSpace else { return nil }
        return {
            spaceToDelete = space
        }
    }

    private func spacesStatusBar(total: [SpaceItem], filteredCount: Int) -> some View {
        let ownedCount = total.filter(\.isOwnAuthority).count
        let sharedCount = total.count - ownedCount
        let isFiltered = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 0) {
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
            HStack(spacing: 10) {
                Text(
                    isFiltered
                        ? "\(filteredCount) of \(total.count) shown"
                        : (total.count == 1 ? "1 space" : "\(total.count) spaces")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

                if !isFiltered && (ownedCount > 0 || sharedCount > 0) {
                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(width: 1, height: 14)
                        .accessibilityHidden(true)
                    Text("\(ownedCount) owned · \(sharedCount) shared")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }

                if copiedSpaceURI != nil {
                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(width: 1, height: 14)
                        .accessibilityHidden(true)
                    Label("Space URI Copied", systemImage: "checkmark")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 8)
            .background(DriveTheme.workspaceCanvas)
        }
    }
}

private struct SpaceListRow: View {
    let space: SpaceItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: space.isOwnAuthority ? "folder.fill" : "folder.fill.badge.person.crop")
                .font(.title3)
                .foregroundStyle(space.isOwnAuthority ? DriveTheme.folderCyanGradient : DriveTheme.vaultIndigoGradient)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(space.skey)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if space.isDriveBackingSpace {
                        Label("Protected Drive Space", systemImage: "lock.shield")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                    }
                    if space.isOwnAuthority {
                        Text("Owned")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                    } else {
                        Text("Shared")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.indigo)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.indigo.opacity(0.14), in: Capsule())
                    }
                }

                HStack(spacing: 6) {
                    Text(space.spaceType)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !space.isOwnAuthority {
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                        Text(space.authorityDID)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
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

struct InlineCreateSpaceBand: View {
    private enum SpaceTypePreset: Hashable {
        case drive
        case custom
    }

    private enum FieldFocus: Hashable {
        case customNSID
        case skey
    }

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let account: AccountStore.Account
    var compact = false
    var onCancel: () -> Void
    var onCreated: (SpaceRef) -> Void

    @State private var selectedPreset: SpaceTypePreset = .drive
    @State private var customSpaceType = ""
    @State private var skey = "self"
    @State private var policy: SpacePolicyOption = .memberList
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: FieldFocus?

    private var activeSpaceType: String {
        switch selectedPreset {
        case .drive:
            return "space.swan.drive"
        case .custom:
            return customSpaceType.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private var trimmedSKey: String {
        skey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var spaceTypeValidationError: String? {
        guard !activeSpaceType.isEmpty else {
            return selectedPreset == .custom ? "Enter a valid reverse-domain NSID (e.g. com.example.space)." : nil
        }
        if (try? NSID(nsidString: activeSpaceType)) == nil {
            return "Must be a valid reverse-domain NSID (e.g. space.swan.drive)."
        }
        return nil
    }

    private var skeyValidationError: String? {
        guard !trimmedSKey.isEmpty else { return nil }
        if (try? RecordKey(keyString: trimmedSKey)) == nil {
            return "Space key contains invalid record-key characters."
        }
        return nil
    }

    private var canSubmit: Bool {
        !isSubmitting && !activeSpaceType.isEmpty && spaceTypeValidationError == nil && skeyValidationError == nil
    }

    private var previewURI: String {
        let typePart = activeSpaceType.isEmpty ? "{spaceType}" : activeSpaceType
        let keyPart = trimmedSKey.isEmpty ? "{auto-tid}" : trimmedSKey
        return "at:space/\(account.id)/\(typePart)/\(keyPart)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 10 : 12) {
            // Row 1: Header + Policy segmented selector
            if compact {
                VStack(alignment: .leading, spacing: 6) {
                    Text("New Space")
                        .font(.subheadline.weight(.semibold))
                    policySegmentedPicker
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.callout)
                            .foregroundStyle(DriveTheme.vaultIndigoGradient)
                        Text("New Space")
                            .font(.headline)
                        Text(account.handle.isEmpty ? account.id : "@\(account.handle)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    policySegmentedPicker
                        .frame(maxWidth: 260)
                }
            }

            // Row 2: Space Type presets + skey input
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    spaceTypeControls
                    skeyInputControl
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    spaceTypeControls
                    skeyInputControl
                        .frame(maxWidth: 220)
                }
            }

            if let spaceTypeValidationError, selectedPreset == .custom, !customSpaceType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Label(spaceTypeValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }

            if let skeyValidationError {
                Label(skeyValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }

            // Row 3: Live Space URI preview + actions
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    uriPreviewChip
                    actionButtons
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    uriPreviewChip
                    Spacer(minLength: 8)
                    actionButtons
                }
            }

            if let errorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    DriveTheme.destructiveRed.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                )
            }
        }
        .padding(.horizontal, compact ? 8 : DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, compact ? 10 : 14)
        .background(DriveTheme.subtleSurfaceFill)
        .onExitCommand {
            guard !isSubmitting else { return }
            onCancel()
        }
        .onAppear {
            focusedField = .skey
        }
    }

    private var policySegmentedPicker: some View {
        Picker("Policy", selection: $policy) {
            Text("Member List").tag(SpacePolicyOption.memberList)
            Text("Personal").tag(SpacePolicyOption.personal)
            Text("Public").tag(SpacePolicyOption.public)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(isSubmitting)
        .help(policy.description)
    }

    private var spaceTypeControls: some View {
        HStack(spacing: 6) {
            if !compact {
                Text("Type")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            presetChip(title: "space.swan.drive", isSelected: selectedPreset == .drive) {
                selectedPreset = .drive
                errorMessage = nil
                focusedField = .skey
            }

            presetChip(title: "Custom NSID", isSelected: selectedPreset == .custom) {
                selectedPreset = .custom
                errorMessage = nil
                focusedField = .customNSID
            }

            if selectedPreset == .custom {
                TextField("e.g. com.example.space", text: $customSpaceType)
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced))
                    .autocorrectionDisabled()
                    .focused($focusedField, equals: .customNSID)
                    .disabled(isSubmitting)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(minWidth: compact ? 120 : 190)
                    .background(
                        DriveTheme.inputSurface,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                    .driveFocusRing(focusedField == .customNSID)
                    .onChange(of: customSpaceType) { _, _ in
                        if errorMessage != nil { errorMessage = nil }
                    }
                    .onSubmit {
                        if canSubmit {
                            Task { await submit() }
                        }
                    }
                    .onExitCommand {
                        guard !isSubmitting else { return }
                        onCancel()
                    }
            }
        }
    }

    private var skeyInputControl: some View {
        HStack(spacing: 6) {
            Text("Key")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            TextField("self (empty for auto-TID)", text: $skey)
                .textFieldStyle(.plain)
                .font(.system(.callout, design: .monospaced))
                .autocorrectionDisabled()
                .focused($focusedField, equals: .skey)
                .disabled(isSubmitting)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    DriveTheme.inputSurface,
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                )
                .driveFocusRing(focusedField == .skey)
                .onChange(of: skey) { _, _ in
                    if errorMessage != nil { errorMessage = nil }
                }
                .onSubmit {
                    if canSubmit {
                        Task { await submit() }
                    }
                }
                .onExitCommand {
                    guard !isSubmitting else { return }
                    onCancel()
                }
        }
    }

    private var uriPreviewChip: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(previewURI)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(spaceTypeValidationError == nil && skeyValidationError == nil ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(policy.description)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private var actionButtons: some View {
        HStack(spacing: 8) {
            if isSubmitting {
                ProgressView()
                    .controlSize(.small)
            }

            Button("Cancel", role: .cancel) {
                onCancel()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isSubmitting)
            .keyboardShortcut(.cancelAction)

            Button("Create Space") {
                Task { await submit() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(!canSubmit)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func presetChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(.caption, design: title.contains(".") ? .monospaced : .default).weight(.medium))
                .foregroundStyle(isSelected ? DriveTheme.onAccentForeground : Color.primary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                            .fill(DriveTheme.systemAccent)
                    } else {
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                            .fill(DriveTheme.elevatedControlFill)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(isSubmitting)
    }

    private func submit() async {
        guard canSubmit else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let spaceListModel = accountStore.spaceModel(for: account.id)
            let ref = try await spaceListModel.createSpace(
                spaceType: activeSpaceType,
                skey: trimmedSKey.isEmpty ? nil : trimmedSKey,
                policy: policy,
                account: account
            )
            onCreated(ref)
        } catch {
            if let xrpc = error as? ATProtoXRPCError {
                errorMessage = xrpc.errorDescription ?? xrpc.error
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }
}

public struct OpenSpaceDestinationView: View {
    @Environment(AccountStore.self) private var accountStore
    public var onOpened: (_ accountDID: String, _ space: SpaceItem) -> Void
    public var onInspectDiagnostics: ((_ accountDID: String, _ space: SpaceItem) -> Void)?
    public var onAddAccount: () -> Void

    @State private var selectedAccountDID: String = ""
    @State private var uriString: String = ""
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String?
    @FocusState private var isURIFocused: Bool

    public init(
        onOpened: @escaping (_ accountDID: String, _ space: SpaceItem) -> Void,
        onInspectDiagnostics: ((_ accountDID: String, _ space: SpaceItem) -> Void)? = nil,
        onAddAccount: @escaping () -> Void
    ) {
        self.onOpened = onOpened
        self.onInspectDiagnostics = onInspectDiagnostics
        self.onAddAccount = onAddAccount
    }

    private var activeAccount: AccountStore.Account? {
        if let matched = accountStore.account(for: selectedAccountDID) {
            return matched
        }
        return accountStore.activeAccount ?? accountStore.accounts.first
    }

    private var parsedReference: SpaceURIReference? {
        guard case .spaceURI(let ref) = ATProtoIdentifierClassification.classify(uriString) else { return nil }
        return ref
    }

    private var resolvedRoute: DriveSpaceURIRoute? {
        parsedReference.map { DriveSpaceURIRouter.resolve($0) }
    }

    private var inlineURIWarning: String? {
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, parsedReference == nil else { return nil }
        return "Expected format: at:space/{authorityDID}/{spaceType}/{skey}"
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
                        Image(systemName: "square.stack.3d.up.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(DriveTheme.vaultIndigoGradient)
                        Text("Open Space by URI")
                            .font(.title2.bold())
                        Text("Enter a permissioned Space URI to verify access and browse its writers and records.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(height: 1)
                        .frame(maxWidth: 540)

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
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($isURIFocused)
                        .onChange(of: uriString) { _, _ in
                            errorMessage = nil
                        }
                        .onSubmit {
                            guard !isSubmitting, activeAccount != nil, parsedReference != nil else { return }
                            Task { await submit() }
                        }
                    }
                    .formStyle(.columns)
                    .frame(maxWidth: 540)

                    if let ref = parsedReference {
                        let route = DriveSpaceURIRouter.resolve(ref)
                        HStack(spacing: 8) {
                            Image(systemName: route.symbolName)
                                .foregroundStyle(route.destination.isDriveDestination ? DriveTheme.systemAccent : DriveTheme.encryptedGreen)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("\(ref.spaceType) / \(ref.skey)")
                                        .font(.system(.caption, design: .monospaced).weight(.medium))
                                    Text(route.destinationLabel)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(DriveTheme.systemAccent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(DriveTheme.selectionFill, in: Capsule())
                                }
                                Text(ref.authorityDID)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if ref.isLegacyConverted {
                                Text("Legacy URI converted")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(DriveTheme.conflictAmber)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: 540)
                        .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                                .strokeBorder(DriveTheme.encryptedGreen.opacity(0.3), lineWidth: 1)
                        )
                    } else if let inlineURIWarning {
                        Label(inlineURIWarning, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 540, alignment: .leading)
                    }

                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(height: 1)
                        .frame(maxWidth: 540)

                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.destructiveRed)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 520)
                    }

                    HStack(spacing: 12) {
                        if isSubmitting {
                            ProgressView()
                                .controlSize(.small)
                        }
                        if resolvedRoute?.destination.isDriveDestination == true, onInspectDiagnostics != nil {
                            Button("Inspect in Spaces Diagnostics") {
                                Task { await submit(inspectDiagnostics: true) }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isSubmitting || activeAccount == nil || parsedReference == nil)
                        }
                        Button(resolvedRoute?.actionTitle ?? "Open Space") {
                            Task { await submit(inspectDiagnostics: false) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isSubmitting || activeAccount == nil || parsedReference == nil)
                    }
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DriveTheme.workspaceCanvas)
                .onAppear {
                    if selectedAccountDID.isEmpty, let initial = activeAccount {
                        selectedAccountDID = initial.id
                    }
                    isURIFocused = true
                }
            }
        }
        .navigationTitle("Open Space by URI")
    }

    private func submit(inspectDiagnostics: Bool = false) async {
        guard !isSubmitting, let account = activeAccount else { return }
        let trimmed = uriString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let model = accountStore.spaceModel(for: account.id)
            let opened = try await model.openSpace(uriString: trimmed, account: account)
            uriString = ""
            if inspectDiagnostics, let onInspectDiagnostics {
                onInspectDiagnostics(account.id, opened)
            } else {
                onOpened(account.id, opened)
            }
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
