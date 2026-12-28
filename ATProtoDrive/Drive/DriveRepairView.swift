import SwiftUI
import DriveCore

/// Shown when the server has an older copy than this Mac has seen.
struct DriveRepairView: View {
    @Bindable var model: DriveBrowser
    /// In a sheet over an offline copy. Otherwise it takes the place of the files.
    var isSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Your server has an older copy", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90").font(.title2.bold())
            Text("Your server has an older copy of this drive. This can happen after a server is restored from a backup. Nothing has been changed.")
                .fixedSize(horizontal: false, vertical: true)
            if let plan = model.repairPlan {
                Text(plan.summary).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                if !plan.missing.isEmpty { names("Will be put back", plan.missing) }
                if !plan.outdated.isEmpty { names("Will have an earlier version", plan.outdated) }
                if !plan.lost.isEmpty { names("Can't be recovered", plan.lost) }
                if !plan.lost.isEmpty || !plan.outdated.isEmpty || !plan.comparesFiles {
                    Text("If another Mac keeps this drive offline, open Drive on that Mac too. It puts back what only it still has.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error = model.problem { Text(error).foregroundStyle(.red).textSelection(.enabled).lineLimit(4) }
            HStack {
                if let busy = model.busyLabel ?? model.busy { ProgressView(busy).controlSize(.small) }
                Spacer()
                if model.busy != nil {
                    Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                } else if isSheet {
                    Button("Not Now") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                }
                if let plan = model.repairPlan {
                    Button(plan.comparesFiles ? "Repair from This Mac" : "Open the Server's Copy") { model.repair() }
                        .buttonStyle(.borderedProminent).disabled(model.busy != nil)
                } else {
                    Button("Check Again") { model.planRepair() }.disabled(model.busy != nil)
                }
            }
        }
        .padding(22).frame(width: 480)
        .interactiveDismissDisabled(model.busy != nil)
        .onAppear { model.planRepair() }
    }

    private func names(_ title: String, _ items: [DriveItem]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { item in
                        HStack(spacing: 8) {
                            DriveIcon(item: item, size: 18)
                            Text(item.name).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(height: min(CGFloat(items.count) * 24 + 16, 136))
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        }
    }
}
