import AppKit
import SwiftUI
import DriveCore

enum DriveUsageCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case current = "Current files"
    case previous = "Previous versions"
    case trash = "Trash, including history"

    var id: Self { self }

    var shortLabel: String {
        switch self {
        case .current: "Current files"
        case .previous: "Previous versions"
        case .trash: "Trash"
        }
    }

    var systemImage: String {
        switch self {
        case .current: "doc"
        case .previous: "clock.arrow.circlepath"
        case .trash: "trash"
        }
    }

    var tint: Color {
        switch self {
        case .current: .accentColor
        case .previous: .indigo
        case .trash: .secondary
        }
    }

    func countLabel(_ count: Int) -> String {
        switch self {
        case .current, .trash:
            count == 1 ? "1 item" : "\(count.formatted()) items"
        case .previous:
            count == 1 ? "1 revision" : "\(count.formatted()) revisions"
        }
    }

    var emptyTitle: String {
        switch self {
        case .current: "No current files"
        case .previous: "No previous versions"
        case .trash: "Trash is empty"
        }
    }

    var emptyDescription: String {
        switch self {
        case .current: "Active files in this library will appear here sorted largest first."
        case .previous: "Earlier versions saved when files are updated will appear here."
        case .trash: "Items moved to Trash will appear here until you empty Trash."
        }
    }
}

struct DriveUsageEntry: Identifiable, Hashable, Sendable {
    let item: DriveItem
    let bytes: Int64
    let detailCount: Int
    /// Pre-joined ancestor folder names (`"  ›  "` separator), empty for root items.
    let parentPath: String

    var id: UUID { item.id }

    init(item: DriveItem, bytes: Int64, detailCount: Int, parentPath: String = "") {
        self.item = item
        self.bytes = bytes
        self.detailCount = detailCount
        self.parentPath = parentPath
    }

    func displayFolderPath(root: String) -> String {
        parentPath.isEmpty ? root : parentPath
    }
}

/// On-disk local footprint breakdown for ATProtoDrive's library directories on this Mac.
struct DriveLocalFootprint: Equatable, Sendable {
    let objectsCacheBytes: Int64
    let offlineReplicaBytes: Int64
    let encryptedBackupsBytes: Int64

    var totalBytes: Int64 {
        objectsCacheBytes + offlineReplicaBytes + encryptedBackupsBytes
    }

    init(
        objectsCacheBytes: Int64 = 0,
        offlineReplicaBytes: Int64 = 0,
        encryptedBackupsBytes: Int64 = 0
    ) {
        self.objectsCacheBytes = max(0, objectsCacheBytes)
        self.offlineReplicaBytes = max(0, offlineReplicaBytes)
        self.encryptedBackupsBytes = max(0, encryptedBackupsBytes)
    }

    nonisolated static func measure(
        libraryRoot: URL,
        offlineRoot: URL? = nil,
        backupsRoot: URL? = nil
    ) -> DriveLocalFootprint {
        let objectsDir = libraryRoot.appendingPathComponent("Objects", isDirectory: true)
        let offlineDir = offlineRoot ?? libraryRoot.appendingPathComponent("Offline", isDirectory: true)
        let backupsDir = backupsRoot ?? libraryRoot.appendingPathComponent("Encrypted Backups", isDirectory: true)
        return DriveLocalFootprint(
            objectsCacheBytes: DriveUsage.computeLocalDiskFootprintSync(at: objectsDir),
            offlineReplicaBytes: DriveUsage.computeLocalDiskFootprintSync(at: offlineDir),
            encryptedBackupsBytes: DriveUsage.computeLocalDiskFootprintSync(at: backupsDir)
        )
    }
}

