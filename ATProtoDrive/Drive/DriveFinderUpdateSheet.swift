import SwiftUI
import DriveCore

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
