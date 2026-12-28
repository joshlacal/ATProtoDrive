//
//  LocalBackupBrowserView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import SwiftUI

/// Parsed node in a collapsible JSON outline tree for offline record inspection.
public struct BackupJSONTreeNode: Identifiable, Sendable {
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
    public let copyValue: String
    public let children: [BackupJSONTreeNode]

    public var isContainer: Bool { !children.isEmpty }

    public static func parse(jsonString: String) -> [BackupJSONTreeNode] {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return []
        }
        return makeNodes(from: object, path: "$")
    }

    public static func allExpandableIDs(in nodes: [BackupJSONTreeNode]) -> Set<String> {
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

    private static func makeNodes(from value: Any, path: String) -> [BackupJSONTreeNode] {
        if let dict = value as? [String: Any] {
            return dict.keys.sorted().map { key in
                makeNode(key: key, value: dict[key] ?? NSNull(), path: "\(path).\(key)")
            }
        }
        if let array = value as? [Any] {
            return array.enumerated().map { index, element in
                makeNode(key: "[\(index)]", value: element, path: "\(path)[\(index)]")
            }
        }
        return [makeNode(key: nil, value: value, path: path)]
    }

    private static func makeNode(key: String?, value: Any, path: String) -> BackupJSONTreeNode {
        if let dict = value as? [String: Any] {
            let children = dict.keys.sorted().map { childKey in
                makeNode(key: childKey, value: dict[childKey] ?? NSNull(), path: "\(path).\(childKey)")
            }
            return BackupJSONTreeNode(
                id: path,
                key: key,
                kind: .object(count: dict.count),
                copyValue: serializedCopy(value),
                children: children
            )
        }
        if let array = value as? [Any] {
            let children = array.enumerated().map { index, element in
                makeNode(key: "[\(index)]", value: element, path: "\(path)[\(index)]")
            }
            return BackupJSONTreeNode(
                id: path,
                key: key,
                kind: .array(count: array.count),
                copyValue: serializedCopy(value),
                children: children
            )
        }
        if let string = value as? String {
            return BackupJSONTreeNode(id: path, key: key, kind: .string(string), copyValue: string, children: [])
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                let flag = number.boolValue
                return BackupJSONTreeNode(id: path, key: key, kind: .bool(flag), copyValue: flag ? "true" : "false", children: [])
            }
            let text = number.stringValue
            return BackupJSONTreeNode(id: path, key: key, kind: .number(text), copyValue: text, children: [])
        }
        return BackupJSONTreeNode(id: path, key: key, kind: .null, copyValue: "null", children: [])
    }

    private static func serializedCopy(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return String(describing: value)
        }
        return text
    }
}

public struct LocalBackupBrowserView: View {
    public let package: BackupPackageSummary
    public let backupStore: BackupStore?
    public let service: BackupService
    public let onBack: (() -> Void)?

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

    private struct DerivedRecordsSnapshot: Sendable {
        let collections: [CollectionEntry]
        let byID: [BackupRecordEntry.ID: BackupRecordEntry]
        let filtered: [BackupRecordEntry]
    }

    private enum CollectionSelection: Hashable {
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

    private enum InspectorTab: String, CaseIterable {
        case manifest = "Manifest"
        case record = "Record"
    }

    private enum RecordDisplayMode: String, CaseIterable {
        case tree = "Tree"
        case raw = "Raw JSON"
    }

    @State private var records: [BackupRecordEntry] = []
    @State private var recordsByID: [BackupRecordEntry.ID: BackupRecordEntry] = [:]
    @State private var cachedCollectionEntries: [CollectionEntry] = []
    @State private var cachedFilteredRecords: [BackupRecordEntry] = []
    @State private var isLoadingRecords: Bool = false
    @State private var loadError: String?
    @State private var reloadAttempt: Int = 0
    @State private var filterTask: Task<Void, Never>?
    @State private var filterGeneration: UInt64 = 0
    @State private var selectedCollectionFilter: CollectionSelection = .all
    @State private var selectedRecordID: BackupRecordEntry.ID?
    @State private var inspectorTab: InspectorTab = .manifest
    @State private var recordDisplayMode: RecordDisplayMode = .tree
    @State private var expandedJSONNodes = Set<String>()
    @State private var searchText: String = ""
    @State private var sortOrder: [KeyPathComparator<BackupRecordEntry>] = [
        KeyPathComparator(\.collection, order: .forward),
        KeyPathComparator(\.rkey, order: .forward),
    ]
    @State private var verificationReport: BackupVerificationReport?
    @State private var isVerifying: Bool = false
    @State private var verificationError: String?
    @State private var copiedBadgeText: String?

