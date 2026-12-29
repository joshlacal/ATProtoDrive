import CoreGraphics
import Foundation
import Observation
import UniformTypeIdentifiers

/// Identifies the storage source backing one side of a comparison so cached
/// decoded payloads never collide across distinct local, remote, or Finder sources.
enum DriveComparisonStorageIdentity: Hashable, Sendable {
    case primaryStorage
    case remoteStorage
    case finderIncoming
    case custom(String)
}

/// Immutable, `Sendable` description of the two sides currently compared in `SideBySideDiffPane`.
struct DriveComparisonTarget: Sendable {
    let id: String
    let fileName: String
    let fileExtension: String
    let contentType: UTType
    let isFolder: Bool
    let canEditText: Bool
    let leftTitle: String
    let leftVersion: DriveVersion?
    let leftReadable: (any DriveReadable)?
    let leftStorageIdentity: DriveComparisonStorageIdentity
    let rightTitle: String
    let rightVersion: DriveVersion?
    let rightReadable: (any DriveReadable)?
    let rightStorageIdentity: DriveComparisonStorageIdentity
}

/// Deterministic LRU cache for decoded UTF-8 comparison payloads bounded by total UTF-8 byte cost.
struct DriveComparisonTextCache: Sendable {
    struct Key: Hashable, Sendable {
        let versionID: UUID
        let storage: DriveComparisonStorageIdentity
    }

    let maxBytes: Int
    private var entries: [Key: String] = [:]
    private var order: [Key] = []
    private(set) var totalBytes: Int = 0

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    init(maxBytes: Int = 16 * 1024 * 1024) {
        self.maxBytes = max(0, maxBytes)
    }

    mutating func value(forKey key: Key) -> String? {
        guard let value = entries[key] else { return nil }
        promote(key)
        return value
    }

    mutating func insert(_ value: String, forKey key: Key) {
        let cost = value.utf8.count
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.utf8.count
            removeFromOrder(key)
        }
        guard cost <= maxBytes else { return }
        entries[key] = value
        order.append(key)
        totalBytes += cost
        evictIfNeeded()
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        totalBytes = 0
    }

    private mutating func promote(_ key: Key) {
        removeFromOrder(key)
        order.append(key)
    }

    private mutating func removeFromOrder(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
    }

    private mutating func evictIfNeeded() {
        while totalBytes > maxBytes, !order.isEmpty {
            let oldest = order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalBytes -= removed.utf8.count
            }
        }
    }
}

/// Deterministic LRU cache for computed `DriveSideBySideDiff` results bounded by entry count.
struct DriveComparisonDiffCache: Sendable {
    struct Key: Hashable, Sendable {
        let leftVersionID: UUID?
        let leftStorage: DriveComparisonStorageIdentity
        let rightVersionID: UUID?
        let rightStorage: DriveComparisonStorageIdentity

        init(
            leftVersionID: UUID?,
            leftStorage: DriveComparisonStorageIdentity = .primaryStorage,
            rightVersionID: UUID?,
            rightStorage: DriveComparisonStorageIdentity = .primaryStorage
        ) {
            self.leftVersionID = leftVersionID
            self.leftStorage = leftStorage
            self.rightVersionID = rightVersionID
            self.rightStorage = rightStorage
        }
    }

    let maxEntries: Int
    private var entries: [Key: DriveSideBySideDiff] = [:]
    private var order: [Key] = []

    var count: Int { entries.count }
    var isEmpty: Bool { entries.isEmpty }

    init(maxEntries: Int = 8) {
        self.maxEntries = max(0, maxEntries)
    }

    mutating func value(forKey key: Key) -> DriveSideBySideDiff? {
        guard let value = entries[key] else { return nil }
        promote(key)
        return value
    }

    mutating func insert(_ diff: DriveSideBySideDiff, forKey key: Key) {
        guard maxEntries > 0 else { return }
        if entries[key] != nil {
            entries[key] = diff
            promote(key)
            return
        }
        entries[key] = diff
        order.append(key)
        while order.count > maxEntries {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }

    mutating func clear() {
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
    }

    private mutating func promote(_ key: Key) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }
}

/// `@MainActor` coordinator owned by `DriveComparisonCanvas` for the active comparison mode.
/// Holds precomputed O(1) manifest projections, throttled revision-scrub state, concurrent
/// dual-side comparison loading, and bounded in-memory caches released on mode change or dismissal.
@MainActor
@Observable
final class DriveComparisonSession {
    typealias TextReader = @Sendable (DriveVersion, any DriveReadable, Int) async throws -> String
    typealias ThumbnailLoader = @Sendable (DriveVersion, String, any DriveReadable) async throws -> CGImage?

