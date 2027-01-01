import DriveCore
import SwiftUI

/// Asks for the account's name before its locked My Drive is deleted.
struct DriveStartOverSheet: View {
    let handle: String
    let busy: Bool
    let problem: String?
    let cancel: () -> Void
    let confirm: () -> Void
    @State private var typed = ""

    private var confirmed: Bool { DriveStartOver.confirms(typed, handle: handle) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Start Over with an Empty Drive?", systemImage: "exclamationmark.triangle.fill")
                .font(.title3.bold())
                .foregroundStyle(.primary, .red)
            Text("This permanently deletes everything in My Drive for \(handle), on your account server and on all your devices, including changes that haven’t uploaded. It can’t be undone.")
                .fixedSize(horizontal: false, vertical: true)
            Text("If you may still find the recovery code, cancel. Shared folders added to this drive will also disappear from it. On My Mac, your other accounts, and your posts and profile are not affected.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Type \(Text(handle).bold()) to confirm.")
                TextField("Account handle", text: $typed, prompt: Text(handle))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .autocorrectionDisabled()
                    .disabled(busy)
                    .accessibilityLabel("Type \(handle) to confirm")
            }
            if let problem {
                Text(problem)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if busy { ProgressView("Deleting My Drive").controlSize(.small) }
                Spacer(minLength: 0)
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button("Delete and Start Over", role: .destructive, action: confirm)
                    .disabled(busy || !confirmed)
            }
        }
        .padding(24)
        .frame(width: 460)
        .interactiveDismissDisabled(busy)
    }
}
