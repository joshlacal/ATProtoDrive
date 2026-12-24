import Foundation

// Run each half against its own version of Petrel. Only HTTP request/response
// bytes cross this pipe. Signing keys and bearer tokens stay in the test server.
struct DriveRequest: Codable {
    let owner: Bool
    let uri: String
    let body: Data?
    /// JSON when absent.
    var contentType: String?
}

/// One request the server handled, for checking how many the app sends.
struct DriveReceived: Codable {
    /// Not a server path. The test answers it with what came in since it was last asked.
    static let uri = "/received"
    let method: String
    let bytes: Int
}

struct DriveResponse: Codable {
    let status: Int
    let body: Data
}

enum DrivePipe {
    enum Failure: Error { case incomplete }

    static func write(_ message: some Encodable, to pipe: FileHandle) throws {
        let payload = try JSONEncoder().encode(message)
        var length = UInt32(payload.count).bigEndian
        try withUnsafeBytes(of: &length) { try pipe.write(contentsOf: $0) }
        try pipe.write(contentsOf: payload)
    }

    static func read<T: Decodable>(_ type: T.Type, from pipe: FileHandle) throws -> T? {
        guard let start = try pipe.read(upToCount: 1), !start.isEmpty else { return nil }
        func bytes(_ count: Int) throws -> Data {
            var result = Data()
            while result.count < count {
                guard let part = try pipe.read(upToCount: count - result.count), !part.isEmpty else { throw Failure.incomplete }
                result.append(part)
            }
            return result
        }
        let size = (try start + bytes(3)).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...8_388_608).contains(size) else { throw Failure.incomplete }
        return try JSONDecoder().decode(T.self, from: bytes(size))
    }
}
