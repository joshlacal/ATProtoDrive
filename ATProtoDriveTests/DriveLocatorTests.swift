import Foundation
import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

private actor LocatorAnswers: DriveLocatorServer {
    private let format: Result<Int?, any Error>
    private let vault: Result<Bool, any Error>
    private(set) var asked = 0

    init(format: Result<Int?, any Error> = .success(nil), vault: Result<Bool, any Error> = .success(false)) {
        self.format = format
        self.vault = vault
    }

    func currentFormat() throws -> Int? {
        asked += 1
        return try format.get()
    }

    func hasV3Vault() throws -> Bool {
        asked += 1
        return try vault.get()
    }
}

struct DriveLocatorTests {
    private static let did = "did:plc:alice"
    private static let refusal = ATProtoXRPCError(error: "InternalServerError", statusCode: 500)
    private let host = DriveV3FakeHost()
    private let files: DriveTestDirectory
    private let desk: DriveV3Desk
    private let code: String

    init() throws {
        files = try DriveTestDirectory()
        desk = try DriveV3Desk(host, in: files.root)
        code = try DriveSpaceCipher.generateRecoveryCode()
    }

    private func locator(_ server: any DriveLocatorServer = LocatorAnswers()) -> DriveLocator {
        DriveLocator(did: Self.did, vaultStore: desk.mac.vaults, marks: desk.mac.marks, server: server)
    }

    @Test func eachRowOfTheTable() async throws {
        defer { files.cleanUp() }
        #expect(try await locator(LocatorAnswers(format: .success(3))).locate() == .v3)
        // While a drive is moving, its new Space is only partly filled.
        #expect(try await locator(LocatorAnswers(format: .success(1), vault: .success(true))).locate() == .current)
        #expect(try await locator(LocatorAnswers(format: .success(2), vault: .success(true))).locate() == .current)
        #expect(try await locator(LocatorAnswers(vault: .success(true))).locate() == .v3)
        #expect(try await locator().locate() == .none)

        let current = try DriveLocator.currentSpace(Self.did).uriString()
        try desk.mac.vaults.setVaultState(.encrypted, for: current)
        await #expect(throws: DriveError.vaultMissing) {
            try await locator(LocatorAnswers(vault: .success(true))).locate()
        }

        _ = try await desk.storage().create(recoveryCode: code)
        let server = LocatorAnswers(format: .success(2))
        #expect(try await locator(server).locate() == .v3)
        #expect(await server.asked == 0)
    }

    @Test func aServerErrorIsNotAnAnswer() async throws {
        defer { files.cleanUp() }
        await #expect(throws: ATProtoXRPCError.self) {
            try await locator(LocatorAnswers(format: .failure(Self.refusal), vault: .success(true))).locate()
        }
        await #expect(throws: URLError.self) {
            try await locator(LocatorAnswers(vault: .failure(URLError(.timedOut)))).locate()
        }
    }

    @Test func anOfflineCopyOfTheCurrentDriveOpensWithoutAServer() async throws {
        defer { files.cleanUp() }
        let server = LocatorAnswers(format: .failure(URLError(.notConnectedToInternet)))
        #expect(try await locator(server).locate(hasCurrentCopy: true) == .current)
        #expect(await server.asked == 0)
    }

    @MainActor @Test func aHiddenDriveNeverOffersSetup() async throws {
        defer { files.cleanUp() }
        _ = try await desk.storage().create(recoveryCode: code)
        for kind in [DriveV3Kind.vault, .head, .item, .content] { await host.hide(kind) }
        #expect(try await locator().locate() == .v3)

        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: Self.did, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = try DriveBrowser(storage: desk.storage(), library: DriveLibrary(root: files.root.appending(path: "Library")),
                                       account: account, queue: .inMemory())
        await browser.load()
        #expect(browser.problem == DriveError.vaultMissing.localizedDescription)
        #expect(!browser.setupRequired && !browser.loaded)
    }

    @MainActor @Test func aDriveThatWasNeverMadeOffersSetup() async throws {
        defer { files.cleanUp() }
        let client = await ATProtoClient(baseURL: URL(string: "https://example.com")!)
        let resolver = SpaceHostResolver(didResolver: ClientDIDResolver(client: client))
        let account = AccountStore.Account(id: Self.did, handle: "alice.test", client: client,
                                           credentials: SpaceCredentialManager(client: client, resolver: resolver), authMode: .cab)
        let browser = try DriveBrowser(storage: desk.storage(), library: DriveLibrary(root: files.root.appending(path: "Library")),
                                       account: account, queue: .inMemory())
        await browser.load()
        #expect(browser.setupRequired)
    }

    // MARK: Creating

    private func creation(
        canUpload: Bool = true, server: any DriveLocatorServer = LocatorAnswers(), made: DriveV3Count,
        createSpace: @escaping @Sendable () async throws -> Void = {}
    ) -> DriveCreation {
        DriveCreation(locator: locator(server), canUpload: { canUpload }, createSpace: {
            _ = await made.next()
            try await createSpace()
        })
    }

    @Test func anInterruptedCreationCanBeRepeated() async throws {
        defer { files.cleanUp() }
        let made = DriveV3Count()
        await host.beforeNextApply { throw URLError(.networkConnectionLost) }
        await #expect(throws: URLError.self) {
            try await creation(made: made).create(desk.storage(), recoveryCode: code)
        }
        #expect(await host.stored(.vault).isEmpty)

        // The Space is there now, so the server refuses to make another.
        let exists = ATProtoXRPCError(error: "SpaceAlreadyExists", statusCode: 400)
        try await creation(made: made, createSpace: { throw exists }).create(desk.storage(), recoveryCode: code)
        #expect(try await desk.storage().load().items.isEmpty)
        #expect(await made.next() == 3)
    }

    @Test func aSpaceThatWasNeverMadeKeepsItsReason() async throws {
        defer { files.cleanUp() }
        await host.removeSpace()
        await #expect(throws: ATProtoXRPCError.self) {
            try await creation(made: DriveV3Count(), createSpace: { throw Self.refusal }).create(desk.storage(), recoveryCode: code)
        }
        #expect(await host.batches.isEmpty)
    }

    @Test func creatingNeedsTheUploadPermission() async throws {
        defer { files.cleanUp() }
        let made = DriveV3Count()
        await #expect(throws: DriveError.uploadPermissionMissing) {
            try await creation(canUpload: false, made: made).create(desk.storage(), recoveryCode: code)
        }
        #expect(await made.next() == 1)
        #expect(await host.requests.isEmpty)
    }

    /// The setup screen may have been open since before another device made one.
    @Test func creatingNeverHidesACurrentDrive() async throws {
        defer { files.cleanUp() }
        let made = DriveV3Count()
        await #expect(throws: DriveError.conflict) {
            try await creation(server: LocatorAnswers(format: .success(1)), made: made).create(desk.storage(), recoveryCode: code)
        }
        #expect(await made.next() == 1)
        #expect(await host.requests.isEmpty)
    }

    @Test func removingAnAccountRemovesBothCodes() async throws {
        defer { files.cleanUp() }
        _ = try await desk.storage().create(recoveryCode: code)
        let vaults = desk.mac.vaults, current = try DriveLocator.currentSpace(Self.did).uriString()
        try vaults.setRecoveryCode(code, for: current)
        DriveLocator.forgetCodes(for: Self.did, in: vaults)
        #expect(try vaults.recoveryCode(for: current) == nil)
        #expect(try vaults.recoveryCode(for: DriveV3Mac.space) == nil)
        #expect(try await locator().locate() == .v3)
        await #expect(throws: DriveError.vaultLocked) { try await desk.storage().load() }
    }
}

