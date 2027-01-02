import DriveCore
import DriveSwanChannel
import Foundation
import Petrel
import PetrelGroups

extension ResponseFailure: DriveV3ServerError {
    var name: String { reason }
    var statusCode: Int { status }
    var headers: [String: String] { [:] }
}

/// Sends the app's requests through the pipe. Everything above this layer is the app's own code.
private struct PipeCalls: DriveV3Calls {
    let router: Router

    private func get<T: Decodable>(_ method: String, _ query: [URLQueryItem]) async throws -> T {
        try await JSONDecoder().decode(T.self, from: router.request(method, query))
    }

    func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
        try await get("space.getSpace", input.asQueryItems())
    }
    func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
        try await get("space.listRecords", input.asQueryItems())
    }
    func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
        try await get("space.getRecord", input.asQueryItems())
    }
    func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
        try await get("space.listRepoOps", input.asQueryItems())
    }
    func getLatestCommit(
        _ input: ComAtprotoSpaceGetLatestCommit.Parameters
    ) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
        try await get("space.getLatestCommit", input.asQueryItems())
    }
    func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
        _ = try await router.request("space.applyWrites", body: JSONEncoder().encode(input))
    }
    func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
        let data = try await router.request("repo.uploadBlob", body: bytes, contentType: "application/octet-stream")
        return try JSONDecoder().decode(ComAtprotoRepoUploadBlob.Output.self, from: data)
    }
    func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
        try await router.request("space.getBlob", input.asQueryItems())
    }
}

extension DriveRoundTrip {
    /// An owner who lost the code deletes the drive, then makes an empty one at the same address.
    static func startOverRoundTrip(router: Router, owner: String) async throws {
        let ref = try SpaceRef(spaceDID: owner, spaceType: SpaceDriveStorage.personalType, skey: "startover")
        let calls = PipeCalls(router: router), space = ref.uriString()
        let host = try DriveV3PetrelHost(calls: calls, owner: owner, space: ref)
        let vaults = InMemoryDriveVaultKeyStore(), marks = InMemoryDriveV3MarkStore()
        @Sendable func store() -> DriveV3Store { DriveV3Store(space: space, host: host, vaultStore: vaults, marks: marks) }

        try await router.create(ref, personal: true)
        let lost = try DriveSpaceCipher.generateRecoveryCode()
        _ = try await store().create(recoveryCode: lost)
        try await DriveStartOver(
            owner: owner, spaces: [ref], vaultStore: vaults, marks: marks,
            exists: { space in
                do {
                    _ = try await calls.getSpace(.init(space: space))
                    return true
                } catch let error as any DriveV3ServerError where error.name == "SpaceNotFound" {
                    return false
                }
            },
            delete: { space in
                _ = try await router.request("space.deleteSpace", body: JSONEncoder().encode(ComAtprotoSpaceDeleteSpace.Input(space: space)))
            },
            isPending: { false }, setPending: { _ in }
        ).run()

        try await router.create(ref, personal: true)
        guard try await host.read(.vault, key: DriveV3Vault.recordKey) == nil else { throw DriveError.invalidData }
        let made = try await store().create(recoveryCode: DriveSpaceCipher.generateRecoveryCode())
        guard made.entries.isEmpty else { throw DriveError.invalidData }
        let other = DriveV3Store(space: space, host: host, vaultStore: InMemoryDriveVaultKeyStore(), marks: InMemoryDriveV3MarkStore())
        do {
            try await other.unlock(recoveryCode: lost)
            throw DriveError.invalidData
        } catch DriveError.invalidCode {}
    }

