import AppKit
import SwiftUI

/// A successful copy lets the user confirm a separate save even after the
/// clipboard changes. Only the button reflects the current clipboard owner.
struct DriveCodeCopyFeedback {
    static let lifetime = 60
    private(set) var generation: Int?
    private(set) var hasCopied = false

    mutating func record(_ changeCount: Int?) {
        generation = changeCount
        hasCopied = changeCount != nil
    }

    mutating func refresh(observing expected: Int, current: Int) {
        if generation == expected, current != expected { generation = nil }
    }
}

struct DriveArchiveSheet: View {
    let source: DriveArchive.Source?
    let library: DriveLibrary
    let store: BackupStore
    let queue: TransferQueue
    var accounts: Set<String> = []
    var isSelection = false
    var attachment: DriveArchive.Attachment?
    var initialURL: URL?
    var onRestoredFiles: (() -> Void)?

    @Environment(AccountStore.self) private var accountStore
    @State private var scratch: URL?

    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var backupName = DriveArchive.Name()
    @State private var phase: DriveArchive.Phase?
    @State private var savedCode = false
    @State private var showCode = false
    @State private var copyFeedback = DriveCodeCopyFeedback()
    @State private var input: URL?
    @State private var hovering = false
    @State private var summary: DriveArchive.Summary?
    @State private var selective = false
    @State private var selection = Set<UUID>()
    @State private var search = ""
    @State private var success: String?
    @State private var output: URL?
    @State private var restoredFiles = false
    @State private var problem: String?
    @State private var job: UUID?
    @State private var task: Task<Void, Never>?

