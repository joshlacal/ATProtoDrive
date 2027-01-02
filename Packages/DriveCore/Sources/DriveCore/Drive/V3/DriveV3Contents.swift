import CryptoKit
import Foundation
import Petrel

/// Everything a commit needs to refer to a new version.
public struct DriveV3Prepared: Sendable {
    public let version: DriveV3Version
    public let contents: [DriveV3Sealed]
    /// Parts from an earlier attempt were used. The server may have discarded them.
    public let resumed: Bool
    /// The key of every part, as the journal knows them.
    public var parts: Set<Data> = []

    public init(
        version: DriveV3Version,
        contents: [DriveV3Sealed],
        resumed: Bool,
        parts: Set<Data> = []
    ) {
        self.version = version
        self.contents = contents
        self.resumed = resumed
        self.parts = parts
    }
}

/// Contents to save. `block` is asked for each part of the file in no particular order.
public struct DriveV3NewVersion: Sendable {
    public let version: UUID
    public let date: Date
    public let size: Int64
    /// 32 bytes per block if the caller has them. Otherwise the file is read once more to work them out.
    public var hashes: Data?
    public var reusing: [DriveV3Content] = []
    public let block: @Sendable (Int) async throws -> Data

    public init(
        version: UUID,
        date: Date,
        size: Int64,
        hashes: Data? = nil,
        reusing: [DriveV3Content] = [],
        block: @escaping @Sendable (Int) async throws -> Data
    ) {
        self.version = version
        self.date = date
        self.size = size
        self.hashes = hashes
        self.reusing = reusing
        self.block = block
    }
}

/// Blocks that share one blob, either already on the server or still to upload.
private struct DriveV3Segment: Sendable {
    let start: Int
    let blocks: Int
    var part: DriveV3Content.Part?
}

private struct DriveV3Layout {
    /// Keeps a content record inside one batch even when a server only accepts small blobs.
    static let maximumParts = 1_093

    let hashes: Data
    private var known: [Data: [(hashes: Data, part: DriveV3Content.Part)]] = [:]

    init(hashes: Data) { self.hashes = hashes }

    func hashes(_ start: Int, _ blocks: Int) -> Data {
        hashes.subdata(in: start * 32..<(start + blocks) * 32)
    }

    mutating func offer(_ part: DriveV3Content.Part, hashes: Data) {
        guard hashes.count == part.blocks * 32, part.blocks > 0 else { return }
        known[Data(hashes.prefix(32)), default: []].append((hashes, part))
    }

    /// One list of segments per content record.
    func records(partBlocks: Int) -> [[DriveV3Segment]] {
        let count = hashes.count / 32
        var records: [[DriveV3Segment]] = [], current: [DriveV3Segment] = [], used = 0, start = 0
        while start < count {
            if used == DriveV3Content.maximumBlocks || current.count == Self.maximumParts {
                records.append(current)
                (current, used) = ([], 0)
            }
            let room = min(count - start, DriveV3Content.maximumBlocks - used)
            let match = known[hashes(start, 1)]?.filter {
                $0.part.blocks <= room && $0.hashes == hashes(start, $0.part.blocks)
            }.max { $0.part.blocks < $1.part.blocks }?.part
            let blocks = match?.blocks ?? min(partBlocks, room)
            current.append(.init(start: start, blocks: blocks, part: match))
            start += blocks
            used += blocks
        }
        if !current.isEmpty { records.append(current) }
        return records
    }
}

extension DriveV3Store {
    private static let uploadsAtOnce = 4
    private static let partSizes = [10, 5, 2, 1]

    // MARK: Uploading

