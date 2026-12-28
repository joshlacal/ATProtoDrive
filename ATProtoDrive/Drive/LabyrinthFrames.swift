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

    static func transform(open: Bool, code: String, header: Data, index: UInt64, kind: Kind, input: Data) throws -> Data {
        let expected = input.count + (open ? -overhead : overhead)
        guard (1...256).contains(code.utf8.count) else { throw DriveError.invalidCode }
        guard header.count == 24, expected > 0, expected <= maximum + overhead else { throw DriveError.invalidArchive }
        var output = Data(count: expected)
        var secret = Array(code.utf8)
        defer { secret.withUnsafeMutableBufferPointer { atd_labyrinth_clear($0.baseAddress, $0.count) } }
        let secretSize = secret.count
        let written = output.withUnsafeMutableBytes { out in
            header.withUnsafeBytes { context in
                input.withUnsafeBytes { source in
                    atd_labyrinth_frame(open, &secret, secretSize,
                                        context.bindMemory(to: UInt8.self).baseAddress, context.count, index, kind.rawValue,
                                        source.bindMemory(to: UInt8.self).baseAddress, source.count,
                                        out.bindMemory(to: UInt8.self).baseAddress, out.count)
                }
            }
        }
        guard written == expected else { throw open ? DriveError.invalidArchive : DriveError.invalidCode }
        return output
    }

    struct Writer {
        let file: FileHandle
        let code: String
        private let header: Data
        private var index: UInt64 = 0

        init(file: FileHandle, code: String) throws {
            self.file = file
            self.code = code
            header = try newHeader()
            try file.write(contentsOf: header)
        }

        mutating func write(_ data: Data, as kind: Kind) throws {
            try Task.checkCancellation()
            let sealed = try transform(open: false, code: code, header: header, index: index, kind: kind, input: data)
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

    struct Position: Sendable {
        let offset: UInt64
        let index: UInt64

        func after(contentSize: Int) -> Position {
            Position(offset: offset + UInt64(4 + overhead + contentSize), index: index + 1)
        }
    }

    struct Reader {
        let file: FileHandle
        let code: String
        let header: Data
        private var index: UInt64 = 0

        init(file: FileHandle, code: String) throws {
            self.file = file
            self.code = code
            guard let header = try file.read(upToCount: 24), header.count == 24, header.starts(with: magic) else {
                throw DriveError.unsupportedArchive
            }
            self.header = header
        }

        func position() throws -> Position {
            try Position(offset: file.offset(), index: index)
        }

        mutating func readContent(at position: Position, size: Int) throws -> Data {
            try file.seek(toOffset: position.offset)
            index = position.index
            return try read(.content, expected: size)
        }

        mutating func read(_ kind: Kind, expected: Int? = nil) throws -> Data {
            try Task.checkCancellation()
            guard let prefix = try file.read(upToCount: 4), prefix.count == 4 else { throw DriveError.invalidArchive }
            let count = prefix.reduce(0) { ($0 << 8) | Int($1) }
            guard (overhead + 1...maximum + overhead).contains(count),
                  expected == nil || expected == count - overhead,
                  let bytes = try file.read(upToCount: count), bytes.count == count else { throw DriveError.invalidArchive }
            let data = try transform(open: true, code: code, header: header, index: index, kind: kind, input: bytes)
            index += 1
            return data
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
