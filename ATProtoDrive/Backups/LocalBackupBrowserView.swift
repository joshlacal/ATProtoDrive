//
//  LocalBackupBrowserView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import SwiftUI

/// Parsed node in a collapsible JSON outline tree for offline record inspection.
public struct BackupJSONTreeNode: Identifiable, Equatable, Sendable {
    public enum ValueKind: Equatable, Sendable {
        case object(count: Int)
        case array(count: Int)
        case string(String)
        case number(String)
        case bool(Bool)
        case null
    }

    public let id: String
    public let key: String?
    public let kind: ValueKind
    public let children: [BackupJSONTreeNode]

    public var isContainer: Bool { !children.isEmpty }

    /// Lazily serializes container subtrees into sorted pretty-printed JSON on demand,
    /// avoiding eager `JSONSerialization.data` overhead during tree parsing.
    nonisolated public var copyValue: String {
        switch kind {
        case .string(let text):
            return text
        case .number(let text):
            return text
        case .bool(let flag):
            return flag ? "true" : "false"
        case .null:
            return "null"
        case .object, .array:
            let object = toJSONObject()
            guard JSONSerialization.isValidJSONObject(object),
                  let data = try? JSONSerialization.data(
                      withJSONObject: object,
                      options: [.prettyPrinted, .sortedKeys]
                  ),
                  let text = String(data: data, encoding: .utf8) else {
                return collapsedSummary
            }
            return text
        }
    }

    nonisolated private var collapsedSummary: String {
        switch kind {
        case .object(let count):
            return "{\(count) \(count == 1 ? "key" : "keys")}"
        case .array(let count):
            return "[\(count) \(count == 1 ? "item" : "items")]"
        case .string(let text):
            return text
        case .number(let text):
            return text
        case .bool(let flag):
            return flag ? "true" : "false"
        case .null:
            return "null"
        }
    }

    nonisolated public static func parse(jsonString: String) -> [BackupJSONTreeNode] {
        PreparedBackupJSONTree.parse(jsonString: jsonString).nodes
    }

    nonisolated public static func allExpandableIDs(in nodes: [BackupJSONTreeNode]) -> Set<String> {
        var ids = Set<String>()
        func visit(_ node: BackupJSONTreeNode) {
            if node.isContainer {
                ids.insert(node.id)
                for child in node.children { visit(child) }
            }
        }
        for node in nodes { visit(node) }
        return ids
    }

    nonisolated internal func toJSONObject() -> Any {
        switch kind {
        case .object:
            var dict: [String: Any] = [:]
            dict.reserveCapacity(children.count)
            for child in children {
                if let key = child.key {
                    dict[key] = child.toJSONObject()
                }
            }
            return dict
        case .array:
            return children.map { $0.toJSONObject() }
        case .string(let text):
            return text
        case .number(let text):
            if let intVal = Int64(text) {
                return NSNumber(value: intVal)
            }
            if let uintVal = UInt64(text) {
                return NSNumber(value: uintVal)
            }
            if let decimal = Decimal(string: text), !decimal.isNaN {
                return NSDecimalNumber(decimal: decimal)
            }
            if let doubleVal = Double(text), doubleVal.isFinite {
                return NSNumber(value: doubleVal)
            }
            return text
        case .bool(let flag):
            return NSNumber(value: flag)
        case .null:
            return NSNull()
        }
    }
}

/// Flattened visible row projection for rendering `BackupJSONTreeNode` inside a `LazyVStack`.
struct BackupJSONVisibleRow: Identifiable, Equatable, Sendable {
    let node: BackupJSONTreeNode
    let depth: Int
    let isExpandable: Bool
    let isExpanded: Bool

    var id: String { node.id }
}

/// Pre-parsed, immutable `Sendable` JSON tree with single-pass expandable-container indexes.
struct PreparedBackupJSONTree: Equatable, Sendable {
    let nodes: [BackupJSONTreeNode]
    let allExpandableIDs: Set<String>
    let defaultExpandedIDs: Set<String>

    nonisolated static func parse(jsonString: String) -> PreparedBackupJSONTree {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return PreparedBackupJSONTree(nodes: [], allExpandableIDs: [], defaultExpandedIDs: [])
        }
        var allExpandableIDs = Set<String>()
        var defaultExpandedIDs = Set<String>()
        let nodes = makeNodes(
            from: object,
            path: "$",
            allExpandableIDs: &allExpandableIDs,
            defaultExpandedIDs: &defaultExpandedIDs
        )
        return PreparedBackupJSONTree(
            nodes: nodes,
            allExpandableIDs: allExpandableIDs,
            defaultExpandedIDs: defaultExpandedIDs
        )
    }

    nonisolated static func prepare(jsonString: String) async -> PreparedBackupJSONTree {
        guard !Task.isCancelled else {
            return PreparedBackupJSONTree(nodes: [], allExpandableIDs: [], defaultExpandedIDs: [])
        }
        let task = Task.detached(priority: .userInitiated) { () -> PreparedBackupJSONTree in
            guard !Task.isCancelled else {
                return PreparedBackupJSONTree(nodes: [], allExpandableIDs: [], defaultExpandedIDs: [])
            }
            return PreparedBackupJSONTree.parse(jsonString: jsonString)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated func flattenedVisibleRows(expanded: Set<String>) -> [BackupJSONVisibleRow] {
        var rows: [BackupJSONVisibleRow] = []
        rows.reserveCapacity(nodes.count)

        func visit(_ node: BackupJSONTreeNode, depth: Int) {
            let isExpandable = node.isContainer
            let isExpanded = isExpandable && expanded.contains(node.id)
            rows.append(
                BackupJSONVisibleRow(
                    node: node,
                    depth: depth,
                    isExpandable: isExpandable,
                    isExpanded: isExpanded
                )
            )
            if isExpanded {
                for child in node.children {
                    visit(child, depth: depth + 1)
                }
            }
        }

        for node in nodes {
            visit(node, depth: 0)
        }
        return rows
    }

    nonisolated private static func makeNodes(
        from value: Any,
        path: String,
        allExpandableIDs: inout Set<String>,
        defaultExpandedIDs: inout Set<String>
    ) -> [BackupJSONTreeNode] {
        if let dict = value as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            var nodes: [BackupJSONTreeNode] = []
            nodes.reserveCapacity(sortedKeys.count)
            for key in sortedKeys {
                nodes.append(
                    makeNode(
                        key: key,
                        value: dict[key] ?? NSNull(),
                        path: "\(path).\(key)",
                        depth: 0,
                        allExpandableIDs: &allExpandableIDs,
                        defaultExpandedIDs: &defaultExpandedIDs
                    )
                )
            }
            return nodes
        }
        if let array = value as? [Any] {
            var nodes: [BackupJSONTreeNode] = []
            nodes.reserveCapacity(array.count)
            for (index, element) in array.enumerated() {
                nodes.append(
                    makeNode(
                        key: "[\(index)]",
                        value: element,
                        path: "\(path)[\(index)]",
                        depth: 0,
                        allExpandableIDs: &allExpandableIDs,
                        defaultExpandedIDs: &defaultExpandedIDs
                    )
                )
            }
            return nodes
        }
        return [
            makeNode(
                key: nil,
                value: value,
                path: path,
                depth: 0,
                allExpandableIDs: &allExpandableIDs,
                defaultExpandedIDs: &defaultExpandedIDs
            )
        ]
    }

    nonisolated private static func makeNode(
        key: String?,
        value: Any,
        path: String,
        depth: Int,
        allExpandableIDs: inout Set<String>,
        defaultExpandedIDs: inout Set<String>
    ) -> BackupJSONTreeNode {
        if let dict = value as? [String: Any] {
            let sortedKeys = dict.keys.sorted()
            var children: [BackupJSONTreeNode] = []
            children.reserveCapacity(sortedKeys.count)
            for childKey in sortedKeys {
                children.append(
                    makeNode(
                        key: childKey,
                        value: dict[childKey] ?? NSNull(),
                        path: "\(path).\(childKey)",
                        depth: depth + 1,
                        allExpandableIDs: &allExpandableIDs,
                        defaultExpandedIDs: &defaultExpandedIDs
                    )
                )
            }
            if !children.isEmpty {
                allExpandableIDs.insert(path)
                if depth == 0 {
                    defaultExpandedIDs.insert(path)
                }
            }
            return BackupJSONTreeNode(
                id: path,
                key: key,
                kind: .object(count: dict.count),
                children: children
            )
        }
        if let array = value as? [Any] {
            var children: [BackupJSONTreeNode] = []
            children.reserveCapacity(array.count)
            for (index, element) in array.enumerated() {
                children.append(
                    makeNode(
                        key: "[\(index)]",
                        value: element,
                        path: "\(path)[\(index)]",
                        depth: depth + 1,
                        allExpandableIDs: &allExpandableIDs,
                        defaultExpandedIDs: &defaultExpandedIDs
                    )
                )
            }
            if !children.isEmpty {
                allExpandableIDs.insert(path)
                if depth == 0 {
                    defaultExpandedIDs.insert(path)
                }
            }
            return BackupJSONTreeNode(
                id: path,
                key: key,
                kind: .array(count: array.count),
                children: children
            )
        }
        if let string = value as? String {
            return BackupJSONTreeNode(id: path, key: key, kind: .string(string), children: [])
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return BackupJSONTreeNode(id: path, key: key, kind: .bool(number.boolValue), children: [])
            }
            return BackupJSONTreeNode(id: path, key: key, kind: .number(number.stringValue), children: [])
        }
        return BackupJSONTreeNode(id: path, key: key, kind: .null, children: [])
    }
}

@MainActor @Observable
private final class BackupBrowserFind {
    private(set) var request = 0
    @ObservationIgnored lazy var action = BrowserFocusSearchAction { [weak self] in
        self?.request &+= 1
    }
}

public struct LocalBackupBrowserView: View {
    public let package: BackupPackageSummary
    public let backupStore: BackupStore?
    public let service: BackupService
    public let initialCompareMode: Bool?
    public let onBack: (() -> Void)?

    @Environment(AccountStore.self) private var accountStore: AccountStore?

    public struct CollectionEntry: Identifiable, Hashable, Sendable {
        public let nsid: String
        public let count: Int

        public var id: String { nsid }

        public init(nsid: String, count: Int) {
            self.nsid = nsid
            self.count = count
        }
    }

    public struct RecordSortDescriptor: Hashable, Sendable {
        public enum Column: Hashable, Sendable {
            case collection
            case rkey
            case cid
        }

        public let column: Column
        public let ascending: Bool

        public init(column: Column, ascending: Bool = true) {
            self.column = column
            self.ascending = ascending
        }
    }

    private struct LoadRequest: Hashable {
        let packageID: UUID
        let attempt: Int
    }

    private struct TreeTaskKey: Equatable, Sendable {
        let recordID: BackupRecordEntry.ID
        let prettyJSON: String
    }

    private struct DiffTaskKey: Equatable, Sendable {
        let recordID: BackupRecordEntry.ID
        let baselineJSON: String?
        let targetJSON: String?
    }

