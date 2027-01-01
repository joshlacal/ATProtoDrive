import DriveCore
import DriveCoreTestFixtures
import DriveSwanChannel
import Foundation
import Petrel

struct ResponseFailure: Error {
    let endpoint: String
    let status: Int
    let reason: String
}

actor Router {
    func request(_ method: String, _ query: [URLQueryItem] = [], body: Data? = nil, contentType: String? = nil,
                 owner: Bool = true) throws -> Data {
        var parts = URLComponents()
        parts.path = "/xrpc/com.atproto." + method
        if !query.isEmpty { parts.queryItems = query }
        guard let uri = parts.string else { throw DriveError.invalidData }
        try DrivePipe.write(DriveRequest(owner: owner, uri: uri, body: body, contentType: contentType), to: .standardOutput)
        guard let response = try DrivePipe.read(DriveResponse.self, from: .standardInput) else { throw DrivePipe.Failure.incomplete }
        guard (200...299).contains(response.status) else {
            let error = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
            throw ResponseFailure(endpoint: method, status: response.status, reason: error?["error"] as? String ?? "Unknown")
        }
        return response.body
    }

    /// What the server received since the last call. The server counts, so nothing the client forgot is missed.
    func received() throws -> [DriveReceived] {
        try DrivePipe.write(DriveRequest(owner: true, uri: DriveReceived.uri, body: nil), to: .standardOutput)
        guard let response = try DrivePipe.read(DriveResponse.self, from: .standardInput) else { throw DrivePipe.Failure.incomplete }
        return try JSONDecoder().decode([DriveReceived].self, from: response.body)
    }

    func create(_ ref: SpaceRef, personal: Bool) throws {
        let input = try ComAtprotoSpaceCreateSpace.Input(
            spaceType: NSID(nsidString: ref.spaceType), skey: RecordKey(keyString: ref.skey),
            policy: personal ? .comAtprotoPersonalspacePolicy(.init()) : .comAtprotoMemberspacePolicy(.init())
        )
        let bytes = try request("space.createSpace", body: JSONEncoder().encode(input))
        guard try JSONDecoder().decode(ComAtprotoSpaceCreateSpace.Output.self, from: bytes).space == ref else {
            throw DriveError.wrongPolicy
        }
    }

    nonisolated func storage(
        _ ref: SpaceRef,
        _ access: SpaceDriveStorage.Access,
        vaultStore: any DriveVaultKeyStore = InMemoryDriveVaultKeyStore()
    ) throws -> SpaceDriveStorage {
        let owner = access != .reader
        return try SpaceDriveStorage.make(ref: ref, access: access, vaultStore: vaultStore, policy: {
            let input = ComAtprotoSpaceGetSpace.Parameters(space: ref)
            let data = try await self.request("space.getSpace", input.asQueryItems())
            let info = try JSONDecoder().decode(ComAtprotoSpaceGetSpace.Output.self, from: data)
            guard info.space == ref else { throw DriveError.wrongPolicy }
            switch info.policy {
            case .comAtprotoPersonalspacePolicy: return .personal
            case .comAtprotoMemberspacePolicy(let member):
                return .memberList(publicRead: member.publicRead == true, publicWrite: member.publicWrite == true,
                                   allowedApps: member.allowedApps?.map(\.description) ?? [],
                                   publishPolicy: member.publishPolicy == true, publishMembers: member.publishMembers == true)
            default: throw DriveError.wrongPolicy
            }
        }, list: { input in
            do {
                let data = try await self.request("space.listRecords", input.asQueryItems(), owner: owner)
                return try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: data)
            } catch let error as ResponseFailure where owner && error.reason == "RepoNotFound" && input.cursor == nil {
                return .init(records: [])
            }
        }, get: { input in
            let data = try await self.request("space.getRecord", input.asQueryItems(), owner: owner)
            return try JSONDecoder().decode(ComAtprotoSpaceGetRecord.Output.self, from: data)
        }, create: { input in
            let data = try await self.request("space.createRecord", body: JSONEncoder().encode(input), owner: owner)
            return try JSONDecoder().decode(ComAtprotoSpaceCreateRecord.Output.self, from: data)
        })
    }
}

