import Foundation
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
        let model = OmniPaletteModel(rows: rows, debounceDuration: .zero)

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
        let model = OmniPaletteModel(rows: rows, resolver: resolver, debounceDuration: .milliseconds(10))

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
        let model = OmniPaletteModel(rows: rows, debounceDuration: .milliseconds(250))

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
