//
//  RecordStudioTests.swift
//  ATProtoDriveTests
//

import AppKit
import Foundation
import Petrel
import SwiftUI
import Testing
@testable import ATProtoDrive

struct RecordStudioTests {
    @Test("Bidirectional JSON-to-field sync preserves unknown nested fields and $type metadata")
    func bidirectionalSyncPreservesUnknownFieldsAndType() throws {
        let initialJSON = """
        {
          "$type": "app.bsky.feed.post",
          "createdAt": "2025-02-18T14:19:44.108Z",
          "facets": [
            {
              "features": [
                {
                  "$type": "app.bsky.richtext.facet#tag",
                  "tag": "atproto"
                }
              ],
              "index": {
                "byteEnd": 12,
                "byteStart": 4
              }
            }
          ],
          "langs": [
            "en"
          ],
          "text": "Initial post"
        }
        """

        let fields = RecordStudioDocumentSync.extractFields(
            from: initialJSON,
            collection: "app.bsky.feed.post"
        )
        let textField = try #require(fields.first(where: { $0.key == "text" }))
        #expect(fields.contains(where: { $0.key == "createdAt" }))
        #expect(fields.contains(where: { $0.key == "langs" }))
        #expect(fields.contains(where: { $0.key == "facets" }))

        var updatedTextField = textField
        updatedTextField.kind = .text(value: "Updated post in Record Studio", isMultiline: true, maxGraphemes: 300)

        let updatedJSON = RecordStudioDocumentSync.applyingFieldUpdate(
            updatedTextField,
            to: initialJSON,
            collection: "app.bsky.feed.post"
        )

        let data = try #require(updatedJSON.data(using: .utf8))
        let parsed = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(parsed["$type"] as? String == "app.bsky.feed.post")
        #expect(parsed["text"] as? String == "Updated post in Record Studio")
        #expect(parsed["createdAt"] as? String == "2025-02-18T14:19:44.108Z")
        #expect(parsed["langs"] as? [String] == ["en"])
        let facets = try #require(parsed["facets"] as? [[String: Any]])
        #expect(facets.count == 1)
    }

    @Test("Live diff engine calculates exact added, removed, and unchanged lines")
    func diffEngineCalculatesLineChanges() {
        let base = """
        {
          "$type": "app.bsky.feed.post",
          "createdAt": "2025-02-18T14:19:44.108Z",
          "text": "Old text"
        }
        """
        let working = """
        {
          "$type": "app.bsky.feed.post",
          "createdAt": "2025-02-18T14:22:09.412Z",
          "text": "New text"
        }
        """

        let cleanDiff = RecordStudioDiffEngine.diff(base: base, working: base)
        #expect(!cleanDiff.hasChanges)
        #expect(cleanDiff.addedCount == 0)
        #expect(cleanDiff.removedCount == 0)

        let changedDiff = RecordStudioDiffEngine.diff(base: base, working: working)
        #expect(changedDiff.hasChanges)
        #expect(changedDiff.addedCount == 2)
        #expect(changedDiff.removedCount == 2)
        #expect(changedDiff.lines.contains(where: { $0.kind == .removed && $0.text.contains("Old text") }))
        #expect(changedDiff.lines.contains(where: { $0.kind == .added && $0.text.contains("New text") }))
    }

