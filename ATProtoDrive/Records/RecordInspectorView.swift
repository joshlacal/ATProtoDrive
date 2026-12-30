//
//  RecordInspectorView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Observation
import QuickLook
import SwiftUI
import Petrel
import UniformTypeIdentifiers

public struct RecordInspectorField: Identifiable, Equatable, Sendable {
    public let id: String
    public let key: String
    public let value: String
    public let depth: Int
    public let isSectionHeader: Bool
    public let isMonospacedValue: Bool

    public init(
        id: String,
        key: String,
        value: String,
        depth: Int = 0,
        isSectionHeader: Bool = false,
        isMonospacedValue: Bool = false
    ) {
        self.id = id
        self.key = key
        self.value = value
        self.depth = depth
        self.isSectionHeader = isSectionHeader
        self.isMonospacedValue = isMonospacedValue
    }
}

public enum RecordInspectorFieldParser {
    /// Parses a JSON record payload off `@MainActor`, respecting structured task cancellation.
    nonisolated public static func parseFieldsAsync(from jsonString: String) async -> [RecordInspectorField] {
        guard !Task.isCancelled else { return [] }
        let task = Task.detached(priority: .userInitiated) { () -> [RecordInspectorField] in
            guard !Task.isCancelled else { return [] }
            return parseFields(from: jsonString)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Parses a JSON record payload into ordered structured key-value rows for inspector display.
    /// Returns an empty array if the payload is not a valid JSON object.
    nonisolated public static func parseFields(from jsonString: String) -> [RecordInspectorField] {
        guard let data = jsonString.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = parsed as? [String: Any] else {
            return []
        }

        var fields: [RecordInspectorField] = []
        appendObject(dict, prefix: "", depth: 0, into: &fields)
        return fields
    }

    nonisolated private static func appendObject(
        _ dict: [String: Any],
        prefix: String,
        depth: Int,
        into fields: inout [RecordInspectorField]
    ) {
        let sortedKeys = dict.keys.sorted { lhs, rhs in
            if lhs == "$type" { return true }
            if rhs == "$type" { return false }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }

        for key in sortedKeys {
            guard let rawValue = dict[key] else { continue }
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            appendEntry(key: key, rawValue: rawValue, path: path, depth: depth, into: &fields)
        }
    }

    nonisolated private static func appendEntry(
        key: String,
        rawValue: Any,
        path: String,
        depth: Int,
        into fields: inout [RecordInspectorField]
    ) {
        if let nestedDict = rawValue as? [String: Any] {
            if nestedDict.isEmpty {
                fields.append(RecordInspectorField(
                    id: path,
                    key: key,
                    value: "{}",
                    depth: depth,
                    isMonospacedValue: true
                ))
            } else {
                fields.append(RecordInspectorField(
                    id: path,
                    key: key,
                    value: "\(nestedDict.count) \(nestedDict.count == 1 ? "field" : "fields")",
                    depth: depth,
                    isSectionHeader: true
                ))
                appendObject(nestedDict, prefix: path, depth: depth + 1, into: &fields)
            }
        } else if let array = rawValue as? [Any] {
            if array.isEmpty {
                fields.append(RecordInspectorField(
                    id: path,
                    key: key,
                    value: "[]",
                    depth: depth,
                    isMonospacedValue: true
                ))
            } else {
                fields.append(RecordInspectorField(
                    id: path,
                    key: key,
                    value: "\(array.count) \(array.count == 1 ? "item" : "items")",
                    depth: depth,
                    isSectionHeader: true
                ))
                for (index, element) in array.enumerated() {
                    appendEntry(
                        key: "[\(index)]",
                        rawValue: element,
                        path: "\(path)[\(index)]",
                        depth: depth + 1,
                        into: &fields
                    )
                }
            }
        } else {
            let formatted = formatScalar(rawValue)
            fields.append(RecordInspectorField(
                id: path,
                key: key,
                value: formatted.text,
                depth: depth,
                isMonospacedValue: formatted.isMonospaced
            ))
        }
    }

    nonisolated private static func formatScalar(_ value: Any) -> (text: String, isMonospaced: Bool) {
        if value is NSNull {
            return ("null", true)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return (number.boolValue ? "true" : "false", true)
            }
            return (number.stringValue, true)
        }
        if let string = value as? String {
            let isTechnical = string.hasPrefix("did:")
                || string.hasPrefix("at://")
                || string.hasPrefix("at:space/")
                || string.hasPrefix("https://")
                || string.hasPrefix("bafy")
            return (string, isTechnical)
        }
        return (String(describing: value), false)
    }
}

/// Tracks materialized temporary Quick Look preview files for `RecordInspectorView`
/// and deterministically removes them on dismissal, replacement, record change, or view teardown.
@MainActor
public final class RecordPreviewLifecycle {
    public private(set) var activePreviewURL: URL?
    private let removeItem: (URL) -> Void