    static let defaultScrubDwell: Duration = .milliseconds(150)

    enum RollbackRowKind: String, Sendable {
        case missing
        case outdated
        case lost
    }

    struct RollbackRow: Identifiable, Sendable {
        let item: DriveItem
        let kind: RollbackRowKind
        var id: UUID { item.id }
    }

    enum ContentState {
        case loading
        case text(DriveSideBySideDiff)
        case binary(leftImage: CGImage?, rightImage: CGImage?)
        case folder
    }

    // MARK: - Version History state

    /// Committed version index that drives comparison loads and header actions.
    private(set) var selectedVersionIndex: Int = 0
    /// Live visual playhead index while the user is dragging `RevisionScrubberBar`.
    private(set) var scrubbingVersionIndex: Int?

    // MARK: - Finder Update state & precomputed projections

    var finderSelected: Set<UUID> = []
    var activeFinderRowID: UUID?
    var finderFilter: String = "" {
        didSet {
            guard finderFilter != oldValue else { return }
            recomputeVisibleFinderRows()
        }
    }
    private(set) var finderRows: [DriveFinderUpdate.Row] = []
    private(set) var finderPathByID: [UUID: String] = [:]
    private(set) var finderRowByID: [UUID: DriveFinderUpdate.Row] = [:]
    private(set) var finderAdditions: Set<UUID> = []
    private(set) var finderSelectable: Set<UUID> = []
    private(set) var visibleFinderRows: [DriveFinderUpdate.Row] = []

    // MARK: - Offline Conflict state & precomputed projections

    var resolutions: [UUID: DriveConflictResolution] = [:]
    var activeConflictID: UUID?
    private(set) var conflictItems: [DriveConflictItem] = []
    private(set) var conflictByID: [UUID: DriveConflictItem] = [:]

    // MARK: - Server Rollback Repair state & precomputed projections

    var rollbackSelected: Set<UUID> = []
    var activeRollbackID: UUID?
    var rollbackFilter: String = "" {
        didSet {
            guard rollbackFilter != oldValue else { return }
            recomputeVisibleRollbackRows()
        }
    }
    private(set) var allRollbackRows: [RollbackRow] = []
    private(set) var rollbackRowByID: [UUID: RollbackRow] = [:]
    private(set) var rollbackSelectableIDs: Set<UUID> = []
    private(set) var rollbackMissingIDs: Set<UUID> = []
    private(set) var visibleRollbackRows: [RollbackRow] = []
    private(set) var rollbackServerCatalog: DriveCatalog?

    // MARK: - Comparison stage state

    private(set) var contentState: ContentState = .loading
    private(set) var isLoadingComparison: Bool = false
    private(set) var loadedTargetID: String?

    var isInitialLoading: Bool {
        if case .loading = contentState { return true }
        return false
    }

    // MARK: - Private coordination & bounded caches

    @ObservationIgnored private var configuredModeID: String?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var scrubDwellTask: Task<Void, Never>?
    @ObservationIgnored private var textCache: DriveComparisonTextCache
    @ObservationIgnored private var diffCache: DriveComparisonDiffCache
    @ObservationIgnored private let textReader: TextReader
    @ObservationIgnored private let injectedThumbnailLoader: ThumbnailLoader?
    @ObservationIgnored private let scrubDwellDuration: Duration

    init(
        maxTextCacheBytes: Int = 16 * 1024 * 1024,
        maxDiffCacheEntries: Int = 8,
        scrubDwellDuration: Duration = DriveComparisonSession.defaultScrubDwell,
        textReader: @escaping TextReader = DriveComparisonSession.defaultReadUTF8Text,
        thumbnailLoader: ThumbnailLoader? = nil
    ) {
        self.textCache = DriveComparisonTextCache(maxBytes: maxTextCacheBytes)
        self.diffCache = DriveComparisonDiffCache(maxEntries: maxDiffCacheEntries)
        self.scrubDwellDuration = scrubDwellDuration
        self.textReader = textReader
        self.injectedThumbnailLoader = thumbnailLoader
    }

    // MARK: - Lifecycle

    func configureIfNeeded(for mode: DriveComparisonMode) {
        guard configuredModeID != mode.id else { return }
        configure(for: mode)
    }

