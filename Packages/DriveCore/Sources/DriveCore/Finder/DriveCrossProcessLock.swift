import Darwin
import Foundation

/// Advisory cross-process file lock built on `flock(2)` with async backoff.
/// Serializes per-account OAuth token refresh and session-critical auth operations
/// across the main app, the File Provider extension, and the background sync agent
/// so two processes never race single-use OAuth refresh tokens, without blocking
/// concurrent bulk block transfers.
public enum DriveCrossProcessLock {
    public static func withLock<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        at url: URL,
        timeout: Duration = .seconds(15),
        body: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        var delay: Duration = .milliseconds(40)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if err == EINTR {
                try Task.checkCancellation()
                continue
            }
            guard err == EWOULDBLOCK || err == EAGAIN else {
                throw DriveError.cannotWrite
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else {
                throw DriveError.syncInProgress
            }
            try await Task.sleep(for: delay)
            delay = min(delay * 2, .milliseconds(150))
        }
        defer { flock(fd, LOCK_UN) }

        return try await body()
    }

    /// Synchronous advisory cross-process lock built on `flock(2)` with bounded backoff.
    /// Used for fast, bounded App Group metadata writes such as the cross-process signal ledger.
    public static func withSyncLock<T>(
        at url: URL,
        timeout: Duration = .seconds(5),
        body: () throws -> T
    ) throws -> T {
        try DiskDriveStorage.makePrivateDirectory(url.deletingLastPathComponent())
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DriveError.cannotWrite }
        defer { close(fd) }

        let deadline = ContinuousClock.now.advanced(by: timeout)
        var delayMicros: useconds_t = 5_000
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if err == EINTR {
                continue
            }
            guard err == EWOULDBLOCK || err == EAGAIN else {
                throw DriveError.cannotWrite
            }
            guard ContinuousClock.now < deadline else {
                throw DriveError.syncInProgress
            }
            usleep(delayMicros)
            delayMicros = min(delayMicros * 2, 50_000)
        }
        defer { flock(fd, LOCK_UN) }

        return try body()
    }

    /// Acquires the per-account cross-process lock specifically for OAuth token
    /// refresh and session-critical auth operations.
    public static func withAuthLock<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        at url: URL,
        timeout: Duration = .seconds(15),
        body: () async throws -> T
    ) async throws -> T {
        try await withLock(isolation: isolation, at: url, timeout: timeout, body: body)
    }

    public static func authLockURL(forAccountDID did: String, locksRoot: URL = DriveSharedContainer.locksRootURL()) -> URL {
        remoteLockURL(forAccountDID: did, locksRoot: locksRoot)
    }

    public static func remoteLockURL(forAccountDID did: String, locksRoot: URL = DriveSharedContainer.locksRootURL()) -> URL {
        let key = DriveFormat.digest(Data(did.utf8))
        return locksRoot.appendingPathComponent("\(key).remote.lock")
    }

    public static func remoteLockURL(forTeamSpaceURI spaceURI: String, locksRoot: URL = DriveSharedContainer.locksRootURL()) -> URL {
        let key = DriveFormat.digest(Data(TeamDriveMetadata.replicaKey(for: spaceURI).utf8))
        return locksRoot.appendingPathComponent("\(key).remote.lock")
    }

    public static func vaultRotationLockURL(forSpaceURI spaceURI: String, locksRoot: URL = DriveSharedContainer.locksRootURL()) -> URL {
        let key = DriveFormat.digest(Data(spaceURI.utf8))
        return locksRoot.appendingPathComponent("\(key).vault-rotation.lock")
    }

    public static func domainStateLockURL(forDomainID domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) -> URL {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        return root.appending(path: "domain-state", directoryHint: .isDirectory)
            .appendingPathComponent("\(safe).lock")
    }

    public static func domainStatusLockURL(forDomainID domainID: String, root: URL = DriveSharedContainer.syncStateRootURL()) -> URL {
        let safe = DriveFormat.digest(Data(domainID.utf8))
        return root.appending(path: "domain-status", directoryHint: .isDirectory)
            .appendingPathComponent("\(safe).lock")
    }

    public static func backupLockURL(forLibraryID libraryID: String, locksRoot: URL = DriveSharedContainer.locksRootURL()) -> URL {
        let key = DriveFormat.digest(Data(libraryID.utf8))
        return locksRoot.appendingPathComponent("\(key).backup.lock")
    }
}
