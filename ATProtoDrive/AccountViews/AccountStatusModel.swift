//
//  AccountStatusModel.swift
//  ATProtoDrive
//

import AppKit
import Foundation
import Observation
import Petrel
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Connection Status

public enum AccountConnectionStatus: String, Hashable, Sendable {
    case connected
    case connectedNoSpaces
    case reconnecting
    case needsAttention
    case disconnected

    public var displayTitle: String {
        switch self {
        case .connected:
            return "Connected"
        case .connectedNoSpaces:
            return "Connected (No Spaces)"
        case .reconnecting:
            return "Reconnecting…"
        case .needsAttention:
            return "Needs Attention"
        case .disconnected:
            return "Disconnected"
        }
    }

    public var symbolName: String {
        switch self {
        case .connected:
            return "checkmark.circle.fill"
        case .connectedNoSpaces:
            return "info.circle.fill"
        case .reconnecting:
            return "arrow.triangle.2.circlepath.circle.fill"
        case .needsAttention:
            return "exclamationmark.triangle.fill"
        case .disconnected:
            return "xmark.circle.fill"
        }
    }
}

// MARK: - Closed Two-Action Account Control Catalog

public enum AccountControlAction: String, CaseIterable, Hashable, Sendable {
    case reconnect
    case removeFromApp
}

public enum AccountControlRole: String, Hashable, Sendable {
    case standard
    case destructive
}

public struct AccountControlDescriptor: Identifiable, Hashable, Sendable {
    public let action: AccountControlAction
    public let title: String
    public let subtitle: String
    public let systemImage: String
    public let role: AccountControlRole

    public var id: AccountControlAction { action }

    public init(
        action: AccountControlAction,
        title: String,
        subtitle: String,
        systemImage: String,
        role: AccountControlRole
    ) {
        self.action = action
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.role = role
    }
}

/// Strictly closed catalog of the ONLY two account controls exposed in ATProtoDrive.
public enum AccountControlCatalog {
    public static let actions: [AccountControlDescriptor] = [
        AccountControlDescriptor(
            action: .reconnect,
            title: "Reconnect Account",
            subtitle: "Re-authenticate this exact account via OAuth without affecting other connected accounts.",
            systemImage: "arrow.triangle.2.circlepath",
            role: .standard
        ),
        AccountControlDescriptor(
            action: .removeFromApp,
            title: "Remove from ATProtoDrive",
            subtitle: "Remove local credentials and saved connections. Your server data, offline Drive and backups stay intact.",
            systemImage: "minus.circle",
            role: .destructive
        )
    ]
}

// MARK: - Scope Summary

public struct ScopeSummaryItem: Identifiable, Hashable, Sendable {
    public var id: String { rawScope }
    public let rawScope: String
    public let category: String
    public let detail: String

    public init(rawScope: String, category: String, detail: String) {
        self.rawScope = rawScope
        self.category = category
        self.detail = detail
    }
}

public enum ScopeDiffStatus: String, Hashable, Sendable {
    case matched
    case missing
    case extra

    public var displayTitle: String {
        switch self {
        case .matched:
            return "Granted"
        case .missing:
            return "Missing"
        case .extra:
            return "Extra"
        }
    }
}

public struct ScopeDiffEntry: Identifiable, Hashable, Sendable {
    public var id: String { rawScope }
    public let rawScope: String
    public let summary: ScopeSummaryItem
    public let status: ScopeDiffStatus
    public let isRequested: Bool
    public let isGranted: Bool

    public init(
        rawScope: String,
        summary: ScopeSummaryItem,
        status: ScopeDiffStatus,
        isRequested: Bool,
        isGranted: Bool
    ) {
        self.rawScope = rawScope
        self.summary = summary
        self.status = status
        self.isRequested = isRequested
        self.isGranted = isGranted
    }
}

public struct OAuthScopeDiff: Hashable, Sendable {
    public let entries: [ScopeDiffEntry]
    public let grantedScopesReported: Bool

    public init(entries: [ScopeDiffEntry], grantedScopesReported: Bool) {
        self.entries = entries
        self.grantedScopesReported = grantedScopesReported
    }

    public var matchedCount: Int {
        entries.filter { $0.status == .matched }.count
    }

    public var missingCount: Int {
        entries.filter { $0.status == .missing }.count
    }

    public var extraCount: Int {
        entries.filter { $0.status == .extra }.count
    }

    public var hasMissingGrants: Bool {
        missingCount > 0
    }
}

// MARK: - Live Diagnostic Probes

public enum AccountDiagnosticProbeTarget: String, CaseIterable, Identifiable, Hashable, Sendable {
    case pds = "#atproto_pds"
    case kem = "#atproto_kem"
    case spaceHost = "#atproto_space_host"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .pds:
            return "Personal Data Server Service"
        case .kem:
            return "Spaces Author P-256 KEM Key"
        case .spaceHost:
            return "Dedicated Space Host Service"
        }
    }

    public var isRequired: Bool {
        self == .pds
    }
}

public enum AccountProbeOutcome: Hashable, Sendable {
    case reachable(statusCode: Int, detail: String)
    case verifiedKey(detail: String)
    case missing(detail: String)
    case unreachable(statusCode: Int?, detail: String)

