import Foundation
import Petrel

/// One uploaded part that no record refers to yet.
struct DriveV3Upload: Codable, Equatable, Sendable {
    let version: UUID
    let firstBlock: Int
    /// 32 bytes per block, in order.
    let hashes: Data
    let key: Data
    let blob: Blob
}

/// Remembers uploaded parts, so an interrupted upload resumes after a restart. The file holds part keys.
/// Only one process may use a journal file.
actor DriveV3Journal {
    private let file: URL
    private var uploads: [DriveV3Upload]

    init(file: URL) throws {
        self.file = file
        do {
            let data = try Data(contentsOf: file)
            // A damaged journal only costs uploading again.
            uploads = (try? JSONDecoder().decode([DriveV3Upload].self, from: data)) ?? []
        } catch CocoaError.fileReadNoSuchFile {
            uploads = []
        }
    }

    func uploads(for version: UUID) -> [DriveV3Upload] { uploads.filter { $0.version == version } }

    func add(_ upload: DriveV3Upload) throws {
        uploads.append(upload)
        try write()
    }

    func finish(_ version: UUID) throws {
        guard uploads.contains(where: { $0.version == version }) else { return }
        uploads.removeAll { $0.version == version }
        try write()
    }

    private func write() throws {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let stage = folder.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        guard try FileManager.default.createFile(
            atPath: stage.path, contents: JSONEncoder().encode(uploads), attributes: [.posixPermissions: 0o600]
        ) else { throw DriveError.cannotWrite }
        guard rename(stage.path, file.path) == 0 else {
            unlink(stage.path)
            throw DriveError.cannotWrite
        }
    }
}
