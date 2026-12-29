//
//  BackupSnapshotDiff.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import os
import SwiftUI
import UniformTypeIdentifiers

/// Classification of a record when comparing Snapshot A (baseline) against Snapshot B / Live (target).
public enum BackupRecordDeltaStatus: String, Hashable, Codable, Sendable {
    case added = "Added"
    case modified = "Modified"
    case removed = "Removed"
    case unchanged = "Unchanged"

    public var isChanged: Bool {
        self != .unchanged
    }
}

/// Filter tabs for the snapshot comparison timeline bar.
public enum BackupDiffFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case changed = "Changed"
    case added = "Added"
    case modified = "Modified"
    case removed = "Removed"

    public var id: String { rawValue }
}

/// Per-collection delta summary computed across a snapshot comparison.
public struct BackupCollectionDeltaSummary: Identifiable, Hashable, Sendable {
    public let nsid: String
    public let totalCount: Int
    public let addedCount: Int
    public let modifiedCount: Int
    public let removedCount: Int
    public let unchangedCount: Int
    public let blobCount: Int

    public var id: String { nsid }
    public var changedCount: Int { addedCount + modifiedCount + removedCount }
    public var hasChanges: Bool { changedCount > 0 }

    public init(
        nsid: String,
        totalCount: Int,
        addedCount: Int,
        modifiedCount: Int,
        removedCount: Int,
        unchangedCount: Int,
        blobCount: Int
    ) {
        self.nsid = nsid
        self.totalCount = totalCount
        self.addedCount = addedCount
        self.modifiedCount = modifiedCount
        self.removedCount = removedCount
        self.unchangedCount = unchangedCount
        self.blobCount = blobCount
    }
}

/// Tri-state checkbox state for collections and select-all headers.
public enum BackupSelectionState: Equatable, Sendable {
    case off
    case mixed
    case on

    public var systemImageName: String {
        switch self {
        case .off:
            return "square"
        case .mixed:
            return "minus.square.fill"
        case .on:
            return "checkmark.square.fill"
        }
    }
}

/// Metadata for an AT Protocol blob reference (`$type == "blob"`) discovered inside a record's JSON.
public struct BackupReferencedBlob: Hashable, Codable, Sendable {
    public let cid: String
    public let mimeType: String?
    public let declaredSize: Int64?
    public let jsonPointer: String

    public init(
        cid: String,
        mimeType: String? = nil,
        declaredSize: Int64? = nil,
        jsonPointer: String
    ) {
        self.cid = cid
        self.mimeType = mimeType
        self.declaredSize = declaredSize
        self.jsonPointer = jsonPointer
    }
}

/// Thread-safe, bounded CID-keyed cache of extracted ATProto blob references.
public final class BackupBlobMetadataCache: Sendable {
    public static let defaultMaxEntries = 50_000

    private struct Storage: Sendable {
        var blobsByCID: [String: [BackupReferencedBlob]] = [:]
        var insertionOrder: [String] = []
        var hitCount: Int = 0
        var missCount: Int = 0
    }

    private let maxEntries: Int
    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    public init(maxEntries: Int = BackupBlobMetadataCache.defaultMaxEntries) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Returns cached blob references for `cid`, or computes and stores them via `extract` on a cache miss.
    public func blobs(
        forCID cid: String,
        extract: () -> [BackupReferencedBlob]
    ) -> [BackupReferencedBlob] {
        guard !cid.isEmpty else {
            return extract()
        }
        if let cached = storage.withLock({ state -> [BackupReferencedBlob]? in
            if let existing = state.blobsByCID[cid] {
                state.hitCount += 1
                return existing
            }
            return nil
        }) {
            return cached
        }

        let extracted = extract()

        storage.withLock { state in
            if state.blobsByCID[cid] == nil {
                state.missCount += 1
                if state.blobsByCID.count >= maxEntries {
                    let evictCount = max(1, maxEntries / 2)
                    let toEvict = state.insertionOrder.prefix(evictCount)
                    for key in toEvict {
                        state.blobsByCID.removeValue(forKey: key)
                    }
                    state.insertionOrder.removeFirst(min(evictCount, state.insertionOrder.count))
                }
                state.blobsByCID[cid] = extracted
                state.insertionOrder.append(cid)
            } else {
                state.hitCount += 1
            }
        }

        return extracted
    }

