import DriveCore
#if DEBUG
    import Foundation

    /// A temporary, fully editable disk library for exercising the normal file and backup paths.
    enum DriveSample {
        static func seed(_ disk: DiskDriveStorage) async throws {
            guard try await disk.load().revision == 0 else { return }
            var catalog = DriveCatalog()
            let now = Date()
            let project = try catalog.createFolder(named: "Design", parent: nil)
            let travel = try catalog.createFolder(named: "Field recordings", parent: nil)
            _ = try catalog.createFolder(named: "Receipts", parent: nil)
            _ = try catalog.createFolder(named: "Sketches", parent: project)
            let old = try catalog.createFolder(named: "Old drafts", parent: nil)
            try catalog.trash([old])
            try catalog.star([project], value: true)
            let entries: [(String, String, UUID?)] = [
                ("Reading list.md", "# Reading list\n\n- The Living Mountain\n- The Peregrine\n- Wintering\n", nil),
                ("Trip budget.csv", "Item,Estimate,Actual\nTrain,84,76\nCampsite,40,40\nCoffee,12,9\n", nil),
                ("Project brief.txt", "North Atlantic field guide\n\nFirst review on Thursday\nShare a copy with the field team.\n\n1. Sandpipers\n2. Gulls\n3. Puffins\n", nil),
                ("Site outline.md", "# Field guide\n\n## Places\n\n## Species\n\n## Sources", project),
                ("August checklist.txt", "Pack spare batteries, a windscreen and a notebook.\n", travel),
                ("Color reference.txt", "Midnight blue, cedar green, sunrise yellow", project)
            ]
            for (index, entry) in entries.enumerated() {
                let bytes = Data(entry.1.utf8)
                let key = try await disk.store(bytes)
                let date = now.addingTimeInterval(-TimeInterval(5400 * (index + 1)))
                let current = DriveVersion(date: date, size: Int64(bytes.count), blocks: [key])
                var versions = [current]
                if index == 2 {
                    let drafts = [
                        "North Atlantic field guide\n\nFirst review on Friday\nShare a copy with the field team.\n\n1. Sandpipers\n2. Gulls",
                        "Field notes\n\nFirst review on Monday\n"
                    ]
                    for (days, draft) in drafts.enumerated() {
                        let data = Data(draft.utf8)
                        let key = try await disk.store(data)
                        let made = date.addingTimeInterval(-86400 * Double(days + 1))
                        versions.insert(DriveVersion(date: made, size: Int64(data.count), blocks: [key]), at: 0)
                    }
                }
                let item = DriveItem(parent: entry.2, name: entry.0, kind: .file, date: date, versions: versions)
                try catalog.insert(item)
                if index == 0 { try catalog.star([item.id], value: true) }
            }
            do { _ = try await disk.save(catalog, replacing: DriveCatalog(), from: disk) } catch DriveError.conflict { /* A second sample window seeded first. */ }
        }
    }
#endif
