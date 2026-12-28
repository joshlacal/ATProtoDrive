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
        case .queued, .discovering, .waitingForPermission, .running, .paused, .verifying: self = .active
        }
    }

    public func matches(_ job: TransferJobRecord) -> Bool {
        self == .all || self == ActivityFilter(state: job.state)
    }
}

public enum ActivityAccountScope: Hashable, Sendable {
    case allAccounts
    case localOnly
    case account(String)

    public func matches(_ job: TransferJobRecord) -> Bool {
        switch self {
        case .allAccounts:
            return true
        case .localOnly:
            return job.requiredAccountDIDs.isEmpty
        case .account(let did):
            return job.requiredAccountDIDs.contains(did)
        }
    }
}

/// Counts in the picker reflect the account scope and search query.
struct ActivityResults {
    let jobs: [TransferJobRecord]
    let query: String
    let accountScope: ActivityAccountScope
    let counts: [ActivityFilter: Int]
    let active: Int
    let attention: Int

    init(
        _ jobs: [TransferJobRecord],
        search: String,
        filter: ActivityFilter,
        accountScope: ActivityAccountScope = .allAccounts
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var counts = Dictionary(uniqueKeysWithValues: ActivityFilter.allCases.map { ($0, 0) })
        var visible: [TransferJobRecord] = []
        var active = 0, attention = 0
        for job in jobs {
            guard accountScope.matches(job) else { continue }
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
        self.accountScope = accountScope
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
        case .backupExport:
            let isRepositorySnapshot = title.localizedStandardContains("Repo")
                || title.localizedStandardContains("Space")
                || subtitle?.hasPrefix("at:space/") == true
            if isRepositorySnapshot {
                return "Open Backups & Recovery → Repository Snapshots and choose the operation again."
            }
            return "Open Backups & Recovery → Encrypted Archives and choose the operation again."
        case .recordAttachment: return "Open the record and select the attachment again."
        case .custom: return "Start the transfer again from its original location."
        }
    }
}

public struct ActivityView: View {
    @Environment(AccountStore.self) private var accountStore: AccountStore?
    @Environment(TransferQueue.self) private var environmentQueue: TransferQueue?
    private let explicitQueue: TransferQueue?
    private let externalAccountScope: Binding<ActivityAccountScope>?

    @State private var selectedFilter: ActivityFilter = .all
    @State private var localAccountScope: ActivityAccountScope
    @State private var find = ActivityFind()
    @State private var search = ""
    @State private var confirmingClear = false
    @FocusState private var searching: Bool

    public init(
        transferQueue: TransferQueue? = nil,
        initialAccountScope: ActivityAccountScope = .allAccounts,
        accountScope: Binding<ActivityAccountScope>? = nil
    ) {
        self.explicitQueue = transferQueue
        self.externalAccountScope = accountScope
        self._localAccountScope = State(initialValue: accountScope?.wrappedValue ?? initialAccountScope)
    }

    private var accountScopeBinding: Binding<ActivityAccountScope> {
        externalAccountScope ?? $localAccountScope
    }

    private var selectedAccountScope: ActivityAccountScope {
        accountScopeBinding.wrappedValue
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
        .background(Color(NSColor.windowBackgroundColor))
        .navigationTitle("Activity")
    }