    @Test("Structured blob attachment binds $type blob without cursor placement")
    func blobAttachmentBindsIntoEmbedAndTopLevelFields() throws {
        let basePost = """
        {
          "$type": "app.bsky.feed.post",
          "createdAt": "2025-02-18T14:22:09.412Z",
          "text": "Hello with image"
        }
        """
        let attachment = RecordStudioBlobAttachment(
            cid: "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku",
            mimeType: "image/png",
            size: 428_236,
            filename: "studio-draft-04.png"
        )

        let postWithImage = RecordStudioDocumentSync.insertingBlob(
            attachment,
            at: "embed.images[0]",
            into: basePost,
            collection: "app.bsky.feed.post"
        )
        let postData = try #require(postWithImage.data(using: .utf8))
        let postDict = try #require(JSONSerialization.jsonObject(with: postData) as? [String: Any])
        #expect(postDict["$type"] as? String == "app.bsky.feed.post")
        #expect(postDict["text"] as? String == "Hello with image")

        let embed = try #require(postDict["embed"] as? [String: Any])
        #expect(embed["$type"] as? String == "app.bsky.embed.images")
        let images = try #require(embed["images"] as? [[String: Any]])
        let firstImage = try #require(images.first?["image"] as? [String: Any])
        #expect(firstImage["$type"] as? String == "blob")
        #expect(firstImage["mimeType"] as? String == "image/png")
        #expect(firstImage["size"] as? Int == 428_236)
        let ref = try #require(firstImage["ref"] as? [String: Any])
        #expect(ref["$link"] as? String == attachment.cid)

        let customWithBlob = RecordStudioDocumentSync.insertingBlob(
            attachment,
            at: "avatar",
            into: #"{"$type":"com.example.profile","name":"Alice"}"#,
            collection: "com.example.profile"
        )
        let customData = try #require(customWithBlob.data(using: .utf8))
        let customDict = try #require(JSONSerialization.jsonObject(with: customData) as? [String: Any])
        let avatar = try #require(customDict["avatar"] as? [String: Any])
        #expect(avatar["$type"] as? String == "blob")
        #expect(customDict["name"] as? String == "Alice")
    }

