import AuthenticationServices
import RiptideCore
import UIKit

@MainActor
final class SignetOAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = SignetOAuthPresenter()

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let keyWindow = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return keyWindow
        }
        if let firstWindow = scenes.flatMap(\.windows).first {
            return firstWindow
        }
        return ASPresentationAnchor()
    }
}

@MainActor
enum SignetOAuthSessionRunner {
    private static var activeSession: ASWebAuthenticationSession?

    /// Runs the provider OAuth authorization sheet and returns the validated `(state, code)` pair.
    /// Raw OAuth tokens NEVER touch iOS — Riptide sends `(state, code)` to Agent Signet on the host
    /// for server-side PKCE token exchange into Signet's encrypted Vault.
    static func authorize(_ started: SignetOAuthStart) async throws -> (state: String, code: String) {
        #if DEBUG
        if started.authorizeURL.scheme == "riptide-fixture" {
            try await Task.sleep(for: .milliseconds(250))
            return try SignetOAuthCallbackParser.parse(
                callbackURL: started.authorizeURL,
                expectedState: started.state
            )
        }
        #endif

        guard SignetAuthURLValidator.isValidHTTPS(started.authorizeURL) else {
            throw SignetOAuthError.rejected("Agent Signet returned an invalid OAuth authorization URL (HTTPS with a host is required).")
        }

        let callbackURL: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(
                url: started.authorizeURL,
                callbackURLScheme: SignetOAuthStart.callbackScheme
            ) { url, error in
                activeSession = nil
                if let url {
                    continuation.resume(returning: url)
                } else if let authError = error as? ASWebAuthenticationSessionError,
                          authError.code == .canceledLogin {
                    continuation.resume(throwing: SignetOAuthError.cancelled)
                } else {
                    let message = error?.localizedDescription ?? "OAuth sign-in did not complete."
                    continuation.resume(throwing: SignetOAuthError.rejected(message))
                }
            }
            session.presentationContextProvider = SignetOAuthPresenter.shared
            session.prefersEphemeralWebBrowserSession = false
            activeSession = session
            if !session.start() {
                activeSession = nil
                continuation.resume(throwing: SignetOAuthError.rejected("Could not open the system sign-in sheet."))
            }
        }

        return try SignetOAuthCallbackParser.parse(
            callbackURL: callbackURL,
            expectedState: started.state
        )
    }
}
