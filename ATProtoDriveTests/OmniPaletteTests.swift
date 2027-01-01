import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ATProtoDrive

@Suite("Unified Omni-Palette")
struct OmniPaletteTests {
    // MARK: - Identifier Classification

    @Test("classifies valid handles, stripping leading @ and lowercasing")
    func classifiesHandles() {
        #expect(ATProtoIdentifierClassification.classify("alice.bsky.social") == .handle("alice.bsky.social"))
        #expect(ATProtoIdentifierClassification.classify("  @Bob.Example.COM ") == .handle("bob.example.com"))
        #expect(ATProtoIdentifierClassification.classify("alice.test") == .handle("alice.test"))
    }

    @Test("ignores plain words and multi-term location queries as handles")
    func ignoresPlainLocationQueries() {
        #expect(ATProtoIdentifierClassification.classify("") == nil)
        #expect(ATProtoIdentifierClassification.classify("   ") == nil)
        #expect(ATProtoIdentifierClassification.classify("Files") == nil)
        #expect(ATProtoIdentifierClassification.classify("bob backups") == nil)
        #expect(ATProtoIdentifierClassification.classify("On My Mac") == nil)
    }

    @Test("classifies valid PLC and Web DIDs and ignores incomplete DIDs")
    func classifiesDIDs() {
        let plc = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let web = "did:web:alice.example.com"
        #expect(ATProtoIdentifierClassification.classify(plc) == .did(plc))
        #expect(ATProtoIdentifierClassification.classify(web) == .did(web))
        #expect(ATProtoIdentifierClassification.classify("did:plc:short") == nil)
        #expect(ATProtoIdentifierClassification.classify("did:unknown:123") == nil)
    }

    @Test("classifies canonical and legacy Space URIs and flags invalid Space URI syntax")
    func classifiesSpaceURIs() {
        let canonical = "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/space.swan.drive/self"
        guard case .spaceURI(let ref) = ATProtoIdentifierClassification.classify(canonical) else {
            Issue.record("Expected canonical Space URI to classify as .spaceURI")
            return
        }
        #expect(ref.canonicalURI == canonical)
        #expect(ref.authorityDID == "did:plc:4hqjfn7m6n5hno3doamuhgef")
        #expect(ref.spaceType == "space.swan.drive")
        #expect(ref.skey == "self")
        #expect(ref.isLegacyConverted == false)

        let legacy = "at://did:plc:4hqjfn7m6n5hno3doamuhgef/space/space.swan.drive/team"
        guard case .spaceURI(let legacyRef) = ATProtoIdentifierClassification.classify(legacy) else {
            Issue.record("Expected legacy Space URI to classify as .spaceURI")
            return
        }
        #expect(legacyRef.canonicalURI == "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/space.swan.drive/team")
        #expect(legacyRef.isLegacyConverted == true)

        guard case .invalidSpaceURI = ATProtoIdentifierClassification.classify("at:space/not-a-valid-uri") else {
            Issue.record("Expected malformed Space URI to classify as .invalidSpaceURI")
            return
        }
    }

    // MARK: - Live Resolver

    @Test("ATProtoIdentifierResolver resolves handles and DIDs via PublicRepositoryServing")
    func resolvesHandleAndDID() async throws {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let resolver = ATProtoIdentifierResolver(repositoryService: service)

        let handleResult = try await resolver.resolve(.handle("alice.test"))
        #expect(handleResult.repository == .fixture)
        #expect(handleResult.repository?.pdsHost == "alice.example")

        let didResult = try await resolver.resolve(.did(ResolvedRepository.fixture.did))
        #expect(didResult.repository == .fixture)
    }

    @Test("ATProtoIdentifierResolver propagates failures from PublicRepositoryServing")
    func propagatesResolutionFailure() async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        await service.fail(with: .transport("PDS unreachable"))
        let resolver = ATProtoIdentifierResolver(repositoryService: service)