    public init(removeItem: @escaping (URL) -> Void = { BlobPayloadService.cleanupPreviewFile(at: $0) }) {
        self.removeItem = removeItem
    }

    /// Replaces any previously tracked preview URL with `url`, deleting the previous file.
    public func activate(_ url: URL) {
        if let previous = activePreviewURL, previous != url {
            removeItem(previous)
        }
        activePreviewURL = url
    }

    /// Handles changes to SwiftUI's `.quickLookPreview($quickLookURL)` binding.
    public func handleQuickLookURLChange(_ newURL: URL?) {
        if newURL == nil {
            cleanup()
        } else if let previous = activePreviewURL, previous != newURL {
            removeItem(previous)
            activePreviewURL = newURL
        }
    }

    /// Deletes the tracked preview file (if any) and clears `activePreviewURL`.
    public func cleanup() {
        guard let url = activePreviewURL else { return }
        activePreviewURL = nil
        removeItem(url)
    }
}

/// Caches off-main-thread parsed `RecordInspectorField` rows keyed by record identity and payload,
/// skipping parsing when raw JSON or tree mode is active and dropping stale or cancelled results.
@MainActor
@Observable
public final class RecordInspectorFieldCache {
    public struct Key: Equatable, Sendable {
        public let recordID: RecordRow.ID
        public let json: String

        public init(recordID: RecordRow.ID, json: String) {
            self.recordID = recordID
            self.json = json
        }
    }

    public private(set) var fields: [RecordInspectorField] = []
    public private(set) var cachedKey: Key?
    public private(set) var isParsing = false
    public private(set) var parseCount = 0

    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}

    public func prepare(
        recordID: RecordRow.ID?,
        json: String?,
        showRawJSON: Bool,
        parse: @escaping @Sendable (String) async -> [RecordInspectorField] = {
            await RecordInspectorFieldParser.parseFieldsAsync(from: $0)
        }
    ) async {
        generation &+= 1
        let capturedGeneration = generation

        guard let recordID, let json else {
            fields = []
            cachedKey = nil
            isParsing = false
            return
        }

        guard !showRawJSON else {
            isParsing = false
            return
        }

        let targetKey = Key(recordID: recordID, json: json)
        if cachedKey == targetKey {
            isParsing = false
            return
        }

        isParsing = true
        let parsed = await parse(json)
        guard !Task.isCancelled, generation == capturedGeneration else {
            return
        }
        fields = parsed
        cachedKey = targetKey
        parseCount += 1
        isParsing = false
    }
}

public struct RecordInspectorView: View {
    private struct FieldParseTaskID: Equatable, Sendable {
        let recordID: RecordRow.ID?
        let json: String?
        let skipFields: Bool
    }

    @Environment(\.publicBlobPayloadService) private var environmentPayloadService
    let record: RecordRow?
    let commit: (rev: String, hash: String)?
    let space: SpaceItem?
    let repo: RepoEntry?
    let account: AccountStore.Account?
    let model: RecordListModel?
    private let injectedPayloadService: BlobPayloadService?

