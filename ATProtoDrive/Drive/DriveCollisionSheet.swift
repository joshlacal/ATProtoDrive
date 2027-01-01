import AppKit
import SwiftUI

/// Pure state machine driving single-item and "Apply to all" stepping in `DriveCollisionSheet`.
struct DriveCollisionStepper: Equatable, Sendable {
    let collisions: [DriveCollisionItem]
    private(set) var decisions: [UUID: DriveCollisionResolution] = [:]

    init(collisions: [DriveCollisionItem]) {
        self.collisions = collisions
    }

    var currentIndex: Int? {
        collisions.firstIndex { decisions[$0.id] == nil }
    }

    var currentCollision: DriveCollisionItem? {
        currentIndex.map { collisions[$0] }
    }

    var remainingCount: Int {
        collisions.reduce(into: 0) { count, item in
            if decisions[item.id] == nil {
                count += 1
            }
        }
    }

    /// Records the user's choice for the current collision (and any remaining compatible collisions
    /// when `applyToAll` is enabled). Returns the completed resolution map once all conflicts are resolved.
    mutating func choose(
        _ resolution: DriveCollisionResolution,
        applyToAll: Bool
    ) -> [UUID: DriveCollisionResolution]? {
        guard let current = currentCollision,
              current.kind.allowedResolutions.contains(resolution) else {
            return nil
        }
        decisions[current.id] = resolution
        if applyToAll {
            for item in collisions where decisions[item.id] == nil && item.kind.allowedResolutions.contains(resolution) {
                decisions[item.id] = resolution
            }
        }
        if decisions.count == collisions.count {
            return decisions
        }
        return nil
    }
}

/// Native macOS modal collision resolution sheet shared across upload, drag-and-drop,
/// paste, Trash restore, and in-app move operations.
struct DriveCollisionSheet: View {
    let plan: DriveCollisionPlan
    let onCancel: () -> Void
    let onConfirm: ([UUID: DriveCollisionResolution]) -> Void

    @State private var stepper: DriveCollisionStepper
    @State private var applyToAll = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(
        plan: DriveCollisionPlan,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping ([UUID: DriveCollisionResolution]) -> Void
    ) {
        self.plan = plan
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _stepper = State(initialValue: DriveCollisionStepper(collisions: plan.collisions))
    }

    var body: some View {
        if let current = stepper.currentCollision, let index = stepper.currentIndex {
            let remaining = stepper.remainingCount
            VStack(alignment: .leading, spacing: 0) {
                header(for: current, index: index)
                DriveHairline(.horizontal)
                comparisonColumns(for: current)
                DriveHairline(.horizontal)

                if let explanation = current.kind.mismatchExplanation {
                    mismatchBanner(explanation)
                    DriveHairline(.horizontal)
                }

                if plan.collisions.count >= 2 && remaining >= 2 {
                    applyToAllRow(remaining: remaining)
                    DriveHairline(.horizontal)
                }

                actionBar(for: current)
            }
            .frame(width: 540)
            .background(DriveTheme.workspaceCanvas)
        } else {
            EmptyView()
        }
    }

    private func header(for collision: DriveCollisionItem, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("An item named \(collision.incoming.name) already exists in \(collision.destinationFolderName)")
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(collision.destinationBreadcrumb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(collision.destinationBreadcrumb)
                Spacer(minLength: 8)
                Text("Conflict \(index + 1) of \(plan.collisions.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 22)
        .padding(.bottom, 16)
    }

    private func comparisonColumns(for collision: DriveCollisionItem) -> some View {
        HStack(alignment: .top, spacing: 0) {
            comparisonColumn(
                title: collision.incoming.isFolder ? "Incoming folder" : "Incoming file",
                side: collision.incoming,
                showVersionCount: false
            )
            DriveHairline(.vertical)
            comparisonColumn(
                title: "Existing in \(collision.destinationFolderName)",
                side: collision.existing,
                showVersionCount: true
            )
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private func comparisonColumn(
        title: String,
        side: DriveCollisionSide,
        showVersionCount: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(alignment: .top, spacing: 12) {
                DriveCollisionIcon(side: side, size: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(side.name)
                            .font(.headline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(side.name)
                        Spacer(minLength: 4)
                        if let metric = primaryMetric(for: side) {
                            Text(metric)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                    }

                    Text("Modified \(Self.formattedDate(side.modified))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)

                    if showVersionCount, let versionCount = side.versionCount {
                        Text(versionCount == 1 ? "1 version" : "\(versionCount.formatted()) versions")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.systemAccent)
                            .monospacedDigit()
                    }

                    if let sourcePath = side.sourcePath {
                        Text("From \(sourcePath)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(sourcePath)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func mismatchBanner(_ explanation: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyToAllRow(remaining: Int) -> some View {
        let label = remaining == plan.collisions.count
            ? "Apply to all \(plan.collisions.count.formatted()) conflicts"
            : "Apply to remaining \(remaining.formatted()) conflicts"
        return HStack {
            Toggle(label, isOn: $applyToAll)
                .toggleStyle(.checkbox)
                .font(.body)
                .monospacedDigit()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
    }

    private func actionBar(for collision: DriveCollisionItem) -> some View {
        HStack(spacing: 8) {
            Button("Cancel") {
                onCancel()
            }
            .keyboardShortcut(.cancelAction)

            Spacer(minLength: 12)

            Button("Skip") {
                choose(.skip)
            }

            if collision.kind.isTypeMismatch {
                Button("Keep Both") {
                    choose(.keepBoth)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)

                Button(collision.kind.primaryActionTitle) {}
                    .disabled(true)
            } else {
                Button("Keep Both") {
                    choose(.keepBoth)
                }

                Button(collision.kind.primaryActionTitle) {
                    if let primary = collision.kind.primaryResolution {
                        choose(primary)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
    }

    private func choose(_ resolution: DriveCollisionResolution) {
        if let completed = stepper.choose(resolution, applyToAll: applyToAll) {
            onConfirm(completed)
        } else {
            applyToAll = false
        }
    }

    private func primaryMetric(for side: DriveCollisionSide) -> String? {
        if side.isFolder {
            guard let count = side.childCount else { return nil }
            if count == 0 { return "Empty" }
            return count == 1 ? "1 item" : "\(count.formatted()) items"
        }
        guard let size = side.size else { return nil }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private static func formattedDate(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Today, \(date.formatted(date: .omitted, time: .shortened))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "Yesterday, \(date.formatted(date: .omitted, time: .shortened))"
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct DriveCollisionIcon: View {
    let side: DriveCollisionSide
    let size: CGFloat

    var body: some View {
        Group {
            if let item = side.catalogItem {
                DriveIcon(item: item, size: size)
            } else if side.isFolder {
                Image(systemName: "folder.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(DriveTheme.folderCyanGradient)
            } else if side.fileExtension == DriveArchive.fileExtension {
                Image(systemName: "lock.doc.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(DriveTheme.vaultIndigoGradient)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(for: side.contentType))
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(side.typeLabel)
    }
}
