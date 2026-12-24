import SwiftUI

/// Logical file sizes in a single validated snapshot. Never infer a server
/// quota or disk use from reachable blocks. A host may retain older records.
struct DriveUsage: Sendable {
    private(set) var currentBytes: Int64 = 0
    private(set) var previousBytes: Int64 = 0
    private(set) var trashBytes: Int64 = 0
    private(set) var fileCount = 0
    private(set) var previousCount = 0
    private(set) var trashCount = 0
    /// Nil when the drive keeps its block lists to itself.
    private(set) var distinctBytes: Int64?
    private(set) var largest: [DriveItem] = []

    var total: Int64 { currentBytes + previousBytes + trashBytes }
    var sharedBytes: Int64? { distinctBytes.map { total - $0 } }

    static func measure(_ catalog: DriveCatalog) async throws -> Self {
        var result = Self()
        let order = DriveOrder(field: .size, order: .reverse)
        for item in catalog.items.values {
            try Task.checkCancellation()
            let trashed = catalog.isTrashed(item)
            if trashed { result.trashCount += 1 }
            guard let current = item.current else { continue }
            if trashed {
                result.trashBytes += item.versions.reduce(0) { $0 + $1.size }
            } else {
                result.fileCount += 1
                result.currentBytes += current.size
                result.previousCount += item.versions.count - 1
                result.previousBytes += item.versions.dropLast().reduce(0) { $0 + $1.size }

                // Retain only the six largest files. Resolve size ties in a
                // stable order even when several folders use the same name.
                if current.size > 0 {
                    let rank = result.largest.firstIndex { other in
                        let comparison = order.compare(item, other)
                        if comparison != .orderedSame { return comparison == .orderedAscending }
                        if item.name != other.name { return item.name < other.name }
                        return item.id.uuidString < other.id.uuidString
                    } ?? result.largest.count
                    if rank < 6 {
                        result.largest.insert(item, at: rank)
                        if result.largest.count > 6 { result.largest.removeLast() }
                    }
                }
            }
        }
        if catalog.isListed { result.distinctBytes = try catalog.blocks().values.reduce(0) { $0 + Int64($1.size) } }
        return result
    }
}

struct DriveUsageSheet: View {
    let catalog: DriveCatalog
    let location: String
    let usage: DriveUsage
    var model: DriveBrowser?
    let reveal: (DriveItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Storage", systemImage: "internaldrive").font(.title2.bold())
                Spacer()
                Text(location).foregroundStyle(.secondary).lineLimit(1)
            }
            report(usage)
            HStack {
                if let model, model.canDelete {
                    Menu("Remove Old Versions") {
                        ForEach([30, 90, 365], id: \.self) { days in
                            let old = model.versions(olderThan: days)
                            Button("Older than \(DriveDeletion.age(days)): \(DriveDeletion.versions(old.count, old.bytes))") {
                                model.deletion = .versions(days: days, count: old.count, bytes: old.bytes)
                            }
                            .disabled(old.count == 0)
                        }
                    }
                    .fixedSize().confirmsDeletion(model)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 524)
    }

    @ViewBuilder private func report(_ usage: DriveUsage) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(size(usage.total)).font(.largeTitle.weight(.semibold)).monospacedDigit()
            Text("including history and Trash").foregroundStyle(.secondary)
        }
        if usage.total > 0 {
            GeometryReader { geometry in
                HStack(spacing: 0) {
                    Color.accentColor.frame(width: geometry.size.width * CGFloat(usage.currentBytes) / CGFloat(usage.total))
                    Color.indigo.frame(width: geometry.size.width * CGFloat(usage.previousBytes) / CGFloat(usage.total))
                    Color.secondary
                }
            }
            .frame(height: 9).clipShape(.capsule).accessibilityHidden(true)
        }
        VStack(spacing: 8) {
            amount("Current files", usage.fileCount, usage.currentBytes, .accentColor)
            amount("Previous versions", usage.previousCount, usage.previousBytes, .indigo)
            amount("Trash, including history", usage.trashCount, usage.trashBytes, .secondary)
        }
        VStack(alignment: .leading, spacing: 4) {
            if let distinct = usage.distinctBytes {
                Text("Unique content  ·  \(size(distinct))").fontWeight(.medium)
            }
            if let shared = usage.sharedBytes, shared > 0 {
                Text("Repeated data counted once  ·  \(size(shared))")
            }
            Text("These totals describe this library. Actual disk use and server quotas can differ. Moving files to Trash keeps their data" + (model?.canDelete == true ? " until you empty it." : "."))
                .foregroundStyle(.secondary)
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading).padding(11)
        .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 9))
        if !usage.largest.isEmpty {
            Text("Largest current files").font(.headline)
            ScrollView {
                VStack(spacing: 9) {
                    ForEach(usage.largest) { item in
                        let parents = catalog.ancestors(of: item).map(\.name)
                        let folder = parents.isEmpty ? location : parents.joined(separator: "  ›  ")
                        HStack(spacing: 10) {
                            DriveIcon(item: item, size: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name).lineLimit(1).truncationMode(.middle)
                                Text(folder).lineLimit(1).truncationMode(.head).font(.caption).foregroundStyle(.secondary)
                            }
                            .help(folder + "  ›  " + item.name)
                            Spacer()
                            Text(item.displaySize).monospacedDigit().foregroundStyle(.secondary)
                            Button {
                                dismiss()
                                reveal(item)
                            } label: { Image(systemName: "arrow.forward.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Show \(item.name) in Folder")
                                .help("Show in Folder")
                        }.frame(height: 34)
                    }
                }.padding(.trailing, 8)
            }.frame(height: CGFloat(min(usage.largest.count, 4)) * 43)
        }
    }

    private func amount(_ label: String, _ count: Int, _ bytes: Int64, _ color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 9, height: 9).accessibilityHidden(true)
            Text(label)
            Text(count, format: .number).foregroundStyle(.secondary)
            Spacer()
            Text(size(bytes)).monospacedDigit().help("\(bytes.formatted()) bytes")
        }.accessibilityElement(children: .combine)
    }

    private func size(_ bytes: Int64) -> String {
        if bytes == 0 { return "0 bytes" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
