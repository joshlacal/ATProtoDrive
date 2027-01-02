//
//  SpaceDetailView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI
import Petrel
import DriveCore

public struct SpaceDetailView: View {
    private enum InlinePolicyControl: Hashable {
        case policyKind
        case publicRead
        case publicWrite
        case publishPolicy
        case publishMembers
        case allowedApps
    }

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let space: SpaceItem
    let account: AccountStore.Account?
    @Binding var selectedRepo: RepoEntry?
    let refreshToken: Int
    var onDelete: (() -> Void)?

    @State private var model = SpaceDetailModel()
    @State private var recordListModel = RecordListModel()
    @State private var createStudioSession: RecordStudioSession?
    @State private var pendingPolicyOverride: SpacePolicySummary?
    @State private var updatingPolicyControl: InlinePolicyControl?
    @State private var confirmingSwitchToPersonal = false
    @State private var isOverridingManagedPolicy = false
    @State private var stagedPolicyKind: SpacePolicyEditorSheet.PolicyKind = .memberList
    @State private var stagedPublicRead = false
    @State private var stagedPublicWrite = false
    @State private var stagedPublishPolicy = false
    @State private var stagedPublishMembers = false
    @State private var stagedAllowedApps: [String] = []
    @State private var isApplyingStagedPolicy = false
    @State private var stagedPolicyError: String?
    @State private var allowedAppDraft = ""
    @State private var allowedAppValidationError: String?
    @State private var isAddingMember = false
    @State private var newMemberIdentifier = ""
    @State private var newMemberRead = true
    @State private var newMemberWrite = true
    @State private var resolvedNewMemberDID: String?
    @State private var isResolvingNewMember = false
    @State private var newMemberResolutionError: String?
    @State private var isSubmittingNewMember = false
    @State private var newMemberError: String?
    @FocusState private var isNewMemberFieldFocused: Bool
    @State private var pendingMemberOverrides: [String: SpaceMemberEntry] = [:]
    @State private var updatingMemberDIDs: Set<String> = []
    @State private var memberToRemove: String?
    @State private var showingDeleteSpaceConfirmation = false
    @State private var inlineMutationError: String?
    @State private var actionError: String?
    @State private var copiedTarget: String?
    @State private var memberFilterText: String = ""
    @State private var hoveredMemberDID: String?
    @State private var hoveredRepoDID: String?

    private var effectivePolicySummary: SpacePolicySummary? {
        pendingPolicyOverride ?? model.policySummary
    }

    private var isManagedSpace: Bool {
        if case .managed = model.policySummary {
            return true
        }
        return false
    }

    private var canEditPolicyInline: Bool {
        space.isOwnAuthority && account != nil && !isManagedSpace && {
            switch effectivePolicySummary {
            case .personal, .memberList:
                return true
            case .managed, .group, .other, nil:
                return false
            }
        }()
    }

    public init(
        space: SpaceItem,
        account: AccountStore.Account?,
        selectedRepo: Binding<RepoEntry?> = .constant(nil),
        refreshToken: Int = 0,
        onDelete: (() -> Void)? = nil
    ) {
        self.space = space
        self.account = account
        self._selectedRepo = selectedRepo
        self.refreshToken = refreshToken
        self.onDelete = onDelete
    }