    public func blobs(forCID cid: String, prettyJSON: String) -> [BackupReferencedBlob] {
        blobs(forCID: cid) {
            BackupBlobReferenceExtractor.extract(from: prettyJSON)
        }
    }

    public func cachedBlobs(forCID cid: String) -> [BackupReferencedBlob]? {
        guard !cid.isEmpty else { return nil }
        return storage.withLock { $0.blobsByCID[cid] }
    }

    public func snapshot() -> [String: [BackupReferencedBlob]] {
        storage.withLock { $0.blobsByCID }
    }

    public func removeAll() {
        storage.withLock { state in
            state.blobsByCID.removeAll()
            state.insertionOrder.removeAll()
        }
    }

    public var count: Int {
        storage.withLock { $0.blobsByCID.count }
    }

    var metrics: (hits: Int, misses: Int) {
        storage.withLock { ($0.hitCount, $0.missCount) }
    }
}

/// Extracts ATProto `$type: "blob"` references from pretty-printed record JSON offline.
public enum BackupBlobReferenceExtractor {
    static func mightContainBlobReference(_ prettyJSON: String) -> Bool {
        if prettyJSON.range(of: "\\u", options: .literal) != nil {
            return true
        }
        return prettyJSON.range(of: "\"$type\"", options: .literal) != nil
            && prettyJSON.range(of: "\"blob\"", options: .literal) != nil
    }

    public static func extract(from prettyJSON: String) -> [BackupReferencedBlob] {
        guard mightContainBlobReference(prettyJSON) else {
            return []
        }
        guard let data = prettyJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        else {
            return []
        }
        var results: [BackupReferencedBlob] = []
        walk(object, pointer: "", into: &results)
        return results
    }

    private static func escapePointerComponent(_ key: String) -> String {
        key.replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }

    private static func walk(_ value: Any, pointer: String, into results: inout [BackupReferencedBlob]) {
        if let dict = value as? [String: Any] {
            if let blob = parseBlob(from: dict, pointer: pointer) {
                results.append(blob)
            }
            for key in dict.keys.sorted() {
                guard let child = dict[key] else { continue }
                walk(child, pointer: "\(pointer)/\(escapePointerComponent(key))", into: &results)
            }
        } else if let array = value as? [Any] {
            for (index, child) in array.enumerated() {
                walk(child, pointer: "\(pointer)/\(index)", into: &results)
            }
        }
    }

    private static func parseBlob(from dict: [String: Any], pointer: String) -> BackupReferencedBlob? {
        guard (dict["$type"] as? String) == "blob" else { return nil }
        let cid: String?
        if let ref = dict["ref"] as? [String: Any], let link = ref["$link"] as? String, !link.isEmpty {
            cid = link
        } else if let legacyCID = dict["cid"] as? String, !legacyCID.isEmpty {
            cid = legacyCID
        } else {
            cid = nil
        }
        guard let cid else { return nil }
        let mimeType = dict["mimeType"] as? String
        let declaredSize: Int64?
        if let number = dict["size"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            declaredSize = number.int64Value
        } else {
            declaredSize = nil
        }
        return BackupReferencedBlob(
            cid: cid,
            mimeType: mimeType,
            declaredSize: declaredSize,
            jsonPointer: pointer
        )
    }
}

