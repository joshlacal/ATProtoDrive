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
    weak var presentingWindow: UIWindow?
    private var sessionWindow: UIWindow?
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
        guard activeSession == nil, let window = presentingWindow, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive else {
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
                let hasResumed = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Result<URL, any Error>) -> Void = { result in
                    let shouldResume = hasResumed.withLock { alreadyResumed -> Bool in
                        if alreadyResumed { return false }
                        alreadyResumed = true
                        return true
                    }
                    guard shouldResume else { return }
                    continuation.resume(with: result)
                }

                let session = ASWebAuthenticationSession(
                    url: validURL,
                    callback: .customScheme(callbackScheme)
                ) { callbackURL, error in
                    if let error {
                        if let authError = error as? ASWebAuthenticationSessionError,
                           authError.code == .canceledLogin {
                            finish(.failure(DriveOAuthError.userCancelled))
                        } else {
                            finish(.failure(error))
                        }
                        return
                    }
                    guard let callbackURL else {
                        finish(.failure(DriveOAuthError.missingCallbackURL))
                        return
                    }
                    finish(.success(callbackURL))
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                self.activeSession = session

                if !session.start() {
                    self.activeSession = nil
                    finish(.failure(DriveOAuthError.sessionStartFailed))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelActiveSession()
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
