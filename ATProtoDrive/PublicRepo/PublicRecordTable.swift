import SwiftUI

public struct PublicRecordItem: Identifiable, Hashable, Sendable {
    public let record: RecordRow
    public let reference: ResourceReference
    public let timestampFields: [RecordTimestampField]
    public var id: String { reference.stableID }

    public init(record: RecordRow, repository: ResolvedRepository) {
        let locator = RecordLocator(
            scope: repository.scope,
            uri: record.uri,
            collection: record.collection,
            rkey: record.rkey,
            cid: record.cid
        )
        self.record = record
        self.reference = .record(locator)
        self.timestampFields = RecordTimestampProjection.fields(in: record)
    }

    public init(record: RecordRow, repository: ResolvedRepository, timestampFields: [RecordTimestampField]) {
        let locator = RecordLocator(
            scope: repository.scope,
            uri: record.uri,
            collection: record.collection,
            rkey: record.rkey,
            cid: record.cid
        )
        self.record = record
        self.reference = .record(locator)
        self.timestampFields = timestampFields
    }
}

public enum PublicRecordSurfaceState: Equatable, Sendable {
    case rows([PublicRecordItem])
    case emptyCollection
    case noMatches
    case unsupportedTokens([SearchToken])
}

public struct RecordTimestampField: Hashable, Sendable {
    public let field: String
    public let date: Date
    public let sourceValue: String

    public init(field: String, date: Date, sourceValue: String) {
        self.field = field
        self.date = date
        self.sourceValue = sourceValue
    }
}

public enum RecordTimestampProjection {
    public static func parseDate(from string: String) -> Date? {
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalFormatter.date(from: string) {
            return date
        }

        let standardFormatter = ISO8601DateFormatter()
        standardFormatter.formatOptions = [.withInternetDateTime]
        return standardFormatter.date(from: string)
    }

    public static func fields(in record: RecordRow) -> [RecordTimestampField] {
        guard let data = record.json.data(using: .utf8),
              let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var results: [RecordTimestampField] = []
        for (key, value) in jsonObject {
            guard let stringValue = value as? String,
                  let date = parseDate(from: stringValue) else {
                continue
            }
            results.append(RecordTimestampField(field: key, date: date, sourceValue: stringValue))
        }

        return results.sorted { $0.field < $1.field }
    }

    public static func columnNames(in items: [PublicRecordItem]) -> [String] {
        var set = Set<String>()
        for item in items {
            for field in item.timestampFields {
                set.insert(field.field)
            }
        }
        return set.sorted()
    }

    public static func columnNames(in records: [RecordRow]) -> [String] {
        var set = Set<String>()
        for record in records {
            for field in fields(in: record) {
                set.insert(field.field)
            }
        }
        return set.sorted()
    }
}

public enum PublicRecordPresentation {
    public static func surface(
        rows: [RecordRow],
        repository: ResolvedRepository,
        query: SearchQuery
    ) -> PublicRecordSurfaceState {
        let unsupported = query.unsupportedTokens(for: .publicRecord)
        if !unsupported.isEmpty {
            return .unsupportedTokens(unsupported)
        }
        if rows.isEmpty {
            return .emptyCollection
        }
        let matched = rows.filter { query.matches(record: $0, repository: repository) }
        if matched.isEmpty {
            return .noMatches
        }
        return .rows(matched.map { PublicRecordItem(record: $0, repository: repository) })
    }

    /// Extracts completed tokens from the terminated prefix of input text (up to the last whitespace).
    /// The trailing in-progress word is preserved and never tokenized on keystroke.
    public static func extractTerminatedTokens(from input: String) -> (newTokens: [SearchToken], remainingText: String)? {
        guard let lastSpaceIdx = input.lastIndex(where: { $0.isWhitespace }) else {
            return nil
        }
        let terminatedPrefix = String(input[...lastSpaceIdx])
        let inProgress = String(input[input.index(after: lastSpaceIdx)...])

        let parsed = SearchQueryParser.parse(terminatedPrefix)
        guard !parsed.tokens.isEmpty else {
            return nil
        }

        let remaining = inProgress.isEmpty ? parsed.text : (parsed.text.isEmpty ? inProgress : "\(parsed.text) \(inProgress)")
        return (parsed.tokens, remaining)
    }

