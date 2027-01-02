import AppKit
import CryptoKit
import SwiftUI
import DriveCore

/// Build once from the snapshot held by the sheet, including siblings hidden
/// by the current filter. The catalog still validates the actual save.
struct DriveNameReview: Sendable {
    enum Result: Equatable {
        case empty, unchanged, available, invalid(String), occupied(String)
    }

    private let taken: Set<String>
    private let original: String?

    init(catalog: DriveCatalog, folder: UUID?, item: DriveItem? = nil) {
        // A search result can be at the root even when search began in a subfolder.
        let parent = if let item { item.parent } else { folder }
        taken = catalog.occupiedNames(in: parent)
        original = item?.name
    }

    func check(_ name: String) -> Result {
        guard !name.isEmpty else { return .empty }
        if let original, original.utf8.elementsEqual(name.utf8) { return .unchanged }
        do {
            // Allow direct case and normalization edits, but reserve the current
            // name when numbering a suggestion so it never proposes a no-op.
            if let original, DriveFormat.nameKey(name) == DriveFormat.nameKey(original) {
                try DriveFormat.validate(name: name)
                return .available
            }
            let unique = try DriveCatalog.uniqueName(name, excluding: taken)
            return unique == name ? .available : .occupied(unique)
        } catch {
            if name == "." || name == ".." { return .invalid("Choose a name other than . or ..") }
            if name.utf8.count > 255 { return .invalid("Shorten the name to 255 bytes or less.") }
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .invalid("Enter a name that includes more than spaces.")
            }
            return .invalid("Remove slashes, colons and control characters from the name.")
        }
    }
}

/// One directory snapshot per presentation. Even a run of thousands of
/// numbered copies must not block typing in the name field or document.
@MainActor @Observable
final class DriveNameLookup {
    struct Input: Equatable, Sendable {
        let name: String
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name.utf8.elementsEqual(rhs.name.utf8)
        }
    }

    @ObservationIgnored private var directory: Task<DriveNameReview, Never>?
    private var current: (Input, DriveNameReview.Result)?

    func result(for name: String) -> DriveNameReview.Result? {
        guard let current, current.0 == Input(name: name) else { return nil }
        return current.1
    }

    func update(_ input: Input, catalog: DriveCatalog, folder: UUID?, item: DriveItem? = nil) async {
        let job = directory ?? Task.detached(priority: .userInitiated) {
            DriveNameReview(catalog: catalog, folder: folder, item: item)
        }
        directory = job
        let names = await job.value
        guard !Task.isCancelled else { return }
        let result = await Task.detached(priority: .userInitiated) { names.check(input.name) }.value
        guard !Task.isCancelled else { return }
        current = (input, result)
    }
}

struct DriveDialogView: View {
    let dialog: DriveDialog
    @Bindable var model: DriveBrowser
    @Environment(BackupStore.self) private var backups
    @State private var name = ""
    @State private var names = DriveNameLookup()
    @State private var groupItems: [DriveItem] = []
    @FocusState private var nameFocused: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Group {
            switch dialog {
            case .backup:
                DriveArchiveSheet(source: .drive(model.catalog, model.storage), library: model.library, store: backups,
                                  queue: model.queue, accounts: model.accounts)
            case .backupSelection(let subset):
                DriveArchiveSheet(source: .drive(subset, model.storage), library: model.library, store: backups,
                                  queue: model.queue, accounts: model.accounts, isSelection: true)
            case .openBackup(let item):
                if let version = item.current {
                    DriveArchiveSheet(source: nil, library: model.library, store: backups, queue: model.queue,
                                      accounts: model.accounts, attachment: .init(name: item.name, version: version, storage: model.storage))
                }
            case .recover:
                DriveArchiveSheet(source: nil, library: model.library, store: backups, queue: model.queue)
            case .compare(let item):
                if let disk = DriveTextPreview.localSource(for: item, in: model),
                   let previous = DriveTextPreview.comparisonHistory(for: item).first, let current = item.current {
                    DriveVersionComparison(disk: disk, item: item, previous: previous, current: current)
                } else {
                    VStack(spacing: 16) {
                        ContentUnavailableView(
                            "Comparison Unavailable",
                            systemImage: "doc.questionmark",
                            description: Text("This document is no longer available on this Mac.")
                        )
                        HStack {
                            Spacer()
                            Button("Done") { model.dialog = nil }
                                .buttonStyle(.borderedProminent)
                                .keyboardShortcut(.defaultAction)
                        }
                    }
                    .frame(width: 360)
                    .padding(22)
                }
            case .offline:
                DriveOfflineSheet(model: model)
            case .encryption:
                DriveEncryptionSheet(model: model)
            case .finderUpdate(let plan):
                DriveFinderUpdateSheet(plan: plan, model: model)
            case .versions(let item):
                DriveComparisonCanvas(
                    mode: .versionHistory(item),
                    location: model.account != nil ? "My Drive" : (model.library.isSample ? "On My Mac · Sample" : "On My Mac"),
                    model: model
                ) {
                    model.dialog = nil
                }
                .frame(minWidth: 880, minHeight: 560)
            case .document(let item, let value):
                DriveDocumentEditor(model: model, draft: DriveTextDraft(item: item, value: value))
            case .share:
                DriveShareSheet(model: model)
            case .shareFolder(let item):
                DriveShareFolderSheet(model: model, folder: item)
            case .manageSharedFolder(let item):
                DriveManageSharedFolderSheet(model: model, folder: item)
            case .sharingIdentitySetup:
                DriveSharingIdentitySetupView(model: model)
            case .safetyNumber(let did, let handle, let localKey, let remoteKey):
                DriveSafetyNumberSheet(
                    localDID: model.account?.id ?? "",
                    localKey: localKey,
                    remoteDID: did,
                    remoteHandle: handle,
                    remoteKey: remoteKey
                ) {
                    model.dialog = nil
                }
            case .repair:
                DriveRepairView(model: model, isSheet: true)
            default:
                VStack(alignment: .leading, spacing: 14) {
                    switch dialog {
                    case .newFolder: nameEditor(nil)
                    case .group(let ids, let parent): groupEditor(ids, in: parent)
                    case .rename(let item): nameEditor(item)
                    case .move: DriveMovePicker(model: model)
                    default: EmptyView()
                    }
                    if let error = model.sheetProblem {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .font(.callout)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            DriveTheme.bannerFill(
                                for: DriveTheme.destructiveRed,
                                colorScheme: colorScheme,
                                contrast: contrast,
                                reduceTransparency: reduceTransparency
                            ),
                            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                .strokeBorder(DriveTheme.destructiveRed.opacity(0.32), lineWidth: 1)
                        )
                    }
                    if let busy = model.modalBusy ?? model.activeMutationLabel {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(busy)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(22)
                .disabled(model.hasModalOperation || model.activeMutationLabel != nil)
                .interactiveDismissDisabled(model.hasModalOperation || model.activeMutationLabel != nil)
            }
        }
    }