    public var body: some View {
        Group {
            if let createStudioSession, let account {
                RecordDocumentStudio(
                    session: createStudioSession,
                    backend: .permissionedSpace(
                        space: space,
                        repo: RepoEntry(did: account.id, rev: "", hash: ""),
                        account: account,
                        model: recordListModel
                    ),
                    backTitle: space.skey,
                    onSaved: { _ in
                        await model.load(space: space, account: account)
                        if let myRepo = model.repos.first(where: { $0.did == account.id }) {
                            selectedRepo = myRepo
                        } else {
                            selectedRepo = RepoEntry(did: account.id, rev: "", hash: "")
                        }
                    },
                    onClose: {
                        self.createStudioSession = nil
                    }
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        headerSection

                        if let inlineMutationError {
                            inlineErrorBanner(inlineMutationError)
                        }

                        Divider()

                        if account == nil {
                            ContentUnavailableView(
                                "Account Unavailable",
                                systemImage: "person.crop.circle.badge.exclamationmark",
                                description: Text("The owning account for this space is no longer available. Please sign in again.")
                            )
                            .padding(.top, 24)
                        } else if model.isLoading && model.repos.isEmpty && model.policySummary == nil && model.errorState == nil {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Loading space details…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 32)
                        } else {
                            if effectivePolicySummary != nil {
                                policySection
                                Divider()
                            }

                            if let errorState = model.errorState {
                                errorStateView(errorState)
                            } else {
                                if let members = model.members {
                                    membersSection(members)
                                    Divider()
                                }

                                reposSection
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 18)
                }
                .background(DriveTheme.workspaceCanvas)
            }
        }
        .id(space.id)
        .navigationTitle(space.skey)
        .task(id: "\(space.id)-\(account?.id ?? "")-\(refreshToken)") {
            if let account {
                await model.load(space: space, account: account)
            }
        }
        .refreshable {
            if let account {
                await model.load(space: space, account: account)
            }
        }
        .confirmationDialog(
            "Remove Member",
            isPresented: Binding(
                get: { memberToRemove != nil },
                set: { if !$0 { memberToRemove = nil } }
            ),
            presenting: memberToRemove
        ) { did in
            Button("Remove \(did)", role: .destructive) {
                if let account {
                    Task {
                        do {
                            try await model.removeMember(did: did, space: space, account: account)
                        } catch {
                            inlineMutationError = formattedError(error)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { did in
            Text("Are you sure you want to remove \(did) from this space?")
        }
        .confirmationDialog(
            "Delete Space",
            isPresented: $showingDeleteSpaceConfirmation
        ) {
            Button("Delete Space", role: .destructive) {
                guard !space.isDriveBackingSpace else { return }
                if let account {
                    Task {
                        do {
                            let spaceListModel = accountStore.spaceModel(for: account.id)
                            try await spaceListModel.deleteSpace(space: space, account: account)
                            selectedRepo = nil
                            onDelete?()
                        } catch {
                            actionError = formattedError(error)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Are you sure you want to delete space \"\(space.skey)\"? This action is irreversible.")
        }
        .alert("Error", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            if let actionError {
                Text(actionError)
            }
        }
    }

    // MARK: - Inline Error Banner

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                inlineMutationError = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Dismiss Error")
            .accessibilityLabel("Dismiss Error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.red.opacity(0.3), lineWidth: 1)
        )
    }

    // MARK: - Header Section

    private var deleteSpaceMenuHandler: (@MainActor @Sendable () -> Void)? {
        guard !space.isDriveBackingSpace else { return nil }
        return {
            showingDeleteSpaceConfirmation = true
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: space.isOwnAuthority ? "folder.fill" : "folder.fill.badge.person.crop")
                    .font(.title2)
                    .foregroundStyle(space.isOwnAuthority ? Color.cyan.gradient : Color.indigo.gradient)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(space.skey)
                            .font(.title2.bold())
                        if space.isDriveBackingSpace {
                            Label("Protected Drive Space", systemImage: "lock.shield")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                        }
                        if let policy = effectivePolicySummary {
                            policyPostureBadge(policy)
                        }
                    }
                    Text("\(space.spaceType) · \(space.isOwnAuthority ? "Owned Space" : "Shared Space")")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let account {
                    Button {
                        createStudioSession = .forCreating()
                    } label: {
                        Label("New Record", systemImage: "plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Create Record in Space")

                    Button {
                        Task {
                            await model.load(space: space, account: account)
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isLoading)
                    .help("Reload Space Details")
                    .accessibilityLabel("Reload Space Details")
                }

                Menu {
                    if space.isOwnAuthority && account != nil && isManagedSpace {
                        Button {
                            beginManagedPolicyOverride()
                        } label: {
                            Label("Replace Managed Policy…", systemImage: "slider.horizontal.3")
                        }
                        Divider()
                    }
                    ContextMenuEntriesView(
                        items: RecordMenuDescriptors.spaceRowMenu(
                            for: space,
                            onDelete: deleteSpaceMenuHandler
                        )
                    )
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Space Actions")
                .accessibilityLabel("Space Actions")
            }

            HStack(spacing: 16) {
                HStack(spacing: 4) {
                    Text("Authority")
                        .foregroundStyle(.tertiary)
                    Text(space.authorityDID)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if let spaceRev = space.spaceRev, !spaceRev.isEmpty {
                    HStack(spacing: 4) {
                        Text("Rev")
                            .foregroundStyle(.tertiary)
                        Text(spaceRev)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.caption)

            HStack(spacing: 6) {
                Text(space.ref.uriString())
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button {
                    copyValue(space.ref.uriString(), target: "space-uri")
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedTarget == "space-uri" ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                        if copiedTarget == "space-uri" {
                            Text("Copied")
                                .font(.caption2.weight(.medium))
                        }
                    }
                    .foregroundStyle(copiedTarget == "space-uri" ? DriveTheme.encryptedGreen : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy Space URI")
                .accessibilityLabel(copiedTarget == "space-uri" ? "Copied Space URI" : "Copy Space URI")
            }
        }
        .contextMenu {
            ContextMenuEntriesView(items: RecordMenuDescriptors.spaceRowMenu(for: space))
        }
    }

    @ViewBuilder
    private func policyPostureBadge(_ policy: SpacePolicySummary) -> some View {
        let (label, symbol, tint): (String, String, Color) = switch policy {
        case .personal:
            ("Private", "lock.fill", .indigo)
        case let .memberList(publicRead, publicWrite, _, _, _):
            if publicRead && publicWrite {
                ("Public Read & Write", "globe", DriveTheme.conflictAmber)
            } else if publicRead {
                ("Public Read", "eye", DriveTheme.conflictAmber)
            } else if publicWrite {
                ("Public Write", "pencil", DriveTheme.conflictAmber)
            } else {
                ("Member List", "person.2.fill", DriveTheme.systemAccent)
            }
        case .managed:
            ("Managed", "app.badge.checkmark", DriveTheme.conflictAmber)
        case let .group(publicRead, _, _):
            (publicRead ? "Group · Public Read" : "Group", "person.3.fill", .indigo)
        case .other(let name):
            (name, "slider.horizontal.3", .secondary)
        }
        Label(label, systemImage: symbol)
            .font(.caption2.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: - Inline Policy Section

    private var managedSpaceApp: String? {
        if case let .managed(managingApp, _) = model.policySummary {
            return managingApp
        }
        return nil
    }

    @ViewBuilder
    private var policySection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Policy")
                    .font(.headline)

                if updatingPolicyControl != nil || isApplyingStagedPolicy {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer()

                if isOverridingManagedPolicy, managedSpaceApp != nil, space.isOwnAuthority, account != nil {
                    Picker("Policy Type", selection: $stagedPolicyKind) {
                        Text("Personal Space").tag(SpacePolicyEditorSheet.PolicyKind.personal)
                        Text("Member List Policy").tag(SpacePolicyEditorSheet.PolicyKind.memberList)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .disabled(isApplyingStagedPolicy)
                } else if canEditPolicyInline, let account {
                    Picker("Policy Type", selection: policyKindBinding(account: account)) {
                        Text("Personal Space").tag(SpacePolicyEditorSheet.PolicyKind.personal)
                        Text("Member List Policy").tag(SpacePolicyEditorSheet.PolicyKind.memberList)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    .disabled(updatingPolicyControl != nil)
                } else if let summary = effectivePolicySummary {
                    Text(summary.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if confirmingSwitchToPersonal, let account {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Switching from Member List Policy to Personal Space discards the existing member list on the server.")
                            .font(.caption)
                            .foregroundStyle(.primary)
                        HStack(spacing: 8) {
                            Button("Switch to Personal Space", role: .destructive) {
                                confirmingSwitchToPersonal = false
                                Task {
                                    await applyInlinePolicy(
                                        .personal,
                                        control: .policyKind,
                                        account: account
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                            .disabled(updatingPolicyControl != nil)

                            Button("Cancel") {
                                confirmingSwitchToPersonal = false
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                )
            }

            if isOverridingManagedPolicy, let managingApp = managedSpaceApp, space.isOwnAuthority, let account {
                managedPolicyOverrideBody(managingApp: managingApp, account: account)
            } else if canEditPolicyInline, let account {
                editablePolicyBody(account: account)
                    .padding(14)
                    .background(
                        DriveTheme.subtleSurfaceFill,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
            } else if let summary = effectivePolicySummary {
                readOnlyPolicyBody(summary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        DriveTheme.subtleSurfaceFill,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
            }
        }
    }

    @ViewBuilder
    private func managedPolicyOverrideBody(
        managingApp: String,
        account: AccountStore.Account
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(DriveTheme.conflictAmber)
                Text("Replacing managed policy (\(managingApp)) — review changes before applying")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.conflictAmber)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                DriveTheme.conflictAmber.opacity(0.10),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    .strokeBorder(DriveTheme.conflictAmber.opacity(0.35), lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    if stagedPolicyKind == .personal {
                        Text("Only your account and authorized apps can access records in this Space.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(minimum: 180), alignment: .leading),
                                GridItem(.flexible(minimum: 180), alignment: .leading)
                            ],
                            alignment: .leading,
                            spacing: 10
                        ) {
                            Toggle("Public Read", isOn: $stagedPublicRead)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .font(.callout)
                                .disabled(isApplyingStagedPolicy)

                            Toggle("Public Write", isOn: $stagedPublicWrite)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .font(.callout)
                                .disabled(isApplyingStagedPolicy)

                            Toggle("Publish Policy Record", isOn: $stagedPublishPolicy)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .font(.callout)
                                .disabled(isApplyingStagedPolicy)

                            Toggle("Publish Member List", isOn: $stagedPublishMembers)
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .font(.callout)
                                .disabled(isApplyingStagedPolicy)
                        }

                        allowedAppsTokenSection(
                            allowedApps: stagedAllowedApps,
                            isBusy: isApplyingStagedPolicy,
                            isDisabled: isApplyingStagedPolicy
                        ) { updated in
                            stagedAllowedApps = updated
                            stagedPolicyError = nil
                        }
                    }

                    if let stagedPolicyError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DriveTheme.destructiveRed)
                            Text(stagedPolicyError)
                                .font(.caption)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            DriveTheme.destructiveRed.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        )
                    }
                }
                .padding(14)

                DriveHairline()

                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    if isApplyingStagedPolicy {
                        ProgressView()
                            .controlSize(.small)
                    }

                    Button("Cancel", role: .cancel) {
                        cancelManagedPolicyOverride()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isApplyingStagedPolicy)
                    .keyboardShortcut(.cancelAction)

                    Button("Apply Policy") {
                        Task {
                            await applyStagedManagedPolicy(account: account)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isApplyingStagedPolicy || allowedAppValidationError != nil)
                    .keyboardShortcut(.defaultAction)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(
                DriveTheme.subtleSurfaceFill,
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }
        .onExitCommand {
            cancelManagedPolicyOverride()
        }
    }

    private func beginManagedPolicyOverride() {
        stagedPolicyKind = .memberList
        stagedPublicRead = false
        stagedPublicWrite = false
        stagedPublishPolicy = false
        stagedPublishMembers = false
        stagedAllowedApps = []
        stagedPolicyError = nil
        allowedAppDraft = ""
        allowedAppValidationError = nil
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            isOverridingManagedPolicy = true
        }
    }

    private func cancelManagedPolicyOverride() {
        guard !isApplyingStagedPolicy else { return }
        stagedPolicyError = nil
        allowedAppDraft = ""
        allowedAppValidationError = nil
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            isOverridingManagedPolicy = false
        }
    }

    private func applyStagedManagedPolicy(account: AccountStore.Account) async {
        stagedPolicyError = nil

        if stagedPolicyKind == .memberList {
            let trimmedDraft = allowedAppDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedDraft.isEmpty {
                switch AllowedAppsTokenValidator.merge(input: trimmedDraft, into: stagedAllowedApps) {
                case .invalidURI(let invalid):
                    allowedAppValidationError = "Invalid URI: \(invalid)"
                    return
                case .valid(let merged):
                    stagedAllowedApps = merged
                    allowedAppDraft = ""
                    allowedAppValidationError = nil
                }
            }
        }

        let policy: EditableSpacePolicy = switch stagedPolicyKind {
        case .personal:
            .personal
        case .memberList:
            .memberList(
                publicRead: stagedPublicRead,
                publicWrite: stagedPublicWrite,
                allowedApps: stagedAllowedApps,
                publishPolicy: stagedPublishPolicy,
                publishMembers: stagedPublishMembers
            )
        }

        isApplyingStagedPolicy = true
        defer { isApplyingStagedPolicy = false }

        do {
            try await model.updateSpacePolicy(
                space: space,
                policy: policy,
                account: account
            )
            withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                isOverridingManagedPolicy = false
            }
        } catch {
            stagedPolicyError = formattedError(error)
        }
    }

    private func policyKindBinding(account: AccountStore.Account) -> Binding<SpacePolicyEditorSheet.PolicyKind> {
        Binding(
            get: {
                if confirmingSwitchToPersonal {
                    return .personal
                }
                if case .personal = effectivePolicySummary {
                    return .personal
                }
                return .memberList
            },
            set: { newKind in
                switch newKind {
                case .personal:
                    if case .memberList = effectivePolicySummary {
                        confirmingSwitchToPersonal = true
                    } else {
                        confirmingSwitchToPersonal = false
                    }
                case .memberList:
                    confirmingSwitchToPersonal = false
                    if case .personal = effectivePolicySummary {
                        Task {
                            await applyInlinePolicy(
                                .memberList(
                                    publicRead: false,
                                    publicWrite: false,
                                    allowedApps: [],
                                    publishPolicy: false,
                                    publishMembers: false
                                ),
                                control: .policyKind,
                                account: account
                            )
                        }
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func editablePolicyBody(account: AccountStore.Account) -> some View {
        switch effectivePolicySummary {
        case .personal:
            Text("Only your account and authorized apps can access records in this Space.")
                .font(.callout)
                .foregroundStyle(.secondary)

        case let .memberList(publicRead, publicWrite, allowedApps, publishPolicy, publishMembers):
            VStack(alignment: .leading, spacing: 14) {
                // Inline policy switches
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(minimum: 180), alignment: .leading),
                        GridItem(.flexible(minimum: 180), alignment: .leading)
                    ],
                    alignment: .leading,
                    spacing: 10
                ) {
                    inlinePolicyToggle(
                        title: "Public Read",
                        isOn: publicRead,
                        control: .publicRead
                    ) { nextValue in
                        await applyInlinePolicy(
                            .memberList(
                                publicRead: nextValue,
                                publicWrite: publicWrite,
                                allowedApps: allowedApps,
                                publishPolicy: publishPolicy,
                                publishMembers: publishMembers
                            ),
                            control: .publicRead,
                            account: account
                        )
                    }

                    inlinePolicyToggle(
                        title: "Public Write",
                        isOn: publicWrite,
                        control: .publicWrite
                    ) { nextValue in
                        await applyInlinePolicy(
                            .memberList(
                                publicRead: publicRead,
                                publicWrite: nextValue,
                                allowedApps: allowedApps,
                                publishPolicy: publishPolicy,
                                publishMembers: publishMembers
                            ),
                            control: .publicWrite,
                            account: account
                        )
                    }

                    inlinePolicyToggle(
                        title: "Publish Policy Record",
                        isOn: publishPolicy,
                        control: .publishPolicy
                    ) { nextValue in
                        await applyInlinePolicy(
                            .memberList(
                                publicRead: publicRead,
                                publicWrite: publicWrite,
                                allowedApps: allowedApps,
                                publishPolicy: nextValue,
                                publishMembers: publishMembers
                            ),
                            control: .publishPolicy,
                            account: account
                        )
                    }

                    inlinePolicyToggle(
                        title: "Publish Member List",
                        isOn: publishMembers,
                        control: .publishMembers
                    ) { nextValue in
                        await applyInlinePolicy(
                            .memberList(
                                publicRead: publicRead,
                                publicWrite: publicWrite,
                                allowedApps: allowedApps,
                                publishPolicy: publishPolicy,
                                publishMembers: nextValue
                            ),
                            control: .publishMembers,
                            account: account
                        )
                    }
                }

                // Tokenized Allowed Apps URI field
                allowedAppsTokenSection(
                    allowedApps: allowedApps,
                    isBusy: updatingPolicyControl == .allowedApps,
                    isDisabled: updatingPolicyControl != nil
                ) { updated in
                    Task {
                        await applyInlinePolicy(
                            .memberList(
                                publicRead: publicRead,
                                publicWrite: publicWrite,
                                allowedApps: updated,
                                publishPolicy: publishPolicy,
                                publishMembers: publishMembers
                            ),
                            control: .allowedApps,
                            account: account
                        )
                    }
                }
            }

        case .managed, .group, .other, nil:
            EmptyView()
        }
    }

    private func inlinePolicyToggle(
        title: String,
        isOn: Bool,
        control: InlinePolicyControl,
        onToggle: @escaping (Bool) async -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Toggle(
                title,
                isOn: Binding(
                    get: { isOn },
                    set: { newValue in
                        Task {
                            await onToggle(newValue)
                        }
                    }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.callout)
            .disabled(updatingPolicyControl != nil)

            if updatingPolicyControl == control {
                ProgressView()
                    .controlSize(.mini)
            }
        }
    }

    @ViewBuilder
    private func allowedAppsTokenSection(
        allowedApps: [String],
        isBusy: Bool,
        isDisabled: Bool,
        onUpdateApps: @escaping ([String]) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Allowed Apps")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
                if allowedApps.isEmpty {
                    Text("All OAuth apps allowed")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if !allowedApps.isEmpty {
                TokenFlowLayout(spacing: 6) {
                    ForEach(allowedApps, id: \.self) { appURI in
                        HStack(spacing: 5) {
                            Text(appURI)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)

                            Button {
                                let updated = allowedApps.filter { $0 != appURI }
                                onUpdateApps(updated)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(isDisabled)
                            .help("Remove \(appURI)")
                            .accessibilityLabel("Remove \(appURI)")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }

            HStack(spacing: 6) {
                TextField(
                    "Add app URI…",
                    text: $allowedAppDraft
                )
                .textFieldStyle(.plain)
                .font(.system(.caption, design: .monospaced))
                .disabled(isDisabled)
                .onChange(of: allowedAppDraft) { _, _ in
                    if allowedAppValidationError != nil {
                        allowedAppValidationError = nil
                    }
                }
                .onSubmit {
                    commitAllowedAppDraft(
                        existing: allowedApps,
                        onUpdateApps: onUpdateApps
                    )
                }

                if !allowedAppDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("Add") {
                        commitAllowedAppDraft(
                            existing: allowedApps,
                            onUpdateApps: onUpdateApps
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isDisabled)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(
                        allowedAppValidationError != nil ? Color.red : Color.secondary.opacity(0.25),
                        lineWidth: 1
                    )
            )

            if let allowedAppValidationError {
                Label(allowedAppValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if AllowedAppsTokenValidator.omitsATProtoDriveClient(in: allowedApps) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(DriveTheme.conflictAmber)
                    Text("ATProtoDrive's OAuth client ID is not in Allowed Apps; reading writers via Space credentials from this app may be restricted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("Add ATProtoDrive") {
                        if case .valid(let merged) = AllowedAppsTokenValidator.merge(
                            input: DriveOAuthConfiguration.cabClientId,
                            into: allowedApps
                        ), merged != allowedApps {
                            onUpdateApps(merged)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(isDisabled)
                }
            }
        }
    }

    private func commitAllowedAppDraft(
        existing: [String],
        onUpdateApps: @escaping ([String]) -> Void
    ) {
        let trimmed = allowedAppDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch AllowedAppsTokenValidator.merge(input: trimmed, into: existing) {
        case .invalidURI(let invalid):
            allowedAppValidationError = "Invalid URI: \(invalid)"
        case .valid(let merged):
            allowedAppValidationError = nil
            allowedAppDraft = ""
            guard merged != existing else { return }
            onUpdateApps(merged)
        }
    }

    @ViewBuilder
    private func readOnlyPolicyBody(_ policy: SpacePolicySummary) -> some View {
        switch policy {
        case .personal:
            Text("Only the Space authority and authorized apps can access records in this Space.")
                .font(.callout)
                .foregroundStyle(.secondary)

        case let .memberList(publicRead, publicWrite, allowedApps, publishPolicy, publishMembers):
            VStack(alignment: .leading, spacing: 6) {
                let flags = [
                    publicRead ? "Public Read" : nil,
                    publicWrite ? "Public Write" : nil,
                    publishPolicy ? "Publish Policy" : nil,
                    publishMembers ? "Publish Members" : nil
                ].compactMap { $0 }
                if !flags.isEmpty {
                    Text(flags.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !allowedApps.isEmpty {
                    TokenFlowLayout(spacing: 6) {
                        ForEach(allowedApps, id: \.self) { appURI in
                            Text(appURI)
                                .font(.system(.caption, design: .monospaced))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                                .textSelection(.enabled)
                        }
                    }
                }
            }

        case let .managed(managingApp, publishPolicy):
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Managed by \(managingApp)")
                            .font(.callout.weight(.medium))
                            .textSelection(.enabled)
                        Text("This Space's access checks are managed externally. Replacing the policy disconnects \(managingApp).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if space.isOwnAuthority, account != nil {
                        Button("Replace Policy…") {
                            beginManagedPolicyOverride()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

                if publishPolicy {
                    Text("Policy record is published.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case let .group(publicRead, unlisted, grants):
            VStack(alignment: .leading, spacing: 6) {
                if !grants.isEmpty {
                    let roleSummary = grants.map { grant in
                        let modes = [grant.read ? "read" : nil, grant.write ? "write" : nil]
                            .compactMap { $0 }
                            .joined(separator: "/")
                        return modes.isEmpty ? grant.role : "\(grant.role) (\(modes))"
                    }.joined(separator: ", ")
                    Text("Group Roles: \(roleSummary)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                let visibility = [
                    publicRead ? "Public Read" : nil,
                    unlisted ? "Unlisted" : nil
                ].compactMap { $0 }
                if !visibility.isEmpty {
                    Text(visibility.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

        case let .other(name):
            Text(name)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func applyInlinePolicy(
        _ policy: EditableSpacePolicy,
        control: InlinePolicyControl,
        account: AccountStore.Account
    ) async {
        inlineMutationError = nil
        pendingPolicyOverride = policy.policySummary
        updatingPolicyControl = control
        defer {
            pendingPolicyOverride = nil
            updatingPolicyControl = nil
        }

        do {
            try await model.updateSpacePolicy(
                space: space,
                policy: policy,
                account: account
            )
        } catch {
            inlineMutationError = formattedError(error)
        }
    }

    // MARK: - Error State Views

    @ViewBuilder
    private func errorStateView(_ errorState: SpaceDetailModel.ErrorState) -> some View {
        switch errorState {
        case .tombstone(let message):
            ContentUnavailableView {
                Label("Space Deleted", systemImage: "trash.slash.fill")
            } description: {
                Text("This space has been deleted by its authority.")
            } actions: {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, 24)

        case .authorizationRefused(let message):
            ContentUnavailableView {
                Label("Access Denied", systemImage: "person.crop.circle.badge.xmark")
            } description: {
                Text("This space was not found, or you do not have access to it.")
            } actions: {
                VStack(spacing: 10) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        if let account {
                            Button("Retry") {
                                Task {
                                    await model.load(space: space, account: account)
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                        if let ownRepo = space.ownRepoEntry {
                            Button("Browse My Records (OAuth)") {
                                selectedRepo = ownRepo
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
            .padding(.vertical, 24)

        case .tokenRejected(let message):
            ContentUnavailableView {
                Label("Token Rejected", systemImage: "network.badge.shield.half.filled")
            } description: {
                Text(message)
            } actions: {
                if let account {
                    Button("Retry") {
                        Task {
                            await model.load(space: space, account: account)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 24)

        case .reconsentNeeded(let message):
            ContentUnavailableView {
                Label("Re-consent Required", systemImage: "lock.trianglebadge.exclamationmark.fill")
            } description: {
                Text("Your account requires updated authorization scopes to access this space.")
            } actions: {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, 24)

        case .general(let message):
            VStack(spacing: 12) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)

                HStack(spacing: 8) {
                    if let account {
                        Button("Retry") {
                            Task {
                                await model.load(space: space, account: account)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                    if let ownRepo = space.ownRepoEntry {
                        Button("Browse My Records (OAuth)") {
                            selectedRepo = ownRepo
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    // MARK: - Members Section (Inline Permission Matrix)

    private func membersSection(_ members: [String]) -> some View {
        let trimmedFilter = memberFilterText.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleMembers = trimmedFilter.isEmpty
            ? members
            : members.filter { $0.localizedStandardContains(trimmedFilter) }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Members")
                    .font(.headline)
                Text("\(members.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()

                if members.count > 5 {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("Filter members…", text: $memberFilterText)
                            .textFieldStyle(.plain)
                            .font(.caption)
                            .frame(width: 140)
                        if !memberFilterText.isEmpty {
                            Button {
                                memberFilterText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear member filter")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DriveTheme.elevatedControlFill, in: Capsule())
                }

                if space.isOwnAuthority, account != nil {
                    Button {
                        beginInlineAddMember()
                    } label: {
                        Label("Add Member", systemImage: "person.badge.plus")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isAddingMember)
                }
            }

            if members.isEmpty && !isAddingMember {
                Text("No members in this space.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                let entriesByDID = Dictionary(
                    uniqueKeysWithValues: (model.memberEntries ?? []).map { ($0.did, $0) }
                )
                VStack(spacing: 0) {
                    if members.isEmpty {
                        Text("No members in this space yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                    } else if visibleMembers.isEmpty {
                        Text("No members match “\(memberFilterText)”.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(Array(visibleMembers.enumerated()), id: \.element) { index, memberDID in
                            let storedEntry = entriesByDID[memberDID] ?? SpaceMemberEntry(did: memberDID, read: true, write: true)
                            let effectiveEntry = pendingMemberOverrides[memberDID] ?? storedEntry
                            let isUpdating = updatingMemberDIDs.contains(memberDID)
                            let canToggle = space.isOwnAuthority && account != nil && !isUpdating
                            let isHovered = hoveredMemberDID == memberDID

                            HStack(spacing: 10) {
                                Text(memberDID)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)

                                if isHovered || copiedTarget == "member-\(memberDID)" {
                                    Button {
                                        copyValue(memberDID, target: "member-\(memberDID)")
                                    } label: {
                                        Image(systemName: copiedTarget == "member-\(memberDID)" ? "checkmark" : "doc.on.doc")
                                            .font(.caption2)
                                            .foregroundStyle(copiedTarget == "member-\(memberDID)" ? DriveTheme.encryptedGreen : .secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Copy member DID")
                                    .accessibilityLabel(copiedTarget == "member-\(memberDID)" ? "Copied member DID" : "Copy member DID")
                                }

                                Spacer(minLength: 12)

                                if isUpdating {
                                    ProgressView()
                                        .controlSize(.mini)
                                }

                                HStack(spacing: 6) {
                                    memberPermissionButton(
                                        title: "Read",
                                        isActive: effectiveEntry.read,
                                        isInteractive: canToggle
                                    ) {
                                        guard let account else { return }
                                        Task {
                                            await applyMemberPermissions(
                                                did: memberDID,
                                                read: !effectiveEntry.read,
                                                write: effectiveEntry.write,
                                                account: account
                                            )
                                        }
                                    }

                                    memberPermissionButton(
                                        title: "Write",
                                        isActive: effectiveEntry.write,
                                        isInteractive: canToggle
                                    ) {
                                        guard let account else { return }
                                        Task {
                                            await applyMemberPermissions(
                                                did: memberDID,
                                                read: effectiveEntry.read,
                                                write: !effectiveEntry.write,
                                                account: account
                                            )
                                        }
                                    }
                                }

                                if space.isOwnAuthority, account != nil {
                                    Button(role: .destructive) {
                                        memberToRemove = memberDID
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isUpdating)
                                    .help("Remove Member")
                                    .accessibilityLabel("Remove \(memberDID)")
                                }
                            }
                            .padding(.horizontal, 8)
                            .frame(minHeight: 40)
                            .padding(.vertical, 3)
                            .background(
                                isHovered ? DriveTheme.hoverFill : .clear,
                                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                            )
                            .onHover { hovering in
                                hoveredMemberDID = hovering ? memberDID : (hoveredMemberDID == memberDID ? nil : hoveredMemberDID)
                            }
                            .contextMenu {
                                Button("Copy DID", systemImage: "doc.on.doc") {
                                    copyValue(memberDID, target: "member-\(memberDID)")
                                }
                                if space.isOwnAuthority, account != nil {
                                    Divider()
                                    Button("Remove Member…", systemImage: "trash", role: .destructive) {
                                        memberToRemove = memberDID
                                    }
                                }
                            }

                            if index < visibleMembers.count - 1 || isAddingMember {
                                Rectangle()
                                    .fill(DriveTheme.hairlineDivider)
                                    .frame(height: 1)
                                    .accessibilityHidden(true)
                            }
                        }
                    }

                    if isAddingMember, let account {
                        if visibleMembers.isEmpty {
                            DriveHairline()
                        }
                        inlineAddMemberRow(account: account)
                    }
                }
            }
        }
    }

    private var trimmedNewMemberIdentifier: String {
        newMemberIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var newMemberIdentifierKind: ATProtoIdentifierKind? {
        ATProtoIdentifierClassification.classify(trimmedNewMemberIdentifier)
    }

    private var canSubmitNewMember: Bool {
        guard !isSubmittingNewMember else { return false }
        switch newMemberIdentifierKind {
        case .handle, .did:
            return true
        case .spaceURI, .invalidSpaceURI, nil:
            return false
        }
    }

    private func beginInlineAddMember() {
        newMemberError = nil
        newMemberResolutionError = nil
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            isAddingMember = true
        }
        isNewMemberFieldFocused = true
    }

    private func cancelInlineAddMember() {
        guard !isSubmittingNewMember else { return }
        newMemberIdentifier = ""
        newMemberRead = true
        newMemberWrite = true
        resolvedNewMemberDID = nil
        isResolvingNewMember = false
        newMemberResolutionError = nil
        newMemberError = nil
        isNewMemberFieldFocused = false
        withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
            isAddingMember = false
        }
    }

    @ViewBuilder
    private func inlineAddMemberRow(account: AccountStore.Account) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                TextField("alice.bsky.social or did:plc:…", text: $newMemberIdentifier)
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced))
                    .autocorrectionDisabled()
                    .focused($isNewMemberFieldFocused)
                    .disabled(isSubmittingNewMember)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(minWidth: 180, idealWidth: 220, maxWidth: 260)
                    .background(
                        DriveTheme.inputSurface,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                    .driveFocusRing(isNewMemberFieldFocused)
                    .onChange(of: newMemberIdentifier) { _, _ in
                        // The last lookup belongs to the previous text.
                        resolvedNewMemberDID = nil
                        if newMemberError != nil {
                            newMemberError = nil
                        }
                    }
                    .onSubmit {
                        if canSubmitNewMember {
                            Task {
                                await submitNewMember(account: account)
                            }
                        }
                    }
                    .onExitCommand {
                        cancelInlineAddMember()
                    }

                // Live handle-to-DID resolution preview
                Group {
                    if isResolvingNewMember {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Resolving…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let resolvedNewMemberDID {
                        Text(resolvedNewMemberDID)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } else if let newMemberResolutionError {
                        Label(newMemberResolutionError, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                            .lineLimit(1)
                    } else if !trimmedNewMemberIdentifier.isEmpty {
                        switch newMemberIdentifierKind {
                        case .spaceURI, .invalidSpaceURI:
                            Text("Enter a handle or DID, not a Space URI")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        case nil:
                            Text("Enter a handle or did:plc:…")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        case .handle, .did:
                            EmptyView()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 6) {
                    memberPermissionButton(
                        title: "Read",
                        isActive: newMemberRead,
                        isInteractive: !isSubmittingNewMember
                    ) {
                        newMemberRead.toggle()
                    }

                    memberPermissionButton(
                        title: "Write",
                        isActive: newMemberWrite,
                        isInteractive: !isSubmittingNewMember
                    ) {
                        newMemberWrite.toggle()
                    }
                }

                if isSubmittingNewMember {
                    ProgressView()
                        .controlSize(.mini)
                }

                Button("Cancel", role: .cancel) {
                    cancelInlineAddMember()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isSubmittingNewMember)
                .keyboardShortcut(.cancelAction)

                Button("Add") {
                    Task {
                        await submitNewMember(account: account)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!canSubmitNewMember)
                .keyboardShortcut(.defaultAction)
            }

            if let newMemberError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(newMemberError)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
        )
        .onExitCommand {
            cancelInlineAddMember()
        }
        .task(id: "\(isAddingMember)-\(trimmedNewMemberIdentifier)") {
            guard isAddingMember else { return }
            let candidate = trimmedNewMemberIdentifier
            guard !candidate.isEmpty else {
                resolvedNewMemberDID = nil
                isResolvingNewMember = false
                newMemberResolutionError = nil
                return
            }

            switch ATProtoIdentifierClassification.classify(candidate) {
            case .did(let did):
                resolvedNewMemberDID = did
                isResolvingNewMember = false
                newMemberResolutionError = nil
            case .handle(let handle):
                resolvedNewMemberDID = nil
                newMemberResolutionError = nil
                isResolvingNewMember = true
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled else { return }
                    let resolved = try await account.client.resolveHandleToDID(handle: handle)
                    guard !Task.isCancelled else { return }
                    let validated = try DID(didString: resolved)
                    resolvedNewMemberDID = validated.description
                    isResolvingNewMember = false
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    isResolvingNewMember = false
                    newMemberResolutionError = "Could not resolve @\(handle)"
                }
            case .spaceURI, .invalidSpaceURI, nil:
                resolvedNewMemberDID = nil
                isResolvingNewMember = false
                newMemberResolutionError = nil
            }
        }
    }

    private func submitNewMember(account: AccountStore.Account) async {
        guard canSubmitNewMember else { return }
        isSubmittingNewMember = true
        newMemberError = nil
        defer { isSubmittingNewMember = false }

        do {
            let targetDID: String
            if let resolvedNewMemberDID, !resolvedNewMemberDID.isEmpty {
                targetDID = resolvedNewMemberDID
            } else {
                let did = try await SpaceDetailModel.resolveIdentifierToDID(
                    trimmedNewMemberIdentifier
                ) { handle in
                    try await account.client.resolveHandleToDID(handle: handle)
                }
                targetDID = did.description
            }

            try await model.updateMemberPermissions(
                did: targetDID,
                read: newMemberRead,
                write: newMemberWrite,
                space: space,
                account: account
            )

            newMemberIdentifier = ""
            newMemberRead = true
            newMemberWrite = true
            resolvedNewMemberDID = nil
            isResolvingNewMember = false
            newMemberResolutionError = nil
            isNewMemberFieldFocused = false
            withAnimation(DriveTheme.Motion.quick(reduceMotion: reduceMotion)) {
                isAddingMember = false
            }
        } catch {
            newMemberError = formattedError(error)
        }
    }

    private func memberPermissionButton(
        title: String,
        isActive: Bool,
        isInteractive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(isActive ? DriveTheme.onAccentForeground : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background {
                    if isActive {
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                            .fill(DriveTheme.systemAccent)
                    } else {
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                            .fill(DriveTheme.elevatedControlFill)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!isInteractive)
        .accessibilityLabel("\(title) permission")
        .accessibilityValue(isActive ? "Enabled" : "Disabled")
    }

    // MARK: - Repos Section (Hairline-Divided Rows)

    private var reposSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Writer Repositories")
                    .font(.headline)
                Text("\(model.repos.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
            }

            if model.repos.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No repos have written to this space yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if let ownRepo = space.ownRepoEntry {
                            Button {
                                selectedRepo = ownRepo
                            } label: {
                                Label("Browse My Records (OAuth)", systemImage: "folder")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        if account != nil {
                            Button {
                                createStudioSession = .forCreating()
                            } label: {
                                Label("Create First Record", systemImage: "plus.circle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.repos.enumerated()), id: \.element.id) { index, repo in
                        HStack(spacing: 12) {
                            Button {
                                selectedRepo = repo
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "folder.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.cyan.gradient)
                                        .frame(width: 22)

                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(repo.did)
                                                .font(.system(.body, design: .monospaced))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            if repo.did == account?.id {
                                                Text("You")
                                                    .font(.caption)
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }

                                        HStack(spacing: 12) {
                                            Text(repo.rev)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()

                                            Text(repo.hash)
                                                .font(.system(.caption, design: .monospaced))
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer(minLength: 8)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            verificationStatus(for: repo)

                            if let account {
                                Button {
                                    Task {
                                        do {
                                            _ = try await model.verifyRepo(repo: repo, space: space, account: account)
                                        } catch {
                                            inlineMutationError = formattedError(error)
                                        }
                                    }
                                } label: {
                                    Label("Verify", systemImage: "checkmark.shield")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                                .disabled(model.verifyingRepoDIDs.contains(repo.did))
                            }

                            Button {
                                selectedRepo = repo
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open \(repo.did)")
                        }
                        .padding(.horizontal, 8)
                        .frame(minHeight: 46)
                        .padding(.vertical, 4)
                        .background(
                            hoveredRepoDID == repo.did ? DriveTheme.hoverFill : .clear,
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        )
                        .onHover { hovering in
                            hoveredRepoDID = hovering ? repo.did : (hoveredRepoDID == repo.did ? nil : hoveredRepoDID)
                        }
                        .contextMenu {
                            Button("Open Records", systemImage: "folder") {
                                selectedRepo = repo
                            }
                            Divider()
                            Button("Copy Writer DID", systemImage: "doc.on.doc") {
                                copyValue(repo.did, target: "repo-\(repo.did)")
                            }
                            if !repo.rev.isEmpty {
                                Button("Copy Revision", systemImage: "clock.arrow.circlepath") {
                                    copyValue(repo.rev, target: "rev-\(repo.did)")
                                }
                            }
                        }

                        if index < model.repos.count - 1 {
                            Rectangle()
                                .fill(DriveTheme.hairlineDivider)
                                .frame(height: 1)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func verificationStatus(for repo: RepoEntry) -> some View {
        if model.verifyingRepoDIDs.contains(repo.did) {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Verifying…")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } else if let report = model.verificationReport(for: repo) {
            switch report.outcome {
            case .verified(let count):
                Label("Verified (\(count))", systemImage: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .help("Repository archive and digest verified successfully for revision \(report.rev)")
            case .signatureInvalid:
                Label("Invalid Signature", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .help("Author signature verification failed")
            case .hashMismatch(let expected, let computed):
                Label("Hash Mismatch", systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .help("Expected: \(expected)\nComputed: \(computed)")
            case .malformedArchive(let errorMsg):
                Label("Malformed", systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help(errorMsg)
            }
        }
    }

    // MARK: - Member Permission Mutation

    private func applyMemberPermissions(
        did: String,
        read: Bool,
        write: Bool,
        account: AccountStore.Account
    ) async {
        inlineMutationError = nil
        pendingMemberOverrides[did] = SpaceMemberEntry(did: did, read: read, write: write)
        updatingMemberDIDs.insert(did)
        defer {
            pendingMemberOverrides.removeValue(forKey: did)
            updatingMemberDIDs.remove(did)
        }

        do {
            try await model.updateMemberPermissions(
                did: did,
                read: read,
                write: write,
                space: space,
                account: account
            )
        } catch {
            inlineMutationError = formattedError(error)
        }
    }

    private func formattedError(_ error: Error) -> String {
        if let xrpc = error as? ATProtoXRPCError {
            return xrpc.errorDescription ?? xrpc.error
        }
        return error.localizedDescription
    }

    private func copyValue(_ value: String, target: String) {
        PasteboardHelper.copyString(value)
        copiedTarget = target
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedTarget == target {
                copiedTarget = nil
            }
        }
    }
}

private struct TokenFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
            totalWidth = max(totalWidth, currentX - spacing)
        }

        return CGSize(
            width: min(maxWidth, totalWidth),
            height: currentY + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
    }
}
