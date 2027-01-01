//
//  RecordStudioModel.swift
//  ATProtoDrive
//

import Foundation
import Observation

// MARK: - Studio Mode

public enum RecordStudioMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case fields = "Fields"
    case split = "Split"
    case raw = "Raw"

    public var id: Self { self }
}

// MARK: - Blob Attachment

public struct RecordStudioBlobAttachment: Equatable, Hashable, Sendable {
    public let cid: String
    public let mimeType: String
    public let size: Int
    public let filename: String?

    public init(
        cid: String,
        mimeType: String,
        size: Int,
        filename: String? = nil
    ) {
        self.cid = cid
        self.mimeType = mimeType
        self.size = size
        self.filename = filename
    }

    public var displayName: String {
        if let filename, !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return filename
        }
        return BlobFileHelper.suggestedFilename(cid: cid, mimeType: mimeType)
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, size)), countStyle: .file)
    }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "$type": "blob",
            "mimeType": mimeType,
            "size": size
        ]
        if !cid.isEmpty {
            obj["ref"] = ["$link": cid]
        }
        return obj
    }

    public static func parse(from dict: [String: Any]) -> RecordStudioBlobAttachment? {
        guard let type = dict["$type"] as? String, type == "blob" else { return nil }
        let mimeType = (dict["mimeType"] as? String) ?? "application/octet-stream"
        let size: Int
        if let intSize = dict["size"] as? Int {
            size = intSize
        } else if let numSize = dict["size"] as? NSNumber {
            size = numSize.intValue
        } else {
            size = 0
        }
        let cid: String
        if let refDict = dict["ref"] as? [String: Any],
           let link = refDict["$link"] as? String {
            cid = link
        } else if let cidStr = dict["cid"] as? String {
            cid = cidStr
        } else {
            cid = ""
        }
        return RecordStudioBlobAttachment(cid: cid, mimeType: mimeType, size: size)
    }
}

// MARK: - Structured Field Model

public enum RecordStudioFieldKind: Equatable, Sendable {
    case text(value: String, isMultiline: Bool, maxGraphemes: Int?)
    case timestamp(value: String)
    case stringArray(values: [String], placeholder: String)
    case bool(value: Bool)
    case number(value: String)
    case blob(attachment: RecordStudioBlobAttachment?)
    case nestedJSON(prettyJSON: String)
}

public struct RecordStudioField: Identifiable, Equatable, Sendable {
    public let id: String
    public let key: String
    public var kind: RecordStudioFieldKind
    public let isRemovable: Bool

    public init(
        id: String,
        key: String,
        kind: RecordStudioFieldKind,
        isRemovable: Bool = true
    ) {
        self.id = id
        self.key = key
        self.kind = kind
        self.isRemovable = isRemovable
    }
}

// MARK: - Bidirectional JSON <-> Field Synchronization

public enum RecordStudioDocumentSync {
    private static let preferredFieldOrder: [String] = [
        "text",
        "displayName",
        "title",
        "name",
        "description",
        "createdAt",
        "updatedAt",
        "langs",
        "embed.images[0]"
    ]