    public init(
        package: BackupPackageSummary,
        backupStore: BackupStore? = nil,
        service: BackupService = BackupService(),
        onBack: (() -> Void)? = nil
    ) {
        self.package = package
        self.backupStore = backupStore
        self.service = service
        self.onBack = onBack
    }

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

    private var selectedRecord: BackupRecordEntry? {
        guard let selectedRecordID else { return nil }
        return recordsByID[selectedRecordID]
    }

    private var activeVerificationReport: BackupVerificationReport? {
        verificationReport ?? backupStore?.verificationReports[package.id]
    }

    public var body: some View {
        VStack(spacing: 0) {
            unifiedToolbar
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
                        .frame(minWidth: 180, idealWidth: 210, maxWidth: 280, maxHeight: .infinity)

                    recordsTablePane
                        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)

                    inspectorPane
                        .frame(minWidth: 300, idealWidth: 360, maxWidth: 520, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: LoadRequest(packageID: package.id, attempt: reloadAttempt)) {
            await loadOfflineRecords(for: package)
        }
        .onChange(of: selectedCollectionFilter) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: searchText) { _, newValue in
            scheduleFilterUpdate(debounced: !newValue.isEmpty)
        }
        .onChange(of: sortOrder) { _, _ in
            scheduleFilterUpdate(debounced: false)
        }
        .onChange(of: selectedRecordID) { _, newID in
            if let newID, let record = recordsByID[newID] {
                inspectorTab = .record
                let parsed = BackupJSONTreeNode.parse(jsonString: record.prettyJSON)
                expandedJSONNodes = Set(parsed.filter(\.isContainer).map(\.id))
            }
        }
        .onDisappear {
            filterTask?.cancel()
            filterTask = nil
        }
    }

