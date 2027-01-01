import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

private actor StartOverServer {
    private(set) var present: Set<String>
    private(set) var deleted: [String] = []
    private let refusal: (any Error)?
    private let keepsSpaces: Bool
    private var losesResponse: Bool

    init(_ present: [SpaceRef], refusal: (any Error)? = nil, keepsSpaces: Bool = false, losesResponse: Bool = false) {
        self.present = Set(present.map { $0.uriString() })
        self.refusal = refusal
        self.keepsSpaces = keepsSpaces
        self.losesResponse = losesResponse
    }

    func exists(_ space: SpaceRef) -> Bool { present.contains(space.uriString()) }

    func delete(_ space: SpaceRef) throws {
        if let refusal { throw refusal }
        deleted.append(space.uriString())
        if !keepsSpaces { present.remove(space.uriString()) }
        if losesResponse {
            losesResponse = false
            throw URLError(.networkConnectionLost)
        }
    }
}

private final class StartOverFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set(_ new: Bool) { lock.withLock { value = new } }
}

private struct NothingOnServer: DriveLocatorServer {
    func currentFormat() -> Int? { nil }
    func hasV3Vault() -> Bool { false }
}

struct DriveStartOverTests {
    private static let did = "did:plc:alice"
    private static let mark = DriveV3Mark(sequence: 4, digest: Data([1]))
    private let vaults = InMemoryDriveVaultKeyStore()
    private let marks = InMemoryDriveV3MarkStore()
    private let flag = StartOverFlag()
    private let older: SpaceRef
    private let newer: SpaceRef

    init() throws {
        older = try DriveLocator.currentSpace(Self.did)
        newer = try DriveLocator.v3Space(Self.did)
        try vaults.setVaultState(.encrypted, for: older.uriString())
        try vaults.setVaultState(.encrypted, for: newer.uriString())
        try marks.setMark(Self.mark, for: newer.uriString())
    }

    private func startOver(_ server: StartOverServer) throws -> DriveStartOver {
        try DriveStartOver(
            owner: Self.did, spaces: [older, newer], vaultStore: vaults, marks: marks,
            exists: { await server.exists($0) }, delete: { try await server.delete($0) },
            isPending: { [flag] in flag.isSet }, setPending: { [flag] in flag.set($0) }
        )
    }

    private func locate() async throws -> DriveLocation {
        try await DriveLocator(did: Self.did, vaultStore: vaults, marks: marks, server: NothingOnServer()).locate()
    }

    @Test func offersSetupAfterwards() async throws {
        // Deleting on the server alone strands this Mac.
        try marks.setMark(nil, for: newer.uriString())
        try vaults.setVaultState(nil, for: newer.uriString())
        await #expect(throws: DriveError.vaultMissing) { try await locate() }

        let server = StartOverServer([older, newer])
        try await startOver(server).run()
        #expect(await server.deleted == [older.uriString(), newer.uriString()])
        #expect(try await locate() == .none)
        #expect(!flag.isSet)
    }

    @Test func forgetsOnlyThisDrive() async throws {
        let other = try DriveLocator.currentSpace("did:plc:bob").uriString()
        try vaults.setVaultState(.encrypted, for: other)
        try vaults.setRecoveryCode("other", for: other)
        try await startOver(StartOverServer([newer])).run()
        #expect(try vaults.vaultState(for: other) == .encrypted)
        #expect(try vaults.recoveryCode(for: other) == "other")
        #expect(try vaults.vaultState(for: older.uriString()) == nil)
        #expect(try marks.mark(for: newer.uriString()) == nil)
    }

    @Test func aRefusedDeletionForgetsNothing() async throws {
        let refusal = ATProtoXRPCError(error: "NotAuthorized", statusCode: 403)
        for server in [StartOverServer([older, newer], refusal: refusal), StartOverServer([older, newer], keepsSpaces: true)] {
            await #expect(throws: (any Error).self) { try await startOver(server).run() }
            try await startOver(server).finishIfInterrupted()
            #expect(try vaults.vaultState(for: older.uriString()) == .encrypted)
            #expect(try marks.mark(for: newer.uriString()) == Self.mark)
            #expect(!flag.isSet)
        }
    }

    @Test func aLostResponseIsFinishedLaterWithoutDeleting() async throws {
        let server = StartOverServer([newer], losesResponse: true)
        await #expect(throws: URLError.self) { try await startOver(server).run() }
        #expect(flag.isSet)
        #expect(try marks.mark(for: newer.uriString()) == Self.mark)

        try await startOver(server).finishIfInterrupted()
        #expect(await server.deleted == [newer.uriString()])
        #expect(try await locate() == .none)
    }

    @Test func nothingIsForgottenUnlessTheOwnerStartedOver() async throws {
        try await startOver(StartOverServer([])).finishIfInterrupted()
        #expect(try vaults.vaultState(for: older.uriString()) == .encrypted)
        #expect(try marks.mark(for: newer.uriString()) == Self.mark)
    }

    @Test func onlyTheOwnersPersonalDriveCanBeDeleted() throws {
        let foreign = try DriveLocator.v3Space("did:plc:bob")
        let share = try SpaceRef(spaceDID: Self.did, spaceType: SpaceDriveStorage.shareType, skey: "one")
        for spaces in [[foreign], [newer, share], []] {
            #expect(throws: DriveError.readOnly) {
                try DriveStartOver(owner: Self.did, spaces: spaces, vaultStore: vaults, marks: marks, exists: { _ in true },
                                   delete: { _ in }, isPending: { false }, setPending: { _ in })
            }
        }
    }

    @Test func confirmationNeedsTheAccountsHandle() {
        #expect(DriveStartOver.confirms(" @Alice.Example ", handle: "alice.example"))
        #expect(!DriveStartOver.confirms("alice", handle: "alice.example"))
        #expect(!DriveStartOver.confirms("", handle: ""))
    }

    @MainActor @Test func onlyALockedPersonalDriveStartsOver() async throws {
        let files = try DriveTestDirectory()
        defer { files.cleanUp() }
        let host = DriveV3FakeHost(), desk = try DriveV3Desk(host, in: files.root)
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: Self.did, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let library = DriveLibrary(root: files.root.appending(path: "Library")), storage = try desk.storage()
        library.keep(storage, for: account)
        let browser = DriveBrowser(storage: storage, library: library, account: account, queue: .inMemory(),
                                   locksRoot: files.root.appending(path: "Locks"), syncStateRoot: files.root.appending(path: "Sync"),
                                   vaultKeyStore: vaults)
        var finderTold: String?
        browser.onVaultLocked = { finderTold = $0 }
        let server = StartOverServer([older, newer]), operation = try startOver(server)

        #expect(await !browser.startOver(operation))
        #expect(await server.deleted.isEmpty)

        browser.vaultLocked = true
        #expect(await browser.startOver(operation))
        #expect(await server.present.isEmpty)
        #expect(library.openDrive(for: account) == nil)
        #expect(library.restarts(account.id) == 1)
        #expect(finderTold == account.id)
        #expect(browser.modalBusy == nil)
    }
}