    /// Uploads whatever the server doesn't have. Every block of a larger file is read to upload it or to confirm
    /// that a reused part still matches, and before that to hash the whole file unless `hashes` is given. A file
    /// that changes meanwhile is refused. `landed` is this version as the drive already stores it, if it does.
    public func prepare(
        version: UUID, date: Date, size: Int64, reusing earlier: [DriveV3Content], journal: DriveV3Journal,
        landed: DriveV3Version? = nil, hashes given: Data? = nil, progress: @escaping DriveProgress,
        block: @escaping @Sendable (Int) async throws -> Data
    ) async throws -> DriveV3Prepared {
        let keys = try await keys()
        let count = try blockCount(size)
        if let landed, landed.size != size { throw DriveError.fileChanged }
        guard count > 0 else {
            return DriveV3Prepared(version: .init(id: version, date: date, size: 0, content: []), contents: [], resumed: false)
        }

        if let given, given.count != count * 32 { throw DriveError.invalidBlock }
        var hashes = Data(capacity: count * 32), only = Data()
        if let given, count > 1 {
            hashes = given
        } else {
            // A small file goes into its record, so it is read here in any case.
            for index in 0..<count {
                try Task.checkCancellation()
                let bytes = try await block(index)
                guard bytes.count == blockLength(index, size) else { throw DriveError.fileChanged }
                hashes += SHA256.hash(data: bytes)
                if count == 1 { only = bytes }
            }
        }
        if let given, hashes != given { throw DriveError.fileChanged }
        if let landed {
            guard try await content(of: landed).reduce(into: Data(), { $0 += $1.hashes }) == hashes else {
                throw DriveError.fileChanged
            }
            progress(size, size)
            return DriveV3Prepared(version: landed, contents: [], resumed: false)
        }
        if count == 1 {
            progress(size, size)
            let content = DriveV3Content(version: version, hashes: hashes, body: .inline(only))
            return try seal([content], version: version, date: date, size: size, resumed: false, keys)
        }

        try await verifyPolicy()
        var recentUploads = await journal.recent(keys: keys)
        let resumable = Set(recentUploads.map(\.key))
        // Other saves may change the shared size meanwhile.
        var blocksPerPart = partBlocks, confirmed = IndexSet()
        while true {
            var layout = DriveV3Layout(hashes: hashes)
            for content in earlier {
                guard case .parts(let parts) = content.body else { continue }
                var start = 0
                for part in parts {
                    layout.offer(part, hashes: content.hashes.subdata(in: start * 32..<(start + part.blocks) * 32))
                    start += part.blocks
                }
            }
            for upload in recentUploads {
                layout.offer(.init(key: upload.key, blocks: upload.hashes.count / 32, blob: upload.blob), hashes: upload.hashes)
            }
            var records = layout.records(partBlocks: blocksPerPart)
            var uploadedAny = false
            do {
                try await confirm(records, layout, &confirmed, block: block)
                try await fill(
                    &records, layout, version: version, size: size, keys: keys, journal: journal,
                    progress: progress, uploadedAny: &uploadedAny, block: block
                )
            } catch DriveError.tooLarge {
                guard let smaller = Self.partSizes.first(where: { $0 < blocksPerPart }) else { throw DriveError.tooLarge }
                blocksPerPart = smaller
                if uploadedAny {
                    recentUploads = await journal.recent(keys: keys)
                }
                continue
            }
            partBlocks = min(partBlocks, blocksPerPart)
            let contents = try records.map { segments in
                guard let first = segments.first, let last = segments.last else { throw DriveError.invalidData }
                return DriveV3Content(
                    version: version, hashes: layout.hashes(first.start, last.start + last.blocks - first.start),
                    body: .parts(segments.compactMap(\.part))
                )
            }
            let used = Set(records.joined().compactMap { $0.part?.key })
            var prepared = try seal(contents, version: version, date: date, size: size, resumed: !used.isDisjoint(with: resumable), keys)
            prepared.parts = used
            return prepared
        }
    }

    /// Prepares versions and commits them together. `edits` turns the results into the change to make.
    public func save(
        _ versions: [DriveV3NewVersion], journal: DriveV3Journal, on state: DriveV3State,
        progress: @escaping DriveProgress, edits: @Sendable ([DriveV3Prepared]) throws -> DriveV3Edits
    ) async throws -> DriveV3State {
        try await requireCurrent(state)
        // An earlier attempt may have been saved although its answer was lost.
        let landed = state.storedVersions, total = versions.reduce(0) { $0 + $1.size }
        func attempt() async throws -> ([DriveV3Prepared], Result<DriveV3State, any Error>) {
            var prepared: [DriveV3Prepared] = [], done: Int64 = 0
            for new in versions {
                let start = done
                try await prepared.append(prepare(
                    version: new.version, date: new.date, size: new.size, reusing: new.reusing, journal: journal,
                    landed: landed[new.version], hashes: new.hashes, progress: { sent, _ in progress(start + sent, total) },
                    block: new.block
                ))
                done += new.size
            }
            let change = try edits(prepared)
            do { return try await (prepared, .success(commit(change, on: state))) }
            catch { return (prepared, .failure(error)) }
        }
        let keys = try await keys()
        var lastPrepared: [DriveV3Prepared] = []
        do {
            var (prepared, result) = try await attempt()
            lastPrepared = prepared
            if case .failure(let error as any DriveV3ServerError) = result, prepared.contains(where: \.resumed), error.isRefusal {
                // The server may have discarded the earlier parts, and won't always say so.
                try await journal.finish(keys: Set(prepared.flatMap(\.parts)), v3Keys: keys)
                (prepared, result) = try await attempt()
                lastPrepared = prepared
            }
            let next = try result.get()
            // The drive is saved. A leftover journal entry only takes space.
            try? await journal.finish(keys: Set(prepared.flatMap(\.parts)), v3Keys: keys)
            return next
        } catch {
            if Self.shouldDiscardJournal(after: error) {
                let preparedKeys = Set(lastPrepared.flatMap(\.parts))
                if !preparedKeys.isEmpty {
                    try? await journal.finish(keys: preparedKeys, v3Keys: keys)
                }
                for new in versions {
                    try? await journal.finish(new.version)
                }
            }
            throw error
        }
    }

