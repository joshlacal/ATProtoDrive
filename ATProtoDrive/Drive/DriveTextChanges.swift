import Foundation

/// Read-only line comparison for two small, verified local documents.
/// Both byte offsets and line endings matter. A canonically equivalent spelling
/// can still change the file that would be restored.
struct DriveTextChanges: Sendable {
    enum Failure: Error, Equatable {
        case unavailable
        case tooComplex
    }

    struct Row: Identifiable, Sendable {
        let id: Int
        let previousLine: Int?
        let currentLine: Int?
        let text: String
        let ending: String

        fileprivate(set) var endingChanged = false
        fileprivate(set) var alternateSpelling: String?

        var endingName: String {
            switch ending {
            case "\r\n": return "Carriage return and line feed"
            case "\n": return "Line feed"
            case "\r": return "Carriage return"
            case "\u{000B}": return "Vertical tab"
            case "\u{000C}": return "Form feed"
            case "\u{0085}": return "Next line"
            case "\u{2028}": return "Line separator"
            case "\u{2029}": return "Paragraph separator"
            default: return "No line ending"
            }
        }

        var annotation: String? {
            let parts = [endingChanged ? endingName : nil, alternateSpelling].compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        var added: Bool { previousLine == nil }
        var removed: Bool { currentLine == nil }
        var changed: Bool { added || removed }

        func display(showWhitespace: Bool) -> String {
            guard showWhitespace else { return text.isEmpty ? " " : text }
            var visible = ""
            for scalar in text.unicodeScalars {
                switch scalar {
                case " ": visible += "·"
                case "\t": visible += "→"
                case "\u{00A0}": visible += "⍽"
                default:
                    if scalar.properties.isWhitespace {
                        visible += String(format: "⟨U+%04X⟩", scalar.value)
                    } else {
                        visible.unicodeScalars.append(scalar)
                    }
                }
            }
            switch ending {
            case "\n": return visible + "↵"
            case "\r\n": return visible + "␍↵"
            case "\r": return visible + "␍"
            case "\u{000B}": return visible + "␋"
            case "\u{000C}": return visible + "␌"
            case "\u{0085}": return visible + "⟨NEL⟩"
            case "\u{2028}": return visible + "␤"
            case "\u{2029}": return visible + "¶"
            default: return visible
            }
        }
    }

    let rows: [Row]
    let insertions: Int
    let removals: Int
    let changedBlocks: [Int]
    let whitespaceOnly: Bool
    let hasSpacingEdits: Bool

    /// Pair lines within a single edit, never across unchanged context. Grouping
    /// uses Swift's canonical text equality, while the actual diff uses exact bytes.
    private static func explainHiddenChanges(in rows: inout [Row], blocks: [Int]) -> Bool {
        var spacing = false
        for start in blocks {
            let changed = rows.indices[start...].prefix { rows[$0].changed }
            let groups = Dictionary(grouping: changed) { index in
                rows[index].text.filter { !$0.isWhitespace }
            }
            for group in groups.values {
                let removed = group.filter { rows[$0].removed }
                let added = group.filter { rows[$0].added }
                for (left, right) in zip(removed, added) {
                    let old = rows[left]
                    let new = rows[right]
                    if old.ending != new.ending {
                        rows[left].endingChanged = true
                        rows[right].endingChanged = true
                    }
                    if old.text != new.text { spacing = true }
                    // Spacing and the scalar spelling of a letter may both change.
                    let oldLetters = old.text.unicodeScalars.lazy.filter { !$0.properties.isWhitespace }
                    let newLetters = new.text.unicodeScalars.lazy.filter { !$0.properties.isWhitespace }
                    if let different = zip(oldLetters, newLetters).first(where: { $0 != $1 }) {
                        rows[left].alternateSpelling = String(format: "U+%04X", different.0.value)
                        rows[right].alternateSpelling = String(format: "U+%04X", different.1.value)
                    }
                }
            }
        }
        return spacing
    }

    /// Limit both the longest line rendered by Text and the worst case for
    /// CollectionDifference. Never compare only a prefix when either bound fails.
    private static func lines(_ text: String) throws -> [Data] {
        guard text.utf8.count <= DriveTextPreview.maximumBytes else { throw Failure.tooComplex }
        var result = [Data]()
        var start = text.startIndex
        func addLine(until end: String.Index) throws {
            let line = text[start..<end]
            guard result.count < 1_024, line.unicodeScalars.count <= 2_048 else { throw Failure.tooComplex }
            result.append(Data(line.utf8))
            start = end
        }
        for index in text.indices where text[index].isNewline {
            try addLine(until: text.index(after: index))
        }
        if start < text.endIndex { try addLine(until: text.endIndex) }
        return result
    }

    static func load(disk: DiskDriveStorage, previous: DriveVersion, current: DriveVersion) async throws -> Self {
        try Task.checkCancellation()
        guard let old = await disk.inspectorDocument(previous),
              let new = await disk.inspectorDocument(current) else { throw Failure.unavailable }
        try Task.checkCancellation()
        return try Self(previous: old, current: new)
    }

    init(previous: String, current: String) throws {
        let old = try Self.lines(previous)
        let new = try Self.lines(current)
        let changes = new.difference(from: old)
        var removed = Set<Int>()
        var added = Set<Int>()
        for change in changes {
            switch change {
            case .insert(let index, _, _): added.insert(index)
            case .remove(let index, _, _): removed.insert(index)
            }
        }
        var rows = [Row]()
        var blocks = [Int]()
        var left = 0
        var right = 0
        func append(_ data: Data, previousLine: Int?, currentLine: Int?) {
            var text = String(decoding: data, as: UTF8.self)
            let ending = text.last?.isNewline == true ? String(text.removeLast()) : ""
            let row = Row(id: rows.count, previousLine: previousLine, currentLine: currentLine,
                          text: text, ending: ending)
            if row.changed && rows.last?.changed != true { blocks.append(row.id) }
            rows.append(row)
        }
        while left < old.count || right < new.count {
            try Task.checkCancellation()
            if removed.contains(left) {
                append(old[left], previousLine: left + 1, currentLine: nil)
                left += 1
            } else if added.contains(right) {
                append(new[right], previousLine: nil, currentLine: right + 1)
                right += 1
            } else {
                guard left < old.count, right < new.count, old[left] == new[right] else { throw Failure.unavailable }
                append(old[left], previousLine: left + 1, currentLine: right + 1)
                left += 1
                right += 1
            }
        }
        hasSpacingEdits = Self.explainHiddenChanges(in: &rows, blocks: blocks)
        self.rows = rows
        insertions = added.count
        removals = removed.count
        changedBlocks = blocks
        whitespaceOnly = !blocks.isEmpty && previous.unicodeScalars.lazy.filter { !$0.properties.isWhitespace }
            .elementsEqual(current.unicodeScalars.lazy.filter { !$0.properties.isWhitespace })
    }
}