/// Unified entry representing a single `(collection, rkey)` across a snapshot comparison.
public struct BackupRecordDiffEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let collection: String
    public let rkey: String
    public let status: BackupRecordDeltaStatus
    public let baselineRecord: BackupRecordEntry?
    public let targetRecord: BackupRecordEntry?
    public let referencedBlobs: [BackupReferencedBlob]
    public let estimatedExportBytes: Int64

    /// The primary record to display or export (prefers target/newer record, falls back to baseline for removed records).
    public var displayRecord: BackupRecordEntry {
        if let targetRecord {
            return targetRecord
        }
        // A diff entry always has at least one of targetRecord or baselineRecord.
        return baselineRecord!
    }

    public var cid: String {
        displayRecord.cid
    }

    public var prettyJSON: String {
        displayRecord.prettyJSON
    }

    public init(
        status: BackupRecordDeltaStatus,
        baselineRecord: BackupRecordEntry?,
        targetRecord: BackupRecordEntry?,
        blobCache: BackupBlobMetadataCache? = nil
    ) {
        let primary = targetRecord ?? baselineRecord!
        self.id = primary.id
        self.collection = primary.collection
        self.rkey = primary.rkey
        self.status = status
        self.baselineRecord = baselineRecord
        self.targetRecord = targetRecord
        let blobs: [BackupReferencedBlob]
        if let blobCache {
            blobs = blobCache.blobs(forCID: primary.cid, prettyJSON: primary.prettyJSON)
        } else {
            blobs = BackupBlobReferenceExtractor.extract(from: primary.prettyJSON)
        }
        self.referencedBlobs = blobs
        self.estimatedExportBytes = Int64(primary.prettyJSON.utf8.count)
    }
}

/// Result of diffing two snapshots (or a single snapshot when `baseline == target`).
public struct BackupSnapshotDiff: Hashable, Sendable {
    public let entries: [BackupRecordDiffEntry]
    public let addedCount: Int
    public let modifiedCount: Int
    public let removedCount: Int
    public let unchangedCount: Int

    public var totalCount: Int { entries.count }
    public var changedCount: Int { addedCount + modifiedCount + removedCount }

    public init(entries: [BackupRecordDiffEntry]) {
        self.entries = entries
        var added = 0
        var modified = 0
        var removed = 0
        var unchanged = 0
        for entry in entries {
            switch entry.status {
            case .added:
                added += 1
            case .modified:
                modified += 1
            case .removed:
                removed += 1
            case .unchanged:
                unchanged += 1
            }
        }
        self.addedCount = added
        self.modifiedCount = modified
        self.removedCount = removed
        self.unchangedCount = unchanged
    }

    /// Computes a deterministic diff between `baseline` (Snapshot A) and `target` (Snapshot B or Live)
    /// keyed by `(collection, rkey)` and compared by `cid` and JSON payload.
    public static func compute(
        baseline: [BackupRecordEntry],
        target: [BackupRecordEntry],
        blobCache: BackupBlobMetadataCache? = nil
    ) -> BackupSnapshotDiff {
        var baselineByID: [String: BackupRecordEntry] = [:]
        baselineByID.reserveCapacity(baseline.count)
        for record in baseline {
            baselineByID[record.id] = record
        }

        var targetByID: [String: BackupRecordEntry] = [:]
        targetByID.reserveCapacity(target.count)
        for record in target {
            targetByID[record.id] = record
        }

        let allIDs = Set(baselineByID.keys).union(targetByID.keys)
        var entries: [BackupRecordDiffEntry] = []
        entries.reserveCapacity(allIDs.count)

        for id in allIDs {
            let oldRecord = baselineByID[id]
            let newRecord = targetByID[id]
            switch (oldRecord, newRecord) {
            case (nil, let added?):
                entries.append(BackupRecordDiffEntry(
                    status: .added,
                    baselineRecord: nil,
                    targetRecord: added,
                    blobCache: blobCache
                ))
            case (let removed?, nil):
                entries.append(BackupRecordDiffEntry(
                    status: .removed,
                    baselineRecord: removed,
                    targetRecord: nil,
                    blobCache: blobCache
                ))
            case (let old?, let new?):
                let status: BackupRecordDeltaStatus = (old.cid != new.cid || old.prettyJSON != new.prettyJSON)
                    ? .modified
                    : .unchanged
                entries.append(BackupRecordDiffEntry(
                    status: status,
                    baselineRecord: old,
                    targetRecord: new,
                    blobCache: blobCache
                ))
            case (nil, nil):
                continue
            }
        }

        entries.sort { lhs, rhs in
            if lhs.collection != rhs.collection {
                return lhs.collection < rhs.collection
            }
            return lhs.rkey < rhs.rkey
        }

        return BackupSnapshotDiff(entries: entries)
    }

