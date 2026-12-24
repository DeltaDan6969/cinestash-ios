import Foundation
import AuthenticationServices
import CryptoKit
import UIKit

struct OAuthTokens: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date
}

/// Everything needed to run OAuth 2.0 Authorization Code + PKCE against a provider.
/// No client secret is used: these are "public" mobile clients.
struct OAuthConfig {
    let authorizeURL: URL
    let tokenURL: URL
    let clientID: String
    let redirectURI: String
    let scopes: [String]
    var extraAuthorizeParams: [String: String] = [:]
    /// Some providers (Microsoft) want the scope repeated on token requests.
    var sendScopeOnTokenRequest = false
    /// Providers that don't support PKCE-only public clients (Box) need the secret.
    var clientSecret: String? = nil
    /// Providers that only accept http://127.0.0.1 redirects (Box): the app's local
    /// server receives the redirect at /oauth/<name>.
    var loopbackName: String? = nil

    var callbackScheme: String {
        URL(string: redirectURI)?.scheme ?? redirectURI.components(separatedBy: ":").first ?? ""
    }
}

enum OAuthProviders {
    static func google() throws -> OAuthConfig {
        guard let clientID = AppConfig.googleClientID else { throw SourceError.notConfigured("Google Drive isn't configured.") }
        // iOS clients use the "reversed client ID" as the redirect scheme.
        let reversed = clientID.components(separatedBy: ".").reversed().joined(separator: ".")
        return OAuthConfig(
            authorizeURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!,
            tokenURL: URL(string: "https://oauth2.googleapis.com/token")!,
            clientID: clientID,
            redirectURI: "\(reversed):/oauth2redirect",
            scopes: ["https://www.googleapis.com/auth/drive.readonly"],
            extraAuthorizeParams: ["access_type": "offline", "prompt": "consent"]
        )
    }

    static func dropbox() throws -> OAuthConfig {
        guard let key = AppConfig.dropboxAppKey else { throw SourceError.notConfigured("Dropbox isn't configured.") }
        return OAuthConfig(
            authorizeURL: URL(string: "https://www.dropbox.com/oauth2/authorize")!,
            tokenURL: URL(string: "https://api.dropboxapi.com/oauth2/token")!,
            clientID: key,
            redirectURI: "db-\(key)://2/token",
            scopes: ["account_info.read", "files.metadata.read", "files.content.read"],
            extraAuthorizeParams: ["token_access_type": "offline"]
        )
    }

    static func microsoft() throws -> OAuthConfig {
        guard let clientID = AppConfig.microsoftClientID else { throw SourceError.notConfigured("OneDrive isn't configured.") }
        return OAuthConfig(
            authorizeURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!,
            tokenURL: URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!,
            clientID: clientID,
            redirectURI: "msauth.\(AppConfig.bundleID)://auth",
            scopes: ["Files.Read.All", "User.Read", "offline_access"],
            extraAuthorizeParams: ["prompt": "select_account"],
            sendScopeOnTokenRequest: true
        )
    }

    static func box() throws -> OAuthConfig {
        guard let clientID = AppConfig.boxClientID, let secret = AppConfig.boxClientSecret else {
            throw SourceError.notConfigured("Box isn't configured.")
        }
        return OAuthConfig(
            authorizeURL: URL(string: "https://account.box.com/api/oauth2/authorize")!,
            tokenURL: URL(string: "https://api.box.com/oauth2/token")!,
            clientID: clientID,
            redirectURI: "",
            scopes: [],
            clientSecret: secret,
            loopbackName: "box"
        )
    }

    static func config(for kind: SourceKind) throws -> OAuthConfig {
        switch kind {
        case .googleDrive: return try google()
        case .dropbox: return try dropbox()
        case .oneDrive: return try microsoft()
        case .box: return try box()
        default: throw SourceError.notConfigured("\(kind.title) doesn't use OAuth.")
        }
    }
}

#if !os(tvOS)
/// Runs the browser sign-in sheet and exchanges the code for tokens.
@MainActor
final class OAuthSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func signIn(with config: OAuthConfig) async throws -> OAuthTokens {
        let verifier = Self.randomString(64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomString(24)
        let waiter = CallbackWaiter()

        var redirectURI = config.redirectURI
        if let name = config.loopbackName {
            let url = try await LocalStreamProxy.shared.oauthCallbackURL(name: name) { url in
                Task { @MainActor in waiter.deliver(.success(url)) }
            }
            redirectURI = url.absoluteString
        }

        var components = URLComponents(url: config.authorizeURL, resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client_id", value: config.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        if !config.scopes.isEmpty {
            items.append(URLQueryItem(name: "scope", value: config.scopes.joined(separator: " ")))
        }
        for (k, v) in config.extraAuthorizeParams { items.append(URLQueryItem(name: k, value: v)) }
        components.queryItems = items
        let authURL = components.url!

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            waiter.continuation = continuation
            let scheme: String? = config.loopbackName == nil ? config.callbackScheme : nil
            let session = ASWebAuthenticationSession(url: authURL, callbackURLScheme: scheme) { url, error in
                Task { @MainActor in
                    if let url {
                        waiter.deliver(.success(url))
                    } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        waiter.deliver(.failure(SourceError.cancelled))
                    } else {
                        waiter.deliver(.failure(error ?? SourceError.badResponse))
                    }
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                waiter.deliver(.failure(SourceError.badResponse))
            }
        }
        // For loopback redirects the browser sheet is still open: close it.
        session?.cancel()
        session = nil

        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let err = query.first(where: { $0.name == "error" })?.value {
            throw SourceError.notConfigured(String(localized: "Sign-in failed: \(err)"))
        }
        guard query.first(where: { $0.name == "state" })?.value == state,
              let code = query.first(where: { $0.name == "code" })?.value else {
            throw SourceError.badResponse
        }

