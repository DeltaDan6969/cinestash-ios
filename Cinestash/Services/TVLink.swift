import Foundation
import CryptoKit

/// Sends sign-ins to Cinestash on an LG TV.
///
/// The TV shows a QR code holding `cinestash://tv?h=<ip:port>&i=<id>&k=<key>`. Scanning it with
/// the Camera opens this app, which encrypts the chosen accounts with that one-off key
/// (AES-256-GCM) and posts them to the TV over the home network. Nothing goes through a server.
struct TVLink: Identifiable, Equatable {
    let host: String
    let pairID: String
    let key: SymmetricKey
    var id: String { pairID }

    static func == (a: TVLink, b: TVLink) -> Bool { a.pairID == b.pairID && a.host == b.host }

    init?(url: URL) {
        guard url.scheme == "cinestash", url.host == "tv",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let host = items.first(where: { $0.name == "h" })?.value,
              let pairID = items.first(where: { $0.name == "i" })?.value,
              let keyText = items.first(where: { $0.name == "k" })?.value,
              let keyData = Data(base64URL: keyText), keyData.count == 32,
              // Only addresses on the home network: the TV never asks for anything else.
              TVLink.isLocal(host),
              pairID.allSatisfy({ $0.isLetter || $0.isNumber })
        else { return nil }
        self.host = host
        self.pairID = pairID
        self.key = SymmetricKey(data: keyData)
    }

    static func isLocal(_ hostPort: String) -> Bool {
        let host = hostPort.split(separator: ":").first.map(String.init) ?? ""
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return false }
        return parts[0] == 10 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 169 && parts[1] == 254)
    }

    /// Accounts the TV can use (folders on this iPhone can't be reached from the TV).
    static func canSend(_ kind: SourceKind) -> Bool {
        [SourceKind.googleDrive, .dropbox, .oneDrive, .box, .mega, .webDAV, .s3].contains(kind)
    }

    /// Builds what the TV needs for one account. Box hands out single-use refresh tokens, so the
    /// TV gets its own sign-in rather than a copy of this iPhone's.
    @MainActor
    static func payload(for account: SourceAccount) async throws -> [String: Any] {
        var out: [String: Any] = ["name": account.name, "detail": account.detail]
        let id = account.id.uuidString
        switch account.kind {
        case .googleDrive, .dropbox, .oneDrive, .box:
            let config = try OAuthProviders.config(for: account.kind)
            let tokens: OAuthTokens
            if account.kind == .box {
                tokens = try await OAuthSignIn().signIn(with: config)
            } else {
                guard let saved = Keychain.get(OAuthTokens.self, for: "oauth.\(id)") else { throw SourceError.notSignedIn }
                tokens = saved
            }
            guard let refresh = tokens.refreshToken else { throw SourceError.notSignedIn }
            out["kind"] = ["googleDrive": "gdrive", "dropbox": "dropbox", "oneDrive": "onedrive", "box": "box"][account.kind.rawValue]
            var oauth: [String: Any] = [
                "clientId": config.clientID,
                "tokenURL": config.tokenURL.absoluteString,
                "refreshToken": refresh,
                "accessToken": tokens.accessToken,
                "expiresAt": Int(tokens.expiresAt.timeIntervalSince1970 * 1000),
            ]
            if let secret = config.clientSecret { oauth["clientSecret"] = secret }
            out["oauth"] = oauth
        case .mega:
            guard let session = Keychain.get(MegaSession.self, for: "mega.\(id)") else { throw SourceError.notSignedIn }
            out["kind"] = "mega"
            var mega: [String: Any] = ["masterKey": session.masterKey.base64URLString]
            if let v = session.email { mega["email"] = v }
            if let v = session.password { mega["password"] = v }
            if let v = session.sid { mega["sid"] = v }
            if let v = session.folderHandle { mega["folderHandle"] = v }
            out["mega"] = mega
        case .webDAV:
            out["kind"] = "webdav"
            out["webdav"] = ["url": account.config.webDAVURL ?? "", "username": account.config.username ?? "",
                             "password": Keychain.get(String.self, for: "webdav.\(id)") ?? ""]
        case .s3:
            let c = account.config
            out["kind"] = "s3"
            out["s3"] = ["endpoint": c.s3Endpoint ?? "", "region": c.s3Region ?? "us-east-1", "bucket": c.s3Bucket ?? "",
                         "prefix": c.s3Prefix ?? "", "pathStyle": c.s3PathStyle ?? true, "accessKey": c.username ?? "",
                         "secretKey": Keychain.get(String.self, for: "s3.\(id)") ?? ""]
        case .files:
            throw SourceError.notConfigured("Folders on this iPhone can't be sent to the TV.")
        default:
            throw SourceError.notConfigured("This kind of source can't be sent to the TV yet.")
        }
        return out
    }

    /// Encrypts and sends the accounts. Returns how many the TV took. With `linkAs`, the TV
    /// also makes a lasting key for this iPhone (remote control and shared progress), sent back
    /// encrypted with this code's key; it's kept in the Keychain.
    @MainActor
    func send(_ accounts: [[String: Any]], linkAs deviceName: String? = nil) async throws -> Int {
        var payload: [String: Any] = ["accounts": accounts]
        if let deviceName { payload["link"] = ["name": deviceName] }
        let json = try JSONSerialization.data(withJSONObject: payload)
        let sealed = try AES.GCM.seal(json, using: key)
        guard let box = sealed.combined else { throw SourceError.badResponse }
        var request = URLRequest(url: URL(string: "http://\(host)/pair/\(pairID)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["box": box.base64EncodedString()])
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            if status == 404 || status == 410 {
                throw SourceError.notConfigured("The TV has closed this page. Open Add from my iPhone on the TV and scan the new code.")
            }
            throw SourceError.notConfigured(body?["error"] as? String ?? "The TV answered \(status).")
        }
        if deviceName != nil, let text = body?["link"] as? String, let sealed = Data(base64Encoded: text),
           let opened = try? AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key),
           let link = (try? JSONSerialization.jsonObject(with: opened)) as? [String: Any],
           let linkID = link["id"] as? String, linkID.allSatisfy({ $0.isLetter || $0.isNumber }),
           let keyText = link["key"] as? String, let linkKey = Data(base64Encoded: keyText), linkKey.count == 32 {
            LinkedTVs.shared.add(LinkedTV(id: linkID, host: host, key: linkKey, name: String(localized: "LG TV"), linkedAt: Date()))
        }
        return (body?["added"] as? Int) ?? accounts.count
    }
}
