import AppKit
import SwiftUI

// MARK: - Shared Inline Lens Header Bar

struct DriveWorkspaceLensHeaderBar: View {
    @Bindable var model: DriveBrowser
    let activeLens: DriveWorkspaceLens
    let location: String
    var selectLens: ((DriveWorkspaceLens) -> Void)?
    let close: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button {
                close()
            } label: {
                Label("Back to Files", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Return to file browser (Esc)")

            Spacer(minLength: 8)

            lensSwitcher

            Spacer(minLength: 8)

            trailingActions
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .background(DriveTheme.workspaceCanvas)
    }

    private func switchToLens(_ lens: DriveWorkspaceLens) {
        if let selectLens {
            selectLens(lens)
        } else {
            model.openLens(lens)
        }
    }

    private var lensSwitcher: some View {
        HStack(spacing: 2) {
            if model.supportsSyncAndVaultLenses {
                lensTabButton(title: "Offline Sync", isSelected: activeLens == .offlineSync) {
                    switchToLens(.offlineSync)
                }
            }
            if model.supportsVaultLens {
                lensTabButton(title: "Labyrinth Vault", isSelected: activeLens == .vault) {
                    switchToLens(.vault)
                }
            }
            if model.supportsSyncAndVaultLenses && model.rolledBack {
                lensTabButton(title: "Server Repair", isSelected: false, tint: DriveTheme.conflictAmber) {
                    model.openServerRollbackRepair()
                }
            }
            lensTabButton(title: "Storage", isSelected: activeLens == .storage) {
                switchToLens(.storage)
            }
        }
        .padding(3)
        .background(DriveTheme.elevatedControlFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func lensTabButton(
        title: String,
        isSelected: Bool,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .fill(isSelected ? DriveTheme.inputSurface.opacity(0.95) : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .strokeBorder(isSelected ? DriveTheme.hairlineDivider : Color.clear, lineWidth: 1)
                )
                .foregroundStyle(isSelected ? Color.primary : (tint ?? Color.secondary))
        }
        .buttonStyle(.plain)
        .disabled(isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var trailingActions: some View {
        HStack(spacing: 10) {
            if let busy = model.busy {
                ProgressView(busy)
                    .controlSize(.small)
                    .font(.caption)
            }
            switch activeLens {
            case .offlineSync:
                if model.offlineConflict {
                    Button {
                        model.openOfflineConflicts()
                    } label: {
                        Label("Resolve Conflicts…", systemImage: "exclamationmark.icloud")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                } else if model.offlineStatus != nil {
                    Button {
                        model.sync()
                    } label: {
                        Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                    .help("Sync \(location) with your server now")
                } else {
                    Button {
                        model.sync(enable: true)
                    } label: {
                        Label("Keep Offline", systemImage: "icloud.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                    .help("Keep \(location) available offline on this Mac")
                }
            case .vault:
                if model.isEncrypted {
                    Label("Encrypted", systemImage: "lock.shield.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(DriveTheme.encryptedGreen)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(DriveTheme.encryptedGreen.opacity(0.12), in: Capsule())
                } else {
                    Label("Not Encrypted", systemImage: "lock.open")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                }
            case .storage:
                EmptyView()
            }
        }
    }
}

// MARK: - Inline Offline Sync Lens

struct DriveOfflineSyncLensView: View {
    enum AvailabilityFilter: String, CaseIterable, Identifiable, Sendable {
        case all = "All"
        case pinned = "Pinned"
        case cached = "Cached"
        case cloudOnly = "Cloud Only"

        var id: String { rawValue }
    }

    struct DerivedState: Sendable {
        struct FilterKey: Equatable, Sendable {
            let pinnedIDs: Set<UUID>
            let cachedIDs: Set<UUID>
            let availability: AvailabilityFilter
            let query: String
        }

        private(set) var loadedCatalogVersion: UInt64?
        private(set) var sortedActiveItems: [DriveItem] = []
        private(set) var folderSizes: [UUID: Int64] = [:]
        private(set) var effectivePinnedIDs: Set<UUID> = []
        private(set) var visibleItems: [DriveItem] = []
        private(set) var totalPinnedCount = 0
        private(set) var totalCachedCount = 0
        private(set) var totalCloudOnlyCount = 0
        private var catalogIndex: DriveCatalogIndex = .empty
        private var lastFilterKey: FilterKey?

        /// Rebuilds the sorted active list, folder sizes, filtered subset, and summary counts
        /// only when `version` differs from the currently cached catalog snapshot.
        /// Returns `true` when a full catalog sort and folder-size rebuild occurred.
        @discardableResult
        mutating func syncCatalog(
            version: UInt64,
            index: DriveCatalogIndex,
            pinnedIDs: Set<UUID>,
            cachedIDs: Set<UUID> = [],
            availability: AvailabilityFilter,
            query: String
        ) -> Bool {
            guard loadedCatalogVersion != version else {
                syncFilter(pinnedIDs: pinnedIDs, cachedIDs: cachedIDs, availability: availability, query: query)
                return false
            }
            catalogIndex = index
            sortedActiveItems = DriveOfflineSyncLensView.sortedActiveItems(in: index)
            folderSizes = DriveOfflineSyncLensView.folderLogicalSizes(in: index)
            loadedCatalogVersion = version
            lastFilterKey = nil
            syncFilter(pinnedIDs: pinnedIDs, cachedIDs: cachedIDs, availability: availability, query: query)
            return true
        }

        /// Recomputes filtered visible items and summary counts from cached `sortedActiveItems`
        /// without re-sorting the catalog or recomputing folder sizes.
        /// Returns `true` when filtered items and counts were recomputed.
        @discardableResult
        mutating func syncFilter(
            pinnedIDs: Set<UUID>,
            cachedIDs: Set<UUID> = [],
            availability: AvailabilityFilter,
            query: String
        ) -> Bool {
            guard loadedCatalogVersion != nil else { return false }
            let key = FilterKey(pinnedIDs: pinnedIDs, cachedIDs: cachedIDs, availability: availability, query: query)
            guard lastFilterKey != key else { return false }
            let resolvedPinnedIDs = DriveOfflineSyncLensView.effectivePinnedIDs(
                for: sortedActiveItems,
                pinnedIDs: pinnedIDs,
                in: catalogIndex
            )
            effectivePinnedIDs = resolvedPinnedIDs
            visibleItems = DriveOfflineSyncLensView.filterItems(
                sortedActiveItems,
                pinnedIDs: resolvedPinnedIDs,
                cachedIDs: cachedIDs,
                availability: availability,
                query: query
            )
            var pinnedCount = 0
            var cachedCount = 0
            for item in sortedActiveItems {
                if resolvedPinnedIDs.contains(item.id) {
                    pinnedCount += 1
                } else if cachedIDs.contains(item.id) {
                    cachedCount += 1
                }
            }
            totalPinnedCount = pinnedCount
            totalCachedCount = cachedCount
            totalCloudOnlyCount = max(0, sortedActiveItems.count - pinnedCount - cachedCount)
            lastFilterKey = key
            return true
        }

        mutating func clear() {
            guard loadedCatalogVersion != nil else { return }
            loadedCatalogVersion = nil
            catalogIndex = .empty
            sortedActiveItems = []
            folderSizes = [:]
            effectivePinnedIDs = []
            visibleItems = []
            totalPinnedCount = 0
            totalCachedCount = 0
            totalCloudOnlyCount = 0
            lastFilterKey = nil
        }
    }

    private struct CatalogRefreshKey: Equatable {
        let modelID: ObjectIdentifier
        let isOfflineEnabled: Bool
        let catalogVersion: UInt64
    }

    private struct FilterRefreshKey: Equatable {
        let filterText: String
        let availabilityFilter: AvailabilityFilter
        let pinnedIDs: Set<UUID>
        let cachedIDs: Set<UUID>
    }

    @Bindable var model: DriveBrowser
    let location: String
    var selectLens: ((DriveWorkspaceLens) -> Void)?
    let close: () -> Void
    let reveal: (DriveItem) -> Void

    @Environment(DriveFinderController.self) private var finderController: DriveFinderController?
    @State private var filterText = ""
    @State private var availabilityFilter: AvailabilityFilter = .all
    @State private var confirmingRemoveOffline = false
    @State private var derivedState = DerivedState()

    private var isMountedInFinder: Bool {
        if let finderController, !finderController.isDisabled {
            if let teamURI = model.teamDrive?.spaceURI {
                return finderController.isTeamDriveMountedInFinder(teamURI)
            }
            if let accountID = model.account?.id {
                return finderController.isAccountMountedInFinder(accountID)
            }
        }
        return model.isMountedInFinder
    }

    /// Precomputes recursive logical byte totals for every non-trashed folder in O(N) time.
    nonisolated static func folderLogicalSizes(in catalog: DriveCatalog) -> [UUID: Int64] {
        var totals: [UUID: Int64] = [:]
        for item in catalog.items.values where !item.isFolder && !catalog.isTrashed(item) {
            let bytes = item.current?.size ?? 0
            guard bytes > 0 else { continue }
            var cursor = item.parent
            var visited: Set<UUID> = []
            while let parentID = cursor, visited.insert(parentID).inserted {
                totals[parentID, default: 0] += bytes
                cursor = catalog.items[parentID]?.parent
            }
        }
        return totals
    }

    /// Precomputes recursive logical byte totals for every non-trashed folder from pre-indexed active files and ancestor chains.
    nonisolated static func folderLogicalSizes(in index: DriveCatalogIndex) -> [UUID: Int64] {
        var totals: [UUID: Int64] = [:]
        for item in index.activeFiles {
            let bytes = item.current?.size ?? 0
            guard bytes > 0 else { continue }
            for ancestor in index.ancestors(of: item) {
                totals[ancestor.id, default: 0] += bytes
            }
        }
        return totals
    }

    /// Returns all active (non-trashed) items sorted folders-first, then by name with UUID tie-breaker.
    nonisolated static func sortedActiveItems(in index: DriveCatalogIndex) -> [DriveItem] {
        index.activeItems.sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
        }
    }

    /// Pure filtering helper used by `DriveOfflineSyncLensView` and unit tests so totals stay accurate under search/filter pills.
    nonisolated static func filterItems(
        _ items: [DriveItem],
        pinnedIDs: Set<UUID>,
        cachedIDs: Set<UUID> = [],
        availability: AvailabilityFilter,
        query: String
    ) -> [DriveItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return items.filter { item in
            switch availability {
            case .all: break
            case .pinned: guard pinnedIDs.contains(item.id) else { return false }
            case .cached: guard !pinnedIDs.contains(item.id) && cachedIDs.contains(item.id) else { return false }
            case .cloudOnly: guard !pinnedIDs.contains(item.id) && !cachedIDs.contains(item.id) else { return false }
            }
            if trimmed.isEmpty { return true }
            return item.name.localizedStandardContains(trimmed)
        }
    }

    /// Resolves effective pinned item IDs (including items inheriting pin state from an ancestor folder) using pre-indexed ancestors.
    nonisolated static func effectivePinnedIDs(
        for items: [DriveItem],
        pinnedIDs: Set<UUID>,
        in index: DriveCatalogIndex
    ) -> Set<UUID> {
        guard !pinnedIDs.isEmpty else { return [] }
        var resolved: Set<UUID> = []
        for item in items where pinnedIDs.contains(item.id) || index.ancestors(of: item).contains(where: { pinnedIDs.contains($0.id) }) {
            resolved.insert(item.id)
        }
        return resolved
    }

    private var catalogRefreshKey: CatalogRefreshKey {
        let modelID = ObjectIdentifier(model)
        guard model.offlineStatus != nil else {
            return CatalogRefreshKey(modelID: modelID, isOfflineEnabled: false, catalogVersion: 0)
        }
        return CatalogRefreshKey(
            modelID: modelID,
            isOfflineEnabled: true,
            catalogVersion: model.catalogVersion
        )
    }

    private var filterRefreshKey: FilterRefreshKey {
        guard model.offlineStatus != nil else {
            return FilterRefreshKey(filterText: "", availabilityFilter: .all, pinnedIDs: [], cachedIDs: [])
        }
        return FilterRefreshKey(
            filterText: filterText,
            availabilityFilter: availabilityFilter,
            pinnedIDs: model.pinnedOfflineItemIDs,
            cachedIDs: model.cachedOfflineItemIDs
        )
    }

    private var isFiltered: Bool {
        availabilityFilter != .all || !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            DriveWorkspaceLensHeaderBar(
                model: model,
                activeLens: .offlineSync,
                location: location,
                selectLens: selectLens,
                close: close
            )
            Divider()

            GeometryReader { geo in
                let showVaultInspector = model.isEncrypted && geo.size.width >= 860
                HStack(spacing: 0) {
                    mainOfflineSurface
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showVaultInspector {
                        Divider()
                        LabyrinthVaultInspectorStrip(model: model, location: location)
                            .frame(width: 276)
                            .frame(maxHeight: .infinity)
                    }
                }
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .onAppear {
            model.refreshOfflineAvailability()
        }
        .onChange(of: model.offlineStatus) { _, _ in
            confirmingRemoveOffline = false
            model.refreshOfflineAvailability()
        }
        .onChange(of: catalogRefreshKey, initial: true) { oldKey, newKey in
            if oldKey.modelID != newKey.modelID {
                derivedState.clear()
            }
            if newKey.isOfflineEnabled {
                derivedState.syncCatalog(
                    version: newKey.catalogVersion,
                    index: model.catalogIndex,
                    pinnedIDs: model.pinnedOfflineItemIDs,
                    cachedIDs: model.cachedOfflineItemIDs,
                    availability: availabilityFilter,
                    query: filterText
                )
            } else {
                derivedState.clear()
            }
        }
        .onChange(of: filterRefreshKey) { _, key in
            guard model.offlineStatus != nil else { return }
            derivedState.syncFilter(
                pinnedIDs: key.pinnedIDs,
                cachedIDs: key.cachedIDs,
                availability: key.availabilityFilter,
                query: key.filterText
            )
        }
        .onExitCommand { close() }
    }

    @ViewBuilder
    private var mainOfflineSurface: some View {
        if let status = model.offlineStatus {
            let allCount = derivedState.sortedActiveItems.count
            let visibleItems = derivedState.visibleItems
            let folderSizes = derivedState.folderSizes

            VStack(spacing: 0) {
                offlineSummaryBar(
                    status: status,
                    totalCount: allCount,
                    visibleCount: visibleItems.count,
                    pinnedCount: derivedState.totalPinnedCount,
                    cachedCount: derivedState.totalCachedCount,
                    cloudOnlyCount: derivedState.totalCloudOnlyCount
                )
                Divider()

                if confirmingRemoveOffline {
                    removeOfflineConfirmationStrip
                    Divider()
                }

                if model.offlineConflict {
                    offlineConflictInlineNotice
                    Divider()
                }

                offlineTableHeader
                Divider()

                if derivedState.loadedCatalogVersion == nil {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if visibleItems.isEmpty {
                    ContentUnavailableView {
                        Label(
                            !isFiltered ? "No files in \(location)" : "No matching files",
                            systemImage: !isFiltered ? "icloud" : "line.3.horizontal.decrease.circle"
                        )
                    } description: {
                        Text(
                            !isFiltered
                                ? "Files added to \(location) will appear here with per-item offline pin and evict controls."
                                : "No items match the current offline filter. Clear the filter to view all \(allCount.formatted()) items."
                        )
                    } actions: {
                        if isFiltered {
                            Button("Show All Items") {
                                filterText = ""
                                availabilityFilter = .all
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                                if index > 0 {
                                    Divider().padding(.leading, 48)
                                }
                                let availability: DriveOfflineAvailability = if derivedState.effectivePinnedIDs.contains(item.id) {
                                    .pinned
                                } else if model.cachedOfflineItemIDs.contains(item.id) {
                                    .cached
                                } else {
                                    .cloudOnly
                                }
                                DriveOfflineSyncRowView(
                                    item: item,
                                    catalogIndex: model.catalogIndex,
                                    availability: availability,
                                    isToggling: model.togglingOfflineItemIDs.contains(item.id),
                                    isPendingUpload: availability == .cached && model.isItemPendingUpload(item),
                                    isEncrypted: model.isEncrypted,
                                    isBusy: model.busy != nil,
                                    lastSync: status.lastSync,
                                    itemSize: item.isFolder ? (folderSizes[item.id] ?? 0) : (item.current?.size ?? 0),
                                    reveal: { reveal(item) },
                                    setPinned: { newValue in
                                        model.setOfflinePinned(newValue, for: item)
                                    }
                                )
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        } else {
            enableOfflineView
        }
    }

    private func offlineSummaryBar(
        status: DriveReplica.Status,
        totalCount: Int,
        visibleCount: Int,
        pinnedCount: Int,
        cachedCount: Int,
        cloudOnlyCount: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Label(
                            status.pending ? "Changes pending on this Mac" : "Up to date on this Mac",
                            systemImage: status.pending ? "arrow.triangle.2.circlepath.circle.fill" : "checkmark.circle.fill"
                        )
                        .font(.headline)
                        .foregroundStyle(status.pending ? DriveTheme.conflictAmber : DriveTheme.encryptedGreen)

                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text("Last synced \(status.lastSync.formatted(date: .abbreviated, time: .shortened))")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Text(
                        isFiltered
                            ? "Showing \(visibleCount.formatted()) of \(totalCount.formatted()) items · \(pinnedCount.formatted()) pinned offline"
                            : "\(pinnedCount.formatted()) of \(totalCount.formatted()) items pinned offline · Toggle individual items to pin or evict cached data."
                    )
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                Button("Check & Repair") {
                    model.verifyOfflineFiles()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.busy != nil)
                .help("Verify offline file contents and download missing or damaged parts")

                Button("Remove Offline Copy…", role: .destructive) {
                    confirmingRemoveOffline.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(status.pending || model.offlineConflict || model.busy != nil)
                .help(status.pending
                      ? "Sync pending local changes before removing the offline copy"
                      : "Move this Mac’s offline copy to Finder Trash while keeping files on the server")
            }

            HStack(spacing: 8) {
                filterPill(.all, count: totalCount)
                filterPill(.pinned, count: pinnedCount)
                filterPill(.cached, count: cachedCount)
                filterPill(.cloudOnly, count: cloudOnlyCount)

                Spacer(minLength: 12)

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Filter items", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(.callout)
                        .frame(width: 152)
                    if !filterText.isEmpty {
                        Button("Clear", systemImage: "xmark.circle.fill") { filterText = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(DriveTheme.elevatedControlFill, in: .capsule)
                .overlay(
                    Capsule()
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func filterPill(_ filter: AvailabilityFilter, count: Int) -> some View {
        let selected = availabilityFilter == filter
        return Button {
            availabilityFilter = filter
        } label: {
            HStack(spacing: 5) {
                Text(filter.rawValue)
                Text("\(count.formatted())")
                    .monospacedDigit()
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
            }
            .font(.caption.weight(selected ? .semibold : .medium))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(selected ? DriveTheme.selectionFill : DriveTheme.subtleSurfaceFill)
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? DriveTheme.systemAccent.opacity(0.6) : DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var removeOfflineConfirmationStrip: some View {
        HStack(spacing: 12) {
            Image(systemName: "trash")
                .foregroundStyle(DriveTheme.destructiveRed)
            VStack(alignment: .leading, spacing: 2) {
                Text(isMountedInFinder ? "Unmount from Finder and remove offline copy?" : "Remove this offline copy?")
                    .font(.callout.weight(.semibold))
                Text(
                    isMountedInFinder
                        ? "Finder uses the same local replica for \(location). ATProtoDrive will unmount it from Finder first, then move the offline copy to Finder Trash."
                        : "The files in your personal Space will stay on the server. You’ll need a connection to open \(location)."
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Cancel") {
                confirmingRemoveOffline = false
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(isMountedInFinder ? "Unmount from Finder and Move to Trash" : "Move to Finder Trash", role: .destructive) {
                confirmingRemoveOffline = false
                model.stopKeepingOffline(unmountFromFinder: isMountedInFinder)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
            .disabled(model.busy != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(DriveTheme.destructiveRed.opacity(0.08))
    }

    private var offlineConflictInlineNotice: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.icloud")
                .foregroundStyle(DriveTheme.conflictAmber)
            let count = model.offlineConflicts.count
            Text(count > 0
                 ? (count == 1 ? "1 item has conflicting changes between this Mac and the server." : "\(count) items have conflicting changes between this Mac and the server.")
                 : "The server and this Mac have incompatible catalog changes. Sync has paused to keep both copies intact.")
                .font(.callout)
            Spacer()
            Button("Resolve in Comparison Canvas…") {
                model.openOfflineConflicts()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(DriveTheme.conflictAmber.opacity(0.10))
    }

    private var offlineTableHeader: some View {
        HStack(spacing: 12) {
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Offline State")
                .frame(width: 144, alignment: .leading)
            Text("Last Synced")
                .frame(width: 210, alignment: .leading)
            Text("Size")
                .frame(width: 96, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private var enableOfflineView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(location) on this Mac")
                            .font(.title2.bold())
                        if let handle = model.account?.handle {
                            Text(handle)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Divider()

                Text("Keep all \(model.catalog.items.count.formatted()) items, previous versions, and Trash on this Mac so you can open, edit, and selectively pin or evict files offline.")
                    .font(.body)

                Text("Drive syncs this account’s changes when you edit, open, or refresh \(location). On My Mac stays separate.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Text(model.isEncrypted
                     ? "Everything synced to your personal Space stays end-to-end encrypted with Labyrinth. Locking \(location) on this Mac permanently removes the local offline copy and cached previews while keeping your encrypted files on the server."
                     : "The local copy is unencrypted and stays on this Mac after sign-out. Remove it here before signing out if you don’t want to keep it.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button("Keep \(location) Offline") {
                        model.sync(enable: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy != nil)

                    Button("Back to Files") {
                        close()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: 540, alignment: .leading)
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

struct DriveOfflineSyncRowView: View {
    let item: DriveItem
    let catalogIndex: DriveCatalogIndex
    let availability: DriveOfflineAvailability
    let isToggling: Bool
    let isPendingUpload: Bool
    let isEncrypted: Bool
    let isBusy: Bool
    let lastSync: Date
    let itemSize: Int64
    let reveal: () -> Void
    let setPinned: @MainActor @Sendable (Bool) -> Void

    @State private var isHovered = false

    private var isPinned: Bool {
        availability == .pinned
    }

    private var availabilityLabel: String {
        switch availability {
        case .pinned: "Pinned"
        case .cached: "Cached"
        case .cloudOnly: "Cloud Only"
        }
    }

    nonisolated static func subtitlePath(for item: DriveItem, in index: DriveCatalogIndex) -> String? {
        let path = index.parentLocationPath(for: item, compact: true)
        return path.isEmpty ? nil : path
    }

    var body: some View {
        let subtitlePath = Self.subtitlePath(for: item, in: catalogIndex)

        HStack(spacing: 12) {
            HStack(spacing: 10) {
                if item.isFolder {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                        .frame(width: 20, height: 20)
                } else {
                    DriveIcon(item: item, size: 20)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitlePath {
                        Text(subtitlePath)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 4)
                if isHovered {
                    if availability == .cached && !isToggling && !isPendingUpload {
                        Button("Free Space") {
                            setPinned(false)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .disabled(isBusy)
                        .help("Remove local cached copy of \(item.name)")
                    }
                    Button("Reveal") {
                        reveal()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .help("Show \(item.name) in Files")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if isToggling {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 28, alignment: .center)
                } else {
                    Toggle(
                        "Keep \(item.name) offline",
                        isOn: Binding(
                            get: { isPinned },
                            set: setPinned
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(isBusy)
                }
                Text(availabilityLabel)
                    .font(.caption)
                    .foregroundStyle(isPinned ? .primary : .secondary)
            }
            .frame(width: 144, alignment: .leading)

            HStack(spacing: 8) {
                Text(lastSync.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if isEncrypted {
                    Label("Encrypted", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.indigo)
                } else if isPinned {
                    Label("Verified", systemImage: "checkmark.shield")
                        .font(.caption)
                        .foregroundStyle(.cyan)
                }
            }
            .frame(width: 210, alignment: .leading)

            Text(DriveUsage.formatSize(itemSize))
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 40)
        .background(isHovered ? DriveTheme.hoverFill : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Inline Labyrinth Vault Lens & Right Inspector Strip

struct DriveLabyrinthVaultLensView: View {
    @Bindable var model: DriveBrowser
    let location: String
    var selectLens: ((DriveWorkspaceLens) -> Void)?
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DriveWorkspaceLensHeaderBar(
                model: model,
                activeLens: .vault,
                location: location,
                selectLens: selectLens,
                close: close
            )
            Divider()

            ScrollView {
                LabyrinthVaultInlineContent(
                    model: model,
                    location: location,
                    compactInspector: false
                )
                .frame(maxWidth: 600, alignment: .leading)
                .padding(28)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .onExitCommand { close() }
    }
}

/// Hairline-divided right-hand Labyrinth Vault inspector strip shown beside the Offline Sync table.
struct LabyrinthVaultInspectorStrip: View {
    @Bindable var model: DriveBrowser
    let location: String

    var body: some View {
        ScrollView {
            LabyrinthVaultInlineContent(
                model: model,
                location: location,
                compactInspector: true
            )
            .padding(16)
        }
        .background(DriveTheme.workspaceCanvas)
    }
}

private struct LabyrinthVaultInlineContent: View {
    private enum VerificationStatus: Equatable {
        case matched
        case mismatch
        case unavailable
    }

    @Bindable var model: DriveBrowser
    let location: String
    let compactInspector: Bool
    var authenticator: (any DeviceOwnerAuthenticating)?
    var revealTimeout: Duration = .seconds(60)

    @State private var descriptor: DriveSpaceVaultDescriptor?
    @State private var hasStoredKeychainCode = false
    @State private var revealedCode: String?
    @State private var revealAuthMethod: DeviceOwnerAuthenticationMethod?
    @State private var revealAutoHideTask: Task<Void, Never>?
    @State private var authNotice: String?
    @State private var isAuthenticating = false
    @State private var showingVerify = false
    @State private var verifyCode = LabyrinthRecoveryCode()
    @State private var verifyValidationMessage: String?
    @State private var verificationStatus: VerificationStatus?
    @State private var pendingCode: LabyrinthRecoveryCode?
    @State private var pendingChallenge: LabyrinthRecoveryVerificationChallenge?
    @State private var pendingFirstAnswer = ""
    @State private var pendingSecondAnswer = ""
    @State private var pendingHasRecordedCard = false
    @State private var confirmingLock = false
    @State private var hasPendingEdits = false
    @State private var copiedField: String?

    private var canCommitUpgrade: Bool {
        guard let challenge = pendingChallenge, pendingCode != nil else { return false }
        return pendingHasRecordedCard
            && challenge.isSatisfied(first: pendingFirstAnswer, second: pendingSecondAnswer)
            && model.busy == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compactInspector ? 14 : 18) {
            headerSection

            if model.isEncrypted {
                activeVaultSection
            } else {
                upgradeVaultSection
            }
        }
        .task(id: model.cloud?.spaceURI) {
            descriptor = try? await model.spaceStorage?.encryptionDescriptor()
            await refreshStoredKeychainStatus()
        }
        .onChange(of: model.isEncrypted) { _, encrypted in
            if encrypted {
                clearPendingUpgradeBuffers()
                Task { await refreshStoredKeychainStatus() }
            }
        }
        .onChange(of: model.activeLens) { _, newLens in
            if newLens != .vault && newLens != .offlineSync {
                clearAllTransientBuffers()
            }
        }
        .onDisappear {
            clearAllTransientBuffers()
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: compactInspector ? 8 : 8) {
            HStack(spacing: compactInspector ? 8 : 12) {
                if compactInspector {
                    Image(systemName: model.isEncrypted ? "lock.shield.fill" : "lock.shield")
                        .font(.headline)
                        .foregroundStyle(model.isEncrypted ? AnyShapeStyle(DriveTheme.vaultIndigoGradient) : AnyShapeStyle(Color.secondary))
                    Text("Labyrinth Vault")
                        .font(.headline)
                } else {
                    LabyrinthVaultEmblem(
                        systemImage: model.isEncrypted ? "lock.shield.fill" : "lock.shield",
                        accent: model.isEncrypted ? .indigo : .accentColor,
                        size: 46
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(model.isEncrypted ? "Labyrinth Encryption Active" : "Encrypt \(location) with Labyrinth")
                            .font(.title2.bold())
                        Text(model.teamDrive != nil ? "Team Shared Drive · Storage v3" : (model.account?.handle ?? location))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !compactInspector {
                LabyrinthTrustSummaryCard(isTeamDrive: model.teamDrive != nil, compact: false)
                    .padding(.top, 2)
            } else {
                Divider()
            }
        }
    }

    @ViewBuilder
    private var activeVaultSection: some View {
        if let space = model.cloud {
            VStack(spacing: 0) {
                vaultMetadataRow("Suite") {
                    Text(model.teamDrive != nil ? "Labyrinth Storage v3" : DriveSpaceVaultDescriptor.suiteName)
                        .font(.callout)
                        .foregroundStyle(.primary)
                }
                if let team = model.teamDrive {
                    Divider()
                    vaultMetadataRow("Group Authority") {
                        copyableMetadataText(team.groupDID, field: "groupDID")
                    }
                }
                Divider()
                vaultMetadataRow("Space") {
                    copyableMetadataText(space.spaceURI, field: "spaceURI")
                }
                if let descriptor {
                    Divider()
                    vaultMetadataRow("Salt fingerprint") {
                        Text(String(descriptor.saltHex.prefix(16)) + "…")
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.cyan)
                            .textSelection(.enabled)
                    }
                }
                Divider()
                vaultMetadataRow("Keychain") {
                    Text(hasStoredKeychainCode ? "Unlocked on this Mac" : "Locked on this Mac")
                        .font(.callout)
                        .foregroundStyle(hasStoredKeychainCode ? DriveTheme.encryptedGreen : Color.secondary)
                }
            }
            .padding(.horizontal, compactInspector ? 0 : 14)
            .background(
                compactInspector ? Color.clear : DriveTheme.subtleSurfaceFill,
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(compactInspector ? Color.clear : DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }

        if !compactInspector && model.teamDrive == nil {
            Text("Shared copies created with Share a Copy are separate restricted Spaces and remain readable by their hosting server.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if compactInspector {
            Divider()
        }

        if let authNotice {
            Label(authNotice, systemImage: "exclamationmark.shield")
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }

        if let revealedCode {
            VStack(alignment: .leading, spacing: 6) {
                if let method = revealAuthMethod {
                    HStack {
                        Spacer()
                        Label(method.verifiedLabel, systemImage: method.symbolName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                }
                LabyrinthRevealedCodeCard(
                    rawCode: revealedCode,
                    accountHandle: model.teamDrive?.groupHandle ?? model.account?.handle,
                    spaceURI: model.spaceStorage?.spaceURI,
                    title: "Recovery code (auto-hides after 60 seconds):",
                    compact: compactInspector,
                    onHide: { hideRevealedCode() }
                )
            }
        } else {
            vaultActionButtons
        }

        if showingVerify && revealedCode == nil {
            Divider()
            verifyCodeSection
        }

        if confirmingLock {
            Divider()
            inlineLockConfirmationSection
        }
    }

    private func copyableMetadataText(_ value: String, field: String) -> some View {
        HStack(spacing: 5) {
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
            Button {
                guard PasteboardHelper.copyString(value) else { return }
                copiedField = field
                Task {
                    try? await Task.sleep(for: .seconds(1.8))
                    if copiedField == field { copiedField = nil }
                }
            } label: {
                Image(systemName: copiedField == field ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedField == field ? DriveTheme.encryptedGreen : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(copiedField == field ? "Copied \(field)" : "Copy \(field)")
            .help(copiedField == field ? "Copied" : "Copy")
        }
    }

    @ViewBuilder
    private var vaultActionButtons: some View {
        let revealButton = Button {
            Task { await authenticateAndRevealRecoveryCode() }
        } label: {
            Label("Reveal Recovery Code", systemImage: "eye")
                .frame(maxWidth: compactInspector ? .infinity : nil)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .disabled(isAuthenticating || model.busy != nil || !hasStoredKeychainCode)

        let verifyButton = Button {
            showingVerify.toggle()
            confirmingLock = false
            if !showingVerify {
                verifyCode.clear()
                verifyValidationMessage = nil
                verificationStatus = nil
            }
        } label: {
            Label(showingVerify ? "Hide Verify" : "Verify Saved Code", systemImage: "checkmark.shield")
                .frame(maxWidth: compactInspector ? .infinity : nil)
        }
        .buttonStyle(.bordered)
        .disabled(descriptor == nil)

        let lockButton = Button(role: .destructive) {
            Task {
                hasPendingEdits = await model.hasPendingOfflineEdits()
                showingVerify = false
                confirmingLock.toggle()
            }
        } label: {
            Label("Lock on This Mac", systemImage: "lock")
                .frame(maxWidth: compactInspector ? .infinity : nil)
        }
        .buttonStyle(.bordered)
        .disabled(model.busy != nil)

        if compactInspector {
            VStack(spacing: 8) {
                revealButton
                verifyButton
                lockButton
            }
        } else {
            HStack(spacing: 10) {
                revealButton
                verifyButton
                Spacer(minLength: 8)
                lockButton
            }
        }
    }

    private var verifyCodeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Test a saved recovery code against this vault without locking \(location) on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)

            LabyrinthRecoveryCodeField(
                code: $verifyCode,
                validationMessage: $verifyValidationMessage,
                disabled: model.busy != nil,
                autoFocus: true,
                onSubmitComplete: verifySavedCode
            )
            .onChange(of: verifyCode) { _, _ in
                verificationStatus = nil
            }

            if let verificationStatus {
                switch verificationStatus {
                case .matched:
                    Label("Recovery code matches this \(location) vault.", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                case .mismatch:
                    Label("That recovery code does not match this \(location) vault.", systemImage: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                case .unavailable:
                    Label("Vault descriptor is not loaded yet. Try reopening this lens.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
            }

            HStack(spacing: 8) {
                Button("Import Recovery File") {
                    importCodeForVerification()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
                Button("Verify Recovery Code") {
                    verifySavedCode()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!verifyCode.isValid || descriptor == nil)
            }
        }
    }

    private var inlineLockConfirmationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                hasPendingEdits
                    ? "Unsynced changes on this Mac"
                    : (model.teamDrive != nil ? "Lock Team Drive on this Mac?" : "Lock \(location) on this Mac?"),
                systemImage: "exclamationmark.triangle.fill"
            )
            .font(.callout.weight(.semibold))
            .foregroundStyle(hasPendingEdits ? DriveTheme.conflictAmber : DriveTheme.destructiveRed)

            Text(lockConfirmationMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button("Cancel") {
                    confirmingLock = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 4)

                if hasPendingEdits {
                    Button("Sync Now") {
                        confirmingLock = false
                        if model.offlineStatus != nil {
                            model.sync()
                        } else {
                            Task { await model.load(synchronize: true) }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("Discard Edits & Lock", role: .destructive) {
                        confirmingLock = false
                        Task { _ = await model.lockVaultLocally(discardingPendingEdits: true) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                } else {
                    Button("Confirm Lock", role: .destructive) {
                        confirmingLock = false
                        Task { _ = await model.lockVaultLocally() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                }
            }
        }
        .padding(12)
        .background((hasPendingEdits ? DriveTheme.conflictAmber : DriveTheme.destructiveRed).opacity(0.08), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder((hasPendingEdits ? DriveTheme.conflictAmber : DriveTheme.destructiveRed).opacity(0.28), lineWidth: 1)
        )
    }

    private var lockConfirmationMessage: String {
        if hasPendingEdits {
            return model.teamDrive != nil
                ? "You have local edits that haven’t synced to this Team Shared Drive yet. Locking permanently removes the local offline copy, cached previews, Finder cache, and recovery code from this Mac, discarding unsynced edits. Your encrypted files on the server stay intact."
                : "You have local edits that haven’t synced to your personal Space yet. Locking permanently removes the local offline copy, cached previews, Finder cache, and recovery code from this Mac, discarding unsynced edits. Your encrypted files on the server stay intact."
        }
        return "This removes the recovery code from this Mac’s Keychain and permanently deletes the local offline copy, cached previews, and Finder cache from this Mac. Background Finder sync pauses until you enter your 40-character Labyrinth recovery code again. Your encrypted files stay on the server."
    }

    @ViewBuilder
    private var upgradeVaultSection: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.callout)
                .foregroundStyle(DriveTheme.conflictAmber)
                .padding(.top, 1)
            Text("Important: Upgrading encrypts the new revision and all future edits. Earlier plaintext records that were already written to your Space may still remain on the server.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(DriveTheme.conflictAmber.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.28), lineWidth: 1)
        )

        if let pendingCode, let pendingChallenge {
            VStack(alignment: .leading, spacing: 12) {
                LabyrinthRecoveryCardView(
                    code: pendingCode,
                    challenge: pendingChallenge,
                    accountHandle: model.account?.handle,
                    spaceURI: model.spaceStorage?.spaceURI,
                    firstAnswer: $pendingFirstAnswer,
                    secondAnswer: $pendingSecondAnswer,
                    hasRecordedCard: $pendingHasRecordedCard,
                    disabled: model.busy != nil
                )
                HStack {
                    Spacer()
                    Button("Encrypt \(location)") {
                        let canonical = pendingCode.canonicalV2Code
                        model.upgradeToEncrypted(recoveryCode: canonical)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canCommitUpgrade)
                }
            }
        } else {
            Button("Generate Recovery Code & Upgrade") {
                do {
                    let raw = try DriveSpaceCipher.generateRecoveryCode()
                    guard let parsed = LabyrinthRecoveryCode.parse(raw),
                          let challenge = LabyrinthRecoveryVerificationChallenge(code: parsed)
                    else {
                        model.recordError(DriveBrowser.describe(DriveError.invalidCode), in: .workspace)
                        return
                    }
                    pendingCode = parsed
                    pendingChallenge = challenge
                    pendingFirstAnswer = ""
                    pendingSecondAnswer = ""
                    pendingHasRecordedCard = false
                } catch {
                    model.recordError(DriveBrowser.describe(error), in: .workspace)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.busy != nil)
        }
    }

    private func vaultMetadataRow<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .layoutPriority(1)
            Spacer(minLength: 8)
            value()
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, compactInspector ? 9 : 11)
    }

    private func refreshStoredKeychainStatus() async {
        do {
            hasStoredKeychainCode = try await model.hasStoredRecoveryCode()
        } catch {
            hasStoredKeychainCode = false
            model.recordError(DriveBrowser.describe(error), in: .workspace)
        }
    }

    private func hideRevealedCode() {
        revealAutoHideTask?.cancel()
        revealAutoHideTask = nil
        revealedCode = nil
        revealAuthMethod = nil
    }

    private func scheduleRevealAutoHide() {
        revealAutoHideTask?.cancel()
        let timeout = revealTimeout
        revealAutoHideTask = Task {
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            revealedCode = nil
            revealAuthMethod = nil
            revealAutoHideTask = nil
        }
    }

    private func authenticateAndRevealRecoveryCode() async {
        guard !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        model.clearError(for: .workspace)
        authNotice = nil
        do {
            let outcome = try await model.revealStoredRecoveryCode(
                reason: "reveal your \(location) recovery code",
                authenticator: authenticator
            )
            switch outcome {
            case .revealed(let secret, let method):
                revealedCode = secret
                revealAuthMethod = method
                showingVerify = false
                confirmingLock = false
                verifyCode.clear()
                verifyValidationMessage = nil
                verificationStatus = nil
                scheduleRevealAutoHide()
            case .unavailable(let message):
                hasStoredKeychainCode = false
                hideRevealedCode()
                authNotice = message
            case .denied(let message):
                hideRevealedCode()
                authNotice = message
            }
        } catch {
            hideRevealedCode()
            model.recordError(DriveBrowser.describe(error), in: .workspace)
        }
    }

    private func clearAllTransientBuffers() {
        hideRevealedCode()
        authNotice = nil
        showingVerify = false
        confirmingLock = false
        hasPendingEdits = false
        copiedField = nil
        verifyCode.clear()
        verifyValidationMessage = nil
        verificationStatus = nil
        clearPendingUpgradeBuffers()
    }

    private func clearPendingUpgradeBuffers() {
        pendingCode = nil
        pendingChallenge = nil
        pendingFirstAnswer = ""
        pendingSecondAnswer = ""
        pendingHasRecordedCard = false
    }

    private func verifySavedCode() {
        guard verifyCode.isValid else { return }
        guard let descriptor, let spaceURI = model.spaceStorage?.spaceURI, !spaceURI.isEmpty else {
            verificationStatus = .unavailable
            return
        }
        do {
            try DriveSpaceCipher.verify(
                descriptor: descriptor,
                spaceURI: spaceURI,
                recoveryCode: verifyCode.canonicalV2Code
            )
            verificationStatus = .matched
            verifyValidationMessage = nil
        } catch {
            verificationStatus = .mismatch
        }
    }

    private func importCodeForVerification() {
        guard let result = LabyrinthRecoveryFileImporter.importRecoveryCard() else { return }
        switch result {
        case .success(let card):
            verifyCode = card.code
            verifyValidationMessage = card.mismatch(with: model.recoveryCardDestination)
            verificationStatus = nil
        case .failure(let error):
            verifyValidationMessage = error.message
        }
    }
}
