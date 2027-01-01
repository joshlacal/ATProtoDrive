import DriveLabyrinth
import Foundation
import Security
import DriveCore

/// The code is never serialized, stored in a job, passed as an argument or logged.
/// SwiftUI owns the displayed String only while the recovery sheet is open.
enum LabyrinthFrames {
    static let maximum = 1 << 20
    static let overhead = 73
    static let magic = Data([0x41, 0x54, 0x44, 0x4c, 0x4f, 0x43, 0x4b, 1])
    static let terminal = Data("complete".utf8)

    enum Kind: UInt8 { case descriptor = 1, index, content, end }

    static func generateCode() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 49)
        defer { bytes.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        guard atd_labyrinth_generate(&bytes, 49) == 49 else { throw DriveError.invalidCode }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func newHeader() throws -> Data {
        var salt = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else { throw DriveError.cannotWrite }
        return magic + Data(salt)
    }

    /// Session-scoped archive key derived once from a recovery code and 24-byte header.
    /// Zeroizes and frees the underlying Rust key material on deinitialization.
    final class Session: @unchecked Sendable {
        let header: Data
        private let raw: OpaquePointer

        init(code: String, header: Data, open: Bool) throws {
            guard (1...256).contains(code.utf8.count) else { throw open ? DriveError.invalidArchive : DriveError.invalidCode }
            guard header.count == 24 else { throw DriveError.invalidArchive }
            var secret = Array(code.utf8)
            defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
            let secretSize = secret.count
            let pointer: OpaquePointer? = header.withUnsafeBytes { context in
                atd_labyrinth_archive_session_new(
                    &secret, secretSize,
                    context.bindMemory(to: UInt8.self).baseAddress, context.count
                )
            }
            guard let pointer else { throw open ? DriveError.invalidArchive : DriveError.invalidCode }
            self.header = header
            self.raw = pointer
        }

        deinit {
            atd_labyrinth_archive_session_free(raw)
        }

        func transform(open: Bool, index: UInt64, kind: Kind, input: Data) throws -> Data {
            let expected = input.count + (open ? -overhead : overhead)
            guard expected > 0, expected <= maximum + overhead else { throw DriveError.invalidArchive }
            var output = Data(count: expected)
            let written = output.withUnsafeMutableBytes { out in
                input.withUnsafeBytes { source in
                    atd_labyrinth_archive_session_frame(
                        raw, open, index, kind.rawValue,
                        source.bindMemory(to: UInt8.self).baseAddress, source.count,
                        out.bindMemory(to: UInt8.self).baseAddress, out.count
                    )
                }
            }
            guard written == expected else { throw open ? DriveError.invalidArchive : DriveError.invalidCode }
            return output
        }
    }

    static func transform(open: Bool, code: String, header: Data, index: UInt64, kind: Kind, input: Data) throws -> Data {
        let session = try Session(code: code, header: header, open: open)
        return try session.transform(open: open, index: index, kind: kind, input: input)
    }

    struct Writer {
        let file: FileHandle
        private let session: Session
        private let header: Data
        private var index: UInt64 = 0

        init(file: FileHandle, code: String) throws {
            self.file = file
            let header = try newHeader()
            self.session = try Session(code: code, header: header, open: false)
            self.header = header
            try file.write(contentsOf: header)
        }

        mutating func write(_ data: Data, as kind: Kind) throws {
            try Task.checkCancellation()
            let sealed = try session.transform(open: false, index: index, kind: kind, input: data)
            var length = UInt32(sealed.count).bigEndian
            try withUnsafeBytes(of: &length) { try file.write(contentsOf: $0) }
            try file.write(contentsOf: sealed)
            index += 1
        }

        mutating func writeChunks(_ data: Data, as kind: Kind) throws {
            for offset in stride(from: 0, to: data.count, by: maximum) {
                try write(data.subdata(in: offset..<min(offset + maximum, data.count)), as: kind)
            }
        }

        mutating func finish() throws {
            try write(terminal, as: .end)
            try file.synchronize()
            try file.close()
        }
    }

    struct Reader {
        let file: FileHandle
        let header: Data
        let session: Session
        private(set) var index: UInt64 = 0
        private(set) var offset: UInt64 = 24

        init(file: FileHandle, code: String) throws {
            self.file = file
            guard let header = try file.read(upToCount: 24), header.count == 24, header.starts(with: magic) else {
                throw DriveError.unsupportedArchive
            }
            self.header = header
            self.session = try Session(code: code, header: header, open: true)
        }

        init(file: FileHandle, session: Session) throws {
            self.file = file
            guard let header = try file.read(upToCount: 24), header.count == 24, header.starts(with: magic) else {
                throw DriveError.unsupportedArchive
            }
            guard header == session.header else {
                throw DriveError.fileChanged
            }
            self.header = header
            self.session = session
        }

        private func readPayload(index frameIndex: UInt64, kind: Kind, expected: Int?) throws -> (data: Data, frameBytes: UInt64) {
            try Task.checkCancellation()
            guard let prefix = try file.read(upToCount: 4), prefix.count == 4 else { throw DriveError.invalidArchive }
            let count = prefix.reduce(0) { ($0 << 8) | Int($1) }
            guard (overhead + 1...maximum + overhead).contains(count),
                  expected == nil || expected == count - overhead,
                  let bytes = try file.read(upToCount: count), bytes.count == count else { throw DriveError.invalidArchive }
            let data = try session.transform(open: true, index: frameIndex, kind: kind, input: bytes)
            return (data, UInt64(4 + count))
        }

        mutating func read(_ kind: Kind, expected: Int? = nil) throws -> Data {
            let (data, frameBytes) = try readPayload(index: index, kind: kind, expected: expected)
            index += 1
            offset += frameBytes
            return data
        }

        /// Seeks directly to a frame's file offset and authenticates/decrypts it using
        /// its exact frame index, kind, and expected plaintext length.
        func readFrame(atOffset frameOffset: UInt64, index frameIndex: UInt64, kind: Kind, expected: Int? = nil) throws -> Data {
            try Task.checkCancellation()
            do {
                try file.seek(toOffset: frameOffset)
            } catch {
                throw DriveError.invalidArchive
            }
            return try readPayload(index: frameIndex, kind: kind, expected: expected).data
        }

        mutating func readChunks(_ kind: Kind, count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                data.append(try read(kind, expected: min(maximum, count - data.count)))
            }
            return data
        }

        mutating func finish() throws {
            guard try read(.end, expected: terminal.count) == terminal,
                  try file.read(upToCount: 1)?.isEmpty != false else { throw DriveError.invalidArchive }
        }
    }
}
