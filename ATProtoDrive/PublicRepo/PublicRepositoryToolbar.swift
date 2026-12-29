import AppKit
import SwiftUI

/// Canonical two-row toolbar for public AT Protocol repository views (Collections, Records, Public Files),
/// matching the visual rhythm and density of `DriveWorkspace.fileToolbar` without stacked header bars.
///
/// - Row 1: Repository handle + SF Mono DID subtitle + PDS host badge on the left;
///   Records / Public Files segmented switcher + optional capsule search field on the right.
/// - Row 2: Breadcrumb trail on the left; contextual filter, sort, owner actions, or layout toggles on the right.
public struct PublicRepositoryToolbar<TrailingRow2: View>: View {
    @Bindable var session: BrowserSession
    let repository: ResolvedRepository
    let destination: RepositoryBrowserDestination
    let currentCollection: String?
    let searchText: Binding<String>?
    let searchPrompt: String
    let isSearchFocused: FocusState<Bool>.Binding?
    let onClearSearch: (() -> Void)?
    let onSubmitSearch: (() -> Void)?
    let trailingRow2: TrailingRow2

    @State private var isCompact = false
    @State private var copiedDID = false

    public init(
        session: BrowserSession,
        repository: ResolvedRepository,
        destination: RepositoryBrowserDestination,
        currentCollection: String? = nil,
        searchText: Binding<String>? = nil,
        searchPrompt: String = "Search",
        isSearchFocused: FocusState<Bool>.Binding? = nil,
        onClearSearch: (() -> Void)? = nil,
        onSubmitSearch: (() -> Void)? = nil,
        @ViewBuilder trailingRow2: () -> TrailingRow2
    ) {
        self.session = session
        self.repository = repository
        self.destination = destination
        self.currentCollection = currentCollection
        self.searchText = searchText
        self.searchPrompt = searchPrompt
        self.isSearchFocused = isSearchFocused
        self.onClearSearch = onClearSearch
        self.onSubmitSearch = onSubmitSearch
        self.trailingRow2 = trailingRow2()
    }

    public var body: some View {
        VStack(spacing: 10) {
            rowOne
            rowTwo
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, DriveTheme.Spacing.toolbarVertical)
        .background(DriveTheme.workspaceCanvas)
        .onGeometryChange(for: Bool.self) { $0.size.width < 680 } action: { isCompact = $0 }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }

    private var rowOne: some View {
        HStack(spacing: isCompact ? 8 : 12) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(repository.handle ?? repository.did)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if repository.handleIsCorrect == false {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .help("Handle verification mismatch: declared handle may not resolve to this DID.")
                        }
                    }
                    HStack(spacing: 6) {
                        Text(repository.did)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(repository.did, forType: .string)
                            copiedDID = true
                            let targetDID = repository.did
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                if repository.did == targetDID {
                                    copiedDID = false
                                }
                            }
                        } label: {
                            Image(systemName: copiedDID ? "checkmark" : "doc.on.doc")
                                .font(.caption2)
                                .foregroundStyle(copiedDID ? DriveTheme.encryptedGreen : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(copiedDID ? "Copied DID" : "Copy repository DID")
                        .accessibilityLabel("Copy repository DID")
                        if !isCompact, let host = repository.pdsURL.host(), !host.isEmpty {
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                            Text(host)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help("PDS: \(repository.pdsURL.absoluteString)")
                        }
                    }
                }
            }
            .frame(minWidth: 120, alignment: .leading)

            Spacer(minLength: 8)

            Picker("Repository content", selection: Binding(
                get: { session.path?.repositoryDestination ?? destination },
                set: { next in
                    navigateDestination(next)
                }
            )) {
                Text("Records").tag(RepositoryBrowserDestination.records)
                Text("Public Files").tag(RepositoryBrowserDestination.files)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: isCompact ? 164 : 196)

            if let searchText {
                capsuleSearchField(text: searchText)
            }
        }
        .controlSize(isCompact ? .small : .regular)
    }

    private var rowTwo: some View {
        HStack(spacing: 8) {
            breadcrumbTrail
            Spacer(minLength: 4)
            trailingRow2
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func capsuleSearchField(text: Binding<String>) -> some View {
        let focused = isSearchFocused?.wrappedValue ?? false
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .font(.callout)
            searchTextField(text: text)
                .textFieldStyle(.plain)
                .onSubmit { onSubmitSearch?() }
                .onExitCommand {
                    if let onClearSearch {
                        onClearSearch()
                    } else {
                        text.wrappedValue = ""
                    }
                    isSearchFocused?.wrappedValue = false
                }
            if !text.wrappedValue.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") {
                    if let onClearSearch {
                        onClearSearch()
                    } else {
                        text.wrappedValue = ""
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .frame(minWidth: 120, idealWidth: 212, maxWidth: 260)
        .background(DriveTheme.elevatedControlFill, in: .capsule)
        .overlay(
            Capsule().strokeBorder(
                focused ? DriveTheme.systemAccent : DriveTheme.hairlineDivider.opacity(0.6),
                lineWidth: focused ? 2 : 1
            )
        )
    }

    @ViewBuilder
    private func searchTextField(text: Binding<String>) -> some View {
        if let isSearchFocused {
            TextField(searchPrompt, text: text)
                .focused(isSearchFocused)
        } else {
            TextField(searchPrompt, text: text)
        }
    }

    private var breadcrumbTrail: some View {
        HStack(spacing: 6) {
            Button {
                navigateDestination(.records)
            } label: {
                Text(repository.handle ?? repository.did)
                    .font(.headline)
                    .foregroundStyle(currentCollection == nil && destination == .records ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)

            if destination == .files {
                Text("Public Files")
                    .font(.headline)
                    .lineLimit(1)
            } else {
                Button {
                    navigateDestination(.records)
                } label: {
                    Text("Public Records")
                        .font(.headline)
                        .foregroundStyle(currentCollection == nil ? .primary : .secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)

                if let currentCollection {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)

                    Text(KnownCollectionNames.title(for: currentCollection) ?? currentCollection)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(currentCollection)
                }
            }
        }
    }

    private func navigateDestination(_ target: RepositoryBrowserDestination) {
        guard let currentSource = session.selectedSource else { return }
        let source: BrowserSource
        if case .account(let did, _) = currentSource {
            source = .account(did: did, destination: target == .files ? .publicBlobs : .publicRecords)
        } else {
            source = currentSource
        }
        session.navigate(to: BrowserPath(
            source: source,
            components: [.repository(repository.scope)],
            repositoryDestination: target
        ))
    }
}

public extension PublicRepositoryToolbar where TrailingRow2 == EmptyView {
    init(
        session: BrowserSession,
        repository: ResolvedRepository,
        destination: RepositoryBrowserDestination,
        currentCollection: String? = nil,
        searchText: Binding<String>? = nil,
        searchPrompt: String = "Search",
        isSearchFocused: FocusState<Bool>.Binding? = nil,
        onClearSearch: (() -> Void)? = nil,
        onSubmitSearch: (() -> Void)? = nil
    ) {
        self.init(
            session: session,
            repository: repository,
            destination: destination,
            currentCollection: currentCollection,
            searchText: searchText,
            searchPrompt: searchPrompt,
            isSearchFocused: isSearchFocused,
            onClearSearch: onClearSearch,
            onSubmitSearch: onSubmitSearch
        ) {
            EmptyView()
        }
    }
}