    private enum InspectorFormat: String, CaseIterable, Identifiable {
        case fields = "Fields"
        case tree = "Tree"
        case raw = "Raw"
        var id: Self { self }
    }

    @State private var format: InspectorFormat = .fields
    @State private var fieldCache = RecordInspectorFieldCache()
    @State private var copiedTarget: String?
    @State private var quickLookURL: URL?
    @State private var previewLifecycle = RecordPreviewLifecycle()
    @State private var isLoadingBlob = false
    @State private var activeBlobCID: String?
    @State private var blobError: String?

    private var activePayloadService: BlobPayloadService {
        injectedPayloadService ?? environmentPayloadService
    }

    private var fieldParseTaskID: FieldParseTaskID {
        FieldParseTaskID(
            recordID: record?.id,
            json: record?.json,
            skipFields: format != .fields
        )
    }

    public init(
        record: RecordRow?,
        commit: (rev: String, hash: String)? = nil,
        space: SpaceItem? = nil,
        repo: RepoEntry? = nil,
        account: AccountStore.Account? = nil,
        model: RecordListModel? = nil,
        payloadService: BlobPayloadService? = nil
    ) {
        self.record = record
        self.commit = commit
        self.space = space
        self.repo = repo
        self.account = account
        self.model = model
        self.injectedPayloadService = payloadService
    }