    /// Creates a single-snapshot view where every record is `.unchanged`.
    public static func singleSnapshot(
        _ records: [BackupRecordEntry],
        blobCache: BackupBlobMetadataCache? = nil
    ) -> BackupSnapshotDiff {
        let entries = records
            .sorted { ($0.collection, $0.rkey) < ($1.collection, $1.rkey) }
            .map {
                BackupRecordDiffEntry(
                    status: .unchanged,
                    baselineRecord: $0,
                    targetRecord: $0,
                    blobCache: blobCache
                )
            }
        return BackupSnapshotDiff(entries: entries)
    }

    public func count(for filter: BackupDiffFilter) -> Int {
        switch filter {
        case .all:
            return totalCount
        case .changed:
            return changedCount
        case .added:
            return addedCount
        case .modified:
            return modifiedCount
        case .removed:
            return removedCount
        }
    }

    /// Deterministic per-collection breakdown of added, modified, removed, and unchanged records.
    public var collectionSummaries: [BackupCollectionDeltaSummary] {
        let grouped = Dictionary(grouping: entries, by: \.collection)
        return grouped.keys.sorted().map { nsid in
            let items = grouped[nsid] ?? []
            var added = 0
            var modified = 0
            var removed = 0
            var unchanged = 0
            var blobs = 0
            for item in items {
                blobs += item.referencedBlobs.count
                switch item.status {
                case .added: added += 1
                case .modified: modified += 1
                case .removed: removed += 1
                case .unchanged: unchanged += 1
                }
            }
            return BackupCollectionDeltaSummary(
                nsid: nsid,
                totalCount: items.count,
                addedCount: added,
                modifiedCount: modified,
                removedCount: removed,
                unchangedCount: unchanged,
                blobCount: blobs
            )
        }
    }

    public var changedCollectionCount: Int {
        collectionSummaries.filter(\.hasChanges).count
    }

    public var addedCollectionCount: Int {
        collectionSummaries.filter { $0.totalCount > 0 && $0.addedCount == $0.totalCount }.count
    }

    public var removedCollectionCount: Int {
        collectionSummaries.filter { $0.totalCount > 0 && $0.removedCount == $0.totalCount }.count
    }

    public func filtered(
        collection: String?,
        deltaFilter: BackupDiffFilter,
        query: String
    ) -> [BackupRecordDiffEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { entry in
            if let collection, !collection.isEmpty, entry.collection != collection {
                return false
            }
            switch deltaFilter {
            case .all:
                break
            case .changed:
                guard entry.status.isChanged else { return false }
            case .added:
                guard entry.status == .added else { return false }
            case .modified:
                guard entry.status == .modified else { return false }
            case .removed:
                guard entry.status == .removed else { return false }
            }
            guard !trimmed.isEmpty else { return true }
            return entry.collection.localizedStandardContains(trimmed)
                || entry.rkey.localizedStandardContains(trimmed)
                || entry.cid.localizedStandardContains(trimmed)
                || entry.prettyJSON.localizedStandardContains(trimmed)
                || (entry.baselineRecord?.prettyJSON.localizedStandardContains(trimmed) ?? false)
        }
    }
}

// MARK: - Unified Field-Level JSON Diff Engine

/// A single line in a unified monospaced JSON diff for the inspector pane.
public struct BackupJSONDiffLine: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case context
        case added
        case removed
        case modified
    }

    public let id: Int
    public let kind: Kind
    public let text: String

    public init(id: Int, kind: Kind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }
}

/// Aggregated line counts for a unified JSON diff.
public struct BackupJSONDiffCounts: Equatable, Sendable {
    public let added: Int
    public let modified: Int
    public let removed: Int
    public let context: Int

    public var totalChanges: Int { added + modified + removed }

