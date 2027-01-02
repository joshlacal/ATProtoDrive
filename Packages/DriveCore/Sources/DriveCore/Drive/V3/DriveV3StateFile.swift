import Foundation

/// The last verified state of a drive, so that a new process only asks what changed since.
/// It holds file names and stays on this Mac. Every use checks it against the server's head.
public struct DriveV3StateFile: Sendable {
    private struct Saved: Codable {
        let schema: Int
        let space: String
        let state: DriveV3State
    }

    private let url: URL
    private let space: String

    public init(url: URL, space: String) {
        self.url = url
        self.space = space
    }

    /// Nil if missing, damaged or for another Space. That only costs reading the list again.
    public func read() -> DriveV3State? {
        guard let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data),
              saved.schema == 1, saved.space == space else { return nil }
        return saved.state
    }

    public func write(_ state: DriveV3State) throws {
        try JSONEncoder().encode(Saved(schema: 1, space: space, state: state)).writePrivately(to: url)
    }

    public func remove() throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

extension Data {
    /// Replaces the file in one step. Only this user can read it, and it is excluded from backups.
    public func writePrivately(to file: URL) throws {
        let folder = file.deletingLastPathComponent()
        try PrivateFileStorage.createPrivateDirectory(at: folder, withIntermediateDirectories: true)
        let stage = folder.appending(path: ".\(file.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(
            atPath: stage.path,
            contents: self,
            attributes: [.posixPermissions: PrivateFileStorage.filePermissions]
        ) else {
            throw DriveError.cannotWrite
        }
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: PrivateFileStorage.filePermissions],
                ofItemAtPath: stage.path
            )
            try PrivateFileStorage.excludeFromBackup(stage)
        } catch {
            unlink(stage.path)
            throw error
        }
        guard rename(stage.path, file.path) == 0 else {
            unlink(stage.path)
            throw DriveError.cannotWrite
        }
    }
}