    public var isHealthy: Bool {
        switch self {
        case .reachable, .verifiedKey:
            return true
        case .missing, .unreachable:
            return false
        }
    }

    public var statusSummary: String {
        switch self {
        case .reachable(let statusCode, _):
            return "HTTP \(statusCode)"
        case .verifiedKey:
            return "Key Verified"
        case .missing:
            return "Not Published"
        case .unreachable(let statusCode, _):
            if let statusCode {
                return "HTTP \(statusCode)"
            }
            return "Unreachable"
        }
    }

    public var detail: String {
        switch self {
        case .reachable(_, let detail),
             .verifiedKey(let detail),
             .missing(let detail),
             .unreachable(_, let detail):
            return detail
        }
    }
}

public struct AccountDiagnosticProbeResult: Hashable, Sendable {
    public let target: AccountDiagnosticProbeTarget
    public let outcome: AccountProbeOutcome
    public let latencyMilliseconds: Int
    public let probedAt: Date

    public init(
        target: AccountDiagnosticProbeTarget,
        outcome: AccountProbeOutcome,
        latencyMilliseconds: Int,
        probedAt: Date = Date()
    ) {
        self.target = target
        self.outcome = outcome
        self.latencyMilliseconds = max(0, latencyMilliseconds)
        self.probedAt = probedAt
    }

    public var isHealthy: Bool {
        outcome.isHealthy
    }

    public var latencyText: String {
        "\(latencyMilliseconds) ms"
    }
}

public typealias EndpointProbeTransport = @Sendable (URL) async throws -> Int

// MARK: - Diagnostics Snapshot

public struct AccountDiagnosticsSnapshot: Hashable, Sendable {
    public static let currentSpaceProtocolProfile = "2026-11-12 alpha"
    public static let currentSpaceProtocolDisplayName = "November 12, 2026"

    public let did: String
    public let handle: String
    public let authMode: AccountStore.AuthModeType
    public let resolvedPDSURL: URL?
    public let declaredHandle: String?
    public let hasSpaceKEMKey: Bool
    public let hasSpaceHostService: Bool
    public let spaceHostURL: URL?
    public let requestedScopes: [String]
    public let grantedScopes: [String]
    public let spaceProtocolProfile: String
    public let status: AccountConnectionStatus
    public let checkedAt: Date
    public let diagnosticNote: String?

    public init(
        did: String,
        handle: String,
        authMode: AccountStore.AuthModeType,
        resolvedPDSURL: URL?,
        declaredHandle: String?,
        hasSpaceKEMKey: Bool,
        hasSpaceHostService: Bool,
        spaceHostURL: URL?,
        requestedScopes: [String],
        grantedScopes: [String] = [],
        spaceProtocolProfile: String = AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
        status: AccountConnectionStatus,
        checkedAt: Date = Date(),
        diagnosticNote: String? = nil
    ) {
        self.did = did
        self.handle = handle
        self.authMode = authMode
        self.resolvedPDSURL = resolvedPDSURL
        self.declaredHandle = declaredHandle
        self.hasSpaceKEMKey = hasSpaceKEMKey
        self.hasSpaceHostService = hasSpaceHostService
        self.spaceHostURL = spaceHostURL
        self.requestedScopes = requestedScopes
        self.grantedScopes = grantedScopes
        self.spaceProtocolProfile = spaceProtocolProfile
        self.status = status
        self.checkedAt = checkedAt
        self.diagnosticNote = diagnosticNote
    }

    public var hasValidPDSService: Bool {
        resolvedPDSURL != nil
    }

    public var supportsSpaces: Bool {
        hasValidPDSService && hasSpaceKEMKey && hasSpaceHostService
    }

    public var missingSpacesCapabilities: [String] {
        var missing: [String] = []
        if !hasSpaceKEMKey {
            missing.append("#atproto_kem")
        }
        if !hasSpaceHostService {
            missing.append("#atproto_space_host")
        }
        return missing
    }

    public var authModeDisplayTitle: String {
        switch authMode {
        case .cab:
            return "CAB Confidential"
        case .publicOAuth:
            return "Public OAuth"
        }
    }

    public var authModeDescription: String {
        switch authMode {
        case .cab:
            return "Client Assertion Backend (DPoP-bound confidential OAuth client)"
        case .publicOAuth:
            return "Native public OAuth client (PAR, PKCE, and DPoP)"
        }
    }
}

// MARK: - Session Inspector Seam

public struct AccountSessionDiagnosticInfo: Hashable, Sendable {
    public let activeDID: String?
    public let activeHandle: String?
    public let activePDSURL: URL?
    public let grantedScopes: Set<String>

    public init(
        activeDID: String? = nil,
        activeHandle: String? = nil,
        activePDSURL: URL? = nil,
        grantedScopes: Set<String> = []
    ) {
        self.activeDID = activeDID
        self.activeHandle = activeHandle
        self.activePDSURL = activePDSURL
        self.grantedScopes = grantedScopes
    }
}

public typealias AccountSessionInspector = @Sendable (AccountStore.Account) async -> AccountSessionDiagnosticInfo

// MARK: - AccountStatusModel