    func configure(for mode: DriveComparisonMode) {
        reset()
        configuredModeID = mode.id

        switch mode {
        case .versionHistory(let item):
            let count = item.versions.count
            selectedVersionIndex = count >= 2 ? count - 2 : max(0, count - 1)
            scrubbingVersionIndex = nil

        case .finderUpdate(let plan):
            var paths = [UUID: String](minimumCapacity: plan.rows.count)
            var byID = [UUID: DriveFinderUpdate.Row](minimumCapacity: plan.rows.count)
            var additions = Set<UUID>()
            var selectable = Set<UUID>()
            for row in plan.rows {
                paths[row.id] = plan.path(of: row)
                byID[row.id] = row
                if row.action == .add { additions.insert(row.id) }
                if row.action != .blocked { selectable.insert(row.id) }
            }
            finderRows = plan.rows
            finderPathByID = paths
            finderRowByID = byID
            finderAdditions = additions
            finderSelectable = selectable
            finderSelected = additions
            finderFilter = ""
            visibleFinderRows = plan.rows
            activeFinderRowID = plan.rows.first(where: { $0.action == .version })?.id ?? plan.rows.first?.id

        case .offlineConflicts(let conflicts):
            var byID = [UUID: DriveConflictItem](minimumCapacity: conflicts.count)
            var defaults = [UUID: DriveConflictResolution](minimumCapacity: conflicts.count)
            for record in conflicts {
                byID[record.id] = record
                defaults[record.id] = .keepBoth
            }
            conflictItems = conflicts
            conflictByID = byID
            resolutions = defaults
            activeConflictID = conflicts.first?.id

        case .serverRollback(let plan):
            let totalCount = plan.missing.count + plan.outdated.count + plan.lost.count
            var rows = [RollbackRow]()
            rows.reserveCapacity(totalCount)
            var byID = [UUID: RollbackRow](minimumCapacity: totalCount)
            var missingIDs = Set<UUID>()
            var selectableIDs = Set<UUID>()
            for item in plan.missing {
                let row = RollbackRow(item: item, kind: .missing)
                rows.append(row)
                byID[row.id] = row
                missingIDs.insert(row.id)
                selectableIDs.insert(row.id)
            }
            for item in plan.outdated {
                let row = RollbackRow(item: item, kind: .outdated)
                rows.append(row)
                byID[row.id] = row
                selectableIDs.insert(row.id)
            }
            for item in plan.lost {
                let row = RollbackRow(item: item, kind: .lost)
                rows.append(row)
                byID[row.id] = row
            }
            allRollbackRows = rows
            rollbackRowByID = byID
            rollbackMissingIDs = missingIDs
            rollbackSelectableIDs = selectableIDs
            rollbackSelected = selectableIDs
            rollbackFilter = ""
            visibleRollbackRows = rows
            activeRollbackID = rows.first?.id
            rollbackServerCatalog = try? plan.server.catalog()
        }
    }

    func reset() {
        loadGeneration &+= 1
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        configuredModeID = nil

        selectedVersionIndex = 0
        scrubbingVersionIndex = nil

        finderSelected.removeAll(keepingCapacity: false)
        activeFinderRowID = nil
        finderFilter = ""
        finderRows.removeAll(keepingCapacity: false)
        finderPathByID.removeAll(keepingCapacity: false)
        finderRowByID.removeAll(keepingCapacity: false)
        finderAdditions.removeAll(keepingCapacity: false)
        finderSelectable.removeAll(keepingCapacity: false)
        visibleFinderRows.removeAll(keepingCapacity: false)

        resolutions.removeAll(keepingCapacity: false)
        activeConflictID = nil
        conflictItems.removeAll(keepingCapacity: false)
        conflictByID.removeAll(keepingCapacity: false)

        rollbackSelected.removeAll(keepingCapacity: false)
        activeRollbackID = nil
        rollbackFilter = ""
        allRollbackRows.removeAll(keepingCapacity: false)
        rollbackRowByID.removeAll(keepingCapacity: false)
        rollbackSelectableIDs.removeAll(keepingCapacity: false)
        rollbackMissingIDs.removeAll(keepingCapacity: false)
        visibleRollbackRows.removeAll(keepingCapacity: false)
        rollbackServerCatalog = nil

        contentState = .loading
        isLoadingComparison = false
        loadedTargetID = nil

        clearCaches()
    }

    func clearCaches() {
        textCache.clear()
        diffCache.clear()
    }

    // MARK: - Cache inspection (for tests and diagnostics)

    var cachedTextCount: Int { textCache.count }
    var cachedTextBytes: Int { textCache.totalBytes }
    var cachedDiffCount: Int { diffCache.count }

