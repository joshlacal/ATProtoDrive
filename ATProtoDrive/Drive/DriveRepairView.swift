import SwiftUI
import DriveCore

/// Shown when the server has an older copy than this Mac has seen.
struct DriveRepairView: View {
    @Bindable var model: DriveBrowser
    /// In a sheet over an offline copy. Otherwise it takes the place of the files.
    var isSheet = false

    /// Formats the ancestor folder trail for an item inside a repair catalog, or `nil` at root.
    nonisolated static func parentBreadcrumb(for item: DriveItem, in catalog: DriveCatalog?) -> String? {
        guard let catalog else { return nil }
        let ancestors = catalog.ancestors(of: item).map(\.name)
        return ancestors.isEmpty ? nil : ancestors.joined(separator: " › ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .fill(DriveTheme.conflictAmber.opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(DriveTheme.conflictAmber)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Your server has an older copy")
                        .font(.title2.bold())
                    Text("Nothing on this Mac or the server has been changed yet.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            Text("This can happen after a server is restored from an earlier backup. Review what this Mac can put back before choosing how to continue.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let busy = model.busyLabel ?? model.busy {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(busy)
                            .font(.callout.weight(.medium))
                        Text("You can cancel at any time without modifying existing server files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )
            }

            if let plan = model.repairPlan {
                VStack(alignment: .leading, spacing: 10) {
                    Text(plan.summary)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)

                    if plan.comparesFiles {
                        HStack(spacing: 8) {
                            metricCard(
                                title: "Will Put Back",
                                count: plan.missing.count,
                                tint: DriveTheme.encryptedGreen,
                                icon: "arrow.up.circle.fill"
                            )
                            metricCard(
                                title: "Earlier Version",
                                count: plan.outdated.count,
                                tint: DriveTheme.conflictAmber,
                                icon: "clock.arrow.circlepath"
                            )
                            metricCard(
                                title: "Unavailable",
                                count: plan.lost.count,
                                tint: plan.lost.isEmpty ? .secondary : DriveTheme.destructiveRed,
                                icon: "exclamationmark.circle"
                            )
                        }
                    }
                }
                .padding(12)
                .background(DriveTheme.subtleSurfaceFill, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
                )

                let referenceCatalog = plan.localCatalog ?? plan.catalog
                if !plan.missing.isEmpty {
                    itemGroup(
                        title: "Will be put back",
                        tint: DriveTheme.encryptedGreen,
                        items: plan.missing,
                        catalog: referenceCatalog
                    )
                }
                if !plan.outdated.isEmpty {
                    itemGroup(
                        title: "Will have an earlier version",
                        tint: DriveTheme.conflictAmber,
                        items: plan.outdated,
                        catalog: referenceCatalog
                    )
                }
                if !plan.lost.isEmpty {
                    itemGroup(
                        title: "Can't be recovered",
                        tint: DriveTheme.destructiveRed,
                        items: plan.lost,
                        catalog: referenceCatalog
                    )
                }

                if !plan.lost.isEmpty || !plan.outdated.isEmpty || !plan.comparesFiles {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "laptopcomputer.and.arrow.down")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                        Text("If another Mac keeps this drive offline, open Drive on that Mac too. It puts back what only it still has.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let error = isSheet ? model.sheetProblem : model.workspaceProblem {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .padding(.top, 1)
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DriveTheme.destructiveRed.opacity(0.09), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.destructiveRed.opacity(0.28), lineWidth: 1)
                )
            }

            Divider()

            HStack(spacing: 8) {
                if let plan = model.repairPlan, plan.comparesFiles, !plan.selectableIDs.isEmpty {
                    Button("Choose Files…") {
                        model.openServerRollbackRepair()
                    }
                    .disabled(model.busy != nil)
                    .help("Compare and choose individual items to restore in the Comparison Canvas")
                }

                Spacer()

                if model.busy != nil {
                    Button("Cancel") { model.cancel() }
                        .keyboardShortcut(.cancelAction)
                } else if isSheet {
                    Button("Not Now") { model.dialog = nil }
                        .keyboardShortcut(.cancelAction)
                }

                if let plan = model.repairPlan {
                    Button(plan.comparesFiles ? "Repair from This Mac" : "Open the Server's Copy") {
                        model.repair()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy != nil)
                } else {
                    Button("Check Again") { model.planRepair() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy != nil)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
        .background(DriveTheme.workspaceCanvas)
        .interactiveDismissDisabled(model.busy != nil)
        .onAppear { model.planRepair() }
    }

    private func metricCard(title: String, count: Int, tint: Color, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(count.formatted())
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(count > 0 ? .primary : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
        )
    }

    private func itemGroup(title: String, tint: Color, items: [DriveItem], catalog: DriveCatalog?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(tint)
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text("\(items.count.formatted()) \(items.count == 1 ? "item" : "items")")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 {
                            Divider().padding(.leading, 34)
                        }
                        let breadcrumb = Self.parentBreadcrumb(for: item, in: catalog)
                        HStack(spacing: 8) {
                            if item.isFolder {
                                Image(systemName: "folder.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(DriveTheme.folderCyanGradient)
                                    .frame(width: 18, height: 18)
                            } else {
                                DriveIcon(item: item, size: 18)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let breadcrumb {
                                    Text(breadcrumb)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.head)
                                }
                            }
                            Spacer(minLength: 8)
                            if let size = item.current?.size {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .font(.system(.caption, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(CGFloat(items.count) * 34 + 8, 138))
            .background(DriveTheme.inputSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineDivider, lineWidth: 1)
            )
        }
    }
}
