//
//  PrivateAppStateView.swift
//  ATProtoDrive
//

import AppKit
import SwiftUI

public struct PrivateAppStateView: View {
    public let accountDID: String
    public let refreshToken: Int

    @Environment(AccountStore.self) private var accountStore
    @State private var model: PrivateAppStateModel
    @State private var showRawJSON = false
    @State private var searchQuery = ""
    @State private var copiedJSON = false
    @FocusState private var isSearchFocused: Bool
    @State private var searchFocusTrigger = BrowserSearchFocusTrigger()

    public init(
        accountDID: String,
        refreshToken: Int = 0,
        service: PrivateAppStateService = PrivateAppStateService()
    ) {
        self.accountDID = accountDID
        self.refreshToken = refreshToken
        self._model = State(initialValue: PrivateAppStateModel(service: service))
    }

    public var body: some View {
        Group {
            if let account = accountStore.account(for: accountDID) {
                let result = model.result(for: account.id)
                let isLoading = model.isLoading(for: account.id)

                VStack(spacing: 0) {
                    providerToolbar(account: account, result: result, isLoading: isLoading)
                    Divider()
                    contentArea(account: account, result: result, isLoading: isLoading)
                }
                .background(Color(NSColor.windowBackgroundColor))
                .navigationTitle("Private App State")
                .task(id: "\(account.id)-\(refreshToken)") {
                    await model.load(account: account)
                }
                .onChange(of: accountDID) { _, _ in
                    copiedJSON = false
                    searchQuery = ""
                }
            } else {
                ContentUnavailableView(
                    "Account Disconnected",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("This account is no longer connected to ATProtoDrive.")
                )
                .navigationTitle("Private App State")
            }
        }
    }

    // MARK: - Compact Hairline Toolbar

    @ViewBuilder
    private func providerToolbar(
        account: AccountStore.Account,
        result: PrivateAppStateResult?,
        isLoading: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(PrivateAppStateService.providerTitle)
                        .font(.headline)
                    Text("Read Only")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 8) {
                    Text(PrivateAppStateService.providerID)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    if let checkedAt = model.checkedAt(for: account.id) {
                        Text("· Checked \(checkedAt.formatted(date: .omitted, time: .shortened))")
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
                .frame(width: 168)

                Button {
                    copyToClipboard(rawJSON)
                    copiedJSON = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedJSON = false
                    }
                } label: {
                    Label(
                        copiedJSON ? "Copied" : "Copy JSON",
                        systemImage: copiedJSON ? "checkmark" : "doc.on.doc"
                    )
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(Color.accentColor)
                .help("Copy pretty-printed preferences JSON")
            }

            Button {
                Task {
                    await model.load(account: account)
                }
            } label: {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(Color.accentColor)
            .disabled(isLoading)
            .help("Refresh private app state")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField("Filter keys or values", text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.body)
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
        .background(.quaternary.opacity(0.65), in: .capsule)
        .overlay(
            Capsule()
                .strokeBorder(isSearchFocused ? Color.accentColor : .clear, lineWidth: 2)
        )
        .focusedSceneValue(\.browserFocusSearchAction, searchFocusTrigger.action)
        .onChange(of: searchFocusTrigger.request) { _, _ in
            isSearchFocused = true
        }
    }

    // MARK: - Content States

    @ViewBuilder
    private func contentArea(
        account: AccountStore.Account,
        result: PrivateAppStateResult?,
        isLoading: Bool
    ) -> some View {
        switch result {
        case nil:
            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Loading Bluesky preferences…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("Private App State", systemImage: "lock")
                } description: {
                    Text("Inspect read-only Bluesky preferences stored for this account.")
                } actions: {
                    Button("Load Preferences") {
                        Task { await model.load(account: account) }
                    }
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
            ContentUnavailableView {
                Label("Not Supported on This Server", systemImage: "lock.slash")
            } description: {
                VStack(spacing: 8) {
                    Text(reason)
                    Text("Private App State reads are strictly read-only and authenticated against your account’s server. ATProtoDrive never falls back to unauthenticated public endpoints.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: 460)
            } actions: {
                Button("Check Again") {
                    Task { await model.load(account: account) }
                }
                .buttonStyle(.bordered)
                .disabled(isLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

        case .failed(let message):
            ContentUnavailableView {
                Label("Couldn’t Load Private App State", systemImage: "exclamationmark.triangle.fill")
            } description: {
                Text(message)
                    .frame(maxWidth: 460)
            } actions: {
                Button("Retry") {
                    Task { await model.load(account: account) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Flat Hairline Structured List

    @ViewBuilder
    private func structuredPreferencesView(items: [PreferenceSummaryItem]) -> some View {
        let query = PrivateAppStateFilter.normalizedQuery(searchQuery)
        let filteredItems = PrivateAppStateFilter.filterItems(items, query: query)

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
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        if query.isEmpty {
                            Text("\(items.count) preference \(items.count == 1 ? "entry" : "entries")")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("\(filteredItems.count) of \(items.count) \(items.count == 1 ? "entry" : "entries") matching “\(query)”")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }

                        Spacer()

                        Button("Inspect Raw JSON") {
                            showRawJSON = true
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(.vertical, 8)

                    Divider()

                    ForEach(filteredItems) { item in
                        PreferenceHairlineRow(item: item, highlightQuery: query)
                        Divider()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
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
                        .foregroundStyle(filtered.totalMatches > 0 ? Color.accentColor : Color.secondary)
                        .monospacedDigit()
                }
                Spacer()
                Text("Read Only")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)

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
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered.lines) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text("\(line.lineNumber)")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                                    .frame(width: 40, alignment: .trailing)

                                Text(highlightedAttributedLine(line.text, query: query))
                                    .font(.system(.body, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func highlightedAttributedLine(_ text: String, query: String) -> AttributedString {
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
                attributed[attrStart ..< attrEnd].backgroundColor = Color.accentColor.opacity(0.28)
                attributed[attrStart ..< attrEnd].foregroundColor = .primary
            }
            searchStart = range.upperBound
        }
        return attributed
    }

    private func copyToClipboard(_ value: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(value, forType: .string)
    }
}

private struct PreferenceHairlineRow: View {
    let item: PreferenceSummaryItem
    let highlightQuery: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: item.symbolName)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)

                        Text(item.typeIdentifier)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }

                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button(isExpanded ? "Hide JSON" : "JSON") {
                    isExpanded.toggle()
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }
            .frame(minHeight: 38)

            if !item.details.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(item.details.enumerated()), id: \.offset) { _, detail in
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.leading, 30)
            }

            if isExpanded {
                ScrollView(.horizontal) {
                    Text(item.rawItemJSON)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.vertical, 6)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 4))
                .padding(.leading, 30)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
    }
}