    /// Calculates the new complete qualified selection set when visible table selection changes.
    public static func updatedSelection(
        currentSelectedReferences: [String: ResourceReference],
        visibleItems: [PublicRecordItem],
        newSelectedIDs: Set<PublicRecordItem.ID>
    ) -> Set<ResourceReference> {
        let visibleUniverse = Set(visibleItems.map(\.reference))
        let itemsByID = Dictionary(uniqueKeysWithValues: visibleItems.map { ($0.id, $0.reference) })
        let retainedOutsideVisible = Set(currentSelectedReferences.values).subtracting(visibleUniverse)
        let newlySelectedReferences = Set(newSelectedIDs.compactMap { itemsByID[$0] })
        return retainedOutsideVisible.union(newlySelectedReferences)
    }

    /// Prunes selected record references in the current collection that are no longer present in the fresh store rows.
    /// Does NOT prune references outside the current collection or repository scope.
    public static func prunedSelection(
        currentSelectedReferences: [String: ResourceReference],
        refreshedRows: [RecordRow],
        repository: ResolvedRepository,
        collection: String
    ) -> Set<ResourceReference> {
        let freshReferences = Set(refreshedRows.map {
            PublicRecordItem(record: $0, repository: repository).reference
        })
        var result: Set<ResourceReference> = []
        for ref in currentSelectedReferences.values {
            switch ref {
            case .record(let locator):
                if locator.scope == repository.scope && locator.collection == collection {
                    if freshReferences.contains(ref) {
                        result.insert(ref)
                    }
                } else {
                    result.insert(ref)
                }
            default:
                result.insert(ref)
            }
        }
        return result
    }

    /// Returns `true` only when the signed-in account owns `repository` and may mutate its public records.
    public static func isWriteEnabled(
        repository: ResolvedRepository,
        owningAccount: AccountStore.Account?
    ) -> Bool {
        PublicRecordMutationService.canMutate(repositoryDID: repository.did, with: owningAccount)
    }

    /// Resolves a pending inspector studio handoff for the current collection without
    /// discarding unsaved edits in an already-open inline studio session.
    ///
    /// - Returns: `true` if a matching pending record was consumed (either opening it
    ///   immediately or routing the switch through the active session's unsaved-changes
    ///   decision), or `false` if no matching pending record was available.
    @MainActor
    @discardableResult
    public static func handlePendingStudioRecord(
        session: BrowserSession,
        repositoryScope: RepositoryScope,
        collection: String,
        rows: [RecordRow],
        canWrite: Bool,
        currentStudio: RecordStudioSession?,
        onOpenSession: @escaping @MainActor (RecordStudioSession) -> Void
    ) -> Bool {
        guard canWrite,
              let pending = session.pendingStudioRecord,
              pending.scope == repositoryScope,
              pending.collection == collection,
              let row = rows.first(where: { $0.uri == pending.uri }) else {
            return false
        }

        session.pendingStudioRecord = nil

        guard let currentStudio else {
            onOpenSession(.forEditing(record: row))
            return true
        }

        let isSameRecord = currentStudio.recordURI == row.uri
        let prompt = isSameRecord
            ? "You have unsaved changes in this record draft. Discard your edits and reload \(row.rkey)?"
            : "You have unsaved changes in this record draft. Discard your edits and switch to \(row.rkey)?"
        let confirmTitle = isSameRecord ? "Discard & Reload" : "Discard & Switch"

        currentStudio.requestTransition(
            prompt: prompt,
            confirmTitle: confirmTitle
        ) {
            onOpenSession(.forEditing(record: row))
        }
        return true
    }
}

public extension Array where Element == PublicRecordItem {
    func sorted(by sort: BrowserSort) -> [PublicRecordItem] {
        let field = sort.field
        let ascending = sort.ascending
        return sorted { a, b in
            switch field.lowercased() {
            case "type", "collection":
                let cmp = a.record.collection.localizedStandardCompare(b.record.collection)
                if cmp != .orderedSame {
                    return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                }
                return a.record.uri < b.record.uri
            case "record key", "rkey":
                let cmp = a.record.rkey.localizedStandardCompare(b.record.rkey)
                if cmp != .orderedSame {
                    return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                }
                return a.record.uri < b.record.uri
            case "uri":
                let cmp = a.record.uri.localizedStandardCompare(b.record.uri)
                if cmp != .orderedSame {
                    return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                }
                return a.record.uri < b.record.uri
            case "cid":
                let cmp = a.record.cid.localizedStandardCompare(b.record.cid)
                if cmp != .orderedSame {
                    return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                }
                return a.record.uri < b.record.uri
            default:
                let aField = a.timestampFields.first { $0.field == field }
                let bField = b.timestampFields.first { $0.field == field }
                switch (aField, bField) {
                case (.some(let aF), .some(let bF)):
                    if aF.date != bF.date {
                        return ascending ? aF.date < bF.date : aF.date > bF.date
                    }
                    return a.record.uri < b.record.uri
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    let cmp = a.record.rkey.localizedStandardCompare(b.record.rkey)
                    if cmp != .orderedSame {
                        return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
                    }
                    return a.record.uri < b.record.uri
                }
            }
        }
    }
}

