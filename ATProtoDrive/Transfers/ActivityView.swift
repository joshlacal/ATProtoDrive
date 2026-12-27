import AppKit
import SwiftUI

public enum ActivityFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case active = "Active"
    case completed = "Completed"
    case attention = "Needs Attention"
    case cancelled = "Cancelled"

    public var id: String { rawValue }

    fileprivate init(state: TransferState) {
        switch state {
        case .failed, .interrupted: self = .attention
        case .cancelled: self = .cancelled
        case .completed: self = .completed
        case .queued, .discovering, .waitingForPermission, .running, .verifying: self = .active
        }
    }

    public func matches(_ job: TransferJobRecord) -> Bool {
        self == .all || self == ActivityFilter(state: job.state)
    }
}

/// Counts in the picker reflect the query. The queue summary always covers every transfer.
struct ActivityResults {
    let jobs: [TransferJobRecord]
    let query: String
    let counts: [ActivityFilter: Int]
    let active: Int
    let attention: Int

    init(_ jobs: [TransferJobRecord], search: String, filter: ActivityFilter) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var counts = Dictionary(uniqueKeysWithValues: ActivityFilter.allCases.map { ($0, 0) })
        var visible: [TransferJobRecord] = []
        var active = 0, attention = 0
        for job in jobs {
            let status = ActivityFilter(state: job.state)
            if status == .active { active += 1 }
            if status == .attention { attention += 1 }
            guard query.isEmpty || job.title.localizedStandardContains(query)
                || job.subtitle?.localizedStandardContains(query) == true
                || job.errorMessage?.localizedStandardContains(query) == true
                || job.kind.displayLabel.localizedStandardContains(query) else { continue }
            counts[.all, default: 0] += 1
            counts[status, default: 0] += 1
            if filter == .all || filter == status { visible.append(job) }
        }
        self.query = query
        self.jobs = visible
        self.counts = counts
        self.active = active
        self.attention = attention
    }
}

/// Updating progress should not republish a new Find command to the scene.
@MainActor @Observable
final class ActivityFind {
    private(set) var request = 0
    @ObservationIgnored lazy var action = BrowserFocusSearchAction { [weak self] in
        self?.request &+= 1
    }
}

extension TransferJobRecord {
    func missingAccount(in connected: Set<String>?) -> Bool {
        guard let connected else { return false }
        return !requiredAccountDIDs.isSubset(of: connected)
    }

    /// Bytes received can round to 100% before verification or publication.
    func activityProgress(isPublishing: Bool) -> Double? {
        guard let fraction = fractionCompleted else { return nil }
        if kind == .blobDownload, isPublishing || (fraction * 100).rounded() == 100 { return nil }
        return fraction
    }

    /// Older downloads recorded the proposed Save panel path before verification.
    /// Even if a file exists there, it may belong to an earlier operation.
    var activityDestinationPath: String? {
        guard kind != .blobDownload || state == .completed else { return nil }
        return destinationPath
    }

    /// Operations that need a fresh permission or a new app session cannot be retried in place.
    @MainActor
    func recoveryHint(canRetry: Bool, accountMissing: Bool = false) -> String? {
        guard !canRetry else { return nil }
        if kind == .blobDownload && state == .cancelled {
            return "To download again, select the files and choose a destination."
        }
        guard state == .failed || state == .interrupted else { return nil }
        if accountMissing || errorMessage == TransferQueue.accountRemovalInterruptionMessage {
            return "Reconnect the original account, then start the transfer again."
        }
        switch kind {
        case .blobDownload: return "Select the files again and choose a destination to restart the download."
        case .blobPreview: return "Open the file again to load its preview."
        case .backupExport: return "Open Backups and choose the operation again."
        case .recordAttachment: return "Open the record and select the attachment again."
        case .custom: return "Start the transfer again from its original location."
        }
    }
}