    public init(added: Int, modified: Int, removed: Int, context: Int) {
        self.added = added
        self.modified = modified
        self.removed = removed
        self.context = context
    }
}

/// Computes field-level unified JSON diffs between two pretty-printed JSON payloads.
public enum BackupJSONDiffEngine {
    public static func counts(in lines: [BackupJSONDiffLine]) -> BackupJSONDiffCounts {
        var added = 0
        var modified = 0
        var removed = 0
        var context = 0
        for line in lines {
            switch line.kind {
            case .added: added += 1
            case .modified: modified += 1
            case .removed: removed += 1
            case .context: context += 1
            }
        }
        return BackupJSONDiffCounts(added: added, modified: modified, removed: removed, context: context)
    }

    public static func unifiedDiff(
        baselineJSON: String?,
        targetJSON: String?
    ) -> [BackupJSONDiffLine] {
        switch (baselineJSON, targetJSON) {
        case (nil, let target?):
            return splitLines(target).enumerated().map { index, line in
                BackupJSONDiffLine(id: index, kind: .added, text: "+ \(line)")
            }
        case (let baseline?, nil):
            return splitLines(baseline).enumerated().map { index, line in
                BackupJSONDiffLine(id: index, kind: .removed, text: "- \(line)")
            }
        case (nil, nil):
            return []
        case (let baseline?, let target?):
            if baseline == target {
                return splitLines(target).enumerated().map { index, line in
                    BackupJSONDiffLine(id: index, kind: .context, text: "  \(line)")
                }
            }
            if let oldObj = parseJSONObject(baseline), let newObj = parseJSONObject(target) {
                var lines: [BackupJSONDiffLine] = []
                appendObjectDiff(old: oldObj, new: newObj, indent: 0, isTrailing: true, into: &lines)
                return lines
            }
            return lineBasedLCSDiff(baseline: splitLines(baseline), target: splitLines(target))
        }
    }

    private static func parseJSONObject(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = object as? [String: Any]
        else {
            return nil
        }
        return dict
    }

    private static func splitLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func appendLine(_ kind: BackupJSONDiffLine.Kind, _ text: String, into lines: inout [BackupJSONDiffLine]) {
        lines.append(BackupJSONDiffLine(id: lines.count, kind: kind, text: text))
    }

    private static func appendObjectDiff(
        old: [String: Any],
        new: [String: Any],
        indent: Int,
        isTrailing: Bool,
        into lines: inout [BackupJSONDiffLine]
    ) {
        let pad = String(repeating: "  ", count: indent)
        let innerPad = String(repeating: "  ", count: indent + 1)
        appendLine(.context, "  \(pad){", into: &lines)

        let keys = Set(old.keys).union(new.keys).sorted()
        for (idx, key) in keys.enumerated() {
            let comma = (idx < keys.count - 1) ? "," : ""
            let encodedKey = encodeJSONString(key)
            let oldValue = old[key]
            let newValue = new[key]

            switch (oldValue, newValue) {
            case (nil, let added?):
                let formatted = formatValue(added, indent: indent + 1)
                appendPrefixedLines(
                    prefix: "+ ",
                    kind: .added,
                    firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                    remainingLines: Array(formatted.dropFirst()),
                    trailingComma: formatted.count > 1 ? comma : "",
                    into: &lines
                )

            case (let removed?, nil):
                let formatted = formatValue(removed, indent: indent + 1)
                appendPrefixedLines(
                    prefix: "- ",
                    kind: .removed,
                    firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                    remainingLines: Array(formatted.dropFirst()),
                    trailingComma: formatted.count > 1 ? comma : "",
                    into: &lines
                )

            case (let oldVal?, let newVal?):
                if jsonValuesEqual(oldVal, newVal) {
                    let formatted = formatValue(newVal, indent: indent + 1)
                    appendPrefixedLines(
                        prefix: "  ",
                        kind: .context,
                        firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                        remainingLines: Array(formatted.dropFirst()),
                        trailingComma: formatted.count > 1 ? comma : "",
                        into: &lines
                    )
                } else if let oldDict = oldVal as? [String: Any], let newDict = newVal as? [String: Any] {
                    appendLine(.context, "  \(innerPad)\(encodedKey): {", into: &lines)
                    let childKeys = Set(oldDict.keys).union(newDict.keys).sorted()
                    appendNestedObjectBody(
                        old: oldDict,
                        new: newDict,
                        keys: childKeys,
                        indent: indent + 2,
                        into: &lines
                    )
                    appendLine(.context, "  \(innerPad)}\(comma)", into: &lines)
                } else {
                    let formattedOld = formatValue(oldVal, indent: indent + 1)
                    appendPrefixedLines(
                        prefix: "- ",
                        kind: .removed,
                        firstLine: "\(innerPad)\(encodedKey): \(formattedOld.first ?? "null")\(formattedOld.count == 1 ? comma : "")",
                        remainingLines: Array(formattedOld.dropFirst()),
                        trailingComma: formattedOld.count > 1 ? comma : "",
                        into: &lines
                    )
                    let formattedNew = formatValue(newVal, indent: indent + 1)
                    appendPrefixedLines(
                        prefix: "~ ",
                        kind: .modified,
                        firstLine: "\(innerPad)\(encodedKey): \(formattedNew.first ?? "null")\(formattedNew.count == 1 ? comma : "")",
                        remainingLines: Array(formattedNew.dropFirst()),
                        trailingComma: formattedNew.count > 1 ? comma : "",
                        into: &lines
                    )
                }

            case (nil, nil):
                continue
            }
        }

        appendLine(.context, "  \(pad)}\(isTrailing ? "" : ",")", into: &lines)
    }

