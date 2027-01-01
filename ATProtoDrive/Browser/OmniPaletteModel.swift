import Foundation
import Observation
import Petrel

public enum OmniPaletteIntent: Hashable, Sendable {
    case general
    case openPublicRepository
    case openSpace
    case addAccount

    public var placeholder: String {
        placeholder(showDeveloperTools: true)
    }

    public func placeholder(showDeveloperTools: Bool) -> String {
        switch self {
        case .general:
            showDeveloperTools
                ? "Search files, locations, handles, DIDs, or at:space/ URIs…"
                : "Search files, Drive locations, or paste a share link…"
        case .openPublicRepository:
            "Enter a handle or DID (e.g. alice.bsky.social, did:plc:…)…"
        case .openSpace:
            "Paste a Space URI (at:space/did:plc:…/space.swan.drive/self)…"
        case .addAccount:
            "Enter an ATProto handle to sign in (e.g. alice.bsky.social)…"
        }
    }
}

public enum OmniSpaceDestination: Equatable, Sendable {
    case sharedDrive(uri: String)
    case teamDrives(uri: String)
    case personalDrive
    case rawSpacesInspector(uri: String)

    public static func resolve(
        spaceType: String,
        authorityDID: String,
        canonicalURI: String,
        accountDID: String,
        intent: OmniPaletteIntent = .general,
        showDeveloperTools: Bool = false
    ) -> OmniSpaceDestination {
        if showDeveloperTools && intent == .openSpace {
            return .rawSpacesInspector(uri: canonicalURI)
        }
        switch spaceType {
        case SpaceDriveStorage.shareType:
            return .sharedDrive(uri: canonicalURI)
        case DriveV3GroupHost.teamDriveSpaceType:
            return .teamDrives(uri: canonicalURI)
        case SpaceDriveStorage.personalType where !accountDID.isEmpty && authorityDID == accountDID:
            return .personalDrive
        default:
            return .rawSpacesInspector(uri: canonicalURI)
        }
    }

    @MainActor
    public static func apply(
        _ destination: OmniSpaceDestination,
        accountDID: String,
        session: BrowserSession,
        userDefaults: UserDefaults = .standard
    ) {
        switch destination {
        case .sharedDrive(let uri):
            let source: BrowserSource = .account(did: accountDID, destination: .sharedDrive)
            session.dismissOmniPalette()
            session.selectSource(source)
            var path = BrowserPath(source: source)
            path.driveShareURI = uri
            session.navigate(to: path)
        case .teamDrives(let uri):
            TeamDriveLocalStore.addCustomSpaceURI(uri, for: accountDID, userDefaults: userDefaults)
            let source: BrowserSource = .account(did: accountDID, destination: .teamDrives)
            session.dismissOmniPalette()
            session.selectSource(source)
            var path = BrowserPath(source: source)
            path.driveTeamSpaceURI = uri
            session.navigate(to: path)
        case .personalDrive:
            session.dismissOmniPalette()
            session.selectSource(.account(did: accountDID, destination: .drive))
        case .rawSpacesInspector(let uri):
            session.pendingOpenSpaceURI = uri
            session.dismissOmniPalette()
            session.selectSource(.account(did: accountDID, destination: .spaces))
        }
    }
}

public enum OmniPaletteRowID: Hashable, Sendable {
    case driveFile(String)
    case location(BrowserSource)
    case openPublicRepository(String)
    case signInAccount(String)
    case openSpace(String)
}

public struct OmniDriveFileMatch: Identifiable, Hashable, Sendable {
    public let id: String
    public let itemID: UUID
    public let parentFolderID: UUID?
    public let name: String
    public let isFolder: Bool
    public let fileExtension: String
    public let typeLabel: String
    public let workspaceID: String
    public let workspaceTitle: String
    public let folderPath: String
    public let matchedByContent: Bool
    public let targetPath: BrowserPath