    static func storageV3RoundTrip(router: Router, owner: String, root: URL) async throws {
        let ref = try SpaceRef(spaceDID: owner, spaceType: "blue.catbird.drive.library", skey: "v3")
        try await router.create(ref, personal: true)
        let host = try DriveV3PetrelHost(calls: PipeCalls(router: router), owner: owner, space: ref)
        let space = ref.uriString()
        let store = DriveV3Store(space: space, host: host, vaultStore: InMemoryDriveVaultKeyStore(),
                                 marks: InMemoryDriveV3MarkStore())
        let code = try DriveSpaceCipher.generateRecoveryCode()
        var state = try await store.create(recoveryCode: code)
        let journal = try DriveV3Journal(file: root.appending(path: "v3/uploads.json"))
        let date = Date(timeIntervalSince1970: 1_798_000_000)

        @Sendable func item(_ name: String, in parent: UUID?, _ version: DriveV3Version?) -> DriveV3Item {
            DriveV3Item(id: UUID(), parent: parent, name: name, kind: version == nil ? .folder : .file, created: date,
                        modified: date, starred: false, trashedAt: nil, versions: version.map { [$0] } ?? [])
        }

        // A nested folder, then a file stored in its record and one stored as a blob.
        let outer = item("Outer", in: nil, nil), inner = item("Inner", in: outer.id, nil)
        state = try await store.commit(.init(put: [inner, outer], remove: [], contents: [], dropContents: []), on: state)
        let small = Data("hello".utf8)
        let large = Data((0..<1_048_576).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ ($0 >> 9)) })
        for (name, bytes) in [("Small.txt", small), ("Large.bin", large)] {
            state = try await store.save(
                [.init(version: UUID(), date: date, size: Int64(bytes.count)) {
                    bytes.subdata(in: $0 * DriveFormat.blockSize..<min(bytes.count, ($0 + 1) * DriveFormat.blockSize))
                }],
                journal: journal,
                on: state,
                progress: { _, _ in },
                edits: { prepared in
                    .init(put: prepared.map { item(name, in: inner.id, $0.version) }, remove: [],
                          contents: prepared.flatMap(\.contents), dropContents: [])
                }
            )
        }

        // A second Mac needs the code, then sees the same bytes.
        let other = DriveV3Store(space: space, host: host, vaultStore: InMemoryDriveVaultKeyStore(),
                                 marks: InMemoryDriveV3MarkStore())
        do {
            _ = try await other.sync(from: nil)
            throw DriveError.invalidData
        } catch DriveError.vaultLocked {}
        try await other.unlock(recoveryCode: code)
        var seen = try await other.sync(from: nil)
        guard seen.entries == state.entries, seen.hashes == state.hashes, seen.entries.count == 4 else { throw DriveError.invalidData }
        for (name, bytes) in [("Small.txt", small), ("Large.bin", large)] {
            guard let version = find(name, seen)?.versions.last else { throw DriveError.missing }
            let contents = try await other.content(of: version)
            var read = Data()
            for index in 0..<(bytes.count + DriveFormat.blockSize - 1) / DriveFormat.blockSize {
                read += try await other.block(index, of: contents, size: version.size)
            }
            guard read == bytes else { throw DriveError.invalidBlock }
        }

        // The server never sees names or contents.
        for kind in [DriveV3Kind.vault, .item, .content, .head] {
            for record in try await host.list(kind, values: true) {
                guard let value = record.record else { throw DriveError.invalidData }
                let encoded = try JSONEncoder().encode(value)
                guard let raw = String(bytes: encoded, encoding: .utf8) else { throw DriveError.invalidData }
                for secret in ["Outer", "Inner", "Small", "Large", "hello", small.base64EncodedString()] {
                    guard !raw.contains(secret) else { throw DriveError.invalidData }
                }
            }
        }

        // A rename reaches the other Mac through the change log.
        guard var renamed = find("Small.txt", state) else { throw DriveError.missing }
        renamed.name = "Renamed.txt"
        state = try await store.commit(.init(put: [renamed], remove: [], contents: [], dropContents: []), on: state)
        guard let since = seen.rev, try await host.changes(since: since)?.count == 1 else { throw DriveError.invalidData }
        seen = try await other.sync(from: seen)
        guard seen.entries == state.entries else { throw DriveError.invalidData }

        // Of eight commits on the same state, one wins.
        let base = state
        let results = await withTaskGroup(of: Result<DriveV3State, any Error>.self) { group in
            for index in 0..<8 {
                let folder = item("Race \(index)", in: nil, nil)
                group.addTask {
                    do {
                        return try await .success(store.commit(
                            .init(put: [folder], remove: [], contents: [], dropContents: []), on: base
                        ))
                    } catch { return .failure(error) }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let winners = results.compactMap { try? $0.get() }
        let conflicts = results.filter { if case .failure(DriveError.conflict) = $0 { true } else { false } }
        guard winners.count == 1, conflicts.count == 7 else { throw DriveError.invalidData }
        state = winners[0]

        // Deleting a file removes its record and contents.
        guard let gone = find("Large.bin", state) else { throw DriveError.missing }
        let keys = Set(gone.versions.flatMap(\.content).map(\.key))
        state = try await store.commit(.init(put: [], remove: [gone.id], contents: [], dropContents: keys), on: state)
        seen = try await other.sync(from: seen)
        guard seen.entries == state.entries, find("Large.bin", seen) == nil, seen.entries.count == 4,
              try await host.list(.content, values: false).count == 1,
              try await host.list(.head, values: false).count == 1 else { throw DriveError.invalidData }
    }

    /// The whole path of the app: two Macs with offline copies, and how much each step sends.
    static func driveV3RoundTrip(router: Router, owner: String, root: URL) async throws {
        let ref = try SpaceRef(spaceDID: owner, spaceType: "blue.catbird.drive.library", skey: "v3-drive")
        try await router.create(ref, personal: true)
        let space = ref.uriString()

        /// A Mac has its own keys, its own record of what it has seen and its own files.
        func mac(_ name: String) throws -> (drive: DriveV3Storage, copy: DriveReplica) {
            let folder = root.appending(path: "v3 \(name)")
            let host = try DriveV3PacedHost(DriveV3PetrelHost(calls: PipeCalls(router: router), owner: owner, space: ref), policy: .stop)
            let vaults = InMemoryDriveVaultKeyStore()
            let store = DriveV3Store(space: space, host: host, vaultStore: vaults, marks: InMemoryDriveV3MarkStore())
            let drive = try DriveV3Storage(store: store, vaultStore: vaults, journal: DriveV3Journal(file: folder.appending(path: "uploads.json")),
                                           known: DriveV3StateFile(url: folder.appending(path: "state.json"), space: space))
            return (drive, DriveReplica(root: folder.appending(path: "Copy"), account: owner))
        }
        func check(_ passed: Bool, _ step: String) throws {
            guard passed else { throw Unmet(step: step) }
        }
        func report(_ step: String, _ requests: [DriveReceived]) {
            let counts = Dictionary(grouping: requests, by: \.method).mapValues(\.count).sorted { $0.key < $1.key }
            FileHandle.standardError.write(Data("Storage v3 · \(step) · \(counts.map { "\($0.value) \($0.key)" }.joined(separator: ", ")) · \(requests.reduce(0) { $0 + $1.bytes }) bytes sent\n".utf8))
        }

        // Create a drive on one Mac and import a folder.
        let (first, mine) = try mac("A"), code = try DriveSpaceCipher.generateRecoveryCode()
        _ = try await first.create(recoveryCode: code)
        let folder = root.appending(path: "Trip"), inner = folder.appending(path: "Photos")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let photo = noise(10 << 20, seed: 1)
        try photo.write(to: inner.appending(path: "Large.raw"))
        try Data("Pack a lamp".utf8).write(to: folder.appending(path: "Notes.txt"))
        try Data().write(to: folder.appending(path: "Empty"))
        _ = try await DriveFiles.importItems([folder], into: nil, catalog: first.load(), storage: first)

        // The second Mac needs the code, then has every file.
        let (second, theirs) = try mac("B")
        do {
            _ = try await second.load()
            throw Unmet(step: "A new Mac opened the drive without a code")
        } catch DriveError.vaultLocked {}
        try await second.unlock(with: code)
        let a = try await mine.sync(with: first, owner: owner, enable: true).catalog
        let b = try await theirs.sync(with: second, owner: owner, enable: true).catalog
        try check(a.items == b.items && a.items.count == 5, "Both Macs have the import")
        func item(_ name: String, _ catalog: DriveCatalog) throws -> DriveItem {
            guard let found = catalog.items.values.first(where: { $0.name == name }) else { throw Unmet(step: "Find \(name)") }
            return found
        }
        guard let raw = try item("Large.raw", b).current else { throw DriveError.missing }
        try check(try await DriveFiles.read(raw, from: theirs, maximum: photo.count) == photo, "The second Mac has the same bytes")

        // Both edit offline, then sync. Edits to one file on both would ask the person instead.
        let notes = try item("Notes.txt", a)
        _ = try await DriveFiles.text("Pack two lamps", named: notes.name, parent: notes.parent, catalog: a, storage: mine, replacing: notes.id)
        var renamed = b
        try renamed.rename(item("Empty", b).id, to: "Later.txt")
        try renamed.createFolder(named: "Maps", parent: notes.parent)
        _ = try await theirs.save(renamed, replacing: b)
        _ = try await mine.sync(with: first, owner: owner)
        let joined = try await theirs.sync(with: second, owner: owner).catalog
        let settled = try await mine.sync(with: first, owner: owner).catalog
        let packing = try item("Notes.txt", settled)
        _ = try item("Later.txt", settled)
        try check(settled.items == joined.items && settled.items.count == 6 && packing.versions.count == 2, "Offline edits merge")
        guard let text = packing.current else { throw DriveError.missing }
        try check(try await DriveFiles.read(text, from: theirs, maximum: 100) == Data("Pack two lamps".utf8), "Edited text arrives")

        // An unchanged drive takes one request.
        _ = try await first.load()
        _ = try await router.received()
        _ = try await first.load()
        var requests = try await router.received()
        report("unchanged", requests)
        try check(requests.count == 1, "One request for an unchanged drive")

        // A rename is one small batch.
        let before = try await first.load()
        var draft = before
        try draft.rename(packing.id, to: "List.txt")
        _ = try await router.received()
        _ = try await first.save(draft, replacing: before)
        requests = try await router.received()
        report("rename", requests)
        try check(requests.filter { $0.method == "space.applyWrites" }.count == 1 && !requests.contains { $0.method == "repo.uploadBlob" }
            && requests.reduce(0) { $0 + $1.bytes } < 10_000, "A rename is one batch under 10 KB")

        // 100 MiB takes 27 uploads, one batch and at most five other requests.
        let video = root.appending(path: "Video.mov"), size = 100 << 20
        try noise(size, seed: 2).write(to: video)
        let opened = try await first.load()
        _ = try await router.received()
        let imported = try await DriveFiles.importItems([video], into: nil, catalog: opened, storage: first).catalog
        requests = try await router.received()
        report("100 MiB", requests)
        let uploads = requests.filter { $0.method == "repo.uploadBlob" }.count
        let batches = requests.filter { $0.method == "space.applyWrites" }.count
        try check(uploads == 27 && batches == 1 && requests.count - uploads - batches <= 5, "100 MiB in 27 uploads, one batch and five others")

        // Delete it for good. Both Macs end with the same drive, and its records are gone.
        let movie = try item("Video.mov", imported).id
        draft = imported
        try draft.trash([movie])
        let trashed = try await first.save(draft, replacing: imported)
        draft = trashed
        try draft.deletePermanently([movie])
        _ = try await first.save(draft, replacing: trashed)
        let last = try await mine.sync(with: first, owner: owner).catalog, other = try await theirs.sync(with: second, owner: owner).catalog
        try check(last.items == other.items && last.items[movie] == nil && last.items.count == 6,
                  "Both Macs agree after a deletion")
        try check(try await first.latestRevision() == second.latestRevision(), "Both Macs are at the same revision")
        let host = try DriveV3PetrelHost(calls: PipeCalls(router: router), owner: owner, space: ref)
        let needed = Set(last.items.values.flatMap(\.versions).filter { $0.size > 0 }.map(\.id)).count
        try check(try await host.list(.content, values: false).count == needed, "Only the remaining versions have contents")
        try check(try await DriveFiles.read(raw, from: second, maximum: photo.count) == photo, "Remaining files still open")
    }

    /// Exercises `DriveV3TeamDriveBridge`, `DriveV3GroupHost`, and `TeamDriveStorage` against Swan.
    static func teamDriveV3RoundTrip(router: Router, owner: String, root: URL) async throws {
        // 1. Validate DriveV3TeamDriveBridge private policy & createSpace input builders.
        let policy = try DriveV3TeamDriveBridge.makePrivatePolicy()
        guard policy.publicRead == false else { throw Unmet(step: "Team drive policy must be private") }
        do {
            _ = try DriveV3TeamDriveBridge.makePrivatePolicy(roles: [])
            throw Unmet(step: "Empty team roles must fail closed")
        } catch DriveError.wrongPolicy {}

        let createInput = try DriveV3TeamDriveBridge.makeCreateSpaceInput(skey: "team-v3")
        let teamRef = try SpaceRef(spaceDID: owner, spaceType: DriveV3GroupHost.teamDriveSpaceType, skey: "team-v3")
        guard DriveV3TeamDriveBridge.matchesCreatedSpace(teamRef, groupDID: owner, request: createInput) else {
            throw Unmet(step: "Team drive space ref must match createSpace request")
        }

        // 2. DriveV3GroupHost rejects mismatched authority DID and non-group Space policies fail-closed.
        let mismatchedRef = try SpaceRef(
            spaceDID: "did:plc:someoneelse000000000000000",
            spaceType: DriveV3GroupHost.teamDriveSpaceType,
            skey: "team-v3"
        )
        do {
            _ = try DriveV3GroupHost(calls: PipeCalls(router: router), groupDID: owner, space: mismatchedRef)
            throw Unmet(step: "DriveV3GroupHost must reject mismatched groupDID")
        } catch DriveError.wrongPolicy {}

        try await router.create(teamRef, personal: true)
        let strictHost = try DriveV3GroupHost(calls: PipeCalls(router: router), groupDID: owner, space: teamRef)
        do {
            try await strictHost.checkPolicy()
            throw Unmet(step: "DriveV3GroupHost must reject non-group personalspace policy")
        } catch DriveError.wrongPolicy {}

        // 3. Round-trip Labyrinth-encrypted files through DriveV3TeamDriveBridge + DriveV3GroupHost + TeamDriveStorage
        //    over Swan's live Space record/blob endpoints.
        let groupCalls = TeamDrivePolicyCalls(base: PipeCalls(router: router), space: teamRef)
        let ownerVault = InMemoryDriveVaultKeyStore()
        let ownerStore = try DriveV3TeamDriveBridge.makeEncryptedStore(
            groupDID: owner,
            space: teamRef,
            calls: groupCalls,
            vaultStore: ownerVault,
            marks: InMemoryDriveV3MarkStore()
        )
        let teamFolder = root.appending(path: "team-v3")
        let ownerDrive = try TeamDriveStorage(
            spaceURI: teamRef.uriString(),
            groupDID: owner,
            store: ownerStore,
            vaultStore: ownerVault,
            journal: try DriveV3Journal(file: teamFolder.appending(path: "owner-uploads.json")),
            known: DriveV3StateFile(url: teamFolder.appending(path: "owner-state.json"), space: teamRef.uriString())
        )
        let recoveryCode = try DriveSpaceCipher.generateRecoveryCode()
        _ = try await ownerDrive.initializeVault(recoveryCode: recoveryCode)

        let payload = Data("Encrypted Team Drive payload over Swan".utf8)
        let draftURL = root.appending(path: "TeamSpec.txt")
        try payload.write(to: draftURL)
        let initial = try await ownerDrive.load()
        _ = try await DriveFiles.importItems([draftURL], into: nil, catalog: initial, storage: ownerDrive)

        let memberVault = InMemoryDriveVaultKeyStore()
        let memberDrive = try TeamDriveStorage(
            space: teamRef,
            groupDID: owner,
            calls: groupCalls,
            vaultStore: memberVault,
            marks: InMemoryDriveV3MarkStore(),
            journal: try DriveV3Journal(file: teamFolder.appending(path: "member-uploads.json")),
            known: DriveV3StateFile(url: teamFolder.appending(path: "member-state.json"), space: teamRef.uriString())
        )
        do {
            _ = try await memberDrive.load()
            throw Unmet(step: "Locked team drive must throw vaultLocked")
        } catch DriveError.vaultLocked {}

        try await memberDrive.unlock(with: recoveryCode)
        let loaded = try await memberDrive.load()
        guard let version = loaded.items.values.first(where: { $0.name == "TeamSpec.txt" })?.current,
              try await DriveFiles.read(version, from: memberDrive, maximum: payload.count) == payload else {
            throw Unmet(step: "Team drive member must decrypt uploaded file")
        }
    }

    /// Forwards all record, commit, oplog, and blob XRPC calls to Swan while presenting a valid private
    /// `org.atgrp.policy` from `getSpace` so `DriveV3GroupHost` and `TeamDriveStorage` run end-to-end.
    private struct TeamDrivePolicyCalls: DriveV3Calls {
        let base: PipeCalls
        let space: SpaceRef

        func getSpace(_ input: ComAtprotoSpaceGetSpace.Parameters) async throws -> ComAtprotoSpaceGetSpace.Output {
            guard input.space == space else { throw DriveError.wrongPolicy }
            let policy: ComAtprotoSpaceGetSpace.OutputPolicyUnion = .unexpected(
                ATProtocolUnknown(data: .object([
                    "$type": .string("org.atgrp.policy"),
                    "publicRead": .bool(false),
                    "unlisted": .bool(true),
                    "grants": .array([
                        .object(["role": .string("admin"), "read": .bool(true), "write": .bool(true)]),
                        .object(["role": .string("member"), "read": .bool(true), "write": .bool(true)]),
                    ]),
                ]))
            )
            return ComAtprotoSpaceGetSpace.Output(space: space, policy: policy)
        }

        func listRecords(_ input: ComAtprotoSpaceListRecords.Parameters) async throws -> ComAtprotoSpaceListRecords.Output {
            try await base.listRecords(input)
        }
        func getRecord(_ input: ComAtprotoSpaceGetRecord.Parameters) async throws -> ComAtprotoSpaceGetRecord.Output {
            try await base.getRecord(input)
        }
        func listRepoOps(_ input: ComAtprotoSpaceListRepoOps.Parameters) async throws -> ComAtprotoSpaceListRepoOps.Output {
            try await base.listRepoOps(input)
        }
        func getLatestCommit(
            _ input: ComAtprotoSpaceGetLatestCommit.Parameters
        ) async throws -> ComAtprotoSpaceGetLatestCommit.Output {
            try await base.getLatestCommit(input)
        }
        func applyWrites(_ input: ComAtprotoSpaceApplyWrites.Input) async throws {
            try await base.applyWrites(input)
        }
        func uploadBlob(_ bytes: Data) async throws -> ComAtprotoRepoUploadBlob.Output {
            try await base.uploadBlob(bytes)
        }
        func getBlob(_ input: ComAtprotoSpaceGetBlob.Parameters) async throws -> Data {
            try await base.getBlob(input)
        }
    }

    private struct Unmet: Error { let step: String }

    /// Bytes without repeats, so that no two blocks are the same.
    private static func noise(_ count: Int, seed: UInt64) -> Data {
        var value = seed &* 0x9E37_79B9_7F4A_7C15 | 1
        var words = [UInt64](repeating: 0, count: (count + 7) / 8)
        for index in words.indices {
            value ^= value << 13
            value ^= value >> 7
            value ^= value << 17
            words[index] = value
        }
        return words.withUnsafeBytes { Data($0.prefix(count)) }
    }

    private static func find(_ name: String, _ state: DriveV3State) -> DriveV3Item? {
        for case .item(let item) in state.entries.values where item.name == name { return item }
        return nil
    }
}
