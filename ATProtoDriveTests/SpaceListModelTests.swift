//
//  SpaceListModelTests.swift
//  ATProtoDriveTests
//

import DriveCore
import Foundation
import Petrel
import Testing
@testable import ATProtoDrive

@Suite("SpaceListModel and SpaceItem Tests")
struct SpaceListModelTests {

    @Test("SpaceItem mapping correctly extracts components and flags own authority")
    func testSpaceItemOwnAuthorityMapping() throws {
        let ownDID = "did:plc:alice123"
        let spaceURI = "at:space/did:plc:alice123/com.example.drive/main"
        let ref = try SpaceRef(uriString: spaceURI)

        let item = SpaceItem(ref: ref, accountDID: ownDID)

        #expect(item.ref == ref)
        #expect(item.accountDID == ownDID)
        #expect(item.id == "\(ownDID):\(ref.uriString())")
        #expect(item.authorityDID == "did:plc:alice123")
        #expect(item.spaceType == "com.example.drive")
        #expect(item.skey == "main")
        #expect(item.isOwnAuthority == true)
        #expect(item.isDriveBackingSpace == false)
    }

    @Test("SpaceItem.isDriveBackingSpace flags Drive library, share, team, and folder Space types")
    func testIsDriveBackingSpaceClassification() throws {
        let ownDID = "did:plc:alice123"
        let librarySpace = try SpaceItem(
            uriString: "at:space/\(ownDID)/\(SpaceDriveStorage.personalType)/self",
            accountDID: ownDID
        )
        let shareSpace = try SpaceItem(
            uriString: "at:space/\(ownDID)/\(SpaceDriveStorage.shareType)/share-1",
            accountDID: ownDID
        )
        let teamSpace = try SpaceItem(
            uriString: "at:space/\(ownDID)/\(DriveV3GroupHost.teamDriveSpaceType)/team-1",
            accountDID: ownDID
        )
        let folderSpace = try SpaceItem(
            uriString: "at:space/\(ownDID)/\(DriveSharedFolder.spaceType)/folder-1",
            accountDID: ownDID
        )
        let customSpace = try SpaceItem(
            uriString: "at:space/\(ownDID)/com.example.notes/journal",
            accountDID: ownDID
        )

        #expect(librarySpace.isDriveBackingSpace == true)
        #expect(shareSpace.isDriveBackingSpace == true)
        #expect(teamSpace.isDriveBackingSpace == true)
        #expect(folderSpace.isDriveBackingSpace == true)
        #expect(customSpace.isDriveBackingSpace == false)
    }

