import Foundation
import Observation

public enum OmniPaletteIntent: Hashable, Sendable {
    case general
    case openPublicRepository
    case openSpace
    case addAccount

    public var placeholder: String {
        switch self {
        case .general:
            "Go to a location, handle, DID, or at:space/ URI…"
        case .openPublicRepository:
            "Enter a handle or DID (e.g. alice.bsky.social, did:plc:…)…"
        case .openSpace:
            "Paste a Space URI (at:space/did:plc:…/space.swan.drive/self)…"
        case .addAccount:
            "Enter an ATProto handle to sign in (e.g. alice.bsky.social)…"
        }
    }
}

public enum OmniPaletteRowID: Hashable, Sendable {
    case location(BrowserSource)
    case openPublicRepository(String)
    case signInAccount(String)
    case openSpace(String)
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

@MainActor
@Observable
public final class OmniPaletteModel {
    public var query: String = ""
    public let intent: OmniPaletteIntent
    public private(set) var highlightedRowID: OmniPaletteRowID?
    public private(set) var detectedIdentifier: ATProtoIdentifierKind?
    public private(set) var resolutionState: OmniResolutionState = .idle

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
    private let debounceDuration: Duration
    @ObservationIgnored private var resolutionTask: Task<Void, Never>?
    @ObservationIgnored private var activeActionTask: Task<Void, Never>?

    var currentActionTask: Task<Void, Never>? {
        activeActionTask
    }

    public init(
        rows: [DriveSidebarRow],
        intent: OmniPaletteIntent = .general,
        resolver: any ATProtoIdentifierResolving = ATProtoIdentifierResolver(),
        debounceDuration: Duration = .milliseconds(220)
    ) {
        self.navigableRows = rows.filter { $0.section != .utilities }
        self.intent = intent
        self.resolver = resolver
        self.debounceDuration = debounceDuration
    }

    public func updateRows(_ rows: [DriveSidebarRow]) {
        navigableRows = rows.filter { $0.section != .utilities }
    }

    public var matchingLocations: [DriveSidebarRow] {
        DriveSidebarProjection.matching(navigableRows, query: query)
    }

    public var resolutionActions: [OmniResolutionAction] {
        guard let detectedIdentifier else { return [] }
        let resolvedRepo = resolutionState.resolvedRepository
        switch detectedIdentifier {
        case .handle(let handle):
            let openAction = OmniResolutionAction.openPublicRepository(
                identifier: handle,
                resolved: resolvedRepo
            )
            let signInAction = OmniResolutionAction.signInAccount(
                handle: handle,
                resolved: resolvedRepo
            )
            return intent == .addAccount ? [signInAction, openAction] : [openAction, signInAction]
        case .did(let did):
            return [.openPublicRepository(identifier: did, resolved: resolvedRepo)]
        case .spaceURI(let reference):
            return [.openSpace(reference)]
        case .invalidSpaceURI:
            return []
        }
    }

    public var orderedRowIDs: [OmniPaletteRowID] {
        matchingLocations.map { .location($0.source) } + resolutionActions.map(\.id)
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
        footerError ?? resolutionState.errorMessage
    }

    public func handleQueryChange(_ newQuery: String) {
        query = newQuery
        highlightedRowID = nil
        footerError = nil
        resolutionTask?.cancel()
        resolutionTask = nil

        guard let kind = ATProtoIdentifierClassification.classify(newQuery) else {
            detectedIdentifier = nil
            resolutionState = .idle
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

    public func moveSelection(delta: Int) {
        let ids = orderedRowIDs
        guard !ids.isEmpty else { return }
        let currentIndex = effectiveHighlightedRowID.flatMap { ids.firstIndex(of: $0) } ?? 0
        let nextIndex = min(max(currentIndex + delta, 0), ids.count - 1)
        highlightedRowID = ids[nextIndex]
    }

    public func cancelPendingResolution() {
        resolutionTask?.cancel()
        resolutionTask = nil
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