/// Logical file sizes in a single validated snapshot. Never infer a server
/// quota or disk use from reachable blocks. A host may retain older records.
struct DriveUsage: Equatable, Sendable {
    private(set) var currentBytes: Int64 = 0
    private(set) var previousBytes: Int64 = 0
    private(set) var trashBytes: Int64 = 0
    private(set) var fileCount = 0
    private(set) var previousCount = 0
    private(set) var trashCount = 0
    /// Nil when the drive keeps its block lists to itself.
    private(set) var distinctBytes: Int64?
    /// Local on-disk footprint for Objects cache, Offline replica, and Encrypted Backups.
    private(set) var localFootprint: DriveLocalFootprint?
    private(set) var currentItems: [DriveUsageEntry] = []
    private(set) var previousItems: [DriveUsageEntry] = []
    private(set) var trashItems: [DriveUsageEntry] = []

    var total: Int64 { currentBytes + previousBytes + trashBytes }
    var sharedBytes: Int64? { distinctBytes.map { max(0, total - $0) } }
    var largest: [DriveItem] { currentItems.map(\.item) }

    func bytes(for category: DriveUsageCategory) -> Int64 {
        switch category {
        case .current: currentBytes
        case .previous: previousBytes
        case .trash: trashBytes
        }
    }

    func count(for category: DriveUsageCategory) -> Int {
        switch category {
        case .current: fileCount
        case .previous: previousCount
        case .trash: trashCount
        }
    }

    func entries(for category: DriveUsageCategory) -> [DriveUsageEntry] {
        switch category {
        case .current: currentItems
        case .previous: previousItems
        case .trash: trashItems
        }
    }

    static func formatSize(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped == 0 { return "0 bytes" }
        return ByteCountFormatter.string(fromByteCount: clamped, countStyle: .file)
    }

    /// Computes actual on-disk allocated bytes beneath `directory` off the main actor.
    /// Returns `0` when the directory does not exist or cannot be enumerated.
    static func measureLocalDiskFootprint(at directory: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            Self.computeLocalDiskFootprintSync(at: directory)
        }.value
    }

    nonisolated fileprivate static func computeLocalDiskFootprintSync(at directory: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir),
              isDir.boolValue else {
            return 0
        }
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey,
        ]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true,
                  values.isRegularFile == true else {
                continue
            }
            let allocated = values.totalFileAllocatedSize
                ?? values.fileAllocatedSize
                ?? values.fileSize
                ?? 0
            total += Int64(max(0, allocated))
        }
        return total
    }

    static func measure(
        _ catalog: DriveCatalog,
        index: DriveCatalogIndex? = nil,
        libraryRoot: URL? = nil,
        offlineRoot: URL? = nil,
        backupsRoot: URL? = nil
    ) async throws -> Self {
        let resolvedIndex = index ?? DriveCatalogIndex(catalog: catalog)
        var result = Self()
        var currentEntries: [DriveUsageEntry] = []
        var previousEntries: [DriveUsageEntry] = []
        var trashEntries: [DriveUsageEntry] = []

        for item in catalog.items.values {
            try Task.checkCancellation()
            let trashed = resolvedIndex.isTrashed(item)
            let parentPath = resolvedIndex.parentLocationPath(for: item)
            if trashed {
                result.trashCount += 1
                let itemTrashBytes = item.versions.reduce(0) { $0 + $1.size }
                result.trashBytes += itemTrashBytes
                trashEntries.append(DriveUsageEntry(item: item, bytes: itemTrashBytes, detailCount: item.versions.count, parentPath: parentPath))
                continue
            }
            guard let current = item.current else { continue }
            result.fileCount += 1
            result.currentBytes += current.size
            if current.size > 0 {
                currentEntries.append(DriveUsageEntry(item: item, bytes: current.size, detailCount: 1, parentPath: parentPath))
            }
            if item.versions.count > 1 {
                let olderCount = item.versions.count - 1
                let olderBytes = item.versions.dropLast().reduce(0) { $0 + $1.size }
                result.previousCount += olderCount
                result.previousBytes += olderBytes
                previousEntries.append(DriveUsageEntry(item: item, bytes: olderBytes, detailCount: olderCount, parentPath: parentPath))
            }
        }

        let rank: (DriveUsageEntry, DriveUsageEntry) -> Bool = { lhs, rhs in
            if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            let nameOrder = lhs.item.name.localizedStandardCompare(rhs.item.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.item.id.uuidString < rhs.item.id.uuidString
        }
        result.currentItems = currentEntries.sorted(by: rank)
        result.previousItems = previousEntries.sorted(by: rank)
        result.trashItems = trashEntries.sorted(by: rank)
        if catalog.isListed { result.distinctBytes = try catalog.blocks().values.reduce(0) { $0 + Int64($1.size) } }
        if let libraryRoot {
            try Task.checkCancellation()
            result.localFootprint = DriveLocalFootprint.measure(
                libraryRoot: libraryRoot,
                offlineRoot: offlineRoot,
                backupsRoot: backupsRoot
            )
        }
        return result
    }
}