    private var unifiedToolbar: some View {
        HStack(spacing: 10) {
            if let onBack {
                Button {
                    onBack()
                } label: {
                    Label("Backups", systemImage: "chevron.backward")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(package.manifest.displayTarget)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 5) {
                    Text(package.manifest.shortOriginBadge)
                    Text("·")
                    Text("\(cachedFilteredRecords.count == records.count ? "\(records.count)" : "\(cachedFilteredRecords.count)/\(records.count)") \(records.count == 1 ? "record" : "records")")
                    Text("·")
                    Text(ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file))
                    if let rev = package.manifest.commitRev, !rev.isEmpty {
                        Text("·")
                        Text("rev \(rev)")
                            .font(.system(.caption2, design: .monospaced))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Search records, CIDs, JSON…", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minWidth: 160, idealWidth: 220, maxWidth: 260)
            .background(.quaternary.opacity(0.65), in: Capsule())

            if let copiedBadgeText {
                Text(copiedBadgeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }

            Button {
                inspectorTab = .manifest
            } label: {
                compactVerificationReadout
            }
            .buttonStyle(.plain)
            .help("Show Package Manifest & Verification Details")

            Menu {
                Button {
                    Task { await runVerification(policy: .onlineCryptographic) }
                } label: {
                    Label("Verify Integrity (Online)", systemImage: "checkmark.shield")
                }
                .disabled(isVerifying)

                if !package.manifest.isSpaceBackup {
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
                        backupStore.revealInFinder(package: package)
                    } else {
                        NSWorkspace.shared.activateFileViewerSelecting([package.packageURL])
                    }
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }

                Button {
                    copyToPasteboard(package.manifest.carSHA256, label: "Copied SHA-256")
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
            Label("Error", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
        } else if let report = activeVerificationReport {
            switch report.tier {
            case .cryptographicallyVerified where report.isValid:
                Label("Verified", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            case .structurallyVerifiedOffline where report.isValid:
                Label("Offline Intact", systemImage: "checkmark.shield")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
            default:
                Label("Failed", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
            }
        } else if package.manifest.isCryptographicallyVerifiedInManifest {
            Label("Verified", systemImage: "checkmark.seal")
                .font(.caption)
                .foregroundStyle(.green)
        } else if package.manifest.effectiveVerificationTier == .structurallyVerifiedOffline {
            Label("Offline Structural", systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.orange)
        } else {
            Label("Unverified", systemImage: "questionmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var collectionsSidebar: some View {
        List(selection: $selectedCollectionFilter) {
            HStack {
                Label("All Collections", systemImage: "tray.full")
                    .fontWeight(selectedCollectionFilter == .all ? .semibold : .regular)
                Spacer()
                Text("\(records.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .tag(CollectionSelection.all)

            if !cachedCollectionEntries.isEmpty {
                Section("Collections") {
                    ForEach(cachedCollectionEntries) { item in
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                if let friendly = KnownCollectionNames.title(for: item.nsid) {
                                    Text(friendly)
                                        .font(.body)
                                        .lineLimit(1)
                                    Text(item.nsid)
                                        .font(.system(.caption2, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                } else {
                                    Text(item.nsid)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Text("\(item.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .tag(CollectionSelection.collection(item.nsid))
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var recordsTablePane: some View {
        Group {
            if isLoadingRecords && records.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading records…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if records.isEmpty {
                ContentUnavailableView(
                    "No Records in Backup",
                    systemImage: "doc.text",
                    description: Text("This verified backup snapshot contains zero records.")
                )
            } else if cachedFilteredRecords.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                Table(cachedFilteredRecords, selection: $selectedRecordID, sortOrder: $sortOrder) {
                    TableColumn("Collection", value: \.collection) { entry in
                        Text(entry.collection)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                    }
                    .width(min: 140, ideal: 210)

                    TableColumn("Record Key", value: \.rkey) { entry in
                        Text(entry.rkey)
                            .font(.system(.body, design: .monospaced))
                            .lineLimit(1)
                    }
                    .width(min: 100, ideal: 140)

                    TableColumn("CID", value: \.cid) { entry in
                        Text(entry.cid)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .width(min: 120, ideal: 200)
                }
                .contextMenu(forSelectionType: BackupRecordEntry.ID.self) { selection in
                    if let id = selection.first,
                       let entry = recordsByID[id] {
                        Button("Copy Record Path") {
                            copyToPasteboard(entry.id, label: "Copied path")
                        }
                        Button("Copy CID") {
                            copyToPasteboard(entry.cid, label: "Copied CID")
                        }
                        Button("Copy JSON") {
                            copyToPasteboard(entry.prettyJSON, label: "Copied JSON")
                        }
                    }
                }
            }
        }
    }

    private var inspectorPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Picker("Inspector", selection: $inspectorTab) {
                    ForEach(InspectorTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)

                Spacer()

                if inspectorTab == .record, let record = selectedRecord {
                    Button {
                        copyToPasteboard(record.prettyJSON, label: "Copied JSON")
                    } label: {
                        Label("Copy JSON", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if inspectorTab == .record, let record = selectedRecord {
                recordInspectorContent(record)
            } else if inspectorTab == .record {
                ContentUnavailableView(
                    "No Record Selected",
                    systemImage: "doc.text",
                    description: Text("Select a record from the table to inspect its JSON tree, or switch to Manifest to review snapshot metadata.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                manifestInspectorContent
            }
        }
    }

    private func recordInspectorContent(_ record: BackupRecordEntry) -> some View {
        let parsedNodes = BackupJSONTreeNode.parse(jsonString: record.prettyJSON)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(record.collection)
                        .font(.headline)
                        .lineLimit(1)
                    Text("/ \(record.rkey)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }

                HStack(spacing: 6) {
                    Text("CID:")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(record.cid)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                HStack(spacing: 8) {
                    Picker("Format", selection: $recordDisplayMode) {
                        ForEach(RecordDisplayMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 152)

                    Spacer()

                    if recordDisplayMode == .tree && !parsedNodes.isEmpty {
                        Button("Expand All") {
                            expandedJSONNodes = BackupJSONTreeNode.allExpandableIDs(in: parsedNodes)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)

                        Button("Collapse All") {
                            expandedJSONNodes = []
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            if recordDisplayMode == .tree && !parsedNodes.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(parsedNodes) { node in
                            jsonTreeNodeView(node, depth: 0)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                ScrollView {
                    Text(record.prettyJSON)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func jsonTreeNodeView(_ node: BackupJSONTreeNode, depth: Int) -> AnyView {
        let isExpanded = expandedJSONNodes.contains(node.id)

        return AnyView(
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if depth > 0 {
                        Color.clear.frame(width: CGFloat(depth) * 14, height: 1)
                    }

                    if node.isContainer {
                        Button {
                            if isExpanded {
                                expandedJSONNodes.remove(node.id)
                            } else {
                                expandedJSONNodes.insert(node.id)
                            }
                        } label: {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 10)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(width: 10, height: 1)
                    }

                    if let key = node.key {
                        Text(key)
                            .font(.system(.caption, design: .monospaced).weight(.medium))
                            .foregroundStyle(.cyan)
                        Text(":")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }

                    jsonValueLabel(node.kind)
                        .textSelection(.enabled)

                    Spacer(minLength: 4)

                    Button {
                        copyToPasteboard(node.copyValue, label: "Copied value")
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy node value")
                }
                .padding(.vertical, 2)

                if node.isContainer && isExpanded {
                    ForEach(node.children) { child in
                        jsonTreeNodeView(child, depth: depth + 1)
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func jsonValueLabel(_ kind: BackupJSONTreeNode.ValueKind) -> some View {
        switch kind {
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

    private var manifestInspectorContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Package Manifest", systemImage: "doc.badge.gearshape")
                        .font(.headline)
                    Text("Select any record from the table to inspect its collapsible JSON tree.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let verificationError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                        Text(verificationError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if let report = activeVerificationReport {
                    VStack(alignment: .leading, spacing: 4) {
                        switch report.tier {
                        case .cryptographicallyVerified where report.isValid:
                            Label(
                                "Cryptographically verified: signature, SHA-256, manifest, and \(report.recordCount) records intact.",
                                systemImage: "checkmark.seal.fill"
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                        case .structurallyVerifiedOffline where report.isValid:
                            Label(
                                "Structurally intact offline: SHA-256, CARv1/MST, and \(report.recordCount) records intact.",
                                systemImage: "checkmark.shield"
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                        default:
                            Label(
                                "Integrity check failed (\(report.issues.count) \(report.issues.count == 1 ? "issue" : "issues"))",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        }

                        ForEach(report.notices, id: \.self) { notice in
                            Text("• \(notice)")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }

                        ForEach(report.issues, id: \.self) { issue in
                            Text("• \(issue)")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }

                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Snapshot Metadata")
                        .font(.headline)
                    VStack(alignment: .leading, spacing: 6) {
                        manifestRow("Origin", value: package.manifest.originLabel)
                        manifestRow("DID", value: package.manifest.did, monospaced: true)
                        if let handle = package.manifest.handle, !handle.isEmpty {
                            manifestRow("Handle", value: "@\(handle)")
                        }
                        if let spaceURI = package.manifest.spaceURI, !spaceURI.isEmpty {
                            manifestRow("Space URI", value: spaceURI, monospaced: true)
                        }
                        manifestRow("PDS URL", value: package.manifest.pdsURL.absoluteString, monospaced: true)
                        if let rev = package.manifest.commitRev, !rev.isEmpty {
                            manifestRow("Commit Rev", value: rev, monospaced: true)
                        }
                        if let cid = package.manifest.commitCID, !cid.isEmpty {
                            manifestRow("Commit CID", value: cid, monospaced: true)
                        }
                        manifestRow("Schema Version", value: "v\(package.manifest.schemaVersion)")
                        manifestRow("Archive File", value: package.manifest.carFilename, monospaced: true)
                        manifestRow("Archive Size", value: ByteCountFormatter.string(fromByteCount: package.manifest.carByteCount, countStyle: .file))
                        manifestRow("SHA-256", value: package.manifest.carSHA256, monospaced: true)
                        manifestRow("Verification Tier", value: manifestVerificationTierLabel)
                        if let keyMultibase = package.manifest.verifiedSigningKeyMultibase, !keyMultibase.isEmpty {
                            manifestRow("Verified #atproto Key", value: keyMultibase, monospaced: true)
                        }
                        manifestRow("Verification", value: package.manifest.verificationSummary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                HStack(spacing: 8) {
                    Button {
                        copyToPasteboard(package.manifest.carSHA256, label: "Copied SHA-256")
                    } label: {
                        Label("Copy Archive SHA-256", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        Task { await runVerification(policy: .onlineCryptographic) }
                    } label: {
                        Label("Verify Integrity", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isVerifying)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func manifestRow(_ label: String, value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .caption)
                .textSelection(.enabled)
        }
    }

    private func loadOfflineRecords(for targetPackage: BackupPackageSummary) async {
        filterTask?.cancel()
        filterTask = nil
        filterGeneration &+= 1

        selectedCollectionFilter = .all
        selectedRecordID = nil
        inspectorTab = .manifest
        expandedJSONNodes = []
        searchText = ""
        verificationReport = nil
        verificationError = nil
        records = []
        recordsByID = [:]
        cachedCollectionEntries = []
        cachedFilteredRecords = []
        loadError = nil
        isLoadingRecords = true

        let initialSortDescriptors = Self.sortDescriptors(from: sortOrder)
        let store = backupStore
        let localService = service
        let packageURL = targetPackage.packageURL

        do {
            let loaded: [BackupRecordEntry]
            if let store {
                loaded = try await store.loadRecords(for: targetPackage)
            } else {
                loaded = try await Self.runOffMainActor {
                    try localService.loadRecords(at: packageURL)
                }
            }
            try Task.checkCancellation()

            let derived = try await Self.runOffMainActor {
                DerivedRecordsSnapshot(
                    collections: Self.buildCollectionEntries(from: loaded),
                    byID: Self.buildRecordsByID(from: loaded),
                    filtered: Self.filterAndSortRecords(
                        loaded,
                        collection: nil,
                        query: "",
                        sortDescriptors: initialSortDescriptors
                    )
                )
            }
            guard !Task.isCancelled else { return }

            filterTask?.cancel()
            filterTask = nil
            filterGeneration &+= 1

            records = loaded
            recordsByID = derived.byID
            cachedCollectionEntries = derived.collections
            cachedFilteredRecords = derived.filtered
            loadError = nil
            isLoadingRecords = false

            let currentDescriptors = Self.sortDescriptors(from: sortOrder)
            if selectedCollectionFilter != .all || !searchText.isEmpty || currentDescriptors != initialSortDescriptors {
                scheduleFilterUpdate(debounced: false)
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            records = []
            recordsByID = [:]
            cachedCollectionEntries = []
            cachedFilteredRecords = []
            loadError = error.localizedDescription
            isLoadingRecords = false
        }
    }

    private func scheduleFilterUpdate(debounced: Bool) {
        filterTask?.cancel()
        filterGeneration &+= 1
        let generation = filterGeneration

        let currentRecords = records
        guard !currentRecords.isEmpty else {
            cachedFilteredRecords = []
            return
        }

        let collection = selectedCollectionFilter.collectionNSID
        let query = searchText
        let descriptors = Self.sortDescriptors(from: sortOrder)

        filterTask = Task {
            if debounced {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled else { return }

            do {
                let filtered = try await Self.runOffMainActor {
                    Self.filterAndSortRecords(
                        currentRecords,
                        collection: collection,
                        query: query,
                        sortDescriptors: descriptors
                    )
                }
                guard !Task.isCancelled, generation == filterGeneration else { return }
                cachedFilteredRecords = filtered
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private var manifestVerificationTierLabel: String {
        switch package.manifest.effectiveVerificationTier {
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

    private func runVerification(
        policy: BackupVerificationPolicy = .onlineCryptographic
    ) async {
        isVerifying = true
        verificationError = nil
        defer { isVerifying = false }

        do {
            if let backupStore {
                verificationReport = try await backupStore.verify(package: package, policy: policy)
            } else {
                verificationReport = try await service.verifyPackage(at: package.packageURL, policy: policy)
            }
        } catch {
            verificationError = error.localizedDescription
        }
    }

    private func copyToPasteboard(_ string: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        copiedBadgeText = label
        Task {
            try? await Task.sleep(for: .seconds(1.8))
            if copiedBadgeText == label {
                copiedBadgeText = nil
            }
        }
    }
}
