//
//  SpacesBrowserTests.swift
//  ATProtoDriveTests
//

import AppKit
import Foundation
import Petrel
import SwiftUI
import Testing
@testable import ATProtoDrive

@Suite("Spaces Browser and Nov 12 Policy Tests")
struct SpacesBrowserTests {
    private func makeTestAccount(
        id: String = "did:plc:alice123",
        handle: String = "alice.test"
    ) async -> AccountStore.Account {
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let creds = SpaceCredentialManager(client: client, resolver: resolver)
        return AccountStore.Account(id: id, handle: handle, client: client, credentials: creds, authMode: .cab)
    }

    @Test("fetchAllSpaces captures repoRev, data hash, spaceRev, and ownRepoEntry")
    func testFetchAllSpacesCapturesMetadata() async throws {
        let ref = try SpaceRef(uriString: "at:space/did:plc:alice123/space.swan.drive/main")
        let repoRev = try TID(tidString: "3l3vbfz2zsk22")
        let spaceRev = try TID(tidString: "3l3vbfz2zsk77")
        let rawHash = Data("commit-digest".utf8)

        let output = ComAtprotoSpaceListSpaces.Output(
            cursor: nil,
            spaces: [
                ComAtprotoSpaceListSpaces.SpaceView(
                    space: ref,
                    repoRev: repoRev,
                    data: Bytes(data: rawHash),
                    spaceRev: spaceRev
                )
            ]
        )

        let items = try await SpaceListModel.fetchAllSpaces(accountDID: "did:plc:alice123") { _ in
            (200, output)
        }

        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item.repoRev == "3l3vbfz2zsk22")
        #expect(item.repoDataHash == rawHash.base64EncodedString())
        #expect(item.spaceRev == "3l3vbfz2zsk77")