    private var cancel: some View {
        Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
    }

    private func nameField(in folder: UUID?, item: DriveItem? = nil) -> some View {
        let input = DriveNameLookup.Input(name: name)
        return VStack(alignment: .leading, spacing: 8) {
            TextField(item == nil ? "Folder name" : "Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onAppear {
                    name = item?.name ?? ""
                    nameFocused = true
                }
                .task(id: input) {
                    await names.update(input, catalog: model.catalog, folder: folder, item: item)
                }
                .onChange(of: name) { model.clearError(for: .sheet) }

            switch names.result(for: name) {
            case .invalid(let message):
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .font(.caption)
                        .padding(.top, 1)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.destructiveRed,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    ),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                )

            case .occupied(let suggestion):
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(DriveTheme.conflictAmber)
                            .font(.caption)
                        Text("That name is already in use here.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    HStack(spacing: 10) {
                        Text(verbatim: suggestion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(suggestion)
                        Spacer(minLength: 0)
                        Button("Use Suggestion") {
                            name = suggestion
                            nameFocused = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityHint("Use \(suggestion) without saving yet")
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.conflictAmber,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    ),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.control)
                        .strokeBorder(DriveTheme.conflictAmber.opacity(0.32), lineWidth: 1)
                )

            default:
                EmptyView()
            }
        }
    }

    private func groupEditor(_ ids: Set<UUID>, in parent: UUID?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.title2)
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                Text("New Folder with Selection")
                    .font(.title2.weight(.semibold))
                Spacer(minLength: 0)
                DriveStatusPill("\(ids.count) \(ids.count == 1 ? "item" : "items")")
            }

            nameField(in: parent)

            Text(ids.count == 1 ? "Move this item into the new folder:" : "Move \(ids.count.formatted()) items into the new folder:")
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(groupItems) { item in
                        HStack(spacing: 8) {
                            DriveIcon(item: item, size: 18)
                            Text(item.name)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(item.isFolder ? "Folder" : item.displaySize)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(10)
            }
            .frame(height: min(180, CGFloat(ids.count) * 26 + 20))
            .onAppear { groupItems = model.visible.filter { ids.contains($0.id) } }
            .background(
                DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
            )

            DriveHairline(.horizontal)

            HStack {
                Spacer()
                cancel
                Button("Create and Move") { model.group(ids, in: parent, named: name) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(groupItems.count != ids.count || names.result(for: name) != .available)
            }
        }
        .frame(width: 400)
    }

    private func nameEditor(_ item: DriveItem?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if let item {
                    DriveIcon(item: item, size: 22)
                    Text("Rename")
                        .font(.title2.weight(.semibold))
                } else {
                    Image(systemName: "folder.badge.plus")
                        .font(.title2)
                        .foregroundStyle(DriveTheme.folderCyanGradient)
                    Text("New Folder")
                        .font(.title2.weight(.semibold))
                }
            }
            nameField(in: model.query.folder, item: item)
            DriveHairline(.horizontal)
            HStack {
                Spacer()
                cancel
                Button(item == nil ? "Create" : "Rename") {
                    if let item {
                        model.rename(item.id, to: name)
                    } else {
                        model.createFolder(named: name, in: model.query.folder)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(names.result(for: name) != .available)
            }
        }
        .frame(width: 360, alignment: .leading)
    }
}

/// Lightweight local snapshot of an unsaved Document Studio or Record Studio draft
/// used to protect against unexpected termination.
public struct StudioRecoveryDraftSnapshot: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case driveDocument
        case recordStudio
    }

    public let kind: Kind
    public let key: String
    public let title: String
    public let content: String
    public let baseFingerprint: String
    public let updatedAt: Date

    public init(
        kind: Kind,
        key: String,
        title: String,
        content: String,
        baseFingerprint: String,
        updatedAt: Date = Date()
    ) {
        self.kind = kind
        self.key = key
        self.title = title
        self.content = content
        self.baseFingerprint = baseFingerprint
        self.updatedAt = updatedAt
    }
}

/// Persists debounced local recovery drafts under Application Support and clears
/// them immediately on explicit save, revert, or confirmed discard.
/// Disabled automatically in test and fixture environments unless an explicit
/// directory is provided.
@MainActor
public final class StudioDraftRecoveryStore {
    public static let shared = StudioDraftRecoveryStore.makeDefault()
    public static let disabled = StudioDraftRecoveryStore(directory: nil)
    nonisolated public static let maximumContentBytes = 4 * 1024 * 1024

    public let directory: URL?
    public let debounceNanoseconds: UInt64
    private var pendingWrites: [String: Task<Void, Never>] = [:]

    public var isEnabled: Bool { directory != nil }

    public init(directory: URL?, debounceNanoseconds: UInt64 = 400_000_000) {
        self.directory = directory
        self.debounceNanoseconds = debounceNanoseconds
    }

    public static func makeDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> StudioDraftRecoveryStore {
        if DriveSharedContainer.isTestingOrFixtureEnvironment(environment: environment) {
            return StudioDraftRecoveryStore(directory: nil)
        }
        let dir = URL.applicationSupportDirectory
            .appending(path: "ATProtoDrive/RecoveryDrafts", directoryHint: .isDirectory)
        return StudioDraftRecoveryStore(directory: dir)
    }

    public func scheduleSave(_ snapshot: StudioRecoveryDraftSnapshot) {
        pendingWrites.removeValue(forKey: snapshot.key)?.cancel()
        guard let directory, snapshot.content.utf8.count <= Self.maximumContentBytes else { return }
        if debounceNanoseconds == 0 {
            Self.writeSnapshot(snapshot, into: directory)
            return
        }
        let delay = debounceNanoseconds
        let key = snapshot.key
        pendingWrites[key] = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await Task.detached(priority: .utility) {
                Self.writeSnapshot(snapshot, into: directory)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.pendingWrites.removeValue(forKey: key)
        }
    }

