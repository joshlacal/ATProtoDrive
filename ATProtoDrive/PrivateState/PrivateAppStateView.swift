//
//  PrivateAppStateView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI

@MainActor @Observable
private final class PrivateAppStateFind {
    private(set) var request = 0
    @ObservationIgnored lazy var action = BrowserFocusSearchAction { [weak self] in
        self?.request &+= 1
    }
}

public struct PrivateAppStateView: View {
    public let accountDID: String
    public let refreshToken: Int

    @Environment(AccountStore.self) private var accountStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var model: PrivateAppStateModel
    @State private var find = PrivateAppStateFind()
    @State private var showRawJSON = false
    @State private var searchQuery = ""
    @State private var copiedJSON = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var expandedItemIDs = Set<String>()
    @FocusState private var isSearchFocused: Bool
    @State private var searchFocusTrigger = BrowserSearchFocusTrigger()

    #if DEBUG
    private let previewResultOverride: PrivateAppStateResult?
    private let previewCheckedAtOverride: Date?
    #endif

    public init(
        accountDID: String,
        refreshToken: Int = 0,
        service: PrivateAppStateService = PrivateAppStateService()
    ) {
        self.accountDID = accountDID
        self.refreshToken = refreshToken
        self._model = State(initialValue: PrivateAppStateModel(service: service))
        #if DEBUG
        self.previewResultOverride = nil
        self.previewCheckedAtOverride = nil
        #endif
    }

    #if DEBUG
    init(
        accountDID: String,
        previewResult: PrivateAppStateResult,
        checkedAt: Date = Date(),
        initialSearch: String = "",
        initialShowRawJSON: Bool = false,
        initialExpandedIDs: Set<String> = []
    ) {
        self.accountDID = accountDID
        self.refreshToken = 0
        self._model = State(initialValue: PrivateAppStateModel())
        self.previewResultOverride = previewResult
        self.previewCheckedAtOverride = checkedAt
        _searchQuery = State(initialValue: initialSearch)
        _showRawJSON = State(initialValue: initialShowRawJSON)
        _expandedItemIDs = State(initialValue: initialExpandedIDs)
    }
    #endif

    public var body: some View {
        Group {
            #if DEBUG
            if let previewResultOverride {
                VStack(spacing: 0) {
                    providerToolbar(
                        checkedAt: previewCheckedAtOverride,
                        result: previewResultOverride,
                        isLoading: false,
                        onRefresh: {}
                    )
                    Divider()
                    contentArea(
                        result: previewResultOverride,
                        isLoading: false,
                        onRefresh: {}
                    )
                }
                .background(DriveTheme.workspaceCanvas)
                .navigationTitle("Private App State")
            } else {
                liveBody
            }
            #else
            liveBody
            #endif
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    @ViewBuilder
    private var liveBody: some View {
        if let account = accountStore.account(for: accountDID) {
            let result = model.result(for: account.id)
            let isLoading = model.isLoading(for: account.id)

            VStack(spacing: 0) {
                providerToolbar(
                    checkedAt: model.checkedAt(for: account.id),
                    result: result,
                    isLoading: isLoading,
                    onRefresh: {
                        Task { await model.load(account: account) }
                    }
                )
                Divider()
                contentArea(
                    result: result,
                    isLoading: isLoading,
                    onRefresh: {
                        Task { await model.load(account: account) }
                    }
                )
            }
            .background(DriveTheme.workspaceCanvas)
            .navigationTitle("Private App State")
            .task(id: "\(account.id)-\(refreshToken)") {
                await model.load(account: account)
            }
            .onChange(of: accountDID) { _, _ in
                copiedJSON = false
                copyResetTask?.cancel()
                searchQuery = ""
                expandedItemIDs = []
            }
        } else {
            ContentUnavailableView(
                "Account Disconnected",
                systemImage: "person.crop.circle.badge.exclamationmark",
                description: Text("This account is no longer connected to ATProtoDrive.")
            )
            .background(DriveTheme.workspaceCanvas)
            .navigationTitle("Private App State")
        }
    }

    // MARK: - Compact Hairline Toolbar

    @ViewBuilder
    private func providerToolbar(
        checkedAt: Date?,
        result: PrivateAppStateResult?,
        isLoading: Bool,
        onRefresh: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "lock.shield.fill")
                .font(.title3)
                .foregroundStyle(DriveTheme.vaultIndigoGradient)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 8) {
                    Text(PrivateAppStateService.providerTitle)
                        .font(.headline)

                    Text("Read Only")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DriveTheme.elevatedControlFill, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                        )
                }