    /// Pretty-prints valid JSON with sorted keys and unescaped slashes so diffs are deterministic.
    nonisolated public static func canonicalJSON(from jsonText: String) -> String? {
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []),
              JSONSerialization.isValidJSONObject(object),
              let prettyData = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let formatted = String(data: prettyData, encoding: .utf8) else {
            return nil
        }
        return formatted
    }

    /// Generates an ISO-8601 UTC timestamp with fractional seconds matching ATProto conventions.
    public static func currentISO8601Timestamp(now: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: now)
    }

    /// Provides starter JSON for new records using known collection templates.
    public static func defaultTemplateJSON(for collection: String, now: Date = Date()) -> String {
        let trimmed = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let object: [String: Any]
        switch trimmed {
        case "app.bsky.feed.post":
            object = [
                "$type": trimmed,
                "text": "",
                "createdAt": currentISO8601Timestamp(now: now),
                "langs": ["en"]
            ]
        case "app.bsky.actor.profile":
            object = [
                "$type": trimmed,
                "displayName": "",
                "description": ""
            ]
        case "":
            object = [:]
        default:
            object = [
                "$type": trimmed,
                "createdAt": currentISO8601Timestamp(now: now)
            ]
        }
        return serialize(object) ?? "{\n  \n}"
    }

    /// Extracts editable structured fields from a JSON record payload while preserving `$type`
    /// and any unknown nested objects in the underlying JSON.
    public static func extractFields(
        from jsonText: String,
        collection: String,
        blobFilenames: [String: String] = [:]
    ) -> [RecordStudioField] {
        guard let dict = parseRootObject(from: jsonText) else {
            return []
        }

        var fields: [RecordStudioField] = []
        var hasBlobSlot = false

        let keys = dict.keys
            .filter { $0 != "$type" }
            .sorted { lhs, rhs in
                let lhsRank = preferredFieldOrder.firstIndex(of: lhs) ?? Int.max
                let rhsRank = preferredFieldOrder.firstIndex(of: rhs) ?? Int.max
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.localizedStandardCompare(rhs) == .orderedAscending
            }

        for key in keys {
            guard let rawValue = dict[key] else { continue }

            // Detect Bluesky image embed structure (`embed.images[0].image`)
            if key == "embed",
               let embedDict = rawValue as? [String: Any],
               let embedType = embedDict["$type"] as? String,
               embedType == "app.bsky.embed.images",
               let images = embedDict["images"] as? [[String: Any]],
               let first = images.first,
               let imageDict = first["image"] as? [String: Any],
               let parsedBlob = RecordStudioBlobAttachment.parse(from: imageDict) {
                let withName = RecordStudioBlobAttachment(
                    cid: parsedBlob.cid,
                    mimeType: parsedBlob.mimeType,
                    size: parsedBlob.size,
                    filename: blobFilenames[parsedBlob.cid] ?? parsedBlob.filename
                )
                fields.append(
                    RecordStudioField(
                        id: "embed.images[0]",
                        key: "embed.images[0]",
                        kind: .blob(attachment: withName),
                        isRemovable: true
                    )
                )
                hasBlobSlot = true
                continue
            }

            // Detect direct top-level `$type: "blob"` object
            if let nestedDict = rawValue as? [String: Any],
               let parsedBlob = RecordStudioBlobAttachment.parse(from: nestedDict) {
                let withName = RecordStudioBlobAttachment(
                    cid: parsedBlob.cid,
                    mimeType: parsedBlob.mimeType,
                    size: parsedBlob.size,
                    filename: blobFilenames[parsedBlob.cid] ?? parsedBlob.filename
                )
                fields.append(
                    RecordStudioField(
                        id: key,
                        key: key,
                        kind: .blob(attachment: withName),
                        isRemovable: true
                    )
                )
                hasBlobSlot = true
                continue
            }

            if let stringVal = rawValue as? String {
                if isTimestampKey(key) || RecordTimestampProjection.parseDate(from: stringVal) != nil {
                    fields.append(
                        RecordStudioField(
                            id: key,
                            key: key,
                            kind: .timestamp(value: stringVal),
                            isRemovable: key != "createdAt"
                        )
                    )
                } else {
                    let isPostText = (key == "text" && collection == "app.bsky.feed.post")
                    let multiline = isPostText || key == "text" || key == "description" || stringVal.contains("\n") || stringVal.count > 72
                    fields.append(
                        RecordStudioField(
                            id: key,
                            key: key,
                            kind: .text(
                                value: stringVal,
                                isMultiline: multiline,
                                maxGraphemes: isPostText ? 300 : nil
                            ),
                            isRemovable: key != "text"
                        )
                    )
                }
            } else if let boolVal = asBoolean(rawValue) {
                fields.append(
                    RecordStudioField(
                        id: key,
                        key: key,
                        kind: .bool(value: boolVal),
                        isRemovable: true
                    )
                )
            } else if let numberVal = rawValue as? NSNumber {
                fields.append(
                    RecordStudioField(
                        id: key,
                        key: key,
                        kind: .number(value: numberVal.stringValue),
                        isRemovable: true
                    )
                )
            } else if let stringArray = rawValue as? [String] {
                let placeholder = key == "langs" ? "Add ISO-639 code…" : "Add item…"
                fields.append(
                    RecordStudioField(
                        id: key,
                        key: key,
                        kind: .stringArray(values: stringArray, placeholder: placeholder),
                        isRemovable: true
                    )
                )
            } else {
                let pretty = serializeFragment(rawValue) ?? String(describing: rawValue)
                fields.append(
                    RecordStudioField(
                        id: key,
                        key: key,
                        kind: .nestedJSON(prettyJSON: pretty),
                        isRemovable: false
                    )
                )
            }
        }

        // Always provide a direct drop target for blob attachment so users never need manual cursor placement.
        if !hasBlobSlot {
            let defaultBlobPath = collection == "app.bsky.feed.post" ? "embed.images[0]" : "blob"
            fields.append(
                RecordStudioField(
                    id: defaultBlobPath,
                    key: defaultBlobPath,
                    kind: .blob(attachment: nil),
                    isRemovable: false
                )
            )
        }

        return fields
    }

    /// Applies an edit from a single structured field back into the JSON string while preserving
    /// `$type` and all unknown/nested keys untouched.
    public static func applyingFieldUpdate(
        _ field: RecordStudioField,
        to jsonText: String,
        collection: String
    ) -> String {
        var root = parseRootObject(from: jsonText) ?? [:]
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        if root["$type"] == nil, !trimmedCollection.isEmpty {
            root["$type"] = trimmedCollection
        }

        switch field.kind {
        case .text(let value, _, _):
            root[field.key] = value
        case .timestamp(let value):
            root[field.key] = value
        case .stringArray(let values, _):
            root[field.key] = values
        case .bool(let value):
            root[field.key] = value
        case .number(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let intVal = Int(trimmed) {
                root[field.key] = intVal
            } else if let doubleVal = Double(trimmed) {
                root[field.key] = doubleVal
            } else {
                root[field.key] = trimmed
            }
        case .blob(let attachment):
            if let attachment {
                return insertingBlob(attachment, at: field.id, into: jsonText, collection: collection)
            } else {
                if field.id == "embed.images[0]" {
                    root.removeValue(forKey: "embed")
                } else {
                    root.removeValue(forKey: field.key)
                }
            }
        case .nestedJSON(let pretty):
            if let data = pretty.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                root[field.key] = parsed
            }
        }

        return serialize(root) ?? jsonText
    }

    /// Inserts or replaces a structured `$type: "blob"` object into `fieldPath` without requiring
    /// cursor placement in raw JSON text. Preserves all other fields and `$type` metadata.
    public static func insertingBlob(
        _ attachment: RecordStudioBlobAttachment,
        at fieldPath: String,
        into jsonText: String,
        collection: String
    ) -> String {
        var root = parseRootObject(from: jsonText) ?? [:]
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        if root["$type"] == nil, !trimmedCollection.isEmpty {
            root["$type"] = trimmedCollection
        }

        let blobObject = attachment.toJSONObject()

        if fieldPath == "embed.images[0]" {
            var embed = (root["embed"] as? [String: Any]) ?? [:]
            embed["$type"] = "app.bsky.embed.images"
            var images = (embed["images"] as? [[String: Any]]) ?? []
            if images.isEmpty {
                images.append([
                    "alt": attachment.displayName,
                    "image": blobObject
                ])
            } else {
                var first = images[0]
                if first["alt"] == nil {
                    first["alt"] = ""
                }
                first["image"] = blobObject
                images[0] = first
            }
            embed["images"] = images
            root["embed"] = embed
        } else {
            let targetKey = fieldPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "blob" : fieldPath
            root[targetKey] = blobObject
        }

        return serialize(root) ?? jsonText
    }

    /// Adds a new top-level field to the JSON object, preserving `$type` and existing fields.
    public static func addingField(
        key: String,
        kind: RecordStudioFieldKind,
        to jsonText: String,
        collection: String
    ) -> String {
        let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty, trimmedKey != "$type" else { return jsonText }
        let field = RecordStudioField(id: trimmedKey, key: trimmedKey, kind: kind, isRemovable: true)
        return applyingFieldUpdate(field, to: jsonText, collection: collection)
    }

    /// Removes a field from the JSON object, preserving `$type` and all remaining fields.
    public static func removingField(
        id: String,
        from jsonText: String
    ) -> String {
        guard var root = parseRootObject(from: jsonText) else { return jsonText }
        if id == "embed.images[0]" {
            root.removeValue(forKey: "embed")
        } else if id != "$type" {
            root.removeValue(forKey: id)
        }
        return serialize(root) ?? jsonText
    }

    /// Updates `$type` inside JSON when creating a new record and changing its collection NSID.
    public static func syncingTypeField(collection: String, in jsonText: String) -> String {
        let trimmed = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var root = parseRootObject(from: jsonText) else { return jsonText }
        root["$type"] = trimmed
        return serialize(root) ?? jsonText
    }

    // MARK: - Private JSON Helpers

    private static func isTimestampKey(_ key: String) -> Bool {
        key == "createdAt" || key == "updatedAt" || key == "indexedAt" || key.hasSuffix("At")
    }

    private static func asBoolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func parseRootObject(from jsonText: String) -> [String: Any]? {
        guard let data = jsonText.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = parsed as? [String: Any] else {
            return nil
        }
        return dict
    }

    private static func serialize(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(
                  withJSONObject: dict,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func serializeFragment(_ value: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(
                  withJSONObject: value,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Line-by-Line Revision Diff Engine

public struct RecordDiffLine: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case unchanged
        case removed
        case added
    }

    public let id: Int
    public let lineNumber: Int
    public let kind: Kind
    public let text: String

    public init(id: Int, lineNumber: Int, kind: Kind, text: String) {
        self.id = id
        self.lineNumber = lineNumber
        self.kind = kind
        self.text = text
    }
}

public struct RecordDiffResult: Equatable, Sendable {
    public let lines: [RecordDiffLine]
    public let addedCount: Int
    public let removedCount: Int

    public var hasChanges: Bool {
        addedCount > 0 || removedCount > 0
    }

    public init(lines: [RecordDiffLine], addedCount: Int, removedCount: Int) {
        self.lines = lines
        self.addedCount = addedCount
        self.removedCount = removedCount
    }
}

public enum RecordStudioDiffEngine {
    /// Builds an unchanged diff result directly without running collection diffing.
    nonisolated public static func unchangedDiff(for text: String) -> RecordDiffResult {
        let lines = splitLines(text).enumerated().map { index, line in
            RecordDiffLine(id: index, lineNumber: index + 1, kind: .unchanged, text: line)
        }
        return RecordDiffResult(lines: lines, addedCount: 0, removedCount: 0)
    }

    /// Canonicalizes `working` (when valid JSON) and computes the line-by-line diff against `base`.
    nonisolated public static func computeNormalizedDiff(base: String, working: String) -> RecordDiffResult {
        if base == working {
            return unchangedDiff(for: base)
        }
        let normalizedWorking = RecordStudioDocumentSync.canonicalJSON(from: working) ?? working
        if base == normalizedWorking {
            return unchangedDiff(for: base)
        }
        return diff(base: base, working: normalizedWorking)
    }

    /// Computes an ordered line-by-line diff between `base` (last saved revision) and `working` draft.
    nonisolated public static func diff(base: String, working: String) -> RecordDiffResult {
        let baseLines = splitLines(base)
        let workingLines = splitLines(working)
        let difference = workingLines.difference(from: baseLines)

        var removedIndices = Set<Int>()
        var addedIndices = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _):
                removedIndices.insert(offset)
            case .insert(let offset, _, _):
                addedIndices.insert(offset)
            }
        }

        var result: [RecordDiffLine] = []
        result.reserveCapacity(baseLines.count + addedIndices.count)

        var left = 0
        var right = 0
        var nextID = 0

        while left < baseLines.count || right < workingLines.count {
            if removedIndices.contains(left) {
                result.append(
                    RecordDiffLine(
                        id: nextID,
                        lineNumber: left + 1,
                        kind: .removed,
                        text: baseLines[left]
                    )
                )
                nextID += 1
                left += 1
            } else if addedIndices.contains(right) {
                result.append(
                    RecordDiffLine(
                        id: nextID,
                        lineNumber: right + 1,
                        kind: .added,
                        text: workingLines[right]
                    )
                )
                nextID += 1
                right += 1
            } else if left < baseLines.count && right < workingLines.count {
                result.append(
                    RecordDiffLine(
                        id: nextID,
                        lineNumber: right + 1,
                        kind: .unchanged,
                        text: workingLines[right]
                    )
                )
                nextID += 1
                left += 1
                right += 1
            } else {
                break
            }
        }

        return RecordDiffResult(
            lines: result,
            addedCount: addedIndices.count,
            removedCount: removedIndices.count
        )
    }

    nonisolated private static func splitLines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }
}