        await #expect(throws: BrowserFailure.self) {
            _ = try await resolver.resolve(.handle("offline.example.com"))
        }
    }

    // MARK: - OmniPaletteModel

    @MainActor
    @Test("filters DriveSidebarProjection rows while excluding utility rows")
    func filtersSidebarLocations() {
        let alice = SidebarAccountSummary(did: "did:plc:one", handle: "alice.example")
        let recent = OpenedRepositorySummary(
            did: "did:plc:4hqjfn7m6n5hno3doamuhgef",
            handle: "bob.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [alice],
            openedRepositories: [recent],
            showDeveloperTools: true
        )
        let model = OmniPaletteModel(rows: rows, showDeveloperTools: true, debounceDuration: .zero)

        #expect(model.matchingLocations.allSatisfy { $0.section != .utilities })

        model.handleQueryChange("bob.example.com")
        #expect(model.matchingLocations.map(\.source) == [.openedPublicRepository(did: recent.did)])
        #expect(model.resolutionActions.count == 2)
        #expect(model.effectiveHighlightedRowID == .openPublicRepository("bob.example.com"))
        #expect(model.signInHandleForShortcut == "bob.example.com")
    }

    @MainActor
    @Test("addAccount intent prioritizes Sign In action for typed handles")
    func addAccountIntentPrioritizesSignIn() {
        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [])
        let model = OmniPaletteModel(rows: rows, intent: .addAccount, debounceDuration: .zero)

        model.handleQueryChange("alice.bsky.social")
        #expect(model.resolutionActions.first?.id == .signInAccount("alice.bsky.social"))
        #expect(model.effectiveHighlightedRowID == .signInAccount("alice.bsky.social"))
    }

    @MainActor
    @Test("debounced live resolution updates state and supports keyboard navigation")
    func liveResolutionAndKeyboardNavigation() async throws {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let resolver = ATProtoIdentifierResolver(repositoryService: service)
        let recent = OpenedRepositorySummary(
            did: ResolvedRepository.fixture.did,
            handle: "alice.test",
            pdsURL: ResolvedRepository.fixture.pdsURL
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [],
            openedRepositories: [recent],
            showDeveloperTools: true
        )
        let model = OmniPaletteModel(rows: rows, showDeveloperTools: true, resolver: resolver, debounceDuration: .milliseconds(10))

        model.handleQueryChange("alice.test")
        #expect(model.resolutionState.isResolving)

        // Wait briefly for the 10ms debounced resolution task to finish
        for _ in 0 ..< 40 {
            if model.resolutionState.resolvedRepository != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(model.resolutionState.resolvedRepository == .fixture)
        #expect(model.orderedRowIDs == [
            .location(.openedPublicRepository(did: recent.did)),
            .openPublicRepository("alice.test"),
            .signInAccount("alice.test")
        ])

        // Default highlight is the primary live resolution action
        #expect(model.effectiveHighlightedRowID == .openPublicRepository("alice.test"))

        // Down arrow moves to Sign In
        model.moveSelection(delta: 1)
        #expect(model.effectiveHighlightedRowID == .signInAccount("alice.test"))

        // Up arrow moves back to Open Public Repository, then to the matching Location row
        model.moveSelection(delta: -1)
        #expect(model.effectiveHighlightedRowID == .openPublicRepository("alice.test"))
        model.moveSelection(delta: -1)
        #expect(model.effectiveHighlightedRowID == .location(.openedPublicRepository(did: recent.did)))
    }

    @MainActor
    @Test("Space URI resolves synchronously without network calls and shows inline error on invalid syntax")
    func spaceURIResolution() {
        let rows = DriveSidebarProjection.rows(accounts: [], openedRepositories: [])
        let model = OmniPaletteModel(rows: rows, showDeveloperTools: true, debounceDuration: .milliseconds(250))

        let validURI = "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/space.swan.drive/self"
        model.handleQueryChange(validURI)
        #expect(model.resolutionState.resolvedSpace?.canonicalURI == validURI)
        #expect(model.resolutionActions.count == 1)
        #expect(model.effectiveHighlightedRowID == .openSpace(validURI))
        #expect(model.activeInlineError == nil)

        model.handleQueryChange("at:space/bad")
        #expect(model.resolutionActions.isEmpty)
        #expect(model.activeInlineError != nil)
    }

    @MainActor
    @Test("BrowserSession presentOmniPalette and dismissOmniPalette manage state and intent")
    func sessionPresentationHelpers() {
        let session = BrowserSession(selectedSource: .global(.localDrive))
        #expect(session.isLocationPickerPresented == false)
        #expect(session.omniPaletteIntent == .general)

        session.presentOmniPalette(intent: .openSpace)
        #expect(session.isLocationPickerPresented == true)
        #expect(session.omniPaletteIntent == .openSpace)

        session.dismissOmniPalette()
        #expect(session.isLocationPickerPresented == false)
        #expect(session.omniPaletteIntent == .general)
    }

    // MARK: - Action Lifecycle & Stale Completion Guards

    @MainActor
    @Test("stale cancelled action A finishing while B is pending does not clear B's busy state, task, or commit navigation")
    func cancelledActionFinishingDoesNotClobberNewerPendingAction() async {
        let model = OmniPaletteModel(rows: [], debounceDuration: .zero)
        let gateA = ActionGate()
        let gateB = ActionGate()

        // 1. Start Action A
        let actionA = model.runAction(.openPublicRepository) {
            await gateA.suspendIgnoringCancellation()
            return {
                gateA.markCommitted()
            }
        }
        let taskA = model.currentActionTask
        #expect(actionA != nil)
        #expect(taskA != nil)
        #expect(model.isBusy == true)
        #expect(model.isOpeningRepository == true)
        #expect(model.activeActionID == actionA)
        await gateA.waitUntilStarted()

        // 2. Cancel Action A (e.g. Escape)
        model.cancelActiveAction()
        #expect(model.isBusy == false)
        #expect(model.isOpeningRepository == false)
        #expect(model.activeActionID == nil)
        #expect(model.currentActionTask == nil)

        // 3. Start Action B while A is still in flight
        let actionB = model.runAction(.signIn(handle: "bob.example.com")) {
            await gateB.suspendHandlingCancellation()
            try Task.checkCancellation()
            return {
                gateB.markCommitted()
            }
        }
        let taskB = model.currentActionTask
        #expect(actionB != nil)
        #expect(actionB != actionA)
        #expect(taskB != nil)
        #expect(model.isBusy == true)
        #expect(model.isSigningIn == true)
        #expect(model.signingInHandle == "bob.example.com")
        #expect(model.activeActionID == actionB)
        await gateB.waitUntilStarted()

        // 4. Let Action A finish completely while Action B is still pending
        gateA.release()
        await taskA?.value

        // A's stale completion and defer must not commit, set errors, or disturb B
        #expect(gateA.didCommit == false)
        #expect(model.footerError == nil)
        #expect(model.isBusy == true)
        #expect(model.isSigningIn == true)
        #expect(model.signingInHandle == "bob.example.com")
        #expect(model.activeActionID == actionB)
        #expect(model.currentActionTask != nil)

        // 5. B must remain cancellable
        model.cancelActiveAction()
        await taskB?.value

        #expect(gateB.didReceiveCancellation == true)
        #expect(gateB.didCommit == false)
        #expect(model.isBusy == false)
        #expect(model.isSigningIn == false)
        #expect(model.signingInHandle == nil)
        #expect(model.activeActionID == nil)
        #expect(model.currentActionTask == nil)
        #expect(model.footerError == nil)
    }

    @MainActor
    @Test("stale cancelled action A failing does not populate footerError or block B from committing")
    func cancelledActionFailureDoesNotPopulateErrorOrBlockNewerAction() async {
        let model = OmniPaletteModel(rows: [], debounceDuration: .zero)
        let gateA = ActionGate()
        let gateB = ActionGate()

        // 1. Start Action A
        let actionA = model.runAction(.openPublicRepository) {
            await gateA.suspendIgnoringCancellation()
            throw BrowserFailure.transport("Stale repository failure")
        }
        let taskA = model.currentActionTask
        #expect(actionA != nil)
        await gateA.waitUntilStarted()

        // 2. Cancel A and start B
        model.cancelActiveAction()
        let actionB = model.runAction(.openSpace) {
            await gateB.suspendHandlingCancellation()
            return {
                gateB.markCommitted()
            }
        }
        let taskB = model.currentActionTask
        #expect(actionB != nil)
        #expect(model.isBusy == true)
        #expect(model.isOpeningSpace == true)
        await gateB.waitUntilStarted()

        // 3. Let stale A fail while B is pending
        gateA.release()
        await taskA?.value

        #expect(model.footerError == nil)
        #expect(model.isBusy == true)
        #expect(model.isOpeningSpace == true)
        #expect(model.activeActionID == actionB)

        // 4. Let B complete normally
        gateB.release()
        await taskB?.value

        #expect(gateB.didCommit == true)
        #expect(model.isBusy == false)
        #expect(model.isOpeningSpace == false)
        #expect(model.activeActionID == nil)
        #expect(model.footerError == nil)
    }

    // MARK: - Wrapping Navigation, Grouping & Smart URL/AT-URI Recognition

    @MainActor
    @Test("keyboard navigation wraps cleanly across top and bottom boundaries")
    func keyboardNavigationWraps() {
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: "did:plc:alice", handle: "alice.example")],
            openedRepositories: []
        )
        let model = OmniPaletteModel(rows: rows, debounceDuration: .zero)
        let ids = model.orderedRowIDs
        #expect(ids.count > 2)
        #expect(model.effectiveHighlightedRowID == ids.first)

        // Up arrow from first item wraps to last
        model.moveSelection(delta: -1)
        #expect(model.effectiveHighlightedRowID == ids.last)

        // Down arrow from last item wraps back to first
        model.moveSelection(delta: 1)
        #expect(model.effectiveHighlightedRowID == ids.first)
    }

    @MainActor
    @Test("groups sidebar matches into On My Mac, Accounts, and Recent Repositories matching orderedRowIDs")
    func groupsLocationsAndMatchesOrderedRowIDs() {
        let alice = SidebarAccountSummary(did: "did:plc:alice", handle: "alice.example")
        let recent = OpenedRepositorySummary(
            did: "did:plc:4hqjfn7m6n5hno3doamuhgef",
            handle: "bob.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [alice],
            openedRepositories: [recent],
            showDeveloperTools: true
        )
        let model = OmniPaletteModel(rows: rows, showDeveloperTools: true, debounceDuration: .zero)

        #expect(model.groupedLocationSections.map(\.title) == [
            "On My Mac",
            "alice.example",
            "Recent Repositories"
        ])
        let flattened = model.groupedLocationSections.flatMap { group in
            group.rows.map { OmniPaletteRowID.location($0.source) }
        }
        #expect(model.orderedRowIDs == flattened)

        // Switching intent prioritizes resolution actions ahead of location matches
        model.selectIntent(.openPublicRepository)
        model.handleQueryChange("bob.example.com")
        #expect(model.orderedRowIDs.first == .openPublicRepository("bob.example.com"))
    }

    @Test("normalizes pasted Bluesky profile URLs and non-space AT URIs while preserving Space URIs")
    func normalizesBlueskyURLsAndATURIs() {
        let profileURL = OmniPaletteModel.normalizedIdentifierInput(
            from: "https://bsky.app/profile/alice.bsky.social/post/3lbk2q8m9x22a"
        )
        #expect(profileURL.normalized == "alice.bsky.social")
        #expect(profileURL.note == "Extracted from Bluesky URL")

        let didURL = OmniPaletteModel.normalizedIdentifierInput(
            from: "bsky.app/profile/did:plc:4hqjfn7m6n5hno3doamuhgef"
        )
        #expect(didURL.normalized == "did:plc:4hqjfn7m6n5hno3doamuhgef")
        #expect(didURL.note == "Extracted from Bluesky URL")

        let recordURI = OmniPaletteModel.normalizedIdentifierInput(
            from: "at://did:plc:4hqjfn7m6n5hno3doamuhgef/app.bsky.feed.post/3lbk2q8m9x22a"
        )
        #expect(recordURI.normalized == "did:plc:4hqjfn7m6n5hno3doamuhgef")
        #expect(recordURI.note == "Repository from AT URI")

        let spaceURI = "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/space.swan.drive/self"
        let spaceParsed = OmniPaletteModel.normalizedIdentifierInput(from: spaceURI)
        #expect(spaceParsed.normalized == spaceURI)
        #expect(spaceParsed.note == nil)

        let legacySpaceURI = "at://did:plc:4hqjfn7m6n5hno3doamuhgef/space/space.swan.drive/team"
        let legacyParsed = OmniPaletteModel.normalizedIdentifierInput(from: legacySpaceURI)
        #expect(legacyParsed.normalized == legacySpaceURI)
        #expect(legacyParsed.note == nil)
    }

    @MainActor
    @Test("pasted Bluesky profile URL triggers live resolution and note badge")
    func pastedBlueskyURLResolvesInModel() async throws {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let resolver = ATProtoIdentifierResolver(repositoryService: service)
        let model = OmniPaletteModel(rows: [], showDeveloperTools: true, resolver: resolver, debounceDuration: .zero)

        model.handleQueryChange("https://bsky.app/profile/alice.test")
        #expect(model.detectedIdentifier == .handle("alice.test"))
        #expect(model.extractedIdentifierNote == "Extracted from Bluesky URL")
        #expect(model.resolutionActions.first?.id == .openPublicRepository("alice.test"))

        for _ in 0 ..< 30 {
            if model.resolutionState.resolvedRepository != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.resolutionState.resolvedRepository == .fixture)
    }

    @MainActor
    @Test("standard mode Omni-Palette retains Team Drives and My Drive sections while hiding developer rows")
    func standardModeOmniPaletteVisibility() {
        let alice = SidebarAccountSummary(did: "did:plc:alice", handle: "alice.example")
        let recent = OpenedRepositorySummary(
            did: "did:plc:4hqjfn7m6n5hno3doamuhgef",
            handle: "bob.example.com",
            pdsURL: URL(string: "https://pds.example.com")!
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [alice],
            openedRepositories: [recent],
            showDeveloperTools: false
        )
        let model = OmniPaletteModel(rows: rows, debounceDuration: .zero)

        model.handleQueryChange("team drives")
        #expect(model.matchingLocations.map(\.source) == [.account(did: alice.did, destination: .teamDrives)])

        model.handleQueryChange("sync & vault")
        #expect(model.matchingLocations.map(\.source) == [.account(did: alice.did, destination: .syncAndVault)])

        model.handleQueryChange("alice starred")
        #expect(model.matchingLocations.map(\.source) == [.account(did: alice.did, destination: .driveStarred)])

        model.handleQueryChange("public records")
        #expect(model.matchingLocations.isEmpty)
    }

    // MARK: - Mode-Aware Gating, Share Deep Links & Drive-First Space Routing

    @MainActor
    @Test("standard mode hides developer intent chips and protocol placeholder copy while developer mode restores them")
    func modeAwareIntentChipsAndPlaceholders() {
        let standardModel = OmniPaletteModel(rows: [], showDeveloperTools: false, debounceDuration: .zero)
        #expect(standardModel.visibleIntents == [.general, .addAccount])
        #expect(!OmniPaletteIntent.general.placeholder(showDeveloperTools: false).contains("at:space/"))
        #expect(!OmniPaletteIntent.general.placeholder(showDeveloperTools: false).contains("DID"))

        let explicitSpaceModel = OmniPaletteModel(
            rows: [],
            intent: .openSpace,
            showDeveloperTools: false,
            debounceDuration: .zero
        )
        #expect(explicitSpaceModel.visibleIntents == [.general, .openSpace, .addAccount])

        let devModel = OmniPaletteModel(rows: [], showDeveloperTools: true, debounceDuration: .zero)
        #expect(devModel.visibleIntents == [.general, .openPublicRepository, .openSpace, .addAccount])
        #expect(OmniPaletteIntent.general.placeholder(showDeveloperTools: true).contains("at:space/"))
    }

    @MainActor
    @Test("standard mode omits public repository actions and gates non-Drive Spaces with an inline explanation")
    func standardModeResolutionActionGating() {
        let accountDID = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let otherDID = "did:plc:z72i7hdynmk6r22z27h6tvur"
        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: accountDID, handle: "alice.example")],
            openedRepositories: [],
            showDeveloperTools: false
        )
        let model = OmniPaletteModel(rows: rows, showDeveloperTools: false, debounceDuration: .zero)
        model.selectedSpaceAccountDID = accountDID

        // Handles offer only Sign In (no Open Public Repository).
        model.handleQueryChange("bob.example.com")
        #expect(model.resolutionActions.map(\.id) == [.signInAccount("bob.example.com")])
        #expect(model.effectiveHighlightedRowID == .signInAccount("bob.example.com"))

        // Bare DIDs offer no public repository action in standard mode.
        model.handleQueryChange(otherDID)
        #expect(model.resolutionActions.isEmpty)

        // Drive share, Team Drive, and owned personal library Spaces remain openable in standard mode.
        let shareURI = "at:space/\(otherDID)/\(SpaceDriveStorage.shareType)/share01"
        model.handleQueryChange(shareURI)
        #expect(model.resolutionActions.map(\.id) == [.openSpace(shareURI)])
        #expect(model.developerToolsRequiredMessage == nil)

        let teamURI = "at:space/\(otherDID)/\(DriveV3GroupHost.teamDriveSpaceType)/team01"
        model.handleQueryChange(teamURI)
        #expect(model.resolutionActions.map(\.id) == [.openSpace(teamURI)])
        #expect(model.developerToolsRequiredMessage == nil)

        let ownPersonalURI = "at:space/\(accountDID)/\(SpaceDriveStorage.personalType)/self"
        model.handleQueryChange(ownPersonalURI)
        #expect(model.resolutionActions.map(\.id) == [.openSpace(ownPersonalURI)])
        #expect(model.developerToolsRequiredMessage == nil)

        // Another account's personal Drive Space requires Developer Tools.
        let otherPersonalURI = "at:space/\(otherDID)/\(SpaceDriveStorage.personalType)/self"
        model.handleQueryChange(otherPersonalURI)
        #expect(model.resolutionActions.isEmpty)
        #expect(model.developerToolsRequiredMessage != nil)
        #expect(model.activeInlineError == model.developerToolsRequiredMessage)

        // Generic non-Drive Space URIs are blocked with a clear inline notice until Developer Tools is enabled.
        let genericSpaceURI = "at:space/\(otherDID)/space.swan.drive/self"
        model.handleQueryChange(genericSpaceURI)
        #expect(model.resolutionActions.isEmpty)
        #expect(model.developerToolsRequiredMessage != nil)
        #expect(model.activeInlineError != nil)

        model.updateShowDeveloperTools(true)
        #expect(model.developerToolsRequiredMessage == nil)
        #expect(model.resolutionActions.map(\.id) == [.openSpace(genericSpaceURI)])
    }

    @MainActor
    @Test("normalizes ATProtoDrive share deep links and rejects OAuth callback URLs")
    func normalizesShareDeepLinksAndRejectsOAuthCallbacks() {
        let authority = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let canonicalShareURI = "at:space/\(authority)/\(SpaceDriveStorage.shareType)/share42"

        let primaryLink = "blue.catbird.atprotodrive://share?uri=\(canonicalShareURI)"
        let primaryParsed = OmniPaletteModel.normalizedIdentifierInput(from: primaryLink)
        #expect(primaryParsed.normalized == canonicalShareURI)
        #expect(primaryParsed.note == "ATProtoDrive Share Link")

        let shortSchemeLink = "atprotodrive://share?uri=\(canonicalShareURI)"
        let shortParsed = OmniPaletteModel.normalizedIdentifierInput(from: shortSchemeLink)
        #expect(shortParsed.normalized == canonicalShareURI)
        #expect(shortParsed.note == "ATProtoDrive Share Link")

        let cleanPathLink = "blue.catbird.atprotodrive://share/\(authority)/share42"
        let cleanPathParsed = OmniPaletteModel.normalizedIdentifierInput(from: cleanPathLink)
        #expect(cleanPathParsed.normalized == canonicalShareURI)
        #expect(cleanPathParsed.note == "ATProtoDrive Share Link")

        let model = OmniPaletteModel(rows: [], showDeveloperTools: false, debounceDuration: .zero)
        model.handleQueryChange(primaryLink)
        #expect(model.extractedIdentifierNote == "ATProtoDrive Share Link")
        #expect(model.resolutionActions.map(\.id) == [.openSpace(canonicalShareURI)])
        #expect(model.effectiveHighlightedRowID == .openSpace(canonicalShareURI))

        // OAuth callback URLs must be strictly rejected and yield no openable action.
        let oauthCallback = "blue.catbird.atprotodrive:/callback?code=abc123&state=xyz&iss=https://bsky.social"
        model.handleQueryChange(oauthCallback)
        #expect(model.detectedIdentifier == nil)
        #expect(model.extractedIdentifierNote == nil)
        #expect(model.resolutionActions.isEmpty)
    }

    @MainActor
    @Test("routes opened Spaces by spaceType to Shared with Me, Team Drives, My Drive, or raw Spaces inspector")
    func routesOpenedSpacesBySpaceType() {
        let accountDID = "did:plc:4hqjfn7m6n5hno3doamuhgef"
        let groupDID = "did:plc:z72i7hdynmk6r22z27h6tvur"
        let suiteName = "OmniPaletteSpaceRoutingTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let session = BrowserSession(selectedSource: .global(.localDrive))

        // 1. Share Space routes directly to Shared with Me with BrowserPath.driveShareURI populated.
        let shareURI = "at:space/\(groupDID)/\(SpaceDriveStorage.shareType)/share01"
        let shareDest = OmniSpaceDestination.resolve(
            spaceType: SpaceDriveStorage.shareType,
            authorityDID: groupDID,
            canonicalURI: shareURI,
            accountDID: accountDID,
            intent: .general,
            showDeveloperTools: false
        )
        #expect(shareDest == .sharedDrive(uri: shareURI))
        session.presentOmniPalette()
        OmniSpaceDestination.apply(shareDest, accountDID: accountDID, session: session, userDefaults: userDefaults)
        #expect(session.isLocationPickerPresented == false)
        #expect(session.selectedSource == .account(did: accountDID, destination: .sharedDrive))
        #expect(session.path?.driveShareURI == shareURI)

        // 2. Team Drive Space persists in TeamDriveLocalStore and routes directly to Team Drives.
        let teamURI = "at:space/\(groupDID)/\(DriveV3GroupHost.teamDriveSpaceType)/team01"
        let teamDest = OmniSpaceDestination.resolve(
            spaceType: DriveV3GroupHost.teamDriveSpaceType,
            authorityDID: groupDID,
            canonicalURI: teamURI,
            accountDID: accountDID,
            intent: .general,
            showDeveloperTools: false
        )
        #expect(teamDest == .teamDrives(uri: teamURI))
        session.presentOmniPalette()
        OmniSpaceDestination.apply(teamDest, accountDID: accountDID, session: session, userDefaults: userDefaults)
        #expect(session.isLocationPickerPresented == false)
        #expect(session.selectedSource == .account(did: accountDID, destination: .teamDrives))
        #expect(session.path?.driveTeamSpaceURI == teamURI)
        #expect(TeamDriveLocalStore.loadCustomSpaceURIs(for: accountDID, userDefaults: userDefaults).contains(teamURI))

        // 3. Owned personal library Space routes directly to My Drive.
        let personalURI = "at:space/\(accountDID)/\(SpaceDriveStorage.personalType)/self"
        let personalDest = OmniSpaceDestination.resolve(
            spaceType: SpaceDriveStorage.personalType,
            authorityDID: accountDID,
            canonicalURI: personalURI,
            accountDID: accountDID,
            intent: .general,
            showDeveloperTools: false
        )
        #expect(personalDest == .personalDrive)
        session.presentOmniPalette()
        OmniSpaceDestination.apply(personalDest, accountDID: accountDID, session: session, userDefaults: userDefaults)
        #expect(session.selectedSource == .account(did: accountDID, destination: .drive))

        // 4. Generic Space or explicit .openSpace intent in developer mode routes to raw Spaces inspector.
        let genericURI = "at:space/\(groupDID)/space.swan.drive/self"
        let genericDest = OmniSpaceDestination.resolve(
            spaceType: "space.swan.drive",
            authorityDID: groupDID,
            canonicalURI: genericURI,
            accountDID: accountDID,
            intent: .general,
            showDeveloperTools: true
        )
        #expect(genericDest == .rawSpacesInspector(uri: genericURI))
        session.presentOmniPalette(intent: .openSpace)
        OmniSpaceDestination.apply(genericDest, accountDID: accountDID, session: session, userDefaults: userDefaults)
        #expect(session.selectedSource == .account(did: accountDID, destination: .spaces))
        #expect(session.pendingOpenSpaceURI == genericURI)

        let explicitDevShareDest = OmniSpaceDestination.resolve(
            spaceType: SpaceDriveStorage.shareType,
            authorityDID: groupDID,
            canonicalURI: shareURI,
            accountDID: accountDID,
            intent: .openSpace,
            showDeveloperTools: true
        )
        #expect(explicitDevShareDest == .rawSpacesInspector(uri: shareURI))
    }

    @MainActor
    @Test("searching Sync & Vault in Omni-Palette lists one entry per connected account and omits disconnected accounts")
    func omniPaletteMatchesSyncAndVaultPerConnectedAccount() {
        let alice = SidebarAccountSummary(did: "did:plc:alice", handle: "alice.bsky.social")
        let bob = SidebarAccountSummary(did: "did:plc:bob", handle: "bob.bsky.social")
        let disconnected = SidebarAccountSummary(
            did: "did:plc:offline",
            handle: "offline.bsky.social",
            isDisconnected: true,
            disconnectSummary: "Session expired",
            needsReconnect: true
        )
        let rows = DriveSidebarProjection.rows(
            accounts: [alice, bob, disconnected],
            openedRepositories: [],
            showDeveloperTools: false
        )
        let model = OmniPaletteModel(rows: rows, debounceDuration: .zero)

        model.handleQueryChange("Sync & Vault")
        #expect(model.matchingLocations.map(\.source) == [
            .account(did: alice.did, destination: .syncAndVault),
            .account(did: bob.did, destination: .syncAndVault)
        ])
        #expect(model.matchingLocations.allSatisfy { $0.title == "Sync & Vault" && $0.symbolName == "lock.shield.fill" })
    }

    @MainActor
    @Test("renders offscreen Omni Palette Dark and Light snapshots when snapshot dir is configured")
    func captureOmniPaletteSnapshotsIfRequested() throws {
        guard let dir = try Self.snapshotOutputDirectory() else {
            return
        }

        let rows = DriveSidebarProjection.rows(
            accounts: [.init(did: "did:plc:4hqjfn7m6n5hno3doamuhgef", handle: "alice.bsky.social")],
            openedRepositories: [
                OpenedRepositorySummary(
                    did: "did:plc:z72i7hdynmk6r22z27h6tvur",
                    handle: "bsky.app",
                    pdsURL: URL(string: "https://bsky.social")!
                )
            ],
            showDeveloperTools: true
        )

        let paletteView = ZStack {
            DriveTheme.workspaceCanvas
            OmniLocationPaletteView(
                rows: rows,
                current: .global(.localDrive),
                intent: .general,
                showDeveloperTools: true,
                onSelectLocation: { _ in }
            )
            .padding(24)
        }

        try Self.renderSnapshot(
            view: paletteView.preferredColorScheme(.dark),
            appearance: NSAppearance(named: .darkAqua),
            size: CGSize(width: 640, height: 540),
            to: dir.appendingPathComponent("omni-palette-dark.png")
        )
        try Self.renderSnapshot(
            view: paletteView.preferredColorScheme(.light),
            appearance: NSAppearance(named: .aqua),
            size: CGSize(width: 640, height: 540),
            to: dir.appendingPathComponent("omni-palette-light.png")
        )
    }

    static func snapshotOutputDirectory() throws -> URL? {
        guard let raw = ProcessInfo.processInfo.environment["ATPROTODRIVE_OMNI_SNAPSHOT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let dir: URL
        if raw.hasPrefix("/") {
            dir = URL(fileURLWithPath: raw, isDirectory: true)
        } else {
            dir = FileManager.default.temporaryDirectory
                .appendingPathComponent(raw, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    static func renderSnapshot<V: View>(
        view: V,
        appearance: NSAppearance?,
        size: CGSize,
        settleDuration: TimeInterval = 0.12,
        to url: URL
    ) throws {
        ensureAppKitInitialized()
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.appearance = appearance

        let isDark = appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.appearance = appearance
        window.backgroundColor = isDark
            ? NSColor(calibratedRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
            : NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)
        window.isOpaque = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(settleDuration))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            Issue.record("Failed to allocate bitmap rep for \(url.lastPathComponent)")
            return
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(data.count > 4_000)
        try data.write(to: url)
        print("OMNI_SNAPSHOT_WRITTEN=\(url.path)")
    }
}

@MainActor
private final class ActionGate {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var didReceiveCancellation = false
    private(set) var didCommit = false

    func markCommitted() {
        didCommit = true
    }

    func suspendIgnoringCancellation() async {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func suspendHandlingCancellation() async {
        await withTaskCancellationHandler {
            started = true
            startWaiter?.resume()
            startWaiter = nil
            if released || Task.isCancelled { return }
            await withCheckedContinuation { continuation in
                if released || Task.isCancelled {
                    continuation.resume()
                } else {
                    releaseWaiter = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.markCancelledAndRelease()
            }
        }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation in
            startWaiter = continuation
        }
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    private func markCancelledAndRelease() {
        didReceiveCancellation = true
        release()
    }
}
