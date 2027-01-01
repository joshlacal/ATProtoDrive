import Foundation
import DriveCore

/// Models a 40-character Labyrinth v2 recovery code as an 8x5 segmented grid
/// while preserving exact round-trip compatibility with the 49-byte 10x4
/// space-grouped format produced by `atd_labyrinth_generate`.
struct LabyrinthRecoveryCode: Equatable, Sendable {
    static let segmentCount = 8
    static let segmentLength = 5
    static let totalCharacterCount = segmentCount * segmentLength
    static let canonicalGroupLength = 4

    enum ValidationIssue: Equatable, Sendable {
        case invalidCharacters(segment: Int, characters: String)
        case tooLong(droppedCount: Int)
        case malformedImport
        case catbirdChatCode

        var message: String {
            switch self {
            case .invalidCharacters(let segment, let characters):
                let sample = String(characters.prefix(4))
                return "Group \(segment + 1) only accepts letters A–Z and digits 0–9 (ignored “\(sample)”)."
            case .tooLong(let droppedCount):
                let unit = droppedCount == 1 ? "character" : "characters"
                return "Recovery codes are 40 characters long; \(droppedCount) extra \(unit) were ignored."
            case .malformedImport:
                return "No valid 40-character Labyrinth recovery code was found in that file."
            case .catbirdChatCode:
                return LabyrinthRecoveryCard.catbirdChatMessage
            }
        }
    }

    struct EditResult: Equatable, Sendable {
        let nextFocusSegment: Int?
        let issue: ValidationIssue?
    }

    private(set) var segments: [String]

    init(segments: [String] = Array(repeating: "", count: segmentCount)) {
        var normalized = Array(repeating: "", count: Self.segmentCount)
        for index in 0..<min(segments.count, Self.segmentCount) {
            normalized[index] = String(
                segments[index]
                    .uppercased()
                    .filter(Self.isAllowedCharacter)
                    .prefix(Self.segmentLength)
            )
        }
        self.segments = normalized
    }

