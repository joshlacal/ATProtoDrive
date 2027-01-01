//
//  RecordTableView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI
import Petrel

public struct RecordTableView: View {
    let space: SpaceItem
    let repo: RepoEntry
    let account: AccountStore.Account?
    let refreshToken: Int
    let session: BrowserSession?
    var onBack: (() -> Void)?

    @State private var model = RecordListModel()
    @State private var selectedRecordID: RecordRow.ID?
    @State private var studioSession: RecordStudioSession?
    @State private var recordToDelete: RecordRow?
    @State private var actionError: String?
    @State private var filterText: String = ""
    @State private var filteredRowsCache = FilteredRowsCache()
    @FocusState private var isFilterFocused: Bool
    @State private var searchFocusTrigger = BrowserSearchFocusTrigger()
    public init(
        space: SpaceItem,
        repo: RepoEntry,
        account: AccountStore.Account?,
        refreshToken: Int = 0,
        session: BrowserSession? = nil,
        onBack: (() -> Void)? = nil
    ) {
        self.space = space
        self.repo = repo
        self.account = account
        self.refreshToken = refreshToken
        self.session = session
        self.onBack = onBack
    }

    nonisolated public static func filterRows(_ rows: [RecordRow], query: String) -> [RecordRow] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rows }
        return rows.filter { row in
            row.collection.localizedStandardContains(trimmed)
                || row.rkey.localizedStandardContains(trimmed)
                || row.cid.localizedStandardContains(trimmed)
        }
    }

    struct FilteredRowsCache: Equatable, Sendable {
        private var cachedSourceRows: [RecordRow] = []
        private var cachedQuery = ""
        private var hasCachedValue = false
        private(set) var rows: [RecordRow] = []

        init() {}

        @discardableResult
        mutating func update(
            sourceRows: [RecordRow],
            query: String,
            filter: ([RecordRow], String) -> [RecordRow] = RecordTableView.filterRows
        ) -> Bool {
            if hasCachedValue && cachedSourceRows == sourceRows && cachedQuery == query {
                return false
            }
            cachedSourceRows = sourceRows
            cachedQuery = query
            hasCachedValue = true
            rows = filter(sourceRows, query)
            return true
        }

        func selectedRecord(id: RecordRow.ID?) -> RecordRow? {
            guard let id else { return nil }
            return rows.first(where: { $0.id == id })
        }
    }

    private var filteredRows: [RecordRow] {
        filteredRowsCache.rows
    }

    private var selectedRecord: RecordRow? {
        filteredRowsCache.selectedRecord(id: selectedRecordID)
    }

    private func refreshFilteredRows() {
        filteredRowsCache.update(sourceRows: model.rows, query: filterText)
    }

    private var isOwnRepo: Bool {
        repo.did == account?.id
    }

    private func syncInspectorSelection(openDrawer: Bool = false) {
        guard let session else { return }
        if let record = selectedRecord {
            session.inspectedSpaceRecord = SpaceRecordInspection(
                record: record,
                commit: model.commit,
                space: space,
                repo: repo,
                account: account,
                model: model
            )
            if openDrawer {
                session.isInspectorPresented = true
            }
        } else {
            session.inspectedSpaceRecord = nil
        }
    }

    private func activateStudioSession(_ newSession: RecordStudioSession?) {
        if let previous = studioSession, previous !== newSession {
            session?.unregisterActiveStudio(previous)
        }
        studioSession = newSession
        if let newSession {
            session?.registerActiveStudio(newSession) {
                self.activateStudioSession(nil)
            }
        }
    }

    public var body: some View {
        Group {
            if let studioSession, let account {
                RecordDocumentStudio(
                    session: studioSession,
                    backend: .permissionedSpace(
                        space: space,
                        repo: repo,
                        account: account,
                        model: model
                    ),
                    backTitle: space.skey,
                    onSaved: { _ in
                        refreshFilteredRows()
                        syncInspectorSelection()
                    },
                    onClose: {
                        self.activateStudioSession(nil)
                    }
                )
            } else {
                let currentFilteredRows = filteredRows
                let currentSelectedRecord = selectedRecord
                VStack(spacing: 0) {
                    recordHeaderBar(selectedRecord: currentSelectedRecord)
                    Rectangle()
                        .fill(DriveTheme.hairlineDivider)
                        .frame(height: 1)
                        .accessibilityHidden(true)

                    // Main Records Table (single pane; inspector is hosted by MainWindowView)
                    VStack(spacing: 0) {
                        if model.isLoading && model.rows.isEmpty {
                            ProgressView("Loading records…")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(DriveTheme.workspaceCanvas)
                        } else if let errorState = model.errorState {
                            errorView(errorState)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(DriveTheme.workspaceCanvas)
                        } else if model.rows.isEmpty {
                            ContentUnavailableView {
                                Label("No Records", systemImage: "tablecells")
                            } description: {
                                Text("No records found in this repository.")
                            } actions: {
                                if account != nil && isOwnRepo {
                                    Button {
                                        self.activateStudioSession(.forCreating())
                                    } label: {
                                        Label("New Record", systemImage: "plus")
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(DriveTheme.workspaceCanvas)
                        } else if currentFilteredRows.isEmpty {
                            ContentUnavailableView {
                                Label("No Matching Records", systemImage: "magnifyingglass")
                            } description: {
                                Text("No records match \"\(filterText.trimmingCharacters(in: .whitespacesAndNewlines))\".")
                            } actions: {
                                Button("Clear Filter") {
                                    filterText = ""
                                    isFilterFocused = true
                                }
                                .buttonStyle(.bordered)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(DriveTheme.workspaceCanvas)
                        } else {
                            Table(currentFilteredRows, selection: $selectedRecordID, sortOrder: $model.sortOrder) {
                                TableColumn("Collection", value: \.collection) { row in
                                    Text(row.collection)
                                        .font(.system(.body, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(minHeight: 34)
                                }
                                .width(min: 150, ideal: 220)

                                TableColumn("Record Key", value: \.rkey) { row in
                                    Text(row.rkey)
                                        .font(.system(.body, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .width(min: 120, ideal: 160)

                                TableColumn("CID", value: \.cid) { row in
                                    Text(row.cid)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(row.cid)
                                }
                                .width(min: 180, ideal: 260)
                            }
                            .tableStyle(.inset(alternatesRowBackgrounds: false))
                            .contextMenu(forSelectionType: RecordRow.ID.self) { selectedIDs in
                                recordContextMenu(for: selectedIDs)
                            } primaryAction: { selectedIDs in
                                if let targetID = selectedIDs.first {
                                    selectedRecordID = targetID
                                    syncInspectorSelection(openDrawer: true)
                                    if isOwnRepo, account != nil,
                                       let row = model.rows.first(where: { $0.id == targetID }) {
                                        self.activateStudioSession(.forEditing(record: row))
                                    }
                                }
                            }

                            spaceRecordsStatusBar(
                                filteredCount: currentFilteredRows.count,
                                selectedRecord: currentSelectedRecord
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .focusedSceneValue(
                    \.browserFocusSearchAction,
                    (recordToDelete != nil || actionError != nil) ? nil : searchFocusTrigger.action
                )
                .onChange(of: searchFocusTrigger.request) { _, _ in
                    guard studioSession == nil, recordToDelete == nil, actionError == nil else { return }
                    isFilterFocused = true
                }
            }
        }
        .navigationTitle("\(space.skey) / \(repo.did)")
        .onAppear {
            refreshFilteredRows()
        }
        .task(id: "\(space.id)-\(repo.did)-\(repo.rev)-\(repo.hash)-\(account?.id ?? "")-\(refreshToken)") {
            if let account = account {
                await model.load(space: space, repo: repo, account: account)
                refreshFilteredRows()
                syncInspectorSelection()
            }
        }
        .onChange(of: selectedRecordID) { _, newID in
            syncInspectorSelection(openDrawer: newID != nil)
        }
        .onChange(of: model.rows) { _, _ in
            refreshFilteredRows()
            syncInspectorSelection()
        }
        .onChange(of: filterText) { _, _ in
            refreshFilteredRows()
            syncInspectorSelection()
        }
        .onDisappear {
            if let studioSession {
                session?.unregisterActiveStudio(studioSession)
            }
            session?.inspectedSpaceRecord = nil
        }
        .refreshable {
            if let account = account {
                await model.load(space: space, repo: repo, account: account)
                refreshFilteredRows()
                syncInspectorSelection()
            }
        }
        .onKeyPress(.return) {
            guard !isFilterFocused, studioSession == nil, isOwnRepo, account != nil, let selectedRecord else {
                return .ignored
            }
            activateStudioSession(.forEditing(record: selectedRecord))
            return .handled
        }
        .confirmationDialog(
            "Delete Record",
            isPresented: Binding(
                get: { recordToDelete != nil },
                set: { if !$0 { recordToDelete = nil } }
            ),
            presenting: recordToDelete
        ) { record in
            Button("Delete \(record.rkey)", role: .destructive) {
                if let account {
                    Task {
                        do {
                            try await model.deleteRecord(
                                space: space,
                                repo: repo,
                                collection: record.collection,
                                rkey: record.rkey,
                                account: account
                            )
                            if selectedRecordID == record.id {
                                selectedRecordID = nil
                            }
                        } catch {
                            actionError = error.localizedDescription
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("Are you sure you want to delete record \"\(record.rkey)\" from collection \"\(record.collection)\"?")
        }
        .alert("Error", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            if let actionError {
                Text(actionError)
            }
        }
    }

    private func recordHeaderBar(selectedRecord: RecordRow?) -> some View {
        HStack(spacing: 10) {
            if let onBack {
                Button(action: onBack) {
                    Label(space.skey, systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Back to Space Overview")
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(repo.did)
                    .font(.system(.subheadline, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(isOwnRepo ? "Your Repository (Read & Write)" : "Foreign Writer (Verified Read Only)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField("Filter records…", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($isFilterFocused)
                    .onExitCommand {
                        filterText = ""
                        isFilterFocused = false
                    }

                if !filterText.isEmpty {
                    Button {
                        filterText = ""
                    } label: {
                        Label("Clear Filter", systemImage: "xmark.circle.fill")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 9)
            .frame(minWidth: 120, idealWidth: 196, maxWidth: 240)
            .background(DriveTheme.elevatedControlFill, in: .capsule)
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFilterFocused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider.opacity(0.6),
                        lineWidth: isFilterFocused ? 2 : 1
                    )
            )

            if isOwnRepo {
                Button {
                    activateStudioSession(.forCreating())
                } label: {
                    Label("New Record", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(account == nil)
                .help("Create record in your repository")

                Button {
                    if let selectedRecord {
                        activateStudioSession(.forEditing(record: selectedRecord))
                    }
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedRecord == nil || account == nil)
                .help("Edit selected record")

                Button(role: .destructive) {
                    if let selectedRecord {
                        recordToDelete = selectedRecord
                    }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(selectedRecord == nil || account == nil)
                .help("Delete selected record")
            }

            if let account {
                Button {
                    Task {
                        await model.load(space: space, repo: repo, account: account)
                    }
                } label: {
                    Label("Reload Records", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(model.isLoading)
                .help("Reload Records")
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .background(DriveTheme.workspaceCanvas)
    }

    private func spaceRecordsStatusBar(filteredCount: Int, selectedRecord: RecordRow?) -> some View {
        let isFiltered = !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 0) {
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
            HStack(spacing: 10) {
                Text(
                    isFiltered
                        ? "\(filteredCount) of \(model.rows.count) shown"
                        : (model.rows.count == 1 ? "1 record" : "\(model.rows.count) records")
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if selectedRecord != nil {
                    Text("· 1 selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                if let commit = model.commit {
                    Text("rev \(commit.rev)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 8)
            .background(DriveTheme.workspaceCanvas)
        }
    }

    @ViewBuilder
    private func errorView(_ errorState: RecordListModel.ErrorState) -> some View {
        switch errorState {
        case .repoNotFound(let message):
            ContentUnavailableView {
                Label("Repository Not Found", systemImage: "folder.badge.minus")
            } description: {
                Text(message)
            } actions: {
                if account != nil && isOwnRepo {
                    Button {
                        activateStudioSession(.forCreating())
                    } label: {
                        Label("Create First Record", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        case .tombstone(let message):
            ContentUnavailableView {
                Label("Space Deleted", systemImage: "trash")
            } description: {
                Text(message)
            }
        case .authorizationRefused(let message):
            ContentUnavailableView {
                Label("Access Denied", systemImage: "person.crop.circle.badge.xmark")
            } description: {
                Text(message)
            } actions: {
                retryRecordsButton
            }
        case .tokenRejected(let message):
            ContentUnavailableView {
                Label("Token Rejected", systemImage: "network.badge.shield.half.filled")
            } description: {
                Text(message)
            } actions: {
                retryRecordsButton
            }
        case .reconsentNeeded(let message):
            ContentUnavailableView {
                Label("Authorization Required", systemImage: "lock.shield")
            } description: {
                Text(message)
            } actions: {
                retryRecordsButton
            }
        case .general(let message):
            ContentUnavailableView {
                Label("Error Loading Records", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                retryRecordsButton
            }
        }
    }

    @ViewBuilder
    private var retryRecordsButton: some View {
        if let account {
            Button("Retry") {
                Task {
                    await model.load(space: space, repo: repo, account: account)
                }
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func recordContextMenu(for selectedIDs: Set<RecordRow.ID>) -> some View {
        if let targetID = selectedIDs.first, let row = model.rows.first(where: { $0.id == targetID }) {
            if isOwnRepo && account != nil {
                Button {
                    activateStudioSession(.forEditing(record: row))
                } label: {
                    Label("Edit Record", systemImage: "pencil")
                }
                Divider()
            }
            ContextMenuEntriesView(
                items: RecordMenuDescriptors.recordRowMenu(
                    for: row,
                    isOwnRepo: isOwnRepo,
                    hasAccount: account != nil,
                    onDelete: {
                        recordToDelete = row
                    }
                )
            )
        }
    }
}
