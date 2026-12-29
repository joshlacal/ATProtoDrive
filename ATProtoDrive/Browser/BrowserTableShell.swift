import SwiftUI

public struct InlineErrorBanner: View {
    public let message: String
    public let actionTitle: String
    public let retry: (() -> Void)?

    public init(
        message: String,
        actionTitle: String = "Retry",
        retry: (() -> Void)? = nil
    ) {
        self.message = message
        self.actionTitle = actionTitle
        self.retry = retry
    }

    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.callout)
                .foregroundStyle(DriveTheme.conflictAmber)
            Text(message)
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            if let retry {
                Button(actionTitle) {
                    retry()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 9)
        .background(DriveTheme.conflictAmber.opacity(0.09))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(DriveTheme.hairlineDivider)
                .frame(height: 1)
                .accessibilityHidden(true)
        }
    }
}

public struct UnavailableStateView: View {
    public let failure: BrowserFailure
    public let retry: (() -> Void)?

    public init(failure: BrowserFailure, retry: (() -> Void)? = nil) {
        self.failure = failure
        self.retry = retry
    }

    public var body: some View {
        ContentUnavailableView {
            Label("Unavailable", systemImage: "exclamationmark.triangle")
        } description: {
            Text(failure.localizedDescription)
        } actions: {
            if let retry {
                Button("Try Again") {
                    retry()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DriveTheme.workspaceCanvas)
    }
}

public struct BrowserTableShell<T: Sendable, Content: View>: View {
    public let state: LoadState<T>
    public let retry: (() -> Void)?
    @ViewBuilder public let content: (T) -> Content

    public init(
        state: LoadState<T>,
        retry: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (T) -> Content
    ) {
        self.state = state
        self.retry = retry
        self.content = content
    }

    public var body: some View {
        switch state {
        case .idle, .loading(previous: nil):
            ProgressView("Loading repository…")
                .controlSize(.regular)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DriveTheme.workspaceCanvas)
        case .loaded(let snapshot):
            content(snapshot)
        case .loading(previous: let snapshot?):
            content(snapshot)
                .overlay(alignment: .topTrailing) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Refreshing…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                    )
                    .padding(12)
                }
        case .failed(previous: let snapshot?, failure: let failure):
            content(snapshot)
                .safeAreaInset(edge: .top, spacing: 0) {
                    InlineErrorBanner(message: failure.localizedDescription, actionTitle: "Retry", retry: retry)
                }
        case .failed(previous: nil, failure: let failure):
            UnavailableStateView(failure: failure, retry: retry)
        }
    }
}
