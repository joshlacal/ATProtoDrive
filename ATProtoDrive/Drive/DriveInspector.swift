import SwiftUI

/// Count just the listed files, not nested files or older versions.
struct DriveInspectorSummary {
    var files = 0
    var folders = 0
    var bytes: Int64 = 0
    var earlierVersions = 0

    init(_ items: [DriveItem]) {
        for item in items {
            if item.isFolder {
                folders += 1
            } else {
                files += 1
                bytes += item.current?.size ?? 0
                earlierVersions += max(0, item.versions.count - 1)
            }
        }
    }

    var displaySize: String {
        bytes == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

private struct DriveInfoRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Star and date changes do not invalidate preview state. A different file,
/// different contents, or a change in preview eligibility must start fresh.
struct DriveInspectorDocumentID: Hashable {
    let itemID: UUID
    let current: UUID?
    let previous: UUID?
    let fileExtension: String

    init(_ item: DriveItem) {
        itemID = item.id
        current = item.current?.id
        previous = item.versions.dropLast().last?.id
        fileExtension = item.fileExtension
    }
}

extension DriveInspectorLayout {
    enum CurrentActions { case beforePreview, belowPreview, hidden }

    func currentActions(hasTextPreview: Bool, showingPrevious: Bool) -> CurrentActions {
        if showingPrevious { return .hidden }
        return stacked && hasTextPreview ? .beforePreview : .belowPreview
    }

    // Leave room for the primary actions and version comparison in the shorter pane.
    var excerptLineLimit: Int { stacked ? 3 : 6 }
}

/// Semantic encryption/storage presentation for the `Sharing & Privacy` inspector block.
enum DriveInspectorPrivacyStatus: Equatable, Sendable {
    case localOnly
    case encrypted
    case serverReadable

    var label: String {
        switch self {
        case .localOnly: "Stored locally on this Mac"
        case .encrypted: "Labyrinth E2EE"
        case .serverReadable: "Server-readable (unencrypted)"
        }
    }

    var symbolName: String {
        switch self {
        case .localOnly: "internaldrive"
        case .encrypted: "lock.shield.fill"
        case .serverReadable: "exclamationmark.triangle.fill"
        }
    }

    static func resolve(
        isLocalLibrary: Bool,
        isReadOnlyLegacyShare: Bool,
        sharedMountEncrypted: Bool?,
        driveIsEncrypted: Bool
    ) -> DriveInspectorPrivacyStatus {
        if let sharedMountEncrypted {
            return sharedMountEncrypted ? .encrypted : .serverReadable
        }
        if isLocalLibrary {
            return .localOnly
        }
        if !isReadOnlyLegacyShare && driveIsEncrypted {
            return .encrypted
        }
        return .serverReadable
    }
}

struct DriveInspector: View {
    let model: DriveBrowser
    let title: String
    let layout: DriveInspectorLayout
    let openFolder: (DriveItem) -> Void
    let reveal: (DriveItem) -> Void
    var openAncestor: ((UUID?) -> Void)?
    var saveToFinder: (() -> Void)?
    var isMountedInFinder: Bool = false
    var finderSyncState: DriveSyncHealthState?
    var finderPendingCount: Int = 0
    var revealInFinder: ((DriveItem) -> Void)?
    var openWithDefaultApp: ((DriveItem) -> Void)?
    var copyPath: ((DriveItem) -> Void)?
    @State private var showMovePopover = false

    init(
        model: DriveBrowser,
        title: String,
        layout: DriveInspectorLayout,
        openFolder: @escaping (DriveItem) -> Void,
        reveal: @escaping (DriveItem) -> Void,
        openAncestor: ((UUID?) -> Void)? = nil,
        saveToFinder: (() -> Void)? = nil,
        isMountedInFinder: Bool = false,
        finderSyncState: DriveSyncHealthState? = nil,
        finderPendingCount: Int = 0,
        revealInFinder: ((DriveItem) -> Void)? = nil,
        openWithDefaultApp: ((DriveItem) -> Void)? = nil,
        copyPath: ((DriveItem) -> Void)? = nil
    ) {
        self.model = model
        self.title = title
        self.layout = layout
        self.openFolder = openFolder
        self.reveal = reveal
        self.openAncestor = openAncestor
        self.saveToFinder = saveToFinder
        self.isMountedInFinder = isMountedInFinder
        self.finderSyncState = finderSyncState
        self.finderPendingCount = finderPendingCount
        self.revealInFinder = revealInFinder
        self.openWithDefaultApp = openWithDefaultApp
        self.copyPath = copyPath
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let item = model.selected {
                    DriveItemDetails(
                        model: model,
                        item: item,
                        title: title,
                        layout: layout,
                        openFolder: openFolder,
                        reveal: reveal,
                        openAncestor: openAncestor,
                        isMountedInFinder: isMountedInFinder,
                        finderSyncState: finderSyncState,
                        finderPendingCount: finderPendingCount,
                        revealInFinder: revealInFinder,
                        openWithDefaultApp: openWithDefaultApp,
                        copyPath: copyPath
                    )
                    .id(DriveInspectorDocumentID(item))
                } else {
                    let allVisible = model.selection.isEmpty
                    let items = allVisible ? model.visible : model.visible.filter { model.selection.contains($0.id) }
                    let totals = DriveInspectorSummary(items)
                    HStack(spacing: 10) {
                        Image(systemName: allVisible ? "folder.fill" : "doc.on.doc.fill")
                            .font(.title)
                            .foregroundStyle(.cyan.gradient)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(allVisible ? "In This View" : "Selection").font(.headline)
                            Text(items.count == 1 ? "1 item" : "\(items.count.formatted()) items")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if items.isEmpty {
                        Text("File details will appear here when you select an item.")
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 10) {
                            DriveInfoRow("Files", totals.files.formatted())
                            DriveInfoRow("Folders", totals.folders.formatted())
                            DriveInfoRow("File size", totals.displaySize)
                            if totals.earlierVersions > 0 {
                                DriveInfoRow("Earlier versions", totals.earlierVersions.formatted())
                            }
                        }
                        if totals.folders > 0 || totals.earlierVersions > 0 {
                            Text("Size counts only the files listed here, excluding earlier versions and folder contents.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Divider()
                        if allVisible {
                            Text("Select a file to see its details and version history.")
                                .foregroundStyle(.secondary)
                            Button("Select All", systemImage: "checkmark.circle") {
                                model.selection = Set(model.visible.map(\.id))
                            }
                        } else {
                            selectionActions
                        }
                    }
                }
                if let team = model.teamDrive {
                    Divider()
                    TeamDriveInspectorSection(team: team, isEncrypted: model.isEncrypted) {
                        model.openLens(.vault)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .id(model.selected?.id)
    }

    @ViewBuilder private var selectionActions: some View {
        let selectionMutating = model.isMutatingAny(model.selection) || model.hasModalOperation
        if model.query.section == .trash {
            if !model.readOnly {
                VStack(alignment: .leading, spacing: 10) {
                    Button("Restore Selection", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
                        .disabled(selectionMutating)
                    if model.canDelete, !model.selection.isEmpty {
                        Button("Delete Permanently…", systemImage: "trash", role: .destructive) {
                            model.deletion = .items(model.selection)
                        }
                        .disabled(selectionMutating)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    if !model.readOnly {
                        batchActionButton(
                            model.selectedAreStarred ? "Unstar" : "Star",
                            systemImage: model.selectedAreStarred ? "star.slash" : "star.fill",
                            tint: model.selectedAreStarred ? .secondary : DriveTheme.starGold
                        ) {
                            model.toggleStars()
                        }
                        .disabled(selectionMutating)
                    }
                    if let saveToFinder {
                        batchActionButton("Save", systemImage: "square.and.arrow.down") {
                            saveToFinder()
                        }
                        .help("Save selected items to Finder")
                    }
                    batchActionButton("Back Up", systemImage: "lock.doc") {
                        model.backUpSelection(model.selection)
                    }
                    .help("Back up selected items")
                    if !model.readOnly {
                        batchActionButton("Trash", systemImage: "trash", role: .destructive) {
                            model.trashOrRestore()
                        }
                        .disabled(selectionMutating)
                        .help("Move selected items to Trash")
                    }
                }
                .padding(6)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
                )

                if !model.readOnly {
                    if model.canAdd {
                        Button("New Folder with Selection…", systemImage: "folder.badge.plus") {
                            model.prepareGroup(model.selection)
                        }
                        .disabled(selectionMutating)
                    }
                    Button("Move to…", systemImage: "folder") { showMovePopover = true }
                        .disabled(selectionMutating)
                        .popover(isPresented: $showMovePopover, arrowEdge: .leading) {
                            DriveMoveTreePopover(model: model, selection: model.selection) {
                                showMovePopover = false
                            }
                        }
                }

                if model.supportsOfflinePinning {
                    let offlineState = model.offlineSelectionState(for: model.selection)
                    let isTogglingOffline = !model.togglingOfflineItemIDs.isDisjoint(with: model.selection)
                    if offlineState.totalCount > 0 {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Offline Availability")
                                .foregroundStyle(.secondary)
                            Text(offlineState.summaryText)
                                .font(.callout)
                                .monospacedDigit()
                            if isTogglingOffline {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("Updating offline state…")
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                HStack(spacing: 8) {
                                    if offlineState.canKeepOffline {
                                        Button("Keep Offline", systemImage: "pin") {
                                            model.setOfflinePinned(true, for: model.selection)
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(model.busy != nil)
                                    }
                                    if offlineState.canFreeUpSpace {
                                        Button("Free Up Space", systemImage: "icloud.and.arrow.down") {
                                            model.setOfflinePinned(false, for: model.selection)
                                        }
                                        .buttonStyle(.bordered)
                                        .disabled(model.busy != nil)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func batchActionButton(
        _ title: String,
        systemImage: String,
        tint: Color? = nil,
        role: ButtonRole? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.callout)
                    .foregroundStyle(tint ?? (role == .destructive ? Color.red : Color.primary))
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
    }
}

struct DriveItemDetails: View {
    let model: DriveBrowser
    let item: DriveItem
    let title: String
    let layout: DriveInspectorLayout
    let openFolder: (DriveItem) -> Void
    let reveal: (DriveItem) -> Void
    var openAncestor: ((UUID?) -> Void)?
    var isMountedInFinder: Bool = false
    var finderSyncState: DriveSyncHealthState?
    var finderPendingCount: Int = 0
    var revealInFinder: ((DriveItem) -> Void)?
    var openWithDefaultApp: ((DriveItem) -> Void)?
    var copyPath: ((DriveItem) -> Void)?
    @State var showingPrevious: Bool
    @State private var isTitleHovered = false
    @State private var sharedMountWarning: DriveSharedMountSyncWarning?

    init(
        model: DriveBrowser,
        item: DriveItem,
        title: String,
        layout: DriveInspectorLayout,
        openFolder: @escaping (DriveItem) -> Void,
        reveal: @escaping (DriveItem) -> Void,
        openAncestor: ((UUID?) -> Void)? = nil,
        showingPrevious: Bool = false,
        isMountedInFinder: Bool = false,
        finderSyncState: DriveSyncHealthState? = nil,
        finderPendingCount: Int = 0,
        revealInFinder: ((DriveItem) -> Void)? = nil,
        openWithDefaultApp: ((DriveItem) -> Void)? = nil,
        copyPath: ((DriveItem) -> Void)? = nil
    ) {
        self.model = model
        self.item = item
        self.title = title
        self.layout = layout
        self.openFolder = openFolder
        self.reveal = reveal
        self.openAncestor = openAncestor
        self.isMountedInFinder = isMountedInFinder
        self.finderSyncState = finderSyncState
        self.finderPendingCount = finderPendingCount
        self.revealInFinder = revealInFinder
        self.openWithDefaultApp = openWithDefaultApp
        self.copyPath = copyPath
        _showingPrevious = State(initialValue: showingPrevious)
    }

    private var previous: DriveVersion? {
        guard let version = item.versions.dropLast().last, DriveTextPreview.supports(item, version: version) else { return nil }
        return version
    }

    private var isRenamingInInspector: Bool {
        model.inlineRename == DriveInlineRename(itemID: item.id, surface: .inspector)
    }

    var body: some View {
        let trash = model.query.section == .trash
        let itemMutating = model.isMutating(item.id) || model.hasModalOperation
        HStack(spacing: 10) {
            DriveIcon(item: item, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                if isRenamingInInspector {
                    DriveInlineNameField(model: model, item: item, font: .headline)
                } else if model.canInlineRename(item) {
                    Text(item.name)
                        .font(.headline)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .padding(.horizontal, isTitleHovered ? 4 : 0)
                        .padding(.vertical, 1)
                        .background(
                            isTitleHovered ? Color.secondary.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .onHover { isTitleHovered = $0 }
                        .onTapGesture {
                            model.beginInlineRename(item, surface: .inspector)
                        }
                        .help("Click to rename “\(item.name)”")
                } else {
                    Text(item.name).font(.headline).textSelection(.enabled)
                        .lineLimit(3).truncationMode(.middle).help(item.name)
                }
                Text(model.catalogIndex.typeLabel(for: item)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if !model.readOnly && !trash {
                Button {
                    model.toggleStars()
                } label: {
                    Image(systemName: item.starred ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(item.starred ? DriveTheme.starGold : Color.secondary)
                        .frame(width: 24, height: 28)
                }
                .buttonStyle(.plain)
                .disabled(itemMutating)
                .help(item.starred ? "Remove from Starred" : "Add to Starred")
                .accessibilityLabel(item.starred ? "Remove from Starred" : "Add to Starred")
            }
        }
        let source = DriveTextPreview.localSource(for: item, in: model)
        let placement = layout.currentActions(hasTextPreview: source != nil, showingPrevious: showingPrevious)
        if let disk = source, let current = item.current {
            VStack(spacing: 8) {
                if previous != nil {
                    Picker("Preview version", selection: $showingPrevious) {
                        Text("Current").tag(false)
                        Text("Previous").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                }
                if placement == .beforePreview {
                    currentActions
                }
                let version = showingPrevious ? previous ?? current : current
                DriveExcerpt(disk: disk, version: version, lineLimit: layout.excerptLineLimit)
                    .id(version)
                if !DriveTextPreview.comparisonHistory(for: item).isEmpty {
                    Button("Compare Versions…", systemImage: "arrow.left.arrow.right") { model.dialog = .compare(item) }
                        .help("See the changes in this local document without restoring a version")
                }
            }
        } else if !trash {
            previewStage
        }
        if !trash {
            actions(showCurrent: placement == .belowPreview)
        } else if !model.readOnly {
            VStack(alignment: .leading, spacing: 10) {
                Button("Restore", systemImage: "arrow.uturn.backward") { model.trashOrRestore() }
                    .disabled(itemMutating)
                if model.canDelete {
                    Button("Delete Permanently…", systemImage: "trash", role: .destructive) {
                        model.deletion = .items([item.id])
                    }
                    .disabled(itemMutating)
                }
            }
        }
        Divider()
        VStack(spacing: 10) {
            if item.isFolder {
                let counts = model.catalogIndex.counts(in: item.id)
                DriveInfoRow("Files", counts.files.formatted())
                DriveInfoRow("Folders", counts.folders.formatted())
            } else {
                DriveInfoRow("Current size", item.displaySize)
                if !model.readOnly && !trash {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("Versions").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button {
                            model.dialog = .versions(item)
                        } label: {
                            HStack(spacing: 4) {
                                Text(item.versions.count.formatted()).monospacedDigit()
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Open Version History")
                        .accessibilityLabel("Version History, \(item.versions.count.formatted())")
                    }
                } else {
                    DriveInfoRow("Versions", item.versions.count.formatted())
                }
            }
            DriveInfoRow("Created", item.created.formatted(date: .abbreviated, time: .omitted))
            DriveInfoRow("Modified", item.modified.formatted(date: .abbreviated, time: .omitted))
        }
        Divider()
        sharingAndEncryptionSection
        Divider()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Location").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let copyPath {
                    Button {
                        copyPath(item)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy Path (⌥⌘C)")
                    .accessibilityLabel("Copy Path")
                }
            }
            ancestorBreadcrumbs
            if isMountedInFinder {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Finder").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(finderStatusSummary)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(finderStatusColor)
                }
                .padding(.top, 2)
            }
            if !trash && model.query.showsLocation {
                Button("Show in Folder", systemImage: "folder") { reveal(item) }.buttonStyle(.link)
            }
        }
        if model.supportsOfflinePinning && !trash {
            Divider()
            offlineAvailabilitySection
        }
    }

    private func offlineStatusText(availability: DriveOfflineAvailability, isPendingUpload: Bool) -> String {
        switch availability {
        case .pinned:
            return isMountedInFinder ? "Pinned Offline · Synced with Finder" : "Pinned Offline"
        case .cached:
            return isPendingUpload ? "Cached Locally · Upload pending" : "Cached Locally"
        case .cloudOnly:
            return "Cloud Only"
        }
    }

    @ViewBuilder
    private var offlineAvailabilitySection: some View {
        let availability = model.offlineAvailability(for: item)
        let isPendingUpload = model.isItemPendingUpload(item)
        let isToggling = model.togglingOfflineItemIDs.contains(item.id)
        let statusText = offlineStatusText(availability: availability, isPendingUpload: isPendingUpload)

        VStack(alignment: .leading, spacing: 8) {
            Text("Offline Availability").foregroundStyle(.secondary)
            Text(statusText)
                .font(.callout)
                .foregroundStyle(availability == .cloudOnly ? .secondary : .primary)
            if isToggling {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Updating offline state…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 8) {
                    if availability != .pinned {
                        Button("Keep Offline", systemImage: "pin") {
                            model.setOfflinePinned(true, for: item)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy != nil)
                    }
                    if availability != .cloudOnly && model.offlineStatus != nil {
                        Button("Free Up Space", systemImage: "icloud.and.arrow.down") {
                            model.setOfflinePinned(false, for: item)
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.busy != nil || isPendingUpload)
                        .help(
                            isPendingUpload
                                ? "Sync pending local changes before freeing local space"
                                : "Remove local copy while keeping this item in the cloud"
                        )
                    }
                }
            }
        }
    }

    private var finderStatusSummary: String {
        switch finderSyncState {
        case .conflict: "Conflict"
        case .vaultLocked: "Unlock needed"
        case .authRequired: "Sign in needed"
        case .syncing: finderPendingCount > 0 ? "Syncing · \(finderPendingCount)" : "Syncing"
        case .pendingUpload: finderPendingCount > 0 ? "Pending · \(finderPendingCount)" : "Pending"
        case .paused: "Sync paused"
        case .offline: "Offline"
        case .limited: "Waiting for server"
        case .error: "Sync error"
        case .upToDate, .none: "Mounted"
        }
    }

    private var finderStatusColor: Color {
        switch finderSyncState {
        case .conflict, .vaultLocked, .authRequired: DriveTheme.conflictAmber
        case .error: DriveTheme.destructiveRed
        case .syncing, .pendingUpload: DriveTheme.systemAccent
        case .upToDate: DriveTheme.encryptedGreen
        case .paused, .offline, .limited, .none: .secondary
        }
    }

    @ViewBuilder
    private var sharingAndEncryptionSection: some View {
        let mount = item.sharedMount
        let isServerReadableLegacyShare = model.readOnly && model.teamDrive == nil && mount == nil
        let isLocalLibrary = model.account == nil && model.teamDrive == nil
        let privacyStatus = DriveInspectorPrivacyStatus.resolve(
            isLocalLibrary: isLocalLibrary,
            isReadOnlyLegacyShare: isServerReadableLegacyShare,
            sharedMountEncrypted: mount?.isEncrypted,
            driveIsEncrypted: model.isEncrypted
        )

        VStack(alignment: .leading, spacing: 8) {
            Text("Sharing & Privacy").foregroundStyle(.secondary)
            if let mount {
                DriveInfoRow("Sharing", "Shared · \(mount.memberCount) \(mount.memberCount == 1 ? "person" : "people")")
                DriveInfoRow("Your role", mount.role.label)
            } else if isServerReadableLegacyShare {
                DriveInfoRow("Sharing", "Shared copy (read only)")
            } else {
                DriveInfoRow("Sharing", "Not shared")
            }

            HStack(spacing: 6) {
                Label(privacyStatus.label, systemImage: privacyStatus.symbolName)
                    .font(.callout)
                    .foregroundStyle(privacyColor(for: privacyStatus))
                Spacer(minLength: 0)
            }

            if !model.readOnly && model.account != nil && model.teamDrive == nil && model.remoteStorage is DriveV3Storage {
                if item.isSharedFolder {
                    if let warning = sharedMountWarning {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: warning.isSecurityHalt ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(warning.isSecurityHalt ? DriveTheme.destructiveRed : DriveTheme.conflictAmber)
                                .padding(.top, 2)
                            Text(warning.message)
                                .font(.caption)
                                .foregroundStyle(warning.isSecurityHalt ? DriveTheme.destructiveRed : DriveTheme.conflictAmber)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Button("Manage Shared Folder…", systemImage: "person.2") {
                        model.dialog = .manageSharedFolder(item)
                    }
                    .buttonStyle(.link)
                } else if item.isFolder && canShareAsEncryptedFolder(item) {
                    Button("Share Folder…", systemImage: "folder.badge.person.crop") {
                        model.dialog = .shareFolder(item)
                    }
                    .buttonStyle(.link)
                }
            }
        }
        .task(id: item.id) {
            guard item.isSharedFolder, let v3 = model.remoteStorage as? DriveV3Storage else {
                sharedMountWarning = nil
                return
            }
            sharedMountWarning = await v3.sharedMountWarnings()[item.id]
        }
    }

    private func canShareAsEncryptedFolder(_ folder: DriveItem) -> Bool {
        guard folder.kind == .folder, folder.trashedAt == nil else { return false }
        let items = model.catalog.items
        var cursor = folder.parent
        var steps = 0
        while let parentID = cursor, steps <= DriveFormat.maximumDepth + 2 {
            if items[parentID]?.isSharedFolder == true { return false }
            cursor = items[parentID]?.parent
            steps += 1
        }
        var queue = [folder.id]
        var visited: Set<UUID> = [folder.id]
        while !queue.isEmpty {
            let current = queue.removeFirst()
            for child in items.values where child.parent == current && child.trashedAt == nil {
                if child.isSharedFolder { return false }
                if child.isFolder && visited.insert(child.id).inserted {
                    queue.append(child.id)
                }
            }
        }
        return true
    }

    @ViewBuilder
    private var previewStage: some View {
        let canRenderThumbnail = model.allowsAutomaticThumbnails && DriveThumbnails.supports(item)
        let canOptIntoRemotePreviews = !model.vaultLocked && model.isRemoteOnlyStorage
            && !model.fetchRemoteThumbnails && DriveThumbnails.supports(item)
        VStack(spacing: 8) {
            Button {
                if item.isFolder {
                    openFolder(item)
                } else if item.fileExtension == DriveArchive.fileExtension {
                    model.dialog = .openBackup(item)
                } else {
                    model.requestQuickLook(item)
                }
            } label: {
                Group {
                    if canRenderThumbnail {
                        DriveAdaptiveThumbnail(model: model, item: item, size: 112)
                    } else {
                        DriveIcon(item: item, size: 56)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(minHeight: canRenderThumbnail ? 124 : 88)
                .padding(12)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.separator.opacity(0.6), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(
                item.isFolder
                    ? "Open folder"
                    : (item.fileExtension == DriveArchive.fileExtension ? "Verify or restore backup" : "Open inline preview")
            )

            if canOptIntoRemotePreviews {
                Button("Load Previews", systemImage: "photo") {
                    model.fetchRemoteThumbnails = true
                }
                .buttonStyle(.link)
                .font(.callout)
                .help("Fetch thumbnails for files in this remote drive")
            }
        }
    }

    @ViewBuilder
    private var ancestorBreadcrumbs: some View {
        if let openAncestor {
            let ancestors = model.catalogIndex.ancestors(of: item)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    Button(title) {
                        openAncestor(nil)
                    }
                    .buttonStyle(.link)
                    .lineLimit(1)
                    ForEach(ancestors) { ancestor in
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Button(ancestor.name) {
                            openAncestor(ancestor.id)
                        }
                        .buttonStyle(.link)
                        .lineLimit(1)
                    }
                }
            }
        } else {
            let parentPath = model.catalogIndex.parentLocationPath(for: item)
            Text(parentPath.isEmpty ? title : "\(title)  ›  \(parentPath)")
                .textSelection(.enabled)
        }
    }

    private func privacyColor(for status: DriveInspectorPrivacyStatus) -> Color {
        switch status {
        case .localOnly: .secondary
        case .encrypted: DriveTheme.encryptedGreen
        case .serverReadable: DriveTheme.conflictAmber
        }
    }

    private var currentActions: some View {
        HStack(spacing: 8) {
            Button("Quick Look", systemImage: "eye") { model.requestQuickLook(item) }
            if item.canEditText && !model.readOnly {
                Button("Edit Text…", systemImage: "pencil") { model.requestEdit(item) }
            }
        }
    }

    @ViewBuilder
    private var finderInteropLinks: some View {
        HStack(spacing: 12) {
            if !item.isFolder, item.fileExtension != DriveArchive.fileExtension, let openWithDefaultApp {
                Button("Open With…", systemImage: "arrow.up.forward.app") {
                    openWithDefaultApp(item)
                }
                .buttonStyle(.link)
                .help("Open in default macOS app (⌘O)")
            }
            if let revealInFinder {
                Button(
                    isMountedInFinder ? "Reveal in Finder" : "Save to Finder…",
                    systemImage: isMountedInFinder ? "folder" : "square.and.arrow.down"
                ) {
                    revealInFinder(item)
                }
                .buttonStyle(.link)
                .help(isMountedInFinder ? "Reveal in Finder (⇧⌘R)" : "Save a copy to Finder (⇧⌘R)")
            }
        }
    }

    @ViewBuilder private func actions(showCurrent: Bool) -> some View {
        if item.isFolder {
            VStack(alignment: .leading, spacing: 8) {
                Button("Open Folder", systemImage: "folder") { openFolder(item) }
                if isMountedInFinder, let revealInFinder {
                    Button("Reveal in Finder", systemImage: "arrow.up.forward.square") {
                        revealInFinder(item)
                    }
                    .buttonStyle(.link)
                    .help("Reveal in Finder (⇧⌘R)")
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if item.fileExtension == DriveArchive.fileExtension {
                    Button("Verify or Restore…", systemImage: "lock.open") { model.dialog = .openBackup(item) }
                } else if showCurrent {
                    currentActions
                }
                if openWithDefaultApp != nil || revealInFinder != nil {
                    finderInteropLinks
                }
                if !model.readOnly {
                    Button("Version History…", systemImage: "clock.arrow.circlepath") { model.openVersionHistory(item) }
                        .buttonStyle(.link)
                        .help("Compare revisions, save an earlier version to Finder, or restore it as a new version")
                }
            }
        }
    }
}

private struct DriveExcerpt: View {
    let disk: DiskDriveStorage
    let version: DriveVersion
    let lineLimit: Int
    @State private var preview: DriveTextPreview?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if loading {
                ProgressView().controlSize(.small)
            } else if let preview, !preview.text.isEmpty {
                Text(verbatim: preview.text)
                    .font(.callout.monospaced())
                    .lineLimit(lineLimit)
                    .textSelection(.enabled)
            } else {
                Text(preview == nil ? "Preview unavailable" : "Empty document")
                    .foregroundStyle(.secondary)
            }
            Text(version.date.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
        .task {
            let result = await disk.inspectorPreview(version)
            guard !Task.isCancelled else { return }
            preview = result
            loading = false
        }
    }
}

private struct TeamDriveInspectorSection: View {
    let team: TeamDriveMetadata
    let isEncrypted: Bool
    let openEncryption: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "person.3.fill")
                    .foregroundStyle(.secondary)
                Text("Team Shared Drive")
                    .font(.headline)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Group Authority DID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(team.groupDID)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            if let handle = team.groupHandle, !handle.isEmpty {
                DriveInfoRow("Group", "@\(handle)")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Space URI")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(team.spaceURI)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            DriveInfoRow("Visibility", team.publicRead ? "Public Read" : "Private (org.atgrp.policy)")

            VStack(alignment: .leading, spacing: 6) {
                Text("Role Grants (org.atgrp.policy)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if team.roleGrants.isEmpty {
                    Text("No active role grants")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    ForEach(team.roleGrants, id: \.role) { grant in
                        HStack(spacing: 6) {
                            Text(grant.role)
                                .font(.callout.weight(.medium))
                            Spacer(minLength: 0)
                            Text(roleAccessLabel(grant))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                Label(
                    isEncrypted ? "Labyrinth E2EE Active" : "Labyrinth Vault Required",
                    systemImage: isEncrypted ? "lock.shield.fill" : "lock.slash"
                )
                .font(.callout)
                .foregroundStyle(isEncrypted ? Color.green : Color.orange)
                Spacer(minLength: 0)
                Button("Details…", action: openEncryption)
                    .buttonStyle(.link)
            }
        }
    }

    private func roleAccessLabel(_ grant: SpaceGroupRoleGrant) -> String {
        switch (grant.read, grant.write) {
        case (true, true): return "Read & Write"
        case (true, false): return "Read Only"
        case (false, true): return "Write Only"
        case (false, false):
            return grant.permissions.isEmpty ? "No access" : grant.permissions.joined(separator: ", ")
        }
    }
}