    @MainActor
    @Test("Session unsaved-draft guard, validation, revert, and markSaved lifecycle")
    func sessionDraftGuardRevertAndSave() throws {
        let row = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreig7oldcid12345678904k2q",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2025-02-18T14:19:44.108Z","text":"Original"}"#
        )
        let session = RecordStudioSession.forEditing(record: row)

        #expect(session.isEditing)
        #expect(!session.isDirty)
        #expect(!session.canSave) // Disabled when no diff exists

        var didClose = false
        session.requestClose { didClose = true }
        #expect(didClose)
        #expect(!session.pendingCloseConfirmation)

        // Edit via structured field
        let textField = try #require(session.fields.first(where: { $0.key == "text" }))
        var editedField = textField
        editedField.kind = .text(value: "Edited inline", isMultiline: true, maxGraphemes: 300)
        session.updateField(editedField)

        #expect(session.isDirty)
        #expect(session.canSave)

        // Requesting close while dirty triggers inline confirmation strip instead of closing
        didClose = false
        session.requestClose { didClose = true }
        #expect(!didClose)
        #expect(session.pendingCloseConfirmation)

        // Invalid raw JSON disables Save and reports plain-language error
        session.updateRawJSON("{ broken json")
        #expect(session.validationError != nil)
        #expect(!session.canSave)

        // Revert restores baseline and clears dirty + error state
        session.revertDraft()
        #expect(!session.isDirty)
        #expect(session.validationError == nil)
        #expect(!session.pendingCloseConfirmation)

        // Edit again and markSaved updates CID and clears diff
        session.updateField(editedField)
        #expect(session.isDirty)
        session.markSaved(cid: "bafyreinewcid99999999999999")
        #expect(!session.isDirty)
        #expect(session.baseCID == "bafyreinewcid99999999999999")
        #expect(!session.canSave)
    }

    @MainActor
    @Test("Inline inspector reference stack manages breadcrumbs and AT-URI parsing")
    func inspectorReferenceStackNavigation() throws {
        let parsed = try #require(ParsedATURI.parse("at://did:plc:bob/app.bsky.feed.post/3lbk2p4x7w19c"))
        #expect(parsed.authority == "did:plc:bob")
        #expect(parsed.collection == "app.bsky.feed.post")
        #expect(parsed.rkey == "3lbk2p4x7w19c")
        #expect(ParsedATURI.parse("https://example.com/not-at-uri") == nil)

        let stack = InspectorReferenceStack(rootTitle: "Record")
        #expect(!stack.isDrilledDown)
        #expect(stack.breadcrumbs == ["Record"])

        let reply = InspectorReferenceItem(
            title: "Referenced Reply",
            uri: "at://did:plc:bob/app.bsky.feed.post/3lbk2p4x7w19c"
        )
        stack.push(reply)
        #expect(stack.isDrilledDown)
        #expect(stack.breadcrumbs == ["Record", "Referenced Reply"])
        #expect(stack.current == reply)

        let parent = InspectorReferenceItem(
            title: "Referenced Record",
            uri: "at://did:plc:carol/app.bsky.feed.post/3lbk2p4x7w00a"
        )
        stack.push(parent)
        #expect(stack.breadcrumbs == ["Record", "Referenced Reply", "Referenced Record"])

        stack.popTo(index: 1)
        #expect(stack.breadcrumbs == ["Record", "Referenced Reply"])

        stack.pop()
        #expect(!stack.isDrilledDown)
        #expect(stack.breadcrumbs == ["Record"])
    }

    @MainActor
    @Test("Inspector record switch protects dirty draft on Cancel and switches on intentional discard")
    func inspectorRecordSwitchProtectsDraftAndAllowsIntentionalDiscard() throws {
        let pdsURL = try #require(URL(string: "https://bsky.social"))
        let scope = RepositoryScope.publicRepository(did: "did:plc:alice", pdsURL: pdsURL)
        let rowA = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreig7cidrecorda0000000001",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2025-02-18T14:19:44.108Z","text":"Original A"}"#
        )
        let rowB = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22b",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22b",
            cid: "bafyreig7cidrecordb0000000002",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2025-02-18T14:25:10.000Z","text":"Record B body"}"#
        )
        let locatorB = RecordLocator(
            scope: scope,
            uri: rowB.uri,
            collection: rowB.collection,
            rkey: rowB.rkey,
            cid: rowB.cid
        )

        let browserSession = BrowserSession()
        var activeStudio = RecordStudioSession.forEditing(record: rowA)
        let originalStudio = activeStudio

        // Make unsaved edits on Record A
        let textField = try #require(activeStudio.fields.first(where: { $0.key == "text" }))
        var editedField = textField
        editedField.kind = .text(value: "Unsaved draft on A", isMultiline: true, maxGraphemes: 300)
        activeStudio.updateField(editedField)
        #expect(activeStudio.isDirty)

        // Inspector requests Record B while Record A has unsaved edits
        browserSession.pendingStudioRecord = locatorB
        let handledFirst = PublicRecordPresentation.handlePendingStudioRecord(
            session: browserSession,
            repositoryScope: scope,
            collection: "app.bsky.feed.post",
            rows: [rowA, rowB],
            canWrite: true,
            currentStudio: activeStudio
        ) { nextSession in
            activeStudio = nextSession
        }
        #expect(handledFirst)
        #expect(browserSession.pendingStudioRecord == nil)
        #expect(activeStudio === originalStudio)
        #expect(originalStudio.pendingCloseConfirmation)
        #expect(originalStudio.pendingTransition?.confirmTitle == "Discard & Switch")
        #expect(originalStudio.workingJSON.contains("Unsaved draft on A"))

        // Cancel ("Keep Editing") preserves the original dirty draft
        originalStudio.cancelPendingTransition()
        #expect(!originalStudio.pendingCloseConfirmation)
        #expect(activeStudio === originalStudio)
        #expect(originalStudio.isDirty)
        #expect(originalStudio.workingJSON.contains("Unsaved draft on A"))

        // Re-request Record B and confirm intentional discard & switch
        browserSession.pendingStudioRecord = locatorB
        let handledSecond = PublicRecordPresentation.handlePendingStudioRecord(
            session: browserSession,
            repositoryScope: scope,
            collection: "app.bsky.feed.post",
            rows: [rowA, rowB],
            canWrite: true,
            currentStudio: activeStudio
        ) { nextSession in
            activeStudio = nextSession
        }
        #expect(handledSecond)
        #expect(originalStudio.pendingCloseConfirmation)

        originalStudio.confirmPendingTransition()
        #expect(!originalStudio.pendingCloseConfirmation)
        #expect(activeStudio !== originalStudio)
        #expect(activeStudio.recordURI == rowB.uri)
        #expect(activeStudio.rkey == rowB.rkey)
        #expect(!activeStudio.isDirty)
        #expect(activeStudio.workingJSON.contains("Record B body"))
    }

    @MainActor
    @Test("Reopening the same record from inspector protects dirty draft on Cancel and reloads on discard")
    func reopeningSameRecordProtectsDraftAndAllowsIntentionalReload() throws {
        let pdsURL = try #require(URL(string: "https://bsky.social"))
        let scope = RepositoryScope.publicRepository(did: "did:plc:alice", pdsURL: pdsURL)
        let rowA = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreig7cidrecorda0000000001",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2025-02-18T14:19:44.108Z","text":"Original A"}"#
        )
        let locatorA = RecordLocator(
            scope: scope,
            uri: rowA.uri,
            collection: rowA.collection,
            rkey: rowA.rkey,
            cid: rowA.cid
        )

        let browserSession = BrowserSession()
        var activeStudio = RecordStudioSession.forEditing(record: rowA)
        let originalStudio = activeStudio

        let textField = try #require(activeStudio.fields.first(where: { $0.key == "text" }))
        var editedField = textField
        editedField.kind = .text(value: "In-progress edits on A", isMultiline: true, maxGraphemes: 300)
        activeStudio.updateField(editedField)
        #expect(activeStudio.isDirty)

        // Reopening the same record routes through the unsaved-changes guard
        browserSession.pendingStudioRecord = locatorA
        let handled = PublicRecordPresentation.handlePendingStudioRecord(
            session: browserSession,
            repositoryScope: scope,
            collection: "app.bsky.feed.post",
            rows: [rowA],
            canWrite: true,
            currentStudio: activeStudio
        ) { nextSession in
            activeStudio = nextSession
        }
        #expect(handled)
        #expect(browserSession.pendingStudioRecord == nil)
        #expect(activeStudio === originalStudio)
        #expect(originalStudio.pendingCloseConfirmation)
        #expect(originalStudio.pendingTransition?.confirmTitle == "Discard & Reload")

        // Cancel preserves the in-progress edits
        originalStudio.cancelPendingTransition()
        #expect(!originalStudio.pendingCloseConfirmation)
        #expect(activeStudio === originalStudio)
        #expect(originalStudio.workingJSON.contains("In-progress edits on A"))

        // Confirming discard reloads a clean session for the same record
        browserSession.pendingStudioRecord = locatorA
        PublicRecordPresentation.handlePendingStudioRecord(
            session: browserSession,
            repositoryScope: scope,
            collection: "app.bsky.feed.post",
            rows: [rowA],
            canWrite: true,
            currentStudio: activeStudio
        ) { nextSession in
            activeStudio = nextSession
        }
        originalStudio.confirmPendingTransition()
        #expect(activeStudio !== originalStudio)
        #expect(activeStudio.recordURI == rowA.uri)
        #expect(!activeStudio.isDirty)
        #expect(activeStudio.workingJSON.contains("Original A"))
    }

    @MainActor
    @Test("Browser navigation out of inline studio protects dirty draft on Cancel and completes on discard")
    func browserNavigationOutOfStudioProtectsDirtyDraft() throws {
        let pdsURL = try #require(URL(string: "https://bsky.social"))
        let scope = RepositoryScope.publicRepository(did: "did:plc:alice", pdsURL: pdsURL)
        let source = BrowserSource.account(did: "did:plc:alice", destination: .publicRecords)
        let postsPath = BrowserPath(
            source: source,
            components: [
                .repository(scope),
                .collection(scope: scope, collection: "app.bsky.feed.post")
            ]
        )
        let profilesPath = BrowserPath(
            source: source,
            components: [
                .repository(scope),
                .collection(scope: scope, collection: "app.bsky.actor.profile")
            ]
        )

        let browserSession = BrowserSession(selectedSource: source)
        browserSession.navigate(to: postsPath)
        #expect(browserSession.path == postsPath)

        let rowA = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreig7cidrecorda0000000001",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2025-02-18T14:19:44.108Z","text":"Original A"}"#
        )
        var studioSession: RecordStudioSession? = RecordStudioSession.forEditing(record: rowA)
        let dirtyStudio = try #require(studioSession)
        browserSession.registerActiveStudio(dirtyStudio) {
            studioSession = nil
        }

        // Dirty the draft
        let textField = try #require(dirtyStudio.fields.first(where: { $0.key == "text" }))
        var editedField = textField
        editedField.kind = .text(value: "Unsaved navigation draft", isMultiline: true, maxGraphemes: 300)
        dirtyStudio.updateField(editedField)

        // Attempting to navigate to another collection is blocked by the unsaved-changes guard
        browserSession.navigate(to: profilesPath)
        #expect(browserSession.path == postsPath)
        #expect(studioSession === dirtyStudio)
        #expect(dirtyStudio.pendingCloseConfirmation)

        // Cancel preserves the draft and stays on the current collection
        dirtyStudio.cancelPendingTransition()
        #expect(!dirtyStudio.pendingCloseConfirmation)
        #expect(browserSession.path == postsPath)
        #expect(dirtyStudio.isDirty)
        #expect(dirtyStudio.workingJSON.contains("Unsaved navigation draft"))

        // Intentional discard closes the studio and completes navigation to the new collection
        browserSession.navigate(to: profilesPath)
        #expect(dirtyStudio.pendingCloseConfirmation)
        dirtyStudio.confirmPendingTransition()
        #expect(studioSession == nil)
        #expect(browserSession.activeStudioSession == nil)
        #expect(browserSession.path == profilesPath)

        // Verify goBack() is also guarded when a dirty studio is active on the new collection
        let profileRow = RecordRow(
            uri: "at://did:plc:alice/app.bsky.actor.profile/self",
            collection: "app.bsky.actor.profile",
            rkey: "self",
            cid: "bafyreig7cidprofile0000000003",
            json: #"{"$type":"app.bsky.actor.profile","displayName":"Alice"}"#
        )
        var profileStudio: RecordStudioSession? = RecordStudioSession.forEditing(record: profileRow)
        let dirtyProfileStudio = try #require(profileStudio)
        browserSession.registerActiveStudio(dirtyProfileStudio) {
            profileStudio = nil
        }
        let nameField = try #require(dirtyProfileStudio.fields.first(where: { $0.key == "displayName" }))
        var editedName = nameField
        editedName.kind = .text(value: "Alice Updated", isMultiline: false, maxGraphemes: nil)
        dirtyProfileStudio.updateField(editedName)

        browserSession.goBack()
        #expect(browserSession.path == profilesPath)
        #expect(dirtyProfileStudio.pendingCloseConfirmation)
        dirtyProfileStudio.cancelPendingTransition()
        #expect(browserSession.path == profilesPath)
        #expect(dirtyProfileStudio.workingJSON.contains("Alice Updated"))

        browserSession.goBack()
        dirtyProfileStudio.confirmPendingTransition()
        #expect(profileStudio == nil)
        #expect(browserSession.path == postsPath)
    }

    @MainActor
    @Test("renders offscreen Record Document Studio split snapshot when snapshot dir is configured")
    func captureRecordStudioSnapshotIfRequested() async throws {
        guard let dir = try OmniPaletteTests.snapshotOutputDirectory() else {
            return
        }

        let row = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreig7oldcid12345678904k2q",
            json: #"{"$type":"app.bsky.feed.post","createdAt":"2026-12-28T14:19:44.108Z","langs":["en","fr","de","ja"],"text":"Original post text"}"#
        )
        let studioSession = RecordStudioSession.forEditing(record: row)
        if var textField = studioSession.fields.first(where: { $0.key == "text" }) {
            textField.kind = .text(value: "Polished Record Document Studio with live diff pills and wrapping tags.", isMultiline: true, maxGraphemes: 300)
            studioSession.updateField(textField)
        }
        studioSession.flushPendingDiffIfNeeded()

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(id: "did:plc:alice", handle: "alice.bsky.social", client: client, credentials: creds, authMode: .cab)

        let studioView = RecordDocumentStudio(
            session: studioSession,
            backend: .publicRepository(
                repository: ResolvedRepository.fixture,
                account: account,
                mutationService: PublicRecordMutationService(),
                onRefreshRequested: nil
            ),
            backTitle: "Posts",
            onClose: {}
        )

        try OmniPaletteTests.renderSnapshot(
            view: studioView.preferredColorScheme(.dark),
            appearance: NSAppearance(named: .darkAqua),
            size: CGSize(width: 960, height: 600),
            to: dir.appendingPathComponent("record-studio-split-dark.png")
        )
    }

    @MainActor
    @Test("RecordStudioSession caches diff reads, coalesces rapid edits, and flushes deterministically")
    func studioSessionDiffCachingAndCoalescing() async throws {
        let row = RecordRow(
            uri: "at://did:plc:alice/app.bsky.feed.post/3lbk2q8m9x22c",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22c",
            cid: "bafyreig7cidcache0000000001",
            json: #"{"$type":"app.bsky.feed.post","text":"Initial"}"#
        )
        let session = RecordStudioSession.forEditing(
            record: row,
            diffDebounceNanoseconds: 40_000_000
        )

        // Repeated reads of diff, isDirty, and canSave never recompute diffs
        #expect(session.diffComputationCount == 0)
        _ = session.diff
        _ = session.isDirty
        _ = session.canSave
        _ = session.diff
        #expect(session.diffComputationCount == 0)

        // Rapid edits coalesce into a single debounced off-main-thread diff computation
        session.updateRawJSON(#"{"$type":"app.bsky.feed.post","text":"Edit 1"}"#)
        session.updateRawJSON(#"{"$type":"app.bsky.feed.post","text":"Edit 2"}"#)
        session.updateRawJSON(#"{"$type":"app.bsky.feed.post","text":"Edit 3"}"#)
        #expect(session.isDirty)
        #expect(session.canSave)
        #expect(session.diffComputationCount == 0)

        // Wait deterministically for the single coalesced off-main-thread diff task to settle.
        for _ in 0 ..< 200 where session.isDiffPending {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.diffComputationCount == 1)
        #expect(!session.isDiffPending)
        #expect(session.diff.hasChanges)
        #expect(session.diff.lines.contains(where: { $0.kind == .added && $0.text.contains("Edit 3") }))

        // Additional reads after debounce settle still reuse cached diff
        _ = session.diff
        _ = session.isDirty
        _ = session.canSave
        #expect(session.diffComputationCount == 1)

        // Whitespace/key-order-only raw JSON change flushes to clean before transition guard
        session.updateRawJSON(#"{ "text" : "Initial", "$type" : "app.bsky.feed.post" }"#)
        var didClose = false
        let proceeded = session.requestTransition { didClose = true }
        #expect(proceeded)
        #expect(didClose)
        #expect(!session.isDirty)
        #expect(!session.pendingCloseConfirmation)
    }
}
