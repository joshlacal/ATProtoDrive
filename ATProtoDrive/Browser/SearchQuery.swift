import Foundation

public enum SearchToken: Hashable, Sendable, Identifiable {
    case source(String)
    case account(String)
    case space(String)
    case owner(String)
    case collection(String)
    case kind(String)
    case mimeType(String)
    case transferState(String)
    case verification(String)

    public var id: String {
        switch self {
        case .source(let v): "source:\(v)"
        case .account(let v): "account:\(v)"
        case .space(let v): "space:\(v)"
        case .owner(let v): "owner:\(v)"
        case .collection(let v): "collection:\(v)"
        case .kind(let v): "kind:\(v)"
        case .mimeType(let v): "mime:\(v)"
        case .transferState(let v): "state:\(v)"
        case .verification(let v): "verification:\(v)"
        }
    }
}

public enum SearchSurface: Hashable, Sendable {
    case publicRecord
    case publicBlob
}

enum BlobVerificationFilter: String, CaseIterable, Sendable {
    case notVerified = "not-verified"
    case verified
    case failed

    init(_ state: BlobVerificationState) {
        switch state {
        case .notVerified: self = .notVerified
        case .hashVerified: self = .verified
        case .failed: self = .failed
        }
    }
}

public struct SearchQuery: Hashable, Sendable {
    public var text: String
    public var tokens: [SearchToken]

    public init(text: String = "", tokens: [SearchToken] = []) {
        self.text = text
        self.tokens = tokens
    }

    public var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isEmpty: Bool {
        trimmedText.isEmpty && tokens.isEmpty
    }

    public func unsupportedTokens(for surface: SearchSurface) -> [SearchToken] {
        switch surface {
        case .publicRecord:
            return tokens.filter { token in
                switch token {
                case .collection, .owner:
                    return false
                case .source(let value):
                    return value.caseInsensitiveCompare("public") != .orderedSame
                case .kind(let value):
                    return value.caseInsensitiveCompare("record") != .orderedSame
                case .account:
                    return false
                case .space, .mimeType, .transferState, .verification:
                    return true
                }
            }
        case .publicBlob:
            return tokens.filter { token in
                switch token {
                case .source(let value):
                    return value.caseInsensitiveCompare("public") != .orderedSame
                case .kind(let value):
                    return value.caseInsensitiveCompare("file") != .orderedSame
                case .owner, .mimeType:
                    return false
                case .verification(let value):
                    return BlobVerificationFilter(rawValue: value.lowercased()) == nil
                case .account, .space, .collection, .transferState:
                    return true
                }
            }
        }
    }
}

public extension SearchQuery {
    func matches(record: RecordRow, repository: ResolvedRepository? = nil) -> Bool {
        let needle = trimmedText
        let textMatches = needle.isEmpty || [
            record.collection, record.rkey, record.uri, record.cid, record.json
        ].contains { $0.localizedStandardContains(needle) }
        guard textMatches else { return false }
        return matchesTokens(record: record, repository: repository)
    }

    func matches(item: PublicRecordItem, repository: ResolvedRepository? = nil) -> Bool {
        matches(item: item, repository: repository, normalizedNeedle: trimmedText)
    }

    internal func matches(
        item: PublicRecordItem,
        repository: ResolvedRepository? = nil,
        normalizedNeedle: String
    ) -> Bool {
        guard normalizedNeedle.isEmpty || item.searchableText.localizedStandardContains(normalizedNeedle) else {
            return false
        }
        return matchesTokens(record: item.record, repository: repository)
    }

    private func matchesTokens(record: RecordRow, repository: ResolvedRepository?) -> Bool {
        tokens.allSatisfy { token in
            switch token {
            case .collection(let value):
                return record.collection.caseInsensitiveCompare(value) == .orderedSame
            case .owner(let value):
                let owner: String?
                switch record.origin {
                case .publicRepository(let did): owner = did
                case .space(_, let repoDID): owner = repoDID
                case .unknown: owner = nil
                }
                return owner?.caseInsensitiveCompare(value) == .orderedSame
            case .source(let value):
                return value.caseInsensitiveCompare("public") == .orderedSame
            case .kind(let value):
                return value.caseInsensitiveCompare("record") == .orderedSame
            case .account(let value):
                return repository?.connectedAccountDID?.caseInsensitiveCompare(value) == .orderedSame
            case .space, .mimeType, .transferState, .verification:
                return false
            }
        }
    }