public struct ActivityView: View {
    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(TransferQueue.self) private var environmentQueue: TransferQueue?
    private let explicitQueue: TransferQueue?

    @State private var selectedFilter: ActivityFilter = .all
    @State private var find = ActivityFind()
    @State private var search = ""
    @State private var confirmingClear = false
    @FocusState private var searching: Bool

    public init(transferQueue: TransferQueue? = nil) {
        self.explicitQueue = transferQueue
    }

    private var queue: TransferQueue? {
        explicitQueue ?? environmentQueue
    }

    public var body: some View {
        Group {
            if let queue {
                activityContent(queue: queue)
            } else {
                ContentUnavailableView(
                    "Activity Unavailable",
                    systemImage: "arrow.left.arrow.right.circle",
                    description: Text("No transfer queue is attached to this window.")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Activity")
    }

    private func activityContent(queue: TransferQueue) -> some View {
        let results = ActivityResults(queue.jobs, search: search, filter: selectedFilter)
        let connected = accountStore.map { Set($0.accounts.map(\.id)) }

        return VStack(spacing: 0) {
            headerBar(queue: queue, results: results)
            Divider()
            if let persistenceError = queue.lastPersistenceError {
                InlineErrorBanner(
                    message: "Transfer history could not be saved: \(persistenceError)"
                )
            }
            if queue.jobs.isEmpty {
                ContentUnavailableView(
                    "No Transfers",
                    systemImage: "arrow.down.circle",
                    description: Text("File downloads, previews, and verified backups appear here with live progress and recovery status.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.jobs.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Transfers", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    if results.query.isEmpty {
                        Text("There are no transfers in “\(selectedFilter.rawValue)”.")
                    } else if results.counts[.all] == 0 {
                        Text("Try a different name, transfer type or error message.")
                    } else {
                        Text("Other statuses have results for “\(results.query)”.")
                    }
                } actions: {
                    if selectedFilter != .all && results.counts[.all] != 0 {
                        Button("Show All Statuses") { selectedFilter = .all }
                    }
                    if !results.query.isEmpty {
                        Button("Clear Search") { clearSearch() }
                    }
                    if selectedFilter != .all && results.counts[.all] == 0 {
                        Button("Show All Transfers") {
                            selectedFilter = .all
                            search = ""
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(results.jobs) { job in
                        let missing = job.missingAccount(in: connected)
                        let canRetry = job.state.isRetryable && !missing && queue.canRetry(jobID: job.id)
                        ActivityJobRow(
                            job: job,
                            isPublishing: queue.isPublishing(jobID: job.id),
                            canRetry: canRetry,
                            recoveryHint: job.recoveryHint(canRetry: canRetry, accountMissing: missing),
                            onCancel: { queue.cancel(jobID: job.id) },
                            onRetry: { queue.retry(jobID: job.id) },
                            onRevealInFinder: revealInFinder
                        )
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func headerBar(queue: TransferQueue, results: ActivityResults) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(results.active) active · \(results.attention) to review")
                        .font(.headline)
                        .monospacedDigit()
                    Group {
                        if selectedFilter == .all && results.query.isEmpty {
                            Text(queue.jobs.count == 1 ? "1 transfer" : "\(queue.jobs.count) transfers")
                        } else {
                            Text("\(results.jobs.count) of \(queue.jobs.count) transfers")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                searchField
            }
            HStack(spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    statusPicker(results).pickerStyle(.segmented).fixedSize()
                    statusPicker(results).pickerStyle(.menu)
                }
                Spacer(minLength: 0)
                Button("Clear Finished…") { confirmingClear = true }
                    .disabled(queue.jobs.count == results.active)
                    .fixedSize()
                    .confirmationDialog("Clear finished transfer history?", isPresented: $confirmingClear) {
                        Button("Clear Finished", role: .destructive) { queue.clearFinished() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes all finished transfers, including failed, interrupted and cancelled ones outside this view. You’ll lose their retry options. Files stay on disk.")
                    }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(.bar)
        .focusedSceneValue(\.browserFocusSearchAction, find.action)
        .onChange(of: find.request) { searching = true }
    }

    private func statusPicker(_ results: ActivityResults) -> some View {
        Picker("Transfer status", selection: $selectedFilter) {
            ForEach(ActivityFilter.allCases) { filter in
                Text("\(filter.rawValue) \(results.counts[filter, default: 0])").tag(filter)
            }
        }
        .labelsHidden()
        .accessibilityIdentifier("activity.status")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search transfers", text: $search)
                .textFieldStyle(.plain)
                .focused($searching)
                .accessibilityIdentifier("activity.search")
                .onExitCommand {
                    search = ""
                    searching = false
                }
            if !search.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") { clearSearch() }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 9)
        .frame(minWidth: 100, idealWidth: 212, maxWidth: 260)
        .background(.quaternary.opacity(0.65), in: .capsule)
        .overlay(Capsule().strokeBorder(searching ? Color.accentColor : .clear, lineWidth: 2))
    }

    private func clearSearch() {
        search = ""
        searching = true
    }

    private func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

private struct ActivityJobRow: View {
    let job: TransferJobRecord
    let isPublishing: Bool
    let canRetry: Bool
    let recoveryHint: String?
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRevealInFinder: (String) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: job.kind.symbolName)
                .font(.title3)
                .foregroundStyle(stateTint)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(job.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(job.title)
                    stateBadge.fixedSize()
                }

                if let subtitle = job.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }

                if job.state.isActive {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Progress for \(job.title)")
                }

                if let error = job.errorMessage, !error.isEmpty {
                    Text(error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = recoveryHint {
                    Text(hint)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        details.fixedSize()
                        Spacer(minLength: 0)
                        actionButtons.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        details
                        actionButtons
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var progressFraction: Double? {
        job.activityProgress(isPublishing: isPublishing)
    }

    private var details: some View {
        HStack(spacing: 8) {
            Text(job.kind.displayLabel)
            Text(job.updatedAt, format: .relative(presentation: .named))
            if let byteSummary = byteProgressLabel {
                Text(byteSummary).monospacedDigit()
            }
            if job.state.isActive, let fraction = progressFraction {
                Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private var stateBadge: some View {
        Label {
            Text(isPublishing ? "Finishing" : job.state.displayLabel)
        } icon: {
            Image(systemName: job.state.symbolName).foregroundStyle(stateTint)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(stateTint.opacity(0.14), in: Capsule())
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 6) {
            if job.state.isActive && !isPublishing {
                Button("Cancel") {
                    onCancel()
                }
                .accessibilityLabel("Cancel \(job.title)")
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if canRetry {
                Button("Retry") {
                    onRetry()
                }
                .accessibilityLabel("Retry \(job.title)")
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let destinationPath = job.activityDestinationPath, FileManager.default.fileExists(atPath: destinationPath) {
                Button("Reveal in Finder") {
                    onRevealInFinder(destinationPath)
                }
                .accessibilityLabel("Reveal \(job.title) in Finder")
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var byteProgressLabel: String? {
        if let totalBytes = job.totalBytes, totalBytes > 0 {
            let done = ByteCountFormatter.string(fromByteCount: job.bytesCompleted, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            if job.state == .completed {
                return total
            }
            return "\(done) of \(total)"
        }
        if job.bytesCompleted > 0 {
            return ByteCountFormatter.string(fromByteCount: job.bytesCompleted, countStyle: .file)
        }
        return nil
    }

    private var stateTint: Color {
        switch job.state {
        case .queued, .discovering:
            .secondary
        case .waitingForPermission, .interrupted:
            .orange
        case .running, .verifying:
            .accentColor
        case .completed:
            .green
        case .cancelled:
            .secondary
        case .failed:
            .red
        }
    }
}