    @MainActor
    @Test("deleteSpace refuses all protected Drive backing spaces before any network transport is called")
    func testDeleteSpaceRefusesProtectedDriveBackingSpacesPreNetwork() async throws {
        let ownDID = "did:plc:alice123"
        let client = await ATProtoClient(baseURL: URL(string: "https://pds.example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let credentials = SpaceCredentialManager(client: client, resolver: resolver)
        let account = AccountStore.Account(
            id: ownDID,
            handle: "alice.example.com",
            client: client,
            credentials: credentials,
            authMode: .cab
        )

        let protectedSpaces = [
            try SpaceItem(
                uriString: "at:space/\(ownDID)/\(SpaceDriveStorage.personalType)/self",
                accountDID: ownDID
            ),
            try SpaceItem(
                uriString: "at:space/\(ownDID)/\(SpaceDriveStorage.shareType)/share-1",
                accountDID: ownDID
            ),
            try SpaceItem(
                uriString: "at:space/\(ownDID)/\(DriveV3GroupHost.teamDriveSpaceType)/team-1",
                accountDID: ownDID
            ),
            try SpaceItem(
                uriString: "at:space/\(ownDID)/\(DriveSharedFolder.spaceType)/folder-1",
                accountDID: ownDID
            )
        ]

        let model = SpaceListModel(spaces: protectedSpaces)
        let deleteTracker = OpenSpaceTestTracker()
        let listTracker = OpenSpaceTestTracker()

        for space in protectedSpaces {
            await #expect(throws: SpaceDeletionError.protectedDriveSpace(space.spaceType)) {
                try await model.deleteSpace(
                    space: space,
                    account: account,
                    transport: { _ in
                        await deleteTracker.increment()
                        return 200
                    },
                    listSpacesTransport: { _ in
                        await listTracker.increment()
                        return (200, nil)
                    }
                )
            }
        }

        #expect(await deleteTracker.callCount == 0)
        #expect(await listTracker.callCount == 0)
        #expect(model.spaces == protectedSpaces)
    }

    @Test("SpaceItem mapping flags foreign authority when account DID does not match")
    func testSpaceItemForeignAuthorityMapping() throws {
        let userDID = "did:plc:bob456"
        let spaceURI = "at:space/did:plc:alice123/com.example.drive/shared-folder"
        let ref = try SpaceRef(uriString: spaceURI)

        let item = SpaceItem(ref: ref, accountDID: userDID)

        #expect(item.ref == ref)
        #expect(item.accountDID == userDID)
        #expect(item.id == "\(userDID):\(ref.uriString())")
        #expect(item.authorityDID == "did:plc:alice123")
        #expect(item.spaceType == "com.example.drive")
        #expect(item.skey == "shared-folder")
        #expect(item.isOwnAuthority == false)
    }

    @Test("SpaceItem convenience init from uriString")
    func testSpaceItemURIStringInit() throws {
        let ownDID = "did:plc:alice123"
        let spaceURI = "at:space/did:plc:alice123/com.atproto.feed/custom"

        let item = try SpaceItem(uriString: spaceURI, accountDID: ownDID)
        #expect(item.accountDID == ownDID)
        #expect(item.authorityDID == ownDID)
        #expect(item.spaceType == "com.atproto.feed")
        #expect(item.skey == "custom")
        #expect(item.isOwnAuthority == true)
        // Invalid URI throws
        #expect(throws: Error.self) {
            try SpaceItem(uriString: "not-a-space-uri", accountDID: ownDID)
        }
    }

    @Test("SpaceItem Hashable and Identifiable conformance")
    func testSpaceItemHashableAndIdentifiable() throws {
        let ref1 = try SpaceRef(uriString: "at:space/did:plc:user1/app.bsky.feed/item1")
        let ref2 = try SpaceRef(uriString: "at:space/did:plc:user1/app.bsky.feed/item1")
        let ref3 = try SpaceRef(uriString: "at:space/did:plc:user1/app.bsky.feed/item2")

        let item1 = SpaceItem(ref: ref1, accountDID: "did:plc:user1")
        let item2 = SpaceItem(ref: ref2, accountDID: "did:plc:user1")
        let item3 = SpaceItem(ref: ref3, accountDID: "did:plc:user1")

        #expect(item1 == item2)
        #expect(item1.hashValue == item2.hashValue)
        #expect(item1 != item3)
        #expect(item1.id == item2.id)
    }

    @MainActor
    @Test("SpaceListModel initial state")
    func testSpaceListModelInitialState() {
        let model = SpaceListModel()
        #expect(model.spaces.isEmpty)
        #expect(model.error == nil)
        #expect(model.isLoading == false)
    }

    @MainActor
    @Test("SpaceListModel initialized with custom items and error")
    func testSpaceListModelCustomInit() throws {
        let item = try SpaceItem(
            uriString: "at:space/did:plc:custom1/com.example.space/self",
            accountDID: "did:plc:custom1"
        )
        let modelWithSpaces = SpaceListModel(spaces: [item])
        #expect(modelWithSpaces.spaces.count == 1)
        #expect(modelWithSpaces.spaces.first == item)
        #expect(modelWithSpaces.error == nil)

        let modelWithError = SpaceListModel(spaces: [], error: "Test error message")
        #expect(modelWithError.spaces.isEmpty)
        #expect(modelWithError.error == "Test error message")
    }