    public init(
        id: String,
        itemID: UUID,
        parentFolderID: UUID?,
        name: String,
        isFolder: Bool,
        fileExtension: String,
        typeLabel: String,
        workspaceID: String,
        workspaceTitle: String,
        folderPath: String,
        matchedByContent: Bool,
        targetPath: BrowserPath
    ) {
        self.id = id
        self.itemID = itemID
        self.parentFolderID = parentFolderID
        self.name = name
        self.isFolder = isFolder
        self.fileExtension = fileExtension
        self.typeLabel = typeLabel
        self.workspaceID = workspaceID
        self.workspaceTitle = workspaceTitle
        self.folderPath = folderPath
        self.matchedByContent = matchedByContent
        self.targetPath = targetPath
    }

    public var provenanceSubtitle: String {
        if folderPath.isEmpty {
            return workspaceTitle
        }
        return "\(workspaceTitle) · \(folderPath)"
    }

    public var symbolName: String {
        if isFolder { return "folder.fill" }
        switch fileExtension.lowercased() {
        case "md", "markdown", "txt", "rtf", "log", "json", "csv", "yaml", "yml", "pdf":
            return "doc.text.fill"
        case "png", "jpg", "jpeg", "gif", "heic", "webp", "svg":
            return "photo.fill"
        case "mp4", "mov", "mkv", "webm":
            return "film.fill"
        case "mp3", "m4a", "wav", "flac":
            return "waveform"
        case "zip", "tar", "gz", "dmg":
            return "archivebox.fill"
        default:
            return "doc.fill"
        }
    }
}

public struct OmniDriveSearchResponse: Equatable, Sendable {
    public let matches: [OmniDriveFileMatch]
    public let omittedLockedWorkspaceCount: Int

    public init(matches: [OmniDriveFileMatch], omittedLockedWorkspaceCount: Int) {
        self.matches = matches
        self.omittedLockedWorkspaceCount = omittedLockedWorkspaceCount
    }

    public static let empty = OmniDriveSearchResponse(matches: [], omittedLockedWorkspaceCount: 0)
}

@MainActor
public protocol OmniDriveFileSearching: AnyObject {
    func searchFilenames(query: String, limit: Int) -> OmniDriveSearchResponse
    func searchLocalContent(
        query: String,
        excludingIDs: Set<String>,
        limit: Int
    ) async -> [OmniDriveFileMatch]
}

public enum OmniResolutionAction: Identifiable, Hashable, Sendable {
    case openPublicRepository(identifier: String, resolved: ResolvedRepository?)
    case signInAccount(handle: String, resolved: ResolvedRepository?)
    case openSpace(SpaceURIReference)

    public var id: OmniPaletteRowID {
        switch self {
        case .openPublicRepository(let identifier, _):
            .openPublicRepository(identifier)
        case .signInAccount(let handle, _):
            .signInAccount(handle)
        case .openSpace(let ref):
            .openSpace(ref.canonicalURI)
        }
    }
}

public enum OmniResolutionState: Hashable, Sendable {
    case idle
    case resolving(ATProtoIdentifierKind)
    case resolved(OmniResolutionResult)
    case failed(ATProtoIdentifierKind, String)

    public var isResolving: Bool {
        if case .resolving = self { return true }
        return false
    }

    public var resolvedRepository: ResolvedRepository? {
        guard case .resolved(.repository(let repo)) = self else { return nil }
        return repo
    }

    public var resolvedSpace: SpaceURIReference? {
        guard case .resolved(.space(let ref)) = self else { return nil }
        return ref
    }

    public var errorMessage: String? {
        guard case .failed(_, let message) = self else { return nil }
        return message
    }
}

public enum OmniPaletteActionKind: Equatable, Sendable {
    case openPublicRepository
    case signIn(handle: String)
    case openSpace
}

public typealias OmniPaletteActionCompletion = @MainActor () -> Void

public struct OmniLocationGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let symbolName: String
    public let rows: [DriveSidebarRow]

    public init(id: String, title: String, symbolName: String, rows: [DriveSidebarRow]) {
        self.id = id
        self.title = title
        self.symbolName = symbolName
        self.rows = rows
    }
}

