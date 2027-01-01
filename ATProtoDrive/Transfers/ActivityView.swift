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

enum ActivitySortOrder: String, CaseIterable, Identifiable, Sendable {
    case queueOrder = "Queue Order"
    case newestFirst = "Newest First"
    case status = "Status"
    case largestFirst = "Largest First"

    var id: String { rawValue }

    func sort(_ jobs: [TransferJobRecord]) -> [TransferJobRecord] {
        switch self {
        case .queueOrder:
            return jobs
        case .newestFirst:
            return jobs.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        case .status:
            return jobs.sorted { lhs, rhs in
                let leftRank = Self.statusRank(lhs.state)
                let rightRank = Self.statusRank(rhs.state)
                if leftRank != rightRank { return leftRank < rightRank }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        case .largestFirst:
            return jobs.sorted { lhs, rhs in
                let leftSize = max(lhs.totalBytes ?? 0, lhs.bytesCompleted)
                let rightSize = max(rhs.totalBytes ?? 0, rhs.bytesCompleted)
                if leftSize != rightSize { return leftSize > rightSize }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
    }

    private static func statusRank(_ state: TransferState) -> Int {
        switch state {
        case .running: 0
        case .verifying: 1
        case .discovering: 2
        case .queued: 3
        case .waitingForPermission: 4
        case .paused: 5
        case .failed: 6
        case .interrupted: 7
        case .completed: 8
        case .cancelled: 9
        }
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
    let completed: Int
    let relaunchInterrupted: Int

    init(
        _ jobs: [TransferJobRecord],
        search: String,
        filter: ActivityFilter,
        accountScope: ActivityAccountScope = .allAccounts,
        sortOrder: ActivitySortOrder = .queueOrder
    ) {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var counts = Dictionary(uniqueKeysWithValues: ActivityFilter.allCases.map { ($0, 0) })
        var visible: [TransferJobRecord] = []
        var active = 0
        var attention = 0
        var completed = 0
        var relaunchInterrupted = 0

        for job in jobs {
            guard accountScope.matches(job) else { continue }
            let status = ActivityFilter(state: job.state)
            if status == .active { active += 1 }
            if status == .attention { attention += 1 }
            if status == .completed { completed += 1 }
            if job.isRelaunchInterrupted { relaunchInterrupted += 1 }

            guard query.isEmpty
                || job.title.localizedStandardContains(query)
                || job.subtitle?.localizedStandardContains(query) == true
                || job.phaseDescription?.localizedStandardContains(query) == true
                || job.errorMessage?.localizedStandardContains(query) == true
                || job.kind.displayLabel.localizedStandardContains(query) else {
                continue
            }
            counts[.all, default: 0] += 1
            counts[status, default: 0] += 1
            if filter == .all || filter == status {
                visible.append(job)
            }
        }

        self.query = query
        self.accountScope = accountScope
        self.jobs = sortOrder.sort(visible)
        self.counts = counts
        self.active = active
        self.attention = attention
        self.completed = completed
        self.relaunchInterrupted = relaunchInterrupted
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
    @State private var sortOrder: ActivitySortOrder = .queueOrder
    @State private var find = ActivityFind()
    @State private var search = ""
    @State private var confirmingClear = false
    @State private var transientNotice: String?
    @State private var transientNoticeTask: Task<Void, Never>?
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
        .background(DriveTheme.workspaceCanvas)
        .navigationTitle("Activity")
        .onDisappear {
            transientNoticeTask?.cancel()
            transientNoticeTask = nil
        }
    }

    private func activityContent(queue: TransferQueue) -> some View {
        let results = ActivityResults(
            queue.jobs,
            search: search,
            filter: selectedFilter,
            accountScope: selectedAccountScope,
            sortOrder: sortOrder
        )
        let connected = accountStore.map { Set($0.accounts.map(\.id)) }
        let visibleIDs = results.jobs.map(\.id)
        let hasRelaunchNotice = results.relaunchInterrupted > 0
            && (selectedFilter == .all || selectedFilter == .attention)
            && results.jobs.contains(where: \.isRelaunchInterrupted)

        return VStack(spacing: 0) {
            toolbarBar(queue: queue, results: results)
            Divider()

            if let persistenceError = queue.lastPersistenceError {
                InlineErrorBanner(
                    message: "Transfer history could not be saved: \(persistenceError)"
                )
                Divider()
            }

            if let transientNotice {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DriveTheme.systemAccent)
                    Text(transientNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Dismiss") {
                        self.transientNotice = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
                .padding(.vertical, 6)
                .background(DriveTheme.subtleSurfaceFill)
                Divider()
            }

            if hasRelaunchNotice {
                relaunchNoticeBanner(count: results.relaunchInterrupted)
                Divider()
            }

            if queue.jobs.isEmpty {
                ContentUnavailableView(
                    "No Transfers",
                    systemImage: "arrow.down.circle",
                    description: Text("File downloads, previews, and verified backups appear here with live progress, throughput, and recovery status.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.jobs.isEmpty {
                emptyFilterState(results: results)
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
                            allowsReorder: sortOrder == .queueOrder,
                            canPause: canPause,
                            canResume: canResume,
                            canRetry: canRetry,
                            recoveryHint: job.recoveryHint(canRetry: canRetry, accountMissing: missing),
                            onPause: { queue.pause(jobID: job.id) },
                            onResume: { queue.resume(jobID: job.id) },
                            onCancel: { queue.cancel(jobID: job.id) },
                            onRetry: { queue.retry(jobID: job.id) },
                            onDismiss: { queue.dismiss(jobID: job.id) },
                            onRevealInFinder: revealInFinder,
                            onCopyText: copyToPasteboard
                        )
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                    .onMove(perform: sortOrder == .queueOrder ? { source, destination in
                        queue.reorder(visibleJobIDs: visibleIDs, fromOffsets: source, toOffset: destination)
                    } : nil)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }

            Divider()
            statusBar(queue: queue, results: results)
        }
    }

    private func relaunchNoticeBanner(count: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.callout)
                .foregroundStyle(DriveTheme.conflictAmber)
            Text(
                count == 1
                    ? "1 transfer was in progress when ATProtoDrive closed. Unfinished staged files were discarded safely — restart from the original source or dismiss the entry."
                    : "\(count) transfers were in progress when ATProtoDrive closed. Unfinished staged files were discarded safely — restart from their original source or dismiss each entry."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 8)
        .background(DriveTheme.conflictAmber.opacity(0.08))
    }

    @ViewBuilder
    private func emptyFilterState(results: ActivityResults) -> some View {
        if results.query.isEmpty && selectedAccountScope != .allAccounts && results.counts[.all] == 0 {
            ContentUnavailableView {
                Label("No Matching Transfers", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("There are no transfers for \(accountScopeDisplayName(selectedAccountScope)).")
            } actions: {
                HStack(spacing: 8) {
                    Button("Show All Accounts") {
                        accountScopeBinding.wrappedValue = .allAccounts
                    }
                    .buttonStyle(.borderedProminent)
                    if selectedFilter != .all {
                        Button("Show All Transfers") {
                            selectedFilter = .all
                            accountScopeBinding.wrappedValue = .allAccounts
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.query.isEmpty && selectedFilter == .attention {
            ContentUnavailableView {
                Label("Everything Looks Good", systemImage: "checkmark.circle")
                    .foregroundStyle(DriveTheme.encryptedGreen)
            } description: {
                Text("No failed or interrupted transfers need attention.")
            } actions: {
                HStack(spacing: 8) {
                    if selectedAccountScope != .allAccounts {
                        Button("Show All Accounts") {
                            accountScopeBinding.wrappedValue = .allAccounts
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("Show All Transfers") { selectedFilter = .all }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.query.isEmpty && selectedFilter == .active {
            ContentUnavailableView {
                Label("No Active Transfers", systemImage: "checkmark.circle")
            } description: {
                Text("All queued transfers have finished.")
            } actions: {
                HStack(spacing: 8) {
                    if selectedAccountScope != .allAccounts {
                        Button("Show All Accounts") {
                            accountScopeBinding.wrappedValue = .allAccounts
                        }
                        .buttonStyle(.bordered)
                    }
                    Button("Show All Transfers") { selectedFilter = .all }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("No Matching Transfers", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                if results.query.isEmpty {
                    Text("There are no transfers in “\(selectedFilter.rawValue)”.")
                } else if results.counts[.all] == 0 {
                    Text("Try a different filename, transfer type, account scope, phase, or error message.")
                } else {
                    Text("Other statuses have results for “\(results.query)”.")
                }
            } actions: {
                HStack(spacing: 8) {
                    if selectedAccountScope != .allAccounts {
                        Button("Show All Accounts") {
                            accountScopeBinding.wrappedValue = .allAccounts
                        }
                        .buttonStyle(.bordered)
                    }
                    if selectedFilter != .all && results.counts[.all] != 0 {
                        Button("Show All Statuses") { selectedFilter = .all }
                            .buttonStyle(.borderedProminent)
                    }
                    if !results.query.isEmpty {
                        Button("Clear Search") { clearSearch() }
                            .buttonStyle(.bordered)
                    }
                    if selectedFilter != .all && results.counts[.all] == 0 {
                        Button("Show All Transfers") {
                            selectedFilter = .all
                            accountScopeBinding.wrappedValue = .allAccounts
                            search = ""
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func toolbarBar(queue: TransferQueue, results: ActivityResults) -> some View {
        let scope = selectedAccountScope
        let scopeName = accountScopeDisplayName(scope)
        let isScoped = scope != .allAccounts
        let completedCount = queue.completedCount(matching: scope.matches)
        let retryableCount = queue.retryableCount(matching: scope.matches)
        let nonActiveCount = queue.finishedCount(matching: scope.matches)
        let hasOtherFinished = nonActiveCount > completedCount

        return HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                filterPillStrip(results)
                statusPicker(results).pickerStyle(.menu).fixedSize()
            }

            accountScopePicker

            Spacer(minLength: 8)

            searchField

            Menu {
                Picker("Sort By", selection: $sortOrder) {
                    ForEach(ActivitySortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
                    .labelStyle(.iconOnly)
                    .font(.callout)
                    .foregroundStyle(sortOrder == .queueOrder ? Color.secondary : DriveTheme.systemAccent)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Sort transfers (\(sortOrder.rawValue))")
            .accessibilityLabel("Sort transfers")

            if completedCount > 0 {
                Button("Clear Completed") {
                    clearCompletedTransfers(in: queue, scope: scope)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help(
                    isScoped
                        ? "Remove completed transfers for \(scopeName) from history. Files stay on disk."
                        : "Remove completed transfers from history. Files stay on disk."
                )
            }

            if retryableCount > 0 || hasOtherFinished {
                Menu {
                    if retryableCount > 0 {
                        Button("Retry All (\(retryableCount))", systemImage: "arrow.clockwise") {
                            queue.retryAllRetryable(matching: scope.matches)
                        }
                    }
                    if completedCount > 0 {
                        Button("Clear Completed (\(completedCount))", systemImage: "checkmark.circle") {
                            clearCompletedTransfers(in: queue, scope: scope)
                        }
                    }
                    if nonActiveCount > 0 {
                        if retryableCount > 0 || completedCount > 0 {
                            Divider()
                        }
                        Button("Clear All Finished…", systemImage: "trash", role: .destructive) {
                            confirmingClear = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Transfer queue actions")
                .accessibilityLabel("More transfer actions")
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .focusedSceneValue(\.browserFocusSearchAction, !confirmingClear ? find.action : nil)
        .onChange(of: find.request) { _, _ in
            guard !confirmingClear else { return }
            searching = true
        }
        .confirmationDialog(
            isScoped ? "Clear finished transfers for \(scopeName)?" : "Clear finished transfer history?",
            isPresented: $confirmingClear
        ) {
            Button(isScoped ? "Clear Finished for \(scopeName)" : "Clear All Finished", role: .destructive) {
                clearFinishedTransfers(in: queue, scope: scope)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                isScoped
                    ? "This removes finished transfers for \(scopeName), including failed, interrupted, and cancelled ones. You’ll lose their retry options. Transfers outside \(scopeName) remain untouched, and files stay on disk."
                    : "This removes all finished transfers, including failed, interrupted, and cancelled ones. You’ll lose their retry options. Files stay on disk."
            )
        }
    }

    private func clearCompletedTransfers(in queue: TransferQueue, scope: ActivityAccountScope) {
        let count = queue.completedCount(matching: scope.matches)
        guard count > 0 else { return }
        queue.clearCompleted(matching: scope.matches)
        let noun = count == 1 ? "transfer" : "transfers"
        if scope == .allAccounts {
            showTransientNotice("Cleared \(count) completed \(noun)")
        } else {
            showTransientNotice("Cleared \(count) completed \(noun) in \(accountScopeDisplayName(scope))")
        }
    }

    private func clearFinishedTransfers(in queue: TransferQueue, scope: ActivityAccountScope) {
        let count = queue.finishedCount(matching: scope.matches)
        guard count > 0 else { return }
        queue.clearFinished(matching: scope.matches)
        let noun = count == 1 ? "transfer" : "transfers"
        if scope == .allAccounts {
            showTransientNotice("Cleared \(count) finished \(noun)")
        } else {
            showTransientNotice("Cleared \(count) finished \(noun) in \(accountScopeDisplayName(scope))")
        }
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

    private func filterPillStrip(_ results: ActivityResults) -> some View {
        HStack(spacing: 2) {
            ForEach(ActivityFilter.allCases) { filter in
                let count = results.counts[filter, default: 0]
                let isSelected = selectedFilter == filter
                let showAttentionDot = filter == .attention && count > 0

                Button {
                    selectedFilter = filter
                } label: {
                    HStack(spacing: 5) {
                        if showAttentionDot {
                            Circle()
                                .fill(DriveTheme.conflictAmber)
                                .frame(width: 6, height: 6)
                        }
                        Text(filter.rawValue)
                        Text("\(count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isSelected ? .primary : .tertiary)
                    }
                    .font(.callout.weight(isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        isSelected ? DriveTheme.selectionFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                            .strokeBorder(isSelected ? DriveTheme.systemAccent.opacity(0.45) : .clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(DriveTheme.elevatedControlFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity.status")
    }

    private var columnHeaderBar: some View {
        HStack(spacing: 12) {
            Text("Transfer")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Speed")
                .frame(width: 82, alignment: .trailing)
            Text("ETA")
                .frame(width: 58, alignment: .trailing)
            Text("Progress")
                .frame(width: 142, alignment: .trailing)
            Text("Actions")
                .frame(width: 158, alignment: .trailing)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .padding(.vertical, 6)
        .background(DriveTheme.subtleSurfaceFill)
    }

    private func statusBar(queue: TransferQueue, results: ActivityResults) -> some View {
        let scope = selectedAccountScope
        let rate = queue.aggregateBytesPerSecond(matching: scope.matches)
        let rateLabel = rate > 0
            ? TransferTelemetry(bytesPerSecond: rate).formattedThroughput
            : nil
        let scopedTotal = scope == .allAccounts
            ? queue.jobs.count
            : queue.jobs.filter { scope.matches($0) }.count

        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                if selectedAccountScope == .allAccounts {
                    Text("\(queue.jobs.count) \(queue.jobs.count == 1 ? "transfer" : "transfers")")
                } else {
                    Text("\(scopedTotal) \(scopedTotal == 1 ? "transfer" : "transfers") in \(accountScopeDisplayName(selectedAccountScope))")
                }
                if results.active > 0 {
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(results.active) active")
                        .foregroundStyle(DriveTheme.systemAccent)
                }
                if let rateLabel {
                    Text("·").foregroundStyle(.tertiary)
                    Text(rateLabel)
                        .font(.system(.caption, design: .monospaced))
                }
                if results.attention > 0 {
                    Text("·").foregroundStyle(.tertiary)
                    Text("\(results.attention) need attention")
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()

            Spacer()

            if sortOrder != .queueOrder {
                Button("Reset Sort") {
                    sortOrder = .queueOrder
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(DriveTheme.systemAccent)
            } else if results.active > 1 {
                Text("Drag active rows to adjust order")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, DriveTheme.Spacing.toolbarHorizontal)
        .frame(height: 28)
        .background(DriveTheme.subtleSurfaceFill)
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
                    .accessibilityLabel("Clear search")
            }
        }
        .padding(.vertical, 5)
        .padding(.horizontal, 9)
        .frame(minWidth: 120, idealWidth: 200, maxWidth: 240)
        .background(DriveTheme.elevatedControlFill, in: .capsule)
        .overlay(Capsule().strokeBorder(searching ? DriveTheme.systemAccent : .clear, lineWidth: 2))
    }

    private func clearSearch() {
        search = ""
        searching = true
    }

    private func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        Task {
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: url.path)
            }.value
            if exists {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else {
                showTransientNotice("“\(url.lastPathComponent)” was moved or removed from disk.")
            }
        }
    }

    private func copyToPasteboard(_ value: String, notice: String) {
        PasteboardHelper.copyString(value)
        showTransientNotice(notice)
    }

    private func showTransientNotice(_ message: String) {
        transientNoticeTask?.cancel()
        transientNotice = message
        transientNoticeTask = Task {
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            if transientNotice == message {
                transientNotice = nil
            }
        }
    }
}

private struct ActivityJobRow: View {
    let job: TransferJobRecord
    let accountLabel: String
    let telemetry: TransferTelemetry?
    let isPublishing: Bool
    let allowsReorder: Bool
    let canPause: Bool
    let canResume: Bool
    let canRetry: Bool
    let recoveryHint: String?
    let onPause: () -> Void
    let onResume: () -> Void
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    let onRevealInFinder: (String) -> Void
    let onCopyText: (String, String) -> Void

    @State private var destinationExists = true
    @State private var isErrorExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption2)
                        .foregroundStyle((allowsReorder && job.state.isActive) ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.clear))
                        .frame(width: 12)
                        .help("Drag to reorder priority")
                        .accessibilityHidden(true)

                    Image(systemName: job.kind.symbolName)
                        .font(.body)
                        .foregroundStyle(stateTint)
                        .frame(width: 18, alignment: .center)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(job.title)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(job.title)

                            statusBadge
                        }

                        HStack(spacing: 6) {
                            Text(job.kind.displayLabel)
                            Text("·").foregroundStyle(.tertiary)
                            Text(accountLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let subtitle = job.subtitle, !subtitle.isEmpty {
                                Text("·").foregroundStyle(.tertiary)
                                Text(subtitle)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            if let itemProgress = job.itemProgressLabel {
                                Text("·").foregroundStyle(.tertiary)
                                Text(itemProgress)
                                    .monospacedDigit()
                            }
                            Text("·").foregroundStyle(.tertiary)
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
                    .frame(width: 142, alignment: .trailing)

                actionButtons
                    .frame(width: 158, alignment: .trailing)
            }
            .frame(minHeight: 38)

            if job.state.isActive {
                HStack(spacing: 8) {
                    ProgressView(value: progressFraction)
                        .progressViewStyle(.linear)
                        .tint(job.state == .paused ? DriveTheme.conflictAmber : DriveTheme.systemAccent)
                        .accessibilityLabel("Progress for \(job.title)")

                    if let fraction = progressFraction {
                        Text(fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .frame(width: 38, alignment: .trailing)
                    } else if isPublishing {
                        Text("Finishing…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, 38)
            }

            if job.isRelaunchInterrupted {
                relaunchDetailBox
                    .padding(.leading, 38)
            } else {
                if let error = job.errorMessage, !error.isEmpty {
                    let isLongError = error.count > 180 || error.contains("\n")
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: job.state == .failed ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(job.state == .failed ? DriveTheme.destructiveRed : DriveTheme.conflictAmber)
                                .padding(.top, 1)
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(job.state == .failed ? DriveTheme.destructiveRed : DriveTheme.conflictAmber)
                                .lineLimit(isErrorExpanded ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                        if isLongError {
                            HStack(spacing: 10) {
                                Button(isErrorExpanded ? "Show Less" : "Show More") {
                                    isErrorExpanded.toggle()
                                }
                                .buttonStyle(.borderless)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(DriveTheme.systemAccent)

                                Button("Copy Error") {
                                    onCopyText(error, "Copied error message")
                                }
                                .buttonStyle(.borderless)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 18)
                        }
                    }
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
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .task(id: job.activityDestinationPath) {
            guard let path = job.activityDestinationPath else {
                destinationExists = false
                return
            }
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: path)
            }.value
            guard !Task.isCancelled else { return }
            destinationExists = exists
        }
        .contextMenu {
            if canPause {
                Button("Pause", systemImage: "pause.circle", action: onPause)
            }
            if canResume {
                Button("Resume", systemImage: "play.circle", action: onResume)
            }
            if job.state.isActive && !isPublishing {
                Button("Cancel", systemImage: "xmark.circle", action: onCancel)
            }
            if canRetry {
                Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
            }
            if let sourcePath = job.retryDescriptor?.sourceLocationPath,
               sourcePath != job.activityDestinationPath {
                Button("Open Source", systemImage: "folder.badge.questionmark") {
                    onRevealInFinder(sourcePath)
                }
            }
            if let path = job.activityDestinationPath {
                Button("Reveal in Finder", systemImage: "folder") {
                    onRevealInFinder(path)
                }
                .disabled(!destinationExists)

                Button("Copy Destination Path", systemImage: "doc.on.doc") {
                    onCopyText(path, "Copied destination path")
                }
            }
            if let error = job.errorMessage, !error.isEmpty {
                Button("Copy Error Details", systemImage: "doc.on.doc") {
                    onCopyText(error, "Copied error message")
                }
            }
            if job.state.isFinished {
                Divider()
                Button("Remove from History", systemImage: "trash", role: .destructive, action: onDismiss)
            }
        }
    }

    private var statusBadge: some View {
        let labelText: String = {
            if isPublishing { return "Finishing" }
            if job.isRelaunchInterrupted { return "Interrupted on Relaunch" }
            return job.effectivePhaseLabel
        }()

        return HStack(spacing: 4) {
            Image(systemName: job.state.symbolName)
                .font(.caption2)
            Text(labelText)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(stateTint)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(stateTint.opacity(0.12), in: Capsule())
        .fixedSize()
    }

    private var relaunchDetailBox: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "arrow.trianglehead.2.counterclockwise.rotate.90")
                .font(.caption)
                .foregroundStyle(DriveTheme.conflictAmber)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Stopped when ATProtoDrive closed before finishing. No partial file was committed.")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let hint = recoveryHint {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(DriveTheme.conflictAmber.opacity(0.08), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(DriveTheme.conflictAmber.opacity(0.28), lineWidth: 1)
        )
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
                .foregroundStyle(DriveTheme.systemAccent)
            }
            if canResume {
                Button("Resume") {
                    onResume()
                }
                .accessibilityLabel("Resume \(job.title)")
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(DriveTheme.systemAccent)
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
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            if let destinationPath = job.activityDestinationPath {
                if destinationExists {
                    Button {
                        onRevealInFinder(destinationPath)
                    } label: {
                        Label("Reveal in Finder", systemImage: "folder")
                            .font(.caption.weight(.medium))
                    }
                    .accessibilityLabel("Reveal \(job.title) in Finder")
                    .buttonStyle(.borderless)
                    .foregroundStyle(DriveTheme.systemAccent)
                } else {
                    Text("Moved")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .help("This file is no longer at \(destinationPath)")
                }
            }
            if job.state.isFinished {
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Remove from history")
                .accessibilityLabel("Remove \(job.title) from history")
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
            DriveTheme.conflictAmber
        case .running, .verifying:
            DriveTheme.systemAccent
        case .completed:
            DriveTheme.encryptedGreen
        case .cancelled:
            .secondary
        case .failed:
            DriveTheme.destructiveRed
        }
    }
}