struct DriveStorageLensView: View {
    @Bindable var model: DriveBrowser
    let location: String
    var showLensSwitcher = false
    let close: () -> Void
    let reveal: (DriveItem) -> Void
    var selectLens: ((DriveWorkspaceLens) -> Void)?
    var openDiagnostics: (() -> Void)?
    var exportSupportBundle: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedCategory: DriveUsageCategory = .current
    @State private var confirmEmptyTrash = false
    @State private var confirmPruneVersions = false
    @State private var measuredFootprint: DriveLocalFootprint?
    @AccessibilityFocusState private var focusedCategory: DriveUsageCategory?

    init(
        model: DriveBrowser,
        location: String,
        showLensSwitcher: Bool = false,
        selectLens: ((DriveWorkspaceLens) -> Void)? = nil,
        close: @escaping () -> Void,
        reveal: @escaping (DriveItem) -> Void,
        openDiagnostics: (() -> Void)? = nil,
        exportSupportBundle: (() -> Void)? = nil
    ) {
        self.model = model
        self.location = location
        self.showLensSwitcher = showLensSwitcher
        self.selectLens = selectLens
        self.close = close
        self.reveal = reveal
        self.openDiagnostics = openDiagnostics
        self.exportSupportBundle = exportSupportBundle
    }