@MainActor
@Observable
public final class OmniPaletteModel {
    public var query: String = ""
    public let intent: OmniPaletteIntent
    public private(set) var activeIntent: OmniPaletteIntent
    public private(set) var showDeveloperTools: Bool
    public private(set) var highlightedRowID: OmniPaletteRowID?
    public private(set) var detectedIdentifier: ATProtoIdentifierKind?
    public private(set) var extractedIdentifierNote: String?
    public private(set) var normalizedIdentifierQuery: String?
    public private(set) var resolutionState: OmniResolutionState = .idle
    public private(set) var matchingDriveFiles: [OmniDriveFileMatch] = []
    public private(set) var omittedLockedWorkspaceCount = 0

    public var selectedSpaceAccountDID: String = ""
    public private(set) var activeActionID: UUID?
    public private(set) var activeActionKind: OmniPaletteActionKind?
    public var footerError: String?

    public var isSigningIn: Bool {
        if case .signIn = activeActionKind { return true }
        return false
    }

    public var signingInHandle: String? {
        if case .signIn(let handle) = activeActionKind { return handle }
        return nil
    }

    public var isOpeningRepository: Bool {
        activeActionKind == .openPublicRepository
    }

    public var isOpeningSpace: Bool {
        activeActionKind == .openSpace
    }

    public var isBusy: Bool {
        activeActionID != nil
    }

    private var navigableRows: [DriveSidebarRow]
    private let resolver: any ATProtoIdentifierResolving
    private let driveSearcher: (any OmniDriveFileSearching)?
    private let driveFileResultLimit = 8
    private let debounceDuration: Duration
    @ObservationIgnored private var resolutionTask: Task<Void, Never>?
    @ObservationIgnored private var contentSearchTask: Task<Void, Never>?
    @ObservationIgnored private var activeActionTask: Task<Void, Never>?

    var currentActionTask: Task<Void, Never>? {
        activeActionTask
    }

    public init(
        rows: [DriveSidebarRow],
        intent: OmniPaletteIntent = .general,
        showDeveloperTools: Bool = false,
        resolver: any ATProtoIdentifierResolving = ATProtoIdentifierResolver(),
        driveSearcher: (any OmniDriveFileSearching)? = nil,
        debounceDuration: Duration = .milliseconds(220)
    ) {
        self.navigableRows = rows.filter { $0.section != .utilities }
        self.intent = intent
        self.activeIntent = intent
        self.showDeveloperTools = showDeveloperTools
        self.resolver = resolver
        self.driveSearcher = driveSearcher
        self.debounceDuration = debounceDuration
    }

    public func updateRows(_ rows: [DriveSidebarRow]) {
        navigableRows = rows.filter { $0.section != .utilities }
    }

    public func updateShowDeveloperTools(_ showDeveloperTools: Bool) {
        self.showDeveloperTools = showDeveloperTools
        if !showDeveloperTools && activeIntent != intent && (activeIntent == .openPublicRepository || activeIntent == .openSpace) {
            activeIntent = .general
        }
        highlightedRowID = nil
    }

    public var visibleIntents: [OmniPaletteIntent] {
        var intents: [OmniPaletteIntent] = [.general]
        if showDeveloperTools || intent == .openPublicRepository {
            intents.append(.openPublicRepository)
        }
        if showDeveloperTools || intent == .openSpace {
            intents.append(.openSpace)
        }
        intents.append(.addAccount)
        return intents
    }

    private var ownedAccountDIDs: Set<String> {
        var dids = Set(navigableRows.compactMap(\.accountDID))
        if !selectedSpaceAccountDID.isEmpty {
            dids.insert(selectedSpaceAccountDID)
        }
        return dids
    }

    public func isDriveSpaceAllowed(_ reference: SpaceURIReference) -> Bool {
        switch reference.spaceType {
        case SpaceDriveStorage.shareType, DriveV3GroupHost.teamDriveSpaceType:
            return true
        case SpaceDriveStorage.personalType:
            if !selectedSpaceAccountDID.isEmpty {
                return reference.authorityDID == selectedSpaceAccountDID
            }
            return ownedAccountDIDs.contains(reference.authorityDID)
        default:
            return false
        }
    }