@main
struct DriveRoundTrip {
    static func main() async {
        if CommandLine.arguments.dropFirst().first == "--print-scope" {
            print(DriveOAuthConfiguration.scope)
            return
        }
        do { try await exercise() } catch {
            FileHandle.standardError.write(Data("Drive ↔ Swan FAILED · \(error)\n".utf8))
            exit(1)
        }
    }

    static func exercise() async throws {
        let owner = CommandLine.arguments[1], reader = try DID(didString: CommandLine.arguments[2])
        let root = URL(filePath: CommandLine.arguments[3])
        let router = Router()
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        try await router.create(ref, personal: true)
        let drive = try router.storage(ref, .personal)
        let initial = try await drive.load()
        guard initial.items.isEmpty else { throw DriveError.invalidData }
        let input = root.appendingPathComponent("sample.bin")
        let bytes = Data(repeating: 0x52, count: DriveFormat.blockSize + 47)
        try bytes.write(to: input)
        let imported = try await DriveFiles.importItems([input], into: nil, catalog: initial, storage: drive)
        let loaded = try await drive.load()
        guard loaded == imported.catalog, let current = loaded.items.values.first?.current,
              try await DriveFiles.read(current, from: drive, maximum: bytes.count) == bytes else { throw DriveError.invalidBlock }
        var draft = loaded
        let parent = try draft.createFolder(named: "Project", parent: nil)
        try draft.move(imported.selection, into: parent)
        let moved = try await drive.save(draft, replacing: loaded)
        guard try await drive.load() == moved else { throw DriveError.invalidData }
        guard try await drive.store(Data(bytes.prefix(DriveFormat.blockSize))) == current.blocks?.first else { throw DriveError.invalidBlock }
        do {
            _ = try await drive.save(loaded, replacing: loaded)
            throw DriveError.invalidData
        } catch DriveError.conflict {}

        try await offlineRoundTrip(drive, owner: owner, root: root, parent: parent)
        try await onDemandFinderRoundTrip(drive, owner: owner, root: root, parent: parent)
        try await updateAndBackUp(drive, root: root, input: input, parent: parent, bytes: bytes)

        let share = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.shareType, skey: "sample")
        try await router.create(share, personal: false)
        let outgoing = try router.storage(share, .outgoing)
        let selection = try moved.projection(of: imported.selection)
        let incoming = try router.storage(share, .reader)
        let access = try DriveShareAccess(ref: share, owner: owner, validate: { try await outgoing.checkPolicy() }, list: { input in
            let listing = try await router.request("memberspace.listMembers", input.asQueryItems())
            return try JSONDecoder().decode(ComAtprotoMemberspaceListMembers.Output.self, from: listing)
        }, remove: { input in
            _ = try await router.request("memberspace.removeMembers", body: JSONEncoder().encode(input))
        })
        let another = "did:plc:cdefghijklmnopqrstuvwxyz"
        let readers = try await DriveReaders.resolve(reader.description + ", " + another, owner: owner) { _ in
            throw DriveError.invalidReaders
        }
        let copied = try await access.publish(selection, from: drive, to: outgoing, readers: readers) { membership in
            try await expectDenied(incoming)
            _ = try await router.request("memberspace.putMembers", body: JSONEncoder().encode(membership))
        }
        let entries = try await access.members()
        guard entries.count == 2, let grant = entries.first(where: { $0.did == reader.description }), grant.read, !grant.write else {
            throw DriveError.wrongPolicy
        }
        let fetched = try await incoming.load()
        guard fetched == copied.catalog, let shared = fetched.items.values.first?.current,
              try await DriveFiles.read(shared, from: incoming, maximum: bytes.count) == bytes else { throw DriveError.invalidBlock }
        guard try await access.revoke(reader.description).map(\.did) == [another] else { throw DriveError.wrongPolicy }
        try await expectDenied(incoming)
        guard try await access.revoke(another).isEmpty else { throw DriveError.wrongPolicy }

