//
//  RecordDocumentStudio.swift
//  ATProtoDrive
//

import Foundation
import Petrel
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

// MARK: - Studio Save Backend & Result

public struct RecordStudioSaveResult: Equatable, Sendable {
    public let uri: String?
    public let cid: String?
    public let collection: String
    public let rkey: String?

    public init(uri: String?, cid: String?, collection: String, rkey: String?) {
        self.uri = uri
        self.cid = cid
        self.collection = collection
        self.rkey = rkey
    }
}

public enum RecordStudioBackend {
    case publicRepository(
        repository: ResolvedRepository,
        account: AccountStore.Account,
        mutationService: PublicRecordMutationService,
        onRefreshRequested: (@MainActor () async -> Void)?
    )
    case permissionedSpace(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account,
        model: RecordListModel
    )

    public var account: AccountStore.Account {
        switch self {
        case .publicRepository(_, let account, _, _):
            return account
        case .permissionedSpace(_, _, let account, _):
            return account
        }
    }

    public var isPublicRepository: Bool {
        if case .publicRepository = self { return true }
        return false
    }
}

// MARK: - Inline Record Document Studio

public struct RecordDocumentStudio: View {
    @Bindable public var session: RecordStudioSession
    public let backend: RecordStudioBackend
    public let backTitle: String
    public var onSaved: (@MainActor (RecordStudioSaveResult) async -> Void)?
    public var onClose: @MainActor @Sendable () -> Void

    @State private var showingBlobImporter = false
    @State private var activeBlobFieldPath: String = "blob"
    @State private var isDropTargetedByField: [String: Bool] = [:]
    @State private var newTagInputs: [String: String] = [:]
    @State private var showingAddFieldRow = false
    @State private var newFieldKey = ""
    @State private var newFieldType: NewFieldType = .text
    @State private var isRefreshingAfterConflict = false
    @State private var copiedTarget: String?
    @FocusState private var isNewFieldKeyFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    private enum NewFieldType: String, CaseIterable, Identifiable {
        case text = "Text"
        case timestamp = "Timestamp"
        case bool = "Boolean"
        case number = "Number"
        var id: Self { self }
    }

