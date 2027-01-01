import Darwin
import Foundation

/// A storage v3 drive saves a large import in steps. What arrived before a failure stays.
struct DriveImportError: LocalizedError {
    let saved: Int
    let total: Int
    let reason: any Error

    var progress: String { "Saved \(saved) of \(total) items." }
    var errorDescription: String? { "\(progress) \(reason.localizedDescription)" }
}

enum DriveFiles {
    /// Compare the actual open file, not URL's cached metadata. The device and
    /// inode detect replacement, while nanosecond times catch a same-size edit.
    private struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }

        static func check(_ handle: FileHandle, against original: FileIdentity) throws {
            var current = stat()
            guard fstat(handle.fileDescriptor, &current) == 0, (current.st_mode & S_IFMT) == S_IFREG,
                  FileIdentity(current) == original else { throw DriveError.fileChanged }
        }
    }

    private struct Input: Sendable {
        let url: URL
        let folder: Bool
        let parent: UUID?
        let id: UUID
        let size: Int64
        let modified: Date
        let identity: FileIdentity
        let topIndex: Int
        let isTopLevel: Bool
    }

    private static func inspect(_ url: URL, parent: UUID?, depth: Int, topIndex: Int, isTopLevel: Bool, files: inout [Input]) throws {
        try Task.checkCancellation()
        guard depth <= DriveFormat.maximumDepth, files.count < DriveFormat.maximumItems else { throw DriveError.tooLarge }
        guard url.isFileURL else { throw DriveError.unsupportedFile }
        try DriveFormat.validate(name: url.lastPathComponent)
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isAliasFileKey, .isPackageKey,
                                                      .isDirectoryKey, .isRegularFileKey])
        guard values.isSymbolicLink != true, values.isAliasFile != true,
              values.isDirectory == true || values.isRegularFile == true,
              !(values.isDirectory == true && values.isPackage == true) else { throw DriveError.unsupportedFile }
        var info = stat()
        let folder = values.isDirectory == true
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == (folder ? S_IFDIR : S_IFREG) else {
            throw DriveError.unsupportedFile
        }
        let modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        let input = Input(url: url, folder: folder, parent: parent, id: UUID(),
                          size: folder ? 0 : info.st_size, modified: modified, identity: FileIdentity(info),
                          topIndex: topIndex, isTopLevel: isTopLevel)
        files.append(input)
        if input.folder {
            let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            for child in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where child.lastPathComponent != ".DS_Store" {
                try inspect(child, parent: input.id, depth: depth + 1, topIndex: topIndex, isTopLevel: false, files: &files)
            }
        }
    }

    /// Hash the chosen files first, then let the storage read what it needs. A file that
    /// changes in between is refused, and nothing is added.
    static func importItems(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog, storage: any DriveStorage,
                            replacing fileID: UUID? = nil, resolutions: [Int: DriveCollisionResolution] = [:],
                            verifyWrites: Bool = false,
                            maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                            progress: @escaping DriveProgress = { _, _ in }) async throws -> DriveChange {
        let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
        _ = maxConcurrency
        if fileID == nil, !urls.isEmpty, urls.indices.allSatisfy({ resolutions[$0] == .skip }) {
            progress(0, 0)
            return DriveChange(catalog, [])
        }
        // Hashing is the quick part, so it fills the first tenth of the bar.
        let result = try await index(urls, into: parent, catalog: catalog, replacing: fileID,
                                     resolutions: resolutions) { done, total in progress(done / 10, total) }
        if result.catalog == catalog && result.selection.isEmpty {
            progress(0, 0)
            return DriveChange(catalog, [])
        }
        let bytes = result.inputs.reduce(Int64(0)) { $0 + $1.size }
        let saved: DriveCatalog
        do {
            saved = try await storage.save(result.catalog, replacing: catalog, from: result.content) { done, total in
                let share = total.map { $0 > 0 ? Double(done) / Double($0) : 1 } ?? 0
                progress(bytes / 10 + Int64(Double(bytes - bytes / 10) * share), bytes)
            }
            if verifyWrites, let blockStorage = storage as? any DriveBlockStorage {
                let existing = try catalog.blocks()
                let added = try result.catalog.blocks().values.filter { existing[$0.key] == nil }
                try await DriveBlockRunner.run(
                    added,
                    maxConcurrency: maxConcurrency,
                    operation: { block in
                        let expected = try await result.content.verified(block)
                        let stored = try await blockStorage.verified(block)
                        guard stored == expected else { throw DriveError.invalidBlock }
                        return Int64(block.size)
                    }
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let new = Set(result.catalog.items.keys).subtracting(catalog.items.keys)
            let arrived = await (storage as? DriveV3Storage)?.lastSeen()?.items.keys.filter(new.contains).count ?? 0
            guard arrived > 0 else { throw error }
            throw DriveImportError(saved: arrived, total: new.count, reason: error)
        }
        progress(bytes, bytes)
        return DriveChange(saved, result.selection)
    }

    private struct Reference: Sendable {
        let input: Input
        let offset: Int64
        let count: Int
    }

    private struct FinderBlocks: DriveReadable {
        var references = [String: Reference]()

        func get(_ block: DriveBlock) async throws -> Data {
            guard let reference = references[block.key] else { throw DriveError.invalidBlock }
            let file = try DiskDriveStorage.openRegularFile(reference.input.url)
            defer { try? file.close() }
            try FileIdentity.check(file, against: reference.input.identity)
            try file.seek(toOffset: UInt64(reference.offset))
            guard let data = try file.read(upToCount: reference.count), data.count == reference.count else {
                throw DriveError.fileChanged
            }
            try FileIdentity.check(file, against: reference.input.identity)
            return data
        }
    }

    /// The caller keeps the security scope open through the entire export.
    /// Index hashes and offsets first, then stream the selected bytes straight
    /// into Labyrinth. No plaintext block store or imported library is needed.
    static func finderSnapshot(_ urls: [URL], progress: DriveProgress = { _, _ in }) async throws -> (DriveCatalog, any DriveReadable) {
        let snapshot = try await comparison(urls, requireUniqueNames: false, progress: progress)
        return (snapshot.catalog, snapshot.content)
    }

    struct Comparison: Sendable {
        let catalog: DriveCatalog
        let content: any DriveReadable
        let recheck: @Sendable () throws -> Void
    }

    /// Record how to find each block again, without copying anything during review.
    /// A second source with the same name would make name-based matching ambiguous.
    static func comparison(_ urls: [URL], requireUniqueNames: Bool = true, progress: DriveProgress) async throws -> Comparison {
        let index = try await index(urls, into: nil, catalog: DriveCatalog(), replacing: nil,
                                    requireUniqueNames: requireUniqueNames, progress: progress)
        let inputs = index.inputs
        return Comparison(catalog: index.catalog, content: index.content, recheck: { try recheck(inputs) })
    }

    private static func index(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog, replacing fileID: UUID?,
                              resolutions: [Int: DriveCollisionResolution] = [:],
                              requireUniqueNames: Bool = false, progress: DriveProgress) async throws
        -> (catalog: DriveCatalog, selection: Set<UUID>, inputs: [Input], content: FinderBlocks) {
        var blocks = FinderBlocks()
        let result = try await scan(urls, into: parent, catalog: catalog, replacing: fileID,
                                    resolutions: resolutions,
                                    requireUniqueNames: requireUniqueNames, progress: progress) { input, offset, key, data in
            blocks.references[key] = Reference(input: input, offset: offset, count: data.count)
        }
        return (result.catalog, result.selection, result.inputs, blocks)
    }

    private static func prepareInputs(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog,
                                      replacing fileID: UUID?,
                                      resolutions: [Int: DriveCollisionResolution] = [:]) throws -> (inputs: [Input], total: Int64) {
        guard !urls.isEmpty else { throw DriveError.noSelection }
        _ = try catalog.folder(parent)
        var inputs: [Input] = []
        for (index, url) in urls.enumerated() {
            if fileID == nil, resolutions[index] == .skip { continue }
            try inspect(url, parent: parent, depth: 1, topIndex: index, isTopLevel: true, files: &inputs)
        }
        if let fileID {
            guard inputs.count == 1, !inputs[0].folder, let original = catalog.items[fileID],
                  !original.isFolder, !catalog.isTrashed(original) else { throw DriveError.unsupportedFile }
        }
        var total: Int64 = 0
        var blockCount = 0
        guard fileID != nil || catalog.items.count + inputs.count <= DriveFormat.maximumItems else { throw DriveError.tooLarge }
        for file in inputs {
            guard (0...(Int64(DriveFormat.maximumBlocks * DriveFormat.blockSize) - total)).contains(file.size) else {
                throw DriveError.tooLarge
            }
            total += file.size
            blockCount += (Int(file.size) + DriveFormat.blockSize - 1) / DriveFormat.blockSize
            guard blockCount <= DriveFormat.maximumBlocks else { throw DriveError.tooLarge }
        }
        return (inputs, total)
    }

    private static func scan(_ urls: [URL], into parent: UUID?, catalog: DriveCatalog, replacing fileID: UUID?,
                             resolutions: [Int: DriveCollisionResolution] = [:],
                             requireUniqueNames: Bool = false, progress: DriveProgress,
                             visit: (Input, Int64, String, Data) async throws -> Void) async throws
        -> (catalog: DriveCatalog, selection: Set<UUID>, inputs: [Input]) {
        let prepared = try prepareInputs(urls, into: parent, catalog: catalog, replacing: fileID, resolutions: resolutions)
        let inputs = prepared.inputs
        let total = prepared.total

        var done: Int64 = 0
        var result = catalog
        var selection = Set<UUID>()
        var stored = Set<String>()
        var activeByParent: [UUID?: [String: UUID]] = [:]
        for existing in catalog.items.values where existing.trashedAt == nil {
            activeByParent[existing.parent, default: [:]][DriveFormat.nameKey(existing.name)] = existing.id
        }
        var mappedFolders: [UUID: UUID] = [:]
        var skippedFolders = Set<UUID>()
        progress(0, total)

        for input in inputs {
            try Task.checkCancellation()
            if !input.isTopLevel, let incomingParent = input.parent, skippedFolders.contains(incomingParent) {
                if input.folder { skippedFolders.insert(input.id) }
                continue
            }
            let effectiveParent: UUID? = if input.isTopLevel {
                parent
            } else if let incomingParent = input.parent {
                mappedFolders[incomingParent] ?? incomingParent
            } else {
                parent
            }

            let rawName = input.url.lastPathComponent
            let nameKey = DriveFormat.nameKey(rawName)
            let existingID = fileID == nil ? activeByParent[effectiveParent]?[nameKey] : nil
            let existingItem = existingID.flatMap { result.items[$0] }

            var replaceTargetID = fileID
            var chosenName = rawName

            if let existingID, let existingItem {
                if requireUniqueNames { throw DriveError.duplicateName }
                let resolution: DriveCollisionResolution = if input.isTopLevel {
                    resolutions[input.topIndex] ?? .keepBoth
                } else if input.folder && existingItem.isFolder {
                    .mergeFolders
                } else if !input.folder && !existingItem.isFolder {
                    .replaceAsNewVersion
                } else {
                    .keepBoth
                }
                switch resolution {
                case .skip:
                    if input.folder { skippedFolders.insert(input.id) }
                    continue
                case .mergeFolders:
                    if input.folder && existingItem.isFolder {
                        mappedFolders[input.id] = existingID
                        if input.isTopLevel { selection.insert(existingID) }
                        continue
                    }
                    let taken = Set(activeByParent[effectiveParent, default: [:]].keys)
                    chosenName = try DriveCatalog.uniqueName(rawName, excluding: taken)
                case .replaceAsNewVersion:
                    if !input.folder && !existingItem.isFolder {
                        replaceTargetID = existingID
                    } else {
                        let taken = Set(activeByParent[effectiveParent, default: [:]].keys)
                        chosenName = try DriveCatalog.uniqueName(rawName, excluding: taken)
                    }
                case .keepBoth:
                    let taken = Set(activeByParent[effectiveParent, default: [:]].keys)
                    chosenName = try DriveCatalog.uniqueName(rawName, excluding: taken)
                }
            }

            var item = DriveItem(id: input.id, parent: effectiveParent, name: chosenName,
                                 kind: input.folder ? .folder : .file, date: input.modified)
            if !input.folder {
                let file = try DiskDriveStorage.openRegularFile(input.url)
                defer { try? file.close() }
                try FileIdentity.check(file, against: input.identity)
                var blocks: [String] = []
                var read: Int64 = 0
                while read < input.size {
                    try Task.checkCancellation()
                    let expected = min(Int(input.size - read), DriveFormat.blockSize)
                    guard let data = try file.read(upToCount: expected), data.count == expected else { throw DriveError.fileChanged }
                    let key = DriveFormat.digest(data)
                    if stored.insert(key).inserted {
                        try await visit(input, read, key, data)
                    }
                    blocks.append(key)
                    read += Int64(data.count)
                    done += Int64(data.count)
                    progress(done, total)
                }
                guard try file.read(upToCount: 1)?.isEmpty != false else { throw DriveError.fileChanged }
                try FileIdentity.check(file, against: input.identity)
                let version = DriveVersion(date: replaceTargetID == nil ? input.modified : Date(), size: read, blocks: blocks)
                if let targetID = replaceTargetID {
                    try result.addVersion(version, to: targetID)
                    if input.isTopLevel || fileID != nil { selection.insert(targetID) }
                    continue
                }
                item.versions = [version]
            } else {
                mappedFolders[input.id] = item.id
            }
            try result.insert(item)
            activeByParent[effectiveParent, default: [:]][DriveFormat.nameKey(item.name)] = item.id
            if input.isTopLevel { selection.insert(item.id) }
        }
        try recheck(inputs)
        return (result, selection, inputs)
    }

    private static func recheck(_ inputs: [Input]) throws {
        for input in inputs {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(input.url.path, &info) == 0, FileIdentity(info) == input.identity else { throw DriveError.fileChanged }
        }
    }

    static func text(_ text: String, named name: String, parent: UUID?, catalog: DriveCatalog,
                     storage: any DriveStorage, replacing id: UUID? = nil) async throws -> DriveChange {
        let bytes = Data(text.utf8)
        guard bytes.count <= 4 * 1024 * 1024 else { throw DriveError.tooLarge }
        _ = try catalog.folder(parent)
        var result = catalog
        let source = DriveMemoryBlocks(bytes)
        let version = DriveVersion(size: Int64(bytes.count), blocks: source.keys)
        if let id {
            try result.addVersion(version, to: id)
            return DriveChange(try await storage.save(result, replacing: catalog, from: source), [id])
        }
        let item = DriveItem(parent: parent, name: try catalog.uniqueName(name, in: parent), kind: .file, versions: [version])
        try result.insert(item)
        return DriveChange(try await storage.save(result, replacing: catalog, from: source), [item.id])
    }

    static func read(_ version: DriveVersion, from storage: any DriveReadable, maximum: Int,
                     maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency) async throws -> Data {
        try version.validate()
        guard version.size <= maximum else { throw DriveError.tooLarge }
        var result = Data(capacity: Int(version.size))
        let parts = try await storage.parts(of: version)
        try await DriveBlockRunner.forEachOrdered(
            parts,
            maxConcurrency: maxConcurrency,
            operation: { _, block in
                try await storage.verified(block)
            },
            consume: { _, data in
                result.append(data)
            }
        )
        return result
    }

    static func availableVolumeCapacity(at directory: URL) throws -> Int64 {
        let values = try directory.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let available = values.volumeAvailableCapacity {
            return Int64(available)
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        throw DriveError.cannotWrite
    }

    /// All writes are beneath a new private directory. Nothing is published before
    /// every requested block is present, verified and closed. An existing file wins.
    static func export(_ subset: DriveCatalog, from storage: any DriveReadable, to directory: URL,
                       trustOrigin: DriveTrustOrigin = .localPersonal,
                       applyQuarantine: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
                       maximumExpandedBytes: Int64 = DriveFormat.maximumExpandedBytes,
                       expansionBaselineBytes: Int64 = DriveFormat.expansionBaselineBytes,
                       maximumExpansionFactor: Int64 = DriveFormat.maximumExpansionFactor,
                       freeSpaceHeadroomBytes: Int64 = DriveFormat.exportFreeSpaceHeadroomBytes,
                       availableSpace: @Sendable (URL) throws -> Int64 = availableVolumeCapacity(at:),
                       maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
                       progress: DriveProgress = { _, _ in }) async throws -> URL {
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        try subset.validate()
        guard !subset.items.isEmpty else { throw DriveError.noSelection }
        let budget = try subset.validateExpansion(
            maximumExpandedBytes: maximumExpandedBytes,
            expansionBaselineBytes: expansionBaselineBytes,
            maximumExpansionFactor: maximumExpansionFactor
        )
        let (requiredSpace, spaceOverflow) = budget.expandedBytes.addingReportingOverflow(freeSpaceHeadroomBytes)
        guard !spaceOverflow else { throw DriveError.expansionLimitExceeded }
        let available = try availableSpace(directory)
        guard available >= requiredSpace else {
            throw DriveError.insufficientDiskSpace(required: requiredSpace, available: available)
        }
        let manager = FileManager.default
        let stage = directory.appendingPathComponent(".ATProtoDrive-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        let roots = subset.items.values.filter { $0.parent == nil }
        let name = roots.count == 1 ? roots[0].name : "Drive files"
        let existing = Set(try manager.contentsOfDirectory(atPath: directory.path).map(DriveFormat.nameKey))
        let output = directory.appendingPathComponent(try DriveCatalog.uniqueName(name, excluding: existing))
        var paths: [UUID: URL] = [:]
        let total = budget.expandedBytes
        var done: Int64 = 0
        let ordered = subset.items.values.map { ($0, subset.ancestors(of: $0).count) }.sorted { $0.1 < $1.1 }
        for (item, _) in ordered {
            try Task.checkCancellation()
            guard !subset.isTrashed(item) else { throw DriveError.invalidData }
            let url = (item.parent.flatMap { paths[$0] } ?? stage).appendingPathComponent(item.name, isDirectory: item.isFolder)
            paths[item.id] = url
            if item.isFolder {
                try manager.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } else if let version = item.current {
                let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw DriveError.cannotWrite }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                let parts = try await storage.parts(of: version)
                try await DriveBlockRunner.forEachOrdered(
                    parts,
                    maxConcurrency: maxConcurrency,
                    operation: { _, block in
                        try await storage.verified(block)
                    },
                    consume: { _, data in
                        let (nextDone, overflow) = done.addingReportingOverflow(Int64(data.count))
                        guard !overflow, nextDone <= budget.expandedBytes, nextDone <= maximumExpandedBytes else {
                            throw DriveError.expansionLimitExceeded
                        }
                        try file.write(contentsOf: data)
                        done = nextDone
                        progress(done, total)
                    }
                )
                try file.close()
            }
        }
        try Task.checkCancellation()
        // Set folder dates last so adding a child does not reset them.
        for (item, _) in ordered.reversed() {
            try Task.checkCancellation()
            guard let outputURL = paths[item.id] else { throw DriveError.invalidLocation }
            try manager.setAttributes([.modificationDate: item.current?.date ?? item.modified], ofItemAtPath: outputURL.path)
            // Bundles such as .app are folders, so tag those as well as files.
            try DriveQuarantine.applyIfRequired(for: trustOrigin, to: outputURL, applier: applyQuarantine)
        }
        let ready = roots.count == 1 ? paths[roots[0].id] ?? stage : stage
        try manager.moveItem(at: ready, to: output)
        return output
    }

    /// Streams a single root file or folder to the exact destination URL requested by an
    /// `NSFilePromiseProvider`, staging verified blocks in a private sibling directory first.
    static func exportPromise(
        _ subset: DriveCatalog,
        from storage: any DriveReadable,
        to destinationURL: URL,
        trustOrigin: DriveTrustOrigin = .localPersonal,
        applyQuarantine: DriveQuarantine.Applier = DriveQuarantine.applyAttribute(to:),
        maximumExpandedBytes: Int64 = DriveFormat.maximumExpandedBytes,
        expansionBaselineBytes: Int64 = DriveFormat.expansionBaselineBytes,
        maximumExpansionFactor: Int64 = DriveFormat.maximumExpansionFactor,
        freeSpaceHeadroomBytes: Int64 = DriveFormat.exportFreeSpaceHeadroomBytes,
        availableSpace: @Sendable (URL) throws -> Int64 = availableVolumeCapacity(at:),
        maxConcurrency: Int = DriveBlockRunner.defaultMaxConcurrency,
        progress: DriveProgress = { _, _ in }
    ) async throws {
        let directory = destinationURL.deletingLastPathComponent()
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        try subset.validate()
        let roots = subset.items.values.filter { $0.parent == nil }
        guard roots.count == 1 else { throw DriveError.noSelection }
        let budget = try subset.validateExpansion(
            maximumExpandedBytes: maximumExpandedBytes,
            expansionBaselineBytes: expansionBaselineBytes,
            maximumExpansionFactor: maximumExpansionFactor
        )
        let (requiredSpace, spaceOverflow) = budget.expandedBytes.addingReportingOverflow(freeSpaceHeadroomBytes)
        guard !spaceOverflow else { throw DriveError.expansionLimitExceeded }
        let available = try availableSpace(directory)
        guard available >= requiredSpace else {
            throw DriveError.insufficientDiskSpace(required: requiredSpace, available: available)
        }
        let manager = FileManager.default
        let stage = directory.appendingPathComponent(".ATProtoDrive-promise-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        var paths: [UUID: URL] = [:]
        let total = budget.expandedBytes
        var done: Int64 = 0
        let ordered = subset.items.values.map { ($0, subset.ancestors(of: $0).count) }.sorted { $0.1 < $1.1 }
        for (item, _) in ordered {
            try Task.checkCancellation()
            guard !subset.isTrashed(item) else { throw DriveError.invalidData }
            let url = (item.parent.flatMap { paths[$0] } ?? stage).appendingPathComponent(item.name, isDirectory: item.isFolder)
            paths[item.id] = url
            if item.isFolder {
                try manager.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } else if let version = item.current {
                let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw DriveError.cannotWrite }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close() }
                let parts = try await storage.parts(of: version)
                try await DriveBlockRunner.forEachOrdered(
                    parts,
                    maxConcurrency: maxConcurrency,
                    operation: { _, block in
                        try await storage.verified(block)
                    },
                    consume: { _, data in
                        let (nextDone, overflow) = done.addingReportingOverflow(Int64(data.count))
                        guard !overflow, nextDone <= budget.expandedBytes, nextDone <= maximumExpandedBytes else {
                            throw DriveError.expansionLimitExceeded
                        }
                        try file.write(contentsOf: data)
                        done = nextDone
                        progress(done, total)
                    }
                )
                try file.close()
            }
        }
        try Task.checkCancellation()
        for (item, _) in ordered.reversed() {
            try Task.checkCancellation()
            guard let outputURL = paths[item.id] else { throw DriveError.invalidLocation }
            try manager.setAttributes([.modificationDate: item.current?.date ?? item.modified], ofItemAtPath: outputURL.path)
            // Bundles such as .app are folders, so tag those as well as files.
            try DriveQuarantine.applyIfRequired(for: trustOrigin, to: outputURL, applier: applyQuarantine)
        }
        guard let ready = paths[roots[0].id] else { throw DriveError.invalidLocation }
        try manager.moveItem(at: ready, to: destinationURL)
    }
}