    private static func appendNestedObjectBody(
        old: [String: Any],
        new: [String: Any],
        keys: [String],
        indent: Int,
        into lines: inout [BackupJSONDiffLine]
    ) {
        let innerPad = String(repeating: "  ", count: indent)
        for (idx, key) in keys.enumerated() {
            let comma = (idx < keys.count - 1) ? "," : ""
            let encodedKey = encodeJSONString(key)
            switch (old[key], new[key]) {
            case (nil, let added?):
                let formatted = formatValue(added, indent: indent)
                appendPrefixedLines(
                    prefix: "+ ",
                    kind: .added,
                    firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                    remainingLines: Array(formatted.dropFirst()),
                    trailingComma: formatted.count > 1 ? comma : "",
                    into: &lines
                )
            case (let removed?, nil):
                let formatted = formatValue(removed, indent: indent)
                appendPrefixedLines(
                    prefix: "- ",
                    kind: .removed,
                    firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                    remainingLines: Array(formatted.dropFirst()),
                    trailingComma: formatted.count > 1 ? comma : "",
                    into: &lines
                )
            case (let oldVal?, let newVal?):
                if jsonValuesEqual(oldVal, newVal) {
                    let formatted = formatValue(newVal, indent: indent)
                    appendPrefixedLines(
                        prefix: "  ",
                        kind: .context,
                        firstLine: "\(innerPad)\(encodedKey): \(formatted.first ?? "null")\(formatted.count == 1 ? comma : "")",
                        remainingLines: Array(formatted.dropFirst()),
                        trailingComma: formatted.count > 1 ? comma : "",
                        into: &lines
                    )
                } else if let oldDict = oldVal as? [String: Any], let newDict = newVal as? [String: Any] {
                    appendLine(.context, "  \(innerPad)\(encodedKey): {", into: &lines)
                    let childKeys = Set(oldDict.keys).union(newDict.keys).sorted()
                    appendNestedObjectBody(
                        old: oldDict,
                        new: newDict,
                        keys: childKeys,
                        indent: indent + 1,
                        into: &lines
                    )
                    appendLine(.context, "  \(innerPad)}\(comma)", into: &lines)
                } else {
                    let formattedOld = formatValue(oldVal, indent: indent)
                    appendPrefixedLines(
                        prefix: "- ",
                        kind: .removed,
                        firstLine: "\(innerPad)\(encodedKey): \(formattedOld.first ?? "null")\(formattedOld.count == 1 ? comma : "")",
                        remainingLines: Array(formattedOld.dropFirst()),
                        trailingComma: formattedOld.count > 1 ? comma : "",
                        into: &lines
                    )
                    let formattedNew = formatValue(newVal, indent: indent)
                    appendPrefixedLines(
                        prefix: "~ ",
                        kind: .modified,
                        firstLine: "\(innerPad)\(encodedKey): \(formattedNew.first ?? "null")\(formattedNew.count == 1 ? comma : "")",
                        remainingLines: Array(formattedNew.dropFirst()),
                        trailingComma: formattedNew.count > 1 ? comma : "",
                        into: &lines
                    )
                }
            case (nil, nil):
                continue
            }
        }
    }