@MainActor
@Observable
public final class AccountStatusModel {
    public private(set) var snapshotsByDID: [String: AccountDiagnosticsSnapshot] = [:]
    public private(set) var currentAccountDID: String?
    public private(set) var loadingDIDs: Set<String> = []
    public private(set) var errorByDID: [String: String] = [:]
    public private(set) var probeResultsByDID: [String: [AccountDiagnosticProbeTarget: AccountDiagnosticProbeResult]] = [:]
    public private(set) var probingTargetsByDID: [String: Set<AccountDiagnosticProbeTarget>] = [:]

    private let fetchDocument: DIDDocumentFetch
    private let sessionInspector: AccountSessionInspector
    private let probeEndpoint: EndpointProbeTransport
    private let allowLocalhostDevelopment: Bool
    private let now: @Sendable () -> Date
    private var generationByDID: [String: Int] = [:]

    public var snapshot: AccountDiagnosticsSnapshot? {
        guard let currentAccountDID else { return nil }
        return snapshotsByDID[currentAccountDID]
    }

    public var isLoading: Bool {
        if let currentAccountDID {
            return loadingDIDs.contains(currentAccountDID)
        }
        return !loadingDIDs.isEmpty
    }

    public var errorMessage: String? {
        guard let currentAccountDID else { return nil }
        return errorByDID[currentAccountDID]
    }

    public func snapshot(for did: String) -> AccountDiagnosticsSnapshot? {
        snapshotsByDID[did]
    }

    public func isLoading(for did: String) -> Bool {
        loadingDIDs.contains(did)
    }

    public func errorMessage(for did: String) -> String? {
        errorByDID[did]
    }

    public func probeResult(
        for did: String,
        target: AccountDiagnosticProbeTarget
    ) -> AccountDiagnosticProbeResult? {
        probeResultsByDID[did]?[target]
    }

    public func isProbing(
        did: String,
        target: AccountDiagnosticProbeTarget
    ) -> Bool {
        probingTargetsByDID[did]?.contains(target) == true
    }

    public func isProbingAny(for did: String) -> Bool {
        !(probingTargetsByDID[did]?.isEmpty ?? true)
    }

    public init(
        fetchDocument: DIDDocumentFetch? = nil,
        sessionInspector: AccountSessionInspector? = nil,
        probeEndpoint: EndpointProbeTransport? = nil,
        allowLocalhostDevelopment: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.allowLocalhostDevelopment = allowLocalhostDevelopment
        self.fetchDocument = fetchDocument ?? DIDDocumentPDSResolver.makeLiveFetch(
            allowLocalhostDevelopment: allowLocalhostDevelopment
        )
        self.sessionInspector = sessionInspector ?? Self.liveSessionInspector
        self.probeEndpoint = probeEndpoint ?? Self.liveEndpointProbe
        self.now = now
    }

    nonisolated public static let liveEndpointProbe: EndpointProbeTransport = { url in
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return http.statusCode
    }

    nonisolated public static let liveSessionInspector: AccountSessionInspector = { account in
        let info = await account.client.getActiveAccountInfo()
        let grantedScopes = await account.client.getGrantedScopes(for: account.id)
        return AccountSessionDiagnosticInfo(
            activeDID: info.did,
            activeHandle: info.handle,
            activePDSURL: info.pdsURL,
            grantedScopes: grantedScopes
        )
    }

    // MARK: - Loading Exact-DID Diagnostics