                HStack(spacing: 6) {
                    Text(PrivateAppStateService.providerID)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    if let checkedAt {
                        Text("·").foregroundStyle(.tertiary)
                        Text("Checked \(checkedAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            if case .loaded(_, let rawJSON) = result {
                searchField

                Picker("View Mode", selection: $showRawJSON) {
                    Text("Structured").tag(false)
                    Text("Raw JSON").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 172)

                Button {
                    copyToClipboard(rawJSON)
                    copiedJSON = true
                    copyResetTask?.cancel()
                    copyResetTask = Task {
                        try? await Task.sleep(for: .seconds(1.8))
                        guard !Task.isCancelled else { return }
                        copiedJSON = false
                    }
                } label: {
                    Label(
                        copiedJSON ? "Copied" : "Copy JSON",
                        systemImage: copiedJSON ? "checkmark" : "doc.on.doc"
                    )
                    .foregroundStyle(copiedJSON ? DriveTheme.encryptedGreen : DriveTheme.systemAccent)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Copy pretty-printed preferences JSON")
            }

            Button(action: onRefresh) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(DriveTheme.systemAccent)
            .disabled(isLoading)
            .help("Refresh private app state")
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .focusedSceneValue(\.browserFocusSearchAction, find.action)
        .onChange(of: find.request) { isSearchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Filter keys or values", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isSearchFocused)
                .accessibilityIdentifier("privateState.search")
                .onExitCommand {
                    searchQuery = ""
                    isSearchFocused = false
                }

            if !searchQuery.isEmpty {
                Button("Clear Filter", systemImage: "xmark.circle.fill") {
                    searchQuery = ""
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .frame(minWidth: 140, idealWidth: 212, maxWidth: 260)
        .background(DriveTheme.elevatedControlFill, in: .capsule)
        .overlay(
            Capsule()
                .strokeBorder(isSearchFocused ? DriveTheme.systemAccent : .clear, lineWidth: 2)
        )
        .focusedSceneValue(\.browserFocusSearchAction, searchFocusTrigger.action)
        .onChange(of: searchFocusTrigger.request) { _, _ in
            isSearchFocused = true
        }
    }

    // MARK: - Content States

    @ViewBuilder
    private func contentArea(
        result: PrivateAppStateResult?,
        isLoading: Bool,
        onRefresh: @escaping () -> Void
    ) -> some View {
        switch result {
        case nil:
            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Loading Bluesky preferences…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Private App State", systemImage: "lock.shield")
                } description: {
                    Text("Inspect read-only Bluesky preferences stored for this account.")
                } actions: {
                    Button("Load Preferences", action: onRefresh)
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

        case .loaded(let items, let rawJSON):
            if showRawJSON {
                rawJSONInspector(rawJSON: rawJSON, itemCount: items.count)
            } else {
                structuredPreferencesView(items: items)
            }

        case .unsupported(let reason):
            unsupportedServerPanel(reason: reason, isLoading: isLoading, onRefresh: onRefresh)

        case .failed(let message):
            failedLoadPanel(message: message, isLoading: isLoading, onRetry: onRefresh)
        }
    }

    private func unsupportedServerPanel(
        reason: String,
        isLoading: Bool,
        onRefresh: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(DriveTheme.conflictAmber.opacity(0.12))
                    .frame(width: 56, height: 56)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(DriveTheme.conflictAmber.opacity(0.32), lineWidth: 1)
                    )
                Image(systemName: "lock.slash.fill")
                    .font(.title.weight(.semibold))
                    .foregroundStyle(DriveTheme.conflictAmber)
            }
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Not Supported on This Server")
                    .font(.title2.bold())
                Text(PrivateAppStateService.providerID)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(DriveTheme.elevatedControlFill, in: Capsule())
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(reason)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                Label(
                    "Strictly read-only and authenticated against your account’s server. ATProtoDrive never falls back to unauthenticated public endpoints.",
                    systemImage: "checkmark.shield"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: 460, alignment: .leading)
            .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )

            Button("Check Again", action: onRefresh)
                .buttonStyle(.bordered)
                .disabled(isLoading)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func failedLoadPanel(
        message: String,
        isLoading: Bool,
        onRetry: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(DriveTheme.destructiveRed.opacity(0.12))
                    .frame(width: 56, height: 56)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(DriveTheme.destructiveRed.opacity(0.32), lineWidth: 1)
                    )
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title.weight(.semibold))
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
            .accessibilityHidden(true)

            Text("Couldn’t Load Private App State")
                .font(.title2.bold())

            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .padding(14)
                .frame(maxWidth: 460)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

            Button("Retry", action: onRetry)
                .buttonStyle(.borderedProminent)
                .disabled(isLoading)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Structured Cards View

    @ViewBuilder
    private func structuredPreferencesView(items: [PreferenceSummaryItem]) -> some View {
        let query = PrivateAppStateFilter.normalizedQuery(searchQuery)
        let filteredItems = PrivateAppStateFilter.filterItems(items, query: query)
        let filteredIDs = Set(filteredItems.map(\.id))
        let allExpanded = !filteredIDs.isEmpty && filteredIDs.isSubset(of: expandedItemIDs)

        if items.isEmpty {
            ContentUnavailableView(
                "No Preferences Stored",
                systemImage: "tray",
                description: Text("The server returned an empty preferences array for this account.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredItems.isEmpty {
            ContentUnavailableView {
                Label("No Matching Preferences", systemImage: "magnifyingglass")
            } description: {
                Text("No preference keys or values matched “\(query)”.")
            } actions: {
                Button("Clear Filter") {
                    searchQuery = ""
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        if query.isEmpty {
                            Text("\(items.count) preference \(items.count == 1 ? "entry" : "entries")")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("\(filteredItems.count) of \(items.count) \(items.count == 1 ? "entry" : "entries") matching “\(query)”")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.systemAccent)
                                .monospacedDigit()
                        }

                        Spacer()

                        Button(allExpanded ? "Collapse All JSON" : "Expand All JSON") {
                            let update = {
                                if allExpanded {
                                    expandedItemIDs.subtract(filteredIDs)
                                } else {
                                    expandedItemIDs.formUnion(filteredIDs)
                                }
                            }
                            if reduceMotion { update() } else { withAnimation(.easeInOut(duration: 0.16), update) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                        Button("Inspect Raw JSON") {
                            showRawJSON = true
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(DriveTheme.systemAccent)
                    }
                    .padding(.bottom, 2)

                    ForEach(filteredItems) { item in
                        PreferenceStructuredCard(
                            item: item,
                            highlightQuery: query,
                            isExpanded: Binding(
                                get: { expandedItemIDs.contains(item.id) },
                                set: { expanded in
                                    let mutate = {
                                        if expanded {
                                            expandedItemIDs.insert(item.id)
                                        } else {
                                            expandedItemIDs.remove(item.id)
                                        }
                                    }
                                    if reduceMotion { mutate() } else { withAnimation(.easeInOut(duration: 0.16), mutate) }
                                }
                            ),
                            onCopyItemJSON: { copyToClipboard(item.rawItemJSON) }
                        )
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }

    // MARK: - Searchable Raw JSON Inspector

    @ViewBuilder
    private func rawJSONInspector(rawJSON: String, itemCount: Int) -> some View {
        let query = PrivateAppStateFilter.normalizedQuery(searchQuery)
        let filtered = PrivateAppStateFilter.filterJSONLines(rawJSON, query: query)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if query.isEmpty {
                    Text("Raw Preferences JSON · \(itemCount) \(itemCount == 1 ? "item" : "items") · \(filtered.lines.count) lines")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text("\(filtered.totalMatches) \(filtered.totalMatches == 1 ? "match" : "matches") across \(filtered.lines.count) \(filtered.lines.count == 1 ? "line" : "lines")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(filtered.totalMatches > 0 ? DriveTheme.systemAccent : Color.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text("Read Only")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
            .padding(.vertical, 8)
            .background(DriveTheme.subtleSurfaceFill)

            Divider()

            if !query.isEmpty && filtered.lines.isEmpty {
                ContentUnavailableView {
                    Label("No JSON Matches", systemImage: "magnifyingglass")
                } description: {
                    Text("No lines in the raw preferences JSON matched “\(query)”.")
                } actions: {
                    Button("Clear Filter") {
                        searchQuery = ""
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered.lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text("\(line.lineNumber)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                                    .frame(width: 44, alignment: .trailing)
                                    .padding(.trailing, 10)

                                Rectangle()
                                    .fill(DriveTheme.hairlineDivider)
                                    .frame(width: 1)
                                    .padding(.trailing, 12)

                                Text(PrivateAppStateHighlighter.highlight(line.text, query: query))
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

private enum PrivateAppStateHighlighter {
    static func highlight(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        guard !query.isEmpty else { return attributed }

        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(
                of: query,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart ..< text.endIndex
              ) {
            if let attrStart = AttributedString.Index(range.lowerBound, within: attributed),
               let attrEnd = AttributedString.Index(range.upperBound, within: attributed) {
                attributed[attrStart ..< attrEnd].backgroundColor = DriveTheme.systemAccent.opacity(0.24)
                attributed[attrStart ..< attrEnd].foregroundColor = .primary
            }
            searchStart = range.upperBound
        }
        return attributed
    }
}

private struct PreferenceStructuredCard: View {
    let item: PreferenceSummaryItem
    let highlightQuery: String
    @Binding var isExpanded: Bool
    let onCopyItemJSON: () -> Void

    @State private var copiedItem = false
    @State private var copyTask: Task<Void, Never>?
    @State private var isHovered = false

    private var hasHiddenJSONMatch: Bool {
        guard !highlightQuery.isEmpty, !isExpanded else { return false }
        let matchedVisible = item.title.localizedStandardContains(highlightQuery)
            || item.typeIdentifier.localizedStandardContains(highlightQuery)
            || item.subtitle.localizedStandardContains(highlightQuery)
            || item.details.contains(where: { $0.localizedStandardContains(highlightQuery) })
        return !matchedVisible && item.rawItemJSON.localizedStandardContains(highlightQuery)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .fill(DriveTheme.elevatedControlFill)
                        .frame(width: 28, height: 28)
                    Image(systemName: item.symbolName)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(PrivateAppStateHighlighter.highlight(item.title, query: highlightQuery))
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)

                        Text(PrivateAppStateHighlighter.highlight(item.typeIdentifier, query: highlightQuery))
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }

                    Text(PrivateAppStateHighlighter.highlight(item.subtitle, query: highlightQuery))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 8)

                if hasHiddenJSONMatch {
                    Text("Match in JSON")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(DriveTheme.systemAccent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DriveTheme.selectionFill, in: Capsule())
                }

                Button {
                    onCopyItemJSON()
                    copiedItem = true
                    copyTask?.cancel()
                    copyTask = Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        guard !Task.isCancelled else { return }
                        copiedItem = false
                    }
                } label: {
                    Image(systemName: copiedItem ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copiedItem ? DriveTheme.encryptedGreen : .secondary)
                }
                .buttonStyle(.borderless)
                .help("Copy this preference’s JSON")
                .accessibilityLabel("Copy JSON for \(item.title)")

                Button {
                    isExpanded.toggle()
                } label: {
                    Label(
                        isExpanded ? "Hide JSON" : "JSON",
                        systemImage: isExpanded ? "chevron.up" : "chevron.down"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !item.details.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(item.details.enumerated()), id: \.offset) { _, detail in
                        Text(PrivateAppStateHighlighter.highlight(detail, query: highlightQuery))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 38)
            }

            if isExpanded {
                ScrollView(.horizontal) {
                    Text(PrivateAppStateHighlighter.highlight(item.rawItemJSON, query: highlightQuery))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.vertical, 8)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
                .padding(.leading, 38)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            isHovered ? DriveTheme.hoverFill : DriveTheme.subtleSurfaceFill,
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
        .onDisappear {
            copyTask?.cancel()
            copyTask = nil
        }
    }
}
