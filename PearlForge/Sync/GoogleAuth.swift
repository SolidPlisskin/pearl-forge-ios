import AuthenticationServices
import CryptoKit
import Foundation
import UIKit

/// Linking Pearl Forge to your Google Drive. Pearl Forge asks only for
/// Drive's "files this app made" access, so it can't see anything else in
/// your Drive.
enum GoogleDrive {
    static let scope = "https://www.googleapis.com/auth/drive.file"

    /// The iPhone app's client ID from Pearl Forge's Google Cloud project,
    /// kept in Info.plist. It isn't a secret: Google builds one into every
    /// app that uses Google sign-in. Nil until the project is set up.
    static var clientID: String? {
        guard let id = Bundle.main.object(forInfoDictionaryKey: "GoogleDriveClientID") as? String,
              id.hasSuffix(".apps.googleusercontent.com") else { return nil }
        return id
    }

    /// Where Google sends you back after you allow access:
    /// "com.googleusercontent.apps.<id>", the client ID turned around.
    static func callbackScheme(for clientID: String) -> String {
        clientID.split(separator: ".").reversed().joined(separator: ".")
    }
}

struct GoogleAuthError: LocalizedError {
    var message: String
    /// Google no longer accepts the sign-in: link again.
    var signedOut = false
    var errorDescription: String? { message }
}

/// The Google sign-in Pearl Forge keeps: a long-lived refresh token in the
/// Keychain (this iPhone only), and a short-lived access token in memory.
actor GoogleTokens {
    static let shared = GoogleTokens()

    private var accessToken: String?
    private var expiry = Date.distantPast
    private let session = URLSession.shared

    nonisolated var isLinked: Bool { KeychainStore.read(.googleDriveRefreshToken) != nil }

    /// A current access token, fetching a new one when it has run out (or
    /// when Google turned the last one down).
    func token(refresh: Bool = false) async throws -> String {
        if !refresh, let accessToken, expiry > Date().addingTimeInterval(60) { return accessToken }
        guard let clientID = GoogleDrive.clientID,
              let refreshToken = KeychainStore.read(.googleDriveRefreshToken) else {
            throw GoogleAuthError(message: "Link Google Drive in Settings.", signedOut: true)
        }
        let reply = try await post(["client_id": clientID, "grant_type": "refresh_token",
                                    "refresh_token": refreshToken])
        if reply.error == "invalid_grant" {
            KeychainStore.delete(.googleDriveRefreshToken)
            throw GoogleAuthError(message: "Google Drive signed Pearl Forge out. Link it again in Settings.", signedOut: true)
        }
        return try keep(reply)
    }

    /// Exchanges the code Google sent back after you allowed access for
    /// Pearl Forge's tokens.
    func finishSignIn(code: String, verifier: String, clientID: String) async throws {
        let reply = try await post(["client_id": clientID, "grant_type": "authorization_code", "code": code,
                                    "code_verifier": verifier,
                                    "redirect_uri": GoogleDrive.callbackScheme(for: clientID) + ":/oauth2redirect"])
        guard reply.scope?.split(separator: " ").contains(Substring(GoogleDrive.scope)) == true else {
            throw GoogleAuthError(message: "Pearl Forge needs permission to see and change its own files in your Google Drive. Link again and leave that box ticked.")
        }
        guard let refreshToken = reply.refresh_token else {
            throw GoogleAuthError(message: "Google didn't let Pearl Forge stay signed in. Try linking again.")
        }
        _ = try keep(reply)
        try KeychainStore.save(refreshToken, for: .googleDriveRefreshToken)
    }

    /// Forgets the sign-in here and asks Google to cancel it.
    func signOut() async {
        let refreshToken = KeychainStore.read(.googleDriveRefreshToken)
        KeychainStore.delete(.googleDriveRefreshToken)
        accessToken = nil
        expiry = .distantPast
        guard let refreshToken else { return }
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(["token": refreshToken])
        _ = try? await session.data(for: request)
    }

    // MARK: Requests

    private struct Reply: Decodable {
        var access_token: String?
        var expires_in: Double?
        var refresh_token: String?
        var scope: String?
        var error: String?
        var error_description: String?
    }

    private func keep(_ reply: Reply) throws -> String {
        guard let token = reply.access_token else {
            throw GoogleAuthError(message: "Google said: \(reply.error_description ?? reply.error ?? "no access")")
        }
        accessToken = token
        expiry = Date().addingTimeInterval(reply.expires_in ?? 3600)
        return token
    }

    private func post(_ fields: [String: String]) async throws -> Reply {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(fields)
        let (data, _) = try await session.data(for: request)
        do {
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw GoogleAuthError(message: "Google sent back something unexpected.")
        }
    }

    private static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").utf8)
    }
}

/// Google's sign-in page in a sheet: you pick your account and allow access,
/// and Google hands back a one-time code.
@MainActor
final class GoogleSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func link() async throws {
        guard let clientID = GoogleDrive.clientID else {
            throw GoogleAuthError(message: "Google Drive isn't set up in this version of Pearl Forge yet.")
        }
        let verifier = Self.randomString()
        let state = Self.randomString()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let scheme = GoogleDrive.callbackScheme(for: clientID)
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: scheme + ":/oauth2redirect"),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: GoogleDrive.scope),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: components.url!, callbackURLScheme: scheme) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: CancellationError())
                } else {
                    continuation.resume(throwing: error ?? GoogleAuthError(message: "Google sign-in didn't finish."))
                }
            }
            session.presentationContextProvider = self
            self.session = session
            if !session.start() {
                continuation.resume(throwing: GoogleAuthError(message: "Couldn't open Google sign-in."))
            }
        }
        session = nil
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw error == "access_denied" ? CancellationError() : GoogleAuthError(message: "Google said: \(error)")
        }
        guard value("state") == state, let code = value("code") else {
            throw GoogleAuthError(message: "Google sign-in didn't finish.")
        }
        try await GoogleTokens.shared.finishSignIn(code: code, verifier: verifier, clientID: clientID)
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
                ?? ASPresentationAnchor()
        }
    }

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
