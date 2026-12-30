import AppKit
import SwiftUI

public struct BrowserInspectorValue: Equatable, Sendable {
    public let access: AccessClassification?
    public let fields: [String: String]
    public let rawJSON: String

    public init(access: AccessClassification?, fields: [String: String], rawJSON: String) {
        self.access = access
        self.fields = fields
        self.rawJSON = rawJSON
    }
}

public enum BrowserInspectorProjection {
    public static func record(_ row: RecordRow, locator: RecordLocator) -> BrowserInspectorValue {
        let access: AccessClassification?
        switch row.origin {
        case .publicRepository(let did):
            access = .publicRepository(did: did)
        case .space(let space, let repoDID):
            access = .permissionedSpace(spaceURI: space.uriString(), writerDID: repoDID)
        case .unknown:
            access = nil
        }
        precondition(locator.uri == row.uri && locator.cid == row.cid)
        return .init(
            access: access,
            fields: [
                "URI": locator.uri,
                "CID": locator.cid,
                "Collection": locator.collection,
                "Record Key": locator.rkey,
                "Repository Scope": locator.scope.stableID
            ],
            rawJSON: row.json
        )
    }
}

public struct BrowserInspectorView: View {
    public let references: [ResourceReference]
    public let primaryRecord: RecordRow?
    public let referenceScanComplete: Bool
    public let onOpenBlob: ((String) -> Void)?
    public let onOpenATURI: ((String) -> Void)?

    @State private var copiedField: String?

    public init(
        references: [ResourceReference] = [],
        primaryRecord: RecordRow? = nil,
        referenceScanComplete: Bool = false,
        onOpenBlob: ((String) -> Void)? = nil,
        onOpenATURI: ((String) -> Void)? = nil
    ) {
        self.references = references
        self.primaryRecord = primaryRecord
        self.referenceScanComplete = referenceScanComplete
        self.onOpenBlob = onOpenBlob
        self.onOpenATURI = onOpenATURI
    }

    public init(
        reference: ResourceReference?,
        record: RecordRow? = nil,
        referenceScanComplete: Bool = false,
        onOpenBlob: ((String) -> Void)? = nil,
        onOpenATURI: ((String) -> Void)? = nil
    ) {
        self.references = reference.map { [$0] } ?? []
        self.primaryRecord = record
        self.referenceScanComplete = referenceScanComplete
        self.onOpenBlob = onOpenBlob
        self.onOpenATURI = onOpenATURI
    }

    public var body: some View {
        Group {
            if references.isEmpty {
                ContentUnavailableView(
                    "No Selection",
                    systemImage: "sidebar.right",
                    description: Text("Select an item to inspect its details.")
                )
            } else if references.count > 1 {
                inspectorMultiSelectionContent(count: references.count, references: references)
            } else if let reference = references.first {
                if case .record(let locator) = reference, let record = primaryRecord {
                    let value = BrowserInspectorProjection.record(record, locator: locator)
                    inspectorRecordContent(value: value, record: record, locator: locator)
                } else {
                    inspectorGeneralReference(reference)
                }
            }
        }
        .background(DriveTheme.workspaceCanvas)
        .onChange(of: references) { _, _ in
            copiedField = nil
        }
    }

    public static func commonAccessClassification(for references: [ResourceReference]) -> AccessClassification? {
        guard let first = references.first?.scope.accessClassification else { return nil }
        for ref in references.dropFirst() {
            if ref.scope.accessClassification != first {
                return nil
            }
        }
        return first
    }