    private var creating: Bool { source != nil }
    private var practiceCode: String? { DriveRecoveryResources.practiceCode(for: input) }
    private var recoveryCode: String { practiceCode ?? code }
    private var reportPhase: DriveArchive.PhaseHandler {
        { @MainActor step in phase = step }
    }
    private var busy: Bool { task != nil || job != nil }
    private var title: String {
        if success != nil { return "Complete" }
        if isSelection { return "Back Up Selection" }
        if practiceCode != nil { return "Practice Restore" }
        return creating ? "Create Encrypted Backup" : "Verify or Restore"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: success == nil ? "lock.shield.fill" : "checkmark.seal.fill")
                    .font(.largeTitle).foregroundStyle(success == nil ? Color.accentColor : Color.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.title2.weight(.semibold))
                    Text("Labyrinth · Offline recovery").foregroundStyle(.secondary)
                }
            }
            // Keep the native sheet at one size when verification reveals the file list.
            // Only the body scrolls, so errors can never hide the actions.
            if let success {
                Spacer()
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.seal").font(.system(size: 52)).foregroundStyle(.green)
                    Text(success).textSelection(.enabled).multilineTextAlignment(.center)
                    if let output {
                        Button("Reveal in Finder", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    }
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let source { creation(source) } else { recovery }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4).padding(.vertical, 3)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled).lineLimit(4) }
            if busy {
                if let id = job, let record = queue.job(id: id) {
                    if let total = record.totalBytes, total > 0 {
                        ProgressView(phase?.rawValue ?? record.title, value: Double(record.bytesCompleted), total: Double(total))
                    } else { ProgressView(phase?.rawValue ?? record.title).controlSize(.small) }
                } else { ProgressView().controlSize(.small) }
            }
            Divider()
            HStack {
                Spacer()
                if success != nil {
                    if restoredFiles, let onRestoredFiles {
                        Button("View Files") { dismiss(); onRestoredFiles() }
                    }
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") {
                        if busy {
                            task?.cancel()
                            if let job { queue.cancel(jobID: job) }
                        } else { dismiss() }
                    }.keyboardShortcut(.cancelAction)
                    if let source {
                        Menu("Other Locations") {
                            Button(library.isSample ? "Backups in Temporary Library" : "Backups on This Mac",
                                   systemImage: "internaldrive") { export(source, local: true) }
                            if accounts.isEmpty && !accountStore.accounts.isEmpty {
                                Section("My Drive") {
                                    ForEach(accountStore.accounts) { account in
                                        Button(account.handle) { exportToDrive(source, account: account) }
                                    }
                                }
                            }
                        }
                        .fixedSize().disabled(!savedCode || code.isEmpty || busy)
                        Button("Save to Folder…") { export(source) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!savedCode || code.isEmpty || busy)
                    } else if let summary {
                        if let catalog = summary.catalog {
                            Button("Save to Finder…") { extract() }
                                .disabled(busy || !canExtract(catalog))
                        }
                        Button(selective ? "Restore Selected" : "Restore to This Mac") { restore() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(busy || (selective && selection.isEmpty))
                    } else {
                        Button("Verify Backup") { verify() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(input == nil || recoveryCode.isEmpty || busy)
                    }
                }
            }
        }
        .padding(22).frame(width: 520, height: creating ? 464 : 548)
        .interactiveDismissDisabled(busy)
        .onAppear {
            if let initialURL, !creating, input == nil { input = initialURL }
            if creating, code.isEmpty {
                do { code = try LabyrinthFrames.generateCode() }
                catch { problem = DriveBrowser.describe(error) }
            }
        }
        .onDisappear {
            task?.cancel()
            code = ""
            if let scratch { try? FileManager.default.removeItem(at: scratch) }
        }
        .task {
            if let attachment, input == nil {
                do {
                    let folder = try DriveArchive.scratchDirectory()
                    scratch = folder
                    input = try await queue.driveOperation("Opening encrypted backup", accounts: accounts, kind: .blobDownload,
                                                           onStart: { job = $0 }) { report in
                        try await attachment.materialize(in: folder, progress: report)
                    }
                } catch { problem = DriveBrowser.describe(error) }
                job = nil
            }
        }
    }

    @ViewBuilder private func creation(_ source: DriveArchive.Source) -> some View {
        switch source {
        case .drive(let catalog, _):
            let count = catalog.items.count
            let quantity = "\(count) \(count == 1 ? "item" : "items")"
            if isSelection {
                Text("Encrypt \(quantity) in your selection, including previous versions and folder contents. Trash and unselected items are excluded.")
            } else {
                Text("Include \(quantity) with file contents, previous versions and Trash. Existing files stay unchanged.")
            }
        case .finder(let urls):
            let label = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : "\(urls.count) selected items"
            Text("Encrypt \(label) directly from Finder, including hidden files inside folders. The originals stay in place. No copy goes into On My Mac.")
                .lineLimit(5).truncationMode(.middle)
        case .repository:
            Text("Create an encrypted copy of these repository records. This leaves the original package unencrypted and does not download referenced files.")
        }
        LabeledContent("Filename") {
            Text(backupName.filename).textSelection(.enabled).font(.callout.monospaced())
        }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Recovery code").font(.headline)
                Spacer()
                Button(showCode ? "Hide" : "Reveal", systemImage: showCode ? "eye.slash" : "eye") { showCode.toggle() }
                Button(copyFeedback.generation == nil ? "Copy" : "Copied", systemImage: "doc.on.doc") { copyCode() }
                    .task(id: copyFeedback.generation) {
                        guard let generation = copyFeedback.generation else { return }
                        // Observe ownership only while the feedback is visible. Expiry
                        // below remains independent of the sheet’s lifetime.
                        while copyFeedback.generation == generation {
                            do { try await Task.sleep(for: .seconds(1)) } catch { return }
                            copyFeedback.refresh(observing: generation, current: NSPasteboard.general.changeCount)
                        }
                    }
            }
            Group {
                if showCode {
                    Text(code).textSelection(.enabled)
                } else {
                    Text(String(repeating: "•••• ", count: 10))
                        .textSelection(.disabled)
                        .accessibilityLabel("Recovery code hidden")
                }
            }
            .font(.body.monospaced())
            .lineSpacing(5).fixedSize(horizontal: false, vertical: true)
            .privacySensitive()
            Text("Drive clears the copied code from the clipboard after \(DriveCodeCopyFeedback.lifetime) seconds.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14).background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 10))
        Text("Save the code under this filename in your password manager. Anyone with the file and the code can open it. Drive cannot replace a lost code.")
            .foregroundStyle(.secondary)
        Toggle("I saved the recovery code separately", isOn: $savedCode)
            .disabled(busy || !(showCode || copyFeedback.hasCopied || savedCode))
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 14) {
            if summary == nil {
                VStack(alignment: .center, spacing: 12) {
                    Image(systemName: attachment == nil ? "doc.badge.arrow.up" : "lock.doc.fill")
                        .font(.system(size: 38)).foregroundStyle(.tint)
                    if let attachment {
                        Text(attachment.name).lineLimit(2).truncationMode(.middle)
                    } else {
                        Text(input?.lastPathComponent ?? "Drop an .atdlock backup here").lineLimit(2).truncationMode(.middle)
                        Button("Choose Backup…", systemImage: "folder") { chooseBackup() }
                    }
                }
                .frame(maxWidth: .infinity).frame(height: 158)
                .background(.quaternary.opacity(0.55), in: .rect(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(hovering ? Color.accentColor : Color.secondary.opacity(0.32),
                                      style: StrokeStyle(lineWidth: 1, dash: [6]))
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !busy, attachment == nil, urls.count == 1, let url = urls.first, DriveArchive.OpenFile(url) != nil else {
                        return false
                    }
                    input = url
                    code = ""
                    problem = nil
                    clearVerification()
                    return true
                } isTargeted: { hovering = $0 && attachment == nil }
                if practiceCode == nil { Text("Recovery code").font(.headline) }
            } else if let attachment {
                Label(attachment.name, systemImage: "lock.doc").lineLimit(1).truncationMode(.middle)
            } else {
                HStack {
                    Button("Choose Backup…", systemImage: "folder") { chooseBackup() }
                    Text(input?.lastPathComponent ?? "No .atdlock file chosen")
                        .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            }
            if practiceCode == nil {
                SecureField("40-character recovery code", text: $code)
                    .textFieldStyle(.roundedBorder).privacySensitive()
                    .onChange(of: code) { clearVerification(); problem = nil }
            }
            if let summary {
                let unit = summary.kind == .drive ? "item" : "record"
                Label("Verified  ·  \(summary.count) \(unit)\(summary.count == 1 ? "" : "s")",
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if let catalog = summary.catalog {
                    Toggle("Choose files and folders", isOn: $selective)
                    if selective { recoveryList(catalog) }
                    Text("Restore adds files, versions and Trash to On My Mac. Save to Finder extracts current files only and skips Trash. Both keep existing files.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("This will create a new unencrypted repository package under Backups on this Mac.")
                }
            } else if practiceCode != nil {
                Text("This sample includes eight items and its own public code. Verify Backup checks the file without changing your library.")
                Text("Try Save to Finder to see four files in two folders. Restore to This Mac also adds a previous version and sample items in Trash.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Enter the code you saved when you made this backup. Drive checks the whole file before you choose what to recover.")
                    .foregroundStyle(.secondary)
                Label("Verification runs on this Mac. No sign-in is needed.", systemImage: "checkmark.shield")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }.disabled(busy)
    }

    private func recoveryList(_ catalog: DriveCatalog) -> some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = catalog.items.values.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Find a file or folder", text: $search).textFieldStyle(.roundedBorder)
            List(matches, selection: $selection) { item in
                HStack(spacing: 10) {
                    DriveIcon(item: item)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).lineLimit(1).truncationMode(.middle)
                        let path = catalog.ancestors(of: item).map(\.name)
                        Text((catalog.isTrashed(item) ? "Trash" : "Files") +
                            (path.isEmpty ? "" : "  ›  " + path.joined(separator: "  ›  ")))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                    Spacer()
                    Text(item.displaySize).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
                .tag(item.id)
            }
            .frame(height: 150)
            .overlay { if matches.isEmpty { Text("No matching items").foregroundStyle(.secondary) } }
            Text("\(selection.count) selected · A folder includes everything inside it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chooseBackup() {
        if let chosen = DrivePanels.archive() {
            input = chosen
            code = ""
            problem = nil
            clearVerification()
        }
    }

    private func clearVerification() {
        summary = nil
        selection = []
        search = ""
        selective = false
    }

    private func copyCode() {
        let board = NSPasteboard.general
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(code, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        guard board.writeObjects([item]) else {
            copyFeedback.record(nil)
            return
        }
        let generation = board.changeCount
        copyFeedback.record(generation)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(DriveCodeCopyFeedback.lifetime)) {
            let current = NSPasteboard.general
            if current.changeCount == generation { current.clearContents() }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        problem = nil
        showCode = false
        task = Task {
            defer { task = nil; job = nil; phase = nil }
            do { try await action() }
            catch is CancellationError { problem = "Cancelled. You can try again." }
            catch { problem = DriveBrowser.describe(error) }
        }
    }

    private func export(_ source: DriveArchive.Source, local: Bool = false) {
        let chosen = local ? nil : DrivePanels.directory("Save Encrypted Backup")
        guard local || chosen != nil else { return }
        let secret = code, shelf = library.backups, name = backupName, step = reportPhase
        run {
            let url = try await queue.driveOperation("Creating and verifying backup", accounts: accounts, kind: .backupExport,
                                                     recordDestination: true, onStart: { job = $0 }) { report in
                let directory: URL
                if let chosen { directory = chosen }
                else { directory = try await shelf.directory() }
                return try await DriveArchive.export(source, code: secret, to: directory, name: name, phase: step, progress: report)
            }
            code = ""
            output = url
            library.backupsChanged()
            let reminder = local
                ? "Copy it to another device to protect against loss of this Mac."
                : "Keep the recovery code separate from this file."
            success = "Saved and verified \(url.lastPathComponent). \(reminder)"
        }
    }

    private func exportToDrive(_ source: DriveArchive.Source, account: AccountStore.Account) {
        let library = library, secret = code, planned = backupName, step = reportPhase
        run {
            let name = try await queue.driveOperation("Saving encrypted backup to My Drive", accounts: [account.id],
                                                      kind: .backupExport, onStart: { job = $0 }) { report in
                let target = try await library.cloudDrive(for: account)
                return try await DriveArchive.exportToDrive(source, code: secret, target: target, name: planned, phase: step, progress: report)
            }
            code = ""
            library.changed(account.id)
            success = "Saved and verified \(name) in My Drive for \(account.handle). Open it with your recovery code to restore."
        }
    }

    private func verify() {
        guard let input else { return }
        let secret = recoveryCode, service = store.service
        run {
            summary = try await queue.driveOperation("Verifying backup", accounts: accounts, kind: .backupExport, onStart: { job = $0 }) { report in
                try await DriveArchive.inspect(input, code: secret, service: service, progress: report)
            }
        }
    }

    private func canExtract(_ catalog: DriveCatalog) -> Bool {
        if !selective { return catalog.items.values.contains { $0.parent == nil && $0.trashedAt == nil } }
        return !selection.isEmpty && selection.allSatisfy {
            guard let item = catalog.items[$0] else { return false }
            return !catalog.isTrashed(item)
        }
    }

    private func extract() {
        guard let input, let summary, let directory = DrivePanels.directory("Save Current Files") else { return }
        let chosen = selective ? selection : nil
        let secret = recoveryCode, step = reportPhase
        run {
            let url = try await queue.driveOperation("Recovering current files", accounts: accounts, kind: .backupExport,
                                                     recordDestination: true, onStart: { job = $0 }) { report in
                try await DriveArchive.extract(input, code: secret, verified: summary, selection: chosen, to: directory, phase: step, progress: report)
            }
            output = url
            success = "Saved current files to \(directory.lastPathComponent). Your library is unchanged."
            code = ""
        }
    }

    private func restore() {
        guard let input, let summary else { return }
        let chosen = selective ? selection : nil
        let secret = recoveryCode, disk = library.disk, root = store.rootDirectory, service = store.service, step = reportPhase
        run {
            let result = try await queue.driveOperation("Restoring backup", accounts: accounts, kind: .backupExport, onStart: { job = $0 }) { report in
                try await DriveArchive.restore(input, code: secret, to: disk, repositories: root, service: service,
                                               verified: summary, selection: chosen, phase: step, progress: report)
            }
            switch result {
            case .drive:
                library.changed()
                restoredFiles = true
                success = "Your files and version history are now in On My Mac. Deleted items are in Trash."
            case .repository(let package):
                store.reload()
                output = package.packageURL
                success = "The verified repository is available in Backups on this Mac."
            }
            code = ""
        }
    }
}