    private struct CollectionGroup: Identifiable, Sendable {
        let nsid: String
        let entries: [BackupRecordDiffEntry]
        let memberIDs: [BackupRecordEntry.ID]
        let displayRecords: [BackupRecordEntry]
        let summary: BackupCollectionDeltaSummary

        var id: String { nsid }
        var blobCount: Int { summary.blobCount }
    }

    private struct DerivedDiffSnapshot: Sendable {
        let diff: BackupSnapshotDiff
        let allEntryIDs: [BackupRecordEntry.ID]
        let entriesByID: [BackupRecordEntry.ID: BackupRecordDiffEntry]
        let collectionGroups: [CollectionGroup]
        let filtered: [BackupRecordDiffEntry]
        let visibleEntryIDs: [BackupRecordEntry.ID]
    }

    private struct FilteredEntriesResult: Sendable {
        let filtered: [BackupRecordDiffEntry]
        let visibleIDs: [BackupRecordEntry.ID]
    }

    private struct SelectionSnapshot: Equatable, Sendable {
        let checkedEntries: [BackupRecordDiffEntry]
        let checkedDisplayRecords: [BackupRecordEntry]
        let checkedByteSize: Int64
        let checkedBlobCount: Int
        let allCollectionsState: BackupSelectionState
        let visibleHeaderState: BackupSelectionState
        let collectionStates: [String: BackupSelectionState]

        static let empty = SelectionSnapshot(
            checkedEntries: [],
            checkedDisplayRecords: [],
            checkedByteSize: 0,
            checkedBlobCount: 0,
            allCollectionsState: .off,
            visibleHeaderState: .off,
            collectionStates: [:]
        )

        static func compute(
            diff: BackupSnapshotDiff,
            collectionGroups: [CollectionGroup],
            visibleEntryIDs: [BackupRecordEntry.ID],
            checkedIDs: Set<BackupRecordEntry.ID>
        ) -> SelectionSnapshot {
            guard !checkedIDs.isEmpty else {
                return .empty
            }

            var checkedEntries: [BackupRecordDiffEntry] = []
            var checkedDisplayRecords: [BackupRecordEntry] = []
            let capacity = min(checkedIDs.count, diff.entries.count)
            checkedEntries.reserveCapacity(capacity)
            checkedDisplayRecords.reserveCapacity(capacity)
            var byteSize: Int64 = 0
            var blobCount = 0

            for entry in diff.entries where checkedIDs.contains(entry.id) {
                checkedEntries.append(entry)
                checkedDisplayRecords.append(entry.displayRecord)
                byteSize += entry.estimatedExportBytes
                blobCount += entry.referencedBlobs.count
            }

            let allState: BackupSelectionState
            if diff.entries.isEmpty || checkedEntries.isEmpty {
                allState = .off
            } else if checkedEntries.count == diff.entries.count {
                allState = .on
            } else {
                allState = .mixed
            }

            let visibleState = BackupSelectionCoordinator.selectionState(
                for: visibleEntryIDs,
                checkedIDs: checkedIDs
            )

            var collectionStates: [String: BackupSelectionState] = [:]
            collectionStates.reserveCapacity(collectionGroups.count)
            for group in collectionGroups {
                collectionStates[group.nsid] = BackupSelectionCoordinator.selectionState(
                    for: group.memberIDs,
                    checkedIDs: checkedIDs
                )
            }

            return SelectionSnapshot(
                checkedEntries: checkedEntries,
                checkedDisplayRecords: checkedDisplayRecords,
                checkedByteSize: byteSize,
                checkedBlobCount: blobCount,
                allCollectionsState: allState,
                visibleHeaderState: visibleState,
                collectionStates: collectionStates
            )
        }
    }

    private enum CollectionFilter: Hashable {
        case all
        case collection(String)

        var collectionNSID: String? {
            switch self {
            case .all:
                return nil
            case .collection(let nsid):
                return nsid
            }
        }
    }

    private enum InspectorMode: String, CaseIterable, Identifiable {
        case diff = "Diff"
        case tree = "Tree"
        case raw = "Raw JSON"

        var id: String { rawValue }
    }

    private enum SortColumn: Hashable, Sendable {
        case collection
        case rkey
        case cid
        case delta
    }

    private enum ComparisonState: Equatable {
        case singleSnapshot
        case localSnapshot(baselineID: UUID)
        case liveRemote
    }

    // Core snapshot state
    @State private var activePackage: BackupPackageSummary
    @State private var targetRecords: [BackupRecordEntry] = []
    @State private var baselineRecords: [BackupRecordEntry]?
    @State private var liveRecords: [BackupRecordEntry]?
    @State private var comparisonState: ComparisonState = .singleSnapshot
    @State private var activeSnapshotDiff: BackupSnapshotDiff = .singleSnapshot([])
    @State private var allEntryIDs: [BackupRecordEntry.ID] = []
    @State private var entriesByID: [BackupRecordEntry.ID: BackupRecordDiffEntry] = [:]
    @State private var collectionGroups: [CollectionGroup] = []
    @State private var filteredEntries: [BackupRecordDiffEntry] = []
    @State private var visibleEntryIDs: [BackupRecordEntry.ID] = []
    @State private var selectionSnapshot: SelectionSnapshot = .empty
    @State private var blobMetadataCache = BackupBlobMetadataCache()
    @State private var isLoadingRecords = false
    @State private var isLoadingLive = false
    @State private var liveComparisonError: String?
    @State private var loadError: String?
    @State private var reloadAttempt = 0
    @State private var filterTask: Task<Void, Never>?
    @State private var filterGeneration: UInt64 = 0
    @State private var baselineLoadTask: Task<Void, Never>?
    @State private var liveLoadTask: Task<Void, Never>?

    // Filtering, sorting & selection state
    @State private var selectedCollectionFilter: CollectionFilter = .all
    @State private var diffFilter: BackupDiffFilter = .all
    @State private var searchText = ""
    @State private var find = BackupBrowserFind()
    @FocusState private var isSearchFocused: Bool
    @State private var sortColumn: SortColumn = .collection
    @State private var sortAscending = true
    @State private var checkedRecordIDs: Set<BackupRecordEntry.ID> = []
    @State private var focusedRecordID: BackupRecordEntry.ID?

    // Inspector & chrome state
    @State private var inspectorMode: InspectorMode = .tree
    @State private var expandedJSONNodes = Set<String>()
    @State private var preparedJSONTree: PreparedBackupJSONTree?
    @State private var preparedTreeKey: TreeTaskKey?
    @State private var isPreparingJSONTree = false
    @State private var preparedDiffLines: [BackupJSONDiffLine] = []
    @State private var preparedDiffCounts = BackupJSONDiffCounts(added: 0, modified: 0, removed: 0, context: 0)
    @State private var preparedDiffKey: DiffTaskKey?
    @State private var isPreparingDiff = false
    @State private var showingMetadataPopover = false
    @State private var verificationReport: BackupVerificationReport?
    @State private var isVerifying = false
    @State private var verificationError: String?
    @State private var transientStatusText: String?
    @State private var transientStatusTask: Task<Void, Never>?
    @State private var exportError: String?

    #if DEBUG
    private let previewTimelineOverride: [BackupPackageSummary]?
    private let skipInitialLoadForPreview: Bool
    #endif

    public init(
        package: BackupPackageSummary,
        backupStore: BackupStore? = nil,
        service: BackupService = BackupService(),
        initialCompareMode: Bool? = nil,
        onBack: (() -> Void)? = nil
    ) {
        self.package = package
        self.backupStore = backupStore
        self.service = service
        self.initialCompareMode = initialCompareMode
        self.onBack = onBack
        self._activePackage = State(initialValue: package)
        #if DEBUG
        self.previewTimelineOverride = nil
        self.skipInitialLoadForPreview = false
        #endif
    }

    #if DEBUG
    init(
        previewTargetPackage: BackupPackageSummary,
        previewBaselinePackage: BackupPackageSummary,
        baselineRecords: [BackupRecordEntry],
        targetRecords: [BackupRecordEntry],
        focusedID: BackupRecordEntry.ID? = nil
    ) {
        self.package = previewTargetPackage
        self.backupStore = nil
        self.service = BackupService()
        self.initialCompareMode = true
        self.onBack = {}
        self.previewTimelineOverride = [previewBaselinePackage, previewTargetPackage]
        self.skipInitialLoadForPreview = true

        let diff = BackupSnapshotDiff.compute(baseline: baselineRecords, target: targetRecords)
        let derived = Self.buildDerivedDiffSnapshot(
            diff: diff,
            collection: nil,
            deltaFilter: .changed,
            query: "",
            sortColumn: .collection,
            sortAscending: true
        )
        let initialFocusID = focusedID ?? derived.filtered.first?.id
        _activePackage = State(initialValue: previewTargetPackage)
        _targetRecords = State(initialValue: targetRecords)
        _baselineRecords = State(initialValue: baselineRecords)
        _comparisonState = State(initialValue: .localSnapshot(baselineID: previewBaselinePackage.id))
        _diffFilter = State(initialValue: .changed)
        _inspectorMode = State(initialValue: .diff)
        _activeSnapshotDiff = State(initialValue: derived.diff)
        _allEntryIDs = State(initialValue: derived.allEntryIDs)
        _entriesByID = State(initialValue: derived.entriesByID)
        _collectionGroups = State(initialValue: derived.collectionGroups)
        _filteredEntries = State(initialValue: derived.filtered)
        _visibleEntryIDs = State(initialValue: derived.visibleEntryIDs)
        _selectionSnapshot = State(initialValue: .empty)
        _focusedRecordID = State(initialValue: initialFocusID)
        if let initialFocusID, let entry = derived.entriesByID[initialFocusID] {
            let lines = BackupJSONDiffEngine.unifiedDiff(
                baselineJSON: entry.baselineRecord?.prettyJSON,
                targetJSON: entry.targetRecord?.prettyJSON
            )
            let counts = BackupJSONDiffEngine.counts(in: lines)
            let diffKey = DiffTaskKey(
                recordID: entry.id,
                baselineJSON: entry.baselineRecord?.prettyJSON,
                targetJSON: entry.targetRecord?.prettyJSON
            )
            _preparedDiffLines = State(initialValue: lines)
            _preparedDiffCounts = State(initialValue: counts)
            _preparedDiffKey = State(initialValue: diffKey)
        }
    }
    #endif

    nonisolated public static func filterRecords(
        _ records: [BackupRecordEntry],
        collection: String?,
        query: String
    ) -> [BackupRecordEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return records.filter { entry in
            if let collection, !collection.isEmpty, entry.collection != collection {
                return false
            }
            guard !trimmed.isEmpty else { return true }
            return entry.collection.localizedStandardContains(trimmed)
                || entry.rkey.localizedStandardContains(trimmed)
                || entry.cid.localizedStandardContains(trimmed)
                || entry.prettyJSON.localizedStandardContains(trimmed)
        }
    }

    nonisolated public static func buildCollectionEntries(
        from records: [BackupRecordEntry]
    ) -> [CollectionEntry] {
        Dictionary(grouping: records, by: \.collection)
            .map { CollectionEntry(nsid: $0.key, count: $0.value.count) }
            .sorted { $0.nsid < $1.nsid }
    }