// MARK: - Pending Studio Transition

/// Represents an exit, record switch, or navigation action awaiting the user's
/// decision on unsaved edits in the active inline studio draft.
public struct RecordStudioPendingTransition {
    public let prompt: String
    public let confirmTitle: String
    public let action: @MainActor () -> Void

    public init(
        prompt: String,
        confirmTitle: String,
        action: @escaping @MainActor () -> Void
    ) {
        self.prompt = prompt
        self.confirmTitle = confirmTitle
        self.action = action
    }
}

// MARK: - Observable Studio Session

@MainActor
@Observable
public final class RecordStudioSession {
    public var mode: RecordStudioMode = .split
    public var collection: String
    public var rkey: String
    public let isEditing: Bool
    public private(set) var baseCID: String?
    public private(set) var recordURI: String?

    public private(set) var baseJSON: String
    public var workingJSON: String
    public private(set) var fields: [RecordStudioField]
    public private(set) var cachedDiff: RecordDiffResult
    public private(set) var isDiffPending = false
    public private(set) var diffComputationCount = 0
    public private(set) var validationError: String?
    public private(set) var pendingTransition: RecordStudioPendingTransition?
    public var isSubmitting: Bool = false
    public var isUploadingBlob: Bool = false
    public var conflictMessage: String?
    public var apiError: String?
    public let recoveryKey: String
    public private(set) var pendingRecoverySnapshot: StudioRecoveryDraftSnapshot?
    @ObservationIgnored public var saveHandler: (@MainActor () async -> Bool)?
    @ObservationIgnored private let recoveryStore: StudioDraftRecoveryStore?