    @Test("fetchAllSpaces accumulates across multiple pages using cursor")
    func testFetchAllSpacesPagination() async throws {
        let ref1 = try SpaceRef(uriString: "at:space/did:plc:alice/com.example.type/space1")
        let ref2 = try SpaceRef(uriString: "at:space/did:plc:alice/com.example.type/space2")
        let ref3 = try SpaceRef(uriString: "at:space/did:plc:alice/com.example.type/space3")

        let page1 = ComAtprotoSpaceListSpaces.Output(
            cursor: "cursor_page_2",
            spaces: [ComAtprotoSpaceListSpaces.SpaceView(space: ref1), ComAtprotoSpaceListSpaces.SpaceView(space: ref2)]
        )
        let page2 = ComAtprotoSpaceListSpaces.Output(
            cursor: nil,
            spaces: [ComAtprotoSpaceListSpaces.SpaceView(space: ref3)]
        )

        var requestedCursors: [String?] = []

        let result = try await SpaceListModel.fetchAllSpaces(accountDID: "did:plc:alice") { cursor in
            requestedCursors.append(cursor)
            if cursor == nil {
                return (200, page1)
            } else if cursor == "cursor_page_2" {
                return (200, page2)
            } else {
                return (404, nil)
            }
        }

        #expect(requestedCursors == [nil, "cursor_page_2"])
        #expect(result.count == 3)
        #expect(result[0].skey == "space1")
        #expect(result[1].skey == "space2")
        #expect(result[2].skey == "space3")
        #expect(result[0].isOwnAuthority == true)
    }

    @Test("fetchAllSpaces protects against duplicate cursor cycle loops")
    func testFetchAllSpacesCycleProtection() async throws {
        let ref = try SpaceRef(uriString: "at:space/did:plc:alice/com.example.type/space1")
        let loopingPage = ComAtprotoSpaceListSpaces.Output(
            cursor: "loop_cursor",
            spaces: [ComAtprotoSpaceListSpaces.SpaceView(space: ref)]
        )

        var requestCount = 0
        let result = try await SpaceListModel.fetchAllSpaces(accountDID: "did:plc:alice") { _ in
            requestCount += 1
            return (200, loopingPage)
        }

        // Second time "loop_cursor" is seen, it stops rather than infinite looping
        #expect(requestCount == 2)
        #expect(result.count == 2)
    }

