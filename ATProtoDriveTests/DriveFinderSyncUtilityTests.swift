import Foundation
import Testing
@testable import ATProtoDrive

@Suite("Finder & Sync utility")
struct DriveFinderSyncUtilityTests {
    @Test("finder-sync deep link round-trips bare, domain-targeted, and connect-account routes")
    func finderSyncDeepLinkRoundTrip() {
        let bareURL = DriveDeepLink.finderSyncURL()
        #expect(DriveDeepLinkRoute.parse(bareURL) == .finderSync(domainID: nil, connectAccount: false))

        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:alice123")
        let domainURL = DriveDeepLink.finderSyncURL(domainID: domainID)
        #expect(DriveDeepLinkRoute.parse(domainURL) == .finderSync(domainID: domainID, connectAccount: false))

        let connectURL = DriveDeepLink.finderSyncURL(domainID: domainID, connectAccount: true)
        #expect(DriveDeepLinkRoute.parse(connectURL) == .finderSync(domainID: domainID, connectAccount: true))

        let routeURL = DriveDeepLinkRoute.finderSync(domainID: "local", connectAccount: true).url()
        #expect(routeURL != nil)
        #expect(routeURL.flatMap(DriveDeepLinkRoute.parse) == .finderSync(domainID: "local", connectAccount: true))
    }

    @Test("legacy finder deep links continue routing to Finder settings")
    func legacyFinderDeepLinkPreserved() {
        let legacyURL = DriveDeepLink.finderSettingsURL()
        #expect(DriveDeepLinkRoute.parse(legacyURL) == .settings(tab: .finder, accountDID: nil))
    }

    @MainActor
    @Test("openFinderSyncUtility selects Finder & Sync destination and propagates domain and connect state")
    func sessionOpensFinderSyncUtility() {
        let session = BrowserSession(selectedSource: .global(.localDrive))
        let domainID = DriveDomainDescriptor.domainRawID(forAccountDID: "did:plc:alice123")

        session.openFinderSyncUtility(selectingDomainID: domainID, showConnectAccount: true)

        #expect(session.selectedSource == .global(.finderSync))
        #expect(session.path?.source == .global(.finderSync))
        #expect(session.finderUtilitySelectedDomainID == domainID)
        #expect(session.isFinderUtilityConnectAccountExpanded == true)

        session.openFinderSyncUtility(selectingDomainID: nil, showConnectAccount: false)
        #expect(session.finderUtilitySelectedDomainID == domainID)
        #expect(session.isFinderUtilityConnectAccountExpanded == false)
    }

    @Test("utility projection includes personal accounts, Team Drives, and On My Mac with sync health parity")
    func projectionIncludesPersonalTeamAndLocalDomains() {
        let aliceDID = "did:plc:alice123"
        let bobDID = "did:plc:bob456"
        let teamSpaceURI = "at://did:plc:alice123/blue.catbird.drive.space/design"
        let teamRecord = DrivePersistedTeamDriveRecord(
            spaceURI: teamSpaceURI,
            groupDID: "did:plc:teamdesign",
            accountDID: aliceDID,
            displayName: "Design Team"
        )

        let aliceDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: aliceDID)
        let bobDomainID = DriveDomainDescriptor.domainRawID(forAccountDID: bobDID)
        let teamDomainID = DriveDomainDescriptor.domainRawID(forTeamSpaceURI: teamSpaceURI)
        let localDomainID = DriveDomainDescriptor.localDomainRawID

        let config = DriveFinderConfig(
            enabledAccountDIDs: [aliceDID],
            accountHandles: [aliceDID: "alice.bsky.social"],
            enabledTeamDrives: [teamRecord],
            localDriveEnabled: true,
            pausedAccountDIDs: []
        )

        let accounts: [SidebarAccountSummary] = [
            SidebarAccountSummary(did: bobDID, handle: "bob.bsky.social", isDisconnected: true, needsReconnect: true),
            SidebarAccountSummary(did: aliceDID, handle: "alice.bsky.social")
        ]

        let statuses: [String: DriveDomainSyncStatus] = [
            aliceDomainID: DriveDomainSyncStatus(
                domainID: aliceDomainID,
                accountDID: aliceDID,
                displayName: "alice.bsky.social",
                state: .syncing,
                pendingChangesCount: 3,
                remoteRevision: 42,
                localGeneration: 19
            ),
            teamDomainID: DriveDomainSyncStatus(
                domainID: teamDomainID,
                accountDID: aliceDID,
                displayName: "Design Team",
                state: .vaultLocked,
                remoteRevision: 7,
                localGeneration: 4
            )
        ]

        let rows = DriveFinderUtilityProjection.rows(
            config: config,
            accounts: accounts,
            statuses: statuses,
            registeredDomainIDs: [aliceDomainID, teamDomainID, localDomainID],
            userEnabledDomainIDs: [aliceDomainID, localDomainID],
            busyDomainIDs: [aliceDomainID]
        )

        #expect(rows.count == 4)
        #expect(rows.map(\.id) == [aliceDomainID, bobDomainID, teamDomainID, localDomainID])

        let aliceRow = rows[0]
        #expect(aliceRow.isMounted == true)
        #expect(aliceRow.needsSystemEnablement == false)
        #expect(aliceRow.isBusy == true)
        #expect(aliceRow.syncStateSummary == "Syncing 3 pending")
        #expect(aliceRow.revisionSummary == "Remote r42 · Local g19")

        let bobRow = rows[1]
        #expect(bobRow.isMounted == false)
        #expect(bobRow.effectiveState == .authRequired)
        #expect(bobRow.syncStateSummary == "Unmounted")
        #expect(bobRow.subtitle == "Disconnected account")

        let teamRow = rows[2]
        #expect(teamRow.isMounted == true)
        #expect(teamRow.needsSystemEnablement == true)
        #expect(teamRow.effectiveState == .vaultLocked)
        #expect(teamRow.teamSpaceURI == teamSpaceURI)
        #expect(teamRow.syncStateSummary == "Approval needed")
        #expect(teamRow.revisionSummary == "Remote r7 · Local g4")
        #expect(teamRow.subtitle == "Team Drive · alice.bsky.social")

        let localRow = rows[3]
        #expect(localRow.supportsCloudSync == false)
        #expect(localRow.isMounted == true)
        #expect(localRow.syncStateSummary == "In Finder")
    }

    @Test("maintenance feedback helpers produce concise plain-text summaries")
    func maintenanceFeedbackSummaries() {
        let emptyEviction = DriveEvictionResult(evictedItemCount: 0, reclaimedBytes: 0, skippedPendingCount: 0)
        #expect(DriveFinderUtilityProjection.evictionFeedback(for: emptyEviction) == "No downloaded cloud copies needed eviction.")

        let partialEviction = DriveEvictionResult(
            evictedItemCount: 1,
            reclaimedBytes: 1_048_576,
            skippedPendingCount: 2,
            skippedPinnedCount: 3
        )
        let summary = DriveFinderUtilityProjection.evictionFeedback(for: partialEviction)
        #expect(summary.contains("Evicted 1 file"))
        #expect(summary.contains("Kept 3 pinned"))
        #expect(summary.contains("Kept 2 pending edits"))

        #expect(DriveFinderUtilityProjection.staleCleanupFeedback(removedCount: 0) == "No stale Finder domains found.")
        #expect(DriveFinderUtilityProjection.staleCleanupFeedback(removedCount: 1) == "Removed 1 stale Finder domain.")
        #expect(DriveFinderUtilityProjection.staleCleanupFeedback(removedCount: 3) == "Removed 3 stale Finder domains.")
    }
}
