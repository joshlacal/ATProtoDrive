//
//  RecordInspectorView.swift
//  ATProtoDrive
//

import AppKit
import Foundation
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

public struct RecordInspectorView: View {
    let record: RecordRow?
    let commit: (rev: String, hash: String)?
    let space: SpaceItem?
    let repo: RepoEntry?
    let account: AccountStore.Account?
    let model: RecordListModel?

    @State private var showRawJSON = false
    @State private var copiedTarget: String?
    @State private var quickLookURL: URL?
    @State private var isLoadingBlob = false
    @State private var activeBlobCID: String?
    @State private var blobError: String?

    public init(
        record: RecordRow?,
        commit: (rev: String, hash: String)? = nil,
        space: SpaceItem? = nil,
        repo: RepoEntry? = nil,
        account: AccountStore.Account? = nil,
        model: RecordListModel? = nil
    ) {
        self.record = record
        self.commit = commit
        self.space = space
        self.repo = repo
        self.account = account
        self.model = model
    }

    public var body: some View {
        if let record = record {
            let structuredFields = RecordInspectorFieldParser.parseFields(from: record.json)

            VStack(alignment: .leading, spacing: 0) {
                // Header with copyable CID and URI
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.rkey)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(record.collection)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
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
                            HStack(spacing: 8) {
                                Image(systemName: "doc.zipper")
                                    .foregroundStyle(.secondary)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.cid)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if let mime = entry.mimeType {
                                        Text(mime)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                }

                                Spacer()

                                Button {
                                    quickLookBlob(entry)
                                } label: {
                                    Image(systemName: "eye")
                                }
                                .buttonStyle(.borderless)
                                .help("Quick Look")
                                .disabled(isLoadingBlob || account == nil)

                                Button {
                                    downloadBlob(entry)
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                }
                                .buttonStyle(.borderless)
                                .help("Download…")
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

                // Fields / Raw JSON mode bar
                HStack(spacing: 8) {
                    Picker("Inspector Format", selection: $showRawJSON) {
                        Text("Fields").tag(false)
                        Text("Raw JSON").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(maxWidth: 164)

                    Spacer()

                    Button {
                        RecordCopyAction.copyRecordJSON(record)
                        flashCopied("json")
                    } label: {
                        Image(systemName: copiedTarget == "json" ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copiedTarget == "json" ? .green : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help("Copy JSON")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Divider()

                // Structured Fields or Raw JSON View
                ScrollView {
                    if showRawJSON || structuredFields.isEmpty {
                        Text(record.json)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(structuredFields.enumerated()), id: \.element.id) { index, field in
                                structuredFieldRow(field)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 7)

                                if index < structuredFields.count - 1 {
                                    Divider()
                                        .padding(.leading, 16 + CGFloat(field.depth) * 12)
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
            .background(Color(NSColor.windowBackgroundColor))
            .quickLookPreview($quickLookURL)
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
            .background(Color(NSColor.windowBackgroundColor))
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
                Image(systemName: copiedTarget == copyID ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedTarget == copyID ? .green : .secondary)
            }
            .buttonStyle(.borderless)
            .help(helpText)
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
        let savePanel = NSSavePanel()
        savePanel.title = "Save Blob"
        savePanel.nameFieldStringValue = BlobFileHelper.suggestedFilename(cid: entry.cid, mimeType: entry.mimeType)
        if let ext = BlobFileHelper.fileExtension(forMimeType: entry.mimeType),
           let utType = UTType(filenameExtension: ext) {
            savePanel.allowedContentTypes = [utType]
        }
        savePanel.canCreateDirectories = true

        if savePanel.runModal() == .OK, let targetURL = savePanel.url {
            let modelToUse = model ?? RecordListModel()
            activeBlobCID = entry.cid
            isLoadingBlob = true
            Task {
                defer {
                    isLoadingBlob = false
                    activeBlobCID = nil
                }
                do {
                    let data = try await modelToUse.getBlob(
                        space: space,
                        repo: repo,
                        cid: entry.cid,
                        account: account
                    )
                    try BlobFileHelper.saveBlobData(data, to: targetURL)
                } catch {
                    blobError = error.localizedDescription
                }
            }
        }
    }

    private func quickLookBlob(_ entry: BlobRefEntry) {
        guard let space = space, let repo = repo, let account = account else { return }
        let modelToUse = model ?? RecordListModel()
        activeBlobCID = entry.cid
        isLoadingBlob = true
        Task {
            defer {
                isLoadingBlob = false
                activeBlobCID = nil
            }
            do {
                let data = try await modelToUse.getBlob(
                    space: space,
                    repo: repo,
                    cid: entry.cid,
                    account: account
                )
                let tempURL = try BlobFileHelper.writeTempFile(
                    cid: entry.cid,
                    mimeType: entry.mimeType,
                    data: data
                )
                await MainActor.run {
                    quickLookURL = tempURL
                }
            } catch {
                blobError = error.localizedDescription
            }
        }
    }
}
