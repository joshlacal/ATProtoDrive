import Petrel
import SwiftUI

struct DriveAccountView: View {
    let account: AccountStore.Account
    let shared: Bool
    let session: BrowserSession
    let refreshToken: Int
    let library: DriveLibrary
    let queue: TransferQueue
    @Environment(AccountStore.self) private var accounts
    @State private var preferredSegment: SharedTeamsSegment = .teamDrives

    private var source: BrowserSource { .account(did: account.id, destination: .sharedDrive) }

    private var teamModel: DriveV3TeamDriveModel {
        accounts.teamDriveModel(for: account.id)
    }

    private var spaceList: SpaceListModel {
        accounts.spaceModel(for: account.id)
    }

    private var openedShare: SpaceRef? {
        guard session.path?.source == source, let address = session.path?.driveShareURI else { return nil }
        return try? SpaceRef(uriString: address)
    }

    private var openedTeamDrive: TeamDriveSummary? {
        guard session.path?.source == source, let uri = session.path?.driveTeamURI else { return nil }
        if let existing = teamModel.teamDrives.first(where: { $0.id == uri }) {
            return existing
        }
        guard let ref = try? SpaceRef(uriString: uri),
              ref.spaceType == DriveV3GroupHost.teamDriveSpaceType else { return nil }
        return TeamDriveSummary(
            spaceRef: ref,
            groupDID: ref.spaceDID,
            displayName: DriveV3TeamDriveModel.displayName(forSkey: ref.skey),
            ownerLabel: teamModel.formattedHandle(for: ref.spaceDID, fallbackAccount: account),
            memberCount: 1,
            itemCount: nil,
            totalBytes: nil,
            modifiedAt: nil,
            isEncrypted: true,
            grants: DriveV3TeamDriveBridge.defaultTeamRoles,
            members: [TeamDriveMember(did: account.id, handle: account.handle, role: .admin)],
            canAdminister: ref.spaceDID == account.id
        )
    }

    var body: some View {
        content
    }

    @ViewBuilder private var content: some View {
        if shared {
            if let teamDrive = openedTeamDrive,
               let storage = try? teamModel.makeTeamDriveStorage(
                   for: teamDrive.spaceRef,
                   groupDID: teamDrive.groupDID,
                   account: account
               ) {
                DriveWorkspace(
                    session: session,
                    refreshToken: refreshToken,
                    storage: storage,
                    library: library,
                    queue: queue,
                    account: account,
                    readOnly: false,
                    customLocation: teamDrive.displayName,
                    accessInspectorTarget: .teamDrive(teamDrive),
                    onCatalogLoaded: { catalog in
                        teamModel.recordStats(for: teamDrive.id, catalog: catalog)
                    }
                )
                .id(teamDrive.id)
            } else if let opened = openedShare,
                      let storage = try? DriveSpaces(account: account).openShare(opened.uriString()) {
                let spaceItem = SpaceItem(ref: opened, accountDID: account.id)
                let title = opened.spaceDID == account.id
                    ? "Shared Copy · \(opened.skey.prefix(8))"
                    : teamModel.formattedHandle(for: opened.spaceDID, fallbackAccount: account)
                DriveWorkspace(
                    session: session,
                    refreshToken: refreshToken,
                    storage: storage,
                    library: library,
                    queue: queue,
                    account: account,
                    readOnly: true,
                    customLocation: title,
                    accessInspectorTarget: .sharedSpace(spaceItem),
                    openShareStorage: storage
                )
                .id(opened.uriString())
            } else {
                SharedTeamsWorkspaceView(
                    account: account,
                    session: session,
                    refreshToken: refreshToken,
                    library: library,
                    queue: queue,
                    initialSegment: preferredSegment,
                    openTeamDrive: { drive in
                        preferredSegment = .teamDrives
                        var path = BrowserPath(source: source)
                        path.driveTeamURI = drive.id
                        session.navigate(to: path)
                    },
                    openSharedSpace: { ref in
                        preferredSegment = ref.spaceDID == account.id ? .sharedByMe : .sharedWithMe
                        var path = BrowserPath(source: source)
                        path.driveShareURI = ref.uriString()
                        session.navigate(to: path)
                    }
                )
            }
        } else if let storage = try? DriveSpaces(account: account).personal() {
            DriveWorkspace(session: session, refreshToken: refreshToken, storage: storage, library: library,
                           queue: queue, account: account)
        } else {
            ContentUnavailableView("Cannot Open My Drive", systemImage: "icloud.slash",
                                   description: Text("Reconnect your account to continue."))
        }
    }
}
