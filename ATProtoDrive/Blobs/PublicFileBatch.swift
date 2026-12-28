import Darwin
import Foundation
import DriveCore

/// Freeze the complete visible selection. Verifying a file can remove its own row
/// from search results, but must never change which files the user asked to save.
struct PublicFileBatch: Sendable {
    private let files: [BlobDescriptor]

    init?(ids: Set<String>, rows: [BlobTableItem], scope: RepositoryScope) {
        guard ids.count > 1, case .publicRepository = scope else { return nil }
        let matches = rows.filter { ids.contains($0.id) }
        guard matches.count == ids.count, Set(matches.map(\.id)) == ids,
              matches.allSatisfy({ $0.blob.locator.scope == scope }) else { return nil }
        files = matches.map(\.blob)
    }

    @MainActor @discardableResult
    func enqueue(in queue: TransferQueue, to directory: URL, using actions: BlobFileActions) -> UUID {
        // Folder access is a one-shot grant. Record only the published destination.
        queue.enqueuePublicFile(
            title: "\(files.count) public files", subtitle: directory.lastPathComponent
        ) { publication, report in
            try await save(to: directory, using: actions, publication: publication, report: report)
        }
    }

    func save(
        to directory: URL, using actions: BlobFileActions,
        publication: PublicFilePublication, report: @escaping TransferProgressHandler
    ) async throws -> URL {
        try Task.checkCancellation()
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        let parent = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw DriveError.cannotWrite }
        defer { close(parent) }
        let stage = ".ATProtoDrive-\(UUID().uuidString)"
        guard mkdirat(parent, stage, 0o700) == 0 else { throw DriveError.cannotWrite }
        let folder = openat(parent, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else {
            unlinkat(parent, stage, AT_REMOVEDIR)
            throw DriveError.cannotWrite
        }
        // The destination may be shared. Never publish or clean up another
        // directory if our staging name was replaced during a network read.
        func ownsStage() -> Bool {
            var opened = stat(), current = stat()
            return fstat(folder, &opened) == 0 && fstatat(parent, stage, &current, AT_SYMLINK_NOFOLLOW) == 0
                && opened.st_dev == current.st_dev && opened.st_ino == current.st_ino
        }
        var staged: [String] = []
        var published = false
        defer {
            if !published {
                for name in staged { unlinkat(folder, name, 0) }
                if ownsStage() { unlinkat(parent, stage, AT_REMOVEDIR) }
            }
            close(folder)
        }

        // The transport buffers one file. Never fan out requests or treat a
        // reference's declared size as the expected transfer length.
        var completed: Int64 = 0
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            do {
                let offset = completed
                let payload = try await actions.verifiedPayload(file.locator) { state, bytes, _ in
                    report(state, offset + bytes, nil)
                }
                try Task.checkCancellation()
                // Only use the CID as a filename after canonical CID verification.
                let name = file.suggestedFilename
                try DriveFormat.validate(name: name)
                try await actions.service.writeQuarantinedStagedFile(
                    payload.data,
                    named: name,
                    inStageFD: folder,
                    parentFD: parent,
                    stageName: stage,
                    stageDirectoryURL: directory.appendingPathComponent(stage, isDirectory: true)
                )
                staged.append(name)
                completed += payload.verification.byteCount
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                throw FileFailure(number: index + 1, count: files.count, cid: file.locator.cid, cause: error)
            }
        }

        // An existing entry (even a dangling link) always wins. Check at the
        // rename itself, since another download can finish at the same instant.
        report(.verifying, completed, completed)
        try await publication.begin()
        var suffix = 1
        while true {
            try Task.checkCancellation()
            guard ownsStage() else { throw DriveError.cannotWrite }
            let name = suffix == 1 ? "Public Files" : "Public Files (\(suffix))"
            if renameatx_np(parent, stage, parent, name, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return directory.appendingPathComponent(name, isDirectory: true)
            }
            guard errno == EEXIST else { throw DriveError.cannotWrite }
            suffix += 1
        }
    }

    private struct FileFailure: LocalizedError {
        let number: Int
        let count: Int
        let cid: String
        let cause: any Error

        var errorDescription: String? {
            "File \(number) of \(count) (…\(cid.suffix(10))) failed. No folder was saved. \(cause.localizedDescription)"
        }
    }
}
