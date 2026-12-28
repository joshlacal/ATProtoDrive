import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

private actor ShareManagementTestMembers {
    typealias Member = ComAtprotoMemberspaceDefs.Member
    var grants: [Member] = []
    var putCallCount = 0

    func replace(with members: [Member]) {
        grants = members
    }

    func upsert(_ incoming: [Member]) {
        putCallCount += 1
        var byDID = Dictionary(uniqueKeysWithValues: grants.map { ($0.did.description, $0) })
        for member in incoming {
            byDID[member.did.description] = member
        }
        grants = byDID.values.sorted { $0.did.description < $1.did.description }
    }

    func list(_ input: ComAtprotoMemberspaceListMembers.Parameters) -> ComAtprotoMemberspaceListMembers.Output {
        let sorted = grants.sorted { $0.did.description < $1.did.description }
        if input.cursor == nil, sorted.count > 1 {
            return .init(cursor: "page2", members: Array(sorted.prefix(1)))
        }
        return .init(cursor: nil, members: Array(sorted.dropFirst(input.cursor == nil ? 0 : 1)))
    }
}

private actor ShareBookmarkMockServer {
    var spaces: [String: ComAtprotoSpaceGetSpace.OutputPolicyUnion] = [:]
    var records: [String: ATProtocolUnknown] = [:]
    var createdSpaces: [String] = []
    var isOffline = false

    func setSpace(_ ref: SpaceRef, policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion) {
        spaces[ref.uriString()] = policy
    }

    func setOffline(_ value: Bool) {
        isOffline = value
    }

    func makeTransport() -> DriveShareBookmarkStore.Transport {
        DriveShareBookmarkStore.Transport(
            getSpace: { space in
                if await self.isOffline { throw URLError(.notConnectedToInternet) }
                guard let policy = await self.spaces[space.uriString()] else { return nil }
                return ComAtprotoSpaceGetSpace.Output(space: space, policy: policy)
            },
            createPersonalSpace: { space in
                if await self.isOffline { throw URLError(.notConnectedToInternet) }
                await self.recordCreated(space)
            },
            getRecord: { space, collection, rkey in
                if await self.isOffline { throw URLError(.notConnectedToInternet) }
                return await self.records["\(space.uriString())/\(collection)/\(rkey)"]
            },
            putRecord: { space, collection, rkey, record in
                if await self.isOffline { throw URLError(.notConnectedToInternet) }
                await self.storeRecord(record, key: "\(space.uriString())/\(collection)/\(rkey)")
            }
        )
    }

    private func recordCreated(_ space: SpaceRef) {
        createdSpaces.append(space.uriString())
        spaces[space.uriString()] = .comAtprotoPersonalspacePolicy(ComAtprotoPersonalspacePolicy())
    }

    private func storeRecord(_ record: ATProtocolUnknown, key: String) {
        records[key] = record
    }
}

@Suite("Share management, deep links, autocomplete, and synced bookmarks")
struct DriveShareManagementTests {
    static let owner = "did:plc:abcdefghijklmnopqrstuvwx"
    static let alice = "did:plc:bcdefghijklmnopqrstuvwxy"
    static let bob = "did:plc:cdefghijklmnopqrstuvwxyz"
    static let carol = "did:plc:defghijklmnopqrstuvwxyza"

    // MARK: - Outgoing Share Summaries

