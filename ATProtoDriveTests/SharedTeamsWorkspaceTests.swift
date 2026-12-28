import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("Shared & Teams Workspace")
struct SharedTeamsWorkspaceTests {
    @Test("sidebar renames sharedDrive destination to Shared & Teams while keeping all account rows")
    func sidebarSharedAndTeamsLabel() {
        let did = "did:plc:alice000000000000000000"
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: did, handle: "alice.bsky.social")],
            openedRepositories: []
        )
        let accountRows = rows.filter { $0.accountDID == did }
        #expect(accountRows.count == AccountDestination.allCases.count)
        let sharedRow = accountRows.first { $0.accountDestination == .sharedDrive }
        #expect(sharedRow?.title == "Shared & Teams")
        #expect(sharedRow?.symbolName == "person.2")
    }

    @Test("BrowserPath distinguishes Team Drive URI from Shared Copy URI")
    func browserPathTeamDriveRouting() {
        let source: BrowserSource = .account(did: "did:plc:alice000000000000000000", destination: .sharedDrive)
        var teamPath = BrowserPath(source: source)
        teamPath.driveTeamURI = "at:space/did:plc:group000000000000000000/blue.catbird.drive.team/product-design"

        var sharePath = BrowserPath(source: source)
        sharePath.driveShareURI = "at:space/did:plc:bob00000000000000000000/blue.catbird.drive.share/copy-1"

        #expect(teamPath != sharePath)
        #expect(teamPath.driveTeamURI != nil)
        #expect(teamPath.driveShareURI == nil)
    }

    @Test("Team Drive key and display name helpers normalize human names")
    func teamDriveKeyAndDisplayName() {
        #expect(DriveV3TeamDriveModel.makeSpaceKey(from: "Product Design & Q4") == "product-design-q4")
        #expect(DriveV3TeamDriveModel.displayName(forSkey: "product-design-q4") == "Product Design Q4")
        #expect(DriveV3TeamDriveModel.displayName(forSkey: "shared_assets") == "Shared Assets")
    }

    @Test("Team Drive role grants fail closed and produce private org.atgrp.policy")
    func teamDriveRoleGrantsFailClosed() throws {
        let emptyFallback = DriveV3TeamDriveModel.policyGrants(for: [])
        #expect(emptyFallback == [SpaceGroupRoleGrant(role: "admin", read: true, write: true)])

        let allRoles = DriveV3TeamDriveModel.policyGrants(for: [.admin, .member, .readOnly])
        #expect(allRoles.count == 3)
        #expect(allRoles.contains(SpaceGroupRoleGrant(role: "admin", read: true, write: true)))
        #expect(allRoles.contains(SpaceGroupRoleGrant(role: "member", read: true, write: true)))
        #expect(allRoles.contains(SpaceGroupRoleGrant(role: "reader", read: true, write: false)))

        let policy = try DriveV3TeamDriveBridge.makePrivatePolicy(roles: allRoles, unlisted: true)
        let summary = SpacePolicyHelper.summarizePolicy(.unexpected(try policy.asTypedUnknown()))
        #expect(summary == .group(publicRead: false, unlisted: true, grants: allRoles))
    }

    @Test("DriveShareAccess.addReaders adds readers via putMembers and confirms readback")
    func shareAccessAddReaders() async throws {
        let owner = "did:plc:owner000000000000000000"
        let reader = "did:plc:reader00000000000000000"
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.shareType, skey: "copy-abc123")

        actor MemberStore {
            var members: [SpaceMemberEntry] = []
            func put(_ dids: [String]) {
                for did in dids where !members.contains(where: { $0.did == did }) {
                    members.append(SpaceMemberEntry(did: did, read: true, write: false))
                }
            }
            func all() -> [SpaceMemberEntry] { members }
        }
        let store = MemberStore()

        let access = try DriveShareAccess(
            ref: ref,
            owner: owner,
            validate: {},
            list: { _ in
                let entries = await store.all().map { entry in
                    ComAtprotoMemberspaceListMembers.Member(
                        did: try! DID(didString: entry.did),
                        read: entry.read,
                        write: entry.write
                    )
                }
                return ComAtprotoMemberspaceListMembers.Output(cursor: nil, members: entries)
            },
            remove: { _ in }
        )

        let readers = try await DriveReaders.resolve(reader, owner: owner) { _ in nil }
        let updated = try await access.addReaders(readers) { input in
            await store.put(input.members.map { $0.did.didString() })
        }

        #expect(updated.count == 1)
        #expect(updated.first?.did == reader)
        #expect(updated.first?.read == true)
        #expect(updated.first?.write == false)
    }
}
