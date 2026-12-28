import Foundation
import Testing
@testable import ATProtoDrive
@testable import DriveCore

struct DriveReplicaV3Tests {
    private let owner = "did:plc:alice"
    private let host = DriveV3FakeHost()
    private let files: DriveTestDirectory
    private let code: String

    init() throws {
        files = try DriveTestDirectory()
        code = try DriveSpaceCipher.generateRecoveryCode()
    }

    /// The server's drive as seen by a Mac with no copy of its own.
    private func desk() throws -> DriveV3Storage { try DriveV3Desk(host, in: files.root, code: code).storage() }

    private func created() async throws -> (DriveV3Storage, DriveCatalog) {
        let storage = try DriveV3Desk(host, in: files.root).storage()
        return try await (storage, storage.create(recoveryCode: code))
    }

    private func replica(_ name: String = "Offline") -> DriveReplica {
        DriveReplica(root: files.root.appending(path: name), account: owner)
    }

    private func folder(_ name: String = "Offline") -> URL {
        files.root.appending(path: name).appending(path: DriveFormat.digest(Data(owner.utf8)))
    }

    private func text(
        _ text: String, _ name: String, in storage: any DriveStorage, _ catalog: DriveCatalog, replacing id: UUID? = nil
    ) async throws -> (catalog: DriveCatalog, id: UUID) {
        let change = try await DriveFiles.text(text, named: name, parent: nil, catalog: catalog, storage: storage, replacing: id)
        return try (change.catalog, #require(change.selection.first))
    }

    private func contents(_ id: UUID, _ storage: any DriveStorage) async throws -> [String] {
        let item = try #require(try await storage.load().items[id])
        var found: [String] = []
        for version in item.versions {
            found.append(String(decoding: try await DriveFiles.read(version, from: storage, maximum: 1 << 20), as: UTF8.self))
        }
        return found
    }

    @Test func offlineEditsReachTheServer() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let a = try await text("a", "A.txt", in: remote, empty)
        let b = try await text("b1", "B.txt", in: remote, a.catalog)
        let c = try await text("c", "C.txt", in: remote, b.catalog)
        let first = replica()
        var draft = try await first.sync(with: remote, owner: owner, enable: true).catalog
        #expect(draft.items == c.catalog.items)

        await host.clearRequests()
        var before = draft
        try draft.rename(a.id, to: "Renamed.txt")
        try draft.trash([c.id])
        try draft.deletePermanently([c.id])
        draft = try await first.save(draft, replacing: before)
        let d = try await text("d", "D.txt", in: first, draft)
        draft = try await text("b2", "B.txt", in: first, d.catalog, replacing: b.id).catalog
        before = draft
        let old = try #require(draft.items[b.id]?.versions.first)
        try draft.restoreVersion(old.id, of: b.id)
        draft = try await first.save(draft, replacing: before)
        // Everything opens before it is sent.
        #expect(try await contents(b.id, first) == ["b1", "b2", "b1"])
        #expect(try await contents(d.id, first) == ["d"])
        #expect(await host.requests.isEmpty)

        let relaunched = replica()
        let snapshot = try #require(try await relaunched.snapshot())
        #expect(snapshot.status.pending && snapshot.catalog == draft)
        let synced = try await relaunched.sync(with: desk(), owner: owner)
        #expect(!synced.status.pending && synced.dropped.isEmpty)
        #expect(synced.catalog.items == draft.items)

        let other = try desk()
        let seen = try await other.load()
        #expect(seen.items == draft.items)
        #expect(seen.items[a.id]?.name == "Renamed.txt" && seen.items[c.id] == nil)
        #expect(try await contents(b.id, other) == ["b1", "b2", "b1"])
        #expect(try await contents(d.id, other) == ["d"])
        // Still without the server.
        await host.clearRequests()
        #expect(try await contents(b.id, relaunched) == ["b1", "b2", "b1"])
        #expect(await host.requests.isEmpty)
    }

