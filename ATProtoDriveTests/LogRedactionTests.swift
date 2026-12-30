//
//  LogRedactionTests.swift
//  ATProtoDriveTests
//

import Foundation
@testable import Petrel
import Testing
@testable import ATProtoDrive
@testable import DriveCore

@Suite("LogRedaction Tests")
struct LogRedactionTests {

    private enum SamplePrivateError: LocalizedError {
        case failed(path: String, did: String)

        var errorDescription: String? {
            switch self {
            case .failed(let path, let did):
                return "Failed reading \(path) for \(did)"
            }
        }
    }

    @Test("NSError redacts localizedDescription, paths, DIDs, and handles while preserving domain and code")
    func testNSErrorRedaction() {
        let sensitiveDescription =
            "Could not open /Users/alice/Documents/alice.example.com-did:plc:alice123456.atprotodrivebackup"
        let error = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [
                NSLocalizedDescriptionKey: sensitiveDescription,
                NSFilePathErrorKey: "/Users/alice/Documents/secret.atprotodrivebackup"
            ]
        )

        let metadata = error.redactedLogMetadata
        let summary = error.redactedLogSummary

        #expect(metadata.domain == NSCocoaErrorDomain)
        #expect(metadata.code == NSFileReadNoSuchFileError)
        #expect(metadata.xrpcError == nil)
        #expect(metadata.reason == nil)
        #expect(summary == "domain=\(NSCocoaErrorDomain) code=\(NSFileReadNoSuchFileError)")
        #expect(!summary.contains("/Users/alice"))
        #expect(!summary.contains("alice.example.com"))
        #expect(!summary.contains("did:plc:alice123456"))
        #expect(!summary.contains("secret.atprotodrivebackup"))
        #expect(!summary.contains("Could not open"))
    }

    @Test("URLError redacts failing URLs and localized descriptions while preserving domain and code")
    func testURLErrorRedaction() {
        let failingURLString =
            "https://pds.example.com/xrpc/com.atproto.space.getSpace"
            + "?space=at:space/did:plc:alice123/com.example.drive/private-skey"
        let offlineDescription =
            "The Internet connection appears to be offline for alice.example.com (\(failingURLString))"
        let error = URLError(
            .notConnectedToInternet,
            userInfo: [
                NSURLErrorFailingURLStringErrorKey: failingURLString,
                NSLocalizedDescriptionKey: offlineDescription
            ]
        )

        let metadata = error.redactedLogMetadata
        let summary = error.redactedLogSummary

        #expect(metadata.domain == URLError.errorDomain)
        #expect(metadata.code == URLError.notConnectedToInternet.rawValue)
        #expect(summary == "domain=\(URLError.errorDomain) code=\(URLError.notConnectedToInternet.rawValue)")
        #expect(!summary.contains("pds.example.com"))
        #expect(!summary.contains("did:plc:alice123"))
        #expect(!summary.contains("private-skey"))
        #expect(!summary.contains("alice.example.com"))
        #expect(!summary.contains("offline"))
    }

    @Test("ATProtoXRPCError logs status code and symbolic error only, excluding message and errorDescription")
    func testATProtoXRPCErrorRedaction() {
        let error = ATProtoXRPCError(
            error: "SpaceDeleted",
            message: "Space at:space/did:plc:alice123/com.example.drive/secret-skey was deleted by alice.example.com",
            statusCode: 400
        )

        let metadata = error.redactedLogMetadata
        let summary = error.redactedLogSummary

        #expect(metadata.domain == "ATProtoXRPCError")
        #expect(metadata.code == 400)
        #expect(metadata.xrpcError == "SpaceDeleted")
        #expect(summary == "domain=ATProtoXRPCError code=400 xrpcError=SpaceDeleted")
        #expect(!summary.contains("did:plc:alice123"))
        #expect(!summary.contains("secret-skey"))
        #expect(!summary.contains("alice.example.com"))
        #expect(!summary.contains("was deleted"))
    }

    @Test("ATProtoXRPCError falls back to unknown for blank, unfamiliar, multiline, and non-symbolic error strings")
    func testATProtoXRPCErrorUntrustedSymbolFallbacks() {
        let untrustedSymbols = [
            "",
            "   \n ",
            "UnfamiliarServerCode",
            "CustomTenantError_AcmeCorp",
            "SpaceDeleted\nforged=true",
            "SpaceDeleted\n",
            "Line1\r\nLine2",
            " SpaceDeleted ",
            "did:plc:alice123 /Users/alice/secret",
            "Error: bad request (alice.example.com)!",
            "../etc/passwd"
        ]

        for rawSymbol in untrustedSymbols {
            let error = ATProtoXRPCError(
                error: rawSymbol,
                message: "Raw server body containing /tmp/private-file and did:plc:alice123",
                statusCode: 502
            )

            let metadata = error.redactedLogMetadata
            let summary = error.redactedLogSummary

            #expect(metadata.domain == "ATProtoXRPCError")
            #expect(metadata.code == 502)
            #expect(metadata.xrpcError == "unknown")
            #expect(summary == "domain=ATProtoXRPCError code=502 xrpcError=unknown")
            #expect(!summary.contains("\n"))
            #expect(!summary.contains("\r"))
            #expect(!summary.contains("/tmp/private-file"))
            #expect(!summary.contains("did:plc:alice123"))
            #expect(!summary.contains("alice.example.com"))
            #expect(!summary.contains("UnfamiliarServerCode"))
            #expect(!summary.contains("CustomTenantError"))
            #expect(!summary.contains("forged"))
            #expect(!summary.contains("passwd"))
        }
    }

    @Test("NSError falls back to unknown domain for blank, unfamiliar, multiline, and non-symbolic domains")
    func testNSErrorUntrustedDomainFallbacks() {
        let untrustedDomains = [
            "",
            "   \n ",
            "com.example.UnfamiliarCustomDomain",
            "TenantSpecificDomain_Alice",
            "NSCocoaErrorDomain\ninjected=true",
            "NSURLErrorDomain\n",
            "Line1\r\nLine2",
            " NSCocoaErrorDomain ",
            "did:plc:alice123 /Users/alice/secret",
            "Domain with spaces & symbols! (alice.example.com)",
            "https://pds.example.com/private-skey"
        ]

        for rawDomain in untrustedDomains {
            let error = NSError(
                domain: rawDomain,
                code: 42,
                userInfo: [
                    NSLocalizedDescriptionKey: "Sensitive details for did:plc:alice123"
                ]
            )

            let metadata = error.redactedLogMetadata
            let summary = error.redactedLogSummary

            #expect(metadata.domain == "unknown")
            #expect(metadata.code == 42)
            #expect(metadata.xrpcError == nil)
            #expect(metadata.reason == nil)
            #expect(summary == "domain=unknown code=42")
            #expect(!summary.contains("\n"))
            #expect(!summary.contains("\r"))
            #expect(!summary.contains("UnfamiliarCustomDomain"))
            #expect(!summary.contains("TenantSpecificDomain"))
            #expect(!summary.contains("injected"))
            #expect(!summary.contains("did:plc:alice123"))
            #expect(!summary.contains("alice.example.com"))
            #expect(!summary.contains("pds.example.com"))
            #expect(!summary.contains("Sensitive details"))
        }
    }

    @Test("SpaceCredentialError logs fixed domain, code, and safe case reason without host, evidence, or messages")
    func testSpaceCredentialErrorRedaction() {
        let authRefused = SpaceCredentialError.authorizationRefused(
            host: "private-host.example.com",
            error: "UserNotAuthorized",
            message: "did:plc:alice123 is not a member of space-secret"
        )
        let authSummary = authRefused.redactedLogSummary
        #expect(authRefused.redactedLogMetadata.domain == "SpaceCredentialError")
        #expect(authRefused.redactedLogMetadata.reason == "authorizationRefused")
        #expect(authSummary.contains("domain=SpaceCredentialError"))
        #expect(authSummary.contains("reason=authorizationRefused"))
        #expect(!authSummary.contains("private-host.example.com"))
        #expect(!authSummary.contains("did:plc:alice123"))
        #expect(!authSummary.contains("space-secret"))
        #expect(!authSummary.contains("not a member"))

        let tokenRejected = SpaceCredentialError.tokenRejected(
            host: "swan.example.com",
            error: "InvalidDelegationToken",
            message: "Rejected delegation token for alice.example.com",
            evidence: "secret-evidence-token"
        )
        let tokenSummary = tokenRejected.redactedLogSummary
        #expect(tokenRejected.redactedLogMetadata.domain == "SpaceCredentialError")
        #expect(tokenRejected.redactedLogMetadata.reason == "tokenRejected")
        #expect(tokenSummary.contains("domain=SpaceCredentialError"))
        #expect(tokenSummary.contains("reason=tokenRejected"))
        #expect(!tokenSummary.contains("swan.example.com"))
        #expect(!tokenSummary.contains("alice.example.com"))
        #expect(!tokenSummary.contains("secret-evidence-token"))
        #expect(!tokenSummary.contains("Rejected delegation token"))

        let exchangeFailed = SpaceCredentialError.exchangeFailed(
            statusCode: 500,
            message: "Upstream error for did:plc:alice123"
        )
        let exchangeSummary = exchangeFailed.redactedLogSummary
        #expect(exchangeFailed.redactedLogMetadata.domain == "SpaceCredentialError")
        #expect(exchangeFailed.redactedLogMetadata.reason == "exchangeFailed")
        #expect(exchangeSummary.contains("domain=SpaceCredentialError"))
        #expect(exchangeSummary.contains("reason=exchangeFailed"))
        #expect(!exchangeSummary.contains("did:plc:alice123"))
        #expect(!exchangeSummary.contains("Upstream error"))
    }

    @Test("SpaceDeletionError logs fixed domain without leaking spaceType")
    func testSpaceDeletionErrorRedaction() {
        let error = SpaceDeletionError.protectedDriveSpace(SpaceDriveStorage.personalType)
        let metadata = error.redactedLogMetadata
        let summary = error.redactedLogSummary

        #expect(metadata.domain == "SpaceDeletionError")
        #expect(summary == "domain=SpaceDeletionError code=\(metadata.code)")
        #expect(!summary.contains(SpaceDriveStorage.personalType))
        #expect(!summary.contains("Cannot delete"))
    }

    @Test("Unfamiliar custom Swift LocalizedError falls back to unknown domain and excludes errorDescription")
    func testCustomSwiftLocalizedErrorRedaction() {
        let error = SamplePrivateError.failed(
            path: "/Users/alice/Library/Application Support/ATProtoDrive/Backups/space-skey.atprotodrivebackup",
            did: "did:plc:alice123"
        )

        let metadata = error.redactedLogMetadata
        let summary = error.redactedLogSummary

        #expect(metadata.domain == "unknown")
        #expect(summary == "domain=unknown code=\(metadata.code)")
        #expect(!summary.contains("SamplePrivateError"))
        #expect(!summary.contains("/Users/alice"))
        #expect(!summary.contains("did:plc:alice123"))
        #expect(!summary.contains("Failed reading"))
    }

    @Test("Original UI error classification preserves server details even when log redaction falls back to unknown")
    func testOriginalUIErrorPreservedUnchanged() {
        let rawError = ATProtoXRPCError(
            error: "UnfamiliarServerError\nDetails",
            message: "Detailed server message for UI display",
            statusCode: 500
        )

        #expect(rawError.redactedLogMetadata.xrpcError == "unknown")
        #expect(rawError.redactedLogSummary == "domain=ATProtoXRPCError code=500 xrpcError=unknown")

        let classified = SpaceDetailModel.classifyError(rawError)
        #expect(classified.logCategory == "general")
        #expect(classified.message.contains("Detailed server message for UI display"))
    }

    @Test("SpaceDetailModel.ErrorState.logCategory returns fixed category names without associated messages")
    func testErrorStateLogCategory() {
        let sensitive = "did:plc:alice123 /Users/alice/secret"
        #expect(SpaceDetailModel.ErrorState.reconsentNeeded(sensitive).logCategory == "reconsentNeeded")
        #expect(SpaceDetailModel.ErrorState.tombstone(sensitive).logCategory == "tombstone")
        #expect(SpaceDetailModel.ErrorState.authorizationRefused(sensitive).logCategory == "authorizationRefused")
        #expect(SpaceDetailModel.ErrorState.tokenRejected(sensitive).logCategory == "tokenRejected")
        #expect(SpaceDetailModel.ErrorState.general(sensitive).logCategory == "general")
    }

    @Test("Source audit: no privacy: .public interpolation in ATProtoDrive logs sensitive metadata or raw errors")
    func testNoSensitivePublicOSLogInterpolations() throws {
        let testsDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = testsDirectory.deletingLastPathComponent()
        let sourceRoot = repoRoot.appendingPathComponent("ATProtoDrive", isDirectory: true)

        #expect(FileManager.default.fileExists(atPath: sourceRoot.path))

        let enumerator = FileManager.default.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )

        let pattern = #"\\\([^)]*privacy:\s*\.public[^)]*\)"#
        let regex = try NSRegularExpression(pattern: pattern)
        let forbiddenTokens = [
            "localizedDescription",
            "errorDescription",
            "classified.message",
            "lastPathComponent",
            "skey",
            "spaceType",
            "policyLabel"
        ]

        var swiftFileCount = 0
        var violations: [String] = []

        while let fileURL = enumerator?.nextObject() as? URL {
            guard fileURL.pathExtension == "swift" else { continue }
            swiftFileCount += 1

            let content = try String(contentsOf: fileURL, encoding: .utf8)
            let fullRange = NSRange(content.startIndex..<content.endIndex, in: content)
            for match in regex.matches(in: content, range: fullRange) {
                guard let swiftRange = Range(match.range, in: content) else { continue }
                let interpolation = String(content[swiftRange])
                for token in forbiddenTokens where interpolation.contains(token) {
                    let relativePath = fileURL.path.replacingOccurrences(of: repoRoot.path + "/", with: "")
                    violations.append("\(relativePath): forbidden token '\(token)' in \(interpolation)")
                }
            }
        }

        #expect(swiftFileCount > 0)
        let violationSummary = violations.joined(separator: "\n")
        #expect(
            violations.isEmpty,
            "Found forbidden privacy: .public interpolations:\n\(violationSummary)"
        )
    }
}