    public var pendingCloseConfirmation: Bool {
        pendingTransition != nil
    }

    @ObservationIgnored private var blobFilenames: [String: String] = [:]
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var diffGeneration: UInt64 = 0
    @ObservationIgnored private var diffDebounceNanoseconds: UInt64

    public init(
        collection: String,
        rkey: String = "",
        isEditing: Bool,
        baseCID: String? = nil,
        recordURI: String? = nil,
        initialJSON: String? = nil,
        diffDebounceNanoseconds: UInt64 = 120_000_000,
        recoveryStore: StudioDraftRecoveryStore? = nil
    ) {
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedStore = recoveryStore ?? (
            DriveSharedContainer.isTestingOrFixtureEnvironment() ? nil : StudioDraftRecoveryStore.shared
        )
        let key: String
        if let recordURI, !recordURI.isEmpty {
            key = "record:\(recordURI)"
        } else if isEditing {
            key = "record:edit:\(trimmedCollection):\(rkey)"
        } else {
            key = "record:new:\(trimmedCollection)"
        }
        self.collection = trimmedCollection
        self.rkey = rkey
        self.isEditing = isEditing
        self.baseCID = baseCID
        self.recordURI = recordURI
        self.recoveryKey = key
        self.recoveryStore = resolvedStore
        self.diffDebounceNanoseconds = diffDebounceNanoseconds

        let startingRaw = initialJSON ?? RecordStudioDocumentSync.defaultTemplateJSON(for: trimmedCollection)
        let canonical = RecordStudioDocumentSync.canonicalJSON(from: startingRaw) ?? startingRaw
        self.baseJSON = canonical
        self.workingJSON = canonical
        self.fields = RecordStudioDocumentSync.extractFields(from: canonical, collection: trimmedCollection)
        self.cachedDiff = RecordStudioDiffEngine.unchangedDiff(for: canonical)
        if let snapshot = resolvedStore?.loadSnapshot(forKey: key),
           snapshot.kind == .recordStudio,
           snapshot.content != canonical {
            self.pendingRecoverySnapshot = snapshot
        }
        revalidate()
    }