    public func load(account: AccountStore.Account) async {
        let did = account.id
        currentAccountDID = did

        let nextGeneration = (generationByDID[did] ?? 0) &+ 1
        generationByDID[did] = nextGeneration
        loadingDIDs.insert(did)
        errorByDID.removeValue(forKey: did)

        defer {
            if generationByDID[did] == nextGeneration {
                loadingDIDs.remove(did)
            }
        }

        let requestedScopes = Self.parseScopes(from: AccountStore.scope)
        let sessionInfo = await sessionInspector(account)
        guard !Task.isCancelled, generationByDID[did] == nextGeneration else { return }

        let grantedScopes = sessionInfo.grantedScopes.sorted()
        let effectiveHandle = !account.handle.isEmpty
            ? account.handle
            : (sessionInfo.activeHandle ?? "")

        let sessionMismatchNote: String?
        if let activeDID = sessionInfo.activeDID, activeDID != did {
            sessionMismatchNote = "Active client session DID (\(activeDID)) does not match expected account DID (\(did)). Reconnect this account."
        } else {
            sessionMismatchNote = nil
        }

        do {
            let documentURL = try DIDDocumentPDSResolver.documentURL(
                for: did,
                allowLocalhostDevelopment: allowLocalhostDevelopment
            )
            let (statusCode, data) = try await fetchDocument(documentURL)
            guard !Task.isCancelled, generationByDID[did] == nextGeneration else { return }

            guard (200 ... 299).contains(statusCode) else {
                throw BrowserFailure.http(endpoint: documentURL.absoluteString, statusCode: statusCode)
            }
            guard let data, !data.isEmpty else {
                throw BrowserFailure.decodeFailure(endpoint: documentURL.absoluteString, statusCode: statusCode)
            }

            let document: DIDDocument
            do {
                document = try JSONDecoder().decode(DIDDocument.self, from: data)
            } catch {
                throw BrowserFailure.decodeFailure(endpoint: documentURL.absoluteString, statusCode: statusCode)
            }

            let evaluated = Self.evaluateDocument(
                document,
                expectedDID: did,
                handle: effectiveHandle,
                authMode: account.authMode,
                requestedScopes: requestedScopes,
                grantedScopes: grantedScopes,
                sessionMismatchNote: sessionMismatchNote,
                allowLocalhostDevelopment: allowLocalhostDevelopment,
                checkedAt: now()
            )

            snapshotsByDID[did] = evaluated
            if evaluated.status == .needsAttention {
                errorByDID[did] = evaluated.diagnosticNote
            } else {
                errorByDID.removeValue(forKey: did)
            }
        } catch is CancellationError {
            return
        } catch {
            if (error as? URLError)?.code == .cancelled || Task.isCancelled || generationByDID[did] != nextGeneration {
                return
            }

            let failure = BrowserFailure.normalize(error)
            let note = [sessionMismatchNote, failure.errorDescription ?? error.localizedDescription]
                .compactMap { $0 }
                .joined(separator: " ")

            let fallbackPDS = sessionInfo.activePDSURL.flatMap {
                try? DIDDocumentPDSResolver.canonicalPDSOrigin(
                    from: $0,
                    allowLocalhostDevelopment: allowLocalhostDevelopment
                )
            }

            snapshotsByDID[did] = AccountDiagnosticsSnapshot(
                did: did,
                handle: effectiveHandle,
                authMode: account.authMode,
                resolvedPDSURL: fallbackPDS,
                declaredHandle: nil,
                hasSpaceKEMKey: false,
                hasSpaceHostService: false,
                spaceHostURL: nil,
                requestedScopes: requestedScopes,
                grantedScopes: grantedScopes,
                spaceProtocolProfile: AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
                status: .needsAttention,
                checkedAt: now(),
                diagnosticNote: note
            )
            errorByDID[did] = note
        }
    }

    public func markReconnecting(for account: AccountStore.Account) {
        let did = account.id
        currentAccountDID = did
        let existing = snapshotsByDID[did]
        snapshotsByDID[did] = AccountDiagnosticsSnapshot(
            did: did,
            handle: existing?.handle ?? account.handle,
            authMode: existing?.authMode ?? account.authMode,
            resolvedPDSURL: existing?.resolvedPDSURL,
            declaredHandle: existing?.declaredHandle,
            hasSpaceKEMKey: existing?.hasSpaceKEMKey ?? false,
            hasSpaceHostService: existing?.hasSpaceHostService ?? false,
            spaceHostURL: existing?.spaceHostURL,
            requestedScopes: existing?.requestedScopes ?? Self.parseScopes(from: AccountStore.scope),
            grantedScopes: existing?.grantedScopes ?? [],
            spaceProtocolProfile: existing?.spaceProtocolProfile ?? AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
            status: .reconnecting,
            checkedAt: now(),
            diagnosticNote: "Waiting for OAuth re-authentication…"
        )
    }

    public func markDisconnected(
        did: String,
        handle: String = "",
        authMode: AccountStore.AuthModeType = .publicOAuth
    ) {
        currentAccountDID = did
        let existing = snapshotsByDID[did]
        snapshotsByDID[did] = AccountDiagnosticsSnapshot(
            did: did,
            handle: existing?.handle ?? handle,
            authMode: existing?.authMode ?? authMode,
            resolvedPDSURL: existing?.resolvedPDSURL,
            declaredHandle: existing?.declaredHandle,
            hasSpaceKEMKey: existing?.hasSpaceKEMKey ?? false,
            hasSpaceHostService: existing?.hasSpaceHostService ?? false,
            spaceHostURL: existing?.spaceHostURL,
            requestedScopes: existing?.requestedScopes ?? Self.parseScopes(from: AccountStore.scope),
            grantedScopes: [],
            spaceProtocolProfile: existing?.spaceProtocolProfile ?? AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
            status: .disconnected,
            checkedAt: now(),
            diagnosticNote: "This account is not currently connected in ATProtoDrive."
        )
    }

    // MARK: - Live Endpoint & Key Probing

    public func probe(
        target: AccountDiagnosticProbeTarget,
        for account: AccountStore.Account
    ) async -> AccountDiagnosticProbeResult {
        let did = account.id
        var active = probingTargetsByDID[did] ?? []
        active.insert(target)
        probingTargetsByDID[did] = active

        defer {
            var remaining = probingTargetsByDID[did] ?? []
            remaining.remove(target)
            if remaining.isEmpty {
                probingTargetsByDID.removeValue(forKey: did)
            } else {
                probingTargetsByDID[did] = remaining
            }
        }

        if snapshotsByDID[did] == nil {
            await load(account: account)
        }

        let snapshot = snapshotsByDID[did]
        let result: AccountDiagnosticProbeResult

        switch target {
        case .pds:
            if let pdsURL = snapshot?.resolvedPDSURL {
                result = await runHTTPProbe(
                    target: .pds,
                    baseURL: pdsURL
                )
            } else {
                result = AccountDiagnosticProbeResult(
                    target: .pds,
                    outcome: .missing(detail: "Missing or invalid #atproto_pds endpoint in DID document"),
                    latencyMilliseconds: 0,
                    probedAt: now()
                )
            }

        case .kem:
            result = await runKEMProbe(for: did)

        case .spaceHost:
            if let spaceHostURL = snapshot?.spaceHostURL {
                result = await runHTTPProbe(
                    target: .spaceHost,
                    baseURL: spaceHostURL
                )
            } else {
                result = AccountDiagnosticProbeResult(
                    target: .spaceHost,
                    outcome: .missing(detail: "Not published (uses #atproto_pds)"),
                    latencyMilliseconds: 0,
                    probedAt: now()
                )
            }
        }

        var results = probeResultsByDID[did] ?? [:]
        results[target] = result
        probeResultsByDID[did] = results
        return result
    }