    public var developerToolsRequiredMessage: String? {
        guard !showDeveloperTools, case .spaceURI(let reference) = detectedIdentifier else {
            return nil
        }
        guard !isDriveSpaceAllowed(reference) else {
            return nil
        }
        if reference.spaceType == SpaceDriveStorage.personalType {
            return "Enable Show Developer Tools in Settings to inspect another account's Drive Space."
        }
        return "Enable Show Developer Tools in Settings to open non-Drive Spaces (\(reference.spaceType))."
    }

    public func selectIntent(_ nextIntent: OmniPaletteIntent) {
        activeIntent = nextIntent
        highlightedRowID = nil
        footerError = nil
    }

    /// Normalizes pasted Bluesky profile URLs and non-space `at://` record URIs into
    /// their repository authority handle or DID while leaving handles, DIDs, and Space URIs intact.
    nonisolated public static func normalizedIdentifierInput(
        from rawInput: String
    ) -> (normalized: String, note: String?) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else {
            return (trimmed, nil)
        }

        // Preserve canonical and legacy Space URIs for direct classification.
        if trimmed.hasPrefix("at:space") {
            return (trimmed, nil)
        }
        if trimmed.hasPrefix("at://") {
            let rest = trimmed.dropFirst("at://".count)
            if let slash = rest.firstIndex(of: "/") {
                let path = rest[rest.index(after: slash)...]
                if path == "space" || path.hasPrefix("space/") {
                    return (trimmed, nil)
                }
                let authority = String(rest[..<slash])
                if !authority.isEmpty {
                    return (authority, "Repository from AT URI")
                }
            } else if !rest.isEmpty {
                return (String(rest), "Repository from AT URI")
            }
            return (trimmed, nil)
        }

        // Extract profile handle or DID from pasted Bluesky web URLs.
        let urlCandidate = trimmed.hasPrefix("bsky.app/") ? "https://\(trimmed)" : trimmed
        if let components = URLComponents(string: urlCandidate),
           let host = components.host?.lowercased(),
           host == "bsky.app" || host == "www.bsky.app" {
            let segments = components.path
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if segments.count >= 2, segments[0] == "profile" {
                let authority = segments[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !authority.isEmpty {
                    return (authority, "Extracted from Bluesky URL")
                }
            }
        }

        // Extract ATProtoDrive share deep links (`blue.catbird.atprotodrive://share?...`,
        // `atprotodrive://share?...`, and clean path forms) via DriveShareLink.parse.
        if let url = URL(string: trimmed), let shareRef = DriveShareLink.parse(url) {
            return (shareRef.uriString(), "ATProtoDrive Share Link")
        }

        return (trimmed, nil)
    }

    public var matchingLocations: [DriveSidebarRow] {
        let direct = DriveSidebarProjection.matching(navigableRows, query: query)
        if !direct.isEmpty {
            return direct
        }
        if let normalized = normalizedIdentifierQuery, normalized != query.trimmingCharacters(in: .whitespacesAndNewlines) {
            return DriveSidebarProjection.matching(navigableRows, query: normalized)
        }
        return []
    }

    public var groupedLocationSections: [OmniLocationGroup] {
        let matches = matchingLocations
        guard !matches.isEmpty else { return [] }

        var libraryRows: [DriveSidebarRow] = []
        var accountOrder: [String] = []
        var accountRows: [String: [DriveSidebarRow]] = [:]
        var accountTitles: [String: String] = [:]
        var recentRows: [DriveSidebarRow] = []

        for row in matches {
            switch row.section {
            case .library:
                libraryRows.append(row)
            case .account(let did):
                if accountRows[did] == nil {
                    accountOrder.append(did)
                    accountRows[did] = []
                    accountTitles[did] = row.locationName
                }
                accountRows[did, default: []].append(row)
            case .openedAndRecent:
                recentRows.append(row)
            case .utilities:
                break
            }
        }

        var groups: [OmniLocationGroup] = []
        if !libraryRows.isEmpty {
            groups.append(OmniLocationGroup(
                id: "library",
                title: "On My Mac",
                symbolName: "laptopcomputer",
                rows: libraryRows
            ))
        }
        for did in accountOrder {
            guard let rows = accountRows[did], !rows.isEmpty else { continue }
            let label = accountTitles[did] ?? did
            groups.append(OmniLocationGroup(
                id: "account:\(did)",
                title: label,
                symbolName: "person.crop.circle",
                rows: rows
            ))
        }
        if !recentRows.isEmpty {
            groups.append(OmniLocationGroup(
                id: "recent",
                title: "Recent Repositories",
                symbolName: "clock.arrow.circlepath",
                rows: recentRows
            ))
        }
        return groups
    }