    private static func appendPrefixedLines(
        prefix: String,
        kind: BackupJSONDiffLine.Kind,
        firstLine: String,
        remainingLines: [String],
        trailingComma: String,
        into lines: inout [BackupJSONDiffLine]
    ) {
        appendLine(kind, "\(prefix)\(firstLine)", into: &lines)
        for (index, line) in remainingLines.enumerated() {
            let suffix = (index == remainingLines.count - 1) ? trailingComma : ""
            appendLine(kind, "\(prefix)\(line)\(suffix)", into: &lines)
        }
    }

    private static func formatValue(_ value: Any, indent: Int) -> [String] {
        if let string = value as? String {
            return [encodeJSONString(string)]
        }
        if value is NSNull {
            return ["null"]
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return [number.boolValue ? "true" : "false"]
            }
            return [number.stringValue]
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(
               withJSONObject: value,
               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
           ),
           let raw = String(data: data, encoding: .utf8)
        {
            let lines = splitLines(raw)
            let pad = String(repeating: "  ", count: indent)
            return lines.enumerated().map { idx, line in
                idx == 0 ? line : "\(pad)\(line)"
            }
        }
        return [encodeJSONString(String(describing: value))]
    }

    private static func encodeJSONString(_ string: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [string], options: [.withoutEscapingSlashes]),
           let encoded = String(data: data, encoding: .utf8),
           encoded.count >= 2
        {
            return String(encoded.dropFirst().dropLast())
        }
        return "\"\(string)\""
    }

    private static func jsonValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if lhs is NSNull && rhs is NSNull { return true }
        if let l = lhs as? String, let r = rhs as? String { return l == r }
        if let l = lhs as? NSNumber, let r = rhs as? NSNumber {
            let lIsBool = CFGetTypeID(l) == CFBooleanGetTypeID()
            let rIsBool = CFGetTypeID(r) == CFBooleanGetTypeID()
            guard lIsBool == rIsBool else { return false }
            return l == r
        }
        if let l = lhs as? [String: Any], let r = rhs as? [String: Any] {
            guard l.count == r.count else { return false }
            for (k, lv) in l {
                guard let rv = r[k], jsonValuesEqual(lv, rv) else { return false }
            }
            return true
        }
        if let l = lhs as? [Any], let r = rhs as? [Any] {
            guard l.count == r.count else { return false }
            return zip(l, r).allSatisfy { jsonValuesEqual($0, $1) }
        }
        return false
    }

    private static func lineBasedLCSDiff(baseline: [String], target: [String]) -> [BackupJSONDiffLine] {
        var lines: [BackupJSONDiffLine] = []
        let targetSet = Set(target)
        let baselineSet = Set(baseline)
        for line in baseline where !targetSet.contains(line) {
            appendLine(.removed, "- \(line)", into: &lines)
        }
        for line in target {
            if baselineSet.contains(line) {
                appendLine(.context, "  \(line)", into: &lines)
            } else {
                appendLine(.added, "+ \(line)", into: &lines)
            }
        }
        return lines
    }
}

// MARK: - Cascading Tri-State Selection Coordinator

