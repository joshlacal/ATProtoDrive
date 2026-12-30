import AppKit
import Foundation
import PetrelCore
import SwiftUI
import Testing
@testable import ATProtoDrive

@Suite("Public browser presentation")
struct PublicBrowserPresentationTests {
    @Test("An empty inspector distinguishes an unfinished scan from a complete result")
    func emptyReferencePage() {
        let pending = BlobReferencePage([], complete: false, start: 0)
        #expect(pending.summary.contains("Scan references"))
        let empty = BlobReferencePage([], complete: true, start: 3)
        #expect(empty.summary == "No references found.")
        #expect(empty.rows.isEmpty)
        #expect(empty.previous == nil && empty.next == nil)
    }

    @Test("Reference pages preserve distinct fields, exact record versions and unfamiliar collections")
    func fileReferencePages() throws {
        let scope = ResolvedRepository.fixture.scope
        let blob = BlobLocator(scope: scope, cid: "file")
        func record(_ collection: String, _ key: String) -> RecordLocator {
            RecordLocator(
                scope: scope, uri: "at://\(ResolvedRepository.fixture.did)/\(collection)/\(key)",
                collection: collection, rkey: key, cid: "version-\(key)"
            )
        }
        let post = record("app.bsky.feed.post", "third")
        let other = record("com.example.files.entry", "fourth")
        let references = (0..<7).map { index in
            BlobReferenceOccurrence(
                blob: blob, record: index < 3 ? post : other, jsonPointer: "/images/\(index)/image"
            )
        }
        let first = BlobReferencePage(references, complete: false, start: 0)
        #expect(first.summary == "1–3 of 7 · Scan incomplete")
        #expect(first.previous == nil)
        #expect(first.rows.count == 3)
        #expect(BlobReferencePage.title(for: post) == "Posts · third")
        #expect(BlobReferencePage.title(for: other) == "com.example.files.entry · fourth")
        let middle = BlobReferencePage(references, complete: true, start: try #require(first.next))
        let last = BlobReferencePage(references, complete: true, start: try #require(middle.next))
        #expect(last.summary == "7 of 7")
        #expect(last.next == nil && last.previous == middle.rows.startIndex)
        #expect(Array(first.rows) + Array(middle.rows) + Array(last.rows) == references)
        let rescanned = BlobReferencePage(Array(references.prefix(1)), complete: true, start: 6)
        #expect(rescanned.rows.first?.record == post)
        #expect(rescanned.summary == "1 found")
    }

    @Test("collection projection preserves server order and stable selection")
    func collectionProjection() {
        let description = RepositoryDescription.fixture(collections: [
            "app.bsky.feed.post", "com.example.unknown", "app.bsky.actor.profile"
        ])
        let rows = PublicRepositoryPresentation.collections(description)
        #expect(rows.map(\.nsid) == [
            "app.bsky.feed.post", "com.example.unknown", "app.bsky.actor.profile"
        ])
        #expect(rows[1].title == "com.example.unknown")
        #expect(rows[1].reference == .collection(
            scope: description.repository.scope,
            collection: "com.example.unknown"
        ))
        #expect(rows[1].id == rows[1].reference.stableID)
    }

    @MainActor
    @Test(arguments: ["alice.test", ResolvedRepository.fixture.did])
    func openByHandleOrDIDSelectsResolvedSource(identifier: String) async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let store = PublicRepositoryStore(service: service)
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let session = BrowserSession()
        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier(identifier), store: store, session: session, recents: recents
        )
        #expect(session.selectedSource == .openedPublicRepository(did: ResolvedRepository.fixture.did))
        #expect(session.path?.components == [.repository(ResolvedRepository.fixture.scope)])
        #expect(session.history.count == 1)
        #expect(session.openedPublicRepositories.map(\.did) == [ResolvedRepository.fixture.did])
        #expect(recents.entries.map(\.did) == [ResolvedRepository.fixture.did])
    }

    @MainActor
    @Test("opening with specific selectedSource preserves sidebar route")
    func openPreservesExplicitSource() async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let store = PublicRepositoryStore(service: service)
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let session = BrowserSession()
        let source = BrowserSource.account(did: ResolvedRepository.fixture.did, destination: .publicRecords)
        await PublicRepositoryOpenCoordinator.open(
            .connectedAccount(did: ResolvedRepository.fixture.did),
            store: store,
            session: session,
            recents: recents,
            selectedSource: source
        )
        #expect(session.selectedSource == source)
        #expect(session.path?.source == source)
        #expect(session.path?.components == [.repository(ResolvedRepository.fixture.scope)])
    }

    @MainActor
    @Test("collection loading and breadcrumb history are explicit")
    func collectionNavigation() async {
        let store = PublicRepositoryStore(service: ScriptedPublicRepositoryService.successfulFixture())
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let session = BrowserSession()
        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("alice.test"), store: store, session: session, recents: recents
        )
        await PublicRepositoryOpenCoordinator.openCollection(
            "app.bsky.feed.post", store: store, session: session
        )
        #expect(store.recordStore(for: "app.bsky.feed.post")?.state.snapshot != nil)
        #expect(session.canGoBack)
        session.goBack()
        #expect(session.path?.components.count == 1)
        session.goForward()
        #expect(session.path?.components.count == 2)
    }

    @MainActor
    @Test("restoring previous target after failure recovers repository state")
    func restorePreviousTargetAfterFailure() async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let store = PublicRepositoryStore(service: service)
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let session = BrowserSession()

        // 1. Open initial repository successfully
        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("alice.test"), store: store, session: session, recents: recents
        )
        #expect(store.state.snapshot != nil)
        let initialTarget = store.target

        // 2. Attempt failed open
        await service.fail(with: .offline)
        await store.open(target: .publicIdentifier("bad.test"))
        #expect(store.state.snapshot == nil)

        // 3. Restore previous target
        await service.clearFailure()
        if let initialTarget {
            await store.open(target: initialTarget)
        }
        #expect(store.state.snapshot != nil)
        #expect(store.target == initialTarget)
    }

    @MainActor
    @Test("failed open restore re-populates collection store for active collection route")
    func failedOpenRestoreReLoadsActiveCollection() async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let store = PublicRepositoryStore(service: service)
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let session = BrowserSession()

        // 1. Open initial repository and navigate to collection
        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("alice.test"), store: store, session: session, recents: recents
        )
        await PublicRepositoryOpenCoordinator.openCollection(
            "app.bsky.feed.post", store: store, session: session
        )
        #expect(session.path?.components.count == 2)
        #expect(store.recordStore(for: "app.bsky.feed.post")?.state.snapshot != nil)
        let initialTarget = store.target

        // 2. Failing open wipes recordStores
        await service.fail(with: .offline)
        await store.open(target: .publicIdentifier("bad.test"))
        #expect(store.state.snapshot == nil)

        // 3. Restore previous target through coordinator
        await service.clearFailure()
        await PublicRepositoryOpenCoordinator.restorePreviousTarget(
            initialTarget,
            store: store,
            session: session
        )
        #expect(store.state.snapshot != nil)
        #expect(store.recordStore(for: "app.bsky.feed.post")?.state.snapshot != nil)
    }

    @MainActor
    @Test("focused refresh invokes only the active window action without cross-window crosstalk")
    func focusedRefreshIsWindowLocal() async {
        let service = ScriptedPublicRepositoryService.successfulFixture()
        let store1 = PublicRepositoryStore(service: service)
        let store2 = PublicRepositoryStore(service: service)
        let session1 = BrowserSession()
        let session2 = BrowserSession()
        let recents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())

        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("alice.test"), store: store1, session: session1, recents: recents
        )
        await PublicRepositoryOpenCoordinator.open(
            .publicIdentifier("bob.test"), store: store2, session: session2, recents: recents
        )

        var window1Refreshed = false
        let window1Action = BrowserRefreshAction {
            window1Refreshed = true
            await store1.refresh()
        }

        var window2Refreshed = false
        let window2Action = BrowserRefreshAction {
            window2Refreshed = true
            await store2.refresh()
        }

        // Window 1 refresh action only executes window 1 closure
        await window1Action.perform()
        #expect(window1Refreshed == true)
        #expect(window2Refreshed == false)

        // Window 2 refresh action executes window 2 closure
        await window2Action.perform()
        #expect(window1Refreshed == true)
        #expect(window2Refreshed == true)
    }

    @Test("record search combines text and collection token")
    func recordSearch() {
        let did = ResolvedRepository.fixture.did
        let post = RecordRow.fixture(
            uri: "at://\(did)/app.bsky.feed.post/one",
            collection: "app.bsky.feed.post",
            rkey: "one",
            json: #"{"text":"macOS drive"}"#
        )
        let profile = RecordRow.fixture(
            uri: "at://\(did)/app.bsky.actor.profile/self",
            collection: "app.bsky.actor.profile",
            rkey: "self",
            json: #"{"displayName":"Drive"}"#
        )
        let query = SearchQuery(text: "drive", tokens: [.collection("app.bsky.feed.post")])
        #expect([post, profile].filter { query.matches(record: $0) } == [post])
    }

    @Test("typed search extracts supported tokens and reports unsupported ones")
    func tokenSearch() {
        let query = SearchQueryParser.parse(
            "drive collection:app.bsky.feed.post owner:\(ResolvedRepository.fixture.did) mime:image/png"
        )
        #expect(query.text == "drive")
        #expect(query.tokens.contains(.collection("app.bsky.feed.post")))
        #expect(query.tokens.contains(.owner(ResolvedRepository.fixture.did)))
        #expect(query.unsupportedTokens(for: .publicRecord) == [.mimeType("image/png")])
    }

    @Test("timestamps retain source field labels and are never repository metadata")
    func timestampProjection() {
        let row = RecordRow.fixture(
            uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one",
            json: #"{"createdAt":"2026-08-23T12:34:56Z","updatedAt":"not-a-date"}"#
        )
        let fields = RecordTimestampProjection.fields(in: row)
        #expect(fields.map(\.field) == ["createdAt"])
        #expect(fields.first?.sourceValue == "2026-08-23T12:34:56Z")
        #expect(!fields.contains { $0.field == "Modified" })
    }

    @Test("empty collection, no matches, and unsupported filter are distinct")
    func emptyAndUnsupportedStates() {
        #expect(PublicRecordPresentation.surface(
            rows: [], repository: .fixture, query: .init()
        ) == .emptyCollection)
        #expect(PublicRecordPresentation.surface(
            rows: [.fixture(uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one")],
            repository: .fixture,
            query: .init(text: "absent")
        ) == .noMatches)
        #expect(PublicRecordPresentation.surface(
            rows: [],
            repository: .fixture,
            query: .init(tokens: [.space("at:space/did:plc:z72i7hdynmk6r22z27h6tvur/type/key")])
        ) == .unsupportedTokens([.space("at:space/did:plc:z72i7hdynmk6r22z27h6tvur/type/key")]))
    }

    @Test("inspector keeps friendly and exact public identity")
    func inspectorProjection() {
        let row = RecordRow.fixture(uri: "at://\(ResolvedRepository.fixture.did)/app.test.item/one", collection: "app.test.item", rkey: "one")
        let locator = RecordLocator(
            scope: ResolvedRepository.fixture.scope,
            uri: row.uri,
            collection: row.collection,
            rkey: row.rkey,
            cid: row.cid
        )
        let value = BrowserInspectorProjection.record(row, locator: locator)
        #expect(value.access == .publicRepository(did: ResolvedRepository.fixture.did))
        #expect(value.fields["URI"] == row.uri)
        #expect(value.fields["CID"] == row.cid)
        #expect(value.rawJSON == row.json)
    }

    @Test("parser handles blank input, repeated tokens, quoted spaces, and escaped characters")
    func parserEdgeCases() {
        let blank = SearchQueryParser.parse("   ")
        #expect(blank.text.isEmpty)
        #expect(blank.tokens.isEmpty)

        let repeated = SearchQueryParser.parse("collection:one collection:two")
        #expect(repeated.tokens == [.collection("one"), .collection("two")])

        let quoted = SearchQueryParser.parse(#"owner:"John Doe" kind:"record" hello"#)
        #expect(quoted.tokens.contains(.owner("John Doe")))
        #expect(quoted.tokens.contains(.kind("record")))
        #expect(quoted.text == "hello")

        let escaped = SearchQueryParser.parse(#"space:"a\"b\\c" text"#)
        #expect(escaped.tokens.contains(.space(#"a"b\c"#)))
        #expect(escaped.text == "text")

        let unterminated = SearchQueryParser.parse(#"owner:"unterminated string"#)
        #expect(unterminated.tokens.isEmpty)
        #expect(unterminated.text.contains("unterminated"))

        let unknownPrefix = SearchQueryParser.parse("foo:bar baz")
        #expect(unknownPrefix.tokens.isEmpty)
        #expect(unknownPrefix.text == "foo:bar baz")
    }

    @Test("record sorting handles valid, missing, and equal timestamps deterministically")
    func recordSorting() {
        let repo = ResolvedRepository.fixture
        let r1 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/1",
            json: #"{"createdAt":"2026-08-23T10:00:00Z"}"#
        )
        let r2 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/2",
            json: #"{"createdAt":"2026-08-23T12:00:00Z"}"#
        )
        let r3 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/3",
            json: #"{"createdAt":"2026-08-23T10:00:00Z"}"#
        )
        let r4 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/4",
            json: #"{"other":"value"}"#
        )

        let items = [r4, r2, r1, r3].map { PublicRecordItem(record: $0, repository: repo) }
        let sortedAscending = items.sorted(by: BrowserSort(field: "createdAt", ascending: true))
        #expect(sortedAscending.map(\.record.uri) == [
            "at://\(repo.did)/app.test/1",
            "at://\(repo.did)/app.test/3",
            "at://\(repo.did)/app.test/2",
            "at://\(repo.did)/app.test/4"
        ])

        let sortedDescending = items.sorted(by: BrowserSort(field: "createdAt", ascending: false))
        #expect(sortedDescending.map(\.record.uri) == [
            "at://\(repo.did)/app.test/2",
            "at://\(repo.did)/app.test/1",
            "at://\(repo.did)/app.test/3",
            "at://\(repo.did)/app.test/4"
        ])
    }

    @MainActor
    @Test("paging retry sends failed cursor and preserves existing rows")
    func pagingRetryBehavior() async {
        let repo = ResolvedRepository.fixture
        let page1 = RepositoryRecordPage(
            records: [.fixture(uri: "at://\(repo.did)/app.test/1", rkey: "1")],
            cursor: "cursor-1"
        )
        let page2 = RepositoryRecordPage(
            records: [.fixture(uri: "at://\(repo.did)/app.test/2", rkey: "2")],
            cursor: nil
        )
        let service = ScriptedPublicRepositoryService(
            pages: [nil: page1, "cursor-1": page2]
        )
        await service.failNextPage(cursor: "cursor-1", with: .transport("Network error"))
        let store = PublicRecordStore(
            service: service,
            repository: repo,
            collection: "app.test"
        )
        await store.loadFirstPage()
        #expect(store.rows.count == 1)
        #expect(store.nextCursor == "cursor-1")

        await store.loadNextPage()
        #expect(store.rows.count == 1)
        #expect(store.appendFailure != nil)
        #expect(store.retryCursor == "cursor-1")
        #expect(store.canRetryPage)

        await store.retryFailedPage()
        #expect(store.rows.count == 2)
        #expect(store.appendFailure == nil)
        #expect(store.retryCursor == nil)
        #expect(store.nextCursor == nil)
    }

    @Test("selection retention across filter-away, filter-back, sort, and append")
    func selectionRetentionBehavior() {
        let repo = ResolvedRepository.fixture
        let r1 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/1", rkey: "1", cid: "cid-1")
        let r2 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/2", rkey: "2", cid: "cid-2")
        let item1 = PublicRecordItem(record: r1, repository: repo)
        let item2 = PublicRecordItem(record: r2, repository: repo)

        // Initial selection: item1 selected
        var selectedRefs: [String: ResourceReference] = [item1.id: item1.reference]

        // 1. Filter-away: only item2 is visible in table; table reports selection empty for visible items
        let filteredVisible = [item2]
        let retainedAfterFilterAway = PublicRecordPresentation.updatedSelection(
            currentSelectedReferences: selectedRefs,
            visibleItems: filteredVisible,
            newSelectedIDs: []
        )
        // item1 is retained outside visible universe
        #expect(retainedAfterFilterAway == [item1.reference])
        selectedRefs = Dictionary(uniqueKeysWithValues: retainedAfterFilterAway.map { ($0.stableID, $0) })

        // 2. Filter-back: both items visible again; table selection reflects visible item1
        let restoredVisible = [item1, item2]
        let retainedAfterFilterBack = PublicRecordPresentation.updatedSelection(
            currentSelectedReferences: selectedRefs,
            visibleItems: restoredVisible,
            newSelectedIDs: [item1.id]
        )
        #expect(retainedAfterFilterBack == [item1.reference])
        selectedRefs = Dictionary(uniqueKeysWithValues: retainedAfterFilterBack.map { ($0.stableID, $0) })

        // 3. Sort: change sort order using production sorted(by:); selection remains identical
        let sortedItems = [item1, item2].sorted(by: BrowserSort(field: "rkey", ascending: false))
        #expect(sortedItems.map(\.id) == [item2.id, item1.id])
        let retainedAfterSort = PublicRecordPresentation.updatedSelection(
            currentSelectedReferences: selectedRefs,
            visibleItems: sortedItems,
            newSelectedIDs: [item1.id]
        )
        #expect(retainedAfterSort == [item1.reference])
        selectedRefs = Dictionary(uniqueKeysWithValues: retainedAfterSort.map { ($0.stableID, $0) })

        // 4. Append: new page row arrives; existing selection retained
        let r3 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/3", rkey: "3", cid: "cid-3")
        let item3 = PublicRecordItem(record: r3, repository: repo)
        let appendedVisible = [item1, item2, item3]
        let retainedAfterAppend = PublicRecordPresentation.updatedSelection(
            currentSelectedReferences: selectedRefs,
            visibleItems: appendedVisible,
            newSelectedIDs: [item1.id]
        )
        #expect(retainedAfterAppend == [item1.reference])

        // Multi-selection with newly appended item
        let multiSelected = PublicRecordPresentation.updatedSelection(
            currentSelectedReferences: selectedRefs,
            visibleItems: appendedVisible,
            newSelectedIDs: [item1.id, item3.id]
        )
        #expect(multiSelected == [item1.reference, item3.reference])
    }
    @Test("selection pruning retains unchanged refresh and prunes same-URI new-CID")
    func selectionPruningOnRefresh() {
        let repo = ResolvedRepository.fixture
        let r1 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/1", collection: "app.test", rkey: "1", cid: "cid-old")
        let r2 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/2", collection: "app.test", rkey: "2", cid: "cid-2")
        let item1Old = PublicRecordItem(record: r1, repository: repo)
        let item2 = PublicRecordItem(record: r2, repository: repo)

        let currentRefs: [String: ResourceReference] = [
            item1Old.id: item1Old.reference,
            item2.id: item2.reference
        ]

        // Unchanged refresh: both rows returned as-is
        let unchangedPruned = PublicRecordPresentation.prunedSelection(
            currentSelectedReferences: currentRefs,
            refreshedRows: [r1, r2],
            repository: repo,
            collection: "app.test"
        )
        #expect(unchangedPruned == [item1Old.reference, item2.reference])

        // Same-URI / New-CID refresh: r1 updated to cid-new, r2 unchanged
        let r1New = RecordRow.fixture(uri: "at://\(repo.did)/app.test/1", collection: "app.test", rkey: "1", cid: "cid-new")
        let newCIDPruned = PublicRecordPresentation.prunedSelection(
            currentSelectedReferences: currentRefs,
            refreshedRows: [r1New, r2],
            repository: repo,
            collection: "app.test"
        )
        // item1Old with cid-old was pruned, item2 remains
        #expect(newCIDPruned == [item2.reference])
    }

    @MainActor
    @Test("multi-selection inspector resolves common access classification")
    func multiSelectionInspector() {
        let did = ResolvedRepository.fixture.did
        let r1 = RecordRow.fixture(uri: "at://\(did)/app.test/1", rkey: "1")
        let r2 = RecordRow.fixture(uri: "at://\(did)/app.test/2", rkey: "2")
        let item1 = PublicRecordItem(record: r1, repository: .fixture)
        let item2 = PublicRecordItem(record: r2, repository: .fixture)

        let commonAccess = BrowserInspectorView.commonAccessClassification(
            for: [item1.reference, item2.reference]
        )
        #expect(commonAccess == .publicRepository(did: did))

        let view = BrowserInspectorView(references: [item1.reference, item2.reference])
        #expect(view.references.count == 2)
    }

    @Test("incremental typing of collection: prefix never commits an empty token or clears text")
    func incrementalPrefixTyping() {
        var prefix = ""
        for char in "collection:" {
            prefix.append(char)
            let query = SearchQueryParser.parse(prefix)
            #expect(query.tokens.isEmpty, "Prefix '\(prefix)' must not parse as a token")
            #expect(query.text == prefix, "Prefix '\(prefix)' must remain in free text")
        }

        // Empty quoted token also never commits
        let emptyQuoted = SearchQueryParser.parse(#"collection:"" text"#)
        #expect(emptyQuoted.tokens.isEmpty)

        // Typing a complete token with value parses the token
        let complete = SearchQueryParser.parse("collection:app.bsky.feed.post")
        #expect(complete.tokens == [.collection("app.bsky.feed.post")])
        #expect(complete.text.isEmpty)
    }

    @Test("typing 'drive collection:app.bsky.feed.post' character-by-character never commits token until terminated by whitespace or submit")
    func incrementalTypingWithExistingText() {
        let fullString = "drive collection:app.bsky.feed.post"
        var currentInput = ""

        // Type character by character up to the end of the token without trailing whitespace
        for char in fullString {
            currentInput.append(char)
            let result = PublicRecordPresentation.extractTerminatedTokens(from: currentInput)
            #expect(result == nil, "Input '\(currentInput)' must not commit any token while token word is in-progress")
        }

        // When trailing whitespace is added, the token commits
        let withTrailingSpace = currentInput + " "
        let resultWithSpace = PublicRecordPresentation.extractTerminatedTokens(from: withTrailingSpace)
        #expect(resultWithSpace?.newTokens == [.collection("app.bsky.feed.post")])
        #expect(resultWithSpace?.remainingText == "drive")

        // On submit without trailing space, the entire input is parsed
        let submitParsed = SearchQueryParser.parse(currentInput)
        #expect(submitParsed.tokens == [.collection("app.bsky.feed.post")])
        #expect(submitParsed.text == "drive")
    }

    @Test("public file search supports exact metadata tokens and fails closed")
    func publicFileSearchTokens() {
        let blob = BlobDescriptor(
            locator: .fixturePublic(cid: "bafkreipng"),
            mimeType: "image/png",
            declaredSize: 2_048,
            referenceCount: 3,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        )

        let matching = SearchQueryParser.parse(
            "bafk source:public owner:did:plc:alice mime:image/png kind:file verification:not-verified"
        )
        #expect(matching.unsupportedTokens(for: .publicBlob).isEmpty)
        #expect(matching.matches(blob: blob))

        let wrongMIME = SearchQuery(tokens: [.mimeType("image/jpeg")])
        #expect(!wrongMIME.matches(blob: blob))

        let unsupported = SearchQuery(tokens: [.collection("app.bsky.feed.post")])
        #expect(unsupported.unsupportedTokens(for: .publicBlob) == [.collection("app.bsky.feed.post")])
        #expect(!unsupported.matches(blob: blob))
    }

    @Test("verification filters distinguish unchecked files, verified hashes and explicit failures")
    func verificationSearchResults() {
        let states: [BlobVerificationState] = [.notVerified, .hashVerified(sha256: "digest"), .failed(reason: "mismatch")]
        let blobs = states.enumerated().map { index, state in
            BlobDescriptor(
                locator: .fixturePublic(cid: "bafkrei\(index)"), mimeType: "image/png",
                referenceCount: 1, referenceIndexComplete: true, availability: .unknown, verification: state
            )
        }
        for (index, token) in ["not-verified", "VERIFIED", "failed"].enumerated() {
            let query = SearchQueryParser.parse("owner:did:plc:alice mime:image/png verification:\(token)")
            #expect(query.unsupportedTokens(for: .publicBlob).isEmpty)
            #expect(query.unsupportedTokens(for: .publicRecord) == [.mimeType("image/png"), .verification(token)])
            let surface = BlobBrowserPresentation.surface(blobs: blobs, query: query)
            #expect(surface == .rows([BlobTableItem(blob: blobs[index])]))
        }
        let invalid = SearchQueryParser.parse("verification:any")
        #expect(BlobBrowserPresentation.surface(blobs: blobs, query: invalid) == .unsupportedTokens([.verification("any")]))
        #expect(!invalid.matches(blob: blobs[0]))
        let conflict = SearchQueryParser.parse("verification:verified verification:failed")
        #expect(BlobBrowserPresentation.surface(blobs: blobs, query: conflict) == .noMatches)
    }

    @Test("changing the verification menu edits only real verification tokens")
    func verificationMenuSearch() {
        let raw = #"owner:"John \"Doe\" verification:failed"  mime:"image/png" "hi verification:verified here" 🐦"#
        let filtered = SearchQueryParser.settingVerification(.notVerified, in: raw)
        #expect(filtered == raw + " verification:not-verified")
        #expect(SearchQueryParser.settingVerification(nil, in: filtered) == raw)
        let typed = #"VerifiCation:"VERIFIED" "# + raw + " verification:invalid"
        #expect(SearchQueryParser.parse(typed).verificationValues == ["verified", "invalid"])
        let failed = SearchQueryParser.settingVerification(.failed, in: typed)
        #expect(failed == "verification:failed " + raw)
        #expect(SearchQueryParser.settingVerification(nil, in: failed) == raw)
        #expect(SearchQueryParser.settingVerification(.verified, in: "") == "verification:verified")
        #expect(SearchQueryParser.settingVerification(nil, in: "verification:failed") == "")
        #expect(SearchQueryParser.settingVerification(.verified, in: "mime:image/png verification:failed photo")
            == "mime:image/png verification:verified photo")
    }

    @Test("public file projection labels inferred and unknown metadata honestly")
    func publicFileProjectionLabels() {
        let png = BlobDescriptor(
            locator: .fixturePublic(cid: "bafkreipng"),
            mimeType: "image/png",
            declaredSize: 2_048,
            referenceCount: 2,
            referenceIndexComplete: false,
            availability: .unknown,
            verification: .notVerified
        )
        let unknown = BlobDescriptor(
            locator: .fixturePublic(cid: "bafkreiunknown"),
            referenceCount: 0,
            referenceIndexComplete: true,
            availability: .unknown,
            verification: .notVerified
        )

        #expect(png.suggestedFilename == "bafkreipng.png")
        #expect(png.displayMIMEType == "image/png")
        #expect(png.ownerDID == "did:plc:alice")
        #expect(png.dataPlaneLabel == "Public Repository")
        #expect(png.verificationLabel == "Not Verified")
        #expect(BlobTableItem(blob: png).referenceCountLabel == "2 found · scan incomplete")
        #expect(unknown.suggestedFilename == "bafkreiunknown")
        #expect(unknown.displayMIMEType == "Unknown")
        #expect(BlobTableItem(blob: unknown).declaredSizeLabel == "Unknown")
    }

    @Test("public file sorting is stable for size and reference counts")
    func publicFileSorting() {
        func blob(_ cid: String, size: Int?, references: Int) -> BlobDescriptor {
            BlobDescriptor(
                locator: .fixturePublic(cid: cid),
                mimeType: "application/octet-stream",
                declaredSize: size,
                referenceCount: references,
                referenceIndexComplete: true,
                availability: .unknown,
                verification: .notVerified
            )
        }
        let items = [
            blob("cid-c", size: nil, references: 1),
            blob("cid-b", size: 100, references: 5),
            blob("cid-a", size: 100, references: 5),
            blob("cid-d", size: 20, references: 9)
        ].map(BlobTableItem.init)

        #expect(items.sorted(by: BrowserSort(field: "size", ascending: true)).map(\.blob.locator.cid) == [
            "cid-d", "cid-a", "cid-b", "cid-c"
        ])
        #expect(items.sorted(by: BrowserSort(field: "references", ascending: false)).map(\.blob.locator.cid) == [
            "cid-d", "cid-a", "cid-b", "cid-c"
        ])
    }

    @Test("public file qualified selection retains only visible blobs in its exact scope")
    func publicFileQualifiedSelection() {
        let first = BlobTableItem(blob: BlobDescriptor(
            locator: .fixturePublic(cid: "cid-1"), referenceCount: 0,
            referenceIndexComplete: false, availability: .unknown, verification: .notVerified
        ))
        let second = BlobTableItem(blob: BlobDescriptor(
            locator: .fixturePublic(cid: "cid-2"), referenceCount: 0,
            referenceIndexComplete: false, availability: .unknown, verification: .notVerified
        ))
        let foreign = ResourceReference.blob(.fixturePublic(did: "did:plc:bob", cid: "foreign"))
        let current = [
            first.id: first.reference,
            second.id: second.reference,
            foreign.stableID: foreign
        ]

        let both: Set<BlobTableItem.ID> = [first.id, second.id]
        #expect(BlobBrowserPresentation.inspectionSelection(
            ids: both, rows: [second, first], scope: first.blob.locator.scope
        ) == [first.reference, second.reference])
        #expect(BlobBrowserPresentation.inspectionSelection(
            ids: both, rows: [second], scope: first.blob.locator.scope
        ).isEmpty)
        #expect(BlobBrowserPresentation.inspectionSelection(
            ids: [second.id], rows: [second, first], scope: first.blob.locator.scope
        ) == [second.reference])

        let filtered = BlobBrowserPresentation.updatedSelection(
            currentSelectedReferences: current,
            repositoryScope: first.blob.locator.scope,
            visibleItems: [second],
            newSelectedIDs: [second.id]
        )
        #expect(filtered == [second.reference])

        let refreshed = BlobBrowserPresentation.prunedSelection(
            currentSelectedReferences: Dictionary(uniqueKeysWithValues: filtered.map { ($0.stableID, $0) }),
            repositoryScope: first.blob.locator.scope,
            refreshedBlobs: [first.blob]
        )
        #expect(refreshed.isEmpty)
    }

    @Test("shared ISO-8601 parser handles fractional, standard, and invalid timestamps consistently")
    func sharedISO8601DateParsing() {
        let fractional = RecordTimestampProjection.parseDate(from: "2026-08-23T12:34:56.789Z")
        let standard = RecordTimestampProjection.parseDate(from: "2026-08-23T12:34:56Z")
        let offset = RecordTimestampProjection.parseDate(from: "2026-08-23T14:34:56+02:00")
        let invalid = RecordTimestampProjection.parseDate(from: "not-a-timestamp")

        #expect(fractional != nil)
        #expect(standard != nil)
        #expect(offset == standard)
        #expect(invalid == nil)
        // Repeated calls through the shared parser return identical timestamps
        #expect(RecordTimestampProjection.parseDate(from: "2026-08-23T12:34:56.789Z") == fractional)
        #expect(RecordTimestampProjection.parseDate(from: "2026-08-23T12:34:56Z") == standard)
    }

    @Test("precomputed item search matching preserves all text and token semantics")
    func precomputedItemSearchMatching() {
        let repo = ResolvedRepository(
            did: ResolvedRepository.fixture.did,
            handle: ResolvedRepository.fixture.handle,
            pdsURL: ResolvedRepository.fixture.pdsURL,
            connectedAccountDID: ResolvedRepository.fixture.did
        )
        let post = RecordRow.fixture(
            uri: "at://\(repo.did)/app.bsky.feed.post/one",
            collection: "app.bsky.feed.post",
            rkey: "one",
            cid: "bafyPOST1",
            json: #"{"text":"ATProto Drive Search","createdAt":"2026-08-23T10:00:00Z"}"#
        )
        let profile = RecordRow.fixture(
            uri: "at://\(repo.did)/app.bsky.actor.profile/self",
            collection: "app.bsky.actor.profile",
            rkey: "self",
            cid: "bafyPROF1",
            json: #"{"displayName":"Drive Profile"}"#
        )
        let items = [post, profile].map { PublicRecordItem(record: $0, repository: repo) }

        let query = SearchQuery(
            text: "  DRIVE  ",
            tokens: [
                .collection("app.bsky.feed.post"),
                .owner(repo.did),
                .source("public"),
                .kind("record"),
                .account(repo.did)
            ]
        )
        #expect(items.filter { query.matches(item: $0, repository: repo) } == [items[0]])
        #expect(PublicRecordPresentation.surface(items: items, repository: repo, query: query) == .rows([items[0]]))

        let missingQuery = SearchQuery(text: "nonexistent")
        #expect(PublicRecordPresentation.surface(items: items, repository: repo, query: missingQuery) == .noMatches)
        #expect(PublicRecordPresentation.surface(items: [], repository: repo, query: SearchQuery()) == .emptyCollection)
    }

    @Test("selection pruning with prebuilt items preserves cross-collection references and prunes stale CIDs")
    func selectionPruningWithPrebuiltItems() {
        let repo = ResolvedRepository.fixture
        let r1Old = RecordRow.fixture(uri: "at://\(repo.did)/app.test/1", collection: "app.test", rkey: "1", cid: "cid-old")
        let r1New = RecordRow.fixture(uri: "at://\(repo.did)/app.test/1", collection: "app.test", rkey: "1", cid: "cid-new")
        let r2 = RecordRow.fixture(uri: "at://\(repo.did)/app.test/2", collection: "app.test", rkey: "2", cid: "cid-2")
        let otherCollection = RecordRow.fixture(uri: "at://\(repo.did)/app.other/9", collection: "app.other", rkey: "9", cid: "cid-9")

        let item1Old = PublicRecordItem(record: r1Old, repository: repo)
        let item1New = PublicRecordItem(record: r1New, repository: repo)
        let item2 = PublicRecordItem(record: r2, repository: repo)
        let otherItem = PublicRecordItem(record: otherCollection, repository: repo)

        let currentRefs: [String: ResourceReference] = [
            item1Old.id: item1Old.reference,
            item2.id: item2.reference,
            otherItem.id: otherItem.reference
        ]

        let prunedByItems = PublicRecordPresentation.prunedSelection(
            currentSelectedReferences: currentRefs,
            refreshedItems: [item1New, item2],
            repository: repo,
            collection: "app.test"
        )
        let prunedByRows = PublicRecordPresentation.prunedSelection(
            currentSelectedReferences: currentRefs,
            refreshedRows: [r1New, r2],
            repository: repo,
            collection: "app.test"
        )

        #expect(prunedByItems == [item2.reference, otherItem.reference])
        #expect(prunedByRows == prunedByItems)
    }

    @MainActor
    @Test("PublicRecordTableCache reuses snapshot on unrelated reads and avoids re-filtering on sort-only changes")
    func tableSnapshotCacheReuseAndInvalidation() async {
        let repo = ResolvedRepository.fixture
        let r1 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/1",
            collection: "app.test",
            rkey: "b",
            cid: "cid-1",
            json: #"{"updatedAt":"2026-08-24T10:00:00Z","createdAt":"2026-08-23T10:00:00Z"}"#
        )
        let r2 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/2",
            collection: "app.test",
            rkey: "a",
            cid: "cid-2",
            json: #"{"createdAt":"2026-08-23T12:00:00Z"}"#
        )
        let r3 = RecordRow.fixture(
            uri: "at://\(repo.did)/app.test/3",
            collection: "app.test",
            rkey: "c",
            cid: "cid-3",
            json: #"{"archivedAt":"2026-08-25T08:00:00Z"}"#
        )
        let service = ScriptedPublicRepositoryService(pages: [
            nil: .init(records: [r1, r2], cursor: "p2"),
            "p2": .init(records: [r3], cursor: nil)
        ])
        let store = PublicRecordStore(service: service, repository: repo, collection: "app.test")
        await store.loadFirstPage()

        let cache = PublicRecordTableCache()
        let query = SearchQuery()
        let rkeyAsc = BrowserSort(field: "rkey", ascending: true)

        let first = cache.snapshot(store: store, query: query, sort: rkeyAsc)
        #expect(cache.filterEvaluationCount == 1)
        #expect(cache.sortEvaluationCount == 1)
        #expect(first.sortedItems.map(\.record.rkey) == ["a", "b"])
        #expect(first.timestampColumns == ["createdAt", "updatedAt"])

        // Second read with identical inputs (e.g. unrelated state update) hits cache with zero work
        let cached = cache.snapshot(store: store, query: query, sort: rkeyAsc)
        #expect(cached == first)
        #expect(cache.filterEvaluationCount == 1)
        #expect(cache.sortEvaluationCount == 1)

        // Sort-only change re-sorts without re-filtering or recomputing timestamp columns
        let createdDesc = BrowserSort(field: "createdAt", ascending: false)
        let resorted = cache.snapshot(store: store, query: query, sort: createdDesc)
        #expect(cache.filterEvaluationCount == 1)
        #expect(cache.sortEvaluationCount == 2)
        #expect(resorted.sortedItems.map(\.record.uri) == [r2.uri, r1.uri])
        #expect(resorted.timestampColumns == ["createdAt", "updatedAt"])

        // Query change triggers one filter and one sort evaluation
        let filtered = cache.snapshot(store: store, query: SearchQuery(text: "updatedat"), sort: createdDesc)
        #expect(cache.filterEvaluationCount == 2)
        #expect(cache.sortEvaluationCount == 3)
        #expect(filtered.sortedItems.map(\.record.uri) == [r1.uri])

        // Loading another page advances itemsRevision and refreshes snapshot and timestamp columns
        await store.loadNextPage()
        let afterPage2 = cache.snapshot(store: store, query: SearchQuery(), sort: rkeyAsc)
        #expect(cache.filterEvaluationCount == 3)
        #expect(cache.sortEvaluationCount == 4)
        #expect(afterPage2.sortedItems.map(\.record.rkey) == ["a", "b", "c"])
        #expect(afterPage2.timestampColumns == ["archivedAt", "createdAt", "updatedAt"])
    }

    @Test("JSONTreeNode filters nested trees and formats copyable scalar and container values")
    func jsonTreeFilteringAndCopyFormatting() throws {
        let raw = #"""
        {
          "$type": "app.bsky.feed.post",
          "text": "ATProtoDrive native macOS polish",
          "count": 7,
          "published": true,
          "empty": null,
          "embed": {
            "images": [
              { "alt": "Harbour sunrise", "aspect": 1.5 }
            ]
          }
        }
        """#
        let root = try #require(JSONTreeNode.parse(rawJSON: raw))

        // Scalar formatting
        let textNode = try #require(root.children.first { $0.key == "text" })
        #expect(textNode.formattedCopyValue() == "ATProtoDrive native macOS polish")
        let countNode = try #require(root.children.first { $0.key == "count" })
        #expect(countNode.formattedCopyValue() == "7")
        let boolNode = try #require(root.children.first { $0.key == "published" })
        #expect(boolNode.formattedCopyValue() == "true")
        let nullNode = try #require(root.children.first { $0.key == "empty" })
        #expect(nullNode.formattedCopyValue() == "null")

        // Container formatting produces valid JSON
        let embedNode = try #require(root.children.first { $0.key == "embed" })
        let copiedEmbed = embedNode.formattedCopyValue()
        #expect(copiedEmbed.contains("Harbour sunrise"))
        #expect(JSONTreeNode.parse(rawJSON: copiedEmbed) != nil)

        // Filtering preserves ancestor paths for deep matches
        let filtered = try #require(root.filtered(matching: "sunrise"))
        #expect(filtered.children.map(\.key) == ["embed"])
        #expect(JSONTreeNode.matchingLeafCount(in: filtered) == 1)

        // Non-matching query prunes entire tree
        #expect(root.filtered(matching: "nonexistent-needle") == nil)
    }

    @Test("OpenPublicRepositorySheet surfaces Space URI validation hint and accepts valid handles, DIDs, and Bluesky URLs")
    func openPublicRepositorySheetValidationHints() {
        #expect(OpenPublicRepositorySheet.validationHint(for: "") == nil)
        #expect(OpenPublicRepositorySheet.validationHint(for: "alice.bsky.social") == nil)
        #expect(OpenPublicRepositorySheet.validationHint(for: "did:plc:4hqjfn7m6n5hno3doamuhgef") == nil)
        #expect(OpenPublicRepositorySheet.validationHint(for: "https://bsky.app/profile/alice.bsky.social") == nil)
        #expect(
            OpenPublicRepositorySheet.validationHint(for: "at:space/did:plc:4hqjfn7m6n5hno3doamuhgef/space.swan.drive/self")
                == "That looks like a Space URI. Use Open Space by URI instead."
        )
        #expect(
            OpenPublicRepositorySheet.validationHint(for: "at:space/invalid")
                == "That looks like a Space URI. Use Open Space by URI instead."
        )
        #expect(
            OpenPublicRepositorySheet.validationHint(for: "hello world")
                == "Identifiers cannot contain spaces."
        )
    }

    @Test("PublicBlobThumbnailCache cancels queued waiters cleanly without starving subsequent fetches")
    func thumbnailCacheCancellableSlotQueue() async throws {
        let pngData = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
        let cid1 = CID.fromBlob(pngData).string
        let pngData2 = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let cid2 = CID.fromBlob(pngData2).string

        actor BlockingGate {
            var started = false
            var startCont: CheckedContinuation<Void, Never>?
            var releaseCont: CheckedContinuation<Void, Never>?
            var released = false

            func waitForStart() async {
                if started { return }
                await withCheckedContinuation { startCont = $0 }
            }

            func block() async {
                started = true
                startCont?.resume()
                startCont = nil
                if released { return }
                await withCheckedContinuation { releaseCont = $0 }
            }

            func release() {
                released = true
                releaseCont?.resume()
                releaseCont = nil
            }
        }

        let gate = BlockingGate()
        let service = BlobPayloadService { url, _ in
            if url.absoluteString.contains(cid1) {
                await gate.block()
                return BlobPayloadResponse(data: pngData, contentType: "image/png")
            }
            return BlobPayloadResponse(data: pngData2, contentType: "image/png")
        }

        let cache = PublicBlobThumbnailCache(maxConcurrentFetches: 1)
        let blob1 = BlobDescriptor(
            locator: .fixturePublic(cid: cid1),
            mimeType: "image/png",
            declaredSize: pngData.count,
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .available,
            verification: .notVerified
        )
        let blob2 = BlobDescriptor(
            locator: .fixturePublic(cid: cid2),
            mimeType: "image/png",
            declaredSize: pngData2.count,
            referenceCount: 1,
            referenceIndexComplete: true,
            availability: .available,
            verification: .notVerified
        )

        // Hold the sole fetch slot with blob1
        let task1 = Task { await cache.thumbnail(for: blob1, using: service) }
        await gate.waitForStart()

        // Queue a waiter for blob2 and immediately cancel it
        let cancelledTask = Task { await cache.thumbnail(for: blob2, using: service) }
        try await Task.sleep(for: .milliseconds(25))
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        #expect(cancelledResult == nil)

        // Release slot 1 and verify blob2 still fetches cleanly afterwards
        await gate.release()
        _ = await task1.value
        let freshResult = await cache.thumbnail(for: blob2, using: service)
        #expect(freshResult != nil)
    }

    @MainActor
    @Test("renders offscreen Inspector and Public Repo browser snapshots when snapshot dir is configured")
    func captureBrowserAndInspectorSnapshotsIfRequested() async throws {
        guard let dir = try OmniPaletteTests.snapshotOutputDirectory() else {
            return
        }

        let repo = ResolvedRepository.fixture
        let sampleRecord = RecordRow(
            uri: "at://\(repo.did)/app.bsky.feed.post/3lbk2q8m9x22a",
            collection: "app.bsky.feed.post",
            rkey: "3lbk2q8m9x22a",
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a",
            json: """
            {
              "$type": "app.bsky.feed.post",
              "createdAt": "2026-12-28T16:40:00Z",
              "langs": ["en"],
              "text": "Native macOS ATProtoDrive inspector with adaptive syntax tints and copy feedback.",
              "reply": {
                "parent": {
                  "uri": "at://did:plc:z72i7hdynmk6r22z27h6tvur/app.bsky.feed.post/3lbk1a1b2c3d4"
                }
              }
            }
            """,
            blobEntries: [.init(cid: "bafkreicsnkqxg7mgszsr2q5rmauyvvzrxn7rfxrowoqdex4xnkzo6yieai", mimeType: "image/jpeg", size: 246_405)],
            origin: .publicRepository(did: repo.did)
        )
        let locator = RecordLocator(
            scope: repo.scope,
            uri: sampleRecord.uri,
            collection: sampleRecord.collection,
            rkey: sampleRecord.rkey,
            cid: sampleRecord.cid
        )

        let inspector = BrowserInspectorView(
            reference: .record(locator),
            record: sampleRecord,
            referenceScanComplete: true,
            onOpenBlob: { _ in },
            onOpenATURI: { _ in }
        )

        try OmniPaletteTests.renderSnapshot(
            view: inspector.preferredColorScheme(.dark),
            appearance: NSAppearance(named: .darkAqua),
            size: CGSize(width: 360, height: 680),
            to: dir.appendingPathComponent("browser-inspector-dark.png")
        )
        try OmniPaletteTests.renderSnapshot(
            view: inspector.preferredColorScheme(.light),
            appearance: NSAppearance(named: .aqua),
            size: CGSize(width: 360, height: 680),
            to: dir.appendingPathComponent("browser-inspector-light.png")
        )

        // Capture full Public Files browser (list + contact sheet) + toolbar + inspector using offline fixture
        let fixtureRepoStore = PublicRepositoryStore(
            service: FixturePublicRepositoryService(),
            blobService: FixturePublicBlobService()
        )
        let fixtureRecents = RecentRepositoryStore(persistence: MemoryRecentRepositoryPersistence())
        let fixtureSession = BrowserSession()
        try await PublicBrowserFixture.bootstrap(
            session: fixtureSession,
            repositoryStore: fixtureRepoStore,
            recentRepositoryStore: fixtureRecents,
            showPublicFiles: true
        )
        fixtureSession.searchPublicFiles("")
        if let blobStore = fixtureRepoStore.blobStore() {
            let defaultsKey = "ATProtoDrive.publicFilesShowContactSheet"
            let priorValue = UserDefaults.standard.object(forKey: defaultsKey)
            defer {
                if let priorValue {
                    UserDefaults.standard.set(priorValue, forKey: defaultsKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: defaultsKey)
                }
            }

            let makeFilesView = {
                HStack(spacing: 0) {
                    BlobBrowserView(
                        store: blobStore,
                        session: fixtureSession,
                        payloadService: PublicBrowserFixture.payloadService
                    )
                    if let locator = fixtureSession.inspectedFile,
                       let blob = blobStore.blob(for: locator) {
                        Rectangle()
                            .fill(DriveTheme.hairlineDivider)
                            .frame(width: 1)
                        BlobInspectorView(
                            blob: blob,
                            references: blobStore.references(to: locator),
                            payloadService: PublicBrowserFixture.payloadService
                        )
                        .environment(blobStore)
                        .environment(fixtureSession)
                        .frame(width: 350)
                    }
                }
                .environment(\.publicBlobPayloadService, PublicBrowserFixture.payloadService)
            }

            UserDefaults.standard.set(false, forKey: defaultsKey)
            try OmniPaletteTests.renderSnapshot(
                view: makeFilesView().preferredColorScheme(.dark),
                appearance: NSAppearance(named: .darkAqua),
                size: CGSize(width: 1120, height: 660),
                settleDuration: 0.25,
                to: dir.appendingPathComponent("public-files-browser-dark.png")
            )

            UserDefaults.standard.set(true, forKey: defaultsKey)
            try OmniPaletteTests.renderSnapshot(
                view: makeFilesView().preferredColorScheme(.dark),
                appearance: NSAppearance(named: .darkAqua),
                size: CGSize(width: 1120, height: 660),
                settleDuration: 0.35,
                to: dir.appendingPathComponent("public-files-contact-sheet-dark.png")
            )
        }
    }
}