        var params = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirectURI,
            "client_id": config.clientID,
            "code_verifier": verifier,
        ]
        if config.sendScopeOnTokenRequest { params["scope"] = config.scopes.joined(separator: " ") }
        if let secret = config.clientSecret { params["client_secret"] = secret }
        return try await OAuthTokenEndpoint.request(config: config, params: params, previousRefreshToken: nil)
    }

    /// Opens Plex's own sign-in page and returns the account's token. Closing the page also counts as
    /// finished, because Plex doesn't always send people back by itself.
    func signInToPlex() async throws -> String {
        let pin = try await PlexSource.makePin()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let session = ASWebAuthenticationSession(url: pin.signInURL, callbackURLScheme: "cinestash") { _, _ in
                continuation.resume()
            }
            session.presentationContextProvider = self
            self.session = session
            // When this is false the handler is never called.
            if !session.start() { continuation.resume() }
        }
        session = nil
        for attempt in 0 ..< 3 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            if let token = try await PlexSource.token(for: pin), !token.isEmpty { return token }
        }
        throw SourceError.cancelled
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }

    static func randomString(_ length: Int) -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var rng = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Resumes the sign-in exactly once, whichever arrives first: the browser callback
/// or the loopback redirect.
@MainActor
final class CallbackWaiter {
    var continuation: CheckedContinuation<URL, Error>?

    func deliver(_ result: Result<URL, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }
}
#endif

enum OAuthTokenEndpoint {
    private struct Response: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double?
    }

    static func request(config: OAuthConfig, params: [String: String], previousRefreshToken: String?) async throws -> OAuthTokens {
        var request = URLRequest(url: config.tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = HTTP.formBody(params)
        let r = try await HTTP.json(Response.self, request)
        return OAuthTokens(
            accessToken: r.access_token,
            // Providers often omit the refresh token on refresh; keep the old one.
            refreshToken: r.refresh_token ?? previousRefreshToken,
            expiresAt: Date().addingTimeInterval(r.expires_in ?? 3600)
        )
    }
}

/// Hands out a valid access token for one account, refreshing and persisting as needed.
actor TokenProvider {
    private let accountKey: String
    private let config: OAuthConfig
    private var tokens: OAuthTokens?
    private var refreshTask: Task<OAuthTokens, Error>?

    init(accountID: UUID, config: OAuthConfig) {
        self.accountKey = "oauth.\(accountID.uuidString)"
        self.config = config
        self.tokens = Keychain.get(OAuthTokens.self, for: accountKey)
    }

    static func store(_ tokens: OAuthTokens, accountID: UUID) {
        Keychain.set(tokens, for: "oauth.\(accountID.uuidString)")
    }

    func accessToken() async throws -> String {
        guard let current = tokens else { throw SourceError.notSignedIn }
        if current.expiresAt.timeIntervalSinceNow > 120 { return current.accessToken }
        return try await refresh().accessToken
    }

    /// Forces a refresh (e.g. after a 401).
    func refresh() async throws -> OAuthTokens {
        if let refreshTask { return try await refreshTask.value }
        guard let refreshToken = tokens?.refreshToken else { throw SourceError.notSignedIn }
        let config = self.config
        let task = Task { () throws -> OAuthTokens in
            var params = [
                "grant_type": "refresh_token",
                "refresh_token": refreshToken,
                "client_id": config.clientID,
            ]
            if config.sendScopeOnTokenRequest { params["scope"] = config.scopes.joined(separator: " ") }
            if let secret = config.clientSecret { params["client_secret"] = secret }
            return try await OAuthTokenEndpoint.request(config: config, params: params, previousRefreshToken: refreshToken)
        }
        refreshTask = task
        defer { refreshTask = nil }
        let fresh = try await task.value
        tokens = fresh
        Keychain.set(fresh, for: accountKey)
        return fresh
    }

    func authorizedRequest(_ url: URL, method: String = "GET") async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        let token = try await accessToken()
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
}
