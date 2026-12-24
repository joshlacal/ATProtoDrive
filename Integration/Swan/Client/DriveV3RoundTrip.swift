import Foundation
import Petrel

extension ResponseFailure: DriveV3ServerError {
    var name: String { reason }
    var statusCode: Int { status }
}

/// Sends the app's request types through the pipe. The app's own host needs a signed-in account.
private struct SwanHost: DriveV3Host {
    let router: Router
    let space: SpaceRef
    let repo: DID

    private func get<T: Decodable>(_ method: String, _ query: [URLQueryItem], as type: T.Type) async throws -> T {
        try await JSONDecoder().decode(type, from: router.request(method, query))
    }

    func checkPolicy() async throws {
        let query = ComAtprotoSpaceGetSpace.Parameters(space: space).asQueryItems()
        let found = try await get("space.getSpace", query, as: ComAtprotoSpaceGetSpace.Output.self)
        guard found.space == space, case .comAtprotoPersonalspacePolicy = found.policy else { throw DriveError.wrongPolicy }
    }

    func list(_ kind: DriveV3Kind, values: Bool) async throws -> [DriveV3Listed] {
        var found: [DriveV3Listed] = [], cursor: String?
        repeat {
            do {
                let query = try ComAtprotoSpaceListRecords.Parameters(
                    space: space, repo: repo, collection: NSID(nsidString: kind.collection), limit: 1000,
                    cursor: cursor, excludeValues: !values
                ).asQueryItems()
                let page = try await get("space.listRecords", query, as: ComAtprotoSpaceListRecords.Output.self)
                found += page.records.map { .init(key: $0.rkey.description, record: values ? $0.value : nil) }
                cursor = page.cursor
            } catch let error as ResponseFailure where error.reason == "RepoNotFound" && cursor == nil {
                return []
            }
        } while cursor != nil
        return found
    }

    func read(_ kind: DriveV3Kind, key: String) async throws -> ATProtocolUnknown? {
        do {
            let query = try ComAtprotoSpaceGetRecord.Parameters(
                space: space, repo: repo, collection: NSID(nsidString: kind.collection), rkey: RecordKey(keyString: key)
            ).asQueryItems()
            return try await get("space.getRecord", query, as: ComAtprotoSpaceGetRecord.Output.self).value
        } catch let error as ResponseFailure where ["RecordNotFound", "RepoNotFound"].contains(error.reason) {
            return nil
        }
    }

    func changes(since rev: String) async throws -> Set<String>? {
        var keys: Set<String> = [], cursor: String?
        repeat {
            let query = try ComAtprotoSpaceListRepoOps.Parameters(
                space: space, repo: repo, since: TID(tidString: rev), limit: 1000, cursor: cursor, excludeValues: true
            ).asQueryItems()
            let page = try await get("space.listRepoOps", query, as: ComAtprotoSpaceListRepoOps.Output.self)
            for entry in page.ops where entry.collection.description == DriveV3Kind.item.collection {
                keys.insert(entry.rkey.description)
            }
            cursor = page.cursor
        } while cursor != nil
        return keys
    }

    func latestRev() async throws -> String? {
        do {
            let query = ComAtprotoSpaceGetLatestCommit.Parameters(space: space, repo: repo).asQueryItems()
            return try await get("space.getLatestCommit", query, as: ComAtprotoSpaceGetLatestCommit.Output.self)
                .commit.rev.description
        } catch let error as ResponseFailure where error.reason == "RepoNotFound" {
            return nil
        }
    }

    func apply(_ writes: [DriveV3Write]) async throws {
        let input = try DriveV3Wire.input(writes, space: space, repo: repo)
        _ = try await router.request("space.applyWrites", body: JSONEncoder().encode(input))
    }

    func upload(_ bytes: Data) async throws -> Blob {
        let data = try await router.request("repo.uploadBlob", body: bytes, contentType: "application/octet-stream")
        let blob = try JSONDecoder().decode(ComAtprotoRepoUploadBlob.Output.self, from: data).blob
        guard blob.ref?.cid == CID.fromBlob(bytes) else { throw DriveError.invalidBlock }
        return blob
    }

    func download(_ cid: String) async throws -> Data {
        let query = try ComAtprotoSpaceGetBlob.Parameters(
            space: space, repo: repo, cid: CIDString(cidString: cid)
        ).asQueryItems()
        let bytes = try await router.request("space.getBlob", query)
        guard CID.fromBlob(bytes).string == cid else { throw DriveError.invalidBlock }
        return bytes
    }
}

extension DriveRoundTrip {
    static func storageV3RoundTrip(router: Router, owner: String, root: URL) async throws {
        let ref = try SpaceRef(spaceDID: owner, spaceType: "blue.catbird.drive.library", skey: "v3")
        try await router.create(ref, personal: true)
        let host = try SwanHost(router: router, space: ref, repo: DID(didString: owner))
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
                version: UUID(), date: date, size: Int64(bytes.count), reusing: [], journal: journal, on: state,
                progress: { _, _ in },
                block: { bytes.subdata(in: $0 * DriveFormat.blockSize..<min(bytes.count, ($0 + 1) * DriveFormat.blockSize)) }
            ) { prepared in
                .init(put: [item(name, in: inner.id, prepared.version)], remove: [], contents: prepared.contents, dropContents: [])
            }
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
                let raw = try String(decoding: JSONEncoder().encode(value), as: UTF8.self)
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

    private static func find(_ name: String, _ state: DriveV3State) -> DriveV3Item? {
        for case .item(let item) in state.entries.values where item.name == name { return item }
        return nil
    }
}