    public func saveNow(_ snapshot: StudioRecoveryDraftSnapshot) {
        pendingWrites.removeValue(forKey: snapshot.key)?.cancel()
        guard let directory, snapshot.content.utf8.count <= Self.maximumContentBytes else { return }
        Self.writeSnapshot(snapshot, into: directory)
    }

    public func loadSnapshot(forKey key: String) -> StudioRecoveryDraftSnapshot? {
        guard let directory else { return nil }
        let url = Self.fileURL(forKey: key, in: directory)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder().decode(StudioRecoveryDraftSnapshot.self, from: data)
    }

    public func removeSnapshot(forKey key: String) {
        pendingWrites.removeValue(forKey: key)?.cancel()
        guard let directory else { return }
        let url = Self.fileURL(forKey: key, in: directory)
        try? FileManager.default.removeItem(at: url)
    }

    public func allSnapshots() -> [StudioRecoveryDraftSnapshot] {
        guard let directory,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: nil,
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        let decoder = Self.decoder()
        return entries
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> StudioRecoveryDraftSnapshot? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(StudioRecoveryDraftSnapshot.self, from: data)
            }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    nonisolated public static func contentFingerprint(_ content: String) -> String {
        let digest = SHA256.hash(data: Data(content.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated public static func fileURL(forKey key: String, in directory: URL) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).json", isDirectory: false)
    }

    nonisolated private static func writeSnapshot(_ snapshot: StudioRecoveryDraftSnapshot, into directory: URL) {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try encoder().encode(snapshot)
            let url = fileURL(forKey: snapshot.key, in: directory)
            try data.write(to: url, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Recovery drafts are best-effort; never block editing on local disk errors.
        }
    }

    nonisolated private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Lives for one sheet presentation. Changing focus or presenting an alert
/// must never re-seed the editor with the original file contents.
@MainActor @Observable
final class DriveTextDraft {
    private(set) var item: DriveItem?
    let targetFolder: UUID?
    let recoveryKey: String
    @ObservationIgnored private let recoveryStore: StudioDraftRecoveryStore?
    private(set) var pendingRecoverySnapshot: StudioRecoveryDraftSnapshot?
    private(set) var original: String
    var name: String {
        didSet {
            guard oldValue != name else { return }
            scheduleRecoverySnapshotIfNeeded()
        }
    }
    var text: String {
        didSet {
            guard !Self.utf8Equal(oldValue, text) else { return }
            textRevision &+= 1
            lineCount = Self.countLines(in: text)
            wordCount = Self.countWords(in: text)
            hasTextChanges = !Self.utf8Equal(text, original)
            if !query.isEmpty { resetFind() }
            scheduleRecoverySnapshotIfNeeded()
        }
    }
    private(set) var textRevision = 0
    private(set) var savedRevision = 0
    private(set) var lineCount: Int
    private(set) var wordCount: Int
    private(set) var hasTextChanges: Bool
    // The field writes the current value again on Return. Only a new
    // search term should reset the cursor to the first match.
    var query = "" {
        didSet { if oldValue != query { resetFind() } }
    }
    enum FindAction { case show, next, previous }
    private(set) var findRequest = 0
    @ObservationIgnored private var pendingFindActions: [FindAction] = []
    private(set) var searchRevision = 0
    private(set) var matchCount: Int?
    private(set) var matchNumber: Int?
    @ObservationIgnored private var scan: Task<[Range<String.Index>], Never>?
    @ObservationIgnored private var navigation: Task<Void, Never>?
    @ObservationIgnored private var matches = [Range<String.Index>]()
    @ObservationIgnored private var match: Range<String.Index>?
    private nonisolated static let countLimit = 1_000

    var noMatch: Bool { matchCount == 0 }

    var findStatus: String? {
        guard let count = matchCount else { return nil }
        if count == 0 { return "No matches" }
        if count > Self.countLimit { return "\(Self.countLimit.formatted())+ matches" }
        if let matchNumber { return "\(matchNumber.formatted()) of \(count.formatted())" }
        return count == 1 ? "1 match" : "\(count.formatted()) matches"
    }

    init(
        item: DriveItem?,
        value: String,
        targetFolder: UUID? = nil,
        recoveryStore: StudioDraftRecoveryStore? = nil
    ) {
        let resolvedFolder = targetFolder ?? item?.parent
        let resolvedStore = recoveryStore ?? (
            DriveSharedContainer.isTestingOrFixtureEnvironment() ? nil : StudioDraftRecoveryStore.shared
        )
        let key = if let item {
            "drive:item:\(item.id.uuidString)"
        } else {
            "drive:new:\(resolvedFolder?.uuidString ?? "root")"
        }
        self.item = item
        self.targetFolder = resolvedFolder
        self.recoveryKey = key
        self.recoveryStore = resolvedStore
        original = value
        text = value
        name = item?.name ?? "Untitled.txt"
        lineCount = Self.countLines(in: value)
        wordCount = Self.countWords(in: value)
        hasTextChanges = false
        if let snapshot = resolvedStore?.loadSnapshot(forKey: key),
           snapshot.kind == .driveDocument,
           !Self.utf8Equal(snapshot.content, value) || (item == nil && snapshot.title != (item?.name ?? "Untitled.txt")) {
            pendingRecoverySnapshot = snapshot
        }
    }

    // Swift String equality treats different UTF-8 representations of the
    // same character as equal. Saving a text file preserves the actual bytes.
    var changed: Bool {
        (item == nil && name != "Untitled.txt") || hasTextChanges
    }

    var filename: String {
        item == nil && (name as NSString).pathExtension.isEmpty ? name + ".txt" : name
    }

    var validation: String? {
        if item == nil {
            do {
                try DriveFormat.validate(name: name)
                try DriveFormat.validate(name: filename)
            } catch {
                return DriveError.invalidName.localizedDescription
            }
        }
        return text.utf8.count > 4 * 1024 * 1024 ? "Text documents can contain up to 4 MiB of UTF-8 text." : nil
    }

    var canSave: Bool { validation == nil && (item == nil || changed) }

    func markSaved(item: DriveItem?, value: String) {
        self.item = item
        self.original = value
        if let item { self.name = item.name }
        savedRevision &+= 1
        hasTextChanges = !Self.utf8Equal(text, original)
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
    }

    func revert() {
        text = original
        if let item { name = item.name }
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
    }

    func restoreRecoveredDraft() {
        guard let snapshot = pendingRecoverySnapshot else { return }
        pendingRecoverySnapshot = nil
        if item == nil && !snapshot.title.isEmpty {
            name = snapshot.title
        }
        text = snapshot.content
    }

    func discardRecoveredDraft() {
        pendingRecoverySnapshot = nil
        clearRecoveryDraft()
    }

    func clearRecoveryDraft() {
        recoveryStore?.removeSnapshot(forKey: recoveryKey)
    }

    private func scheduleRecoverySnapshotIfNeeded() {
        guard let recoveryStore else { return }
        if changed {
            pendingRecoverySnapshot = nil
            recoveryStore.scheduleSave(StudioRecoveryDraftSnapshot(
                kind: .driveDocument,
                key: recoveryKey,
                title: filename,
                content: text,
                baseFingerprint: StudioDraftRecoveryStore.contentFingerprint(original)
            ))
        } else {
            recoveryStore.removeSnapshot(forKey: recoveryKey)
        }
    }

    private nonisolated static func countLines(in value: String) -> Int {
        guard !value.isEmpty else { return 1 }
        var count = 1
        for byte in value.utf8 where byte == 0x0A {
            count += 1
        }
        return count
    }

    nonisolated static func countWords(in value: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in value.unicodeScalars {
            if scalar.properties.isWhitespace {
                inWord = false
            } else if !inWord {
                count += 1
                inWord = true
            }
        }
        return count
    }

    private nonisolated static func utf8Equal(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.count == rhs.utf8.count && lhs.utf8.elementsEqual(rhs.utf8)
    }

    func requestFind(_ action: FindAction = .show) {
        pendingFindActions.append(action)
        findRequest &+= 1
    }

    /// Several menu shortcuts can arrive before the next SwiftUI update.
    /// Keep their order, including changes of direction.
    func takeFindActions() -> [FindAction] {
        defer { pendingFindActions = [] }
        return pendingFindActions
    }

    /// Cancel the entire sequence, including earlier key presses still
    /// waiting for a scan. Closing Find preserves the last completed match.
    func endFind() {
        pendingFindActions = []
        cancelNavigation()
    }

    private func cancelNavigation() {
        searchRevision &+= 1
        navigation?.cancel()
        navigation = nil
        scan?.cancel()
        scan = nil
    }

    private func resetFind() {
        pendingFindActions.removeAll { $0 != .show }
        cancelNavigation()
        matches.removeAll(keepingCapacity: true)
        matchNumber = nil
        matchCount = nil
        match = nil
    }

    /// Use the same character boundaries for counting and navigating. A
    /// UTF-16 substring can be just half of a flag, joined emoji or CRLF.
    private nonisolated static func ranges(in text: String, query: String) -> [Range<String.Index>] {
        var result = [Range<String.Index>]()
        var start = text.startIndex
        while start < text.endIndex && result.count <= countLimit && !Task.isCancelled {
            guard let range = text.range(of: query, options: .caseInsensitive, range: start..<text.endIndex),
                  !range.isEmpty else { break }
            result.append(range)
            start = range.upperBound
        }
        return result
    }

    /// The typing preview can race a newer query, an edit, or an immediate Return.
    func countMatches() async {
        guard !query.isEmpty, matchCount == nil else { return }
        let revision = searchRevision
        let job = scan ?? Task.detached(priority: .userInitiated) { [text, query] in
            Self.ranges(in: text, query: query)
        }
        scan = job
        let result = await job.value
        guard !Task.isCancelled, revision == searchRevision, matchCount == nil else { return }
        scan = nil
        matches = result
        matchCount = result.count
    }

    func find(backwards: Bool = false) async -> Range<String.Index>? {
        let revision = searchRevision
        await countMatches()
        guard !Task.isCancelled, revision == searchRevision, let count = matchCount, count > 0 else { return nil }
        if count <= Self.countLimit {
            let index = backwards ? ((matchNumber ?? 1) + count - 2) % count : (matchNumber ?? 0) % count
            matchNumber = index + 1
            match = matches[index]
            return match
        }

        // A dense document has a bounded count, but every match is reachable.
        let next = await Task.detached(priority: .userInitiated) { [text, query, match] in
            let options: String.CompareOptions = backwards ? [.caseInsensitive, .backwards] : .caseInsensitive
            let range = backwards
                ? text.startIndex..<(match?.lowerBound ?? text.endIndex)
                : (match?.upperBound ?? text.startIndex)..<text.endIndex
            return text.range(of: query, options: options, range: range)
                ?? (match == nil ? nil : text.range(of: query, options: options))
        }.value
        guard !Task.isCancelled, revision == searchRevision else { return nil }
        match = next
        return next
    }

    /// Serialize Return and ⇧⌘G while the initial count is still in flight.
    @discardableResult
    func navigateFind(backwards: Bool = false, reveal: @escaping @MainActor (Range<String.Index>) -> Void) -> Task<Void, Never> {
        let previous = navigation
        let revision = searchRevision
        let job = Task {
            await previous?.value
            guard !Task.isCancelled, revision == searchRevision,
                  let range = await find(backwards: backwards),
                  !Task.isCancelled, revision == searchRevision else { return }
            reveal(range)
        }
        navigation = job
        return job
    }
}

/// TextSelection highlights a match without scrolling the macOS TextEditor
/// while Find has keyboard focus. Locate just the editor above this background
/// so that opening several document windows never scrolls an unrelated one.
struct DriveFindViewport: NSViewRepresentable {
    @MainActor
    final class Target {
        weak var background: NSView?

        func reveal(_ range: NSRange) {
            guard let background, let content = background.window?.contentView else { return }
            let center = NSPoint(x: background.bounds.midX, y: background.bounds.midY)
            let point = background.convert(center, to: content.superview)
            guard let editor = content.hitTest(point) as? NSTextView, !editor.isFieldEditor,
                  let storage = editor.textStorage, NSMaxRange(range) <= storage.length else { return }
            // The binding can take another display pass to update. Keep the
            // native selection and the scrolled range together without moving focus.
            if editor.selectedRange() != range { editor.setSelectedRange(range) }
            editor.scrollRangeToVisible(range)
        }
    }

    let target: Target

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        target.background = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct DriveDocumentEditor: View {
    let model: DriveBrowser
    @State private var draft: DriveTextDraft
    @State private var confirmingDiscard = false
    @State private var resumeFocus: Field?
    @State private var finding = false
    @State private var selection: TextSelection?
    @State private var viewport = DriveFindViewport.Target()
    @State private var names = DriveNameLookup()
    @FocusState private var focus: Field?
    private enum Field { case name, body, find }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(model: DriveBrowser, draft: DriveTextDraft) {
        self.model = model
        _draft = State(initialValue: draft)
    }

    var body: some View {
        @Bindable var draft = draft
        let input = DriveNameLookup.Input(name: draft.filename)
        let checked = names.result(for: input.name)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let item = draft.item {
                    DriveIcon(item: item, size: 18)
                    Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle).help(item.name)
                    if draft.changed {
                        DriveStatusPill("Edited", tint: DriveTheme.Diff.changedInk(colorScheme: colorScheme), showDot: true)
                    }
                } else {
                    TextField("Document name", text: $draft.name)
                        .textFieldStyle(.roundedBorder).focused($focus, equals: .name)
                        .accessibilityLabel("Document name")
                        .task(id: input) {
                            await names.update(input, catalog: model.catalog, folder: draft.targetFolder)
                        }
                        .onSubmit { focus = .body }
                }
                Spacer(minLength: 0)
                Button("Find in Document", systemImage: "magnifyingglass") { showFind() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Find in Document (⌘F)")
                    .accessibilityLabel("Find in document")
                Button("Cancel") {
                    if draft.changed {
                        resumeFocus = focus
                        confirmingDiscard = true
                    } else {
                        model.dialog = nil
                    }
                }
                .keyboardShortcut(finding ? nil : .cancelAction)
                if model.studioSaveFailed, draft.item != nil {
                    Button("Save as Copy") { model.saveTextCopy(draft.text, name: draft.name) }
                        .disabled(draft.validation != nil)
                }
                Button(draft.item == nil ? "Create" : "Save Version") {
                    model.saveText(draft.text, name: draft.filename, id: draft.item?.id)
                }
                .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                .disabled(!draft.canSave || (draft.item == nil && checked == nil))
            }
            if draft.item == nil, draft.validation == nil, case .occupied(let suggestion) = checked {
                Label("That name is already in use. Drive will save this as “\(suggestion)”.", systemImage: "doc.on.doc")
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(suggestion)
            }
            if finding {
                HStack(spacing: 8) {
                    TextField("Find in document", text: $draft.query)
                        .textFieldStyle(.roundedBorder).focused($focus, equals: .find)
                        .accessibilityLabel("Find in document")
                        .onSubmit { find() }
                        .task(id: draft.searchRevision) {
                            guard !draft.query.isEmpty else { return }
                            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                            await draft.countMatches()
                        }
                    if !draft.query.isEmpty {
                        Button("Clear Search", systemImage: "xmark.circle.fill") {
                            draft.query = ""
                            focus = .find
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                    }
                    if let status = draft.findStatus {
                        Text(status)
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(draft.noMatch ? DriveTheme.conflictAmber : .secondary)
                            .fixedSize()
                            .accessibilityLabel(draft.matchNumber == nil ? status : "Match \(status)")
                    }
                    Group {
                        Button("Previous Match", systemImage: "chevron.up") { find(backwards: true) }
                            .help("Previous Match (⇧⌘G)")
                            .accessibilityLabel("Previous match")
                        Button("Next Match", systemImage: "chevron.down") { find() }
                            .help("Next Match (⌘G or Return)")
                            .accessibilityLabel("Next match")
                    }
                    .labelStyle(.iconOnly).disabled(draft.query.isEmpty || draft.noMatch)
                    Button("Done") { draft.endFind(); finding = false; focus = .body }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    DriveTheme.chromeFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                )
                .onDisappear { if finding { draft.endFind() } }
            }
            TextEditor(text: $draft.text, selection: $selection)
                .font(DriveTheme.Typography.monoBody)
                .focused($focus, equals: .body)
                .accessibilityLabel("Document text")
                .background(DriveFindViewport(target: viewport).allowsHitTesting(false))
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(DriveTheme.inputSurface, in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                .driveFocusRing(focus == .body, cornerRadius: DriveTheme.Radius.card)
                .frame(height: 352)
            HStack(spacing: 10) {
                if let item = draft.item {
                    Text("Version \(item.versions.count)")
                        .monospacedDigit()
                } else {
                    Text("New document")
                    if draft.filename != draft.name && draft.validation == nil { Text("Adds .txt") }
                }
                Text("·").foregroundStyle(.tertiary)
                Text(draft.lineCount == 1 ? "1 line" : "\(draft.lineCount.formatted()) lines")
                    .monospacedDigit()
                Text("·").foregroundStyle(.tertiary)
                Text(draft.wordCount == 1 ? "1 word" : "\(draft.wordCount.formatted()) words")
                    .monospacedDigit()
                Spacer()
                Text("\(draft.text.utf8.count.formatted()) bytes · UTF-8").monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary)
            if let problem = draft.validation ?? model.studioProblem {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DriveTheme.destructiveRed)
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                }
            }
            if let busy = model.busy { ProgressView(busy).controlSize(.small) }
        }
        .frame(width: 604, alignment: .leading)
        .padding(20)
        .disabled(model.busy != nil)
        .interactiveDismissDisabled(draft.changed || model.busy != nil)
        .focusedSceneValue(\.driveTextDraft, draft)
        .onAppear { focus = draft.item == nil ? .name : .body }
        .onChange(of: draft.findRequest) {
            let actions = draft.takeFindActions()
            guard !actions.isEmpty else { return }
            showFind()
            for action in actions where action != .show { find(backwards: action == .previous) }
        }
        .alert("Discard unsaved changes?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) { focus = resumeFocus ?? .body }
                .keyboardShortcut(.defaultAction)
            Button("Discard Changes", role: .destructive) { model.dialog = nil }
        } message: {
            Text(draft.item == nil ? "This new document hasn’t been saved." : "The last saved version will stay unchanged.")
        }
    }

    private func showFind() {
        finding = true
        focus = .find
    }

    private func find(backwards: Bool = false) {
        draft.navigateFind(backwards: backwards) { range in
            selection = TextSelection(range: range)
            viewport.reveal(NSRange(range, in: draft.text))
        }
    }
}

/// Pure guardrail logic preventing silent plaintext downgrades when sharing a static copy
/// from an end-to-end encrypted My Drive.
enum DriveShareGuardrail {
    static func requiresPlaintextConfirmation(isEncrypted: Bool) -> Bool {
        isEncrypted
    }