    public var body: some View {
        Group {
            if let record = record {
                VStack(alignment: .leading, spacing: 0) {
                // Header with copyable CID and URI
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.rkey)
                            .font(.system(.headline, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(record.collection)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if space != nil {
                            Label("Permissioned Space", systemImage: "lock.shield.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                    }

                    copyableMetadataRow(
                        label: "CID",
                        value: record.cid,
                        copyID: "cid",
                        helpText: "Copy CID"
                    ) {
                        RecordCopyAction.copyRecordCID(record)
                    }
                    .contextMenu {
                        ContextMenuEntriesView(items: RecordMenuDescriptors.recordInspectorCIDMenu(for: record))
                    }

                    copyableMetadataRow(
                        label: "URI",
                        value: record.uri,
                        copyID: "uri",
                        helpText: "Copy AT URI"
                    ) {
                        RecordCopyAction.copyRecordURI(record)
                    }
                    .contextMenu {
                        ContextMenuEntriesView(items: RecordMenuDescriptors.recordInspectorURIMenu(for: record))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)

                Divider()

                // Blob refs section if present
                if !record.blobEntries.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Blobs (\(record.blobEntries.count))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if isLoadingBlob {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)

                        ForEach(Array(record.blobEntries.enumerated()), id: \.element.id) { index, entry in
                            let isDownloadOnly = BlobPayloadService.isKnownDownloadOnlyFormat(mimeType: entry.mimeType)
                            HStack(spacing: 8) {
                                Image(systemName: "doc.zipper")
                                    .foregroundStyle(.secondary)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.cid)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if let mime = entry.mimeType {
                                        HStack(spacing: 4) {
                                            Text(mime)
                                                .font(.system(.caption2, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                            if isDownloadOnly {
                                                Text("· Download only")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }

                                Spacer()

                                Button {
                                    quickLookBlob(entry)
                                } label: {
                                    Image(systemName: "eye")
                                }
                                .buttonStyle(.borderless)
                                .help(isDownloadOnly ? "Download this file to view it" : "Quick Look")
                                .accessibilityLabel("Quick Look blob")
                                .disabled(isLoadingBlob || account == nil || isDownloadOnly)

                                Button {
                                    downloadBlob(entry)
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Download…")
                                .accessibilityLabel("Download blob")
                                .disabled(isLoadingBlob || account == nil)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .background(activeBlobCID == entry.cid ? Color.accentColor.opacity(0.1) : Color.clear)
                            .contextMenu {
                                ContextMenuEntriesView(
                                    items: RecordMenuDescriptors.blobRefMenu(
                                        for: entry,
                                        hasAccount: account != nil,
                                        onDownload: {
                                            downloadBlob(entry)
                                        },
                                        onQuickLook: {
                                            quickLookBlob(entry)
                                        }
                                    )
                                )
                            }

                            if index < record.blobEntries.count - 1 {
                                Divider()
                                    .padding(.leading, 16)
                            }
                        }
                    }

                    Divider()
                }

                // Fields / Tree / Raw JSON mode bar
                HStack(spacing: 8) {
                    Picker("Inspector Format", selection: $format) {
                        ForEach(InspectorFormat.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 196)

                    Spacer()

                    Button {
                        RecordCopyAction.copyRecordJSON(record)
                        flashCopied("json")
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: copiedTarget == "json" ? "checkmark" : "doc.on.doc")
                                .font(.caption)
                            if copiedTarget == "json" {
                                Text("Copied")
                                    .font(.caption2.weight(.medium))
                            }
                        }
                        .foregroundStyle(copiedTarget == "json" ? DriveTheme.encryptedGreen : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy JSON")
                    .accessibilityLabel(copiedTarget == "json" ? "Copied JSON" : "Copy JSON")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Rectangle()
                    .fill(DriveTheme.hairlineDivider)
                    .frame(height: 1)
                    .accessibilityHidden(true)

                // Structured Fields, JSON Tree, or Raw JSON View
                ScrollView {
                    switch format {
                    case .tree:
                        JSONTreeView(rawJSON: record.json)
                            .padding(16)
                    case .raw:
                        Text(record.json)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    case .fields:
                        let expectedKey = RecordInspectorFieldCache.Key(recordID: record.id, json: record.json)
                        if fieldCache.cachedKey != expectedKey {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Parsing fields…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        } else if fieldCache.fields.isEmpty {
                            Text(record.json)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            let structuredFields = fieldCache.fields
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(structuredFields.enumerated()), id: \.element.id) { index, field in
                                    structuredFieldRow(field)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 7)

                                    if index < structuredFields.count - 1 {
                                        Rectangle()
                                            .fill(DriveTheme.hairlineDivider)
                                            .frame(height: 1)
                                            .padding(.leading, 16 + CGFloat(field.depth) * 12)
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                        }
                    }
                }
                .contextMenu {
                    ContextMenuEntriesView(items: RecordMenuDescriptors.recordInspectorJSONMenu(for: record))
                }

                // Commit Footer
                if let commit = commit {
                    Divider()
                    HStack(spacing: 12) {
                        Label(commit.rev, systemImage: "clock.arrow.circlepath")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()

                        Label(commit.hash, systemImage: "number")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            .background(DriveTheme.workspaceCanvas)
            .quickLookPreview($quickLookURL)
            .onChange(of: quickLookURL) { _, newValue in
                previewLifecycle.handleQuickLookURLChange(newValue)
            }
            .onChange(of: record.id) { _, _ in
                quickLookURL = nil
                previewLifecycle.cleanup()
            }
            .onDisappear {
                quickLookURL = nil
                previewLifecycle.cleanup()
            }
            .alert("Blob Action Error", isPresented: Binding(
                get: { blobError != nil },
                set: { if !$0 { blobError = nil } }
            )) {
                Button("OK", role: .cancel) { blobError = nil }
            } message: {
                if let blobError {
                    Text(blobError)
                }
            }
        } else {
            ContentUnavailableView(
                "No Record Selected",
                systemImage: "doc.text",
                description: Text("Select a record to inspect its fields, blobs, and metadata.")
            )
            .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            .background(DriveTheme.workspaceCanvas)
        }
        }
        .task(id: fieldParseTaskID) {
            await fieldCache.prepare(
                recordID: fieldParseTaskID.recordID,
                json: fieldParseTaskID.json,
                showRawJSON: fieldParseTaskID.skipFields
            )
        }
    }

    private func copyableMetadataRow(
        label: String,
        value: String,
        copyID: String,
        helpText: String,
        onCopy: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .leading)

            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Spacer(minLength: 4)

            Button {
                onCopy()
                flashCopied(copyID)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: copiedTarget == copyID ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                    if copiedTarget == copyID {
                        Text("Copied")
                            .font(.caption2.weight(.medium))
                    }
                }
                .foregroundStyle(copiedTarget == copyID ? DriveTheme.encryptedGreen : .secondary)
            }
            .buttonStyle(.borderless)
            .help(helpText)
            .accessibilityLabel(copiedTarget == copyID ? "Copied \(label)" : helpText)
        }
    }

    private func structuredFieldRow(_ field: RecordInspectorField) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(field.key)
                    .font(.system(.caption, design: .monospaced).weight(field.isSectionHeader ? .semibold : .medium))
                    .foregroundStyle(field.isSectionHeader ? .primary : .secondary)

                if field.isSectionHeader {
                    Spacer()
                    Text(field.value)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }

            if !field.isSectionHeader {
                Text(field.value)
                    .font(field.isMonospacedValue ? .system(.caption, design: .monospaced) : .callout)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.leading, CGFloat(field.depth) * 12)
    }

    private func flashCopied(_ target: String) {
        copiedTarget = target
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedTarget == target {
                copiedTarget = nil
            }
        }
    }

    private func downloadBlob(_ entry: BlobRefEntry) {
        guard let space = space, let repo = repo, let account = account else { return }
        let suggestedFilename = BlobFileHelper.suggestedFilename(cid: entry.cid, mimeType: entry.mimeType)
        let modelToUse = model ?? RecordListModel()
        let service = activePayloadService

        Task {
            guard let targetURL = await BlobSavePanelHelper.presentSavePanel(
                suggestedFilename: suggestedFilename,
                mimeType: entry.mimeType
            ) else {
                return
            }

            activeBlobCID = entry.cid
            isLoadingBlob = true
            defer {
                isLoadingBlob = false
                activeBlobCID = nil
            }
            do {
                let result = try await modelToUse.getBlobWithMetadata(
                    space: space,
                    repo: repo,
                    cid: entry.cid,
                    account: account
                )
                try await service.writeQuarantinedDownload(result.data, to: targetURL)
            } catch {
                blobError = error.localizedDescription
            }
        }
    }

    private func quickLookBlob(_ entry: BlobRefEntry) {
        guard let space = space, let repo = repo, let account = account else { return }
        if let normalizedMIME = BlobPayloadService.normalizedMIMEType(entry.mimeType),
           !BlobPayloadService.isSafePreviewFormat(mimeType: normalizedMIME) {
            blobError = BlobPayloadError.activeFormatDownloadOnly(mimeType: normalizedMIME).localizedDescription
            return
        }
        let modelToUse = model ?? RecordListModel()
        let service = activePayloadService
        let expectedRecordID = record?.id
        activeBlobCID = entry.cid
        isLoadingBlob = true
        Task {
            defer {
                isLoadingBlob = false
                activeBlobCID = nil
            }
            do {
                let blobResult = try await modelToUse.getBlobWithMetadata(
                    space: space,
                    repo: repo,
                    cid: entry.cid,
                    account: account
                )
                let locator = BlobLocator(
                    scope: .permissionedSpace(
                        spaceURI: space.ref.uriString(),
                        writerDID: repo.did,
                        accountDID: account.id
                    ),
                    cid: entry.cid
                )
                let preview = try await service.materializeVerifiedPreview(
                    for: locator,
                    data: blobResult.data,
                    declaredMIMEType: entry.mimeType,
                    verifiedContentType: blobResult.contentType,
                    requireVerifiedContentType: repo.did != account.id
                )
                await MainActor.run {
                    guard !Task.isCancelled, record?.id == expectedRecordID else {
                        BlobPayloadService.cleanupPreviewFile(at: preview.fileURL)
                        return
                    }
                    previewLifecycle.activate(preview.fileURL)
                    quickLookURL = preview.fileURL
                }
            } catch {
                blobError = error.localizedDescription
            }
        }
    }
}
