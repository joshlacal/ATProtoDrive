//
//  RecordStudioTests.swift
//  ATProtoDriveTests
//

import Foundation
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
}
