import Foundation
import Petrel

/// One uploaded part that no record refers to yet.
struct DriveV3Upload: Codable, Equatable, Sendable {
    let date: Date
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
    /// Servers may discard an upload that nothing refers to after a day or so.
    private static let lifetime: TimeInterval = 24 * 60 * 60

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

    /// For any version, because importing the same file again gives it new IDs.
    func recent(now: Date) -> [DriveV3Upload] {
        uploads.filter { now.timeIntervalSince($0.date) < Self.lifetime }
    }

    func add(_ upload: DriveV3Upload) throws {
        uploads.append(upload)
        try write()
    }

    /// Also forgets everything too old to use.
    func finish(keys: Set<Data>) throws {
        let now = Date()
        let left = uploads.filter { !keys.contains($0.key) && now.timeIntervalSince($0.date) < Self.lifetime }
        guard left.count < uploads.count else { return }
        uploads = left
        try write()
    }

    private func write() throws { try JSONEncoder().encode(uploads).writePrivately(to: file) }
}