    private func activityContent(queue: TransferQueue) -> some View {
        let results = ActivityResults(
            queue.jobs,
            search: search,
            filter: selectedFilter,
            accountScope: selectedAccountScope
        )
        let connected = accountStore.map { Set($0.accounts.map(\.id)) }
        let visibleIDs = results.jobs.map(\.id)

        return VStack(spacing: 0) {
            toolbarBar(queue: queue, results: results)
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
                    if results.query.isEmpty && selectedAccountScope != .allAccounts && results.counts[.all] == 0 {
                        Text("There are no transfers for \(accountScopeDisplayName(selectedAccountScope)).")
                    } else if results.query.isEmpty {
                        Text("There are no transfers in “\(selectedFilter.rawValue)”.")
                    } else if results.counts[.all] == 0 {
                        Text("Try a different name, transfer type, account scope, or error message.")
                    } else {
                        Text("Other statuses have results for “\(results.query)”.")
                    }
                } actions: {
                    if selectedAccountScope != .allAccounts {
                        Button("Show All Accounts") { accountScopeBinding.wrappedValue = .allAccounts }
                    }
                    if selectedFilter != .all && results.counts[.all] != 0 {
                        Button("Show All Statuses") { selectedFilter = .all }
                    }
                    if !results.query.isEmpty {
                        Button("Clear Search") { clearSearch() }
                    }
                    if selectedFilter != .all && results.counts[.all] == 0 {
                        Button("Show All Transfers") {
                            selectedFilter = .all
                            accountScopeBinding.wrappedValue = .allAccounts
                            search = ""
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                columnHeaderBar
                Divider()
                List {
                    ForEach(results.jobs) { job in
                        let missing = job.missingAccount(in: connected)
                        let canRetry = job.state.isRetryable && !missing && queue.canRetry(jobID: job.id)
                        let canPause = queue.canPause(jobID: job.id)
                        let canResume = queue.canResume(jobID: job.id)
                        ActivityJobRow(
                            job: job,
                            accountLabel: accountLabel(for: job),
                            telemetry: queue.telemetry(for: job.id),
                            isPublishing: queue.isPublishing(jobID: job.id),
                            canPause: canPause,
                            canResume: canResume,
                            canRetry: canRetry,
                            recoveryHint: job.recoveryHint(canRetry: canRetry, accountMissing: missing),
                            onPause: { queue.pause(jobID: job.id) },
                            onResume: { queue.resume(jobID: job.id) },
                            onCancel: { queue.cancel(jobID: job.id) },
                            onRetry: { queue.retry(jobID: job.id) },
                            onRevealInFinder: revealInFinder
                        )
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    }
                    .onMove { source, destination in
                        queue.reorder(visibleJobIDs: visibleIDs, fromOffsets: source, toOffset: destination)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func toolbarBar(queue: TransferQueue, results: ActivityResults) -> some View {
        let hasFinishedJobs = queue.jobs.contains { !$0.state.isActive }
        return HStack(spacing: 12) {
            ViewThatFits(in: .horizontal) {
                statusPicker(results).pickerStyle(.segmented).fixedSize()
                statusPicker(results).pickerStyle(.menu)
            }

            accountScopePicker

            Spacer(minLength: 8)

            searchField

            Button("Clear Finished…") { confirmingClear = true }
                .buttonStyle(.borderless)
                .foregroundStyle(hasFinishedJobs ? Color.accentColor : Color.secondary)
                .disabled(!hasFinishedJobs)
                .fixedSize()
                .confirmationDialog("Clear finished transfer history?", isPresented: $confirmingClear) {
                    Button("Clear Finished", role: .destructive) { queue.clearFinished() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes all finished transfers, including failed, interrupted and cancelled ones outside this view. You’ll lose their retry options. Files stay on disk.")
                }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
        .focusedSceneValue(\.browserFocusSearchAction, find.action)
        .onChange(of: find.request) { searching = true }
    }

    private var accountScopePicker: some View {
        let accounts = accountStore?.accounts ?? []
        let selectedMissingDID: String? = {
            guard case .account(let did) = selectedAccountScope,
                  !accounts.contains(where: { $0.id == did }) else { return nil }
            return did
        }()

        return Picker("Account", selection: accountScopeBinding) {
            Text("All Accounts").tag(ActivityAccountScope.allAccounts)
            Text("Local Only").tag(ActivityAccountScope.localOnly)
            if !accounts.isEmpty || selectedMissingDID != nil {
                Divider()
                ForEach(accounts, id: \.id) { account in
                    Text(account.handle.isEmpty ? account.id : "@\(account.handle)")
                        .tag(ActivityAccountScope.account(account.id))
                }
                if let missingDID = selectedMissingDID {
                    Text(missingDID).tag(ActivityAccountScope.account(missingDID))
                }
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 180)
        .help("Filter transfers by account")
        .accessibilityIdentifier("activity.accountScope")
    }

    private func accountScopeDisplayName(_ scope: ActivityAccountScope) -> String {
        switch scope {
        case .allAccounts:
            return "All Accounts"
        case .localOnly:
            return "Local Only"
        case .account(let did):
            if let account = accountStore?.account(for: did), !account.handle.isEmpty {
                return "@\(account.handle)"
            }
            return did
        }
    }

    private func accountLabel(for job: TransferJobRecord) -> String {
        guard !job.requiredAccountDIDs.isEmpty else { return "Local" }
        return job.requiredAccountDIDs.sorted().map { did in
            if let account = accountStore?.account(for: did), !account.handle.isEmpty {
                return "@\(account.handle)"
            }
            return did
        }.joined(separator: ", ")
    }

    private var columnHeaderBar: some View {
        HStack(spacing: 12) {
            Text("Transfer")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Speed")
                .frame(width: 82, alignment: .trailing)
            Text("ETA")
                .frame(width: 58, alignment: .trailing)
            Text("Bytes")
                .frame(width: 132, alignment: .trailing)
            Text("Actions")
                .frame(width: 140, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 6)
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
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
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
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .frame(minWidth: 110, idealWidth: 200, maxWidth: 240)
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
    let accountLabel: String
    let telemetry: TransferTelemetry?
    let isPublishing: Bool
    let canPause: Bool
    let canResume: Bool
    let canRetry: Bool
    let recoveryHint: String?
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onRevealInFinder: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption2)
                        .foregroundStyle(job.state.isActive ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.clear))
                        .frame(width: 12)
                        .help("Drag to reorder priority")
                        .accessibilityHidden(true)

                    Image(systemName: job.kind.symbolName)
                        .font(.body)
                        .foregroundStyle(stateTint)
                        .frame(width: 18, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(job.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(job.title)

                            Text(isPublishing ? "Finishing" : job.state.displayLabel)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(stateTint)
                                .fixedSize()
                        }

                        HStack(spacing: 6) {
                            Text(job.kind.displayLabel)
                            Text("·")
                            Text(accountLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let subtitle = job.subtitle, !subtitle.isEmpty {
                                Text("·")
                                Text(subtitle)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Text("·")
                            Text(job.updatedAt, format: .relative(presentation: .named))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(speedLabel)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 82, alignment: .trailing)

                Text(etaLabel)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 58, alignment: .trailing)

                Text(byteProgressLabel ?? "—")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 132, alignment: .trailing)

                actionButtons
                    .frame(width: 140, alignment: .trailing)
            }
            .frame(minHeight: 38)

            if job.state.isActive {
                HStack(spacing: 8) {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .tint(job.state == .paused ? Color.orange : Color.accentColor)
                        .accessibilityLabel("Progress for \(job.title)")

                    if let fraction = progressFraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(width: 38, alignment: .trailing)
                    }
                }
                .padding(.leading, 38)
            }

            if let error = job.errorMessage, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(job.state == .failed ? Color.red : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 38)
            }

            if let hint = recoveryHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 38)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var progressFraction: Double? {
        job.activityProgress(isPublishing: isPublishing)
    }

    private var speedLabel: String {
        guard job.state == .running || job.state == .verifying else { return "—" }
        return telemetry?.formattedThroughput ?? "—"
    }

    private var etaLabel: String {
        guard job.state == .running || job.state == .verifying else { return "—" }
        return telemetry?.formattedETA ?? "—"
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 8) {
            if canPause {
                Button("Pause") {
                    onPause()
                }
                .accessibilityLabel("Pause \(job.title)")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }
            if canResume {
                Button("Resume") {
                    onResume()
                }
                .accessibilityLabel("Resume \(job.title)")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }
            if job.state.isActive && !isPublishing {
                Button("Cancel") {
                    onCancel()
                }
                .accessibilityLabel("Cancel \(job.title)")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            }
            if canRetry {
                Button("Retry") {
                    onRetry()
                }
                .accessibilityLabel("Retry \(job.title)")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
            }
            if let destinationPath = job.activityDestinationPath, FileManager.default.fileExists(atPath: destinationPath) {
                Button("Reveal") {
                    onRevealInFinder(destinationPath)
                }
                .accessibilityLabel("Reveal \(job.title) in Finder")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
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
            return "\(done) / \(total)"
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
        case .paused, .waitingForPermission, .interrupted:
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