    public static func forEditing(
        record: RecordRow,
        diffDebounceNanoseconds: UInt64 = 120_000_000,
        recoveryStore: StudioDraftRecoveryStore? = nil
    ) -> RecordStudioSession {
        RecordStudioSession(
            collection: record.collection,
            rkey: record.rkey,
            isEditing: true,
            baseCID: record.cid,
            recordURI: record.uri,
            initialJSON: record.json,
            diffDebounceNanoseconds: diffDebounceNanoseconds,
            recoveryStore: recoveryStore
        )
    }

    public static func forCreating(
        defaultCollection: String? = nil,
        diffDebounceNanoseconds: UInt64 = 120_000_000,
        recoveryStore: StudioDraftRecoveryStore? = nil
    ) -> RecordStudioSession {
        RecordStudioSession(
            collection: defaultCollection ?? "",
            rkey: "",
            isEditing: false,
            baseCID: nil,
            recordURI: nil,
            initialJSON: nil,
            diffDebounceNanoseconds: diffDebounceNanoseconds,
            recoveryStore: recoveryStore
        )
    }

    public var diff: RecordDiffResult {
        cachedDiff
    }

    public var isDirty: Bool {
        if workingJSON == baseJSON {
            return false
        }
        if isDiffPending {
            return true
        }
        return cachedDiff.hasChanges
    }

    public var canSave: Bool {
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSubmitting, !isUploadingBlob, !trimmedCollection.isEmpty, validationError == nil else {
            return false
        }
        return isEditing ? isDirty : true
    }

    public var displayTitle: String {
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRKey = rkey.trimmingCharacters(in: .whitespacesAndNewlines)
        if isEditing {
            if !trimmedCollection.isEmpty, !trimmedRKey.isEmpty {
                return "\(trimmedCollection)/\(trimmedRKey)"
            }
            if !trimmedRKey.isEmpty {
                return trimmedRKey
            }
            if !trimmedCollection.isEmpty {
                return trimmedCollection
            }
            return "Untitled Record"
        }
        if !trimmedCollection.isEmpty {
            return "New \(trimmedCollection) Record"
        }
        return "New Record"
    }