    static func canSubmit(
        isEncrypted: Bool,
        confirmedPlaintextDowngrade: Bool,
        isBusy: Bool,
        hasRecipients: Bool,
        hasAccount: Bool
    ) -> Bool {
        guard !isBusy, hasRecipients, hasAccount else { return false }
        if requiresPlaintextConfirmation(isEncrypted: isEncrypted) {
            return confirmedPlaintextDowngrade
        }
        return true
    }
}

struct DriveShareSheet: View {
    @Bindable var model: DriveBrowser
    @Environment(AccountStore.self) private var accounts
    @State private var sender = ""
    @State private var identifier = ""
    @State private var suggestions: [DriveRecipientSuggestion] = []
    @State private var resolution: DriveReaderResolution?
    @State private var resolved: DriveReaders?
    @State private var address: String?
    @State private var shareLink: String?
    @State private var copiedLink = false
    @State private var copiedLinkBanner = false
    @State private var copyLinkToken = 0
    @State private var confirmedPlaintextDowngrade = false
    @State private var copiedAddress = false
    @State private var copyFeedbackToken = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var account: AccountStore.Account? {
        model.account ?? accounts.account(for: sender)
    }

    private var selectionLabel: String {
        if let item = model.selected { return "“\(item.name)”" }
        return "\(model.selection.count) selected items"
    }

