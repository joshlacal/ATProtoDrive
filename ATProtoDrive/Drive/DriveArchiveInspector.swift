import AppKit
import SwiftUI

/// Inline preview content loaded for the focused archived file in `DriveArchiveInspector`.
enum DriveArchiveInlinePreview: Equatable {
    case idle
    case loading
    case text(String)
    case image(NSImage)
    case unavailable(String)
}

/// Right-hand 320pt inspector pane for `DriveArchiveWorkspaceView`.
///
/// Displays either:
/// - Focused item inspection, live preview frame + Quick Look trigger, side-by-side
///   Archive vs. On My Mac version comparison, and 3-way conflict resolution in Recovery mode.
/// - Anchored 40-character monospaced Labyrinth recovery code card, reveal/copy controls
///   with auto-clear countdown, and separate-save confirmation in Creation mode.
struct DriveArchiveInspector: View {
    enum Mode {
        case creation(
            code: String,
            showCode: Binding<Bool>,
            savedCode: Binding<Bool>,
            copyFeedback: DriveCodeCopyFeedback,
            copyTickNow: Date,
            busy: Bool,
            onCopyCode: () -> Void
        )
        case unlock(
            archiveName: String?,
            isPractice: Bool
        )
        case verified(
            archiveName: String,
            summary: DriveArchive.Summary,
            tree: DriveArchiveTree?,
            focusedNode: DriveArchiveTreeNode?,
            localMatch: DriveItem?,
            resolution: DriveArchiveConflictResolution,
            inlinePreview: DriveArchiveInlinePreview,
            isLoadingQuickLook: Bool,
            onSelectResolution: (DriveArchiveConflictResolution) -> Void,
            onQuickLook: () -> Void
        )
        case completed(
            message: String,
            outputURL: URL?
        )
    }

    let mode: Mode

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(spacing: 0) {
            switch mode {
            case .creation(let code, let showCode, let savedCode, let copyFeedback, let copyTickNow, let busy, let onCopyCode):
                creationInspector(
                    code: code,
                    showCode: showCode,
                    savedCode: savedCode,
                    copyFeedback: copyFeedback,
                    copyTickNow: copyTickNow,
                    busy: busy,
                    onCopyCode: onCopyCode
                )
            case .unlock(let archiveName, let isPractice):
                unlockInspector(archiveName: archiveName, isPractice: isPractice)
            case .verified(
                let archiveName,
                let summary,
                let tree,
                let focusedNode,
                let localMatch,
                let resolution,
                let inlinePreview,
                let isLoadingQuickLook,
                let onSelectResolution,
                let onQuickLook
            ):
                verifiedInspector(
                    archiveName: archiveName,
                    summary: summary,
                    tree: tree,
                    focusedNode: focusedNode,
                    localMatch: localMatch,
                    resolution: resolution,
                    inlinePreview: inlinePreview,
                    isLoadingQuickLook: isLoadingQuickLook,
                    onSelectResolution: onSelectResolution,
                    onQuickLook: onQuickLook
                )
            case .completed(let message, let outputURL):
                completedInspector(message: message, outputURL: outputURL)
            }
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .background(DriveTheme.workspaceCanvas)
    }

    // MARK: - Verified Archive Inspector