enum RecordPageStatus: Equatable {
    case loading, more, retry, stale, end

    @MainActor
    init(_ store: PublicRecordStore) {
        if store.isLoadingPage {
            self = .loading
        } else if store.state.isStale {
            self = .stale
        } else if store.canRetryPage {
            self = .retry
        } else {
            self = store.canLoadMore ? .more : .end
        }
    }

    func message(loaded: Int) -> String {
        switch self {
        case .more:
            loaded == 0 ? "This page is empty. More pages are available."
                : "No matches in the first \(loaded.formatted()) \(loaded == 1 ? "record" : "records"). Load more to keep searching."
        case .retry: "The next page couldn’t load. Retry to continue."
        case .loading: "Checking for more records…"
        case .stale: "These results may be out of date. Retry the refresh above."
        case .end: "Try changing your search terms or filters."
        }
    }
}

public struct PublicRecordTable: View {
    let store: PublicRecordStore
    @Bindable var session: BrowserSession
    let owningAccount: AccountStore.Account?
    let mutationService: PublicRecordMutationService
    @FocusState private var isSearchFocused: Bool
    @State private var searchInput: String = ""
    @State private var sortOrder: [KeyPathComparator<PublicRecordItem>] = [
        KeyPathComparator(\.record.rkey, order: .forward)
    ]
    @State private var studioSession: RecordStudioSession?
    @State private var recordPendingDelete: RecordRow?
    @State private var isDeletingRecord: Bool = false
    @State private var deleteConflictMessage: String?
    @State private var deleteErrorMessage: String?

    public init(
        store: PublicRecordStore,
        session: BrowserSession,
        owningAccount: AccountStore.Account? = nil,
        mutationService: PublicRecordMutationService = PublicRecordMutationService()
    ) {
        self.store = store
        self.session = session
        self.owningAccount = owningAccount
        self.mutationService = mutationService
    }

    private var writableAccount: AccountStore.Account? {
        guard let owningAccount,
              PublicRecordPresentation.isWriteEnabled(
                  repository: store.repository,
                  owningAccount: owningAccount
              ) else {
            return nil
        }
        return owningAccount
    }

    private var surfaceState: PublicRecordSurfaceState {
        PublicRecordPresentation.surface(
            rows: store.rows,
            repository: store.repository,
            query: session.searchQuery
        )
    }

    private var visibleItems: [PublicRecordItem] {
        guard case .rows(let items) = surfaceState else { return [] }
        return items
    }

    private var singleSelectedRecord: RecordRow? {
        let items = visibleItems
        let visibleIDs = Set(items.map(\.id))
        let selectedVisible = session.selectedItemIDs.intersection(visibleIDs)
        guard selectedVisible.count == 1, let onlyID = selectedVisible.first else {
            return nil
        }
        return items.first(where: { $0.id == onlyID })?.record
    }