        try await encryptedSpaceRoundTrip(router: router, owner: owner, root: root, existingDrive: drive, existingBytes: updatedBytes(bytes))
        try await storageV3RoundTrip(router: router, owner: owner, root: root)
        try await startOverRoundTrip(router: router, owner: owner)
        try await driveV3RoundTrip(router: router, owner: owner, root: root)
        try await teamDriveV3RoundTrip(router: router, owner: owner, root: root)
    }

    private static func updatedBytes(_ bytes: Data) -> Data {
        bytes + Data([0x71])
    }

    private static func encryptedSpaceRoundTrip(
        router: Router,
        owner: String,
        root: URL,
        existingDrive: SpaceDriveStorage,
        existingBytes: Data
    ) async throws {
        // 1. Fresh Labyrinth-encrypted personal Space.
        let encRef = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "encrypted-e2e")
        try await router.create(encRef, personal: true)
        let ownerVaultStore = InMemoryDriveVaultKeyStore()
        let encDrive = try router.storage(encRef, .personal, vaultStore: ownerVaultStore)
        let code = try DriveSpaceCipher.generateRecoveryCode()
        try await encDrive.initializeEncryption(recoveryCode: code)
        guard try await encDrive.isEncrypted() else { throw DriveError.invalidData }

        let marker = Data("Classified Labyrinth Space payload".utf8)
        var secretPayload = Data(repeating: 0x3C, count: DriveFormat.blockSize + 137)
        secretPayload.replaceSubrange(16..<(16 + marker.count), with: marker)
        let secretName = "TopSecret-Labyrinth.txt"
        let secretURL = root.appendingPathComponent(secretName)
        try secretPayload.write(to: secretURL)

        let base = try await encDrive.load()
        let imported = try await DriveFiles.importItems([secretURL], into: nil, catalog: base, storage: encDrive)
        guard let itemID = imported.selection.first,
              let importedItem = imported.catalog.items[itemID],
              let importedVersion = importedItem.current else { throw DriveError.missing }

        // Inspect raw Swan records directly: verify format == 2 and zero plaintext leakage.
        let ownerDID = try DID(didString: owner)
        let vaultQuery = try ComAtprotoSpaceGetRecord.Parameters(
            space: encRef, repo: ownerDID,
            collection: NSID(nsidString: SpaceDriveStorage.vaultCollection),
            rkey: RecordKey(keyString: DriveSpaceVaultDescriptor.recordKey)
        )
        let rawVaultData = try await router.request("space.getRecord", vaultQuery.asQueryItems())
        let rawVault = try JSONDecoder().decode(ComAtprotoSpaceGetRecord.Output.self, from: rawVaultData)
        _ = try DriveSpaceVaultDescriptor.fromRecord(rawVault.value)

        let revQuery = try ComAtprotoSpaceGetRecord.Parameters(
            space: encRef, repo: ownerDID,
            collection: NSID(nsidString: SpaceDriveStorage.revisionCollection),
            rkey: RecordKey(keyString: SpaceDriveStorage.revisionKey(1))
        )
        let rawRevData = try await router.request("space.getRecord", revQuery.asQueryItems())
        let rawRev = try JSONDecoder().decode(ComAtprotoSpaceGetRecord.Output.self, from: rawRevData)
        guard case .object(let revFields) = try rawRev.value.toData(),
              revFields["format"]?.intValue == 2,
              case .array(let remoteIndexKeys) = revFields["blocks"],
              !remoteIndexKeys.isEmpty else { throw DriveError.invalidData }

        let listBlocksQuery = try ComAtprotoSpaceListRecords.Parameters(
            space: encRef, repo: ownerDID,
            collection: NSID(nsidString: SpaceDriveStorage.blockCollection),
            limit: 100
        )
        let rawBlocksListData = try await router.request("space.listRecords", listBlocksQuery.asQueryItems())
        let rawBlocksList = try JSONDecoder().decode(ComAtprotoSpaceListRecords.Output.self, from: rawBlocksListData)
        let plainBlockKeys = Set(importedVersion.blocks ?? [])
        for rec in rawBlocksList.records {
            guard !plainBlockKeys.contains(rec.rkey.description) else { throw DriveError.invalidData }
            guard let recValue = rec.value,
                  case .object(let fields) = try recValue.toData(),
                  fields["format"]?.intValue == 2,
                  case .bytes(let ctBytes) = fields["data"] else { throw DriveError.invalidBlock }
            guard ctBytes.data.range(of: marker) == nil,
                  ctBytes.data.range(of: Data(secretName.utf8)) == nil else { throw DriveError.invalidBlock }
        }
        guard let rawRevText = String(bytes: rawRevData, encoding: .utf8),
              !rawRevText.contains(secretName),
              !rawRevText.contains("Classified Labyrinth") else { throw DriveError.invalidData }

        // Fresh reader without key throws vaultLocked; wrong code throws invalidCode; real code decrypts.
        let secondStore = InMemoryDriveVaultKeyStore()
        let secondDrive = try router.storage(encRef, .personal, vaultStore: secondStore)
        do {
            _ = try await secondDrive.load()
            throw DriveError.invalidData
        } catch DriveError.vaultLocked {}
        let wrongCode = try DriveSpaceCipher.generateRecoveryCode()
        do {
            try await secondDrive.unlock(with: wrongCode)
            throw DriveError.invalidData
        } catch DriveError.invalidCode {}
        try await secondDrive.unlock(with: code)
        let remoteLoaded = try await secondDrive.load()
        guard let remoteVersion = remoteLoaded.items[itemID]?.current,
              try await DriveFiles.read(remoteVersion, from: secondDrive, maximum: secretPayload.count) == secretPayload else {
            throw DriveError.invalidBlock
        }

        // Second-Mac on-demand replica + DriveHybridReadable hydrates and pushes encrypted edits cleanly.
        let replica = DriveReplica(root: root.appendingPathComponent("FinderEncrypted"), account: owner)
        let snap = try await replica.sync(with: secondDrive, owner: owner, enable: true, downloadAllBlocks: false)
        let hybrid = await replica.hybridReadable(remote: secondDrive)
        var hydrated = Data()
        for block in try await hybrid.parts(of: remoteVersion) {
            hydrated.append(try await hybrid.verified(block))
        }
        guard hydrated == secretPayload else { throw DriveError.invalidBlock }
        _ = try await DriveFiles.text("Encrypted Finder edit", named: "FinderEncNote.txt", parent: nil, catalog: snap.catalog, storage: replica)
        let pushed = try await replica.sync(with: secondDrive, owner: owner, downloadAllBlocks: false)
        guard !pushed.status.pending, try await encDrive.load().items.count == 2 else { throw DriveError.invalidData }

        // 2. Upgrade the existing plaintext `self` personal Space to Labyrinth format 2 in-place.
        let beforeUpgrade = try await existingDrive.load()
        let upgradeCode = try DriveSpaceCipher.generateRecoveryCode()
        let upgraded = try await existingDrive.upgradeToEncrypted(recoveryCode: upgradeCode)
        guard upgraded.revision == beforeUpgrade.revision + 1,
              try await existingDrive.isEncrypted(),
              upgraded.items.count == beforeUpgrade.items.count else { throw DriveError.invalidData }
        if let sampleItem = upgraded.items.values.first(where: { $0.name == "sample.bin" }),
           let current = sampleItem.current {
            guard try await DriveFiles.read(current, from: existingDrive, maximum: existingBytes.count) == existingBytes else {
                throw DriveError.invalidBlock
            }
        } else {
            throw DriveError.missing
        }
        let selfRef = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "self")
        let upgradedRevQuery = try ComAtprotoSpaceGetRecord.Parameters(
            space: selfRef, repo: ownerDID,
            collection: NSID(nsidString: SpaceDriveStorage.revisionCollection),
            rkey: RecordKey(keyString: SpaceDriveStorage.revisionKey(upgraded.revision))
        )
        let upgradedRevData = try await router.request("space.getRecord", upgradedRevQuery.asQueryItems())
        let upgradedRev = try JSONDecoder().decode(ComAtprotoSpaceGetRecord.Output.self, from: upgradedRevData)
        guard case .object(let uFields) = try upgradedRev.value.toData(),
              uFields["format"]?.intValue == 2 else { throw DriveError.invalidData }
    }

    private static func updateAndBackUp(_ drive: SpaceDriveStorage, root: URL, input: URL,
                                        parent: UUID, bytes: Data) async throws {
        // A repeat import must skip an unchanged multi-block file. Editing the tail
        // reuses the first block, creates a version and leaves unrelated entries out.
        let before = try await drive.load()
        let unchanged = try await DriveFinderUpdate.compare([input], into: parent, catalog: before)
        guard unchanged.unchanged == 1, unchanged.rows.isEmpty else { throw DriveError.invalidData }
        let updated = bytes + Data([0x71])
        try updated.write(to: input)
        let skip = root.appendingPathComponent("Never uploaded.txt")
        try Data("private".utf8).write(to: skip)
        let comparison = try await DriveFinderUpdate.compare([input, skip], into: parent, catalog: before)
        guard let edit = comparison.rows.first(where: { $0.action == .version }), comparison.rows.count == 2 else {
            throw DriveError.invalidData
        }
        _ = try await comparison.apply([edit.id], to: drive)
        let after = try await drive.load()
        guard after.items.count == before.items.count, let file = after.items.values.first(where: { $0.name == input.lastPathComponent }),
              file.versions.count == 2, !after.items.values.contains(where: { $0.name == skip.lastPathComponent }),
              try await DriveFiles.read(file.versions[1], from: drive, maximum: updated.count) == updated,
              try await DriveFiles.read(file.versions[0], from: drive, maximum: bytes.count) == bytes else {
            throw DriveError.invalidBlock
        }
        // Send the same encrypted bytes opened independently in the app tests.
        guard let encrypted = DriveArchiveFixture.ciphertext else { throw DriveError.invalidArchive }
        let archive = root.appendingPathComponent("Public-v1.atdlock")
        try encrypted.write(to: archive)
        let uploaded = try await DriveFiles.importItems([archive], into: nil, catalog: after, storage: drive)
        let fresh = try await drive.load()
        guard let id = uploaded.selection.first, let backup = fresh.items[id]?.current,
              try await DriveFiles.read(backup, from: drive, maximum: encrypted.count) == encrypted else {
            throw DriveError.invalidArchive
        }
    }

    private static func offlineRoundTrip(_ drive: SpaceDriveStorage, owner: String, root: URL, parent: UUID) async throws {
        let first = DriveReplica(root: root.appendingPathComponent("Mac A"), account: owner)
        let second = DriveReplica(root: root.appendingPathComponent("Mac B"), account: owner)
        let a = try await first.sync(with: drive, owner: owner, enable: true)
        let b = try await second.sync(with: drive, owner: owner, enable: true)
        let notes = try await DriveFiles.text("On the train", named: "Journey.txt", parent: parent, catalog: a.catalog, storage: first)
        guard let id = notes.selection.first else { throw DriveError.missing }
        _ = try await DriveFiles.text("At home", named: "House.txt", parent: parent, catalog: b.catalog, storage: second)
        _ = try await first.sync(with: drive, owner: owner)
        let joined = try await second.sync(with: drive, owner: owner)
        let refreshed = try await first.sync(with: drive, owner: owner)
        guard !joined.status.pending, refreshed.catalog.items == joined.catalog.items, joined.catalog.items.count == 4,
              let version = joined.catalog.items[id]?.current,
              try await DriveFiles.read(version, from: second, maximum: 1024) == Data("On the train".utf8)
        else { throw DriveError.invalidData }

        // Both edits target one file. Publishing the second one silently would lose work.
        _ = try await DriveFiles.text("At the office", named: "Journey.txt", parent: parent, catalog: refreshed.catalog, storage: first, replacing: id)
        _ = try await DriveFiles.text("On the bus", named: "Journey.txt", parent: parent, catalog: joined.catalog, storage: second, replacing: id)
        _ = try await first.sync(with: drive, owner: owner)
        let conflicted = try await second.sync(with: drive, owner: owner)
        guard conflicted.status.hasConflicts,
              conflicted.status.conflicts.contains(where: { $0.id == id }) else {
            throw DriveError.invalidData
        }
        let local = DiskDriveStorage(root: root.appendingPathComponent("Preserved"))
        let recovered = try await second.preserveAndRefresh(with: drive, owner: owner, library: local)
        let preserved = try await local.load()
        guard let saved = preserved.items.values.first(where: { $0.name == "Journey.txt" })?.current,
              let remote = recovered.catalog.items[id]?.current, !recovered.status.pending,
              try await DriveFiles.read(saved, from: local, maximum: 1024) == Data("On the bus".utf8),
              try await DriveFiles.read(remote, from: second, maximum: 1024) == Data("At the office".utf8)
        else { throw DriveError.invalidData }
    }

    private static func onDemandFinderRoundTrip(_ drive: SpaceDriveStorage, owner: String, root: URL, parent: UUID) async throws {
        // Confirm cheap latestRevision() head check matches the loaded catalog revision.
        let before = try await drive.load()
        let rev = try await drive.latestRevision()
        guard rev == before.revision else { throw DriveError.invalidData }

        // Put a multi-block file on the server that a fresh on-demand replica has never downloaded.
        let remoteBytes = Data(repeating: 0x6D, count: DriveFormat.blockSize + 99)
        let remoteFile = root.appendingPathComponent("stream-me.bin")
        try remoteBytes.write(to: remoteFile)
        let uploaded = try await DriveFiles.importItems([remoteFile], into: parent, catalog: before, storage: drive)
        guard let remoteID = uploaded.selection.first,
              let remoteKey = uploaded.catalog.items[remoteID]?.current?.blocks?.first,
              try await drive.latestRevision() == before.revision + 1 else { throw DriveError.invalidData }

        // Sync in on-demand mode: catalog arrives, untouched remote block is NOT eagerly fetched.
        let replica = DriveReplica(root: root.appendingPathComponent("FinderOnDemand"), account: owner)
        let snap = try await replica.sync(with: drive, owner: owner, enable: true, downloadAllBlocks: false)
        guard try await replica.syncMode() == .onDemand,
              snap.catalog.items[remoteID] != nil else { throw DriveError.invalidData }
        do {
            _ = try await replica.localDisk().get(remoteKey)
            throw DriveError.invalidData
        } catch DriveError.invalidBlock {
            throw DriveError.invalidData
        } catch {}

        // Create a local edit in on-demand mode and push it without downloading untouched remote blocks.
        let localCreated = try await DriveFiles.text("From Finder", named: "FinderNote.txt", parent: parent, catalog: snap.catalog, storage: replica)
        guard let localID = localCreated.selection.first else { throw DriveError.missing }
        let pushed = try await replica.sync(with: drive, owner: owner, downloadAllBlocks: false)
        guard !pushed.status.pending,
              let serverRev = try? await drive.latestRevision(),
              serverRev == before.revision + 2,
              let serverItem = try await drive.load().items[localID]?.current,
              try await DriveFiles.read(serverItem, from: drive, maximum: 64) == Data("From Finder".utf8) else {
            throw DriveError.invalidData
        }

        // Stream the untouched remote block via DriveHybridReadable and verify bytes + local cache population.
        let hybrid = await replica.hybridReadable(remote: drive)
        let version = pushed.catalog.items[remoteID]?.current
        guard let version else { throw DriveError.missing }
        var assembled = Data()
        for block in try await hybrid.parts(of: version) {
            assembled.append(try await hybrid.verified(block))
        }
        guard assembled == remoteBytes,
              try await replica.localDisk().get(remoteKey).count == DriveFormat.blockSize else {
            throw DriveError.invalidBlock
        }
    }

    private static func expectDenied(_ storage: SpaceDriveStorage) async throws {
        do {
            _ = try await storage.load()
            throw DriveError.invalidData
        } catch let error as ResponseFailure where ["SpaceNotFound", "RepoNotFound", "NotAuthorized", "Forbidden"].contains(error.reason) {}
    }
}