    public var resolutionActions: [OmniResolutionAction] {
        guard let detectedIdentifier else { return [] }
        let resolvedRepo = resolutionState.resolvedRepository
        switch detectedIdentifier {
        case .handle(let handle):
            let signInAction = OmniResolutionAction.signInAccount(
                handle: handle,
                resolved: resolvedRepo
            )
            guard showDeveloperTools else {
                return [signInAction]
            }
            let openAction = OmniResolutionAction.openPublicRepository(
                identifier: handle,
                resolved: resolvedRepo
            )
            return activeIntent == .addAccount ? [signInAction, openAction] : [openAction, signInAction]
        case .did(let did):
            guard showDeveloperTools else { return [] }
            return [.openPublicRepository(identifier: did, resolved: resolvedRepo)]
        case .spaceURI(let reference):
            guard showDeveloperTools || isDriveSpaceAllowed(reference) else { return [] }
            return [.openSpace(reference)]
        case .invalidSpaceURI:
            return []
        }
    }

    public var orderedRowIDs: [OmniPaletteRowID] {
        let fileIDs = matchingDriveFiles.map { OmniPaletteRowID.driveFile($0.id) }
        let locationIDs = groupedLocationSections.flatMap { group in
            group.rows.map { OmniPaletteRowID.location($0.source) }
        }
        let actionIDs = resolutionActions.map(\.id)
        if activeIntent != .general {
            return actionIDs + fileIDs + locationIDs
        }
        return fileIDs + locationIDs + actionIDs
    }

    public var effectiveHighlightedRowID: OmniPaletteRowID? {
        let allIDs = orderedRowIDs
        guard !allIDs.isEmpty else { return nil }
        if let highlightedRowID, allIDs.contains(highlightedRowID) {
            return highlightedRowID
        }
        // When a live ATProto identifier is detected (handle, DID, or Space URI),
        // default highlight to the primary live resolution action so Return commits directly.
        if let firstResolution = resolutionActions.first {
            return firstResolution.id
        }
        return allIDs.first
    }

    /// Handle available for the secondary `Cmd+Return` OAuth sign-in shortcut.
    public var signInHandleForShortcut: String? {
        if let handle = detectedIdentifier?.handleValue {
            return handle
        }
        if let resolvedHandle = resolutionState.resolvedRepository?.handle, !resolvedHandle.isEmpty {
            return resolvedHandle
        }
        return nil
    }

    /// Combined error to render inline in the palette footer.
    public var activeInlineError: String? {
        footerError ?? resolutionState.errorMessage ?? developerToolsRequiredMessage
    }

    public func handleQueryChange(_ newQuery: String) {
        query = newQuery
        highlightedRowID = nil
        footerError = nil
        resolutionTask?.cancel()
        resolutionTask = nil
        contentSearchTask?.cancel()
        contentSearchTask = nil

        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            matchingDriveFiles = []
            omittedLockedWorkspaceCount = 0
        } else if let driveSearcher {
            let response = driveSearcher.searchFilenames(query: trimmed, limit: driveFileResultLimit)
            matchingDriveFiles = response.matches
            omittedLockedWorkspaceCount = response.omittedLockedWorkspaceCount
        } else {
            matchingDriveFiles = []
            omittedLockedWorkspaceCount = 0
        }

        let extracted = Self.normalizedIdentifierInput(from: newQuery)
        normalizedIdentifierQuery = extracted.normalized.isEmpty ? nil : extracted.normalized
        extractedIdentifierNote = extracted.note

        guard let kind = ATProtoIdentifierClassification.classify(extracted.normalized) else {
            detectedIdentifier = nil
            extractedIdentifierNote = nil
            resolutionState = .idle
            scheduleLocalContentSearch(trimmed: trimmed, rawQuery: newQuery)
            return
        }

        detectedIdentifier = kind

