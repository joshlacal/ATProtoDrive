import Foundation
import Petrel

public enum BrowserFailure: Error, LocalizedError, Equatable, Sendable {
    case offline
    case rateLimited(retryAfter: Date?)
    case authorizationRefused
    case notFound(resource: String)
    case http(endpoint: String, statusCode: Int)
    case decodeFailure(endpoint: String, statusCode: Int)
    case invalidIdentifier(String)
    case identityMismatch(expected: String, actual: String)
    case invalidDIDDocument(String)
    case unsupported(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .offline:
            return "The network connection is offline."
        case .rateLimited(let retryAfter):
            if let retryAfter {
                return "Rate limited. Please retry after \(retryAfter)."
            }
            return "Rate limited. Please try again later."
        case .authorizationRefused:
            return "Authorization was refused."
        case .notFound(let resource):
            return "Resource not found: \(resource)"
        case .http(let endpoint, let statusCode):
            return "HTTP error \(statusCode) from \(endpoint)"
        case .decodeFailure(let endpoint, let statusCode):
            return "Decode failure from \(endpoint) (status \(statusCode))"
        case .invalidIdentifier(let identifier):
            return "Invalid identifier: \(identifier)"
        case .identityMismatch(let expected, let actual):
            return "Identity mismatch: expected \(expected), got \(actual)"
        case .invalidDIDDocument(let reason):
            return "Invalid DID document: \(reason)"
        case .unsupported(let feature):
            return "Unsupported: \(feature)"
        case .transport(let summary):
            return "Transport error: \(summary)"
        }
    }
}

public extension BrowserFailure {
    static func normalize(_ error: any Error) -> BrowserFailure {
        if let failure = error as? BrowserFailure { return failure }
        if let urlError = error as? URLError {
            if [.notConnectedToInternet, .networkConnectionLost].contains(urlError.code) {
                return .offline
            }
            return .transport("URLError (\(urlError.code.rawValue))")
        }
        if let serverError = error as? any DriveV3ServerError {
            return .transport(formatServerErrorSummary(
                statusCode: serverError.statusCode,
                errorName: serverError.name,
                serverMessage: serverError.serverMessage
            ))
        }
        let nsError = error as NSError
        if !nsError.domain.isEmpty && nsError.domain != "Swift._SwiftError" {
            return .transport("\(nsError.domain) (\(nsError.code))")
        }
        return .transport(String(describing: type(of: error)))
    }

    static func formatServerErrorSummary(
        statusCode: Int,
        errorName: String,
        serverMessage: String?
    ) -> String {
        let trimmedName = errorName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix: String
        if statusCode > 0 && !trimmedName.isEmpty {
            prefix = "HTTP \(statusCode) \(trimmedName)"
        } else if statusCode > 0 {
            prefix = "HTTP \(statusCode)"
        } else if !trimmedName.isEmpty {
            prefix = trimmedName
        } else {
            prefix = "XRPC error"
        }
        if let sanitized = sanitizeServerDetail(serverMessage), !sanitized.isEmpty, sanitized != trimmedName {
            return "\(prefix): \(sanitized)"
        }
        return prefix
    }

    /// Strips URLs, query parameters, credential tokens, file paths, and control characters
    /// from server-provided diagnostic strings so they are safe to display and log.
    static func sanitizeServerDetail(_ raw: String?, maxLength: Int = 180) -> String? {
        guard let raw else { return nil }
        var text = raw
            .components(separatedBy: .controlCharacters)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let redactionPatterns: [(String, String)] = [
            (#"https?://[^\s]+"#, "[redacted-url]"),
            (#"(?i)\b(bearer|dpop)\s+[A-Za-z0-9._~+/=-]+"#, "$1 [redacted]"),
            (#"(?i)\b(token|access_token|refresh_token|authorization|secret|password|key|code)\s*[:=]\s*[^\s,&;]+"#, "$1=[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\b"#, "[redacted-jwt]"),
            (#"\b[A-Z2-7]{5}(?:-[A-Z2-7]{5}){7}\b"#, "[redacted-recovery-code]"),
            (#"(?:/Users/|/Volumes/|/private/var/|~/)[A-Za-z0-9._/\-]+"#, "[redacted-path]")
        ]

        for (pattern, replacement) in redactionPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
            }
        }

        let collapsed = text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return nil }
        if collapsed.count <= maxLength {
            return collapsed
        }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }
}