    @ViewBuilder
    private func inspectorMultiSelectionContent(
        count: Int,
        references: [ResourceReference]
    ) -> some View {
        let recordCount = references.filter { if case .record = $0 { return true }; return false }.count
        let blobCount = references.filter { if case .blob = $0 { return true }; return false }.count
        let collectionCount = references.filter { if case .collection = $0 { return true }; return false }.count

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(count) Items Selected")
                        .font(.headline)
                        .monospacedDigit()
                    Text("Multiple selection")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                hairlineDivider

                inspectorSection("Breakdown") {
                    if recordCount > 0 {
                        tabularRow("Records", "\(recordCount)")
                    }
                    if blobCount > 0 {
                        tabularRow("Files", "\(blobCount)")
                    }
                    if collectionCount > 0 {
                        tabularRow("Collections", "\(collectionCount)")
                    }
                }

                hairlineDivider

                inspectorSection("Scope") {
                    if let commonAccess = Self.commonAccessClassification(for: references) {
                        switch commonAccess {
                        case .publicRepository(let did):
                            tabularRow("Source", "Public Repository")
                            copyableMonoRow("DID", did, fieldKey: "multi-did")
                        case .permissionedSpace(let spaceURI, let writerDID):
                            tabularRow("Source", "Permissioned Space")
                            copyableMonoRow("Space URI", spaceURI, fieldKey: "multi-space")
                            copyableMonoRow("Writer DID", writerDID, fieldKey: "multi-writer")
                        case .privateAppState(let provider, let accountDID):
                            tabularRow("Source", "Private App State")
                            tabularRow("Provider", provider)
                            copyableMonoRow("Account DID", accountDID, fieldKey: "multi-account")
                        case .localBackup(let backupID, _):
                            tabularRow("Source", "Local Backup")
                            copyableMonoRow("Backup ID", backupID.uuidString, fieldKey: "multi-backup")
                        }
                    } else {
                        tabularRow("Source", "Multiple Sources")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func inspectorRecordContent(
        value: BrowserInspectorValue,
        record: RecordRow,
        locator: RecordLocator
    ) -> some View {
        let timestamps = RecordTimestampProjection.fields(in: record)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(locator.rkey)
                            .font(.system(.headline, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(KnownCollectionNames.title(for: locator.collection) ?? locator.collection)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(locator.collection)
                    }

                    classificationBadge(for: locator.scope)

                    HStack(spacing: 6) {
                        quickCopyButton(
                            title: "Copy URI",
                            copiedTitle: "Copied",
                            symbol: "link",
                            fieldKey: "quick-uri"
                        ) {
                            copyValue(locator.uri, fieldKey: "quick-uri")
                        }
                        quickCopyButton(
                            title: "Copy CID",
                            copiedTitle: "Copied",
                            symbol: "doc.on.doc",
                            fieldKey: "quick-cid"
                        ) {
                            copyValue(locator.cid, fieldKey: "quick-cid")
                        }
                    }
                }

                if !timestamps.isEmpty {
                    hairlineDivider
                    inspectorSection("Timestamps") {
                        ForEach(timestamps, id: \.field) { field in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(field.field)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(field.date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                                    .font(.callout)
                                    .monospacedDigit()
                                    .multilineTextAlignment(.trailing)
                                    .help(field.sourceValue)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }

                hairlineDivider

                inspectorSection("Identity & Access") {
                    copyableMonoRow("AT URI", locator.uri, fieldKey: "uri", lines: 3)
                    copyableMonoRow("CID", locator.cid, fieldKey: "cid", lines: 3)
                    copyableMonoRow("Collection", locator.collection, fieldKey: "collection", lines: 2)
                    if case .publicRepository(let did, let pdsURL) = locator.scope {
                        tabularRow("Classification", "Public Repository")
                        copyableMonoRow("DID", did, fieldKey: "did", lines: 2)
                        copyableMonoRow("PDS", pdsURL.absoluteString, fieldKey: "pds", lines: 2)
                    } else if case .permissionedSpace(let spaceURI, let writerDID, _) = locator.scope {
                        tabularRow("Classification", "Permissioned Space")
                        copyableMonoRow("Space URI", spaceURI, fieldKey: "space-uri", lines: 2)
                        copyableMonoRow("Writer DID", writerDID, fieldKey: "writer-did", lines: 2)
                    } else if let access = value.access {
                        accessDetails(access)
                    }
                }

                hairlineDivider

                inspectorSection("Blob References") {
                    if record.blobRefs.isEmpty {
                        Text("No blob references")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(record.blobRefs, id: \.self) { cid in
                            blobReferenceRow(cid: cid)
                        }
                    }
                    Text(referenceScanComplete ? "Reference scan complete" : "Reference scan incomplete")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                hairlineDivider

                JSONTreeView(rawJSON: value.rawJSON, onOpenATURI: onOpenATURI)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func classificationBadge(for scope: RepositoryScope) -> some View {
        switch scope {
        case .publicRepository:
            Label("Public Repository", systemImage: "globe")
                .font(.caption2.weight(.medium))
                .foregroundStyle(DriveTheme.systemAccent)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(DriveTheme.selectionFill, in: Capsule())
        case .permissionedSpace:
            Label("Permissioned Space", systemImage: "lock.shield.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.indigo)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.indigo.opacity(0.14), in: Capsule())
        }
    }

    private func quickCopyButton(
        title: String,
        copiedTitle: String,
        symbol: String,
        fieldKey: String,
        action: @escaping () -> Void
    ) -> some View {
        let isCopied = copiedField == fieldKey
        return Button(action: action) {
            Label(isCopied ? copiedTitle : title, systemImage: isCopied ? "checkmark" : symbol)
                .foregroundStyle(isCopied ? DriveTheme.encryptedGreen : .primary)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(DriveTheme.hairlineDivider)
            .frame(height: 1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func blobReferenceRow(cid: String) -> some View {
        HStack(spacing: 6) {
            if let onOpenBlob {
                Button {
                    onOpenBlob(cid)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                        Text(cid)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.forward")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Inspect blob \(cid)")
                .accessibilityLabel("Inspect blob \(cid)")
            } else {
                Text(cid)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                copyValue(cid, fieldKey: "blob-\(cid)")
            } label: {
                Image(systemName: copiedField == "blob-\(cid)" ? "checkmark" : "doc.on.doc")
                    .font(.caption2)
                    .foregroundStyle(copiedField == "blob-\(cid)" ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Copy CID")
            .accessibilityLabel("Copy CID")
        }
        .contextMenu {
            if let onOpenBlob {
                Button("Inspect Blob") { onOpenBlob(cid) }
            }
            Button("Copy CID") { copyValue(cid, fieldKey: "blob-\(cid)") }
        }
    }

    @ViewBuilder
    private func accessDetails(_ access: AccessClassification) -> some View {
        switch access {
        case .publicRepository(let did):
            tabularRow("Classification", "Public Repository")
            copyableMonoRow("DID", did, fieldKey: "access-did", lines: 2)
        case .permissionedSpace(let spaceURI, let writerDID):
            tabularRow("Classification", "Permissioned Space")
            copyableMonoRow("Space URI", spaceURI, fieldKey: "access-space", lines: 2)
            copyableMonoRow("Writer DID", writerDID, fieldKey: "access-writer", lines: 2)
        case .privateAppState(let provider, let accountDID):
            tabularRow("Classification", "Private App State")
            tabularRow("Provider", provider)
            copyableMonoRow("Account DID", accountDID, fieldKey: "access-account", lines: 2)
        case .localBackup(let backupID, _):
            tabularRow("Classification", "Local Backup")
            copyableMonoRow("Backup ID", backupID.uuidString, fieldKey: "access-backup", lines: 2)
        }
    }

    @ViewBuilder
    private func inspectorGeneralReference(_ reference: ResourceReference) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                inspectorSection("Selection") {
                    copyableMonoRow("Stable ID", reference.stableID, fieldKey: "stable-id", lines: 3)
                    copyableMonoRow("Scope", reference.scope.stableID, fieldKey: "scope-id", lines: 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func inspectorSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tabularRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Text(value)
                .font(.callout)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    private func copyableMonoRow(
        _ label: String,
        _ value: String,
        fieldKey: String,
        lines: Int = 2
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    copyValue(value, fieldKey: fieldKey)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedField == fieldKey ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                        if copiedField == fieldKey {
                            Text("Copied")
                                .font(.caption2.weight(.medium))
                        }
                    }
                    .foregroundStyle(copiedField == fieldKey ? DriveTheme.encryptedGreen : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy \(label)")
                .accessibilityLabel("Copy \(label)")
            }
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .lineLimit(lines)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyValue(_ value: String, fieldKey: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedField = fieldKey
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if copiedField == fieldKey {
                copiedField = nil
            }
        }
    }
}