    public var body: some View {
        Group {
            if let studioSession, let account = writableAccount {
                RecordDocumentStudio(
                    session: studioSession,
                    backend: .publicRepository(
                        repository: store.repository,
                        account: account,
                        mutationService: mutationService,
                        onRefreshRequested: {
                            await store.refresh()
                        }
                    ),
                    backTitle: KnownCollectionNames.title(for: store.collection) ?? store.collection,
                    onSaved: { _ in
                        await store.refresh()
                    },
                    onClose: {
                        self.activateStudioSession(nil)
                    }
                )
            } else {
                VStack(spacing: 0) {
                    PublicRepositoryToolbar(
                        session: session,
                        repository: store.repository,
                        destination: .records,
                        currentCollection: store.collection,
                        searchText: $searchInput,
                        searchPrompt: "Search records by key, URI, CID, or text",
                        isSearchFocused: $isSearchFocused,
                        onClearSearch: {
                            searchInput = ""
                            session.searchQuery = SearchQuery()
                        },
                        onSubmitSearch: handleSearchSubmit
                    ) {
                        recordToolbarActions
                    }
                    contentView
                }
            }
        }
        .searchable(
            text: $searchInput,
            tokens: $session.searchQuery.tokens,
            suggestedTokens: .constant([
                .collection(store.collection),
                .owner(store.repository.did),
                .source("public"),
                .kind("record")
            ]),
            prompt: Text("Search records by key, URI, CID, or text")
        ) { token in
            tokenView(token)
        }
        .searchClearButtonUpdatesBinding()
        .searchFocused($isSearchFocused)
        .focusedSceneValue(\.browserFocusSearchAction, session.driveFindAction)
        .onChange(of: session.driveFindToken) { isSearchFocused = true }
        .onAppear {
            searchInput = session.searchQuery.text
            openPendingStudioRecordIfMatching()
        }
        .onDisappear {
            if let studioSession {
                session.unregisterActiveStudio(studioSession)
            }
        }
        .onChange(of: searchInput) { _, newValue in
            handleSearchInputChange(newValue)
        }
        .onSubmit(of: .search) {
            handleSearchSubmit()
        }
        .onChange(of: sortOrder) { _, newOrder in
            handleSortOrderChange(newOrder)
        }
        .onChange(of: store.rows) { _, newRows in
            handleRowsRefresh(newRows)
            openPendingStudioRecordIfMatching()
        }
        .onChange(of: session.pendingStudioRecord) { _, _ in
            openPendingStudioRecordIfMatching()
        }
        .onKeyPress(.return) {
            guard studioSession == nil, writableAccount != nil, let selected = singleSelectedRecord else {
                return .ignored
            }
            activateStudioSession(.forEditing(record: selected))
            return .handled
        }
        .confirmationDialog(
            "Delete Public Record",
            isPresented: Binding(
                get: { recordPendingDelete != nil },
                set: { if !$0 { recordPendingDelete = nil } }
            ),
            presenting: recordPendingDelete
        ) { record in
            Button("Delete Record", role: .destructive) {
                if let account = writableAccount {
                    Task {
                        await performDelete(record: record, account: account)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { record in
            Text("Delete \(record.collection)/\(record.rkey)? This permanently removes the record from your public repository using compare-and-swap protection (CID: \(record.cid)).")
        }
        .alert(
            "Delete Conflict Detected",
            isPresented: Binding(
                get: { deleteConflictMessage != nil },
                set: { if !$0 { deleteConflictMessage = nil } }
            )
        ) {
            Button("Refresh Collection") {
                deleteConflictMessage = nil
                Task { await store.refresh() }
            }
            Button("Close", role: .cancel) {
                deleteConflictMessage = nil
            }
        } message: {
            if let deleteConflictMessage {
                Text(deleteConflictMessage)
            }
        }
        .alert(
            "Delete Failed",
            isPresented: Binding(
                get: { deleteErrorMessage != nil },
                set: { if !$0 { deleteErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                deleteErrorMessage = nil
            }
        } message: {
            if let deleteErrorMessage {
                Text(deleteErrorMessage)
            }
        }
    }

    @ViewBuilder
    private var recordToolbarActions: some View {
        HStack(spacing: 8) {
            if isDeletingRecord {
                ProgressView()
                    .controlSize(.small)
            }

            if writableAccount != nil {
                if let selected = singleSelectedRecord {
                    Button {
                        activateStudioSession(.forEditing(record: selected))
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDeletingRecord)

                    Button(role: .destructive) {
                        recordPendingDelete = selected
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isDeletingRecord)
                }

                Button {
                    activateStudioSession(.forCreating(defaultCollection: store.collection))
                } label: {
                    Label("New Record", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isDeletingRecord)
            }
        }
    }

    private func performDelete(record: RecordRow, account: AccountStore.Account) async {
        isDeletingRecord = true
        defer { isDeletingRecord = false }

        do {
            _ = try await mutationService.deleteRecord(
                targetRepoDID: store.repository.did,
                collection: record.collection,
                rkey: record.rkey,
                expectedCID: record.cid,
                account: account
            )
            await store.refresh()
        } catch let mutationError as PublicRecordMutationError {
            if case .conflictDetected(let message) = mutationError {
                deleteConflictMessage = message
            } else {
                deleteErrorMessage = mutationError.localizedDescription
            }
        } catch {
            deleteErrorMessage = error.localizedDescription
        }
    }

    private func handleSearchInputChange(_ text: String) {
        if let (newTokens, remaining) = PublicRecordPresentation.extractTerminatedTokens(from: text) {
            for token in newTokens {
                if !session.searchQuery.tokens.contains(token) {
                    session.searchQuery.tokens.append(token)
                }
            }
            session.searchQuery.text = remaining
            searchInput = remaining
            return
        }
        session.searchQuery.text = text
    }

    private func handleSearchSubmit() {
        let parsed = SearchQueryParser.parse(searchInput)
        for token in parsed.tokens {
            if !session.searchQuery.tokens.contains(token) {
                session.searchQuery.tokens.append(token)
            }
        }
        session.searchQuery.text = parsed.text
        searchInput = parsed.text
    }

    private func handleSortOrderChange(_ order: [KeyPathComparator<PublicRecordItem>]) {
        guard let first = order.first else { return }
        let ascending = first.order == .forward
        if first.keyPath == \PublicRecordItem.record.collection {
            session.sort = BrowserSort(field: "collection", ascending: ascending)
        } else if first.keyPath == \PublicRecordItem.record.rkey {
            session.sort = BrowserSort(field: "rkey", ascending: ascending)
        } else if first.keyPath == \PublicRecordItem.record.uri {
            session.sort = BrowserSort(field: "uri", ascending: ascending)
        } else if first.keyPath == \PublicRecordItem.record.cid {
            session.sort = BrowserSort(field: "cid", ascending: ascending)
        }
    }

    private func activateStudioSession(_ newSession: RecordStudioSession?) {
        if let previous = studioSession, previous !== newSession {
            session.unregisterActiveStudio(previous)
        }
        studioSession = newSession
        if let newSession {
            session.registerActiveStudio(newSession) {
                self.activateStudioSession(nil)
            }
        }
    }

    private func openPendingStudioRecordIfMatching() {
        PublicRecordPresentation.handlePendingStudioRecord(
            session: session,
            repositoryScope: store.repository.scope,
            collection: store.collection,
            rows: store.rows,
            canWrite: writableAccount != nil,
            currentStudio: studioSession
        ) { newSession in
            self.activateStudioSession(newSession)
        }
    }

    private func handleRowsRefresh(_ newRows: [RecordRow]) {
        let pruned = PublicRecordPresentation.prunedSelection(
            currentSelectedReferences: session.selectedReferences,
            refreshedRows: newRows,
            repository: store.repository,
            collection: store.collection
        )
        if pruned != Set(session.selectedReferences.values) {
            session.replaceSelection(with: pruned)
        }
    }

    private var isFiltering: Bool {
        !session.searchQuery.tokens.isEmpty ||
            !session.searchQuery.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @ViewBuilder
    private var contentView: some View {
        let page = RecordPageStatus(store)
        switch surfaceState {
        case .emptyCollection where page == .end:
            ContentUnavailableView {
                Label("No records in this collection", systemImage: "doc.text")
            } description: {
                Text("This collection does not contain any records.")
            } actions: {
                if writableAccount != nil {
                    Button {
                        activateStudioSession(.forCreating(defaultCollection: store.collection))
                    } label: {
                        Label("New Record", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .emptyCollection, .noMatches:
            ContentUnavailableView {
                if page == .end {
                    Label("No matching records", systemImage: "magnifyingglass")
                } else if store.rows.isEmpty {
                    Label("No records loaded", systemImage: "doc.text")
                } else {
                    Label("No matches yet", systemImage: "magnifyingglass")
                }
            } description: {
                Text(page.message(loaded: store.rows.count))
            } actions: {
                pageAction(page)
                    .buttonStyle(.borderedProminent)
                if isFiltering {
                    Button("Clear Search") {
                        searchInput = ""
                        session.searchQuery = SearchQuery()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .unsupportedTokens(let unsupported):
            VStack(spacing: 16) {
                ContentUnavailableView(
                    "This filter is not available for public records",
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text("Remove unsupported filters to see records.")
                )
                HStack(spacing: 8) {
                    ForEach(unsupported, id: \.self) { token in
                        Button {
                            session.searchQuery.tokens.removeAll { $0 == token }
                        } label: {
                            HStack(spacing: 4) {
                                Text(tokenDescription(token))
                                Image(systemName: "xmark.circle.fill")
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .rows(let items):
            let sorted = items.sorted(by: session.sort)
            let timestampColumns = RecordTimestampProjection.columnNames(in: items)

            Table(sorted, selection: selectionBinding(items: items), sortOrder: $sortOrder) {
                TableColumn("Type", value: \.record.collection) { item in
                    Text(item.record.collection)
                        .onAppear {
                            // A filter can bring the last matching row into view on every keystroke.
                            if item.id == sorted.last?.id && page == .more && !isFiltering {
                                Task {
                                    guard !isFiltering else { return }
                                    await store.loadNextPage()
                                }
                            }
                        }
                }
                TableColumn("Record Key", value: \.record.rkey) { item in
                    Text(item.record.rkey)
                        .font(.system(.body, design: .monospaced))
                }
                TableColumn("URI", value: \.record.uri) { item in
                    Text(item.record.uri)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.record.uri)
                }
                TableColumn("CID", value: \.record.cid) { item in
                    Text(item.record.cid)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.record.cid)
                }
                TableColumnForEach(timestampColumns, id: \.self) { fieldName in
                    TableColumn(fieldName) { item in
                        if let field = item.timestampFields.first(where: { $0.field == fieldName }) {
                            Text(field.date, format: .dateTime.month(.abbreviated).day().year().hour().minute())
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(field.sourceValue)
                        }
                    }
                }
            }
            .tableStyle(.inset(alternatesRowBackgrounds: false))
            .contextMenu(forSelectionType: PublicRecordItem.ID.self) { selection in
                if selection.count == 1,
                   let selectedID = selection.first,
                   let item = sorted.first(where: { $0.id == selectedID }) {
                    Button {
                        RecordCopyAction.copyRecordURI(item.record)
                    } label: {
                        Label("Copy at:// URI", systemImage: "link")
                    }
                    Button {
                        RecordCopyAction.copyRecordCID(item.record)
                    } label: {
                        Label("Copy CID", systemImage: "doc.on.doc")
                    }
                    Button {
                        RecordCopyAction.copyRecordJSON(item.record)
                    } label: {
                        Label("Copy JSON", systemImage: "curlybraces")
                    }
                    if writableAccount != nil {
                        Divider()
                        Button {
                            activateStudioSession(.forEditing(record: item.record))
                        } label: {
                            Label("Edit Record", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            recordPendingDelete = item.record
                        } label: {
                            Label("Delete Record…", systemImage: "trash")
                        }
                    }
                }
            } primaryAction: { selection in
                guard writableAccount != nil,
                      selection.count == 1,
                      let selectedID = selection.first,
                      let item = sorted.first(where: { $0.id == selectedID }) else {
                    return
                }
                activateStudioSession(.forEditing(record: item.record))
            }
            if isFiltering || (page != .end && page != .stale) {
                Divider()
                HStack(spacing: 10) {
                    if isFiltering {
                        Text("\(items.count) of \(store.rows.count) shown")
                            .monospacedDigit()
                    }
                    if page == .retry {
                        Text("Page unavailable")
                    }
                    pageAction(page)
                        .buttonStyle(.bordered)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
            }
        }
    }

    @ViewBuilder
    private func pageAction(_ page: RecordPageStatus) -> some View {
        switch page {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel("Loading records")
        case .retry:
            Button("Retry Page") { Task { await store.retryFailedPage() } }
        case .more:
            Button("Load More") { Task { await store.loadNextPage() } }
        case .stale, .end:
            EmptyView()
        }
    }

    private func selectionBinding(items: [PublicRecordItem]) -> Binding<Set<PublicRecordItem.ID>> {
        Binding(
            get: {
                let visibleIDs = Set(items.map(\.id))
                return session.selectedItemIDs.intersection(visibleIDs)
            },
            set: { newSelectedIDs in
                let updated = PublicRecordPresentation.updatedSelection(
                    currentSelectedReferences: session.selectedReferences,
                    visibleItems: items,
                    newSelectedIDs: newSelectedIDs
                )
                session.replaceSelection(with: updated)
            }
        )
    }

    @ViewBuilder
    private func tokenView(_ token: SearchToken) -> some View {
        HStack(spacing: 4) {
            Text(tokenDescription(token))
        }
    }

    private func tokenDescription(_ token: SearchToken) -> String {
        switch token {
        case .source(let v): "source:\(v)"
        case .account(let v): "account:\(v)"
        case .space(let v): "space:\(v)"
        case .owner(let v): "owner:\(v)"
        case .collection(let v): "collection:\(v)"
        case .kind(let v): "kind:\(v)"
        case .mimeType(let v): "mime:\(v)"
        case .transferState(let v): "state:\(v)"
        case .verification(let v): "verification:\(v)"
        }
    }
}
