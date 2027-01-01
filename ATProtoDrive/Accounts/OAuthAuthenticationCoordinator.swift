//
//  OAuthAuthenticationCoordinator.swift
//  ATProtoDrive
//

import AuthenticationServices
import Foundation
import os
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Abstraction over interactive OAuth session presentation so flows can be tested deterministically.
@MainActor
public protocol OAuthSessionPresenting: Sendable {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL
}

/// Coordinates macOS interactive OAuth sign-in and account reconnection via `ASWebAuthenticationSession`.
@MainActor
public final class ASWebAuthenticationSessionCoordinator: NSObject, OAuthSessionPresenting, ASWebAuthenticationPresentationContextProviding {
    public static let shared = ASWebAuthenticationSessionCoordinator()

    #if os(iOS)
    private var sessionWindow: UIWindow?

    /// The window in use right now. Looked up for each sign-in, because SwiftUI can
    /// replace any view that remembers its window.
    var activeWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?
            .keyWindow
    }
    #endif

    private var activeSession: ASWebAuthenticationSession?

    public override init() {
        super.init()
    }

    public func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        let validURL = try DriveOAuthConfiguration.validateAuthorizationURL(url)
        guard !callbackScheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DriveOAuthError.invalidCallbackScheme
        }

        #if os(iOS)
        guard activeSession == nil, let window = activeWindow else {
            throw DriveOAuthError.sessionStartFailed
        }
        sessionWindow = window
        defer { sessionWindow = nil }
        #else
        cancelActiveSession()
        #endif

        defer {
            activeSession = nil
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
                let complete = Self.makeCompletion(resuming: continuation)
                let session = ASWebAuthenticationSession(
                    url: validURL,
                    callback: .customScheme(callbackScheme),
                    completionHandler: complete
                )
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                self.activeSession = session

                if !session.start() {
                    self.activeSession = nil
                    complete(nil, DriveOAuthError.sessionStartFailed)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelActiveSession()
            }
        }
    }

    /// Safari can finish on its XPC queue. Only the suspended task should return
    /// to the main actor. A synchronous start failure may race that callback.
    nonisolated static func makeCompletion(
        resuming continuation: CheckedContinuation<URL, any Error>
    ) -> @Sendable (URL?, (any Error)?) -> Void {
        let pending = OSAllocatedUnfairLock<CheckedContinuation<URL, any Error>?>(initialState: continuation)
        return { callbackURL, error in
            let first = pending.withLock { current in
                defer { current = nil }
                return current
            }
            guard let first else { return }
            if let error {
                if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    first.resume(throwing: DriveOAuthError.userCancelled)
                } else {
                    first.resume(throwing: error)
                }
            } else if let callbackURL {
                first.resume(returning: callbackURL)
            } else {
                first.resume(throwing: DriveOAuthError.missingCallbackURL)
            }
        }
    }

    public func cancelActiveSession() {
        activeSession?.cancel()
        activeSession = nil
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
        return NSApp.keyWindow
            ?? NSApp.mainWindow
            ?? NSApp.windows.first(where: \.isVisible)
            ?? NSApp.windows.first
            ?? ASPresentationAnchor()
        #elseif os(iOS)
        // Retained from the initiating scene for the duration of authenticate().
        return sessionWindow!
        #else
        return ASPresentationAnchor()
        #endif
    }
}