    private static func shouldDiscardJournal(after error: any Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled
        }
        if let serverError = error as? any DriveV3ServerError {
            if serverError.isBusy {
                return false
            }
            return serverError.isRefusal
        }
        if let driveError = error as? DriveError {
            switch driveError {
            case .fileChanged, .tooLarge, .invalidData, .invalidBlock, .invalidName,
                 .invalidLocation, .readOnly, .wrongPolicy, .unsupportedServer,
                 .notConfigured, .rolledBack, .accountChanged, .groupAuthorityRequired,
                 .expansionLimitExceeded, .unsupportedFile, .duplicateName, .missing,
                 .previewTooLarge, .previewFormatNotAllowed:
                return true
            case .conflict, .disconnected, .offline, .storageFull, .vaultLocked,
                 .syncInProgress, .pendingChanges, .offlineConflict, .cannotWrite,
                 .noSelection, .invalidReaders, .unconfirmedShare, .invalidCode,
                 .invalidArchive, .unsupportedArchive, .vaultMissing,
                 .insufficientDiskSpace, .uploadPermissionMissing, .paused,
                 .sharingIdentityRequired, .recipientSharingNotEnabled,
                 .sharingKeyChanged, .tooManyEditors, .folderKeyOmitted,
                 .memberRemovalIncomplete, .quarantineFailed:
                return false
            }
        }
        return false
    }

    private struct ConfirmBlock: Sendable {
        let index: Int
        let expected: Data
    }

    /// Reads reused parts again. Parts that need uploading are checked as they are uploaded.
    private func confirm(
        _ records: [[DriveV3Segment]], _ layout: DriveV3Layout, _ confirmed: inout IndexSet,
        block: @escaping @Sendable (Int) async throws -> Data
    ) async throws {
        var pending: [ConfirmBlock] = []
        for segment in records.joined() where segment.part != nil {
            for index in segment.start..<segment.start + segment.blocks where !confirmed.contains(index) {
                pending.append(ConfirmBlock(index: index, expected: layout.hashes(index, 1)))
            }
        }
        guard !pending.isEmpty else { return }
        try await DriveBlockRunner.run(
            pending,
            maxConcurrency: DriveBlockRunner.defaultMaxConcurrency,
            operation: { item in
                let bytes = try await block(item.index)
                try Task.checkCancellation()
                guard Data(SHA256.hash(data: bytes)) == item.expected else {
                    throw DriveError.fileChanged
                }
                return item.index
            },
            onComplete: { index in
                confirmed.insert(index)
            }
        )
    }

    private func fill(
        _ records: inout [[DriveV3Segment]], _ layout: DriveV3Layout, version: UUID, size: Int64,
        keys: DriveV3Keys, journal: DriveV3Journal, progress: @escaping DriveProgress,
        uploadedAny: inout Bool, block: @escaping @Sendable (Int) async throws -> Data
    ) async throws {
        let missing = records.indices.flatMap { record in
            records[record].indices.filter { records[record][$0].part == nil }.map { (record: record, index: $0) }
        }
        func length(_ segment: DriveV3Segment) -> Int64 {
            min(size, Int64(segment.start + segment.blocks) * Int64(DriveFormat.blockSize))
                - Int64(segment.start) * Int64(DriveFormat.blockSize)
        }
        var done = records.joined().filter { $0.part != nil }.reduce(Int64(0)) { $0 + length($1) }
        progress(done, size)

        let host = host
        var failure: (any Error)?, waits = busyWaits[...]
        var filled: [(record: Int, index: Int, part: DriveV3Content.Part)] = []
        await withTaskGroup(
            of: (record: Int, index: Int, result: Result<DriveV3Content.Part, any Error>).self
        ) { group in
            var waiting = missing[...], running = 0
            func start() {
                guard failure == nil, let (record, index) = waiting.popFirst() else { return }
                let segment = records[record][index]
                let expected = layout.hashes(segment.start, segment.blocks)
                running += 1
                group.addTask {
                    do {
                        let part = try await Self.upload(
                            segment, expected, version: version, keys: keys, host: host, journal: journal, block: block
                        )
                        return (record, index, .success(part))
                    } catch { return (record, index, .failure(error)) }
                }
            }
            for _ in 0..<Self.uploadsAtOnce { start() }
            // After a failure the uploads already under way still finish, so a retry can use them.
            for await (record, index, result) in group {
                running -= 1
                switch result {
                case .success(let part):
                    filled.append((record, index, part))
                    done += length(records[record][index])
                    progress(done, size)
                    waits = busyWaits[...]
                    start()
                case .failure(let error as any DriveV3ServerError) where error.isBusy && (running > 0 || !waits.isEmpty):
                    // Servers limit uploads per account. Continue with one fewer at a time.
                    waiting.append((record, index))
                    if running == 0, let wait = waits.popFirst() {
                        // Another save may hold every place. A cancelled wait ends in the next upload.
                        try? await Task.sleep(for: wait)
                        start()
                    }
                case .failure(let error):
                    if failure == nil { failure = error }
                }
            }
        }
        if !filled.isEmpty {
            uploadedAny = true
        }
        if let failure {
            invalidatePolicyCacheIfNeeded(for: failure)
            throw failure
        }
        for (record, index, part) in filled { records[record][index].part = part }
    }

    private static func upload(
        _ segment: DriveV3Segment, _ hashes: Data, version: UUID, keys: DriveV3Keys, host: any DriveV3Host, journal: DriveV3Journal,
        block: @Sendable (Int) async throws -> Data
    ) async throws -> DriveV3Content.Part {
        var plain = Data(capacity: segment.blocks * DriveFormat.blockSize), found = Data()
        for index in segment.start..<segment.start + segment.blocks {
            try Task.checkCancellation()
            let bytes = try await block(index)
            found += SHA256.hash(data: bytes)
            plain += bytes
        }
        guard found == hashes else { throw DriveError.fileChanged }
        let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let blob = try await host.upload(DriveV3Part.seal(plain, key: key))
        try await journal.add(.init(version: version, firstBlock: segment.start, hashes: hashes, key: key, blob: blob, createdAt: Date()), keys: keys)
        return .init(key: key, blocks: segment.blocks, blob: blob)
    }

    private func seal(
        _ contents: [DriveV3Content], version: UUID, date: Date, size: Int64, resumed: Bool, _ keys: DriveV3Keys
    ) throws -> DriveV3Prepared {
        let sealed = try contents.enumerated().map { try DriveV3Codec.seal($1, index: $0, keys) }
        return DriveV3Prepared(
            version: .init(id: version, date: date, size: size, content: sealed.map {
                .init(repo: nil, key: $0.key, digest: $0.hash)
            }),
            contents: sealed, resumed: resumed
        )
    }

    // MARK: Reading

    public func content(of version: DriveV3Version) async throws -> [DriveV3Content] {
        let keys = try await keys()
        let host = host
        var contents: [DriveV3Content] = []
        contents.reserveCapacity(version.content.count)
        try await DriveBlockRunner.forEachOrdered(
            version.content,
            operation: { _, ref in
                guard ref.repo == nil, let record = try await host.read(.content, key: ref.key) else {
                    throw DriveError.invalidBlock
                }
                return try DriveV3Codec.content(record, ref: ref, keys)
            },
            consume: { _, content in
                contents.append(content)
            }
        )
        guard try contents.reduce(0, { $0 + $1.hashes.count / 32 }) == blockCount(version.size) else {
            throw DriveError.invalidBlock
        }
        return contents
    }

    /// One block, checked against its hash.
    public func block(_ index: Int, of contents: [DriveV3Content], size: Int64) async throws -> Data {
        guard index >= 0, try index < blockCount(size) else { throw DriveError.invalidBlock }
        var offset = index
        guard let content = contents.first(where: {
            let blocks = $0.hashes.count / 32
            if offset < blocks { return true }
            offset -= blocks
            return false
        }) else { throw DriveError.invalidBlock }

        let bytes: Data
        switch content.body {
        case .inline(let inline): bytes = inline
        case .parts(let parts):
            var start = offset
            guard let part = parts.first(where: {
                if start < $0.blocks { return true }
                start -= $0.blocks
                return false
            }) else { throw DriveError.invalidBlock }
            let plain = try await opened(part), lower = start * DriveFormat.blockSize
            guard lower < plain.count else { throw DriveError.invalidBlock }
            bytes = plain.subdata(in: lower..<min(plain.count, lower + DriveFormat.blockSize))
        }
        guard bytes.count == blockLength(index, size),
              Data(SHA256.hash(data: bytes)) == content.hashes.dropFirst(offset * 32).prefix(32)
        else { throw DriveError.invalidBlock }
        return bytes
    }

    private func blockCount(_ size: Int64) throws -> Int {
        guard size >= 0 else { throw DriveError.invalidData }
        let block = Int64(DriveFormat.blockSize), count = size / block + (size % block == 0 ? 0 : 1)
        guard count <= Int64(DriveFormat.maximumBlocks) else { throw DriveError.tooLarge }
        return Int(count)
    }

    private func blockLength(_ index: Int, _ size: Int64) -> Int {
        Int(min(Int64(DriveFormat.blockSize), size - Int64(index) * Int64(DriveFormat.blockSize)))
    }
}