    @Test("DriveShareSummary derives readable titles, counts, and timestamps from catalog contents")
    func shareSummaryMetadata() async throws {
        let folder = try DriveTestDirectory()
        defer { folder.cleanUp() }

        let empty = DriveShareSummary(catalog: DriveCatalog(), fallbackKey: "abcdef123456")
        #expect(empty.title == "Copy · abcdef12")
        #expect(empty.itemCount == 0)
        #expect(empty.itemCountLabel == "0 items")
        #expect(empty.createdAt == nil)

        let one = try await DriveFiles.text("hello", named: "Quarterly Plan.txt", parent: nil, catalog: DriveCatalog(), storage: folder.disk)
        let oneSummary = DriveShareSummary(catalog: one.catalog, fallbackKey: "abcdef123456")
        #expect(oneSummary.title == "Quarterly Plan.txt")
        #expect(oneSummary.itemCount == 1)
        #expect(oneSummary.itemCountLabel == "1 item")
        #expect(oneSummary.createdAt != nil)

        let two = try await DriveFiles.text("notes", named: "Budget.txt", parent: nil, catalog: one.catalog, storage: folder.disk)
        let twoSummary = DriveShareSummary(catalog: two.catalog, fallbackKey: "abcdef123456")
        #expect(twoSummary.title == "Budget.txt, Quarterly Plan.txt")
        #expect(twoSummary.itemCount == 2)
        #expect(twoSummary.itemCountLabel == "2 items")

        let three = try await DriveFiles.text("slides", named: "Deck.txt", parent: nil, catalog: two.catalog, storage: folder.disk)
        let threeSummary = DriveShareSummary(catalog: three.catalog, fallbackKey: "abcdef123456")
        #expect(threeSummary.title == "Budget.txt + 2 more")
        #expect(threeSummary.itemCount == 3)
        #expect(threeSummary.metadataLine.contains("3 items"))

        var trashedCatalog = three.catalog
        try trashedCatalog.trash(three.selection)
        let afterTrash = DriveShareSummary(catalog: trashedCatalog, fallbackKey: "abcdef123456")
        #expect(afterTrash.itemCount == 2)
        #expect(afterTrash.title == "Budget.txt, Quarterly Plan.txt")
    }

    // MARK: - Adding Readers to Existing Outgoing Shares