    private var usage: DriveUsage { model.usage ?? DriveUsage() }
    private var displayedFootprint: DriveLocalFootprint? { usage.localFootprint ?? measuredFootprint }
    private var showsSharedHeaderBar: Bool {
        showLensSwitcher && (model.supportsSyncAndVaultLenses || model.supportsVaultLens)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsSharedHeaderBar {
                DriveWorkspaceLensHeaderBar(
                    model: model,
                    activeLens: .storage,
                    location: location,
                    selectLens: selectLens,
                    close: close
                )
                Divider()
            }
            header
                .padding(.horizontal, 22)
                .padding(.top, 18)
                .padding(.bottom, 16)
            Divider()
            if model.usage == nil && model.isMeasuringUsage {
                ProgressView("Calculating storage…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 14) {
                        proportionalBar
                        categoryRows
                        deduplicationNote
                    }
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    if let footprint = displayedFootprint {
                        Divider()
                        onThisMacSection(footprint)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 14)
                    }
                    Divider()
                    breakdownList
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: usage)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: "\(model.library.disk.root.path)-\(model.library.backupGeneration)") {
            guard usage.localFootprint == nil else { return }
            let libraryRoot = model.library.disk.root
            let backupsRoot = model.library.backups.root
            let measured = await Task.detached(priority: .utility) {
                DriveLocalFootprint.measure(
                    libraryRoot: libraryRoot,
                    backupsRoot: backupsRoot
                )
            }.value
            guard !Task.isCancelled else { return }
            measuredFootprint = measured
        }
        .onExitCommand { close() }
        .confirmsDeletion(model)
        .confirmationDialog("Empty Trash?", isPresented: $confirmEmptyTrash, titleVisibility: .visible) {
            Button("Empty Trash", role: .destructive) { model.emptyTrash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently remove \(usage.trashCount.formatted()) trashed \(usage.trashCount == 1 ? "item" : "items") (\(DriveUsage.formatSize(usage.trashBytes))) from this library. This cannot be undone. Actual disk use and server quotas can differ from logical library totals.")
        }
        .confirmationDialog("Prune Old Versions?", isPresented: $confirmPruneVersions, titleVisibility: .visible) {
            Button("Prune Old Versions", role: .destructive) { model.prunePreviousVersions() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Permanently remove \(usage.previousCount.formatted()) earlier \(usage.previousCount == 1 ? "version" : "versions") (\(DriveUsage.formatSize(usage.previousBytes))) while keeping the current version of every file. This cannot be undone. Actual disk use and server quotas can differ from logical library totals.")
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            if !showsSharedHeaderBar {
                Button {
                    close()
                } label: {
                    Label("Back to Files", systemImage: "chevron.left")
                }
                .buttonStyle(.borderless)
                .help("Return to file browser (Esc)")

                Divider().frame(height: 18)
            }

            VStack(alignment: .leading, spacing: 2) {
                Label("Storage", systemImage: model.account == nil ? "internaldrive" : "icloud")
                    .font(.title2.bold())
                Text(location)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 12)

            if model.canDelete {
                Menu("Remove Old Versions") {
                    ForEach([30, 90, 365], id: \.self) { days in
                        let old = model.versions(olderThan: days)
                        Button("Older than \(DriveDeletion.age(days)): \(DriveDeletion.versions(old.count, old.bytes))") {
                            model.deletion = .versions(days: days, old)
                        }
                        .disabled(old.count == 0)
                    }
                }
                .fixedSize()
            }

            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 8) {
                    if model.isMeasuringUsage {
                        ProgressView().controlSize(.small)
                    }
                    Text(DriveUsage.formatSize(usage.total))
                        .font(.title.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
                Text("including history and Trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Total storage \(DriveUsage.formatSize(usage.total)), including history and Trash")
        }
    }

    private var proportionalBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let widths = segmentWidths(totalWidth: geometry.size.width)
                if usage.total > 0 {
                    HStack(spacing: 2) {
                        ForEach(DriveUsageCategory.allCases) { category in
                            let width = widths[category] ?? 0
                            if width > 0 {
                                DriveStorageBarSegmentView(
                                    category: category,
                                    width: width,
                                    isSelected: selectedCategory == category,
                                    bytes: usage.bytes(for: category),
                                    count: usage.count(for: category),
                                    focusedCategory: $focusedCategory,
                                    onSelect: { selectCategory(category) }
                                )
                            }
                        }
                    }
                } else {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.secondary.opacity(0.18))
                        .frame(height: 14)
                        .accessibilityLabel("Storage bar")
                        .accessibilityValue("0 bytes")
                }
            }
            .frame(height: 14)
            .focusable()
            .onKeyPress(.leftArrow) {
                stepCategory(by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                stepCategory(by: 1)
                return .handled
            }

            HStack(spacing: 8) {
                Text(selectedCategory.shortLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                Text("·")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text("\(selectedCategory.countLabel(usage.count(for: selectedCategory))) · \(DriveUsage.formatSize(usage.bytes(for: selectedCategory)))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
    }

    private var categoryRows: some View {
        VStack(spacing: 0) {
            ForEach(Array(DriveUsageCategory.allCases.enumerated()), id: \.element.id) { index, category in
                if index > 0 { Divider() }
                categoryRow(category)
            }
        }
        .clipShape(.rect(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    private func categoryRow(_ category: DriveUsageCategory) -> some View {
        let isSelected = selectedCategory == category
        let bytes = usage.bytes(for: category)
        let count = usage.count(for: category)

        return HStack(spacing: 12) {
            Button {
                selectCategory(category)
            } label: {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(category.tint)
                        .frame(width: 3, height: 16)
                        .accessibilityHidden(true)
                    Text(category.rawValue)
                        .fontWeight(isSelected ? .semibold : .regular)
                        .foregroundStyle(.primary)
                    Text(category.countLabel(count))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(category.rawValue)
            .accessibilityValue("\(category.countLabel(count)), \(DriveUsage.formatSize(bytes))")
            .accessibilityAddTraits(isSelected ? [.isSelected] : [])

            if !model.readOnly {
                if category == .previous && count > 0 {
                    Button("Prune Old Versions…") {
                        confirmPruneVersions = true
                    }
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                    .help("Remove earlier versions while keeping the current version of every file")
                } else if category == .trash && count > 0 {
                    Button("Empty Trash…", role: .destructive) {
                        confirmEmptyTrash = true
                    }
                    .controlSize(.small)
                    .disabled(model.busy != nil)
                    .help("Permanently remove all items in Trash")
                }
            }

            Text(DriveUsage.formatSize(bytes))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(minWidth: 78, alignment: .trailing)
                .help("\(bytes.formatted()) bytes")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(isSelected ? Color.primary.opacity(0.06) : Color.clear)
    }

    private func onThisMacSection(_ footprint: DriveLocalFootprint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Text("On This Mac")
                    .font(.headline)
                Spacer(minLength: 8)
                if let openDiagnostics {
                    Button("Open Diagnostics") {
                        openDiagnostics()
                    }
                    .buttonStyle(.borderless)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                }
                if let exportSupportBundle {
                    Button("Export Support Bundle…") {
                        exportSupportBundle()
                    }
                    .controlSize(.small)
                    .help("Save a redacted diagnostics bundle without tokens or filenames")
                }
            }

            VStack(spacing: 0) {
                localFootprintRow(label: "Objects cache", bytes: footprint.objectsCacheBytes)
                Divider()
                localFootprintRow(label: "Offline replica", bytes: footprint.offlineReplicaBytes)
                Divider()
                localFootprintRow(label: "Encrypted Backups", bytes: footprint.encryptedBackupsBytes)
            }
            .clipShape(.rect(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
    }

    private func localFootprintRow(label: String, bytes: Int64) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.body)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(DriveUsage.formatSize(bytes))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(.primary)
                .frame(minWidth: 78, alignment: .trailing)
                .help("\(bytes.formatted()) bytes")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
    }

    private var deduplicationNote: some View {
        HStack(spacing: 6) {
            if let distinct = usage.distinctBytes {
                Text("Unique content · \(DriveUsage.formatSize(distinct))")
                    .fontWeight(.medium)
                    .monospacedDigit()
            }
            if let shared = usage.sharedBytes, shared > 0 {
                Text("·")
                    .foregroundStyle(.tertiary)
                Text("Repeated data counted once · \(DriveUsage.formatSize(shared))")
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            Text("Actual disk use and server quotas can differ.")
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var breakdownList: some View {
        let entries = usage.entries(for: selectedCategory)
        let firstID = entries.first?.id
        return Group {
            if entries.isEmpty {
                ContentUnavailableView {
                    Label(selectedCategory.emptyTitle, systemImage: selectedCategory.systemImage)
                } description: {
                    Text(selectedCategory.emptyDescription)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            if entry.id != firstID {
                                Divider().padding(.leading, 56)
                            }
                            DriveStorageFileRowView(
                                entry: entry,
                                location: location,
                                selectedCategory: selectedCategory,
                                isSelected: model.selection.contains(entry.item.id),
                                isBusy: model.busy != nil,
                                readOnly: model.readOnly,
                                onSelect: { model.selection = [entry.item.id] },
                                onQuickLook: {
                                    model.selection = [entry.item.id]
                                    model.requestQuickLook(entry.item)
                                },
                                onReveal: { reveal(entry.item) },
                                onTrash: {
                                    model.selection = [entry.item.id]
                                    model.trashOrRestore()
                                }
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func selectCategory(_ category: DriveUsageCategory) {
        selectedCategory = category
        focusedCategory = category
    }

    private func stepCategory(by delta: Int) {
        let all = DriveUsageCategory.allCases
        guard let currentIndex = all.firstIndex(of: selectedCategory) else { return }
        let nextIndex = (currentIndex + delta + all.count) % all.count
        selectCategory(all[nextIndex])
    }

    private func segmentWidths(totalWidth: CGFloat) -> [DriveUsageCategory: CGFloat] {
        guard usage.total > 0, totalWidth > 0 else { return [:] }
        let active = DriveUsageCategory.allCases.filter { usage.bytes(for: $0) > 0 }
        guard !active.isEmpty else { return [:] }
        let spacing = CGFloat(max(0, active.count - 1)) * 2
        let usable = max(0, totalWidth - spacing)
        let minSegment: CGFloat = min(14, usable / CGFloat(active.count))

        var raw: [DriveUsageCategory: CGFloat] = [:]
        var clampedTotal: CGFloat = 0
        for category in active {
            let share = usable * CGFloat(usage.bytes(for: category)) / CGFloat(usage.total)
            let width = max(minSegment, share)
            raw[category] = width
            clampedTotal += width
        }
        guard clampedTotal > 0 else { return raw }
        let scale = usable / clampedTotal
        return raw.mapValues { $0 * scale }
    }
}

private struct DriveStorageBarSegmentView: View {
    let category: DriveUsageCategory
    let width: CGFloat
    let isSelected: Bool
    let bytes: Int64
    let count: Int
    let focusedCategory: AccessibilityFocusState<DriveUsageCategory?>.Binding
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(category.tint.opacity(isSelected ? 1.0 : (isHovered ? 0.85 : 0.62)))
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.75), lineWidth: 1.5)
                    }
                }
                .frame(width: width, height: 14)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("\(category.shortLabel) · \(DriveUsage.formatSize(bytes))")
        .accessibilityLabel(category.rawValue)
        .accessibilityValue("\(category.countLabel(count)), \(DriveUsage.formatSize(bytes))")
        .accessibilityHint("Filter the file list to \(category.shortLabel)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityFocused(focusedCategory, equals: category)
    }
}

private struct DriveStorageFileRowView: View {
    let entry: DriveUsageEntry
    let location: String
    let selectedCategory: DriveUsageCategory
    let isSelected: Bool
    let isBusy: Bool
    let readOnly: Bool
    let onSelect: () -> Void
    let onQuickLook: () -> Void
    let onReveal: () -> Void
    let onTrash: () -> Void

    @State private var isHovered = false

    var body: some View {
        let item = entry.item
        let isTrashed = selectedCategory == .trash
        let folderPath = entry.displayFolderPath(root: location)

        HStack(spacing: 10) {
            DriveIcon(item: item, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if selectedCategory == .previous && entry.detailCount > 0 {
                        Text(entry.detailCount == 1 ? "1 earlier version" : "\(entry.detailCount) earlier versions")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(folderPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .help(folderPath + "  ›  " + item.name)

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                if !item.isFolder && !isTrashed {
                    Button(action: onQuickLook) {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityLabel("Quick Look \(item.name)")
                    .help("Quick Look")
                }

                if !isTrashed {
                    Button(action: onReveal) {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Show \(item.name) in Folder")
                    .help("Show in Folder")
                }

                if !readOnly && !isTrashed {
                    Button(role: .destructive, action: onTrash) {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityLabel("Move \(item.name) to Trash")
                    .help("Move to Trash")
                }
            }
            .opacity(isHovered || isSelected || NSWorkspace.shared.isVoiceOverEnabled ? 1 : 0.45)

            Text(DriveUsage.formatSize(entry.bytes))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 78, alignment: .trailing)
                .help("\(entry.bytes.formatted()) bytes")
        }
        .padding(.horizontal, 22)
        .frame(height: 38)
        .background(isSelected ? Color.accentColor.opacity(0.14) : (isHovered ? Color.primary.opacity(0.04) : Color.clear))
        .contentShape(.rect)
        .onTapGesture(perform: onSelect)
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
    }
}