/// How the locator reads a real server's answers.
struct DriveAccountServerTests {
    private var calls = DriveV3StubCalls()
    private var server: DriveAccountServer { DriveAccountServer(calls: calls, did: "did:plc:alice") }

    private static func refusal(_ name: String, _ status: Int) -> ATProtoXRPCError {
        ATProtoXRPCError(error: name, statusCode: status)
    }

    private static func record(_ collection: String, _ key: String) throws -> ComAtprotoSpaceListRecords.Record {
        try .init(collection: NSID(nsidString: collection), rkey: RecordKey(keyString: key),
                  cid: CIDString(cidString: CID.fromBlob(Data([1])).string), value: nil)
    }

    @Test mutating func theNewestRevisionNamesTheFormat() async throws {
        let revisions = try [1, 2].map { try Self.record(SpaceDriveStorage.revisionCollection, SpaceDriveStorage.revisionKey($0)) }
        calls.onListRecords = { _ in .init(records: revisions) }
        calls.onGetRecord = { input in
            let uri = try input.space.recordURI(authorDID: input.space.spaceDID, collection: input.collection.description,
                                                recordKey: input.rkey.description)
            let format = input.rkey.description == SpaceDriveStorage.revisionKey(2) ? 3 : 1
            return try .init(uri: uri, cid: CIDString(cidString: CID.fromBlob(Data([1])).string), value: ATProtocolUnknown(data: .object(["format": .integer(format)])))
        }
        #expect(try await server.currentFormat() == 3)
        calls.onGetRecord = { _ in throw Self.refusal("RecordNotFound", 404) }
        await #expect(throws: (any Error).self) { try await server.currentFormat() }
    }

    @Test mutating func anEmptyEncryptedDriveIsStillADrive() async throws {
        let vault = try Self.record(SpaceDriveStorage.vaultCollection, DriveSpaceVaultDescriptor.recordKey)
        calls.onListRecords = { .init(records: $0.collection?.description == SpaceDriveStorage.vaultCollection ? [vault] : []) }
        #expect(try await server.currentFormat() == 2)
    }

    @Test(arguments: ["SpaceNotFound", "RepoNotFound"])
    mutating func aMissingSpaceIsNoDrive(name: String) async throws {
        calls.onListRecords = { _ in throw Self.refusal(name, 404) }
        calls.onGetRecord = { _ in throw Self.refusal(name, 404) }
        #expect(try await server.currentFormat() == nil)
        #expect(try await !server.hasV3Vault())
    }

    @Test mutating func anErrorIsReported() async throws {
        calls.onListRecords = { _ in throw Self.refusal("InternalServerError", 500) }
        calls.onGetRecord = { _ in throw Self.refusal("InternalServerError", 500) }
        await #expect(throws: ATProtoXRPCError.self) { try await server.currentFormat() }
        await #expect(throws: ATProtoXRPCError.self) { try await server.hasV3Vault() }
    }
}