    nonisolated public static func buildRecordsByID(
        from records: [BackupRecordEntry]
    ) -> [BackupRecordEntry.ID: BackupRecordEntry] {
        var lookup: [BackupRecordEntry.ID: BackupRecordEntry] = [:]
        lookup.reserveCapacity(records.count)
        for record in records where lookup[record.id] == nil {
            lookup[record.id] = record
        }
        return lookup
    }

    nonisolated public static func sortDescriptors(
        from comparators: [KeyPathComparator<BackupRecordEntry>]
    ) -> [RecordSortDescriptor] {
        comparators.compactMap { comparator in
            let ascending = comparator.order == .forward
            if comparator.keyPath == \BackupRecordEntry.collection {
                return RecordSortDescriptor(column: .collection, ascending: ascending)
            } else if comparator.keyPath == \BackupRecordEntry.rkey {
                return RecordSortDescriptor(column: .rkey, ascending: ascending)
            } else if comparator.keyPath == \BackupRecordEntry.cid {
                return RecordSortDescriptor(column: .cid, ascending: ascending)
            }
            return nil
        }
    }

    nonisolated public static func sortComparators(
        for descriptors: [RecordSortDescriptor]
    ) -> [KeyPathComparator<BackupRecordEntry>] {
        descriptors.map { descriptor in
            let order: SortOrder = descriptor.ascending ? .forward : .reverse
            switch descriptor.column {
            case .collection:
                return KeyPathComparator(\.collection, order: order)
            case .rkey:
                return KeyPathComparator(\.rkey, order: order)
            case .cid:
                return KeyPathComparator(\.cid, order: order)
            }
        }
    }

    nonisolated public static func filterAndSortRecords(
        _ records: [BackupRecordEntry],
        collection: String?,
        query: String,
        sortDescriptors: [RecordSortDescriptor]
    ) -> [BackupRecordEntry] {
        let filtered = filterRecords(records, collection: collection, query: query)
        let comparators = sortComparators(for: sortDescriptors)
        guard !comparators.isEmpty else { return filtered }
        return filtered.sorted(using: comparators)
    }

    nonisolated private static func runOffMainActor<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated private static func buildCollectionGroups(
        from diff: BackupSnapshotDiff
    ) -> [CollectionGroup] {
        let grouped = Dictionary(grouping: diff.entries, by: \.collection)
        return diff.collectionSummaries.map { summary in
            let entries = grouped[summary.nsid] ?? []
            var memberIDs: [BackupRecordEntry.ID] = []
            memberIDs.reserveCapacity(entries.count)
            var displayRecords: [BackupRecordEntry] = []
            displayRecords.reserveCapacity(entries.count)
            for entry in entries {
                memberIDs.append(entry.id)
                displayRecords.append(entry.displayRecord)
            }
            return CollectionGroup(
                nsid: summary.nsid,
                entries: entries,
                memberIDs: memberIDs,
                displayRecords: displayRecords,
                summary: summary
            )
        }
    }

    nonisolated private static func buildEntriesByID(
        from diff: BackupSnapshotDiff
    ) -> [BackupRecordEntry.ID: BackupRecordDiffEntry] {
        var lookup: [BackupRecordEntry.ID: BackupRecordDiffEntry] = [:]
        lookup.reserveCapacity(diff.entries.count)
        for entry in diff.entries where lookup[entry.id] == nil {
            lookup[entry.id] = entry
        }
        return lookup
    }

    nonisolated private static func filterAndSortDiffEntries(
        _ diff: BackupSnapshotDiff,
        collection: String?,
        deltaFilter: BackupDiffFilter,
        query: String,
        sortColumn: SortColumn,
        sortAscending: Bool
    ) -> [BackupRecordDiffEntry] {
        let base = diff.filtered(
            collection: collection,
            deltaFilter: deltaFilter,
            query: query
        )
        return base.sorted { lhs, rhs in
            let ordered: Bool
            switch sortColumn {
            case .collection:
                ordered = lhs.collection != rhs.collection
                    ? lhs.collection < rhs.collection
                    : lhs.rkey < rhs.rkey
            case .rkey:
                ordered = lhs.rkey != rhs.rkey
                    ? lhs.rkey < rhs.rkey
                    : lhs.collection < rhs.collection
            case .cid:
                ordered = lhs.cid < rhs.cid
            case .delta:
                ordered = deltaSortRank(lhs.status) < deltaSortRank(rhs.status)
            }
            return sortAscending ? ordered : !ordered
        }
    }

    nonisolated private static func buildDerivedDiffSnapshot(
        diff: BackupSnapshotDiff,
        collection: String?,
        deltaFilter: BackupDiffFilter,
        query: String,
        sortColumn: SortColumn,
        sortAscending: Bool
    ) -> DerivedDiffSnapshot {
        let filtered = filterAndSortDiffEntries(
            diff,
            collection: collection,
            deltaFilter: deltaFilter,
            query: query,
            sortColumn: sortColumn,
            sortAscending: sortAscending
        )
        return DerivedDiffSnapshot(
            diff: diff,
            allEntryIDs: diff.entries.map(\.id),
            entriesByID: buildEntriesByID(from: diff),
            collectionGroups: buildCollectionGroups(from: diff),
            filtered: filtered,
            visibleEntryIDs: filtered.map(\.id)
        )
    }

    // MARK: - Derived Data

    private var timelinePackages: [BackupPackageSummary] {
        #if DEBUG
        if let previewTimelineOverride {
            return previewTimelineOverride
        }
        #endif
        if let backupStore {
            return backupStore.timelinePackages(matching: activePackage)
        }
        return [activePackage]
    }

    private var comparisonPairLabel: String {
        let targetDate = activePackage.manifest.createdAt.formatted(.dateTime.month(.abbreviated).day())
        switch comparisonState {
        case .singleSnapshot:
            return "\(targetDate) Snapshot"
        case .localSnapshot(let baselineID):
            if let baseline = timelinePackages.first(where: { $0.id == baselineID }) {
                let baseDate = baseline.manifest.createdAt.formatted(.dateTime.month(.abbreviated).day())
                return "\(baseDate) (A) → \(targetDate) (B)"
            }
            return "Baseline (A) → \(targetDate) (B)"
        case .liveRemote:
            return "\(targetDate) (A) → \(liveAnchorTitle) (B)"
        }
    }

    private var isComparing: Bool {
        comparisonState != .singleSnapshot
    }

    private var focusedEntry: BackupRecordDiffEntry? {
        guard let focusedRecordID else { return nil }
        return entriesByID[focusedRecordID]
    }

    private func refreshSelectionSnapshot() {
        selectionSnapshot = SelectionSnapshot.compute(
            diff: activeSnapshotDiff,
            collectionGroups: collectionGroups,
            visibleEntryIDs: visibleEntryIDs,
            checkedIDs: checkedRecordIDs
        )
    }

    private var activeTreeTaskKey: TreeTaskKey? {
        guard inspectorMode == .tree, let entry = focusedEntry else { return nil }
        return TreeTaskKey(recordID: entry.id, prettyJSON: entry.prettyJSON)
    }

    private var activeDiffTaskKey: DiffTaskKey? {
        guard inspectorMode == .diff, isComparing, let entry = focusedEntry else { return nil }
        return DiffTaskKey(
            recordID: entry.id,
            baselineJSON: entry.baselineRecord?.prettyJSON,
            targetJSON: entry.targetRecord?.prettyJSON
        )
    }

    private var activeVerificationReport: BackupVerificationReport? {
        verificationReport ?? backupStore?.verificationReports[activePackage.id]
    }

    private var liveAnchorTitle: String {
        activePackage.manifest.isSpaceBackup ? "Live Space" : "Live Repository"
    }

    private var snapshotTitleDate: String {
        activePackage.manifest.createdAt.formatted(.dateTime.month(.abbreviated).day())
    }

    private var activeAccountForLiveSpace: AccountStore.Account? {
        guard let accountStore else { return nil }
        if let exact = accountStore.account(for: activePackage.manifest.did) {
            return exact
        }
        return accountStore.accounts.first
    }

    // MARK: - Body