    public init(
        session: RecordStudioSession,
        backend: RecordStudioBackend,
        backTitle: String,
        onSaved: (@MainActor (RecordStudioSaveResult) async -> Void)? = nil,
        onClose: @escaping @MainActor @Sendable () -> Void
    ) {
        self.session = session
        self.backend = backend
        self.backTitle = backTitle
        self.onSaved = onSaved
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            studioToolbar
            Divider()

            if session.pendingCloseConfirmation {
                unsavedChangesStrip
                Divider()
            }

            if let recovered = session.pendingRecoverySnapshot {
                recoveryDraftBanner(recovered)
                Divider()
            }

            if let conflict = session.conflictMessage {
                conflictBanner(message: conflict)
                Divider()
            } else if let apiError = session.apiError {
                inlineErrorStrip(message: apiError, isDismissible: true) {
                    session.apiError = nil
                }
                Divider()
            } else if let validationError = session.validationError {
                inlineErrorStrip(message: validationError, isDismissible: false, onDismiss: nil)
                Divider()
            }

            if !session.isEditing {
                createIdentityStrip
                Divider()
            }

            mainWorkspace
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(DriveTheme.workspaceCanvas)
        .onExitCommand {
            if showingAddFieldRow {
                showingAddFieldRow = false
                newFieldKey = ""
            } else {
                session.requestClose(onClose: onClose)
            }
        }
        .onAppear {
            session.saveHandler = {
                await commitRecord()
            }
        }
        .onDisappear {
            session.saveHandler = nil
            session.cancelPendingDiff()
        }
        .fileImporter(
            isPresented: $showingBlobImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let targetPath = activeBlobFieldPath
                Task {
                    await uploadAndBindBlob(from: url, to: targetPath)
                }
            case .failure(let error):
                session.apiError = "File selection failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Two-Row Studio Toolbar

    private var studioToolbar: some View {
        VStack(spacing: 8) {
            // Row 1: Back button, record key, collection NSID, trailing AT-URI
            HStack(spacing: 10) {
                Button {
                    session.requestClose(onClose: onClose)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.left")
                            .font(.caption.weight(.semibold))
                        Text(backTitle)
                            .font(.callout.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Back to \(backTitle) (Esc)")

                Text("/")
                    .foregroundStyle(.tertiary)
                    .font(.callout)

                if session.isEditing {
                    Text(session.rkey)
                        .font(.system(.callout, design: .monospaced))
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    Text(session.collection)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .strokeBorder(Color.secondary.opacity(0.22), lineWidth: 1)
                        )
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("New Record")
                        .font(.headline)
                    if !session.collection.isEmpty {
                        Text(session.collection)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                if session.isDirty {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(DriveTheme.conflictAmber)
                            .frame(width: 6, height: 6)
                        Text("Edited")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(DriveTheme.conflictAmber)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(DriveTheme.conflictAmber.opacity(0.12), in: Capsule())
                }

                Spacer(minLength: 12)

                if let uri = session.recordURI, !uri.isEmpty {
                    HStack(spacing: 5) {
                        Text(uri)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(uri)
                        Button {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(uri, forType: .string)
                            flashCopied("uri")
                            #endif
                        } label: {
                            Image(systemName: copiedTarget == "uri" ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copiedTarget == "uri" ? DriveTheme.encryptedGreen : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(copiedTarget == "uri" ? "Copied AT URI" : "Copy AT URI")
                        .accessibilityLabel(copiedTarget == "uri" ? "Copied AT URI" : "Copy AT URI")
                    }
                } else if backend.isPublicRepository {
                    Text("Public Repository")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            // Row 2: Segmented mode picker (Fields | Split | Raw) & Revert / Save Record actions
            HStack(spacing: 10) {
                Picker("Studio Mode", selection: $session.mode) {
                    ForEach(RecordStudioMode.allCases) { studioMode in
                        Text(studioMode.rawValue).tag(studioMode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
                .accessibilityLabel("Record Studio View Mode")

                if session.isUploadingBlob {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Uploading blob…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer(minLength: 0)

                if session.isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                }

                Button("Revert") {
                    session.revertDraft()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!session.isDirty || session.isSubmitting)
                .help("Revert working draft to last saved revision")

                Button(session.isEditing ? "Save Record" : "Create Record") {
                    Task {
                        _ = await commitRecord()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!session.canSave)
                .keyboardShortcut("s", modifiers: .command)
                .help("Save record changes (⌘S)")
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 12)
        .background(DriveTheme.workspaceCanvas)
    }

    // MARK: - New Record Identity Fields (Locked When Editing)

    private var createIdentityStrip: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Collection (NSID)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField(
                    "e.g. app.bsky.feed.post",
                    text: Binding(
                        get: { session.collection },
                        set: { session.updateCollection($0) }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(.callout, design: .monospaced))
                .autocorrectionDisabled()
                .disabled(session.isSubmitting)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Record Key (Optional)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextField("Auto-generated TID if empty", text: $session.rkey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.callout, design: .monospaced))
                    .autocorrectionDisabled()
                    .disabled(session.isSubmitting)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.quaternary.opacity(0.2))
    }

    // MARK: - Inline Confirmation & Error Strips

    private var unsavedChangesStrip: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
            Text(
                session.pendingTransition?.prompt
                    ?? "You have unsaved changes in this record draft. Discard your edits and close?"
            )
            .font(.callout)
            .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Button("Keep Editing") {
                session.cancelPendingTransition()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button(
                session.pendingTransition?.confirmTitle ?? "Discard Changes",
                role: .destructive
            ) {
                session.confirmPendingTransition()
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.12))
    }

    private func inlineErrorStrip(
        message: String,
        isDismissible: Bool,
        onDismiss: (() -> Void)?
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isDismissible, let onDismiss {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss Error")
                .accessibilityLabel("Dismiss Error")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.1))
    }

    private func conflictBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            VStack(alignment: .leading, spacing: 2) {
                Text("Conflict Detected — Record Changed Remotely")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.red)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 8)
            if case .publicRepository(_, _, _, let onRefreshRequested) = backend,
               let onRefreshRequested {
                if isRefreshingAfterConflict {
                    ProgressView()
                        .controlSize(.small)
                }
                Button("Refresh & Close") {
                    Task {
                        isRefreshingAfterConflict = true
                        await onRefreshRequested()
                        isRefreshingAfterConflict = false
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isRefreshingAfterConflict)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.1))
    }

    // MARK: - Main Workspace (Fields / Split / Raw)

    @ViewBuilder
    private var mainWorkspace: some View {
        switch session.mode {
        case .fields:
            structuredFieldsPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .split:
            HStack(spacing: 0) {
                structuredFieldsPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle()
                    .fill(.separator)
                    .frame(width: 1)
                    .accessibilityHidden(true)
                revisionDiffPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .raw:
            rawJSONPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Structured Fields Column

    private var structuredFieldsPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if session.fields.isEmpty && session.validationError != nil {
                    ContentUnavailableView(
                        "Invalid JSON",
                        systemImage: "curlybraces",
                        description: Text("Switch to Raw mode to fix JSON syntax errors before editing structured fields.")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    ForEach(session.fields) { field in
                        fieldEditorRow(field)
                    }

                    addFieldControl
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(DriveTheme.workspaceCanvas)
    }

    @ViewBuilder
    private func fieldEditorRow(_ field: RecordStudioField) -> some View {
        switch field.kind {
        case .text(let value, let isMultiline, let maxGraphemes):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(field.key)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    if let maxGraphemes {
                        Text("\(value.count) / \(maxGraphemes)")
                            .font(.system(.caption2, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(value.count > maxGraphemes ? Color.red : Color.secondary)
                    }
                    if field.isRemovable {
                        removeFieldButton(field.id)
                    }
                }

                if isMultiline {
                    TextEditor(
                        text: Binding(
                            get: { value },
                            set: { newValue in
                                var updated = field
                                updated.kind = .text(value: newValue, isMultiline: isMultiline, maxGraphemes: maxGraphemes)
                                session.updateField(updated)
                            }
                        )
                    )
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 104)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 1)
                    )
                    .disabled(session.isSubmitting)
                } else {
                    TextField(
                        field.key,
                        text: Binding(
                            get: { value },
                            set: { newValue in
                                var updated = field
                                updated.kind = .text(value: newValue, isMultiline: false, maxGraphemes: maxGraphemes)
                                session.updateField(updated)
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.body)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 1)
                    )
                    .disabled(session.isSubmitting)
                }
            }

        case .timestamp(let value):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(field.key)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    if field.isRemovable {
                        removeFieldButton(field.id)
                    }
                }
                HStack(spacing: 8) {
                    TextField(
                        "ISO-8601 timestamp",
                        text: Binding(
                            get: { value },
                            set: { newValue in
                                var updated = field
                                updated.kind = .timestamp(value: newValue)
                                session.updateField(updated)
                            }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced))
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 1)
                    )
                    .disabled(session.isSubmitting)

                    Button("Now") {
                        var updated = field
                        updated.kind = .timestamp(value: RecordStudioDocumentSync.currentISO8601Timestamp())
                        session.updateField(updated)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(session.isSubmitting)
                }
            }

        case .stringArray(let values, let placeholder):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(field.key)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                    Spacer()
                    if field.isRemovable {
                        removeFieldButton(field.id)
                    }
                }
                StudioTagFlowLayout(spacing: 6) {
                    ForEach(Array(values.enumerated()), id: \.offset) { index, tag in
                        HStack(spacing: 4) {
                            Text(tag)
                                .font(.system(.caption, design: .monospaced))
                            Button {
                                var next = values
                                next.remove(at: index)
                                var updated = field
                                updated.kind = .stringArray(values: next, placeholder: placeholder)
                                session.updateField(updated)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(session.isSubmitting)
                            .accessibilityLabel("Remove \(tag)")
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.24), lineWidth: 1)
                        )
                    }

                    TextField(
                        placeholder,
                        text: Binding(
                            get: { newTagInputs[field.id] ?? "" },
                            set: { newTagInputs[field.id] = $0 }
                        )
                    )
                    .textFieldStyle(.plain)
                    .font(.system(.caption, design: .monospaced))
                    .frame(minWidth: 110, maxWidth: 180)
                    .onSubmit {
                        let candidate = (newTagInputs[field.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !candidate.isEmpty else { return }
                        var next = values
                        if !next.contains(candidate) {
                            next.append(candidate)
                        }
                        var updated = field
                        updated.kind = .stringArray(values: next, placeholder: placeholder)
                        session.updateField(updated)
                        newTagInputs[field.id] = ""
                    }
                    .disabled(session.isSubmitting)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card, style: .continuous)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            }

        case .bool(let value):
            HStack {
                Text(field.key)
                    .font(.callout.weight(.medium))
                Spacer()
                Toggle(
                    "",
                    isOn: Binding(
                        get: { value },
                        set: { newValue in
                            var updated = field
                            updated.kind = .bool(value: newValue)
                            session.updateField(updated)
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(session.isSubmitting)

                if field.isRemovable {
                    removeFieldButton(field.id)
                }
            }

        case .number(let value):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(field.key)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if field.isRemovable {
                        removeFieldButton(field.id)
                    }
                }
                TextField(
                    field.key,
                    text: Binding(
                        get: { value },
                        set: { newValue in
                            var updated = field
                            updated.kind = .number(value: newValue)
                            session.updateField(updated)
                        }
                    )
                )
                .textFieldStyle(.plain)
                .font(.system(.callout, design: .monospaced))
                .monospacedDigit()
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.secondary.opacity(0.28), lineWidth: 1)
                )
                .disabled(session.isSubmitting)
            }

        case .blob(let attachment):
            blobDropZone(field: field, attachment: attachment)

        case .nestedJSON(let pretty):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(field.key)
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text("Nested JSON · edit in Raw")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Text(pretty)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
            }
        }
    }

    private func blobDropZone(field: RecordStudioField, attachment: RecordStudioBlobAttachment?) -> some View {
        let isTargeted = isDropTargetedByField[field.id] == true
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(field.key)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                if attachment != nil && field.isRemovable {
                    removeFieldButton(field.id)
                }
            }

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.12))
                        .frame(width: 44, height: 44)
                    Image(systemName: attachment == nil ? "arrow.up.doc" : (attachment?.mimeType.hasPrefix("image/") == true ? "photo" : "doc.fill"))
                        .font(.title3)
                        .foregroundStyle(attachment == nil ? Color.secondary : Color.cyan)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let attachment {
                        Text(attachment.displayName)
                            .font(.system(.callout, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(attachment.formattedSize) · \(attachment.mimeType)")
                            .font(.system(.caption, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("Drop a file here to upload & attach blob")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Text("Uploads to PDS and binds $type: \"blob\" into \(field.key)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(attachment == nil ? "Choose File…" : "Replace") {
                    activeBlobFieldPath = field.id
                    showingBlobImporter = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.isUploadingBlob || session.isSubmitting)
            }
            .padding(12)
            .background(
                (isTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .textBackgroundColor).opacity(0.5)),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(
                        isTargeted ? Color.accentColor : Color.secondary.opacity(0.38),
                        style: StrokeStyle(lineWidth: isTargeted ? 1.5 : 1, dash: [5, 4])
                    )
            )
            .onDrop(
                of: [.fileURL],
                isTargeted: Binding(
                    get: { isDropTargetedByField[field.id] == true },
                    set: { isDropTargetedByField[field.id] = $0 }
                )
            ) { providers in
                handleBlobDrop(providers: providers, fieldPath: field.id)
            }
        }
    }

    private var addFieldControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showingAddFieldRow {
                HStack(spacing: 8) {
                    TextField("Field name (e.g. title)", text: $newFieldKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                        .autocorrectionDisabled()
                        .focused($isNewFieldKeyFocused)
                        .onSubmit {
                            commitAddField()
                        }

                    Picker("Type", selection: $newFieldType) {
                        ForEach(NewFieldType.allCases) { kind in
                            Text(kind.rawValue).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)

                    Button("Add") {
                        commitAddField()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(newFieldKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Cancel") {
                        showingAddFieldRow = false
                        newFieldKey = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.top, 4)
            } else {
                Button {
                    showingAddFieldRow = true
                    isNewFieldKeyFocused = true
                } label: {
                    Label("Add Field", systemImage: "plus")
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            }
        }
    }

    private func removeFieldButton(_ fieldID: String) -> some View {
        Button {
            session.removeField(id: fieldID)
        } label: {
            Image(systemName: "trash")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .help("Remove \(fieldID)")
        .accessibilityLabel("Remove \(fieldID)")
        .disabled(session.isSubmitting)
    }

    // MARK: - Live Revision Diff Column

    private var revisionDiffPane: some View {
        let diff = session.diff
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Revision Diff")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if diff.hasChanges {
                    HStack(spacing: 5) {
                        if diff.addedCount > 0 {
                            Text("+\(diff.addedCount)")
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(colorScheme == .dark ? DriveTheme.encryptedGreen : Color(red: 0.08, green: 0.48, blue: 0.22))
                        }
                        if diff.removedCount > 0 {
                            Text("-\(diff.removedCount)")
                                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(colorScheme == .dark ? DriveTheme.destructiveRed : Color(red: 0.76, green: 0.14, blue: 0.14))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                } else {
                    Text("No changes")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()
                if let shortCID = session.shortBaseCID {
                    Text("base: \(shortCID)")
                        .font(.system(.caption2, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                } else {
                    Text("new draft")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(DriveTheme.subtleSurfaceFill)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            GeometryReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(diff.lines) { line in
                            diffLineRow(line, minWidth: proxy.size.width)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            .background(DriveTheme.workspaceCanvas)
        }
    }

    private func diffLineRow(_ line: RecordDiffLine, minWidth: CGFloat) -> some View {
        let rowBackground: Color
        let textColor: Color
        let gutterSign: String

        switch line.kind {
        case .unchanged:
            rowBackground = .clear
            textColor = .secondary
            gutterSign = " "
        case .removed:
            rowBackground = DriveTheme.destructiveRed.opacity(colorScheme == .dark ? 0.16 : 0.10)
            textColor = colorScheme == .dark ? Color(red: 1.0, green: 0.56, blue: 0.52) : Color(red: 0.72, green: 0.10, blue: 0.10)
            gutterSign = "-"
        case .added:
            rowBackground = DriveTheme.encryptedGreen.opacity(colorScheme == .dark ? 0.16 : 0.10)
            textColor = colorScheme == .dark ? Color(red: 0.48, green: 0.90, blue: 0.58) : Color(red: 0.08, green: 0.48, blue: 0.22)
            gutterSign = "+"
        }

        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(line.lineNumber)")
                .font(.system(.caption, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(line.kind == .unchanged ? Color.secondary.opacity(0.6) : textColor.opacity(0.75))
                .frame(width: 28, alignment: .trailing)

            Text(gutterSign)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(textColor)
                .frame(width: 10, alignment: .center)

            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(.callout, design: .monospaced))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 2)
        .frame(minWidth: minWidth, maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
    }

    // MARK: - Raw JSON Column

    private var rawJSONPane: some View {
        let lineCount = max(1, session.workingJSON.split(separator: "\n", omittingEmptySubsequences: false).count)
        let byteCount = ByteCountFormatter.string(fromByteCount: Int64(session.workingJSON.utf8.count), countStyle: .file)
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Raw Record JSON")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Label(
                    session.validationError == nil ? "Valid JSON" : "Invalid JSON",
                    systemImage: session.validationError == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(session.validationError == nil ? DriveTheme.encryptedGreen : DriveTheme.destructiveRed)

                Text("\(lineCount) \(lineCount == 1 ? "line" : "lines") · \(byteCount)")
                    .font(.system(.caption2, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)

                Spacer()

                Button {
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.workingJSON, forType: .string)
                    flashCopied("raw-json")
                    #endif
                } label: {
                    Label(
                        copiedTarget == "raw-json" ? "Copied" : "Copy JSON",
                        systemImage: copiedTarget == "raw-json" ? "checkmark" : "doc.on.doc"
                    )
                    .foregroundStyle(copiedTarget == "raw-json" ? DriveTheme.encryptedGreen : .primary)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    session.formatRawJSON()
                } label: {
                    Label("Format JSON", systemImage: "curlybraces")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.isSubmitting)
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 8)
            .background(DriveTheme.subtleSurfaceFill)

            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)

            TextEditor(
                text: Binding(
                    get: { session.workingJSON },
                    set: { session.updateRawJSON($0) }
                )
            )
            .font(.system(.body, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(14)
            .background(DriveTheme.inputSurface.opacity(0.45))
            .disabled(session.isSubmitting)
        }
    }

    // MARK: - Actions

    private func commitAddField() {
        let key = newFieldKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let kind: RecordStudioFieldKind
        switch newFieldType {
        case .text:
            kind = .text(value: "", isMultiline: false, maxGraphemes: nil)
        case .timestamp:
            kind = .timestamp(value: RecordStudioDocumentSync.currentISO8601Timestamp())
        case .bool:
            kind = .bool(value: false)
        case .number:
            kind = .number(value: "0")
        }
        session.addField(key: key, kind: kind)
        newFieldKey = ""
        showingAddFieldRow = false
    }

    private func handleBlobDrop(providers: [NSItemProvider], fieldPath: String) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let directURL = item as? URL {
                url = directURL
            } else {
                url = nil
            }
            guard let resolvedURL = url else { return }
            Task { @MainActor in
                await uploadAndBindBlob(from: resolvedURL, to: fieldPath)
            }
        }
        return true
    }

    private func uploadAndBindBlob(from fileURL: URL, to fieldPath: String) async {
        session.apiError = nil
        session.isUploadingBlob = true
        defer { session.isUploadingBlob = false }

        let accessing = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: fileURL)
            }.value
            let mimeType = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            let uploaded = try await RecordListModel.performUploadBlob(
                data: data,
                mimeType: mimeType,
                account: backend.account
            )
            let cid = uploaded.ref?.cid.description ?? ""
            let attachment = RecordStudioBlobAttachment(
                cid: cid,
                mimeType: uploaded.mimeType,
                size: uploaded.size,
                filename: fileURL.lastPathComponent
            )
            session.attachBlob(attachment, to: fieldPath)
        } catch {
            if let xrpc = error as? ATProtoXRPCError {
                session.apiError = "Blob upload failed: \(xrpc.errorDescription ?? xrpc.error)"
            } else {
                session.apiError = "Blob upload failed: \(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder
    private func recoveryDraftBanner(_ snapshot: StudioRecoveryDraftSnapshot) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .foregroundStyle(DriveTheme.systemAccent)
            Text("Recovered unsaved draft from \(snapshot.updatedAt.formatted(date: .abbreviated, time: .shortened)).")
                .font(.callout)
            Spacer(minLength: 0)
            Button("Discard") {
                session.discardRecoveredDraft()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("Restore Draft") {
                session.restoreRecoveredDraft()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 8)
        .background(DriveTheme.subtleSurfaceFill)
    }

    @discardableResult
    private func commitRecord() async -> Bool {
        session.conflictMessage = nil
        session.apiError = nil
        session.revalidate()
        await session.flushPendingDiff()
        guard session.canSave else { return false }

        session.isSubmitting = true
        defer { session.isSubmitting = false }

        let trimmedCollection = session.collection.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRKey = session.rkey.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let result: RecordStudioSaveResult
            switch backend {
            case .publicRepository(let repository, let account, let mutationService, _):
                if session.isEditing {
                    let expectedCID = session.baseCID ?? ""
                    let updated = try await mutationService.updateRecord(
                        targetRepoDID: repository.did,
                        collection: trimmedCollection,
                        rkey: trimmedRKey,
                        expectedCID: expectedCID,
                        json: session.workingJSON,
                        account: account
                    )
                    result = RecordStudioSaveResult(
                        uri: updated.uri,
                        cid: updated.cid,
                        collection: trimmedCollection,
                        rkey: trimmedRKey
                    )
                } else {
                    let created = try await mutationService.createRecord(
                        targetRepoDID: repository.did,
                        collection: trimmedCollection,
                        rkey: trimmedRKey.isEmpty ? nil : trimmedRKey,
                        json: session.workingJSON,
                        account: account
                    )
                    let createdRKey = ParsedATURI.parse(created.uri)?.rkey ?? (trimmedRKey.isEmpty ? nil : trimmedRKey)
                    result = RecordStudioSaveResult(
                        uri: created.uri,
                        cid: created.cid,
                        collection: trimmedCollection,
                        rkey: createdRKey
                    )
                }

            case .permissionedSpace(let space, let repo, let account, let model):
                if session.isEditing {
                    let output = try await model.putRecord(
                        space: space,
                        repo: repo,
                        collection: trimmedCollection,
                        rkey: trimmedRKey,
                        jsonText: session.workingJSON,
                        account: account
                    )
                    result = RecordStudioSaveResult(
                        uri: output.uri.description,
                        cid: output.cid.description,
                        collection: trimmedCollection,
                        rkey: trimmedRKey
                    )
                } else {
                    let output = try await model.createRecord(
                        space: space,
                        repo: repo,
                        collection: trimmedCollection,
                        rkey: trimmedRKey.isEmpty ? nil : trimmedRKey,
                        jsonText: session.workingJSON,
                        account: account
                    )
                    let createdRKey = ParsedATURI.parse(output.uri.description)?.rkey ?? (trimmedRKey.isEmpty ? nil : trimmedRKey)
                    result = RecordStudioSaveResult(
                        uri: output.uri.description,
                        cid: output.cid.description,
                        collection: trimmedCollection,
                        rkey: createdRKey
                    )
                }
            }

            session.markSaved(cid: result.cid, uri: result.uri, rkey: result.rkey)
            if let onSaved {
                await onSaved(result)
            }
            if !session.isEditing {
                onClose()
            }
            return true
        } catch let mutationError as PublicRecordMutationError {
            if case .conflictDetected(let message) = mutationError {
                session.conflictMessage = message
            } else {
                session.apiError = mutationError.localizedDescription
            }
            return false
        } catch {
            if let xrpc = error as? ATProtoXRPCError {
                session.apiError = xrpc.errorDescription ?? xrpc.error
            } else {
                session.apiError = error.localizedDescription
            }
            return false
        }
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
}

private struct StudioTagFlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
            totalWidth = max(totalWidth, currentX - spacing)
        }

        return CGSize(
            width: min(maxWidth, totalWidth),
            height: currentY + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            rowHeight = max(rowHeight, size.height)
            currentX += size.width + spacing
        }
    }
}