    public func probeAll(for account: AccountStore.Account) async {
        if snapshotsByDID[account.id] == nil {
            await load(account: account)
        }
        for target in AccountDiagnosticProbeTarget.allCases {
            _ = await probe(target: target, for: account)
        }
    }

    private func runHTTPProbe(
        target: AccountDiagnosticProbeTarget,
        baseURL: URL
    ) async -> AccountDiagnosticProbeResult {
        let probeURL = baseURL.appendingPathComponent("xrpc").appendingPathComponent("_health")
        let clock = ContinuousClock()
        let start = clock.now

        do {
            let statusCode = try await probeEndpoint(probeURL)
            let elapsedMs = Self.milliseconds(since: start, on: clock)
            if (200 ... 399).contains(statusCode) {
                return AccountDiagnosticProbeResult(
                    target: target,
                    outcome: .reachable(statusCode: statusCode, detail: "\(baseURL.absoluteString) responded HTTP \(statusCode)"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            } else {
                return AccountDiagnosticProbeResult(
                    target: target,
                    outcome: .unreachable(statusCode: statusCode, detail: "\(baseURL.absoluteString) returned HTTP \(statusCode)"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            }
        } catch {
            let elapsedMs = Self.milliseconds(since: start, on: clock)
            let failure = BrowserFailure.normalize(error)
            return AccountDiagnosticProbeResult(
                target: target,
                outcome: .unreachable(statusCode: nil, detail: failure.errorDescription ?? error.localizedDescription),
                latencyMilliseconds: elapsedMs,
                probedAt: now()
            )
        }
    }

    private func runKEMProbe(for did: String) async -> AccountDiagnosticProbeResult {
        let clock = ContinuousClock()
        let start = clock.now

        do {
            let documentURL = try DIDDocumentPDSResolver.documentURL(
                for: did,
                allowLocalhostDevelopment: allowLocalhostDevelopment
            )
            let (statusCode, data) = try await fetchDocument(documentURL)
            let elapsedMs = Self.milliseconds(since: start, on: clock)

            guard (200 ... 299).contains(statusCode) else {
                return AccountDiagnosticProbeResult(
                    target: .kem,
                    outcome: .unreachable(statusCode: statusCode, detail: "DID document lookup returned HTTP \(statusCode)"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            }
            guard let data, !data.isEmpty,
                  let document = try? JSONDecoder().decode(DIDDocument.self, from: data) else {
                return AccountDiagnosticProbeResult(
                    target: .kem,
                    outcome: .unreachable(statusCode: statusCode, detail: "Failed to decode DID document"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            }

            do {
                _ = try SpaceHostResolver.authorKEMKey(from: document, expectedDID: did)
                return AccountDiagnosticProbeResult(
                    target: .kem,
                    outcome: .verifiedKey(detail: "Self-controlled P-256 KEM key verified in DID document"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            } catch {
                return AccountDiagnosticProbeResult(
                    target: .kem,
                    outcome: .missing(detail: "No valid #atproto_kem key published in DID document"),
                    latencyMilliseconds: elapsedMs,
                    probedAt: now()
                )
            }
        } catch {
            let elapsedMs = Self.milliseconds(since: start, on: clock)
            let failure = BrowserFailure.normalize(error)
            return AccountDiagnosticProbeResult(
                target: .kem,
                outcome: .unreachable(statusCode: nil, detail: failure.errorDescription ?? error.localizedDescription),
                latencyMilliseconds: elapsedMs,
                probedAt: now()
            )
        }
    }

    nonisolated private static func milliseconds(
        since start: ContinuousClock.Instant,
        on clock: ContinuousClock
    ) -> Int {
        let duration = clock.now - start
        let secondsMs = duration.components.seconds * 1_000
        let fracMs = duration.components.attoseconds / 1_000_000_000_000_000
        return max(0, Int(secondsMs + fracMs))
    }

    // MARK: - Pure Document & Scope Evaluation

    nonisolated public static func diffScopes(
        requested: [String],
        granted: [String]
    ) -> OAuthScopeDiff {
        let grantedReported = !granted.isEmpty
        let grantedSet = Set(granted)
        let requestedSet = Set(requested)
        var entries: [ScopeDiffEntry] = []
        var seen = Set<String>()

        for scope in requested where seen.insert(scope).inserted {
            let isGranted = grantedSet.contains(scope)
            entries.append(
                ScopeDiffEntry(
                    rawScope: scope,
                    summary: summarizeScope(scope),
                    status: isGranted ? .matched : .missing,
                    isRequested: true,
                    isGranted: isGranted
                )
            )
        }

        for scope in granted where !requestedSet.contains(scope) && seen.insert(scope).inserted {
            entries.append(
                ScopeDiffEntry(
                    rawScope: scope,
                    summary: summarizeScope(scope),
                    status: .extra,
                    isRequested: false,
                    isGranted: true
                )
            )
        }

        return OAuthScopeDiff(entries: entries, grantedScopesReported: grantedReported)
    }

    nonisolated public static func parseScopes(from scopeString: String) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for token in scopeString.split(whereSeparator: \.isWhitespace) {
            let scope = String(token)
            if !scope.isEmpty, seen.insert(scope).inserted {
                result.append(scope)
            }
        }
        return result
    }

    nonisolated public static func summarizeScope(_ rawScope: String) -> ScopeSummaryItem {
        if rawScope == "atproto" {
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "Core",
                detail: "Base AT Protocol OAuth identity scope"
            )
        }
        if rawScope.hasPrefix("space:") {
            var details: [String] = []
            if rawScope.contains("manage=") {
                details.append("Space management")
            }
            if rawScope.contains("action=") || rawScope.contains("collection=") {
                details.append("Space record access")
            }
            let detailText = details.isEmpty
                ? "Permissioned Space access scope"
                : details.joined(separator: " & ")
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "Spaces",
                detail: detailText
            )
        }
        if rawScope.hasPrefix("repo:") {
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "Repository",
                detail: "Public repository write permission"
            )
        }
        if rawScope.hasPrefix("blob:") {
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "Blobs",
                detail: "Blob upload permission"
            )
        }
        if rawScope.hasPrefix("rpc:") {
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "RPC",
                detail: "Audience-qualified service RPC permission"
            )
        }
        if rawScope.hasPrefix("transition:") {
            return ScopeSummaryItem(
                rawScope: rawScope,
                category: "Transition",
                detail: "Legacy transition scope"
            )
        }
        return ScopeSummaryItem(
            rawScope: rawScope,
            category: "Custom",
            detail: "OAuth scope token"
        )
    }

    nonisolated public static func evaluateDocument(
        _ document: DIDDocument,
        expectedDID: String,
        handle: String,
        authMode: AccountStore.AuthModeType,
        requestedScopes: [String],
        grantedScopes: [String] = [],
        sessionMismatchNote: String? = nil,
        allowLocalhostDevelopment: Bool = false,
        checkedAt: Date = Date()
    ) -> AccountDiagnosticsSnapshot {
        // Strict exact-DID identity check before reading any service or key.
        guard document.id == expectedDID else {
            let note = [
                sessionMismatchNote,
                "DID document identity mismatch: expected \(expectedDID), got \(document.id)."
            ]
            .compactMap { $0 }
            .joined(separator: " ")

            return AccountDiagnosticsSnapshot(
                did: expectedDID,
                handle: handle,
                authMode: authMode,
                resolvedPDSURL: nil,
                declaredHandle: nil,
                hasSpaceKEMKey: false,
                hasSpaceHostService: false,
                spaceHostURL: nil,
                requestedScopes: requestedScopes,
                grantedScopes: grantedScopes,
                spaceProtocolProfile: AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
                status: .needsAttention,
                checkedAt: checkedAt,
                diagnosticNote: note
            )
        }

        var notes: [String] = []
        if let sessionMismatchNote {
            notes.append(sessionMismatchNote)
        }

        // 1. Verify #atproto_pds and extract declaredHandle via DIDDocumentPDSResolver.
        var resolvedPDSURL: URL?
        var declaredHandle: String?
        var pdsFailure = false

        do {
            let identity = try DIDDocumentPDSResolver.validatedIdentity(
                from: document,
                expectedDID: expectedDID,
                allowLocalhostDevelopment: allowLocalhostDevelopment
            )
            resolvedPDSURL = identity.pdsURL
            declaredHandle = identity.declaredHandle
        } catch {
            pdsFailure = true
            let failure = BrowserFailure.normalize(error)
            notes.append(failure.errorDescription ?? error.localizedDescription)
            declaredHandle = extractDeclaredHandle(from: document)
        }

        // 2. Verify #atproto_kem (single self-controlled P-256 KEM key for Spaces).
        let hasSpaceKEMKey: Bool
        do {
            _ = try SpaceHostResolver.authorKEMKey(from: document, expectedDID: expectedDID)
            hasSpaceKEMKey = true
        } catch {
            hasSpaceKEMKey = false
            notes.append("No valid #atproto_kem key published in DID document; Spaces requiring author KEM keys may be unavailable.")
        }

        // 3. Check #atproto_space_host strictly (never fall back to #atproto_pds).
        let expectedSpaceHostID = "\(expectedDID)#atproto_space_host"
        let spaceHostMatches = document.service.filter { service in
            (service.id == "#atproto_space_host" || service.id == expectedSpaceHostID)
                && service.type == "AtprotoSpaceHost"
        }

        var hasSpaceHostService = false
        var spaceHostURL: URL?

        if spaceHostMatches.count == 1, let candidate = spaceHostMatches.first {
            if let canonicalURL = try? DIDDocumentPDSResolver.canonicalPDSOrigin(
                from: candidate.serviceEndpoint,
                allowLocalhostDevelopment: allowLocalhostDevelopment
            ) {
                hasSpaceHostService = true
                spaceHostURL = canonicalURL
            } else {
                notes.append("#atproto_space_host endpoint is malformed and was ignored.")
            }
        } else if spaceHostMatches.count > 1 {
            notes.append("Multiple #atproto_space_host entries found; strict policy ignores ambiguous service entries.")
        } else {
            notes.append("No #atproto_space_host service published in DID document; My Drive and Spaces require a Spaces-capable host.")
        }

        let status: AccountConnectionStatus
        if pdsFailure || sessionMismatchNote != nil {
            status = .needsAttention
        } else if !hasSpaceKEMKey || !hasSpaceHostService {
            status = .connectedNoSpaces
        } else {
            status = .connected
        }

        let diagnosticNote = notes.isEmpty ? nil : notes.joined(separator: " ")

        return AccountDiagnosticsSnapshot(
            did: expectedDID,
            handle: handle,
            authMode: authMode,
            resolvedPDSURL: resolvedPDSURL,
            declaredHandle: declaredHandle,
            hasSpaceKEMKey: hasSpaceKEMKey,
            hasSpaceHostService: hasSpaceHostService,
            spaceHostURL: spaceHostURL,
            requestedScopes: requestedScopes,
            grantedScopes: grantedScopes,
            spaceProtocolProfile: AccountDiagnosticsSnapshot.currentSpaceProtocolProfile,
            status: status,
            checkedAt: checkedAt,
            diagnosticNote: diagnosticNote
        )
    }

    nonisolated private static func extractDeclaredHandle(from document: DIDDocument) -> String? {
        for entry in document.alsoKnownAs where entry.hasPrefix("at://") {
            let candidate = String(entry.dropFirst("at://".count))
            if (try? Handle(handleString: candidate)) != nil {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Redacted Diagnostics Support Bundle

enum SupportBundleRedactor {
    /// Strict text redactor for support bundle diagnostic strings.
    /// Removes URLs, query parameters, OAuth/Bearer tokens, JWTs, 40-character
    /// Labyrinth recovery codes, and local filesystem paths.
    static func redact(_ raw: String?, maxLength: Int = 200) -> String? {
        guard let sanitized = BrowserFailure.sanitizeServerDetail(raw, maxLength: maxLength) else {
            return nil
        }
        var text = sanitized
        let extraPatterns: [(String, String)] = [
            (#"file://[^\s]+"#, "[redacted-path]"),
            (#"\"[^\"]*\.[A-Za-z0-9]{1,12}\""#, "\"[redacted-file]\""),
            (#"“[^”]*\.[A-Za-z0-9]{1,12}”"#, "“[redacted-file]”")
        ]
        for (pattern, replacement) in extraPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Returns only scheme + host (+ optional port) for a URL, dropping path, query, and userinfo.
    static func sanitizedOrigin(for url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host, !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

/// Strictly allowlist-encoded diagnostics archive for user-initiated export.
/// Never includes OAuth tokens, Keychain items, Labyrinth recovery codes,
/// plaintext file contents, or user file and folder names.
struct RedactedSupportBundle: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    struct AccountSummary: Codable, Equatable, Sendable {
        let did: String
        let authMode: String?
        let connectionStatus: String
        let pdsOrigin: String?
        let hasValidPDSService: Bool
        let hasSpaceKEMKey: Bool
        let hasSpaceHostService: Bool
        let spaceProtocolProfile: String?
        let requestedScopeCount: Int
        let grantedScopeCount: Int
        let missingScopeCount: Int
        let checkedAt: Date?
        let sanitizedDiagnosticNote: String?
    }

    struct FinderSummary: Codable, Equatable, Sendable {
        let isMounted: Bool
        let isUserEnabled: Bool
        let domainSyncState: String?
        let pendingChangesCount: Int
        let lastCheckedAt: Date?
        let lastSyncedAt: Date?
        let sanitizedLastError: String?
        let syncAgentStatus: String
        let backgroundSyncEnabled: Bool
        let syncPaused: Bool
    }

    struct FootprintSummary: Codable, Equatable, Sendable {
        let objectsCacheBytes: Int64
        let offlineReplicaBytes: Int64
        let encryptedBackupsBytes: Int64
        let totalBytes: Int64
    }

    struct TransferErrorSummary: Codable, Equatable, Sendable {
        let source: String
        let kind: String
        let state: String
        let byteSize: Int64
        let timestamp: Date
        let sanitizedError: String
    }

    let schemaVersion: Int
    let generatedAt: Date
    let appVersion: String
    let appBuild: String
    let macOSVersion: String
    let account: AccountSummary?
    let finder: FinderSummary
    let localFootprint: FootprintSummary
    let recentTransferErrors: [TransferErrorSummary]

    static func syncAgentStatusLabel(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return "Enabled"
        case .requiresApproval:
            return "Requires Approval in System Settings"
        case .notRegistered:
            return "Not Registered"
        case .notFound:
            return "Not Found"
        @unknown default:
            return "Unknown"
        }
    }

    static func build(
        generatedAt: Date = Date(),
        appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "Unknown",
        appBuild: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "Unknown",
        macOSVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        accountDID: String?,
        authMode: AccountStore.AuthModeType?,
        snapshot: AccountDiagnosticsSnapshot?,
        finderMounted: Bool,
        finderUserEnabled: Bool,
        domainStatus: DriveDomainSyncStatus?,
        syncAgentStatus: SMAppService.Status,
        backgroundSyncEnabled: Bool,
        syncPaused: Bool,
        localFootprint: DriveLocalFootprint,
        transferJobs: [TransferJobRecord]
    ) -> RedactedSupportBundle {
        let accountSummary: AccountSummary?
        if let did = snapshot?.did ?? accountDID {
            let requested = snapshot?.requestedScopes ?? AccountStatusModel.parseScopes(from: AccountStore.scope)
            let granted = snapshot?.grantedScopes ?? []
            let diff = AccountStatusModel.diffScopes(requested: requested, granted: granted)
            accountSummary = AccountSummary(
                did: did,
                authMode: (snapshot?.authMode ?? authMode)?.rawValue,
                connectionStatus: (snapshot?.status ?? .connected).rawValue,
                pdsOrigin: SupportBundleRedactor.sanitizedOrigin(for: snapshot?.resolvedPDSURL),
                hasValidPDSService: snapshot?.hasValidPDSService ?? false,
                hasSpaceKEMKey: snapshot?.hasSpaceKEMKey ?? false,
                hasSpaceHostService: snapshot?.hasSpaceHostService ?? false,
                spaceProtocolProfile: snapshot?.spaceProtocolProfile,
                requestedScopeCount: requested.count,
                grantedScopeCount: granted.count,
                missingScopeCount: diff.missingCount,
                checkedAt: snapshot?.checkedAt,
                sanitizedDiagnosticNote: SupportBundleRedactor.redact(snapshot?.diagnosticNote)
            )
        } else {
            accountSummary = nil
        }

        let finderSummary = FinderSummary(
            isMounted: finderMounted,
            isUserEnabled: finderUserEnabled,
            domainSyncState: domainStatus?.state.rawValue,
            pendingChangesCount: domainStatus?.pendingChangesCount ?? 0,
            lastCheckedAt: domainStatus?.lastCheckedAt,
            lastSyncedAt: domainStatus?.lastSyncedAt,
            sanitizedLastError: SupportBundleRedactor.redact(domainStatus?.lastError),
            syncAgentStatus: syncAgentStatusLabel(syncAgentStatus),
            backgroundSyncEnabled: backgroundSyncEnabled,
            syncPaused: syncPaused
        )

        let footprintSummary = FootprintSummary(
            objectsCacheBytes: localFootprint.objectsCacheBytes,
            offlineReplicaBytes: localFootprint.offlineReplicaBytes,
            encryptedBackupsBytes: localFootprint.encryptedBackupsBytes,
            totalBytes: localFootprint.totalBytes
        )

        var errors: [TransferErrorSummary] = []

        if let domainStatus {
            for item in domainStatus.transferItems where item.state == .failed || item.state == .conflict {
                let message = SupportBundleRedactor.redact(item.errorMessage) ?? item.state.rawValue
                errors.append(TransferErrorSummary(
                    source: "finder",
                    kind: item.direction.rawValue,
                    state: item.state.rawValue,
                    byteSize: item.byteSize,
                    timestamp: item.updatedAt,
                    sanitizedError: message
                ))
            }
        }

        for job in transferJobs where job.state == .failed {
            if let did = accountDID, !job.requiredAccountDIDs.isEmpty, !job.requiredAccountDIDs.contains(did) {
                continue
            }
            let message = SupportBundleRedactor.redact(job.errorMessage) ?? job.state.rawValue
            errors.append(TransferErrorSummary(
                source: "transferQueue",
                kind: job.kind.rawValue,
                state: job.state.rawValue,
                byteSize: job.totalBytes ?? job.bytesCompleted,
                timestamp: job.updatedAt,
                sanitizedError: message
            ))
        }

        errors.sort { $0.timestamp > $1.timestamp }
        let boundedErrors = Array(errors.prefix(25))

        return RedactedSupportBundle(
            schemaVersion: currentSchemaVersion,
            generatedAt: generatedAt,
            appVersion: appVersion,
            appBuild: appBuild,
            macOSVersion: macOSVersion,
            account: accountSummary,
            finder: finderSummary,
            localFootprint: footprintSummary,
            recentTransferErrors: boundedErrors
        )
    }

    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    @MainActor
    static func presentExportSavePanel(bundle: RedactedSupportBundle) throws -> URL? {
        let data = try bundle.encodedJSON()
        let panel = NSSavePanel()
        panel.title = "Export Support Bundle"
        panel.message = "This diagnostics file is redacted and excludes OAuth tokens, Keychain items, recovery codes, and file or folder names."
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let stamp = ISO8601DateFormatter().string(from: bundle.generatedAt)
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "ATProtoDrive-Support-Bundle-\(stamp).json"

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return url
    }
}
