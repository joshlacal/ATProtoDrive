import Foundation

// Run each half against its own version of Petrel. Only HTTP request/response
// bytes cross this pipe. Signing keys and bearer tokens stay in the test server.
public struct DriveRequest: Codable, Sendable {
    public let owner: Bool
    public let uri: String
    public let body: Data?
    /// JSON when absent.
    public var contentType: String?

    public init(owner: Bool, uri: String, body: Data?, contentType: String? = nil) {
        self.owner = owner
        self.uri = uri
        self.body = body
        self.contentType = contentType
    }
}

/// One request the server handled, for checking how many the app sends.
public struct DriveReceived: Codable, Sendable {
    /// Not a server path. The test answers it with what came in since it was last asked.
    public static let uri = "/received"
    public let method: String
    public let bytes: Int

    public init(method: String, bytes: Int) {
        self.method = method
        self.bytes = bytes
    }
}

public struct DriveResponse: Codable, Sendable {
    public let status: Int
    public let body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }
}

public enum DrivePipe {
    public enum Failure: Error, Sendable { case incomplete }

    public static func write(_ message: some Encodable, to pipe: FileHandle) throws {
        let payload = try JSONEncoder().encode(message)
        var length = UInt32(payload.count).bigEndian
        try withUnsafeBytes(of: &length) { try pipe.write(contentsOf: $0) }
        try pipe.write(contentsOf: payload)
    }

    public static func read<T: Decodable>(_ type: T.Type, from pipe: FileHandle) throws -> T? {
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