    private var requiresDowngradeConfirmation: Bool {
        DriveShareGuardrail.requiresPlaintextConfirmation(isEncrypted: model.isEncrypted)
    }

    private var canSubmit: Bool {
        DriveShareGuardrail.canSubmit(
            isEncrypted: model.isEncrypted,
            confirmedPlaintextDowngrade: confirmedPlaintextDowngrade,
            isBusy: model.busy != nil,
            hasRecipients: !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            hasAccount: account != nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.plus")
                    .font(.title2)
                    .foregroundStyle(DriveTheme.systemAccent)
                Text("Share a Copy")
                    .font(.title2.bold())
            }
            if let address, let resolved {
                let count = resolved.people.count
                let linkToCopy = shareLink ?? address
                Text("Confirmed read-only access for \(count) \(count == 1 ? "account" : "accounts"). Send this link so readers can open the copy in one click.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                Text(linkToCopy)
                    .font(DriveTheme.Typography.monoCallout)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
                        in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )

                if copiedLinkBanner {
                    Label("Clickable share link copied to clipboard.", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(DriveTheme.encryptedGreen)
                }

                Text("To add or remove readers or delete this copy later, open Shared with Me and choose Shared by Me. Readers can keep their own saved copies.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                DriveHairline(.horizontal)

                HStack {
                    Button {
                        if PasteboardHelper.copyString(linkToCopy) {
                            copiedLinkBanner = true
                            copyLinkToken &+= 1
                        }
                    } label: {
                        Label(copiedLink ? "Copied Link" : "Copy Link", systemImage: copiedLink ? "checkmark" : "link")
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(copiedLink ? DriveTheme.encryptedGreen : .primary)

                    Button {
                        if PasteboardHelper.copyString(address) {
                            copyFeedbackToken &+= 1
                        }
                    } label: {
                        Label(copiedAddress ? "Copied Address" : "Copy Address", systemImage: copiedAddress ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .foregroundStyle(copiedAddress ? DriveTheme.encryptedGreen : .primary)

                    Spacer()
                    Button("Done") { model.dialog = nil }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(selectionLabel).font(.headline).lineLimit(2).truncationMode(.middle)
                        if requiresDowngradeConfirmation {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(DriveTheme.conflictAmber)
                                        .font(.title3)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Unencrypted Copy Warning")
                                            .font(.headline)
                                            .foregroundStyle(DriveTheme.conflictAmber)
                                        Text("Your My Drive is end-to-end encrypted with Labyrinth, but Share a Copy uploads an unencrypted snapshot to a separate Space. File names and contents in this copy can be read by its hosting server.")
                                            .font(.callout)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text("To keep file names and contents end-to-end encrypted, use Share Folder… instead.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Toggle(isOn: $confirmedPlaintextDowngrade) {
                                    Text("I understand that the hosting server can read this copy.")
                                        .font(.callout.weight(.medium))
                                }
                                .toggleStyle(.checkbox)
                                .disabled(model.busy != nil)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                DriveTheme.bannerFill(
                                    for: DriveTheme.conflictAmber,
                                    colorScheme: colorScheme,
                                    contrast: contrast,
                                    reduceTransparency: reduceTransparency
                                ),
                                in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                                    .strokeBorder(DriveTheme.conflictAmber.opacity(0.45), lineWidth: 1)
                            )
                        }
                        Text("Readers get the current files, including folder contents. Future changes, earlier versions and Trash stay private. The server can read this copy.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        if model.account == nil {
                            Picker("Share from", selection: $sender) {
                                ForEach(accounts.accounts) { Text($0.handle).tag($0.id) }
                            }
                            .onAppear { sender = accounts.activeAccount?.id ?? accounts.accounts.first?.id ?? "" }
                            .onChange(of: sender) {
                                resolved = nil
                                resolution = nil
                                suggestions = []
                            }
                            .disabled(model.busy != nil)
                        } else if let account {
                            LabeledContent("Share from", value: account.handle)
                        }
                        TextField("Reader handles or DIDs, separated by commas", text: $identifier)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: identifier) {
                                resolved = nil
                                resolution = nil
                                model.clearError(for: .sheet)
                            }
                            .disabled(model.busy != nil)
                        if !suggestions.isEmpty, resolved == nil {
                            DriveRecipientSuggestionsView(suggestions: suggestions) { suggestion in
                                identifier = DriveRecipientAutocomplete.applying(suggestion, to: identifier)
                                suggestions = []
                            }
                        }
                        if let resolved {
                            DriveReaderList(readers: resolved)
                        } else if let resolution, !resolution.isValid {
                            DriveReaderIssuesView(resolution: resolution)
                        } else {
                            Text("Enter up to 100 accounts. You’ll review the account identifiers before anyone gets access.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal, 4).padding(.vertical, 3)
                }
                .scrollBounceBehavior(.basedOnSize)
                .task(id: "\(account?.id ?? "")|\(identifier)") {
                    guard let account, resolved == nil, model.busy == nil else {
                        suggestions = []
                        return
                    }
                    let currentInput = identifier
                    let active = DriveRecipientAutocomplete.activeQuery(in: currentInput).query
                    if active.count >= 2 {
                        do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    let found = await DriveRecipientAutocomplete.suggest(
                        for: currentInput,
                        accountDID: account.id,
                        limit: 6,
                        resolveHandle: { handle in
                            try await account.client.resolveHandleToDID(handle: handle)
                        }
                    )
                    guard !Task.isCancelled, currentInput == identifier else { return }
                    suggestions = found
                }
                if let error = model.sheetProblem {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(DriveTheme.destructiveRed)
                        .textSelection(.enabled)
                        .lineLimit(4)
                }
                DriveHairline(.horizontal)
                HStack {
                    if let busy = model.busy { ProgressView(busy).controlSize(.small) }
                    Spacer()
                    Button("Cancel") {
                        if model.busy != nil { model.cancel() } else { model.dialog = nil }
                    }.keyboardShortcut(.cancelAction)
                    Button(resolved == nil ? "Find Accounts" : "Grant Read Access") { submit() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                }
            }
        }
        .padding(22).frame(width: 540, height: address == nil ? (requiresDowngradeConfirmation ? 600 : 480) : 330)
        .interactiveDismissDisabled(model.busy != nil)
        .task(id: copyLinkToken) {
            guard copyLinkToken > 0 else { return }
            copiedLink = true
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            guard !Task.isCancelled else { return }
            copiedLink = false
        }
        .task(id: copyFeedbackToken) {
            guard copyFeedbackToken > 0 else { return }
            copiedAddress = true
            do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
            guard !Task.isCancelled else { return }
            copiedAddress = false
        }
    }

    private func submit() {
        guard let account else { return }
        let service = DriveSpaces(account: account)
        if let resolved {
            let selected = model.selection, catalog = model.catalog, storage = model.storage
            model.run("Sharing", scope: .sheet) {
                let ref = try await model.queue.driveOperation("Share a copy", accounts: [account.id], onStart: { model.job = $0 }) { report in
                    try await service.share(selection: selected, catalog: catalog, from: storage, with: resolved, progress: report)
                }
                DriveRecentContactsStore.record(readers: resolved.people, for: account.id)
                address = ref.uriString()
                let link = DriveShareLink.url(for: ref)?.absoluteString ?? ref.uriString()
                shareLink = link
                copiedLinkBanner = PasteboardHelper.copyString(link)
            }
        } else {
            let original = identifier
            suggestions = []
            model.run("Looking up accounts", scope: .sheet) {
                let detailed = try await service.resolveReadersDetailed(original)
                try Task.checkCancellation()
                guard original == identifier, detailed.owner == self.account?.id else { throw DriveError.accountChanged }
                resolution = detailed
                resolved = detailed.readers
            }
        }
    }
}

struct DriveRecipientSuggestionsView: View {
    let suggestions: [DriveRecipientSuggestion]
    let onSelect: (DriveRecipientSuggestion) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(suggestions) { suggestion in
                Button {
                    onSelect(suggestion)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: suggestion.source == .recent ? "clock.arrow.circlepath" : "person.crop.circle")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(suggestion.primaryLabel)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                if let displayName = suggestion.displayName, !displayName.isEmpty {
                                    Text(displayName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            if suggestion.handle != nil {
                                Text(suggestion.did)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 4)
                        Text(suggestion.source == .recent ? "Recent" : "ATProto")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DriveTheme.subtleSurfaceFill, in: Capsule())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                if suggestion.id != suggestions.last?.id {
                    Divider()
                }
            }
        }
        .padding(6)
        .background(
            DriveTheme.recessedFill(colorScheme: colorScheme, reduceTransparency: reduceTransparency),
            in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
        )
    }
}

struct DriveReaderIssuesView: View {
    let resolution: DriveReaderResolution

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let batchIssue = resolution.batchIssue {
                Label(batchIssue, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(DriveTheme.destructiveRed)
            }
            if !resolution.issues.isEmpty {
                Label(
                    resolution.issues.count == 1
                        ? "Fix 1 recipient entry before sharing"
                        : "Fix \(resolution.issues.count) recipient entries before sharing",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.headline)
                .foregroundStyle(DriveTheme.destructiveRed)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(resolution.issues) { issue in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(DriveTheme.destructiveRed)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.entered)
                                    .fontWeight(.medium)
                                    .textSelection(.enabled)
                                Text(issue.reason.message)
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    DriveTheme.bannerFill(
                        for: DriveTheme.destructiveRed,
                        colorScheme: colorScheme,
                        contrast: contrast,
                        reduceTransparency: reduceTransparency
                    ),
                    in: RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                        .strokeBorder(DriveTheme.destructiveRed.opacity(0.32), lineWidth: 1)
                )
            }
            if !resolution.resolved.isEmpty {
                Text("Valid recipients ready (\(resolution.resolved.count)): \(resolution.resolved.map(\.entered).joined(separator: ", "))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct DriveReaderList: View {
    let readers: DriveReaders

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let count = readers.people.count
            Text("Confirm \(count) \(count == 1 ? "reader" : "readers")").font(.headline)
            ForEach(readers.people) { person in
                DriveHairline(.horizontal)
                VStack(alignment: .leading, spacing: 3) {
                    if person.entered != person.did {
                        Text(person.entered).fontWeight(.medium).textSelection(.enabled)
                    }
                    Text(person.did).font(DriveTheme.Typography.monoCallout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A selected drive root (folder == nil) is distinct from having made no choice.
struct DriveMoveTarget: Identifiable, Sendable, Hashable {
    let folder: UUID?
    let path: String
    var id: Self { self }

    struct Choices: Sendable {
        let targets: [DriveMoveTarget]
        let conflictingName: String?
    }

    static func choices(in catalog: DriveCatalog, selection: Set<UUID>, root: String) -> Choices {
        guard let sources = try? catalog.roots(of: selection), !sources.contains(where: catalog.isTrashed) else {
            return Choices(targets: [], conflictingName: nil)
        }
        // Only roots become siblings. A selected descendant stays inside its parent.
        var names = Set<String>()
        for source in sources {
            guard names.insert(DriveFormat.nameKey(source.name)).inserted else {
                return Choices(targets: [], conflictingName: source.name)
            }
        }
        let parents = Set(sources.map(\.parent))
        let singleLocation = parents.count == 1
        var targets = catalog.items.values.compactMap { item -> Self? in
            guard item.isFolder, item.trashedAt == nil, !selection.contains(item.id),
                  !(singleLocation && parents.contains(item.id)) else { return nil }
            let ancestors = catalog.ancestors(of: item)
            guard !ancestors.contains(where: { $0.trashedAt != nil || selection.contains($0.id) }) else { return nil }
            return Self(folder: item.id, path: (ancestors.map(\.name) + [item.name]).joined(separator: "/"))
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        if !singleLocation || !parents.contains(nil) { targets.insert(Self(folder: nil, path: root), at: 0) }
        return Choices(targets: targets, conflictingName: nil)
    }

    static func filtered(_ targets: [Self], by query: String) -> [Self] {
        var text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return targets }
        while text.last == "/" && text != "/" { text.removeLast() }
        if text.hasPrefix("/") {
            if text == "/" { return targets.filter { $0.folder == nil } }
            return targets.filter {
                $0.folder != nil && ("/" + $0.path).range(of: text, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
        return targets.filter { $0.path.localizedStandardContains(text) }
    }
}

private struct DriveMovePicker: View {
    @Bindable var model: DriveBrowser
    @State private var filter = ""
    @State private var choices: DriveMoveTarget.Choices?
    @State private var matches: [DriveMoveTarget] = []
    @State private var matchedFilter: String?
    @State private var destination: DriveMoveTarget?
    @FocusState private var searching: Bool

    @Environment(\.colorSchemeContrast) private var contrast

    private struct Source: Equatable {
        let revision: Int
        let selection: Set<UUID>
    }

    var body: some View {
        let selection = model.selection
        let targets = choices?.targets
        let ready = targets != nil && matchedFilter == filter && choices?.conflictingName == nil
        let visible = ready ? matches : []
        let choice = destination.flatMap { visible.contains($0) ? $0 : nil }
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.title2)
                    .foregroundStyle(DriveTheme.folderCyanGradient)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Move to Folder").font(.title2.weight(.semibold))
                    if selection.count == 1, let id = selection.first, let item = model.catalog.items[id] {
                        Text(item.name)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(selection.count.formatted()) items selected")
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ScrollViewReader { proxy in
                VStack(spacing: 8) {
                    TextField("Find a folder by name or path", text: $filter)
                        .disabled(choices?.conflictingName != nil)
                        .textFieldStyle(.roundedBorder)
                        .focused($searching)
                        .onKeyPress(.return) {
                            guard let choice else { return .ignored }
                            move(selection, to: choice)
                            return .handled
                        }
                        .onChange(of: filter) { destination = nil }
                        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                            guard key.modifiers.intersection([.shift, .control, .option, .command]).isEmpty, !visible.isEmpty else { return .ignored }
                            let down = key.key == .downArrow
                            let current = choice.flatMap { visible.firstIndex(of: $0) }
                            let next = current.map { max(0, min(visible.count - 1, $0 + (down ? 1 : -1))) }
                            let target = visible[next ?? (down ? 0 : visible.count - 1)]
                            destination = target
                            proxy.scrollTo(target)
                            return .handled
                        }
                    List(visible, selection: $destination) { target in
                        HStack(spacing: 8) {
                            Image(systemName: target.folder == nil ? "internaldrive" : "folder.fill")
                                .foregroundStyle(
                                    target.folder == nil
                                        ? AnyShapeStyle(DriveTheme.systemAccent)
                                        : AnyShapeStyle(DriveTheme.folderCyanGradient)
                                )
                                .frame(width: 18)
                            Text(formattedPath(target.path))
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .help(target.path)
                        }
                        .padding(.vertical, 3)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: DriveTheme.Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: DriveTheme.Radius.card)
                            .strokeBorder(DriveTheme.hairlineColor(contrast: contrast), lineWidth: 1)
                    )
                    .frame(height: 244)
                    .overlay {
                        if let name = choices?.conflictingName {
                            ContentUnavailableView {
                                Label("Selected items share a name", systemImage: "doc.on.doc")
                            } description: {
                                Text(verbatim: name).lineLimit(1).truncationMode(.middle).help(name)
                                Text("Rename one of these items or move them separately.")
                            }
                        } else if !ready {
                            ProgressView()
                        } else if targets?.isEmpty == true {
                            ContentUnavailableView("No other folders", systemImage: "folder",
                                                   description: Text("Create another folder before moving these items."))
                        } else if visible.isEmpty {
                            ContentUnavailableView("No matching folders", systemImage: "magnifyingglass",
                                                   description: Text("Try a different folder name or path."))
                        }
                    }
                }
            }
            DriveHairline(.horizontal)
            HStack {
                if choices?.conflictingName == nil {
                    Text(choice.map { "To: " + formattedPath($0.path) } ?? "Choose a folder with ↑ or ↓")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Button("Cancel") { model.dialog = nil }.keyboardShortcut(.cancelAction)
                Button("Move") { move(selection, to: choice) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice == nil)
            }
        }
        .frame(width: 444)
        .onAppear { searching = true }
        .task(id: Source(revision: model.catalog.revision, selection: selection)) {
            destination = nil
            matchedFilter = nil
            choices = nil
            let catalog = model.catalog
            let root = model.account == nil ? "On My Mac" : "My Drive"
            let result = await Task.detached(priority: .userInitiated) {
                DriveMoveTarget.choices(in: catalog, selection: selection, root: root)
            }.value
            guard !Task.isCancelled else { return }
            choices = result
        }
        .task(id: targets == nil ? nil : filter) {
            guard let targets else { return }
            let query = filter
            let result = await Task.detached(priority: .userInitiated) {
                DriveMoveTarget.filtered(targets, by: query)
            }.value
            guard !Task.isCancelled else { return }
            matches = result
            matchedFilter = query
        }
    }

    private func formattedPath(_ path: String) -> String {
        path.replacingOccurrences(of: "/", with: " › ")
    }

    private func move(_ selection: Set<UUID>, to choice: DriveMoveTarget?) {
        guard let choice else { return }
        model.update("Moving") { catalog in
            try catalog.move(selection, into: choice.folder)
            return selection
        }
    }
}