        switch kind {
        case .spaceURI(let reference):
            resolutionState = .resolved(.space(reference))
            return
        case .invalidSpaceURI:
            resolutionState = .failed(
                kind,
                "Invalid Space URI. Expected at:space/{authorityDID}/{spaceType}/{skey}."
            )
            return
        case .handle, .did:
            resolutionState = .resolving(kind)
            let resolver = self.resolver
            let delay = self.debounceDuration
            resolutionTask = Task { [weak self] in
                do {
                    if delay > .zero {
                        try await Task.sleep(for: delay)
                    }
                    try Task.checkCancellation()
                    let result = try await resolver.resolve(kind)
                    try Task.checkCancellation()
                    guard let self, self.detectedIdentifier == kind else { return }
                    self.resolutionState = .resolved(result)
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, self.detectedIdentifier == kind else { return }
                    let message: String
                    if let failure = error as? BrowserFailure {
                        message = failure.localizedDescription
                    } else {
                        message = error.localizedDescription
                    }
                    self.resolutionState = .failed(kind, message)
                }
            }
        }
    }

    private func scheduleLocalContentSearch(trimmed: String, rawQuery: String) {
        guard let driveSearcher,
              trimmed.count >= 2,
              matchingDriveFiles.count < driveFileResultLimit else {
            return
        }
        let delay = debounceDuration
        let existingIDs = Set(matchingDriveFiles.map(\.id))
        let remainingLimit = max(1, driveFileResultLimit - matchingDriveFiles.count)
        contentSearchTask = Task { [weak self] in
            do {
                if delay > .zero {
                    try await Task.sleep(for: delay)
                }
                try Task.checkCancellation()
                let contentMatches = await driveSearcher.searchLocalContent(
                    query: trimmed,
                    excludingIDs: existingIDs,
                    limit: remainingLimit
                )
                try Task.checkCancellation()
                guard let self, self.query == rawQuery, !contentMatches.isEmpty else { return }
                var merged = self.matchingDriveFiles
                var seen = Set(merged.map(\.id))
                for match in contentMatches where seen.insert(match.id).inserted {
                    merged.append(match)
                    if merged.count >= self.driveFileResultLimit { break }
                }
                self.matchingDriveFiles = merged
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    public func moveSelection(delta: Int) {
        let ids = orderedRowIDs
        guard !ids.isEmpty else { return }
        let currentIndex = effectiveHighlightedRowID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let count = ids.count
        let nextIndex = ((currentIndex + delta) % count + count) % count
        highlightedRowID = ids[nextIndex]
    }

    public func cancelPendingResolution() {
        resolutionTask?.cancel()
        resolutionTask = nil
        contentSearchTask?.cancel()
        contentSearchTask = nil
    }

    public func isCurrentAction(_ id: UUID) -> Bool {
        activeActionID == id
    }

    @discardableResult
    public func runAction(
        _ kind: OmniPaletteActionKind,
        operation: @escaping @MainActor () async throws -> OmniPaletteActionCompletion?,
        errorMessage: @escaping @MainActor (Error) -> String? = { error in
            if error is CancellationError { return nil }
            return error.localizedDescription
        }
    ) -> UUID? {
        guard !isBusy else { return nil }

        let actionID = UUID()
        activeActionID = actionID
        activeActionKind = kind
        footerError = nil

        activeActionTask = Task { @MainActor [weak self] in
            defer {
                self?.finishActionIfCurrent(actionID)
            }
            do {
                let commit = try await operation()
                guard let self, self.isCurrentAction(actionID), !Task.isCancelled else { return }
                commit?()
            } catch {
                guard let self, self.isCurrentAction(actionID), !Task.isCancelled else { return }
                if let message = errorMessage(error) {
                    self.footerError = message
                }
            }
        }

        return actionID
    }

    public func cancelActiveAction() {
        activeActionID = nil
        activeActionKind = nil
        let task = activeActionTask
        activeActionTask = nil
        task?.cancel()
    }

    private func finishActionIfCurrent(_ actionID: UUID) {
        guard activeActionID == actionID else { return }
        activeActionID = nil
        activeActionKind = nil
        activeActionTask = nil
    }
}