    func matches(blob: BlobDescriptor) -> Bool {
        guard unsupportedTokens(for: .publicBlob).isEmpty else { return false }
        let needle = trimmedText
        let textMatches = needle.isEmpty || [
            blob.locator.cid, blob.suggestedFilename, blob.displayMIMEType, blob.ownerDID
        ].contains { $0.localizedStandardContains(needle) }
        guard textMatches else { return false }
        return tokens.allSatisfy { token in
            switch token {
            case .source(let value):
                return value.caseInsensitiveCompare("public") == .orderedSame
            case .owner(let value):
                return blob.ownerDID.caseInsensitiveCompare(value) == .orderedSame
            case .mimeType(let value):
                return Self.matchesMIMEType(blob.mimeType, filter: value)
            case .kind(let value):
                return value.caseInsensitiveCompare("file") == .orderedSame
            case .verification(let value):
                return value.lowercased() == BlobVerificationFilter(blob.verification).rawValue
            case .account, .space, .collection, .transferState:
                return false
            }
        }
    }

    private static func matchesMIMEType(_ candidate: String?, filter rawFilter: String) -> Bool {
        let filter = rawFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filter.isEmpty,
              let rawMIME = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawMIME.isEmpty else {
            return false
        }
        if filter == "*" || filter == "*/*" {
            return true
        }
        if filter.hasSuffix("/*") {
            let prefix = String(filter.dropLast())
            guard prefix.count > 1 else { return false }
            return rawMIME.lowercased().hasPrefix(prefix.lowercased())
        }
        if !filter.contains(";") {
            let baseMIME = rawMIME.split(separator: ";", maxSplits: 1)
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? rawMIME
            return baseMIME.caseInsensitiveCompare(filter) == .orderedSame
        }
        return rawMIME.caseInsensitiveCompare(filter) == .orderedSame
    }
}

extension SearchQuery {
    /// Keep unsupported and conflicting typed values distinct from an unfiltered search.
    var verificationValues: Set<String> {
        Set(tokens.compactMap {
            guard case .verification(let value) = $0 else { return nil }
            return value.lowercased()
        })
    }
}

public enum SearchQueryParser {
    public static func parse(_ raw: String) -> SearchQuery {
        parse(raw) { _, _ in }
    }

    /// Edit only parsed token ranges. Rebuilding from SearchQuery would lose the
    /// user's quoting, escapes, whitespace and the order of the other terms.
    static func settingVerification(_ filter: BlobVerificationFilter?, in raw: String) -> String {
        let replacement = filter.map { SearchToken.verification($0.rawValue).id }
        var result = ""
        var cursor = raw.startIndex
        _ = parse(raw) { token, range in
            guard case .verification = token else { return }
            result += raw[cursor..<range.lowerBound]
            let isFirst = cursor == raw.startIndex
            cursor = range.upperBound
            if isFirst, let replacement {
                result += replacement
                if cursor < raw.endIndex, !raw[cursor].isWhitespace { result += " " }
            } else if cursor < raw.endIndex, raw[cursor].isWhitespace {
                cursor = raw.index(after: cursor)
            } else if result.last?.isWhitespace == true {
                result.removeLast()
            }
        }
        result += raw[cursor...]
        if cursor == raw.startIndex, let replacement {
            if !raw.isEmpty, raw.last?.isWhitespace != true { result += " " }
            result += replacement
        }
        return result
    }