    // MARK: - Version History scrub coordination

    func committedVersionIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, selectedVersionIndex), count - 1)
    }

    func displayedVersionIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        let raw = scrubbingVersionIndex ?? selectedVersionIndex
        return min(max(0, raw), count - 1)
    }

    /// Updates the live visual playhead immediately during a drag and schedules a
    /// cancellable dwell commit if the pointer pauses on this revision.
    func updateScrubIndex(_ index: Int, count: Int) {
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        let currentDisplay = scrubbingVersionIndex ?? selectedVersionIndex
        if scrubbingVersionIndex == nil || clamped != currentDisplay {
            scrubbingVersionIndex = clamped
            scrubDwellTask?.cancel()
            let dwell = scrubDwellDuration
            scrubDwellTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: dwell)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                if self.selectedVersionIndex != clamped {
                    self.selectedVersionIndex = clamped
                }
            }
        }
    }

    /// Cancels any pending dwell timer, clears the transient drag index, and commits the settled revision.
    func endScrub(at index: Int, count: Int) {
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        scrubbingVersionIndex = nil
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        if selectedVersionIndex != clamped {
            selectedVersionIndex = clamped
        }
    }

    /// Immediately commits a revision index (used by arrow keys), cancelling any pending dwell timer.
    func commitVersionIndex(_ index: Int, count: Int) {
        scrubDwellTask?.cancel()
        scrubDwellTask = nil
        scrubbingVersionIndex = nil
        guard count > 0 else { return }
        let clamped = min(max(0, index), count - 1)
        if selectedVersionIndex != clamped {
            selectedVersionIndex = clamped
        }
    }

    /// Steps the committed revision index by `delta` (e.g. -1 / +1 for Left / Right arrow keys).
    @discardableResult
    func stepVersion(by delta: Int, count: Int) -> Bool {
        guard count > 0 else { return false }
        let current = committedVersionIndex(count: count)
        let next = current + delta
        guard (0..<count).contains(next) else { return false }
        commitVersionIndex(next, count: count)
        return true
    }

    // MARK: - O(1) manifest lookups

    var activeFinderRow: DriveFinderUpdate.Row? {
        if let activeFinderRowID, let found = finderRowByID[activeFinderRowID] {
            return found
        }
        return finderRows.first
    }

    func finderPath(for rowID: UUID) -> String {
        finderPathByID[rowID] ?? ""
    }

    var activeConflictRecord: DriveConflictItem? {
        if let activeConflictID, let found = conflictByID[activeConflictID] {
            return found
        }
        return conflictItems.first
    }

    var activeRollbackRow: RollbackRow? {
        if let activeRollbackID, let found = rollbackRowByID[activeRollbackID] {
            return found
        }
        return allRollbackRows.first
    }

    private func recomputeVisibleFinderRows() {
        let term = finderFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty {
            visibleFinderRows = finderRows
        } else {
            visibleFinderRows = finderRows.filter { row in
                (finderPathByID[row.id] ?? row.item.name).localizedCaseInsensitiveContains(term)
            }
        }
    }

    private func recomputeVisibleRollbackRows() {
        let term = rollbackFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty {
            visibleRollbackRows = allRollbackRows
        } else {
            visibleRollbackRows = allRollbackRows.filter { $0.item.name.localizedStandardContains(term) }
        }
    }

    // MARK: - Concurrent comparison loader with bounded caching

    func loadComparison(for target: DriveComparisonTarget, thumbnails: DriveThumbnails? = nil) async {
        loadGeneration &+= 1
        let generation = loadGeneration

        if target.isFolder {
            contentState = .folder
            isLoadingComparison = false
            loadedTargetID = target.id
            return
        }

        if target.canEditText {
            let diffKey = DriveComparisonDiffCache.Key(
                leftVersionID: target.leftVersion?.id,
                leftStorage: target.leftStorageIdentity,
                rightVersionID: target.rightVersion?.id,
                rightStorage: target.rightStorageIdentity
            )

            if let cachedDiff = diffCache.value(forKey: diffKey) {
                contentState = .text(cachedDiff)
                isLoadingComparison = false
                loadedTargetID = target.id
                return
            }

            isLoadingComparison = true

            do {
                let leftKey = target.leftVersion.map {
                    DriveComparisonTextCache.Key(versionID: $0.id, storage: target.leftStorageIdentity)
                }
                let rightKey = target.rightVersion.map {
                    DriveComparisonTextCache.Key(versionID: $0.id, storage: target.rightStorageIdentity)
                }
                let cachedLeft = leftKey.flatMap { textCache.value(forKey: $0) }
                let cachedRight = rightKey.flatMap { textCache.value(forKey: $0) }
                let reader = textReader

                let leftString: String
                let rightString: String

                if let leftKey, leftKey == rightKey, cachedLeft == nil,
                   let version = target.leftVersion, let readable = target.leftReadable {
                    let decoded = try await Self.resolveTextSide(
                        cached: nil,
                        version: version,
                        readable: readable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    leftString = decoded
                    rightString = decoded
                } else {
                    async let leftFetch = Self.resolveTextSide(
                        cached: cachedLeft,
                        version: target.leftVersion,
                        readable: target.leftReadable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    async let rightFetch = Self.resolveTextSide(
                        cached: cachedRight,
                        version: target.rightVersion,
                        readable: target.rightReadable,
                        maximumBytes: DriveSideBySideDiff.maximumBytes,
                        reader: reader
                    )
                    (leftString, rightString) = try await (leftFetch, rightFetch)
                }

                try Task.checkCancellation()
                guard generation == loadGeneration else { return }

                if let leftKey, cachedLeft == nil, target.leftReadable != nil {
                    textCache.insert(leftString, forKey: leftKey)
                }
                if let rightKey, cachedRight == nil, target.rightReadable != nil, rightKey != leftKey {
                    textCache.insert(rightString, forKey: rightKey)
                }

                let diff = try await Self.computeDiff(left: leftString, right: rightString)
                try Task.checkCancellation()
                guard generation == loadGeneration else { return }

                diffCache.insert(diff, forKey: diffKey)
                contentState = .text(diff)
                isLoadingComparison = false
                loadedTargetID = target.id
                return
            } catch is CancellationError {
                if generation == loadGeneration {
                    isLoadingComparison = false
                }
                return
            } catch {
                // Fall through cleanly to paired binary/metadata preview stage.
                guard !Task.isCancelled, generation == loadGeneration else { return }
            }
        } else {
            isLoadingComparison = true
        }

        let activeThumbnailLoader: ThumbnailLoader?
        if let injectedThumbnailLoader {
            activeThumbnailLoader = injectedThumbnailLoader
        } else if let thumbnails {
            activeThumbnailLoader = { version, fileExtension, readable in
                try await thumbnails.image(version: version, fileExtension: fileExtension, from: readable)
            }
        } else {
            activeThumbnailLoader = nil
        }

        async let leftImageTask = Self.resolveThumbnailSide(
            version: target.leftVersion,
            fileExtension: target.fileExtension,
            readable: target.leftReadable,
            loader: activeThumbnailLoader
        )
        async let rightImageTask = Self.resolveThumbnailSide(
            version: target.rightVersion,
            fileExtension: target.fileExtension,
            readable: target.rightReadable,
            loader: activeThumbnailLoader
        )
        let (leftImage, rightImage) = await (leftImageTask, rightImageTask)

        guard !Task.isCancelled, generation == loadGeneration else { return }
        contentState = .binary(leftImage: leftImage, rightImage: rightImage)
        isLoadingComparison = false
        loadedTargetID = target.id
    }

    // MARK: - Off-MainActor helpers

    nonisolated static func defaultReadUTF8Text(
        _ version: DriveVersion,
        _ readable: any DriveReadable,
        _ maximumBytes: Int
    ) async throws -> String {
        let data = try await DriveFiles.read(version, from: readable, maximum: maximumBytes)
        try Task.checkCancellation()
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw DriveTextChanges.Failure.unavailable
        }
        return decoded
    }

    nonisolated private static func resolveTextSide(
        cached: String?,
        version: DriveVersion?,
        readable: (any DriveReadable)?,
        maximumBytes: Int,
        reader: TextReader
    ) async throws -> String {
        if let cached { return cached }
        guard let version, let readable else { return "" }
        return try await reader(version, readable, maximumBytes)
    }

    nonisolated private static func computeDiff(left: String, right: String) async throws -> DriveSideBySideDiff {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try DriveSideBySideDiff(left: left, right: right)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated private static func resolveThumbnailSide(
        version: DriveVersion?,
        fileExtension: String,
        readable: (any DriveReadable)?,
        loader: ThumbnailLoader?
    ) async -> CGImage? {
        guard let version, let readable, let loader,
              DriveThumbnails.supports(version: version, fileExtension: fileExtension) else {
            return nil
        }
        return try? await loader(version, fileExtension, readable)
    }
}