    @Test func restoringAnUnsyncedVersionOnDemandSurvivesSync() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let file = try await text("first", "Note.txt", in: remote, empty)
        _ = try await text("second", "Note.txt", in: remote, file.catalog, replacing: file.id)
        let mac = replica()
        var draft = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        let original = try #require(draft.items[file.id]?.versions.first)
        #expect(await !mac.contains(original))
        await host.clearRequests()

        // Restore the first version, undo it, then pick the first restore from history, all offline.
        for index in [0, 1, 2, 3, 4] {
            let before = draft
            let source = try #require(draft.items[file.id]?.versions.dropFirst(index).first)
            try draft.restoreVersion(source.id, of: file.id)
            draft = try await mac.save(draft, replacing: before)
        }
        let newest = try #require(draft.items[file.id]?.current)
        #expect(newest.copyOf == original.id)
        #expect(await host.requests.isEmpty)

        let synced = try await replica().sync(with: desk(), owner: owner, downloadAllBlocks: false)
        #expect(synced.dropped.isEmpty)
        #expect(synced.catalog.items[file.id]?.current?.id == newest.id)
        #expect(try await contents(file.id, desk()) == ["first", "second", "first", "second", "first", "second", "first"])
    }

    @Test func savingSeveralPendingCopiesChecksTheirSourceBeforeRequiringBlocks() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let file = try await text("first", "Note.txt", in: remote, empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        let original = try #require(start.items[file.id]?.current)
        let first = DriveVersion(size: original.size, blocks: nil, copyOf: original.id)
        let second = DriveVersion(size: original.size, blocks: nil, copyOf: first.id)
        var draft = start
        try draft.addVersion(first, to: file.id)
        try draft.addVersion(second, to: file.id)
        let cycle = draft.mapVersions { version in
            version.id == first.id ? DriveVersion(id: first.id, size: first.size, blocks: nil, copyOf: second.id) : version
        }
        await #expect(throws: DriveError.invalidData) { try await mac.save(cycle, replacing: start) }
        #expect(try await mac.load() == start)
        let result = try await mac.save(draft, replacing: start)
        #expect(result.items[file.id]?.current?.copyOf == original.id)
    }

    @Test func legacyPendingCopiesSurviveSyncButCyclesDoNotReplaceTheSnapshot() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let file = try await text("first", "Note.txt", in: remote, empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        let original = try #require(start.items[file.id]?.current)
        var draft = start
        for _ in 0..<3 {
            let last = try #require(draft.items[file.id]?.current)
            try draft.addVersion(DriveVersion(size: last.size, blocks: nil, copyOf: last.id), to: file.id)
        }
        // Recreate a previously saved replica without running the current client's save checks.
        let url = folder().appending(path: "state.json")
        var state = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func writeEdits(_ catalog: DriveCatalog) throws {
            state["edits"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(catalog))
            try JSONSerialization.data(withJSONObject: state).write(to: url, options: .atomic)
        }
        let latest = try #require(draft.items[file.id]?.current)
        try writeEdits(draft.mapVersions { version in
            version.id == original.id
                ? DriveVersion(id: original.id, date: original.date, size: original.size, blocks: nil, copyOf: latest.id)
                : version
        })
        let damaged = try Data(contentsOf: url)
        await #expect(throws: DriveError.invalidData) { try await mac.sync(with: remote, owner: owner) }
        #expect(try Data(contentsOf: url) == damaged)

        try writeEdits(draft)
        #expect(try await replica().load().items[file.id]?.current?.copyOf == original.id)
        let synced = try await replica().sync(with: desk(), owner: owner, downloadAllBlocks: false)
        #expect(synced.dropped.isEmpty)
        #expect(synced.catalog.items[file.id]?.current?.id == latest.id)
        #expect(try await contents(file.id, desk()) == Array(repeating: "first", count: 4))
    }

    @Test func cachedRestoreReturnsAfterDeletionOnAnotherMac() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let file = try await text("first", "Note.txt", in: remote, empty)
        _ = try await text("second", "Note.txt", in: remote, file.catalog, replacing: file.id)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        let original = try #require(start.items[file.id]?.versions.first)
        var draft = start
        try draft.restoreVersion(original.id, of: file.id)
        let restored = try #require(draft.items[file.id]?.current)
        // Only the original version has a list. The restore reuses it until the next sync.
        try await mac.commit(draft.nextRevision(), replacing: start.revision, waitForLock: nil)
        #expect(await mac.contains(restored))
        #expect(!FileManager.default.fileExists(atPath: folder().appending(path: "Lists/\(restored.id).json").path))
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [file.id])
        let synced = try await replica().sync(with: desk(), owner: owner)
        let returned = try #require(synced.catalog.items.values.first)
        #expect(returned.id != file.id)
        #expect(synced.dropped.isEmpty)
        #expect(try await contents(returned.id, desk()) == ["first", "second", "first"])
    }

    @Test func aLostAnswerIsNotAConflict() async throws {
        defer { files.cleanUp() }
        let (remote, _) = try await created()
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        var urls: [URL] = []
        for number in 0..<250 {
            let url = try files.file("Many \(number).txt", bytes: Data("file \(number)".utf8))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: 1_798_000_000.123_456 + Double(number))], ofItemAtPath: url.path
            )
            urls.append(url)
        }
        _ = try await DriveFiles.importItems(urls, into: nil, catalog: start, storage: mac)
        let applies = DriveV3Count()
        await host.beforeEachApply { if await applies.next() == 2 { throw URLError(.networkConnectionLost) } }
        await #expect(throws: URLError.self) { try await mac.sync(with: remote, owner: owner) }
        await host.beforeEachApply(nil)
        let landed = await host.stored(.item).count
        #expect(landed > 0 && landed < 250)
        #expect(try await mac.snapshot()?.status.pending == true)

        let synced = try await replica().sync(with: desk(), owner: owner)
        #expect(synced.catalog.items.count == 250)
        #expect(await host.stored(.item).count == 250)
        #expect(await host.stored(.content).count == 250)
    }

    @Test func aDeletionOnAnotherMacArrives() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        _ = try await mac.sync(with: remote, owner: owner, enable: true)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [one.id])
        let synced = try await mac.sync(with: remote, owner: owner)
        #expect(synced.catalog.items.isEmpty)
        #expect(synced.dropped.isEmpty)
    }

    @Test func aDroppedEditIsNamed() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        var draft = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        let before = draft
        try draft.rename(one.id, to: "Mine.txt")
        _ = try await mac.save(draft, replacing: before)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [one.id])
        let synced = try await mac.sync(with: remote, owner: owner)
        #expect(synced.catalog.items.isEmpty)
        #expect(synced.dropped == ["Mine.txt"])
        // Finder's helper may sync again before anyone has read it.
        #expect(try await mac.sync(with: remote, owner: owner).dropped == ["Mine.txt"])
        #expect(try await replica().snapshot()?.dropped == ["Mine.txt"])
        try await mac.acknowledgeDropped()
        #expect(try await mac.sync(with: remote, owner: owner).dropped.isEmpty)
    }

    @Test func aFileEditedHereReturnsOnce() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        let edited = try await text("two", "One.txt", in: mac, start, replacing: one.id)
        _ = try await text("other", "Other.txt", in: mac, edited.catalog)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [one.id])
        // The files land, but this Mac never hears of it and stops.
        await host.loseEveryResponse(true)
        let host = host
        await host.beforeNextApply { await host.hide(.head) }
        await #expect(throws: (any Error).self) { try await mac.sync(with: remote, owner: owner) }
        await host.loseEveryResponse(false)
        await host.show(.head)
        #expect(await host.stored(.item).count == 2)
        let synced = try await replica().sync(with: desk(), owner: owner)
        #expect(synced.catalog.items.values.map(\.name).sorted() == ["One.txt", "Other.txt"])
        let returned = try #require(synced.catalog.items.values.first { $0.name == "One.txt" })
        #expect(try await contents(returned.id, desk()) == ["one", "two"])
        await host.clearRequests()
        #expect(try await contents(returned.id, mac) == ["one", "two"])
        #expect(await host.requests.isEmpty)
    }

    /// Saves everything on the server, but the answers get lost and the sync stops.
    private func interrupted(_ mac: DriveReplica, _ remote: DriveV3Storage) async throws {
        let host = host
        await host.loseEveryResponse(true)
        await host.beforeNextApply { await host.hide(.head) }
        await #expect(throws: (any Error).self) { try await mac.sync(with: remote, owner: owner) }
        await host.loseEveryResponse(false)
        await host.show(.head)
    }

    @Test func savingAgainAfterAnInterruptionIsNoConflict() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        var draft = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        draft = try await text("two", "One.txt", in: mac, draft, replacing: one.id).catalog
        let new = try await text("new", "New.txt", in: mac, draft)
        try await interrupted(mac, remote)
        draft = try await text("three", "One.txt", in: mac, mac.load(), replacing: one.id).catalog
        _ = try await text("newer", "New.txt", in: mac, draft, replacing: new.id)
        _ = try await mac.sync(with: desk(), owner: owner)
        #expect(try await contents(one.id, desk()) == ["one", "two", "three"])
        #expect(try await contents(new.id, desk()) == ["new", "newer"])
    }

    @Test func aFileWhoseFolderIsGoneSurvivesAnInterruption() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        var draft = empty
        let folder = try draft.createFolder(named: "Folder", parent: nil)
        _ = try await remote.save(draft, replacing: empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        let inside = try await DriveFiles.text("in", named: "Inside.txt", parent: folder, catalog: start, storage: mac)
        let id = try #require(inside.selection.first)
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [folder])
        try await interrupted(mac, remote)
        let synced = try await mac.sync(with: desk(), owner: owner).catalog
        #expect(Array(synced.items.keys) == [id] && synced.items[id]?.parent == nil)
    }

    @Test func swappedNamesSurviveAnInterruption() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let a = try await text("a", "A.txt", in: remote, empty)
        let b = try await text("b", "B.txt", in: remote, a.catalog)
        // Each way round, because the lower ID keeps a name that both have.
        for (first, second) in [(a.id, b.id), (b.id, a.id)] {
            let mac = replica(UUID().uuidString)
            let start = try await mac.sync(with: desk(), owner: owner, enable: true).catalog
            let one = try #require(start.items[first]?.name), two = try #require(start.items[second]?.name)
            var draft = start
            try draft.rename(first, to: "Aside.txt")
            try draft.rename(second, to: one)
            try draft.rename(first, to: two)
            draft = try await mac.save(draft, replacing: start)
            // The second file also has new contents, so it is sent later than the first one's name.
            _ = try await text("more", one, in: mac, draft, replacing: second)
            let applies = DriveV3Count()
            await host.beforeEachApply { if await applies.next() == 2 { throw URLError(.networkConnectionLost) } }
            await #expect(throws: URLError.self) { try await mac.sync(with: desk(), owner: owner) }
            await host.beforeEachApply(nil)
            let synced = try await mac.sync(with: desk(), owner: owner).catalog
            #expect(synced.items[first]?.name == two && synced.items[second]?.name == one)
        }
    }

    // MARK: Contents that are gone

    @Test func keepingBothSkipsWhatNobodyHas() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let gone = try await text("gone", "Gone.txt", in: remote, empty)
        let both = try await text("both", "Both.txt", in: remote, gone.catalog)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        var here = start, there = both.catalog
        try here.rename(both.id, to: "Here.txt")
        _ = try await mac.save(here, replacing: start)
        try there.rename(both.id, to: "There.txt")
        try there.trash([gone.id])
        try there.deletePermanently([gone.id])
        there = try await remote.save(there, replacing: both.catalog)
        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: remote, owner: owner) }
        let resolved = try await mac.preserveAndRefresh(with: remote, owner: owner, library: files.disk)
        #expect(resolved.catalog.items == there.items && resolved.dropped == ["Gone.txt"])
        #expect(try await files.disk.load().items.values.map(\.name).sorted() == ["Here.txt", "Offline copy"])
    }

    @Test func aDuplicateWhoseOriginalIsGoneIsNamed() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        var draft = start
        _ = try draft.append(start.projection(of: [one.id]), into: nil)
        _ = try await mac.save(draft, replacing: start)
        let mine = try await text("mine", "Mine.txt", in: mac, mac.load())
        try await DriveV3Author(host, code: code).put([DriveV3Item](), remove: [one.id])
        let synced = try await mac.sync(with: remote, owner: owner)
        #expect(Array(synced.catalog.items.keys) == [mine.id])
        #expect(synced.dropped == ["One (2).txt"])
    }

    // MARK: Limits

    @Test func aLimitLeavesTheOfflineCopyUsable() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        _ = try await text("one", "One.txt", in: remote, empty)
        let mac = replica(), clock = DriveV3TestClock(), side = try DriveV3Desk(host, in: files.root, code: code)
        let paced = DriveV3PacedHost(host, policy: .wait { _ in }, clock: clock, now: { clock.date })
        let drive = try DriveV3Storage(store: side.mac.store(paced), vaultStore: side.mac.vaults,
                                   journal: DriveV3Journal(file: side.journalFile), known: nil)
        // Nothing needs the copy before it exists, so the first download may wait.
        await host.limit("rev", headers: ["retry-after": "3600"])
        let start = try await mac.sync(with: drive, owner: owner, enable: true).catalog
        #expect(clock.sleeps == 1)
        _ = try await text("mine", "Mine.txt", in: mac, start)
        await host.limit("apply", headers: ["retry-after": "3600"])
        await #expect(throws: DriveError.paused(until: clock.date + 3600)) { try await mac.sync(with: drive, owner: owner) }
        #expect(clock.sleeps == 1)
        _ = try await text("more", "More.txt", in: mac, mac.load())
        try await clock.sleep(for: .seconds(3601))
        #expect(try await mac.sync(with: drive, owner: owner).catalog.items.count == 3)
    }

    @Test(arguments: [2, 3]) func aRaceIsRetried(times: Int) async throws {
        defer { files.cleanUp() }
        let (remote, _) = try await created()
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        let edited = try await text("mine", "Mine.txt", in: mac, start)
        let author = try await DriveV3Author(host, code: code), applies = DriveV3Count()
        await host.beforeEachApply {
            let count = await applies.next()
            if count <= times { try await author.put([DriveV3Author.folder("Theirs \(count)")]) }
        }
        if times < 3 {
            let synced = try await mac.sync(with: remote, owner: owner)
            #expect(synced.catalog.items.count == times + 1)
        } else {
            await #expect(throws: DriveError.conflict) { try await mac.sync(with: remote, owner: owner) }
            let kept = try await mac.snapshot()
            #expect(kept?.status.pending == true)
            #expect(kept?.catalog.items[edited.id] == edited.catalog.items[edited.id])
            // Merged with what had arrived until then, so the next sync starts from there.
            #expect((1...3).contains(kept?.catalog.items.count ?? 0))
        }
    }

    @Test func aFullCopyOpensWithoutAServer() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        var large = Data(count: 5_000_000)
        for index in stride(from: 0, to: large.count, by: 1000) { large[index] = UInt8(truncatingIfNeeded: index / 1000) }
        let url = try files.file("Large.bin", bytes: large)
        let big = try await DriveFiles.importItems([url], into: nil, catalog: empty, storage: remote)
        let one = try await text("one", "Note.txt", in: remote, big.catalog)
        let two = try await text("two", "Note.txt", in: remote, one.catalog, replacing: one.id)

        let mac = replica()
        await host.limit("download", after: 1)
        await #expect(throws: (any Error).self) { try await mac.sync(with: desk(), owner: owner, enable: true) }
        #expect(try await mac.snapshot() == nil)
        let lists = (try? FileManager.default.contentsOfDirectory(at: folder().appending(path: "Lists"), includingPropertiesForKeys: nil)) ?? []
        for list in lists {
            for key in try JSONDecoder().decode([String].self, from: Data(contentsOf: list)) {
                #expect(await mac.localDisk().holds(key))
            }
        }

        let synced = try await mac.sync(with: desk(), owner: owner, enable: true)
        #expect(synced.catalog.items == two.catalog.items)
        await host.clearRequests()
        let offline = replica()
        #expect(try await contents(one.id, offline) == ["one", "two"])
        let version = try #require(synced.catalog.items.values.first { $0.name == "Large.bin" }?.current)
        #expect(try await DriveFiles.read(version, from: offline, maximum: large.count) == large)
        #expect(await offline.contains(version))
        #expect(await host.requests.isEmpty)
    }

    @Test func onDemandCopiesKnowWhatTheyHold() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true, downloadAllBlocks: false).catalog
        let version = try #require(start.items[one.id]?.current)
        #expect(await !mac.contains(version))
        await #expect(throws: DriveError.offline) { try await mac.blocks(of: version) }
        let blocks = try await remote.blocks(of: version)
        await #expect(throws: DriveError.invalidBlock) { try await mac.remember(blocks, of: version) }
        try await mac.cacheBlock(Data("one".utf8), key: blocks[0])
        try await mac.remember(blocks, of: version)
        #expect(await mac.contains(version))
        #expect(try await contents(one.id, mac) == ["one"])
    }

    @Test func anotherDrivesCopyIsNotMerged() async throws {
        defer { files.cleanUp() }
        let old = DriveTestSpace().drive()
        _ = try await text("old", "Old.txt", in: old, DriveCatalog())
        let mac = replica()
        let start = try await mac.sync(with: old, owner: owner, enable: true).catalog
        _ = try await text("mine", "Mine.txt", in: mac, start)

        let (remote, empty) = try await created()
        let new = try await text("new", "New.txt", in: remote, empty)
        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: remote, owner: owner) }
        #expect(try await mac.load().items.count == 2)
        let resolved = try await mac.preserveAndRefresh(with: remote, owner: owner, library: files.disk)
        #expect(resolved.catalog.items == new.catalog.items)
        #expect(try await files.disk.load().items.values.map(\.name).sorted() == ["Mine.txt", "Offline copy", "Old.txt"])
        #expect(try await contents(new.id, mac) == ["new"])

        // Older apps must not open it.
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: folder().appending(path: "state.json"))) as? [String: Any]
        #expect(raw?["schema"] as? Int == 2)
        await #expect(throws: DriveError.offlineConflict) { try await mac.sync(with: old, owner: owner) }
    }

    @Test func damagedFilesAreRepaired() async throws {
        defer { files.cleanUp() }
        let (remote, empty) = try await created()
        let one = try await text("one", "One.txt", in: remote, empty)
        let two = try await text("two", "Two.txt", in: remote, one.catalog)
        let mac = replica()
        let start = try await mac.sync(with: remote, owner: owner, enable: true).catalog
        let mine = try await text("mine", "Mine.txt", in: mac, start)
        #expect(try await mac.verifyOfflineFiles(with: remote, owner: owner) == 0)
        let version = try #require(two.catalog.items[one.id]?.current), other = try #require(two.catalog.items[two.id]?.current)
        let blocks = try await mac.blocks(of: version)
        try Data("bad".utf8).write(to: folder().appending(path: "Objects/\(blocks[0])"))
        try Data("bad".utf8).write(to: folder().appending(path: "Lists/\(other.id.uuidString).json"))
        #expect(try await mac.verifyOfflineFiles(with: remote, owner: owner) == 2)
        #expect(try await contents(one.id, mac) == ["one"])
        #expect(try await contents(two.id, mac) == ["two"])
        // Only this Mac has this one.
        let own = try await mac.blocks(of: #require(mine.catalog.items[mine.id]?.current))
        try Data("bad".utf8).write(to: folder().appending(path: "Objects/\(own[0])"))
        await #expect(throws: DriveError.invalidBlock) { try await mac.verifyOfflineFiles(with: remote, owner: owner) }
        #expect(try await mac.snapshot()?.status.pending == true)
    }
}