public enum BackupSelectionCoordinator {
    /// Computes the tri-state checkbox state for a subset of record IDs (e.g. a collection or visible rows).
    public static func selectionState(
        for memberIDs: [BackupRecordEntry.ID],
        checkedIDs: Set<BackupRecordEntry.ID>
    ) -> BackupSelectionState {
        guard !memberIDs.isEmpty else { return .off }
        var selectedCount = 0
        for id in memberIDs where checkedIDs.contains(id) {
            selectedCount += 1
        }
        if selectedCount == 0 {
            return .off
        }
        if selectedCount == memberIDs.count {
            return .on
        }
        return .mixed
    }

    /// Toggles all `memberIDs` together: `.on` clears them; `.off` or `.mixed` selects all of them.
    public static func toggleGroup(
        memberIDs: [BackupRecordEntry.ID],
        in checkedIDs: inout Set<BackupRecordEntry.ID>
    ) {
        let state = selectionState(for: memberIDs, checkedIDs: checkedIDs)
        switch state {
        case .on:
            for id in memberIDs {
                checkedIDs.remove(id)
            }
        case .off, .mixed:
            for id in memberIDs {
                checkedIDs.insert(id)
            }
        }
    }

    /// Toggles a single record ID in the checked set.
    public static func toggleRecord(
        _ id: BackupRecordEntry.ID,
        in checkedIDs: inout Set<BackupRecordEntry.ID>
    ) {
        if checkedIDs.contains(id) {
            checkedIDs.remove(id)
        } else {
            checkedIDs.insert(id)
        }
    }
}

// MARK: - Selective Export Summary & Native Finder Drag-Out

public struct BackupSelectiveExportSummary: Equatable, Sendable {
    public let destinationURL: URL
    public let exportedRecordCount: Int
    public let exportedBlobReferenceCount: Int
    public let totalBytesWritten: Int64

    public init(
        destinationURL: URL,
        exportedRecordCount: Int,
        exportedBlobReferenceCount: Int,
        totalBytesWritten: Int64
    ) {
        self.destinationURL = destinationURL
        self.exportedRecordCount = exportedRecordCount
        self.exportedBlobReferenceCount = exportedBlobReferenceCount
        self.totalBytesWritten = totalBytesWritten
    }
}

/// SwiftUI `Transferable` payload for dragging one or more backup records (or a collection) directly to Finder.
public struct BackupRecordDragItem: Transferable, Sendable {
    public let records: [BackupRecordEntry]
    public let suggestedName: String

    public init(records: [BackupRecordEntry], suggestedName: String? = nil) {
        self.records = records
        if let suggestedName, !suggestedName.isEmpty {
            self.suggestedName = suggestedName
        } else if records.count == 1, let only = records.first {
            self.suggestedName = "\(BackupService.sanitizeFilenameComponent(only.collection))-\(BackupService.sanitizeFilenameComponent(only.rkey)).json"
        } else {
            self.suggestedName = "backup-export-\(records.count)-records"
        }
    }

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { item in
            let url = try BackupService.stageDragExport(records: item.records, suggestedName: item.suggestedName)
            return SentTransferredFile(url)
        }
        .exportingCondition { $0.records.count == 1 }

        FileRepresentation(exportedContentType: .folder) { item in
            let url = try BackupService.stageDragExport(records: item.records, suggestedName: item.suggestedName)
            return SentTransferredFile(url)
        }
        .exportingCondition { $0.records.count > 1 }
    }
}

/// AppKit `NSFilePromiseProviderDelegate` enabling Finder file-promise drag-out for backup records.
public final class BackupExportFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    public let records: [BackupRecordEntry]
    public let suggestedName: String

    public init(records: [BackupRecordEntry], suggestedName: String? = nil) {
        self.records = records
        if let suggestedName, !suggestedName.isEmpty {
            self.suggestedName = suggestedName
        } else if records.count == 1, let only = records.first {
            self.suggestedName = "\(BackupService.sanitizeFilenameComponent(only.collection))-\(BackupService.sanitizeFilenameComponent(only.rkey)).json"
        } else {
            self.suggestedName = "backup-export-\(records.count)-records"
        }
        super.init()
    }

    public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        suggestedName
    }

    public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        do {
            try BackupService.writeDragPayload(records: records, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
