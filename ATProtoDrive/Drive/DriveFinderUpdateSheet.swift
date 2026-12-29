import SwiftUI

enum DriveFinderUpdateNotice: Equatable, Sendable {
    case encrypted
    case unencrypted

    var message: String {
        switch self {
        case .encrypted:
            "Files and folder names are encrypted on this Mac before upload."
        case .unencrypted:
            "The server can read uploaded files. Turn on end-to-end encryption or use Backups to encrypt files before uploading."
        }
    }

    var systemImage: String {
        switch self {
        case .encrypted: "lock.shield.fill"
        case .unencrypted: "exclamationmark.triangle"
        }
    }

    static func resolve(hasAccount: Bool, isEncrypted: Bool) -> Self? {
        guard hasAccount else { return nil }
        return isEncrypted ? .encrypted : .unencrypted
    }
}

struct DriveFinderUpdateSheet: View {
    let plan: DriveFinderUpdate
    @Bindable var model: DriveBrowser

    private var location: String {
        model.account.map { "My Drive · \($0.handle)" } ?? (model.library.isSample ? "On My Mac · Sample" : "On My Mac")
    }

    var body: some View {
        DriveComparisonCanvas(mode: .finderUpdate(plan), location: location, model: model) {
            model.dialog = nil
        }
        .frame(minWidth: 920, minHeight: 580)
        .interactiveDismissDisabled(model.busy != nil)
    }
}