        let ownRepo = try #require(item.ownRepoEntry)
        #expect(ownRepo.did == "did:plc:alice123")
        #expect(ownRepo.rev == "3l3vbfz2zsk22")
        #expect(ownRepo.hash == rawHash.base64EncodedString())
    }

    @MainActor
    @Test("removeCustomSpace removes saved reference only for the target account")
    func testRemoveCustomSpaceAccountIsolation() throws {
        let suiteName = "SpacesBrowserTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let uri = "at:space/did:plc:owner/space.swan.drive/shared"
        let itemA = try SpaceItem(uriString: uri, accountDID: "did:plc:alice")
        SpaceListModel.saveCustomSpaceURIs([uri], for: "did:plc:alice", userDefaults: defaults)
        SpaceListModel.saveCustomSpaceURIs([uri], for: "did:plc:bob", userDefaults: defaults)

        let model = SpaceListModel(spaces: [itemA])
        #expect(model.isCustomSpace(itemA, accountDID: "did:plc:alice", userDefaults: defaults) == true)

        model.removeCustomSpace(itemA, accountDID: "did:plc:alice", userDefaults: defaults)

        #expect(model.spaces.isEmpty)
        #expect(SpaceListModel.loadCustomSpaceURIs(for: "did:plc:alice", userDefaults: defaults).isEmpty)
        #expect(SpaceListModel.loadCustomSpaceURIs(for: "did:plc:bob", userDefaults: defaults) == [uri])
    }

    @Test("makeCreateSpaceInput encodes personal policy as com.atproto.personalspace.policy")
    func testCreatePersonalSpaceInput() throws {
        let input = try SpaceDetailModel.makeCreateSpaceInput(
            spaceType: "space.swan.notes",
            skey: "journal",
            policy: .personal
        )

        #expect(input.spaceType.description == "space.swan.notes")
        #expect(input.skey?.description == "journal")
        guard case .comAtprotoPersonalspacePolicy = input.policy else {
            Issue.record("Expected personalspace policy")
            return
        }

        let data = try JSONEncoder().encode(input)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let policy = try #require(object["policy"] as? [String: Any])
        #expect(policy["$type"] as? String == "com.atproto.personalspace.policy")
    }

    @Test("summarizePolicy projects personal, memberList, and managed policies")
    func testSummarizePolicy() throws {
        #expect(
            SpaceDetailModel.summarizePolicy(.comAtprotoPersonalspacePolicy(.init())) == .personal
        )

        let appURI = URI(uriString: "https://catbird.blue/oauth-client-metadata.json")
        let memberSummary = SpaceDetailModel.summarizePolicy(
            .comAtprotoMemberspacePolicy(
                ComAtprotoMemberspacePolicy(
                    publicRead: true,
                    publicWrite: false,
                    allowedApps: [appURI],
                    publishPolicy: true,
                    publishMembers: false
                )
            )
        )
        #expect(
            memberSummary == .memberList(
                publicRead: true,
                publicWrite: false,
                allowedApps: ["https://catbird.blue/oauth-client-metadata.json"],
                publishPolicy: true,
                publishMembers: false
            )
        )
        #expect(memberSummary.title == "Member Space (Public Read)")

        let managedSummary = SpaceDetailModel.summarizePolicy(
            .comAtprotoManagedspacePolicy(
                ComAtprotoManagedspacePolicy(managingApp: "did:web:chat.catbird.blue#atproto_chat", publishPolicy: true)
            )
        )
        #expect(
            managedSummary == .managed(
                managingApp: "did:web:chat.catbird.blue#atproto_chat",
                publishPolicy: true
            )
        )
    }

    @MainActor
    @Test("SpaceDetailModel.load populates policySummary and memberEntries, and preserves policy when writers fail")
    func testLoadPopulatesPolicyAndMemberEntries() async throws {
        let account = await makeTestAccount(id: "did:plc:alice123")
        let space = try SpaceItem(
            uriString: "at:space/did:plc:alice123/space.swan.drive/self",
            accountDID: "did:plc:alice123",
            repoRev: "3l3vbfz2zsk22"
        )
        let bobDID = try DID(didString: "did:plc:bob456")
        let appURI = URI(uriString: "https://catbird.blue/oauth-client-metadata.json")

        let model = SpaceDetailModel()
        await model.load(
            space: space,
            account: account,
            fetchRepos: {
                [RepoEntry(did: "did:plc:alice123", rev: "3l3vbfz2zsk22", hash: "YWJj")]
            },
            listMembersTransport: { _ in
                (
                    200,
                    ComAtprotoMemberspaceListMembers.Output(
                        cursor: nil,
                        members: [ComAtprotoMemberspaceDefs.Member(did: bobDID, read: true, write: false)]
                    )
                )
            },
            getSpaceTransport: {
                (
                    200,
                    ComAtprotoSpaceGetSpace.Output(
                        space: space.ref,
                        policy: .comAtprotoMemberspacePolicy(
                            ComAtprotoMemberspacePolicy(publicRead: false, publicWrite: false, allowedApps: [appURI])
                        )
                    )
                )
            }
        )

        #expect(model.error == nil)
        #expect(model.policySummary?.allowedApps == ["https://catbird.blue/oauth-client-metadata.json"])
        #expect(model.members == ["did:plc:bob456"])
        #expect(model.memberEntries == [SpaceMemberEntry(did: "did:plc:bob456", read: true, write: false)])

        // Even when credential-based writer listing is refused (e.g. AppNotAuthorized),
        // policySummary from own getSpace is still preserved for diagnostics.
        await model.load(
            space: space,
            account: account,
            fetchRepos: {
                throw SpaceCredentialError.authorizationRefused(
                    host: "spaces-alpha.host.bsky.network",
                    error: "AppNotAuthorized",
                    message: "Client not in allowedApps"
                )
            },
            listMembersTransport: { _ in (200, ComAtprotoMemberspaceListMembers.Output(cursor: nil, members: [])) },
            getSpaceTransport: {
                (
                    200,
                    ComAtprotoSpaceGetSpace.Output(
                        space: space.ref,
                        policy: .comAtprotoMemberspacePolicy(
                            ComAtprotoMemberspacePolicy(allowedApps: [appURI])
                        )
                    )
                )
            }
        )

        if case .authorizationRefused = model.errorState {
            // Expected
        } else {
            Issue.record("Expected authorizationRefused errorState")
        }
        #expect(model.policySummary?.allowedApps == ["https://catbird.blue/oauth-client-metadata.json"])
        #expect(model.repos.isEmpty)
    }

    @Test("classifyError recognizes Petrel 2.0 typed ATProtoError suspension states")
    func testClassifyTypedATProtoErrors() {
        let takenDown = ATProtoError<ComAtprotoSpaceListWriters.Error>(
            error: .repoTakendown,
            message: "Account taken down",
            statusCode: 400
        )
        let state = SpaceDetailModel.classifyError(takenDown)
        #expect(state == .general("Space suspended: RepoTakendown: Account taken down"))
    }

    @Test("SpacesBrowserView.filterSpaces matches skey, spaceType, authority, and URI")
    func testFilterSpaces() throws {
        let s1 = try SpaceItem(uriString: "at:space/did:plc:alice/blue.catbird.circle/friends", accountDID: "did:plc:alice")
        let s2 = try SpaceItem(uriString: "at:space/did:plc:bob/space.swan.drive/work-docs", accountDID: "did:plc:alice")

        #expect(SpacesBrowserView.filterSpaces([s1, s2], query: "").count == 2)
        #expect(SpacesBrowserView.filterSpaces([s1, s2], query: "FRIENDS") == [s1])
        #expect(SpacesBrowserView.filterSpaces([s1, s2], query: "swan.drive") == [s2])
        #expect(SpacesBrowserView.filterSpaces([s1, s2], query: "did:plc:bob") == [s2])
        #expect(SpacesBrowserView.filterSpaces([s1, s2], query: "nomatch").isEmpty)
    }

    @MainActor
    @Test("SpaceDetailModel.load ignores CancellationError without surfacing a UI error")
    func testLoadIgnoresCancellationError() async throws {
        let account = await makeTestAccount(id: "did:plc:alice123")
        let space = try SpaceItem(
            uriString: "at:space/did:plc:alice123/space.swan.drive/self",
            accountDID: "did:plc:alice123"
        )
        let model = SpaceDetailModel()
        await model.load(
            space: space,
            account: account,
            fetchRepos: { throw CancellationError() },
            listMembersTransport: { _ in (200, ComAtprotoMemberspaceListMembers.Output(cursor: nil, members: [])) }
        )

        #expect(model.error == nil)
        #expect(model.errorState == nil)
        #expect(!model.isLoading)
    }

    @MainActor
    @Test("SpaceDetailModel.load skips listMembers when getSpace reports a managed or personal policy")
    func testLoadSkipsListMembersForNonMemberPolicies() async throws {
        let account = await makeTestAccount(id: "did:plc:alice123")
        let space = try SpaceItem(
            uriString: "at:space/did:plc:alice123/at.secretsky.connections/self",
            accountDID: "did:plc:alice123"
        )

        actor CallFlag {
            var called = false
            func mark() { called = true }
        }
        let flag = CallFlag()

        let model = SpaceDetailModel()
        await model.load(
            space: space,
            account: account,
            fetchRepos: { [RepoEntry(did: "did:plc:alice123", rev: "3l3vbfz2zsk22", hash: "YWJj")] },
            listMembersTransport: { _ in
                await flag.mark()
                return (400, nil)
            },
            getSpaceTransport: {
                (
                    200,
                    ComAtprotoSpaceGetSpace.Output(
                        space: space.ref,
                        policy: .comAtprotoManagedspacePolicy(
                            ComAtprotoManagedspacePolicy(managingApp: "did:web:secretsky.app", publishPolicy: false)
                        )
                    )
                )
            }
        )

        #expect(model.error == nil)
        #expect(model.policySummary == .managed(managingApp: "did:web:secretsky.app", publishPolicy: false))
        #expect(model.members == nil)
        #expect(await flag.called == false)
    }

    @MainActor
    @Test("BrowserSession enables unified right inspector for Spaces and clears inspectedSpaceRecord on source change")
    func testBrowserSessionSpacesInspectorRouting() throws {
        let session = BrowserSession(selectedSource: .account(did: "did:plc:alice123", destination: .spaces))
        #expect(session.supportsInspector == true)

        let space = try SpaceItem(
            uriString: "at:space/did:plc:alice123/space.swan.drive/self",
            accountDID: "did:plc:alice123"
        )
        let repo = RepoEntry(did: "did:plc:alice123", rev: "3l3vbfz2zsk22", hash: "YWJj")
        let record = RecordRow(
            uri: "at:space/did:plc:alice123/space.swan.drive/self/did:plc:alice123/space.swan.note/1",
            collection: "space.swan.note",
            rkey: "1",
            cid: "bafyreigcxd76a5xqjzw2l6fq3u7d26hjtybdslqj2kxlzpvfyrvhycbr2a",
            json: #"{"$type":"space.swan.note","title":"Meeting notes"}"#
        )
        session.inspectedSpaceRecord = SpaceRecordInspection(
            record: record,
            commit: (rev: "3l3vbfz2zsk22", hash: "YWJj"),
            space: space,
            repo: repo,
            account: nil,
            model: RecordListModel()
        )
        #expect(session.inspectedSpaceRecord?.record.id == record.id)

        session.selectSource(.global(.recovery))
        #expect(session.inspectedSpaceRecord == nil)
        #expect(session.supportsInspector == false)
    }

    @Test("AllowedAppsTokenValidator validates URIs, deduplicates tokens, and detects ATProtoDrive client omission")
    func testAllowedAppsTokenValidator() {
        let validMerge = AllowedAppsTokenValidator.merge(
            input: "https://catbird.blue/oauth-client-metadata.json, https://example.com/client.json",
            into: ["https://catbird.blue/oauth-client-metadata.json"]
        )
        #expect(validMerge == .valid([
            "https://catbird.blue/oauth-client-metadata.json",
            "https://example.com/client.json"
        ]))

        let invalidMerge = AllowedAppsTokenValidator.merge(
            input: "not a valid uri",
            into: []
        )
        #expect(invalidMerge == .invalidURI("not a valid uri"))

        #expect(AllowedAppsTokenValidator.omitsATProtoDriveClient(in: []) == false)
        #expect(AllowedAppsTokenValidator.omitsATProtoDriveClient(in: ["https://example.com/client.json"]) == true)
        #expect(AllowedAppsTokenValidator.omitsATProtoDriveClient(in: [AccountStore.cabClientId]) == false)
        #expect(AllowedAppsTokenValidator.omitsATProtoDriveClient(in: [AccountStore.publicClientId]) == false)
    }

    @Test("RecordInspectorFieldParser parses structured fields, nested containers, and falls back on invalid JSON")
    func testRecordInspectorFieldParser() {
        let json = """
        {
          "title": "Design Spec",
          "$type": "space.swan.doc",
          "published": true,
          "revision": 4,
          "author": {
            "did": "did:plc:alice123"
          },
          "tags": ["spaces", "ui"],
          "notes": null
        }
        """

        let fields = RecordInspectorFieldParser.parseFields(from: json)
        #expect(fields.first?.key == "$type")
        #expect(fields.first?.value == "space.swan.doc")
        #expect(fields.contains(where: { $0.key == "published" && $0.value == "true" }))
        #expect(fields.contains(where: { $0.key == "revision" && $0.value == "4" }))
        #expect(fields.contains(where: { $0.key == "notes" && $0.value == "null" }))
        #expect(fields.contains(where: { $0.key == "author" && $0.isSectionHeader && $0.depth == 0 }))
        let didField = fields.first(where: { $0.key == "did" })
        #expect(didField?.value == "did:plc:alice123")
        #expect(didField?.depth == 1)
        #expect(fields.contains(where: { $0.key == "tags" && $0.isSectionHeader && $0.value == "2 items" }))
        let firstTagField = fields.first(where: { $0.key == "[0]" })
        #expect(firstTagField?.value == "spaces")
        #expect(firstTagField?.depth == 1)

        #expect(RecordInspectorFieldParser.parseFields(from: "not-json").isEmpty)
    }

    @MainActor
    @Test("RecordInspectorFieldCache skips parsing in raw JSON mode, reuses cache, and drops stale results")
    func testRecordInspectorFieldCacheRawSkipAndStaleCancellation() async {
        actor InvocationCounter {
            var count = 0
            func increment() { count += 1 }
            func value() -> Int { count }
        }

        let cache = RecordInspectorFieldCache()
        let counter = InvocationCounter()
        let jsonA = #"{"$type":"space.swan.doc","title":"Alpha"}"#
        let jsonB = #"{"$type":"space.swan.doc","title":"Beta"}"#

        // Raw JSON mode performs zero parses
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: true) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 0)
        #expect(cache.parseCount == 0)
        #expect(cache.fields.isEmpty)

        // Switching to structured mode parses once
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: false) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 1)
        #expect(cache.parseCount == 1)
        #expect(cache.fields.contains(where: { $0.key == "title" && $0.value == "Alpha" }))

        // Repeated prepare for the same record reuses cached fields without re-parsing
        await cache.prepare(recordID: "rec-a", json: jsonA, showRawJSON: false) { raw in
            await counter.increment()
            return RecordInspectorFieldParser.parseFields(from: raw)
        }
        #expect(await counter.value() == 1)
        #expect(cache.parseCount == 1)

        // Stale slow parse for record A is dropped once record B supersedes it
        let slowTaskA = Task {
            await cache.prepare(recordID: "rec-stale", json: jsonA, showRawJSON: false) { raw in
                try? await Task.sleep(for: .milliseconds(80))
                return RecordInspectorFieldParser.parseFields(from: raw)
            }
        }
        await Task.yield()
        await cache.prepare(recordID: "rec-b", json: jsonB, showRawJSON: false) { raw in
            RecordInspectorFieldParser.parseFields(from: raw)
        }
        await slowTaskA.value

        #expect(cache.cachedKey == RecordInspectorFieldCache.Key(recordID: "rec-b", json: jsonB))
        #expect(cache.fields.contains(where: { $0.key == "title" && $0.value == "Beta" }))
        #expect(!cache.fields.contains(where: { $0.value == "Alpha" }))
    }

    @Test("SpacePolicySummary titles reflect all access postures cleanly")
    func testSpacePolicySummaryPostureTitles() {
        #expect(SpacePolicySummary.personal.title == "Personal Space")
        #expect(
            SpacePolicySummary.memberList(
                publicRead: false,
                publicWrite: false,
                allowedApps: [],
                publishPolicy: false,
                publishMembers: false
            ).title == "Member Space"
        )
        #expect(
            SpacePolicySummary.memberList(
                publicRead: true,
                publicWrite: true,
                allowedApps: [],
                publishPolicy: false,
                publishMembers: false
            ).title == "Member Space (Public Read & Write)"
        )
        #expect(
            SpacePolicySummary.group(publicRead: true, unlisted: false, grants: []).title == "Group Space (Public Read)"
        )
        #expect(
            SpacePolicySummary.group(publicRead: false, unlisted: true, grants: []).title == "Group Space"
        )
    }

    @MainActor
    @Test("renders offscreen Create Space sheet and Space Detail snapshots when snapshot dir is configured")
    func captureSpacesSnapshotsIfRequested() async throws {
        guard let dir = try OmniPaletteTests.snapshotOutputDirectory() else {
            return
        }

        let account = await makeTestAccount(id: "did:plc:alice123", handle: "alice.bsky.social")
        let accountStore = AccountStore()

        let createSheet = CreateSpaceSheet(account: account)
            .environment(accountStore)
        try OmniPaletteTests.renderSnapshot(
            view: createSheet.preferredColorScheme(.dark),
            appearance: NSAppearance(named: .darkAqua),
            size: CGSize(width: 520, height: 560),
            to: dir.appendingPathComponent("create-space-sheet-dark.png")
        )

        let space = try SpaceItem(
            uriString: "at:space/did:plc:alice123/space.swan.drive/work-docs",
            accountDID: "did:plc:alice123",
            repoRev: "3l3vbfz2zsk22",
            spaceRev: "3l3vbfz2zsk77"
        )
        let policySheet = SpacePolicyEditorSheet(
            space: space,
            currentPolicy: .memberList(
                publicRead: true,
                publicWrite: false,
                allowedApps: ["https://catbird.blue/oauth-client-metadata.json"],
                publishPolicy: true,
                publishMembers: false
            ),
            account: account,
            model: SpaceDetailModel()
        )
        try OmniPaletteTests.renderSnapshot(
            view: policySheet.preferredColorScheme(.dark),
            appearance: NSAppearance(named: .darkAqua),
            size: CGSize(width: 540, height: 560),
            to: dir.appendingPathComponent("space-policy-sheet-dark.png")
        )
    }
}