    /// Returns `true` for ASCII uppercase letters A–Z and digits 0–9.
    static func isAllowedCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first,
              character.unicodeScalars.count == 1
        else { return false }
        let value = scalar.value
        return (0x30...0x39).contains(value) || (0x41...0x5A).contains(value)
    }

    /// Returns `true` for whitespace and hyphen-like separators stripped during paste/edit.
    static func isSeparatorCharacter(_ character: Character) -> Bool {
        if character.isWhitespace || character.isNewline { return true }
        return character == "-" || character == "–" || character == "—" || character == "\u{2011}"
    }

    var enteredCharacterCount: Int {
        segments.reduce(0) { $0 + $1.count }
    }

    var isEmpty: Bool {
        enteredCharacterCount == 0
    }

    var isComplete: Bool {
        segments.count == Self.segmentCount && segments.allSatisfy { $0.count == Self.segmentLength }
    }

    var isValid: Bool {
        isComplete && segments.allSatisfy { $0.allSatisfy(Self.isAllowedCharacter) }
    }

    /// Concatenated 40 uppercase characters with no separators.
    var rawCode: String {
        segments.joined()
    }

    /// 8x5 hyphenated display format (`XXXXX-XXXXX-...-XXXXX`, 47 bytes when complete).
    var groupedHyphenated: String {
        segments.filter { !$0.isEmpty }.joined(separator: "-")
    }

    /// Canonical 49-byte 10x4 space-grouped format matching `atd_labyrinth_generate`.
    var canonicalV2Code: String {
        let chars = Array(rawCode)
        guard !chars.isEmpty else { return "" }
        var groups: [String] = []
        groups.reserveCapacity((chars.count + Self.canonicalGroupLength - 1) / Self.canonicalGroupLength)
        for offset in stride(from: 0, to: chars.count, by: Self.canonicalGroupLength) {
            let end = min(offset + Self.canonicalGroupLength, chars.count)
            groups.append(String(chars[offset..<end]))
        }
        return groups.joined(separator: " ")
    }

    func segment(at index: Int) -> String {
        guard segments.indices.contains(index) else { return "" }
        return segments[index]
    }

    func isSegmentComplete(at index: Int) -> Bool {
        let value = segment(at: index)
        return value.count == Self.segmentLength && value.allSatisfy(Self.isAllowedCharacter)
    }

    mutating func clear() {
        segments = Array(repeating: "", count: Self.segmentCount)
    }

    /// Parses a complete 40-character recovery code from 49-byte 10x4 space-grouped,
    /// 47-byte 8x5 hyphen-grouped, or contiguous input.
    static func parse(_ raw: String) -> LabyrinthRecoveryCode? {
        var cleaned: [Character] = []
        cleaned.reserveCapacity(totalCharacterCount)
        for char in raw.uppercased() {
            if isSeparatorCharacter(char) { continue }
            guard isAllowedCharacter(char) else { return nil }
            cleaned.append(char)
        }
        guard cleaned.count == totalCharacterCount else { return nil }
        var segments: [String] = []
        segments.reserveCapacity(segmentCount)
        for index in 0..<segmentCount {
            let start = index * segmentLength
            segments.append(String(cleaned[start..<(start + segmentLength)]))
        }
        return LabyrinthRecoveryCode(segments: segments)
    }

    /// Extracts a 40-character Labyrinth recovery code from a saved recovery card
    /// or recovery-kit text file. Requires a recognized grouped (`8x5` or `10x4`)
    /// or contiguous 40-character token so prose headers (whose letters may happen
    /// to sum to 40 characters) are never mistaken for a recovery code.
    static func extract(fromFileContents contents: String) -> LabyrinthRecoveryCode? {
        for rawLine in contents.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if let matched = matchGroupedCode(in: line) {
                return matched
            }
        }

        return matchGroupedCode(in: contents)
    }

    private static func matchGroupedCode(in text: String) -> LabyrinthRecoveryCode? {
        // Match 8x5 hyphen/space grouped, 10x4 space/hyphen grouped, or contiguous 40-char codes.
        let patterns = [
            #"(?i)\b(?:[A-Z0-9]{5}[\s\-–—]+){7}[A-Z0-9]{5}\b"#,
            #"(?i)\b(?:[A-Z0-9]{4}[\s\-–—]+){9}[A-Z0-9]{4}\b"#,
            #"(?i)\b[A-Z0-9]{40}\b"#,
        ]
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: text, range: nsRange)
            for match in matches {
                guard let range = Range(match.range, in: text),
                      let parsed = parse(String(text[range]))
                else { continue }
                return parsed
            }
        }
        return nil
    }

    /// Applies user typing or pasting into `segmentIndex`, normalizing case,
    /// stripping separators, distributing multi-segment pastes across boxes,
    /// and reporting inline format issues.
    @discardableResult
    mutating func applyEdit(_ raw: String, at segmentIndex: Int) -> EditResult {
        guard segments.indices.contains(segmentIndex) else {
            return EditResult(nextFocusSegment: nil, issue: nil)
        }

        if LabyrinthRecoveryCard.isCatbirdChat(raw) {
            return EditResult(nextFocusSegment: segmentIndex, issue: .catbirdChatCode)
        }

        // Full-code paste into any segment replaces all 8 segments cleanly.
        if raw.count >= Self.totalCharacterCount, let full = Self.extract(fromFileContents: raw) {
            self = full
            return EditResult(nextFocusSegment: Self.segmentCount - 1, issue: nil)
        }

        var validChars: [Character] = []
        var invalidChars: [Character] = []
        for char in raw.uppercased() {
            if Self.isSeparatorCharacter(char) { continue }
            if Self.isAllowedCharacter(char) {
                validChars.append(char)
            } else {
                invalidChars.append(char)
            }
        }

        // If the user pasted a full 40-char string with stray punctuation or into a non-zero box,
        // distribute from box 0 when it fills the entire code.
        let isMultiSegmentInput = validChars.count > Self.segmentLength
        let startIndex = (validChars.count >= Self.totalCharacterCount) ? 0 : segmentIndex

        if startIndex == 0 && validChars.count >= Self.totalCharacterCount {
            let overflow = validChars.count - Self.totalCharacterCount
            for idx in 0..<Self.segmentCount {
                let offset = idx * Self.segmentLength
                segments[idx] = String(validChars[offset..<(offset + Self.segmentLength)])
            }
            let issue: ValidationIssue? = if !invalidChars.isEmpty {
                .invalidCharacters(segment: segmentIndex, characters: String(invalidChars))
            } else if overflow > 0 {
                .tooLong(droppedCount: overflow)
            } else {
                nil
            }
            return EditResult(nextFocusSegment: Self.segmentCount - 1, issue: issue)
        }

        if !isMultiSegmentInput {
            let previous = segments[segmentIndex]
            let updated = String(validChars)
            segments[segmentIndex] = updated
            let nextFocus: Int?
            if updated.count == Self.segmentLength && updated != previous && segmentIndex + 1 < Self.segmentCount {
                nextFocus = segmentIndex + 1
            } else {
                nextFocus = segmentIndex
            }
            let issue: ValidationIssue? = invalidChars.isEmpty
                ? nil
                : .invalidCharacters(segment: segmentIndex, characters: String(invalidChars))
            return EditResult(nextFocusSegment: nextFocus, issue: issue)
        }

        // Distribute multi-segment paste/spillover starting at `segmentIndex`.
        var cursor = 0
        var lastTouched = segmentIndex
        for idx in segmentIndex..<Self.segmentCount {
            guard cursor < validChars.count else { break }
            let end = min(cursor + Self.segmentLength, validChars.count)
            segments[idx] = String(validChars[cursor..<end])
            cursor = end
            lastTouched = idx
        }
        let dropped = validChars.count - cursor
        let nextFocus: Int
        if segments[lastTouched].count == Self.segmentLength && lastTouched + 1 < Self.segmentCount {
            nextFocus = lastTouched + 1
        } else {
            nextFocus = lastTouched
        }
        let issue: ValidationIssue? = if !invalidChars.isEmpty {
            .invalidCharacters(segment: segmentIndex, characters: String(invalidChars))
        } else if dropped > 0 {
            .tooLong(droppedCount: dropped)
        } else {
            nil
        }
        return EditResult(nextFocusSegment: nextFocus, issue: issue)
    }

    /// When the user presses Backspace inside an empty segment, moves focus to the
    /// preceding segment and removes its trailing character if present.
    @discardableResult
    mutating func handleBackwardDeleteFromEmptySegment(at segmentIndex: Int) -> Int? {
        guard segmentIndex > 0,
              segments.indices.contains(segmentIndex),
              segments[segmentIndex].isEmpty
        else { return nil }
        let previous = segmentIndex - 1
        if !segments[previous].isEmpty {
            segments[previous].removeLast()
        }
        return previous
    }

    /// Formats a clean, printable/exportable plain-text Labyrinth recovery card
    /// for either a live My Drive Space or an offline `.atdlock` encrypted backup.
    static func formatRecoveryCardText(
        code: LabyrinthRecoveryCode,
        accountHandle: String? = nil,
        spaceURI: String? = nil,
        archiveFilename: String? = nil
    ) -> String {
        let row1 = (0..<4).map { code.segment(at: $0) }.joined(separator: "-")
        let row2 = (4..<8).map { code.segment(at: $0) }.joined(separator: "-")
        let trimmedArchive = archiveFilename?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isArchive = trimmedArchive.map { !$0.isEmpty } ?? false
        var lines: [String] = isArchive
            ? [
                "ATProtoDrive — Labyrinth Encrypted Backup Recovery Card",
                "=======================================================",
                "",
            ]
            : [
                "ATProtoDrive — Labyrinth My Drive Recovery Card",
                "================================================",
                "",
            ]
        if let trimmedArchive, !trimmedArchive.isEmpty {
            lines.append("Backup:  \(trimmedArchive)")
        }
        if let accountHandle, !accountHandle.isEmpty {
            lines.append("Account: \(accountHandle)")
        }
        if let spaceURI, !spaceURI.isEmpty {
            lines.append("Space:   \(spaceURI)")
        }
        lines.append("Suite:   \(DriveSpaceVaultDescriptor.suiteName)")
        lines.append("")
        lines.append("40-Character Recovery Code (8x5):")
        lines.append(code.groupedHyphenated)
        lines.append("")
        lines.append("Groups 1–4: \(row1)")
        lines.append("Groups 5–8: \(row2)")
        lines.append("")
        if isArchive {
            lines.append("Keep this recovery card somewhere separate and safe from the .atdlock file.")
            lines.append("ATProtoDrive cannot open this encrypted backup if this code is lost.")
        } else {
            lines.append("Keep this recovery card somewhere separate and safe.")
            lines.append("ATProtoDrive cannot recover your encrypted My Drive if this code is lost.")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Two-segment confirmation challenge presented during Labyrinth setup and
/// encryption upgrade so the user verifies two prompted groups from their
/// generated recovery card before creating or encrypting the vault.
struct LabyrinthRecoveryVerificationChallenge: Equatable, Sendable {
    let firstIndex: Int
    let secondIndex: Int
    let expectedFirst: String
    let expectedSecond: String

    init?(code: LabyrinthRecoveryCode) {
        guard code.isValid else { return nil }
        // Deterministically pick one segment from row 1 (0...3) and one from row 2 (4...7)
        // based on the code's bytes so the challenge is stable while the card is displayed.
        let bytes = Array(code.rawCode.utf8)
        let firstSeed = bytes.prefix(20).reduce(0) { ($0 &+ Int($1)) }
        let secondSeed = bytes.suffix(20).reduce(0) { ($0 &+ Int($1)) }
        let first = firstSeed % 4
        let second = 4 + (secondSeed % 4)
        self.firstIndex = first
        self.secondIndex = second
        self.expectedFirst = code.segment(at: first)
        self.expectedSecond = code.segment(at: second)
    }

    init(firstIndex: Int, secondIndex: Int, code: LabyrinthRecoveryCode) {
        self.firstIndex = firstIndex
        self.secondIndex = secondIndex
        self.expectedFirst = code.segment(at: firstIndex)
        self.expectedSecond = code.segment(at: secondIndex)
    }

    var promptedIndices: Set<Int> {
        [firstIndex, secondIndex]
    }

    static func normalizeAnswer(_ raw: String) -> String {
        String(
            raw.uppercased()
                .filter(LabyrinthRecoveryCode.isAllowedCharacter)
                .prefix(LabyrinthRecoveryCode.segmentLength)
        )
    }

    func matchesFirst(_ raw: String) -> Bool {
        Self.normalizeAnswer(raw) == expectedFirst
    }

    func matchesSecond(_ raw: String) -> Bool {
        Self.normalizeAnswer(raw) == expectedSecond
    }

    func isSatisfied(first: String, second: String) -> Bool {
        matchesFirst(first) && matchesSecond(second)
    }
}

/// What a saved recovery card says about itself, so an import can tell when the
/// code belongs to something other than what is being opened.
struct LabyrinthRecoveryCard: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case drive
        case backup(name: String)
        case catbirdChat
        case unlabeled
    }

    enum Destination: Equatable, Sendable {
        case drive(handle: String?, spaceURI: String?)
        case backup
    }

    let code: LabyrinthRecoveryCode
    let kind: Kind
    let accountHandle: String?
    let spaceURI: String?

    static func parse(_ contents: String) -> LabyrinthRecoveryCard? {
        guard let code = LabyrinthRecoveryCode.extract(fromFileContents: contents) else { return nil }
        let lines = contents.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        func value(_ label: String) -> String? {
            guard let line = lines.first(where: { $0.hasPrefix(label) }) else { return nil }
            let value = line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        let backup = value("Backup:")
        let kind: Kind = if isCatbirdChat(contents) {
            .catbirdChat
        } else if let backup {
            .backup(name: backup)
        } else if lines.contains(where: { $0.hasPrefix("ATProtoDrive") && $0.hasSuffix("Recovery Card") }) {
            .drive
        } else {
            .unlabeled
        }
        return Self(code: code, kind: kind, accountHandle: value("Account:"), spaceURI: value("Space:"))
    }

    static let catbirdChatMessage =
        "That code is for Catbird encrypted chat, so it can’t open drives or backups here. Choose the recovery card you saved from ATProtoDrive."

    /// Chat codes share the drive format, so only the heading Catbird writes tells them apart.
    static func isCatbirdChat(_ contents: String) -> Bool {
        contents.localizedCaseInsensitiveContains("Catbird Encrypted Chat Recovery Code")
    }

    /// Why this card's code belongs to something else, or nil when nothing on the card says so.
    func mismatch(with destination: Destination) -> String? {
        if kind == .catbirdChat { return Self.catbirdChatMessage }
        guard case .drive(let handle, let openSpace) = destination else { return nil }
        if case .backup(let name) = kind {
            return "This card is for the backup “\(name)”, not for this drive."
        }
        // The drive's address outlives a change of handle, so it decides when both are known.
        if let spaceURI, let openSpace, !openSpace.isEmpty {
            return spaceURI == openSpace ? nil : "This card is for a different drive\(accountHandle.map { " (\($0))" } ?? "")."
        }
        guard let saved = accountHandle.map(Self.normalizedHandle), let handle,
              saved != Self.normalizedHandle(handle)
        else { return nil }
        return "This card is for \(saved), but this drive belongs to \(Self.normalizedHandle(handle))."
    }

    private static func normalizedHandle(_ handle: String) -> String {
        (handle.hasPrefix("@") ? String(handle.dropFirst()) : handle).lowercased()
    }
}