    public var body: some View {
        VStack(spacing: 0) {
            topToolbar
            Divider()
            metadataHeaderStrip
            Divider()
            timelineScrubberBar
            if isComparing {
                Divider()
                diffSummaryStrip
            }
            Divider()

            if let loadError {
                ContentUnavailableView {
                    Label("Unable to Read Local Backup", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(loadError)
                } actions: {
                    Button("Retry") { reloadAttempt += 1 }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    collectionsSidebar
                        .frame(minWidth: 195, idealWidth: 230, maxWidth: 280, maxHeight: .infinity)

                    recordsTablePane
                        .frame(minWidth: 420, idealWidth: 590, maxWidth: .infinity, maxHeight: .infinity)

                    inspectorPane
                        .frame(minWidth: 290, idealWidth: 345, maxWidth: 500, maxHeight: .infinity)
                }
            }

            Divider()
            bottomStatusBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DriveTheme.workspaceCanvas)
        .focusedSceneValue(\.browserFocusSearchAction, (loadError == nil && exportError == nil) ? find.action : nil)
        .onChange(of: find.request) { _, _ in
            guard loadError == nil, exportError == nil else { return }
            isSearchFocused = true
        }
        .task(id: LoadRequest(packageID: package.id, attempt: reloadAttempt)) {
            #if DEBUG
            if skipInitialLoadForPreview { return }
            #endif
            await initializeSnapshotView(for: package)
        }
        .onChange(of: selectedCollectionFilter) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: diffFilter) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: searchText) { _, newValue in
            scheduleFilterUpdate(debounced: !newValue.isEmpty)
        }
        .onChange(of: sortColumn) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: sortAscending) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: checkedRecordIDs) { _, _ in
            refreshSelectionSnapshot()
        }
        .task(id: activeTreeTaskKey) {
            guard let key = activeTreeTaskKey else {
                isPreparingJSONTree = false
                return
            }
            if preparedTreeKey == key {
                isPreparingJSONTree = false
                return
            }
            isPreparingJSONTree = true
            let prepared = await PreparedBackupJSONTree.prepare(jsonString: key.prettyJSON)
            guard !Task.isCancelled, activeTreeTaskKey == key else { return }
            preparedJSONTree = prepared
            preparedTreeKey = key
            expandedJSONNodes = prepared.defaultExpandedIDs
            isPreparingJSONTree = false
        }
        .task(id: activeDiffTaskKey) {
            guard let key = activeDiffTaskKey else {
                isPreparingDiff = false
                return
            }
            if preparedDiffKey == key {
                isPreparingDiff = false
                return
            }
            isPreparingDiff = true
            let result = (try? await Self.runOffMainActor { () -> ([BackupJSONDiffLine], BackupJSONDiffCounts) in
                let lines = BackupJSONDiffEngine.unifiedDiff(
                    baselineJSON: key.baselineJSON,
                    targetJSON: key.targetJSON
                )
                return (lines, BackupJSONDiffEngine.counts(in: lines))
            }) ?? ([], BackupJSONDiffCounts(added: 0, modified: 0, removed: 0, context: 0))
            guard !Task.isCancelled, activeDiffTaskKey == key else { return }
            preparedDiffLines = result.0
            preparedDiffCounts = result.1
            preparedDiffKey = key
            isPreparingDiff = false
        }
        .onDisappear {
            transientStatusTask?.cancel()
            transientStatusTask = nil
            filterTask?.cancel()
            filterTask = nil
            baselineLoadTask?.cancel()
            baselineLoadTask = nil
            liveLoadTask?.cancel()
            liveLoadTask = nil
        }
        .alert(
            "Export Failed",
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { exportError = nil }
        } message: {
            if let exportError {
                Text(exportError)
            }
        }
    }

    // MARK: - Top Toolbar

    private var topToolbar: some View {
        HStack(spacing: 10) {
            if let onBack {
                Button {
                    onBack()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.body.weight(.medium))
                }
                .buttonStyle(.borderless)
                .help("Back to Repository Snapshots")
                .accessibilityLabel("Back to Repository Snapshots")
            }

            // Breadcrumb: Repository Snapshots > @handle > Dec 27 Snapshot
            HStack(spacing: 5) {
                Text("Repository Snapshots")
                    .foregroundStyle(.secondary)
                    .onTapGesture { onBack?() }
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(activePackage.manifest.displayTarget)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text("\(snapshotTitleDate) Snapshot")
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .font(.callout)
            .layoutPriority(1)

            Spacer(minLength: 8)

            if let transientStatusText {
                Text(transientStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            // Capsule search field
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search records, CIDs…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isSearchFocused)
                    .onExitCommand {
                        searchText = ""
                        isSearchFocused = false
                    }
                if !searchText.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") {
                        searchText = ""
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minWidth: 160, idealWidth: 215, maxWidth: 260)
            .background(DriveTheme.elevatedControlFill, in: Capsule())
            .overlay(Capsule().strokeBorder(isSearchFocused ? DriveTheme.systemAccent : .clear, lineWidth: 2))

            // Primary selective export button
            Button {
                exportCheckedRecords()
            } label: {
                if checkedRecordIDs.isEmpty {
                    Text("Export Selected…")
                } else {
                    Text("Export Selected (\(checkedRecordIDs.count))")
                        .monospacedDigit()
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(checkedRecordIDs.isEmpty)
            .help("Export checked records and blob references to a folder")

            // Overflow actions preserving verification, Reveal, whole-package export, SHA-256
            Menu {
                Button {
                    Task { await runVerification(policy: .onlineCryptographic) }
                } label: {
                    Label("Verify Integrity (Online)", systemImage: "checkmark.shield")
                }
                .disabled(isVerifying)

                if !activePackage.manifest.isSpaceBackup {
                    Button {
                        Task { await runVerification(policy: .offlineStructuralOnly) }
                    } label: {
                        Label("Verify Offline (Structure Only)", systemImage: "shield")
                    }
                    .disabled(isVerifying)
                }

                Divider()

                Button {
                    if let backupStore {
                        backupStore.revealInFinder(package: activePackage)
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([activePackage.packageURL])
                    }
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }

                Button {
                    exportWholePackage()
                } label: {
                    Label("Export Full Package…", systemImage: "square.and.arrow.up")
                }

                Button {
                    copyToPasteboard(activePackage.manifest.carSHA256, label: "Copied SHA-256")
                } label: {
                    Label("Copy Archive SHA-256", systemImage: "doc.on.doc")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Snapshot actions")
            .accessibilityLabel("Snapshot actions")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - Hairline Metadata Header Strip (Replaces GroupBox)

    private var metadataHeaderStrip: some View {
        let formatBadge = activePackage.manifest.isSpaceBackup ? "STAR" : "CAR"
        let shortSHA = String(activePackage.manifest.carSHA256.prefix(10))

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                Text(formatBadge)
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                Text(activePackage.manifest.originLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            verticalHairline

            HStack(spacing: 4) {
                Text("Commit")
                    .foregroundStyle(.secondary)
                Text(activePackage.manifest.commitRev ?? "—")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
            }

            verticalHairline

            HStack(spacing: 4) {
                Text("Archive")
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: activePackage.manifest.carByteCount, countStyle: .file))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }

            if !shortSHA.isEmpty {
                verticalHairline
                Button {
                    copyToPasteboard(activePackage.manifest.carSHA256, label: "Copied SHA-256")
                } label: {
                    HStack(spacing: 4) {
                        Text("SHA-256")
                            .foregroundStyle(.secondary)
                        Text("\(shortSHA)…")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                    }
                }
                .buttonStyle(.plain)
                .help("Click to copy full SHA-256: \(activePackage.manifest.carSHA256)")
            }

            if let handle = activePackage.manifest.handle, !handle.isEmpty {
                verticalHairline
                Text("@\(handle)")
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                showingMetadataPopover.toggle()
            } label: {
                compactVerificationReadout
            }
            .buttonStyle(.plain)
            .help("Inspect SHA-256, signing key, and cryptographic verification details")
            .popover(isPresented: $showingMetadataPopover, arrowEdge: .bottom) {
                metadataDetailPopover
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(DriveTheme.subtleSurfaceFill)
    }

    private var diffSummaryStrip: some View {
        let diff = activeSnapshotDiff
        let changedCols = diff.changedCollectionCount
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption2)
                    .foregroundStyle(DriveTheme.systemAccent)
                Text(comparisonPairLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            verticalHairline

            HStack(spacing: 8) {
                diffCountPill(prefix: "+", count: diff.addedCount, label: "added", tint: DriveTheme.encryptedGreen)
                diffCountPill(prefix: "~", count: diff.modifiedCount, label: "modified", tint: DriveTheme.conflictAmber)
                diffCountPill(prefix: "-", count: diff.removedCount, label: "removed", tint: DriveTheme.destructiveRed)
            }

            verticalHairline

            Text("\(changedCols) \(changedCols == 1 ? "collection" : "collections") changed")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer(minLength: 8)

            Button("Single Snapshot") {
                resetToSingleSnapshot()
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .foregroundStyle(DriveTheme.systemAccent)
            .help("Exit snapshot comparison and inspect this snapshot alone")
        }
        .padding(.horizontal, 16)
        .frame(height: 30)
        .background(DriveTheme.selectionFill.opacity(0.45))
    }

    private func diffCountPill(prefix: String, count: Int, label: String, tint: Color) -> some View {
        Text("\(prefix)\(count) \(label)")
            .font(.system(.caption, design: .monospaced).weight(count > 0 ? .semibold : .regular))
            .foregroundStyle(count > 0 ? tint : .secondary)
            .monospacedDigit()
    }

    private var verticalHairline: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.28))
            .frame(width: 1, height: 12)
    }

    private var metadataDetailPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Snapshot Verification & Manifest")
                    .font(.headline)
                Spacer()
                compactVerificationReadout
            }

            Divider()

            if let verificationError {
                Label(verificationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let report = activeVerificationReport, !report.issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.issues, id: \.self) { issue in
                        Text("• \(issue)")
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
            }

            if let report = activeVerificationReport, !report.notices.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(report.notices, id: \.self) { notice in
                        Text("• \(notice)")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    popoverField("Origin", value: activePackage.manifest.originLabel)
                    popoverField("DID", value: activePackage.manifest.did, monospaced: true)
                    if let handle = activePackage.manifest.handle, !handle.isEmpty {
                        popoverField("Handle", value: "@\(handle)")
                    }
                    if let spaceURI = activePackage.manifest.spaceURI, !spaceURI.isEmpty {
                        popoverField("Space URI", value: spaceURI, monospaced: true)
                    }
                    popoverField("PDS URL", value: activePackage.manifest.pdsURL.absoluteString, monospaced: true)
                    if let rev = activePackage.manifest.commitRev, !rev.isEmpty {
                        popoverField("Commit Rev", value: rev, monospaced: true)
                    }
                    if let cid = activePackage.manifest.commitCID, !cid.isEmpty {
                        popoverField("Commit CID", value: cid, monospaced: true)
                    }
                    popoverField("Archive File", value: activePackage.manifest.carFilename, monospaced: true)
                    popoverField(
                        "Archive Size",
                        value: ByteCountFormatter.string(fromByteCount: activePackage.manifest.carByteCount, countStyle: .file)
                    )
                    popoverField("Archive SHA-256", value: activePackage.manifest.carSHA256, monospaced: true)
                    popoverField("Verification Tier", value: manifestVerificationTierLabel)
                    if let key = activePackage.manifest.verifiedSigningKeyMultibase, !key.isEmpty {
                        popoverField("Verified #atproto Key", value: key, monospaced: true)
                    }
                    popoverField("Summary", value: activePackage.manifest.verificationSummary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 280)

            Divider()

            HStack(spacing: 8) {
                Button {
                    copyToPasteboard(activePackage.manifest.carSHA256, label: "Copied SHA-256")
                } label: {
                    Label("Copy SHA-256", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button {
                    Task { await runVerification(policy: .onlineCryptographic) }
                } label: {
                    Label("Verify Integrity", systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isVerifying)
            }
        }
        .padding(14)
        .frame(width: 400)
    }

    private func popoverField(_ label: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .caption)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var compactVerificationReadout: some View {
        if isVerifying {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text("Verifying…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else if verificationError != nil {
            Label("Verification Error", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
        } else if let report = activeVerificationReport {
            switch report.tier {
            case .cryptographicallyVerified where report.isValid:
                Label("Cryptographically Verified", systemImage: "checkmark.shield.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            case .structurallyVerifiedOffline where report.isValid:
                Label("Offline Intact", systemImage: "checkmark.shield")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            default:
                Label("Integrity Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
            }
        } else if activePackage.manifest.isCryptographicallyVerifiedInManifest {
            Label("Cryptographically Verified", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
        } else if activePackage.manifest.effectiveVerificationTier == .structurallyVerifiedOffline {
            Label("Offline Structural", systemImage: "checkmark.shield")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Horizontal Timeline Snapshot Scrubber

    private var timelineScrubberBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Timeline")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                timelineTrack
                    .frame(maxWidth: .infinity)

                deltaFilterControl
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if let liveComparisonError {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(liveComparisonError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Dismiss") {
                        self.liveComparisonError = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.08))
            }
        }
    }

    private var timelineTrack: some View {
        let packages = timelinePackages
        let totalStops = packages.count + 1 // local snapshots + Live anchor
        let activeRange = activeComparisonStopIndices(in: packages)

        return GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let horizontalInset: CGFloat = 28
            let usableWidth = max(width - (horizontalInset * 2), 1)
            let stepWidth: CGFloat = totalStops > 1 ? usableWidth / CGFloat(totalStops - 1) : 0

            ZStack(alignment: .leading) {
                // Base hairline track
                Rectangle()
                    .fill(Color.secondary.opacity(0.32))
                    .frame(width: totalStops > 1 ? usableWidth : 0, height: 1)
                    .offset(x: horizontalInset, y: -7)

                // Active blue comparison range connecting Snapshot A and Snapshot B / Live
                if let range = activeRange, totalStops > 1 {
                    let startX = horizontalInset + CGFloat(range.lowerBound) * stepWidth
                    let endX = horizontalInset + CGFloat(range.upperBound) * stepWidth
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: max(endX - startX, 2), height: 2)
                        .offset(x: startX, y: -7)
                }

                // Chronological tick stops
                HStack(spacing: 0) {
                    ForEach(packages) { snapshot in
                        timelineLocalStopButton(for: snapshot)
                            .frame(maxWidth: .infinity)
                    }
                    timelineLiveAnchorButton
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .frame(height: 30)
    }

    private func activeComparisonStopIndices(in packages: [BackupPackageSummary]) -> ClosedRange<Int>? {
        guard let targetIdx = packages.firstIndex(where: { $0.id == activePackage.id }) else {
            return nil
        }
        switch comparisonState {
        case .singleSnapshot:
            return nil
        case .localSnapshot(let baselineID):
            guard let baseIdx = packages.firstIndex(where: { $0.id == baselineID }) else { return nil }
            return min(baseIdx, targetIdx) ... max(baseIdx, targetIdx)
        case .liveRemote:
            let liveIdx = packages.count
            return min(targetIdx, liveIdx) ... max(targetIdx, liveIdx)
        }
    }

    private func timelineLocalStopButton(for snapshot: BackupPackageSummary) -> some View {
        let isBaseline: Bool = {
            if case .localSnapshot(let baseID) = comparisonState {
                return baseID == snapshot.id
            }
            if case .liveRemote = comparisonState {
                return snapshot.id == activePackage.id
            }
            return false
        }()
        let isTarget: Bool = {
            switch comparisonState {
            case .singleSnapshot, .localSnapshot:
                return snapshot.id == activePackage.id
            case .liveRemote:
                return false
            }
        }()
        let isHighlighted = isBaseline || isTarget
        let shortDate = snapshot.manifest.createdAt.formatted(.dateTime.month(.abbreviated).day())
        let labelText: String = {
            if isBaseline && isComparing {
                return "\(shortDate) (A)"
            }
            if isTarget && isComparing {
                return "\(shortDate) (B)"
            }
            return shortDate
        }()

        return Button {
            selectTimelineSnapshot(snapshot)
        } label: {
            VStack(spacing: 3) {
                Circle()
                    .fill(isHighlighted ? Color.accentColor : Color.secondary.opacity(0.65))
                    .frame(width: isHighlighted ? 9 : 7, height: isHighlighted ? 9 : 7)
                Text(labelText)
                    .font(.caption2.weight(isHighlighted ? .semibold : .regular))
                    .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .help(
            isBaseline
                ? "Click to clear comparison and inspect single snapshot"
                : "Compare against snapshot from \(snapshot.manifest.createdAt.formatted(date: .abbreviated, time: .shortened))"
        )
    }

    private var timelineLiveAnchorButton: some View {
        let isLiveActive = comparisonState == .liveRemote
        return Button {
            toggleLiveComparison()
        } label: {
            VStack(spacing: 3) {
                if isLoadingLive {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 9, height: 9)
                } else {
                    Circle()
                        .strokeBorder(isLiveActive ? Color.accentColor : Color.secondary.opacity(0.75), lineWidth: 1.5)
                        .background(Circle().fill(isLiveActive ? Color.accentColor : Color.clear))
                        .frame(width: isLiveActive ? 9 : 7, height: isLiveActive ? 9 : 7)
                }
                Text(isLiveActive ? "\(liveAnchorTitle) (B)" : liveAnchorTitle)
                    .font(.caption2.weight(isLiveActive ? .semibold : .regular))
                    .foregroundStyle(isLiveActive ? Color.accentColor : .secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .disabled(isLoadingLive)
        .help("Compare this snapshot against \(liveAnchorTitle)")
    }

    private var deltaFilterControl: some View {
        let diff = activeSnapshotDiff
        return HStack(spacing: 2) {
            ForEach(BackupDiffFilter.allCases) { filter in
                let isSelected = (isComparing ? diffFilter : .all) == filter
                let count = diff.count(for: filter)
                let isDisabled = !isComparing && filter != .all
                Button {
                    diffFilter = filter
                } label: {
                    Text("\(filter.rawValue) \(count)")
                        .font(.caption.weight(isSelected ? .medium : .regular))
                        .monospacedDigit()
                        .foregroundStyle(
                            isDisabled
                                ? AnyShapeStyle(.tertiary)
                                : (isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        )
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.secondary.opacity(0.22) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
            }
        }
        .padding(2)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
        )
    }

    // MARK: - Left Collections Sidebar

    private var collectionsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text("Collections")
                    .font(.headline)
                Spacer()
                Text("\(collectionGroups.count) \(collectionGroups.count == 1 ? "collection" : "collections")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    allCollectionsSidebarRow

                    ForEach(collectionGroups) { group in
                        collectionSidebarRow(group)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
        }
        .background(Color.secondary.opacity(0.04))
    }

    private var allCollectionsSidebarRow: some View {
        let state = selectionSnapshot.allCollectionsState
        let isSelected = selectedCollectionFilter == .all

        return HStack(spacing: 7) {
            Button {
                BackupSelectionCoordinator.toggleGroup(memberIDs: allEntryIDs, in: &checkedRecordIDs)
            } label: {
                Image(systemName: state.systemImageName)
                    .foregroundStyle(state == .off ? Color.secondary : Color.accentColor)
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .help(state == .on ? "Deselect all records" : "Select all records")
            .accessibilityLabel(state == .on ? "Deselect all records" : "Select all records")
            .accessibilityValue(state == .on ? "Selected" : (state == .mixed ? "Partially selected" : "Not selected"))

            Image(systemName: "tray.full")
                .font(.caption)
                .foregroundStyle(.secondary)

            Text("All Collections")
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)

            Spacer(minLength: 4)

            Text("\(activeSnapshotDiff.totalCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedCollectionFilter = .all
        }
    }

    private func collectionSidebarRow(
        _ group: CollectionGroup
    ) -> some View {
        let state = selectionSnapshot.collectionStates[group.nsid] ?? .off
        let isSelected = selectedCollectionFilter == .collection(group.nsid)

        return HStack(spacing: 7) {
            Button {
                BackupSelectionCoordinator.toggleGroup(memberIDs: group.memberIDs, in: &checkedRecordIDs)
            } label: {
                Image(systemName: state.systemImageName)
                    .foregroundStyle(state == .off ? Color.secondary : Color.accentColor)
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .help(state == .on ? "Deselect \(group.nsid)" : "Select all records in \(group.nsid)")
            .accessibilityLabel(state == .on ? "Deselect \(group.nsid)" : "Select all records in \(group.nsid)")
            .accessibilityValue(state == .on ? "Selected" : (state == .mixed ? "Partially selected" : "Not selected"))

            Image(systemName: "folder.fill")
                .font(.caption)
                .foregroundStyle(.cyan.gradient)

            Text(group.nsid)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(isSelected ? Color.accentColor : .primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if isComparing && group.summary.hasChanges {
                HStack(spacing: 3) {
                    if group.summary.addedCount > 0 {
                        Text("+\(group.summary.addedCount)")
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                    if group.summary.modifiedCount > 0 {
                        Text("~\(group.summary.modifiedCount)")
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                    if group.summary.removedCount > 0 {
                        Text("-\(group.summary.removedCount)")
                            .foregroundStyle(DriveTheme.destructiveRed)
                    }
                }
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .monospacedDigit()
            } else if group.blobCount > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "paperclip")
                        .font(.caption2)
                    Text("\(group.blobCount)")
                        .font(.caption2)
                        .monospacedDigit()
                }
                .foregroundStyle(.tertiary)
                .help("\(group.blobCount) referenced \(group.blobCount == 1 ? "blob" : "blobs")")
            }

            Text("\(group.entries.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            isSelected ? Color.accentColor.opacity(0.16) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selectedCollectionFilter = (selectedCollectionFilter == .collection(group.nsid))
                ? .all
                : .collection(group.nsid)
        }
        .draggable(BackupRecordDragItem(records: group.displayRecords, suggestedName: group.nsid)) {
            Label("\(group.nsid) (\(group.displayRecords.count))", systemImage: "folder.fill")
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
    }

    // MARK: - Center Records Table

    private var recordsTablePane: some View {
        Group {
            if isLoadingRecords && activeSnapshotDiff.entries.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading records…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if activeSnapshotDiff.entries.isEmpty {
                ContentUnavailableView(
                    "No Records in Snapshot",
                    systemImage: "doc.text",
                    description: Text("This verified backup snapshot contains zero records.")
                )
            } else if filteredEntries.isEmpty {
                if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ContentUnavailableView(
                        "No Matching Records",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("No records match the current collection and delta filter.")
                    )
                }
            } else {
                VStack(spacing: 0) {
                    recordsTableHeader
                    Divider()
                    ScrollView {
                        let checkedDisplayRecords = selectionSnapshot.checkedDisplayRecords
                        LazyVStack(spacing: 0) {
                            ForEach(filteredEntries) { entry in
                                let isChecked = checkedRecordIDs.contains(entry.id)
                                BackupRecordRowView(
                                    entry: entry,
                                    isChecked: isChecked,
                                    isFocused: focusedRecordID == entry.id,
                                    isComparing: isComparing,
                                    checkedRecordCount: checkedDisplayRecords.count,
                                    makeDragItem: {
                                        let dragRecords: [BackupRecordEntry] = isChecked && checkedDisplayRecords.count > 1
                                            ? checkedDisplayRecords
                                            : [entry.displayRecord]
                                        return BackupRecordDragItem(records: dragRecords)
                                    },
                                    onToggleCheck: {
                                        BackupSelectionCoordinator.toggleRecord(entry.id, in: &checkedRecordIDs)
                                    },
                                    onFocus: {
                                        focusedRecordID = entry.id
                                    },
                                    onExportSingle: {
                                        exportRecords([entry.displayRecord])
                                    },
                                    onCopy: { value, label in
                                        copyToPasteboard(value, label: label)
                                    }
                                )
                                Divider()
                                    .opacity(0.45)
                            }
                        }
                    }
                }
            }
        }
    }

    private var recordsTableHeader: some View {
        let headerState = selectionSnapshot.visibleHeaderState

        return HStack(spacing: 6) {
            Button {
                BackupSelectionCoordinator.toggleGroup(memberIDs: visibleEntryIDs, in: &checkedRecordIDs)
            } label: {
                Image(systemName: headerState.systemImageName)
                    .foregroundStyle(headerState == .off ? Color.secondary : Color.accentColor)
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .frame(width: 18)
            .help(headerState == .on ? "Deselect visible records" : "Select all visible records")
            .accessibilityLabel(headerState == .on ? "Deselect visible records" : "Select all visible records")
            .accessibilityValue(headerState == .on ? "Selected" : (headerState == .mixed ? "Partially selected" : "Not selected"))

            // Spacer for hover drag handle column
            Color.clear.frame(width: 10, height: 1)

            sortableHeaderButton("Collection", column: .collection)
                .frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)

            sortableHeaderButton("Record Key", column: .rkey)
                .frame(minWidth: 74, idealWidth: 96, maxWidth: 112, alignment: .leading)

            sortableHeaderButton("CID", column: .cid)
                .frame(minWidth: 88, idealWidth: 108, maxWidth: 132, alignment: .leading)

            if isComparing {
                sortableHeaderButton("Delta", column: .delta, alignment: .trailing)
                    .frame(width: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.05))
    }

    private func sortableHeaderButton(
        _ title: String,
        column: SortColumn,
        alignment: Alignment = .leading
    ) -> some View {
        Button {
            if sortColumn == column {
                sortAscending.toggle()
            } else {
                sortColumn = column
                sortAscending = true
            }
        } label: {
            HStack(spacing: 4) {
                if alignment == .trailing { Spacer(minLength: 0) }
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                if sortColumn == column {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Right Inspector Pane

    private var inspectorPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(focusedEntry?.rkey ?? "Inspector")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 6)

                Picker("Inspector Mode", selection: $inspectorMode) {
                    ForEach(InspectorMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 184)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if let entry = focusedEntry {
                switch inspectorMode {
                case .diff:
                    diffInspectorContent(entry)
                case .tree:
                    treeInspectorContent(entry)
                case .raw:
                    rawJSONInspectorContent(entry)
                }

                if !entry.referencedBlobs.isEmpty {
                    Divider()
                    referencedBlobsFooter(entry.referencedBlobs)
                }

                Divider()
                inspectorDragFooter(for: entry)
            } else {
                ContentUnavailableView(
                    "No Record Selected",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Select a record from the table to inspect its JSON diff, tree, or raw payload.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.secondary.opacity(0.04))
    }

    @ViewBuilder
    private func diffInspectorContent(_ entry: BackupRecordDiffEntry) -> some View {
        if !isComparing {
            ContentUnavailableView {
                Label("Single Snapshot Mode", systemImage: "timeline.selection")
            } description: {
                Text("Select another snapshot or \(liveAnchorTitle) on the timeline above to view field-level JSON diffs.")
            } actions: {
                HStack(spacing: 8) {
                    if let previous = previousTimelineSnapshot(before: activePackage) {
                        Button("Compare with \(previous.manifest.createdAt.formatted(.dateTime.month(.abbreviated).day()))") {
                            selectTimelineSnapshot(previous)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Button("Compare with \(liveAnchorTitle)") {
                        toggleLiveComparison()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let expectedKey = DiffTaskKey(
                recordID: entry.id,
                baselineJSON: entry.baselineRecord?.prettyJSON,
                targetJSON: entry.targetRecord?.prettyJSON
            )
            let isMatch = preparedDiffKey == expectedKey
            let lines = isMatch ? preparedDiffLines : []
            let lineCounts = isMatch
                ? preparedDiffCounts
                : BackupJSONDiffCounts(added: 0, modified: 0, removed: 0, context: 0)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text(entry.status.rawValue)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(deltaColor(for: entry.status))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(deltaColor(for: entry.status).opacity(0.14), in: Capsule())

                    if !isMatch && isPreparingDiff {
                        Text("Computing diff…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else if lineCounts.totalChanges > 0 {
                        HStack(spacing: 6) {
                            if lineCounts.added > 0 {
                                Text("+\(lineCounts.added)").foregroundStyle(DriveTheme.encryptedGreen)
                            }
                            if lineCounts.modified > 0 {
                                Text("~\(lineCounts.modified)").foregroundStyle(DriveTheme.conflictAmber)
                            }
                            if lineCounts.removed > 0 {
                                Text("-\(lineCounts.removed)").foregroundStyle(DriveTheme.destructiveRed)
                            }
                        }
                        .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        .monospacedDigit()
                    } else if isMatch {
                        Text("No field changes")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button {
                        let diffText = lines.map(\.text).joined(separator: "\n")
                        copyToPasteboard(diffText, label: "Copied diff")
                    } label: {
                        Label("Copy Diff", systemImage: "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                    .disabled(lines.isEmpty)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider()

                if !isMatch && isPreparingDiff {
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Computing diff…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(lines) { line in
                                Text(line.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(diffLineForeground(line.kind))
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(diffLineBackground(line.kind))
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
        }
    }

    private func treeInspectorContent(_ entry: BackupRecordDiffEntry) -> some View {
        let expectedKey = TreeTaskKey(recordID: entry.id, prettyJSON: entry.prettyJSON)
        let activeTree = preparedTreeKey == expectedKey ? preparedJSONTree : nil
        let visibleRows = activeTree?.flattenedVisibleRows(expanded: expandedJSONNodes) ?? []

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(entry.collection)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                if let activeTree, !activeTree.allExpandableIDs.isEmpty {
                    Button("Expand All") {
                        expandedJSONNodes = activeTree.allExpandableIDs
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)

                    Button("Collapse All") {
                        expandedJSONNodes = []
                    }
                    .buttonStyle(.borderless)
                    .font(.caption2)
                }

                Button {
                    copyToPasteboard(entry.prettyJSON, label: "Copied JSON")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Copy JSON")
                .accessibilityLabel("Copy JSON")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if preparedTreeKey != expectedKey && isPreparingJSONTree {
                VStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Parsing JSON…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(visibleRows) { row in
                            BackupJSONTreeRowView(
                                row: row,
                                onToggle: {
                                    if expandedJSONNodes.contains(row.id) {
                                        expandedJSONNodes.remove(row.id)
                                    } else {
                                        expandedJSONNodes.insert(row.id)
                                    }
                                },
                                onCopy: {
                                    copyToPasteboard(row.node.copyValue, label: "Copied value")
                                }
                            )
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func rawJSONInspectorContent(_ entry: BackupRecordDiffEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(entry.cid)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Spacer()

                Button {
                    copyToPasteboard(entry.prettyJSON, label: "Copied JSON")
                } label: {
                    Label("Copy JSON", systemImage: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            ScrollView {
                Text(entry.prettyJSON)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func referencedBlobsFooter(_ blobs: [BackupReferencedBlob]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Referenced Blobs (\(blobs.count))")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            ForEach(Array(blobs.prefix(4).enumerated()), id: \.offset) { _, blob in
                HStack(spacing: 6) {
                    Image(systemName: "paperclip")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(truncatedCID(blob.cid))
                        .font(.system(.caption2, design: .monospaced))
                    if let mime = blob.mimeType {
                        Text(mime)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let size = blob.declaredSize {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func inspectorDragFooter(for entry: BackupRecordDiffEntry) -> some View {
        let checkedDisplayRecords = selectionSnapshot.checkedDisplayRecords
        let dragCount = checkedDisplayRecords.isEmpty ? 1 : checkedDisplayRecords.count

        return HStack {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.forward.square")
                    .font(.caption)
                Text("Drag to Finder or Export")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .draggable(
                BackupRecordDragItem(
                    records: checkedDisplayRecords.isEmpty ? [entry.displayRecord] : checkedDisplayRecords
                )
            ) {
                Label(
                    dragCount == 1 ? "\(entry.rkey).json" : "\(dragCount) records",
                    systemImage: dragCount == 1 ? "doc.text" : "folder.fill"
                )
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .onTapGesture {
                exportRecords(checkedDisplayRecords.isEmpty ? [entry.displayRecord] : checkedDisplayRecords)
            }

            Spacer()

            Text(ByteCountFormatter.string(fromByteCount: entry.estimatedExportBytes, countStyle: .file))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Pinned Bottom Hairline Status Bar

    private var bottomStatusBar: some View {
        let diff = activeSnapshotDiff
        let sizeText = ByteCountFormatter.string(fromByteCount: selectionSnapshot.checkedByteSize, countStyle: .file)
        let blobCount = selectionSnapshot.checkedBlobCount

        return HStack(spacing: 12) {
            HStack(spacing: 6) {
                if isComparing {
                    Text("\(diff.changedCount) changed")
                } else {
                    Text("\(diff.totalCount) \(diff.totalCount == 1 ? "record" : "records")")
                }
                Text("·")
                    .foregroundStyle(.tertiary)
                if checkedRecordIDs.isEmpty {
                    Text("0 selected")
                } else if blobCount > 0 {
                    Text("\(checkedRecordIDs.count) selected (\(sizeText) · \(blobCount) \(blobCount == 1 ? "blob" : "blobs"))")
                } else {
                    Text("\(checkedRecordIDs.count) selected (\(sizeText))")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()

            Spacer()

            Text(
                comparisonState == .liveRemote
                    ? "Comparing read-only snapshot against \(liveAnchorTitle)"
                    : "Read-only offline snapshot"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            Button("Verify Integrity") {
                Task { await runVerification(policy: .onlineCryptographic) }
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .disabled(isVerifying)
        }
        .padding(.horizontal, 16)
        .frame(height: 28)
        .background(Color.secondary.opacity(0.05))
    }

    // MARK: - Styling Helpers

    private func deltaColor(for status: BackupRecordDeltaStatus) -> Color {
        switch status {
        case .added:
            return .green
        case .modified:
            return .orange
        case .removed:
            return .red
        case .unchanged:
            return .secondary
        }
    }

    nonisolated private static func deltaSortRank(_ status: BackupRecordDeltaStatus) -> Int {
        switch status {
        case .modified: return 0
        case .added: return 1
        case .removed: return 2
        case .unchanged: return 3
        }
    }

    private func diffLineForeground(_ kind: BackupJSONDiffLine.Kind) -> Color {
        switch kind {
        case .context:
            return .primary
        case .added:
            return .green
        case .removed:
            return .red
        case .modified:
            return .orange
        }
    }

    private func diffLineBackground(_ kind: BackupJSONDiffLine.Kind) -> Color {
        switch kind {
        case .context:
            return .clear
        case .added:
            return Color.green.opacity(0.11)
        case .removed:
            return Color.red.opacity(0.11)
        case .modified:
            return Color.orange.opacity(0.11)
        }
    }

    private func truncatedCID(_ cid: String) -> String {
        guard cid.count > 16 else { return cid }
        return "\(cid.prefix(8))…\(cid.suffix(5))"
    }

    private var manifestVerificationTierLabel: String {
        switch activePackage.manifest.effectiveVerificationTier {
        case .cryptographicallyVerified:
            return "Cryptographically Verified"
        case .structurallyVerifiedOffline:
            return "Structurally Intact (Offline)"
        case .failed:
            return "Failed"
        case nil:
            return "Unverified (Legacy Manifest)"
        }
    }

    // MARK: - Actions & Data Loading

    nonisolated static func defaultComparisonPair(
        for package: BackupPackageSummary,
        in timeline: [BackupPackageSummary],
        compareMode: Bool?
    ) -> (baseline: BackupPackageSummary, target: BackupPackageSummary)? {
        if compareMode == false {
            return nil
        }
        guard let idx = timeline.firstIndex(where: { $0.id == package.id }) else {
            return nil
        }
        if idx > 0 {
            return (baseline: timeline[idx - 1], target: package)
        }
        // When explicitly comparing from the oldest snapshot, compare forward against
        // the next chronological snapshot (oldest as A, newer as B).
        if compareMode == true, idx + 1 < timeline.count {
            return (baseline: package, target: timeline[idx + 1])
        }
        return nil
    }

    private func initializeSnapshotView(for initialPackage: BackupPackageSummary) async {
        filterTask?.cancel()
        filterTask = nil
        baselineLoadTask?.cancel()
        baselineLoadTask = nil
        liveLoadTask?.cancel()
        liveLoadTask = nil
        filterGeneration &+= 1

        activePackage = initialPackage
        selectedCollectionFilter = .all
        checkedRecordIDs = []
        focusedRecordID = nil
        expandedJSONNodes = []
        preparedJSONTree = nil
        preparedTreeKey = nil
        isPreparingJSONTree = false
        preparedDiffLines = []
        preparedDiffCounts = BackupJSONDiffCounts(added: 0, modified: 0, removed: 0, context: 0)
        preparedDiffKey = nil
        isPreparingDiff = false
        searchText = ""
        verificationReport = nil
        verificationError = nil
        targetRecords = []
        baselineRecords = nil
        liveRecords = nil
        comparisonState = .singleSnapshot
        activeSnapshotDiff = .singleSnapshot([])
        allEntryIDs = []
        entriesByID = [:]
        collectionGroups = []
        filteredEntries = []
        visibleEntryIDs = []
        selectionSnapshot = .empty
        liveComparisonError = nil
        loadError = nil
        isLoadingRecords = true

        let initialSortColumn = sortColumn
        let initialSortAscending = sortAscending
        let cache = blobMetadataCache

        do {
            let comparisonPair = Self.defaultComparisonPair(
                for: initialPackage,
                in: timelinePackages,
                compareMode: initialCompareMode
            )
            let resolvedTargetPackage: BackupPackageSummary
            let resolvedBaselinePackage: BackupPackageSummary?
            let loadedTarget: [BackupRecordEntry]
            var loadedBaseline: [BackupRecordEntry]?

            if let pair = comparisonPair {
                if pair.target.id == initialPackage.id {
                    async let targetTask = loadRecords(for: initialPackage)
                    async let baselineTask = loadOptionalRecords(for: pair.baseline)
                    loadedTarget = try await targetTask
                    let base = await baselineTask
                    try Task.checkCancellation()
                    if let base {
                        resolvedTargetPackage = initialPackage
                        resolvedBaselinePackage = pair.baseline
                        loadedBaseline = base
                    } else {
                        resolvedTargetPackage = initialPackage
                        resolvedBaselinePackage = nil
                    }
                } else {
                    async let baseTask = loadRecords(for: initialPackage)
                    async let newerTask = loadOptionalRecords(for: pair.target)
                    let base = try await baseTask
                    let newer = await newerTask
                    try Task.checkCancellation()
                    if let newer {
                        resolvedTargetPackage = pair.target
                        resolvedBaselinePackage = initialPackage
                        loadedTarget = newer
                        loadedBaseline = base
                    } else {
                        resolvedTargetPackage = initialPackage
                        resolvedBaselinePackage = nil
                        loadedTarget = base
                    }
                }
            } else {
                resolvedTargetPackage = initialPackage
                resolvedBaselinePackage = nil
                loadedTarget = try await loadRecords(for: initialPackage)
                try Task.checkCancellation()
            }

            let nextComparisonState: ComparisonState
            let nextInspectorMode: InspectorMode
            if let baselinePkg = resolvedBaselinePackage, loadedBaseline != nil {
                nextComparisonState = .localSnapshot(baselineID: baselinePkg.id)
                nextInspectorMode = .diff
            } else {
                nextComparisonState = .singleSnapshot
                nextInspectorMode = .tree
            }

            let capturedBaseline = loadedBaseline
            let computed = try await Self.runOffMainActor { () -> (DerivedDiffSnapshot, BackupDiffFilter) in
                let diff: BackupSnapshotDiff
                if let capturedBaseline {
                    diff = BackupSnapshotDiff.compute(
                        baseline: capturedBaseline,
                        target: loadedTarget,
                        blobCache: cache
                    )
                } else {
                    diff = BackupSnapshotDiff.singleSnapshot(loadedTarget, blobCache: cache)
                }
                let effectiveDeltaFilter: BackupDiffFilter = (capturedBaseline != nil && diff.changedCount > 0) ? .changed : .all
                let derived = Self.buildDerivedDiffSnapshot(
                    diff: diff,
                    collection: nil,
                    deltaFilter: effectiveDeltaFilter,
                    query: "",
                    sortColumn: initialSortColumn,
                    sortAscending: initialSortAscending
                )
                return (derived, effectiveDeltaFilter)
            }
            guard !Task.isCancelled else { return }
            let (derived, nextDiffFilter) = computed

            filterTask?.cancel()
            filterTask = nil
            filterGeneration &+= 1

            activePackage = resolvedTargetPackage
            targetRecords = loadedTarget
            baselineRecords = loadedBaseline
            comparisonState = nextComparisonState
            diffFilter = nextDiffFilter
            inspectorMode = nextInspectorMode
            activeSnapshotDiff = derived.diff
            allEntryIDs = derived.allEntryIDs
            entriesByID = derived.entriesByID
            collectionGroups = derived.collectionGroups
            filteredEntries = derived.filtered
            visibleEntryIDs = derived.visibleEntryIDs
            refreshSelectionSnapshot()
            loadError = nil
            isLoadingRecords = false

            if let first = derived.filtered.first ?? derived.diff.entries.first {
                focusedRecordID = first.id
            }

            if selectedCollectionFilter != .all
                || !searchText.isEmpty
                || sortColumn != initialSortColumn
                || sortAscending != initialSortAscending
            {
                scheduleFilterUpdate(debounced: false)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            targetRecords = []
            baselineRecords = nil
            comparisonState = .singleSnapshot
            activeSnapshotDiff = .singleSnapshot([])
            allEntryIDs = []
            entriesByID = [:]
            collectionGroups = []
            filteredEntries = []
            visibleEntryIDs = []
            selectionSnapshot = .empty
            loadError = error.localizedDescription
            isLoadingRecords = false
        }
    }

    private func loadOptionalRecords(for pkg: BackupPackageSummary) async -> [BackupRecordEntry]? {
        try? await loadRecords(for: pkg)
    }

    private func scheduleFilterUpdate(debounced: Bool) {
        filterTask?.cancel()
        filterGeneration &+= 1
        let generation = filterGeneration

        let currentDiff = activeSnapshotDiff
        guard !currentDiff.entries.isEmpty else {
            filteredEntries = []
            visibleEntryIDs = []
            refreshSelectionSnapshot()
            return
        }

        let collection = selectedCollectionFilter.collectionNSID
        let effectiveDeltaFilter: BackupDiffFilter = isComparing ? diffFilter : .all
        let query = searchText
        let currentSortColumn = sortColumn
        let currentSortAscending = sortAscending

        filterTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled else { return }

            do {
                let result = try await Self.runOffMainActor {
                    let filtered = Self.filterAndSortDiffEntries(
                        currentDiff,
                        collection: collection,
                        deltaFilter: effectiveDeltaFilter,
                        query: query,
                        sortColumn: currentSortColumn,
                        sortAscending: currentSortAscending
                    )
                    return FilteredEntriesResult(filtered: filtered, visibleIDs: filtered.map(\.id))
                }
                guard !Task.isCancelled, generation == filterGeneration else { return }
                filteredEntries = result.filtered
                visibleEntryIDs = result.visibleIDs
                refreshSelectionSnapshot()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func resetToSingleSnapshot() {
        baselineLoadTask?.cancel()
        baselineLoadTask = nil
        liveLoadTask?.cancel()
        liveLoadTask = nil
        filterTask?.cancel()
        filterTask = nil
        filterGeneration &+= 1

        comparisonState = .singleSnapshot
        baselineRecords = nil
        diffFilter = .all
        if inspectorMode == .diff { inspectorMode = .tree }

        let currentTarget = targetRecords
        let collection = selectedCollectionFilter.collectionNSID
        let query = searchText
        let currentSortColumn = sortColumn
        let currentSortAscending = sortAscending
        let cache = blobMetadataCache

        baselineLoadTask = Task {
            do {
                let derived = try await Self.runOffMainActor {
                    let diff = BackupSnapshotDiff.singleSnapshot(currentTarget, blobCache: cache)
                    return Self.buildDerivedDiffSnapshot(
                        diff: diff,
                        collection: collection,
                        deltaFilter: .all,
                        query: query,
                        sortColumn: currentSortColumn,
                        sortAscending: currentSortAscending
                    )
                }
                guard !Task.isCancelled else { return }
                activeSnapshotDiff = derived.diff
                allEntryIDs = derived.allEntryIDs
                entriesByID = derived.entriesByID
                collectionGroups = derived.collectionGroups
                filteredEntries = derived.filtered
                visibleEntryIDs = derived.visibleEntryIDs
                refreshSelectionSnapshot()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func previousTimelineSnapshot(before target: BackupPackageSummary) -> BackupPackageSummary? {
        let packages = timelinePackages
        guard let idx = packages.firstIndex(where: { $0.id == target.id }), idx > 0 else {
            return nil
        }
        return packages[idx - 1]
    }

    private func selectTimelineSnapshot(_ snapshot: BackupPackageSummary) {
        liveComparisonError = nil

        if snapshot.id == activePackage.id {
            // Clicking the active snapshot clears live comparison or exits comparison mode.
            if comparisonState != .singleSnapshot {
                resetToSingleSnapshot()
            }
            return
        }

        if case .localSnapshot(let currentBaselineID) = comparisonState, currentBaselineID == snapshot.id {
            // Clicking the active baseline again toggles back to single snapshot view.
            resetToSingleSnapshot()
            return
        }

        baselineLoadTask?.cancel()
        baselineLoadTask = nil
        liveLoadTask?.cancel()
        liveLoadTask = nil
        filterTask?.cancel()
        filterTask = nil
        filterGeneration &+= 1

        let currentTarget = targetRecords
        let currentCollection = selectedCollectionFilter.collectionNSID
        let currentDiffFilter = diffFilter
        let currentQuery = searchText
        let currentSortColumn = sortColumn
        let currentSortAscending = sortAscending
        let cache = blobMetadataCache

        baselineLoadTask = Task {
            do {
                let loadedBaseline = try await loadRecords(for: snapshot)
                try Task.checkCancellation()

                let computedDiff = try await Self.runOffMainActor {
                    BackupSnapshotDiff.compute(
                        baseline: loadedBaseline,
                        target: currentTarget,
                        blobCache: cache
                    )
                }
                try Task.checkCancellation()

                let nextDiffFilter: BackupDiffFilter = (currentDiffFilter == .all && computedDiff.changedCount > 0)
                    ? .changed
                    : currentDiffFilter

                let derived = try await Self.runOffMainActor {
                    Self.buildDerivedDiffSnapshot(
                        diff: computedDiff,
                        collection: currentCollection,
                        deltaFilter: nextDiffFilter,
                        query: currentQuery,
                        sortColumn: currentSortColumn,
                        sortAscending: currentSortAscending
                    )
                }
                guard !Task.isCancelled else { return }

                baselineRecords = loadedBaseline
                comparisonState = .localSnapshot(baselineID: snapshot.id)
                diffFilter = nextDiffFilter
                inspectorMode = .diff
                activeSnapshotDiff = derived.diff
                allEntryIDs = derived.allEntryIDs
                entriesByID = derived.entriesByID
                collectionGroups = derived.collectionGroups
                filteredEntries = derived.filtered
                visibleEntryIDs = derived.visibleEntryIDs
                refreshSelectionSnapshot()
                if let first = derived.filtered.first ?? derived.diff.entries.first {
                    focusedRecordID = first.id
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                liveComparisonError = "Unable to load comparison snapshot: \(error.localizedDescription)"
            }
        }
    }

    private func toggleLiveComparison() {
        if comparisonState == .liveRemote {
            liveComparisonError = nil
            resetToSingleSnapshot()
            return
        }

        baselineLoadTask?.cancel()
        baselineLoadTask = nil
        liveLoadTask?.cancel()
        liveLoadTask = nil
        filterTask?.cancel()
        filterTask = nil
        filterGeneration &+= 1

        isLoadingLive = true
        liveComparisonError = nil
        let targetPkg = activePackage
        let account = activeAccountForLiveSpace
        let currentTarget = targetRecords
        let currentCollection = selectedCollectionFilter.collectionNSID
        let currentQuery = searchText
        let currentSortColumn = sortColumn
        let currentSortAscending = sortAscending
        let cache = blobMetadataCache

        liveLoadTask = Task {
            defer { isLoadingLive = false }
            do {
                let fetched: [BackupRecordEntry]
                if let backupStore {
                    fetched = try await backupStore.fetchLiveRecords(for: targetPkg, account: account)
                } else {
                    fetched = try await service.fetchLiveRecords(for: targetPkg.manifest, account: account)
                }
                try Task.checkCancellation()

                let computedDiff = try await Self.runOffMainActor {
                    BackupSnapshotDiff.compute(
                        baseline: currentTarget,
                        target: fetched,
                        blobCache: cache
                    )
                }
                try Task.checkCancellation()

                let nextDiffFilter: BackupDiffFilter = computedDiff.changedCount > 0 ? .changed : .all
                let derived = try await Self.runOffMainActor {
                    Self.buildDerivedDiffSnapshot(
                        diff: computedDiff,
                        collection: currentCollection,
                        deltaFilter: nextDiffFilter,
                        query: currentQuery,
                        sortColumn: currentSortColumn,
                        sortAscending: currentSortAscending
                    )
                }
                guard !Task.isCancelled else { return }

                liveRecords = fetched
                comparisonState = .liveRemote
                diffFilter = nextDiffFilter
                inspectorMode = .diff
                activeSnapshotDiff = derived.diff
                allEntryIDs = derived.allEntryIDs
                entriesByID = derived.entriesByID
                collectionGroups = derived.collectionGroups
                filteredEntries = derived.filtered
                visibleEntryIDs = derived.visibleEntryIDs
                refreshSelectionSnapshot()
                if let first = derived.filtered.first ?? derived.diff.entries.first {
                    focusedRecordID = first.id
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                liveComparisonError = "\(liveAnchorTitle) unavailable offline: \(error.localizedDescription)"
            }
        }
    }

    private func loadRecords(for pkg: BackupPackageSummary) async throws -> [BackupRecordEntry] {
        if let backupStore {
            return try await backupStore.loadRecords(for: pkg)
        }
        let localService = service
        let packageURL = pkg.packageURL
        return try await Self.runOffMainActor {
            try localService.loadRecords(at: packageURL)
        }
    }

    private func exportCheckedRecords() {
        let recordsToExport = selectionSnapshot.checkedDisplayRecords
        exportRecords(recordsToExport)
    }

    private func exportRecords(_ recordsToExport: [BackupRecordEntry]) {
        guard !recordsToExport.isEmpty else { return }
        let targetPkg = activePackage
        let store = backupStore
        let localService = service
        var precomputedBlobsByCID: [String: [BackupReferencedBlob]] = [:]
        precomputedBlobsByCID.reserveCapacity(recordsToExport.count)
        for record in recordsToExport where !record.cid.isEmpty {
            if let cached = blobMetadataCache.cachedBlobs(forCID: record.cid) {
                precomputedBlobsByCID[record.cid] = cached
            }
        }
        let capturedBlobsByCID = precomputedBlobsByCID
        Task {
            do {
                let summary: BackupSelectiveExportSummary?
                if let store {
                    summary = try await store.exportSelectedRecordsToFolder(
                        recordsToExport,
                        from: targetPkg,
                        precomputedBlobsByCID: capturedBlobsByCID
                    )
                } else {
                    let savePanel = NSSavePanel()
                    savePanel.title = "Export Selected Records"
                    savePanel.nameFieldStringValue = "selected-records-\(recordsToExport.count)"
                    savePanel.canCreateDirectories = true
                    guard savePanel.runModal() == .OK, let targetURL = savePanel.url else { return }
                    summary = try await Self.runOffMainActor {
                        try localService.exportSelectedRecords(
                            recordsToExport,
                            from: targetPkg.packageURL,
                            to: targetURL,
                            precomputedBlobsByCID: capturedBlobsByCID
                        )
                    }
                }
                if let summary {
                    showTransientStatus("Exported \(summary.exportedRecordCount) \(summary.exportedRecordCount == 1 ? "record" : "records")")
                }
            } catch is CancellationError {
                return
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func exportWholePackage() {
        let targetPkg = activePackage
        let store = backupStore
        let localService = service
        Task {
            do {
                if let store {
                    _ = try await store.exportToFolder(package: targetPkg)
                } else {
                    let savePanel = NSSavePanel()
                    savePanel.title = "Export Backup Package"
                    savePanel.nameFieldStringValue = targetPkg.packageURL.lastPathComponent
                    savePanel.canCreateDirectories = true
                    guard savePanel.runModal() == .OK, let targetURL = savePanel.url else { return }
                    _ = try await Self.runOffMainActor {
                        try localService.copyPackage(from: targetPkg.packageURL, to: targetURL)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func runVerification(
        policy: BackupVerificationPolicy = .onlineCryptographic
    ) async {
        isVerifying = true
        verificationError = nil
        defer { isVerifying = false }

        do {
            if let backupStore {
                verificationReport = try await backupStore.verify(package: activePackage, policy: policy)
            } else {
                verificationReport = try await service.verifyPackage(at: activePackage.packageURL, policy: policy)
            }
        } catch {
            verificationError = error.localizedDescription
        }
    }

    private func copyToPasteboard(_ string: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        showTransientStatus(label)
    }

    private func showTransientStatus(_ label: String) {
        transientStatusTask?.cancel()
        transientStatusText = label
        transientStatusTask = Task {
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            if transientStatusText == label {
                transientStatusText = nil
            }
        }
    }
}

/// Isolated table row view that keeps pointer hover state local so hovering rows never
/// invalidates `LocalBackupBrowserView` or its right-hand inspector pane.
private struct BackupRecordRowView: View {
    let entry: BackupRecordDiffEntry
    let isChecked: Bool
    let isFocused: Bool
    let isComparing: Bool
    let checkedRecordCount: Int
    let makeDragItem: () -> BackupRecordDragItem
    let onToggleCheck: () -> Void
    let onFocus: () -> Void
    let onExportSingle: () -> Void
    let onCopy: (String, String) -> Void

    @State private var isHovered = false

    private var dragRecordCount: Int {
        isChecked && checkedRecordCount > 1 ? checkedRecordCount : 1
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggleCheck) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .frame(width: 18)
            .accessibilityLabel(
                isChecked
                    ? "Deselect \(entry.collection) \(entry.rkey)"
                    : "Select \(entry.collection) \(entry.rkey) for export"
            )
            .accessibilityValue(isChecked ? "Selected" : "Not selected")

            Image(systemName: "line.3.horizontal")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .opacity(isHovered || isFocused ? 0.9 : 0.0)
                .frame(width: 10)

            HStack(spacing: 5) {
                Text(entry.collection)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if !entry.referencedBlobs.isEmpty {
                    HStack(spacing: 2) {
                        Image(systemName: "paperclip")
                            .font(.caption2)
                        Text("\(entry.referencedBlobs.count)")
                            .font(.caption2)
                            .monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                    .help("\(entry.referencedBlobs.count) referenced \(entry.referencedBlobs.count == 1 ? "blob" : "blobs")")
                }
            }
            .frame(minWidth: 110, maxWidth: .infinity, alignment: .leading)

            Text(entry.rkey)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 74, idealWidth: 96, maxWidth: 112, alignment: .leading)

            Text(Self.truncatedCID(entry.cid))
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 88, idealWidth: 108, maxWidth: 132, alignment: .leading)

            if isComparing {
                Text(entry.status.rawValue)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Self.deltaColor(for: entry.status))
                    .lineLimit(1)
                    .frame(width: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            isFocused
                ? Color.accentColor.opacity(0.18)
                : (isHovered ? Color.secondary.opacity(0.08) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(perform: onFocus)
        .draggable(makeDragItem()) {
            Label(
                dragRecordCount == 1 ? "\(entry.rkey).json" : "\(dragRecordCount) records",
                systemImage: dragRecordCount == 1 ? "doc.text" : "folder.fill"
            )
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .contextMenu {
            Button(isChecked ? "Deselect Record" : "Select Record for Export", action: onToggleCheck)

            Button("Export Record…", action: onExportSingle)

            Divider()

            Button("Copy Record Path") {
                onCopy(entry.id, "Copied path")
            }

            Button("Copy CID") {
                onCopy(entry.cid, "Copied CID")
            }

            Button("Copy JSON") {
                onCopy(entry.prettyJSON, "Copied JSON")
            }
        }
    }

    private static func truncatedCID(_ cid: String) -> String {
        guard cid.count > 16 else { return cid }
        return "\(cid.prefix(8))…\(cid.suffix(5))"
    }

    private static func deltaColor(for status: BackupRecordDeltaStatus) -> Color {
        switch status {
        case .added:
            return .green
        case .modified:
            return .orange
        case .removed:
            return .red
        case .unchanged:
            return .secondary
        }
    }
}

/// Concrete flattened JSON tree row for `LocalBackupBrowserView` (replaces recursive `AnyView`).
private struct BackupJSONTreeRowView: View {
    let row: BackupJSONVisibleRow
    let onToggle: () -> Void
    let onCopy: () -> Void

    private var node: BackupJSONTreeNode { row.node }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if row.depth > 0 {
                Color.clear.frame(width: CGFloat(row.depth) * 14, height: 1)
            }

            if row.isExpandable {
                Button(action: onToggle) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    row.isExpanded
                        ? "Collapse \(node.key ?? "section")"
                        : "Expand \(node.key ?? "section")"
                )
                .accessibilityValue(row.isExpanded ? "Expanded" : "Collapsed")
            } else {
                Color.clear.frame(width: 10, height: 1)
            }

            if let key = node.key {
                Text(key)
                    .font(.system(.caption, design: .monospaced).weight(.medium))
                    .foregroundStyle(DriveTheme.systemAccent)
                Text(":")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            valueLabel
                .textSelection(.enabled)

            Spacer(minLength: 4)

            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Copy node value")
            .accessibilityLabel("Copy \(node.key ?? "value")")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var valueLabel: some View {
        switch node.kind {
        case .object(let count):
            Text("{\(count) \(count == 1 ? "key" : "keys")}")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        case .array(let count):
            Text("[\(count) \(count == 1 ? "item" : "items")]")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
        case .string(let text):
            Text("\"\(text)\"")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(3)
        case .number(let num):
            Text(num)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.indigo)
        case .bool(let flag):
            Text(flag ? "true" : "false")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.orange)
        case .null:
            Text("null")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
    }
}