    @ViewBuilder
    private func verifiedInspector(
        archiveName: String,
        summary: DriveArchive.Summary,
        tree: DriveArchiveTree?,
        focusedNode: DriveArchiveTreeNode?,
        localMatch: DriveItem?,
        resolution: DriveArchiveConflictResolution,
        inlinePreview: DriveArchiveInlinePreview,
        isLoadingQuickLook: Bool,
        onSelectResolution: @escaping (DriveArchiveConflictResolution) -> Void,
        onQuickLook: @escaping () -> Void
    ) -> some View {
        if let node = focusedNode {
            let item = node.item
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    focusedItemHeader(node: node)

                    Divider()

                    if !item.isFolder {
                        previewSection(
                            item: item,
                            inlinePreview: inlinePreview,
                            isLoadingQuickLook: isLoadingQuickLook,
                            onQuickLook: onQuickLook
                        )
                    } else {
                        folderSummarySection(node: node)
                    }

                    if shouldShowComparison(for: node, localMatch: localMatch) {
                        versionComparisonSection(node: node, localMatch: localMatch)
                    }

                    if node.collision.isConflict {
                        conflictResolutionSection(
                            resolution: resolution,
                            onSelectResolution: onSelectResolution
                        )
                    }

                    metadataSection(node: node)
                }
                .padding(16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle()
                .fill(DriveTheme.hairlineColor(contrast: contrast))
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(spacing: 6) {
                Text("Path: /\(node.section.rawValue)/\(node.relativePath)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("/\(node.section.rawValue)/\(node.relativePath)")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(DriveTheme.footerFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
        } else {
            archiveOverviewInspector(archiveName: archiveName, summary: summary, tree: tree)
        }
    }

    private func focusedItemHeader(node: DriveArchiveTreeNode) -> some View {
        let item = node.item
        return HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    .fill(DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency))
                    .frame(width: 34, height: 34)
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                DriveIcon(item: item, size: 20)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(item.name)

                Text(statusSubtitle(for: node))
                    .font(.caption.weight(node.collision.isConflict ? .medium : .regular))
                    .foregroundStyle(statusColor(for: node))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
    }

    private func previewSection(
        item: DriveItem,
        inlinePreview: DriveArchiveInlinePreview,
        isLoadingQuickLook: Bool,
        onQuickLook: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Preview")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    onQuickLook()
                } label: {
                    if isLoadingQuickLook {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Text("Quick Look")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(item.current == nil || isLoadingQuickLook)
                .help("Open Quick Look preview (Space)")
            }

            Group {
                switch inlinePreview {
                case .loading:
                    VStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Decrypting preview…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .text(let snippet):
                    ScrollView {
                        Text(snippet)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(10)
                    }
                case .image(let nsImage):
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .idle, .unavailable:
                    VStack(spacing: 8) {
                        DriveIcon(item: item, size: 36)
                        Text(item.typeLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                        if item.current != nil {
                            Text("Press Space for Quick Look")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 156)
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous))
        }
    }

    private func folderSummarySection(node: DriveArchiveTreeNode) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Folder Contents")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                DriveIcon(item: node.item, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(node.descendantCount) \(node.descendantCount == 1 ? "item" : "items") inside")
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                    if node.hasDescendantConflict {
                        Text("Contains items that differ from On My Mac")
                            .font(.caption)
                            .foregroundStyle(DriveTheme.conflictAmber)
                    } else {
                        Text("Select or expand in the tree to choose individual items")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )
        }
    }

    private func shouldShowComparison(for node: DriveArchiveTreeNode, localMatch: DriveItem?) -> Bool {
        guard !node.item.isFolder else { return false }
        switch node.collision {
        case .newerOnMac, .olderOnMac, .identical:
            return true
        case .new, .folderExists:
            return localMatch != nil
        }
    }

    private func versionComparisonSection(node: DriveArchiveTreeNode, localMatch: DriveItem?) -> some View {
        let archiveDate = node.item.current?.date ?? node.item.modified
        let archiveBytes = node.item.current?.size ?? 0

        let localDate: Date? = {
            if let localMatch {
                return localMatch.current?.date ?? localMatch.modified
            }
            switch node.collision {
            case .newerOnMac(let date), .olderOnMac(let date):
                return date
            default:
                return nil
            }
        }()
        let localBytes = localMatch?.current?.size

        return VStack(alignment: .leading, spacing: 8) {
            Text("Version Comparison")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            HStack(alignment: .top, spacing: 8) {
                comparisonCard(
                    title: "ARCHIVE",
                    titleColor: DriveTheme.systemAccent,
                    date: archiveDate,
                    byteCount: archiveBytes
                )

                comparisonCard(
                    title: "ON MY MAC",
                    titleColor: node.collision.isConflict ? DriveTheme.conflictAmber : .secondary,
                    date: localDate,
                    byteCount: localBytes
                )
            }
        }
    }

    private func comparisonCard(
        title: String,
        titleColor: Color,
        date: Date?,
        byteCount: Int64?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(titleColor)

            if let date {
                Text(date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Text("—")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let byteCount {
                Text("\(byteCount.formatted()) bytes")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            } else {
                Text("Unknown size")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }

    private func conflictResolutionSection(
        resolution: DriveArchiveConflictResolution,
        onSelectResolution: @escaping (DriveArchiveConflictResolution) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Conflict Resolution")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            Picker(
                "Conflict Resolution",
                selection: Binding(
                    get: { resolution },
                    set: { onSelectResolution($0) }
                )
            ) {
                ForEach(DriveArchiveConflictResolution.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("Conflict resolution")

            Text(resolution.explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metadataSection(node: DriveArchiveTreeNode) -> some View {
        let item = node.item
        return VStack(alignment: .leading, spacing: 6) {
            Text("Details")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                detailRow(label: "Kind", value: item.typeLabel)
                if !item.isFolder {
                    detailRow(label: "Size", value: item.displaySize)
                    detailRow(
                        label: "Versions",
                        value: "\(item.versions.count) \(item.versions.count == 1 ? "version" : "versions")"
                    )
                }
                detailRow(
                    label: "Modified",
                    value: (item.current?.date ?? item.modified).formatted(date: .abbreviated, time: .shortened)
                )
                detailRow(label: "Section", value: node.section.rawValue)
            }
            .padding(10)
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )
        }
    }

    private func detailRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption)
                .foregroundStyle(.primary)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func archiveOverviewInspector(
        archiveName: String,
        summary: DriveArchive.Summary,
        tree: DriveArchiveTree?
    ) -> some View {
        let unit = summary.kind == .drive ? "item" : "record"
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 10) {
                    Image(systemName: "lock.doc.fill")
                        .font(.title2)
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(archiveName)
                            .font(.headline)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Label("Verified offline", systemImage: "checkmark.shield.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(DriveTheme.encryptedGreen)
                    }
                }

                Divider()

                VStack(spacing: 6) {
                    detailRow(label: "Contents", value: "\(summary.count) \(unit)\(summary.count == 1 ? "" : "s")")
                    detailRow(
                        label: "Total Size",
                        value: ByteCountFormatter.string(fromByteCount: summary.bytes, countStyle: .file)
                    )
                    if let tree {
                        detailRow(label: "Conflicts", value: "\(tree.conflictCount)")
                    }
                }
                .padding(10)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )

                Text(
                    summary.kind == .drive
                        ? "Select any file or folder in the archive tree to inspect metadata, compare versions against On My Mac, or press Space for Quick Look."
                        : "Restoring creates a verified unencrypted repository snapshot under Backups on this Mac."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Creation Mode Inspector (Anchored Recovery Code)

    private func creationInspector(
        code: String,
        showCode: Binding<Bool>,
        savedCode: Binding<Bool>,
        copyFeedback: DriveCodeCopyFeedback,
        copyTickNow: Date,
        busy: Bool,
        onCopyCode: @escaping () -> Void
    ) -> some View {
        let isCopiedOnClipboard = copyFeedback.generation != nil
        let remainingSecs = copyFeedback.remainingSeconds(at: copyTickNow)
        let canConfirmSaved = showCode.wrappedValue || copyFeedback.hasCopied || savedCode.wrappedValue

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.title2)
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Labyrinth Recovery Code")
                            .font(.headline)
                        Text("40 characters · Client-side key")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Button {
                            showCode.wrappedValue.toggle()
                        } label: {
                            Label(showCode.wrappedValue ? "Hide" : "Reveal", systemImage: showCode.wrappedValue ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            onCopyCode()
                        } label: {
                            Label(
                                isCopiedOnClipboard ? "Copied" : "Copy Code",
                                systemImage: isCopiedOnClipboard ? "checkmark" : "doc.on.doc"
                            )
                            .foregroundStyle(isCopiedOnClipboard ? DriveTheme.encryptedGreen : .primary)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer(minLength: 0)
                    }

                    Group {
                        if showCode.wrappedValue {
                            Text(code)
                                .textSelection(.enabled)
                        } else {
                            Text(String(repeating: "•••• ", count: 10).trimmingCharacters(in: .whitespaces))
                                .textSelection(.disabled)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Recovery code hidden")
                        }
                    }
                    .font(.system(.callout, design: .monospaced))
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
                    .privacySensitive()
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                            .strokeBorder(
                                isCopiedOnClipboard ? DriveTheme.encryptedGreen.opacity(0.55) : DriveTheme.hairlineColor(contrast: contrast),
                                lineWidth: 1
                            )
                    )

                    HStack(alignment: .top, spacing: 6) {
                        if isCopiedOnClipboard, let remainingSecs {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(DriveTheme.encryptedGreen)
                                .padding(.top, 1)
                            Text("Copied to clipboard · auto-clears in \(remainingSecs)s")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(DriveTheme.encryptedGreen)
                                .monospacedDigit()
                        } else {
                            Image(systemName: "timer")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.top, 1)
                            Text("Copied recovery codes clear automatically after \(DriveCodeCopyFeedback.lifetime)s.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(12)
                .background(DriveTheme.elevatedControlFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(
                            isCopiedOnClipboard ? DriveTheme.encryptedGreen.opacity(0.45) : DriveTheme.hairlineColor(contrast: contrast),
                            lineWidth: 1
                        )
                )

                Text("Save this recovery code under the archive filename in your password manager. Anyone with both the file and the code can open it, and Drive cannot replace a lost code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("I saved the recovery code separately", isOn: savedCode)
                        .toggleStyle(.checkbox)
                        .font(.callout.weight(.medium))
                        .disabled(busy || !canConfirmSaved)

                    if !canConfirmSaved {
                        Text("Copy or reveal the recovery code above before confirming.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 20)
                    }
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Unlock & Completion Inspectors

    private func unlockInspector(archiveName: String?, isPractice: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.title2)
                        .foregroundStyle(DriveTheme.vaultIndigoGradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(isPractice ? "Practice Restore" : "Offline Verification")
                            .font(.headline)
                        Text(archiveName ?? "No archive selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Divider()

                Text(
                    isPractice
                        ? "This built-in eight-item sample uses a public practice code so you can test verification, Quick Look, and selective recovery without touching personal files."
                        : "Enter the 40-character Labyrinth recovery code saved when this archive was created. Every encrypted frame and block digest is authenticated locally before any files are restored."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 8) {
                    Label("Runs offline on this Mac", systemImage: "checkmark.shield")
                    Label("No ATProto sign-in required", systemImage: "person.slash")
                    Label("Inspect collisions before restoring", systemImage: "doc.text.magnifyingglass")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                )
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func completedInspector(message: String, outputURL: URL?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Operation Complete")
                            .font(.headline)
                        Text("Recovery code cleared from memory")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let outputURL {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Output")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(outputURL.lastPathComponent)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control, style: .continuous)
                    )
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Formatting Helpers

    private func statusSubtitle(for node: DriveArchiveTreeNode) -> String {
        switch node.collision {
        case .newerOnMac:
            return "Conflict · Newer on Mac"
        case .olderOnMac:
            return "Conflict · Older on Mac"
        case .identical:
            return "Identical to On My Mac"
        case .new:
            return node.item.isFolder ? "Folder · New" : "New"
        case .folderExists:
            return node.hasDescendantConflict ? "In Library · Contains conflicts" : "In Library"
        }
    }

    private func statusColor(for node: DriveArchiveTreeNode) -> Color {
        if node.collision.isConflict || node.hasDescendantConflict {
            return DriveTheme.conflictAmber
        }
        if node.collision == .new && !node.item.isFolder {
            return DriveTheme.systemAccent
        }
        return .secondary
    }
}
