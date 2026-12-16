import Foundation
import Petrel

public enum BlobReferenceScanner {
    public static func scan(
        value: ATProtocolUnknown,
        record: RecordLocator
    ) throws -> [BlobReferenceOccurrence] {
        var result: [BlobReferenceOccurrence] = []
        walk(try value.toData(), pointer: "", record: record, into: &result)
        return result
    }

    private static func escape(_ key: String) -> String {
        key.replacingOccurrences(of: "~", with: "~0")
            .replacingOccurrences(of: "/", with: "~1")
    }

    private static func walk(
        _ value: ATProtoData,
        pointer: String,
        record: RecordLocator,
        into result: inout [BlobReferenceOccurrence]
    ) {
        switch value {
        case .object(let fields):
            if let occurrence = occurrence(fields: fields, pointer: pointer, record: record) {
                result.append(occurrence)
            }
            for key in fields.keys.sorted() {
                guard let child = fields[key] else { continue }
                walk(child, pointer: "\(pointer)/\(escape(key))", record: record, into: &result)
            }
        case .array(let values):
            for (index, child) in values.enumerated() {
                walk(child, pointer: "\(pointer)/\(index)", record: record, into: &result)
            }
        default:
            break
        }
    }

    private static func occurrence(
        fields: [String: ATProtoData],
        pointer: String,
        record: RecordLocator
    ) -> BlobReferenceOccurrence? {
        let isBlob = fields["$type"].map { $0 == .string("blob") } == true
        guard isBlob else { return nil }
        let cid: String?
        switch fields["ref"] {
        case .link(let link):
            cid = link.cid.description
        case .object(let object):
            if case .string(let value)? = object["$link"] {
                cid = value
            } else {
                cid = nil
            }
        default:
            cid = nil
        }
        guard let cid else { return nil }
        let mimeType: String?
        if case .string(let value)? = fields["mimeType"] { mimeType = value } else { mimeType = nil }
        let declaredSize: Int?
        if case .integer(let value)? = fields["size"] { declaredSize = value } else { declaredSize = nil }
        return BlobReferenceOccurrence(
            blob: BlobLocator(scope: record.scope, cid: cid),
            record: record,
            jsonPointer: pointer,
            mimeType: mimeType,
            declaredSize: declaredSize
        )
    }
}