    private static func parse(_ raw: String, onToken: (SearchToken, Range<String.Index>) -> Void) -> SearchQuery {
        var freeTextParts: [String] = []
        var tokens: [SearchToken] = []

        var index = raw.startIndex

        while index < raw.endIndex {
            if raw[index].isWhitespace {
                index = raw.index(after: index)
                continue
            }

            if let (token, nextIndex) = parseToken(from: raw, startIndex: index) {
                onToken(token, index..<nextIndex)
                tokens.append(token)
                index = nextIndex
            } else {
                let (textChunk, nextIndex) = parseFreeText(from: raw, startIndex: index)
                if !textChunk.isEmpty {
                    freeTextParts.append(textChunk)
                }
                index = nextIndex
            }
        }

        let text = freeTextParts.joined(separator: " ")
        return SearchQuery(text: text, tokens: tokens)
    }

    private static func parseToken(from raw: String, startIndex: String.Index) -> (SearchToken, String.Index)? {
        let prefixes: [(prefix: String, makeToken: (String) -> SearchToken)] = [
            ("source:", { .source($0) }),
            ("account:", { .account($0) }),
            ("space:", { .space($0) }),
            ("owner:", { .owner($0) }),
            ("collection:", { .collection($0) }),
            ("kind:", { .kind($0) }),
            ("mime:", { .mimeType($0) }),
            ("state:", { .transferState($0) }),
            ("verification:", { .verification($0) })
        ]

        for (prefix, makeToken) in prefixes {
            guard let prefixEnd = matchPrefix(prefix, in: raw, from: startIndex) else {
                continue
            }

            var curr = prefixEnd
            if curr < raw.endIndex && raw[curr] == "\"" {
                curr = raw.index(after: curr)
                var parsedValue = ""
                var terminated = false
                while curr < raw.endIndex {
                    let c = raw[curr]
                    if c == "\\" {
                        let next = raw.index(after: curr)
                        if next < raw.endIndex {
                            let escaped = raw[next]
                            if escaped == "\"" || escaped == "\\" {
                                parsedValue.append(escaped)
                                curr = raw.index(after: next)
                                continue
                            } else {
                                parsedValue.append(c)
                                parsedValue.append(escaped)
                                curr = raw.index(after: next)
                                continue
                            }
                        } else {
                            parsedValue.append(c)
                            curr = next
                            break
                        }
                    } else if c == "\"" {
                        terminated = true
                        curr = raw.index(after: curr)
                        break
                    } else {
                        parsedValue.append(c)
                        curr = raw.index(after: curr)
                    }
                }

                if terminated && !parsedValue.isEmpty {
                    return (makeToken(parsedValue), curr)
                } else {
                    return nil
                }
            } else {
                var parsedValue = ""
                while curr < raw.endIndex && !raw[curr].isWhitespace {
                    parsedValue.append(raw[curr])
                    curr = raw.index(after: curr)
                }
                guard !parsedValue.isEmpty else {
                    return nil
                }
                return (makeToken(parsedValue), curr)
            }
        }
        return nil
    }

    private static func matchPrefix(_ prefix: String, in raw: String, from startIndex: String.Index) -> String.Index? {
        var pIdx = prefix.startIndex
        var rIdx = startIndex
        while pIdx < prefix.endIndex && rIdx < raw.endIndex {
            if raw[rIdx].lowercased() != prefix[pIdx].lowercased() {
                return nil
            }
            pIdx = prefix.index(after: pIdx)
            rIdx = raw.index(after: rIdx)
        }
        if pIdx == prefix.endIndex {
            return rIdx
        }
        return nil
    }

    private static func parseFreeText(from raw: String, startIndex: String.Index) -> (String, String.Index) {
        var curr = startIndex
        // A quoted literal can contain words that look like filters. Preserve
        // its exact spelling and never expose the interior to token editing.
        if raw[curr] == "\"" {
            var end = raw.index(after: curr)
            while end < raw.endIndex {
                let character = raw[end]
                end = raw.index(after: end)
                if character == "\"" { return (String(raw[curr..<end]), end) }
                if character == "\\", end < raw.endIndex { end = raw.index(after: end) }
            }
        }
        var text = ""
        while curr < raw.endIndex && !raw[curr].isWhitespace {
            text.append(raw[curr])
            curr = raw.index(after: curr)
        }
        return (text, curr)
    }
}