    @Test("fetchAllSpaces propagates non-200 and XRPC errors")
    func testFetchAllSpacesErrorPropagation() async {
        await #expect(throws: Error.self) {
            try await SpaceListModel.fetchAllSpaces(accountDID: "did:plc:alice") { _ in
                throw ATProtoXRPCError(error: "SpaceNotFound", message: "The requested space does not exist", statusCode: 404)
            }
        }
    }

    // MARK: - Open Space by Reference Tests

    @MainActor
    @Test("openSpace validates and adds valid space ref for the right account")
    func testOpenSpaceValidRefAppearsForRightAccount() async throws {
        let accountDID = "did:plc:bob_account"
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.openSpace")
        defer { isolated.cleanUp() }

        let model = SpaceListModel(userDefaults: isolated.defaults)
        let validURI = "at:space/did:plc:authority123/space.swan.drive/shared-s1"
        let tracker = OpenSpaceTestTracker()

        let item = try await model.openSpace(
            uriString: validURI,
            accountDID: accountDID,
            credentialTransport: { ref in
                await tracker.record(ref: ref)
            }
        )

        let recordedRef = await tracker.recordedRef
        #expect(recordedRef?.uriString() == validURI)
        #expect(item.ref.uriString() == validURI)
        #expect(item.accountDID == accountDID)
        #expect(item.authorityDID == "did:plc:authority123")
        #expect(item.isOwnAuthority == false)
        #expect(model.spaces.contains(where: { $0.id == item.id }))

        let persisted = SpaceListModel.loadCustomSpaceURIs(for: accountDID, userDefaults: isolated.defaults)
        #expect(persisted.contains(validURI))
    }

    @MainActor
    @Test("openSpace rejects alpha-form space URI with invalidURI directing to at:space/ and skips network calls")
    func testOpenSpaceRejectsAlphaFormURI() async {
        let accountDID = "did:plc:bob_alpha_paste"
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.alphaPaste")
        defer { isolated.cleanUp() }

        let model = SpaceListModel(userDefaults: isolated.defaults)
        let credTracker = OpenSpaceTestTracker()
        let listTracker = OpenSpaceTestTracker()

        do {
            _ = try await model.openSpace(
                uriString: "at://did:plc:authority123/space/space.swan.drive/shared-s1",
                accountDID: accountDID,
                credentialTransport: { _ in await credTracker.increment() },
                listSpacesTransport: { _ in
                    await listTracker.increment()
                    return (200, nil)
                }
            )
            Issue.record("Expected openSpace to reject alpha-form URI with OpenSpaceError.invalidURI")
        } catch let error as OpenSpaceError {
            guard case .invalidURI(let message) = error else {
                Issue.record("Expected OpenSpaceError.invalidURI, got \(error)")
                return
            }
            #expect(message.contains("at:space/"))
        } catch {
            Issue.record("Expected OpenSpaceError.invalidURI, got \(error)")
        }

        let credCount = await credTracker.callCount
        let listCount = await listTracker.callCount
        #expect(credCount == 0)
        #expect(listCount == 0)
        #expect(SpaceListModel.loadCustomSpaceURIs(for: accountDID, userDefaults: isolated.defaults).isEmpty)
    }

    @Test("loadCustomSpaceURIs deduplicates at:space/ URIs and prunes unparseable alpha entries from UserDefaults")
    func testLoadCustomSpaceURIsDeduplicatesAndPrunesAlphaForm() {
        let accountDID = "did:plc:dave_alpha_saved"
        let key = SpaceListModel.customSpacesKey(for: accountDID)
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.alphaMigrate")
        defer { isolated.cleanUp() }

        isolated.defaults.set(
            [
                "at://did:plc:auth1/space/space.swan.drive/s1",
                "at:space/did:plc:auth1/space.swan.drive/s1",
                "at:space/did:plc:auth1/space.swan.drive/s1",
                "at:space/did:plc:auth2/space.swan.drive/s2",
                "not-a-valid-space-uri",
            ],
            forKey: key
        )

        let expected = ["at:space/did:plc:auth1/space.swan.drive/s1", "at:space/did:plc:auth2/space.swan.drive/s2"]
        #expect(SpaceListModel.loadCustomSpaceURIs(for: accountDID, userDefaults: isolated.defaults) == expected)
        #expect(isolated.defaults.stringArray(forKey: key) == expected)
    }

    @MainActor
    @Test("openSpace rejects malformed ref without invoking any network transport")
    func testOpenSpaceMalformedRefRejectedWithoutNetworkCall() async {
        let accountDID = "did:plc:alice_reject"
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.malformed")
        defer { isolated.cleanUp() }
        let model = SpaceListModel(userDefaults: isolated.defaults)
        let credTracker = OpenSpaceTestTracker()
        let listTracker = OpenSpaceTestTracker()

        // 1. Empty string
        await #expect(throws: OpenSpaceError.emptyURI) {
            try await model.openSpace(
                uriString: "   ",
                accountDID: accountDID,
                credentialTransport: { _ in await credTracker.increment() },
                listSpacesTransport: { _ in
                    await listTracker.increment()
                    return (200, nil)
                }
            )
        }

        // 2. Malformed URI
        await #expect(throws: OpenSpaceError.self) {
            try await model.openSpace(
                uriString: "not-a-valid-at-uri",
                accountDID: accountDID,
                credentialTransport: { _ in await credTracker.increment() },
                listSpacesTransport: { _ in
                    await listTracker.increment()
                    return (200, nil)
                }
            )
        }

        let credCount = await credTracker.callCount
        let listCount = await listTracker.callCount
        #expect(credCount == 0)
        #expect(listCount == 0)
    }

    @MainActor
    @Test("load restores persisted custom space references across launches")
    func testOpenSpacePersistedRefsRestoredOnLoad() async throws {
        let accountDID = "did:plc:carol_restore"
        let uri1 = "at:space/did:plc:auth1/space.swan.drive/s1"
        let uri2 = "at:space/did:plc:auth2/space.swan.drive/s2"
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.restore")
        defer { isolated.cleanUp() }

        SpaceListModel.saveCustomSpaceURIs([uri1, uri2], for: accountDID, userDefaults: isolated.defaults)

        let model = SpaceListModel(userDefaults: isolated.defaults)
        await model.load(accountDID: accountDID) { _ in
            // Server reports 0 spaces in listSpaces
            let emptyOutput = ComAtprotoSpaceListSpaces.Output(cursor: nil, spaces: [])
            return (200, emptyOutput)
        }

        #expect(model.spaces.count == 2)
        #expect(model.spaces.map { $0.ref.uriString() }.contains(uri1))
        #expect(model.spaces.map { $0.ref.uriString() }.contains(uri2))
        #expect(model.spaces.allSatisfy { $0.accountDID == accountDID })
    }

    @MainActor
    @Test("load does not duplicate custom space ref when listSpaces later reports same ref")
    func testOpenSpaceNoDuplicateWhenListSpacesLaterReportsSameRef() async throws {
        let accountDID = "did:plc:dave_dedup"
        let sharedURI = "at:space/did:plc:auth1/space.swan.drive/shared"
        let sharedRef = try SpaceRef(uriString: sharedURI)
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.dedup")
        defer { isolated.cleanUp() }

        SpaceListModel.saveCustomSpaceURIs([sharedURI], for: accountDID, userDefaults: isolated.defaults)

        let model = SpaceListModel(userDefaults: isolated.defaults)
        await model.load(accountDID: accountDID) { _ in
            // Server now reports the shared space in listSpaces
            let output = ComAtprotoSpaceListSpaces.Output(
                cursor: nil,
                spaces: [ComAtprotoSpaceListSpaces.SpaceView(space: sharedRef)]
            )
            return (200, output)
        }

        #expect(model.spaces.count == 1)
        #expect(model.spaces.first?.ref.uriString() == sharedURI)
    }

    @MainActor
    @Test("load restores persisted custom space references even when listSpaces fails with network/XRPC error")
    func testOpenSpacePersistedRefsRestoredOnFetchFailure() async throws {
        let accountDID = "did:plc:eve_fetch_error"
        let uri1 = "at:space/did:plc:auth1/space.swan.drive/s1"
        let uri2 = "at:space/did:plc:auth2/space.swan.drive/s2"
        let isolated = IsolatedUserDefaults(prefix: "SpaceListModelTests.fetchError")
        defer { isolated.cleanUp() }

        SpaceListModel.saveCustomSpaceURIs([uri1, uri2], for: accountDID, userDefaults: isolated.defaults)

        let model = SpaceListModel(userDefaults: isolated.defaults)
        await model.load(accountDID: accountDID) { _ in
            // Network / XRPC failure during listSpaces
            throw ATProtoXRPCError(error: "ServerUnavailable", message: "503 Service Unavailable", statusCode: 503)
        }

        // Persisted local custom spaces are restored independently
        #expect(model.spaces.count == 2)
        #expect(model.spaces.map { $0.ref.uriString() }.contains(uri1))
        #expect(model.spaces.map { $0.ref.uriString() }.contains(uri2))
        #expect(model.spaces.allSatisfy { $0.accountDID == accountDID })
        // Error is preserved alongside the restored items
        #expect(model.error != nil)
    }

}

actor OpenSpaceTestTracker {
    private(set) var callCount: Int = 0
    private(set) var recordedRef: SpaceRef? = nil

    func record(ref: SpaceRef) {
        callCount += 1
        recordedRef = ref
    }

    func increment() {
        callCount += 1
    }
}