    @Test("addReaders grants read-only access with full paginated readback verification")
    func addReadersPaginatedReadbackAndLostReply() async throws {
        let server = ShareManagementTestMembers()
        let aliceDID = try DID(didString: Self.alice)
        await server.replace(with: [.init(did: aliceDID, read: true, write: false)])

        let ref = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "existing-share")
        let access = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: {},
            list: { await server.list($0) },
            put: { input in
                #expect(input.space == ref)
                #expect(input.members.allSatisfy { $0.read && !$0.write })
                await server.upsert(input.members)
                throw URLError(.networkConnectionLost)
            },
            remove: { _ in Issue.record("Unexpected removal") }
        )

        let additions = try await DriveReaders.resolve("\(Self.bob), \(Self.carol)", owner: Self.owner) { _ in Self.bob }
        let updated = try await access.addReaders(additions)
        #expect(Set(updated.map(\.did)) == Set([Self.alice, Self.bob, Self.carol]))
        #expect(updated.allSatisfy { $0.read && !$0.write })
    }

    @Test("addReaders rejects policy failure, owner mismatch, and unconfirmed or escalated readback")
    func addReadersRejectsUnsafeStates() async throws {
        let server = ShareManagementTestMembers()
        let aliceDID = try DID(didString: Self.alice)
        let bobDID = try DID(didString: Self.bob)
        await server.replace(with: [.init(did: aliceDID, read: true, write: false)])

        let ref = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "policy-check")

        // Policy validation failure (e.g. publicRead == true) must abort before any write
        let invalidPolicyAccess = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: { throw DriveError.wrongPolicy },
            list: { await server.list($0) },
            put: { _ in Issue.record("Must not write when policy check fails") },
            remove: { _ in Issue.record("Unexpected removal") }
        )
        let bobReader = try await DriveReaders.resolve(Self.bob, owner: Self.owner) { _ in Self.bob }
        await #expect(throws: DriveError.wrongPolicy) {
            try await invalidPolicyAccess.addReaders(bobReader)
        }

        // Wrong owner must fail before any write
        let wrongOwner = try await DriveReaders.resolve(Self.bob, owner: Self.alice) { _ in Self.bob }
        let validAccess = try DriveShareAccess(
            ref: ref,
            owner: Self.owner,
            validate: {},
            list: { await server.list($0) },
            put: { _ in Issue.record("Must not write on owner mismatch") },
            remove: { _ in Issue.record("Unexpected removal") }
        )
        await #expect(throws: DriveError.accountChanged) {
            try await validAccess.addReaders(wrongOwner)
        }

        // Escalated write permission or dropped existing reader must throw unconfirmedShare
        let badReadbacks: [[ShareManagementTestMembers.Member]] = [
            [.init(did: aliceDID, read: true, write: false)], // Bob missing
            [.init(did: aliceDID, read: true, write: false), .init(did: bobDID, read: true, write: true)], // Bob writable
            [.init(did: bobDID, read: true, write: false)], // Alice dropped
        ]
        for readback in badReadbacks {
            await server.replace(with: [.init(did: aliceDID, read: true, write: false)])
            await #expect(throws: DriveError.unconfirmedShare) {
                try await validAccess.addReaders(bobReader) { _ in
                    await server.replace(with: readback)
                }
            }
        }
    }

    // MARK: - Per-Entry Reader Validation

    @Test("resolveDetailed reports specific per-entry issues while retaining valid entries")
    func resolveDetailedPerEntryIssues() async throws {
        let input = "@alice.test, \(Self.owner), \(Self.bob), bob.test, @, did:invalid, missing.test, \(Self.carol)"
        let resolution = try await DriveReaders.resolveDetailed(
            input,
            owner: Self.owner,
            existingDIDs: [Self.carol]
        ) { handle in
            switch handle {
            case "alice.test": return Self.alice
            case "bob.test": return Self.bob
            default: throw URLError(.cannotFindHost)
            }
        }

        #expect(!resolution.isValid)
        #expect(resolution.readers == nil)
        #expect(resolution.batchIssue == nil)
        #expect(resolution.resolved.map(\.did) == [Self.alice, Self.bob])

        let reasons = resolution.issues.map(\.reason)
        #expect(reasons.contains(.ownAccount))
        #expect(reasons.contains(.duplicate(firstEntered: Self.bob)))
        #expect(reasons.contains(.invalidIdentifier))
        #expect(reasons.contains(.alreadyHasAccess))
        #expect(resolution.issues.contains(where: {
            if case .lookupFailed = $0.reason { return true }
            return false
        }))

        let empty = try await DriveReaders.resolveDetailed(" , ", owner: Self.owner) { _ in Self.alice }
        #expect(empty.batchIssue != nil)
        #expect(!empty.isValid)

        let tooMany = try await DriveReaders.resolveDetailed(
            Array(repeating: Self.alice, count: 101).joined(separator: ","),
            owner: Self.owner
        ) { _ in Self.alice }
        #expect(tooMany.batchIssue != nil)
        #expect(!tooMany.isValid)
    }

    // MARK: - Clickable Share Deep Links

    @Test("DriveShareLink builds and parses blue.catbird.atprotodrive share links while rejecting OAuth and non-share spaces")
    func shareDeepLinkRoundTripAndValidation() throws {
        let shareRef = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.shareType, skey: "share-abc")
        let url = try #require(DriveShareLink.url(for: shareRef))
        #expect(url.scheme == "blue.catbird.atprotodrive")
        #expect(url.host == "share")
        #expect(DriveShareLink.parse(url) == shareRef)
        #expect(DriveShareLink.parseAddressOrLink(url.absoluteString) == shareRef)
        #expect(DriveShareLink.parseAddressOrLink(shareRef.uriString()) == shareRef)

        // Path form support
        let pathURL = try #require(URL(string: "blue.catbird.atprotodrive://share/\(Self.owner)/share-abc"))
        #expect(DriveShareLink.parse(pathURL) == shareRef)

        // Non-share space must not produce or parse as a share link
        let personalRef = try SpaceRef(spaceDID: Self.owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        #expect(DriveShareLink.url(for: personalRef) == nil)
        let badSpaceURL = try #require(URL(string: "blue.catbird.atprotodrive://share?uri=\(personalRef.uriString())"))
        #expect(DriveShareLink.parse(badSpaceURL) == nil)
        #expect(DriveShareLink.parseAddressOrLink(personalRef.uriString()) == nil)

        // OAuth callback must never be intercepted as a share link
        let oauthCallback = try #require(URL(string: "blue.catbird.atprotodrive:/callback?code=123&state=abc"))
        #expect(DriveShareLink.parse(oauthCallback) == nil)

        // Wrong scheme must be rejected
        let wrongScheme = try #require(URL(string: "https://example.com/share?uri=\(shareRef.uriString())"))
        #expect(DriveShareLink.parse(wrongScheme) == nil)
    }

    // MARK: - DID -> Handle Resolution

    @Test("DriveHandleResolver resolves and caches handles per DID")
    func handleResolverCaching() async {
        actor Counter {
            var calls = 0
            func bump() { calls += 1 }
        }
        let counter = Counter()
        let resolver = DriveHandleResolver { did in
            await counter.bump()
            return did == Self.alice ? "@alice.bsky.social" : nil
        }

        let first = await resolver.resolveHandle(for: Self.alice)
        let second = await resolver.resolveHandle(for: Self.alice)
        #expect(first == "alice.bsky.social")
        #expect(second == "alice.bsky.social")
        #expect(await counter.calls == 1)

        let invalid = await resolver.resolveHandle(for: "not-a-did")
        #expect(invalid == nil)
        #expect(await counter.calls == 1)

        let batch = await resolver.resolveHandles(for: [Self.alice, Self.bob])
        #expect(batch == [Self.alice: "alice.bsky.social"])
    }

    // MARK: - Recent Contacts & Recipient Autocomplete

    @Test("Recent contacts and recipient autocomplete merge, deduplicate, and replace the active token")
    func recipientAutocompleteAndRecentContacts() async throws {
        let suiteName = "DriveShareManagementTests.recent.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        DriveRecentContactsStore.record(
            [
                DriveShareContact(did: Self.alice, handle: "alice.test", displayName: "Alice", lastUsedAt: Date()),
                DriveShareContact(did: Self.owner, handle: "owner.test", displayName: "Owner", lastUsedAt: Date()),
            ],
            for: Self.owner,
            userDefaults: defaults
        )

        // Owner should never be stored as a recent recipient
        let stored = DriveRecentContactsStore.load(for: Self.owner, userDefaults: defaults)
        #expect(stored.map(\.did) == [Self.alice])

        let suggestions = await DriveRecipientAutocomplete.suggest(
            for: "carol.test, al",
            accountDID: Self.owner,
            excludedDIDs: [Self.carol],
            userDefaults: defaults,
            remoteSearch: { query, _ in
                #expect(query == "al")
                return [
                    DriveRecipientSuggestion(did: Self.alice, handle: "alice.test", displayName: "Alice", source: .network),
                    DriveRecipientSuggestion(did: Self.bob, handle: "albert.test", displayName: "Albert", source: .network),
                    DriveRecipientSuggestion(did: Self.carol, handle: "carol.test", displayName: "Carol", source: .network),
                ]
            }
        )

        // Recent Alice comes first (deduplicated against network), Bob follows, excluded Carol is omitted
        #expect(suggestions.map(\.did) == [Self.alice, Self.bob])
        #expect(suggestions.first?.source == .recent)
        #expect(suggestions.last?.source == .network)

        let applied = DriveRecipientAutocomplete.applying(suggestions[0], to: "carol.test, al")
        #expect(applied == "carol.test, alice.test, ")
    }

    // MARK: - Personal Space Bookmark Sync & Offline Fallback

    @MainActor
    @Test("Synced share bookmarks replicate across devices, preserve non-share spaces, and fall back to local cache offline")
    func bookmarkSyncCrossDeviceAndOfflineFallback() async throws {
        let server = ShareBookmarkMockServer()
        let v3Space = try DriveLocator.v3Space(Self.owner)
        await server.setSpace(v3Space, policy: .comAtprotoPersonalspacePolicy(ComAtprotoPersonalspacePolicy()))

        let share1 = try SpaceRef(spaceDID: Self.alice, spaceType: SpaceDriveStorage.shareType, skey: "s1").uriString()
        let share2 = try SpaceRef(spaceDID: Self.bob, spaceType: SpaceDriveStorage.shareType, skey: "s2").uriString()
        let nonShare = "at:space/\(Self.alice)/com.example.other/custom"

        let macASuite = "DriveShareManagementTests.macA.\(UUID().uuidString)"
        let macBSuite = "DriveShareManagementTests.macB.\(UUID().uuidString)"
        let macADefaults = try #require(UserDefaults(suiteName: macASuite))
        let macBDefaults = try #require(UserDefaults(suiteName: macBSuite))
        defer {
            macADefaults.removePersistentDomain(forName: macASuite)
            macBDefaults.removePersistentDomain(forName: macBSuite)
        }

        let store = DriveShareBookmarkStore(accountDID: Self.owner, transport: server.makeTransport())
        let modelA = SpaceListModel()
        let modelB = SpaceListModel()

        // Mac A saves two incoming shares and pushes to the personal Space
        _ = try await modelA.openSpace(uriString: share1, accountDID: Self.owner, userDefaults: macADefaults)
        _ = try await modelA.openSpace(uriString: share2, accountDID: Self.owner, userDefaults: macADefaults)
        await modelA.pushShareBookmarksToRemote(accountDID: Self.owner, bookmarkStore: store, userDefaults: macADefaults)

        // Mac B has a non-share custom space locally and syncs from the personal Space
        SpaceListModel.saveCustomSpaceURIs([nonShare], for: Self.owner, userDefaults: macBDefaults)
        await modelB.syncShareBookmarksFromRemote(accountDID: Self.owner, bookmarkStore: store, userDefaults: macBDefaults)
        let macBURIs = SpaceListModel.loadCustomSpaceURIs(for: Self.owner, userDefaults: macBDefaults)
        #expect(macBURIs == [nonShare, share1, share2])

        // Going offline must preserve Mac B's local cache without throwing or clearing bookmarks
        await server.setOffline(true)
        await modelB.syncShareBookmarksFromRemote(accountDID: Self.owner, bookmarkStore: store, userDefaults: macBDefaults)
        #expect(SpaceListModel.loadCustomSpaceURIs(for: Self.owner, userDefaults: macBDefaults) == [nonShare, share1, share2])

        // Coming back online and forgetting share1 on Mac A removes it on Mac B while preserving nonShare
        await server.setOffline(false)
        let share1Item = try SpaceItem(uriString: share1, accountDID: Self.owner)
        modelA.removeCustomSpace(share1Item, accountDID: Self.owner, userDefaults: macADefaults)
        await modelA.pushShareBookmarksToRemote(accountDID: Self.owner, bookmarkStore: store, userDefaults: macADefaults)

        await modelB.syncShareBookmarksFromRemote(accountDID: Self.owner, bookmarkStore: store, userDefaults: macBDefaults)
        #expect(SpaceListModel.loadCustomSpaceURIs(for: Self.owner, userDefaults: macBDefaults) == [nonShare, share2])
    }

    @Test("DriveShareBookmarkStore creates fallback personal Space when none exists and rejects non-personal policies")
    func bookmarkStoreFallbackSpaceAndPolicyCheck() async throws {
        let server = ShareBookmarkMockServer()
        // Put a non-personal memberspace at v3Space to verify it is skipped
        let v3Space = try DriveLocator.v3Space(Self.owner)
        await server.setSpace(v3Space, policy: .comAtprotoMemberspacePolicy(ComAtprotoMemberspacePolicy()))

        let store = DriveShareBookmarkStore(accountDID: Self.owner, transport: server.makeTransport())
        let shareURI = try SpaceRef(spaceDID: Self.alice, spaceType: SpaceDriveStorage.shareType, skey: "only").uriString()

        try await store.saveShareURIs([shareURI])
        let created = await server.createdSpaces
        let expectedFallback = try SpaceRef(
            spaceDID: Self.owner,
            spaceType: DriveShareBookmarkStore.fallbackSpaceType,
            skey: DriveShareBookmarkStore.recordKey
        ).uriString()
        #expect(created == [expectedFallback])

        let fetched = try await store.fetchShareURIs()
        #expect(fetched == [shareURI])
    }
}