    public var shortBaseCID: String? {
        guard let baseCID, !baseCID.isEmpty else { return nil }
        if baseCID.count <= 16 { return baseCID }
        return "\(baseCID.prefix(10))…\(baseCID.suffix(4))"
    }

    public func updateCollection(_ newCollection: String) {
        guard !isEditing else { return }
        collection = newCollection
        let trimmed = newCollection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            workingJSON = RecordStudioDocumentSync.syncingTypeField(collection: trimmed, in: workingJSON)
            fields = RecordStudioDocumentSync.extractFields(
                from: workingJSON,
                collection: trimmed,
                blobFilenames: blobFilenames
            )
        }
        pendingTransition = nil
        revalidate()
        scheduleDiffRecompute()
    }

    public func updateField(_ updatedField: RecordStudioField) {
        workingJSON = RecordStudioDocumentSync.applyingFieldUpdate(
            updatedField,
            to: workingJSON,
            collection: collection
        )
        fields = RecordStudioDocumentSync.extractFields(
            from: workingJSON,
            collection: collection,
            blobFilenames: blobFilenames
        )
        pendingTransition = nil
        revalidate()
        scheduleDiffRecompute()
    }

    public func attachBlob(_ attachment: RecordStudioBlobAttachment, to fieldPath: String) {
        if let name = attachment.filename, !attachment.cid.isEmpty {
            blobFilenames[attachment.cid] = name
        }
        workingJSON = RecordStudioDocumentSync.insertingBlob(
            attachment,
            at: fieldPath,
            into: workingJSON,
            collection: collection
        )
        fields = RecordStudioDocumentSync.extractFields(
            from: workingJSON,
            collection: collection,
            blobFilenames: blobFilenames
        )
        pendingTransition = nil
        revalidate()
        scheduleDiffRecompute()
    }

    public func addField(key: String, kind: RecordStudioFieldKind) {
        workingJSON = RecordStudioDocumentSync.addingField(
            key: key,
            kind: kind,
            to: workingJSON,
            collection: collection
        )
        fields = RecordStudioDocumentSync.extractFields(
            from: workingJSON,
            collection: collection,
            blobFilenames: blobFilenames
        )
        pendingTransition = nil
        revalidate()
        scheduleDiffRecompute()
    }

    public func removeField(id: String) {
        workingJSON = RecordStudioDocumentSync.removingField(id: id, from: workingJSON)
        fields = RecordStudioDocumentSync.extractFields(
            from: workingJSON,
            collection: collection,
            blobFilenames: blobFilenames
        )
        pendingTransition = nil
        revalidate()
        scheduleDiffRecompute()
    }

    public func updateRawJSON(_ newJSON: String) {
        workingJSON = newJSON
        pendingTransition = nil
        revalidate()
        if validationError == nil {
            fields = RecordStudioDocumentSync.extractFields(
                from: newJSON,
                collection: collection,
                blobFilenames: blobFilenames
            )
        }
        scheduleDiffRecompute()
    }

    public func formatRawJSON() {
        if let formatted = RecordStudioDocumentSync.canonicalJSON(from: workingJSON) {
            workingJSON = formatted
            fields = RecordStudioDocumentSync.extractFields(
                from: formatted,
                collection: collection,
                blobFilenames: blobFilenames
            )
        }
        revalidate()
        scheduleDiffRecompute()
    }

    public func revertDraft() {
        workingJSON = baseJSON
        fields = RecordStudioDocumentSync.extractFields(
            from: baseJSON,
            collection: collection,
            blobFilenames: blobFilenames
        )
        conflictMessage = nil
        apiError = nil
        pendingTransition = nil
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
        revalidate()
        resetCleanDiff()
    }

    public func markSaved(cid: String?, uri: String? = nil, rkey: String? = nil) {
        let canonical = RecordStudioDocumentSync.canonicalJSON(from: workingJSON) ?? workingJSON
        baseJSON = canonical
        workingJSON = canonical
        if let cid, !cid.isEmpty {
            baseCID = cid
        }
        if let uri, !uri.isEmpty {
            recordURI = uri
        }
        if let rkey, !rkey.isEmpty {
            self.rkey = rkey
        }
        fields = RecordStudioDocumentSync.extractFields(
            from: canonical,
            collection: collection,
            blobFilenames: blobFilenames
        )
        conflictMessage = nil
        apiError = nil
        pendingTransition = nil
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
        revalidate()
        resetCleanDiff()
    }

    public func restoreRecoveredDraft() {
        guard let snapshot = pendingRecoverySnapshot else { return }
        pendingRecoverySnapshot = nil
        updateRawJSON(snapshot.content)
    }

    public func discardRecoveredDraft() {
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
    }

    public func clearRecoveryDraft() {
        recoveryStore?.removeSnapshot(forKey: recoveryKey)
    }

    private func scheduleRecoverySnapshotIfNeeded() {
        guard let recoveryStore else { return }
        if workingJSON == baseJSON {
            recoveryStore.removeSnapshot(forKey: recoveryKey)
            return
        }
        pendingRecoverySnapshot = nil
        recoveryStore.scheduleSave(StudioRecoveryDraftSnapshot(
            kind: .recordStudio,
            key: recoveryKey,
            title: displayTitle,
            content: workingJSON,
            baseFingerprint: StudioDraftRecoveryStore.contentFingerprint(baseJSON)
        ))
    }

    /// Cancels any pending debounced diff computation (for example when the studio view disappears).
    public func cancelPendingDiff() {
        diffGeneration &+= 1
        diffTask?.cancel()
        diffTask = nil
    }

    /// Synchronously resolves any pending debounced diff so transition guards have exact
    /// canonical `isDirty` state before deciding whether to prompt.
    public func flushPendingDiffIfNeeded() {
        guard isDiffPending else { return }
        diffGeneration &+= 1
        diffTask?.cancel()
        diffTask = nil
        cachedDiff = RecordStudioDiffEngine.computeNormalizedDiff(base: baseJSON, working: workingJSON)
        isDiffPending = false
        diffComputationCount += 1
    }

    /// Awaits off-main-thread resolution of any pending debounced diff before save submission.
    public func flushPendingDiff() async {
        guard isDiffPending else { return }
        diffGeneration &+= 1
        let expectedGeneration = diffGeneration
        diffTask?.cancel()
        diffTask = nil

        if workingJSON == baseJSON {
            cachedDiff = RecordStudioDiffEngine.unchangedDiff(for: baseJSON)
            isDiffPending = false
            return
        }

        let base = baseJSON
        let working = workingJSON
        let computed = await Self.computeDiffOffMainActor(base: base, working: working)
        guard !Task.isCancelled, diffGeneration == expectedGeneration, let computed else {
            return
        }
        cachedDiff = computed
        isDiffPending = false
        diffComputationCount += 1
    }

    private func resetCleanDiff() {
        diffGeneration &+= 1
        diffTask?.cancel()
        diffTask = nil
        cachedDiff = RecordStudioDiffEngine.unchangedDiff(for: baseJSON)
        isDiffPending = false
    }

    private func scheduleDiffRecompute() {
        diffGeneration &+= 1
        diffTask?.cancel()
        diffTask = nil

        if workingJSON == baseJSON {
            cachedDiff = RecordStudioDiffEngine.unchangedDiff(for: baseJSON)
            isDiffPending = false
            scheduleRecoverySnapshotIfNeeded()
            return
        }

        scheduleRecoverySnapshotIfNeeded()
        isDiffPending = true
        let expectedGeneration = diffGeneration
        let base = baseJSON
        let working = workingJSON
        let debounce = diffDebounceNanoseconds

        diffTask = Task { [weak self] in
            if debounce > 0 {
                do {
                    try await Task.sleep(nanoseconds: debounce)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let computed = await Self.computeDiffOffMainActor(base: base, working: working)
            guard !Task.isCancelled, let self, self.diffGeneration == expectedGeneration, let computed else {
                return
            }
            self.cachedDiff = computed
            self.isDiffPending = false
            self.diffComputationCount += 1
            self.diffTask = nil
        }
    }

    nonisolated private static func computeDiffOffMainActor(
        base: String,
        working: String
    ) async -> RecordDiffResult? {
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> RecordDiffResult? in
            guard !Task.isCancelled else { return nil }
            return RecordStudioDiffEngine.computeNormalizedDiff(base: base, working: working)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Routes any action that would close, reload, switch records, or navigate out of the
    /// inline studio through the unsaved-changes decision. When the draft is clean, executes
    /// `action` immediately; when dirty, preserves the draft and prompts inline confirmation.
    @discardableResult
    public func requestTransition(
        prompt: String = "You have unsaved changes in this record draft. Discard your edits and close?",
        confirmTitle: String = "Discard Changes",
        perform action: @escaping @MainActor () -> Void
    ) -> Bool {
        flushPendingDiffIfNeeded()
        if isDirty {
            pendingTransition = RecordStudioPendingTransition(
                prompt: prompt,
                confirmTitle: confirmTitle,
                action: action
            )
            return false
        } else {
            pendingTransition = nil
            action()
            return true
        }
    }

    /// Requests closing the studio. If unsaved edits exist, prompts an inline confirmation strip
    /// instead of discarding the draft immediately.
    public func requestClose(onClose: @escaping @MainActor () -> Void) {
        requestTransition(
            prompt: "You have unsaved changes in this record draft. Discard your edits and close?",
            confirmTitle: "Discard Changes",
            perform: onClose
        )
    }

    /// Requests reverting the working draft to the last saved revision. If unsaved edits exist,
    /// prompts an inline confirmation strip instead of discarding edits immediately.
    @discardableResult
    public func requestRevert() -> Bool {
        requestTransition(
            prompt: "Revert your unsaved changes in this record draft to the last saved version?",
            confirmTitle: "Revert Changes"
        ) { [weak self] in
            self?.revertDraft()
        }
    }

    /// Cancels a pending close/switch/navigation confirmation, preserving the current draft.
    public func cancelPendingTransition() {
        pendingTransition = nil
    }

    /// Confirms a pending close/switch/navigation confirmation, discarding unsaved edits and
    /// performing the deferred action.
    public func confirmPendingTransition() {
        guard let transition = pendingTransition else { return }
        pendingTransition = nil
        clearRecoveryDraft()
        transition.action()
    }

    public func revalidate() {
        let trimmedCollection = collection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCollection.isEmpty else {
            validationError = "Enter a collection NSID (for example, app.bsky.feed.post) before saving."
            return
        }

        let trimmedJSON = workingJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedJSON.isEmpty else {
            validationError = "Record JSON cannot be empty. Provide a JSON object enclosed in { }."
            return
        }

        guard let data = trimmedJSON.data(using: .utf8) else {
            validationError = "Record JSON must be valid UTF-8 text."
            return
        }

        do {
            let parsed = try JSONSerialization.jsonObject(with: data, options: [])
            guard let dict = parsed as? [String: Any] else {
                validationError = "Record payload must be a JSON object starting with '{' and ending with '}'."
                return
            }
            if let typeValue = dict["$type"] {
                guard let typeString = typeValue as? String else {
                    validationError = "The \"$type\" field must be a string matching \"\(trimmedCollection)\"."
                    return
                }
                if typeString != trimmedCollection {
                    validationError = "The \"$type\" field (\"\(typeString)\") must match collection \"\(trimmedCollection)\"."
                    return
                }
            }
            validationError = nil
        } catch {
            validationError = "Fix JSON syntax before saving: \(error.localizedDescription)"
        }
    }
}

// MARK: - Inline Inspector Reference Drill-Down Stack

public struct InspectorReferenceItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let uri: String
    public let locator: RecordLocator?

    public init(
        title: String,
        uri: String,
        locator: RecordLocator? = nil
    ) {
        self.id = "\(uri)|\(locator?.cid ?? "")"
        self.title = title
        self.uri = uri
        self.locator = locator
    }
}

public struct ParsedATURI: Equatable, Hashable, Sendable {
    public let authority: String
    public let collection: String
    public let rkey: String

    public var uriString: String {
        "at://\(authority)/\(collection)/\(rkey)"
    }

    /// Parses canonical AT-URIs of the form `at://<did-or-handle>/<collection>/<rkey>`.
    public static func parse(_ raw: String) -> ParsedATURI? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("at://") else { return nil }
        let remainder = trimmed.dropFirst("at://".count)
        let parts = remainder.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              !parts[2].isEmpty,
              parts[1].contains(".") else {
            return nil
        }
        return ParsedATURI(authority: parts[0], collection: parts[1], rkey: parts[2])
    }
}

@MainActor
@Observable
public final class InspectorReferenceStack {
    public let rootTitle: String
    public private(set) var items: [InspectorReferenceItem] = []

    public init(rootTitle: String) {
        self.rootTitle = rootTitle
    }

    public var current: InspectorReferenceItem? {
        items.last
    }

    public var isDrilledDown: Bool {
        !items.isEmpty
    }

    public var breadcrumbs: [String] {
        [rootTitle] + items.map(\.title)
    }

    public func push(_ item: InspectorReferenceItem) {
        if items.last?.id == item.id { return }
        items.append(item)
    }

    public func pop() {
        guard !items.isEmpty else { return }
        items.removeLast()
    }

    public func popTo(index: Int) {
        if index <= 0 {
            items.removeAll()
        } else if index < items.count {
            items.removeSubrange(index...)
        }
    }

    public func popToRoot() {
        items.removeAll()
    }
}
