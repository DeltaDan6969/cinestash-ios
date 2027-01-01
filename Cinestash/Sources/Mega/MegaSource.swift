import Foundation

/// What we keep in the Keychain for a MEGA source.
struct MegaSession: Codable {
    var email: String?
    var password: String?          // kept so we can log in again when the session expires
    var sid: String?
    var masterKey: Data
    var folderHandle: String?      // set for public folder links

    var isFolderLink: Bool { folderHandle != nil }
}

struct MegaError: LocalizedError {
    let code: Int
    var errorDescription: String? {
        switch code {
        case -9: return String(localized: "Wrong e-mail or password. (After several failed tries MEGA blocks logins for a few minutes.)")
        case -26: return String(localized: "This account uses two-factor authentication. Enter the 6-digit code.")
        case -15: return String(localized: "Your MEGA session expired. Remove the source and add it again.")
        case -16: return String(localized: "This MEGA account or file is blocked.")
        case -17: return String(localized: "MEGA transfer quota exceeded. Free accounts can stream a limited amount per day; try again later.")
        case -18: return String(localized: "MEGA is temporarily unavailable. Try again in a moment.")
        case -11: return String(localized: "Access denied.")
        case -2: return "MEGA rejected the request."
        default: return "MEGA error \(code)."
        }
    }
}

/// Talks to MEGA's JSON API and decrypts everything locally. MEGA never sees file names
/// in the clear and neither does anyone between the app and MEGA.
enum MegaAPI {
    static let endpoint = "https://g.api.mega.co.nz/cs"

    static func call(_ command: [String: Any], sid: String? = nil, folder: String? = nil) async throws -> Any {
        var c = URLComponents(string: endpoint)!
        var q = [URLQueryItem(name: "id", value: String(Int.random(in: 0 ..< 2_000_000_000)))]
        if let sid { q.append(URLQueryItem(name: "sid", value: sid)) }
        if let folder { q.append(URLQueryItem(name: "n", value: folder)) }
        c.queryItems = q
        var request = URLRequest(url: c.url!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [command])
        request.timeoutInterval = 60

        var delay: UInt64 = 250_000_000
        for _ in 0 ..< 6 {
            let data = try await HTTP.send(request)
            let object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            var result: Any = object
            if let array = object as? [Any] {
                guard let first = array.first else { throw SourceError.badResponse }
                result = first
            }
            if let code = (result as? NSNumber)?.intValue, code < 0 {
                if code == -3 || code == -4 { // EAGAIN / rate limit: retry with backoff
                    try await Task.sleep(nanoseconds: delay)
                    delay *= 2
                    continue
                }
                throw MegaError(code: code)
            }
            return result
        }
        throw MegaError(code: -18)
    }

    // MARK: Login

    static func login(email rawEmail: String, password: String, mfaCode: String?) async throws -> MegaSession {
        let email = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pre = try await call(["a": "us0", "user": email]) as? [String: Any] ?? [:]
        let version = (pre["v"] as? NSNumber)?.intValue ?? 1
        let salt = (pre["s"] as? String).flatMap { Data(base64URL: $0) }

        let derived = await Task.detached(priority: .userInitiated) { () -> (key: Data, userHash: String) in
            if version == 2, let salt {
                return MegaCrypto.deriveV2(password: password, salt: salt)
            }
            return MegaCrypto.deriveV1(password: password, email: email)
        }.value

        var command: [String: Any] = ["a": "us", "user": email, "uh": derived.userHash]
        if let mfaCode, !mfaCode.isEmpty { command["mfa"] = mfaCode }
        let loginResult: Any
        do {
            loginResult = try await call(command)
        } catch SourceError.http(let status, _) where status == 402 {
            // MEGA answers a wrong password with HTTP 402 and an empty body.
            throw MegaError(code: -9)
        }
        guard let response = loginResult as? [String: Any],
              let k = response["k"] as? String, let encryptedMaster = Data(base64URL: k), encryptedMaster.count == 16
        else { throw SourceError.badResponse }
        let masterKey = MegaCrypto.decryptECB(encryptedMaster, key: derived.key)

        var sid: String?
        if let csid = (response["csid"] as? String).flatMap({ Data(base64URL: $0) }),
           let privk = (response["privk"] as? String).flatMap({ Data(base64URL: $0) }) {
            let usable = Data(privk.prefix(privk.count - privk.count % 16))
            sid = await Task.detached(priority: .userInitiated) { () -> String? in
                let privateKey = MegaCrypto.decryptECB(usable, key: masterKey)
                return MegaCrypto.decryptSessionID(csid: csid, privateKey: privateKey)
            }.value
        } else if let tsid = response["tsid"] as? String {
            sid = tsid
        }
        guard let sid else { throw SourceError.notConfigured(String(localized: "Couldn't open a MEGA session. Check your password.")) }
        return MegaSession(email: email, password: password, sid: sid, masterKey: masterKey, folderHandle: nil)
    }

    /// Accepts https://mega.nz/folder/HANDLE#KEY (optionally …/folder/SUB) and the old #F!HANDLE!KEY form.
    static func parseFolderLink(_ link: String) -> (handle: String, key: Data)? {
        let s = link.trimmingCharacters(in: .whitespacesAndNewlines)
        var handle: Substring?
        var keyText: Substring?
        if let r = s.range(of: "/folder/") {
            let rest = s[r.upperBound...].split(separator: "#", maxSplits: 1)
            guard rest.count == 2 else { return nil }
            handle = rest[0]
            keyText = rest[1].split(separator: "/").first
        } else if let r = s.range(of: "#F!") {
            let rest = s[r.upperBound...].split(separator: "!")
            guard rest.count >= 2 else { return nil }
            handle = rest[0]
            keyText = rest[1]
        }
        guard let handle, let keyText, !handle.isEmpty,
              let key = Data(base64URL: String(keyText.prefix(22))), key.count == 16 else { return nil }
        return (String(handle), key)
    }
}

/// One decrypted file or folder.
struct MegaNode {
    let handle: String
    let parent: String?
    let isFolder: Bool
    let name: String
    let size: Int64
    let modified: Date?
    let aesKey: Data
    let nonce: Data
}

/// Holds a MEGA account's decrypted file tree.
actor MegaClient {
    private var session: MegaSession
    private let keychainKey: String
    private var nodes: [String: MegaNode] = [:]
    private var children: [String: [String]] = [:]
    private var topLevel: [String] = []
    private var loadedAt: Date?
    private var downloadLinks: [String: (url: String, size: Int64, at: Date)] = [:]

    init(session: MegaSession, keychainKey: String) {
        self.session = session
        self.keychainKey = keychainKey
    }

    /// Runs a command, logging in again once if the session expired.
    private func call(_ command: [String: Any]) async throws -> Any {
        do {
            return try await MegaAPI.call(command, sid: session.sid, folder: session.folderHandle)
        } catch let error as MegaError where error.code == -15 {
            guard let email = session.email, let password = session.password else { throw error }
            session = try await MegaAPI.login(email: email, password: password, mfaCode: nil)
            Keychain.set(session, for: keychainKey)
            return try await MegaAPI.call(command, sid: session.sid, folder: session.folderHandle)
        }
    }

    private func loadTree(force: Bool = false) async throws {
        // The whole account comes in one response, so reuse it for a couple of minutes
        // (a library scan lists many folders in a row), then fetch it again so new files show up.
        if !force, let loadedAt, Date().timeIntervalSince(loadedAt) < 120 { return }
        var command: [String: Any] = ["a": "f", "c": 1]
        if session.isFolderLink { command["r"] = 1 }
        guard let response = try await call(command) as? [String: Any] else { throw SourceError.badResponse }
        let master = session.masterKey
        let parsed = await Task.detached(priority: .userInitiated) {
            Self.parseTree(response, masterKey: master)
        }.value
        nodes = parsed.nodes
        children = parsed.children
        topLevel = parsed.topLevel
        loadedAt = Date()
    }

    static func parseTree(_ response: [String: Any], masterKey: Data)
        -> (nodes: [String: MegaNode], children: [String: [String]], topLevel: [String]) {
        let raw = response["f"] as? [[String: Any]] ?? []

        // Keys for folders shared with us / by us.
        var shareKeys: [String: Data] = [:]
        for ok in response["ok"] as? [[String: Any]] ?? [] {
            if let h = ok["h"] as? String, let k = (ok["k"] as? String).flatMap({ Data(base64URL: $0) }), k.count == 16 {
                shareKeys[h] = MegaCrypto.decryptECB(k, key: masterKey)
            }
        }
        for node in raw {
            if let h = node["h"] as? String, let sk = (node["sk"] as? String).flatMap({ Data(base64URL: $0) }), sk.count == 16 {
                shareKeys[h] = MegaCrypto.decryptECB(sk, key: masterKey)
            }
        }

        var nodes: [String: MegaNode] = [:]
        var cloudRoot: String?
        var hiddenRoots: Set<String> = []   // Inbox and Rubbish Bin
        for node in raw {
            guard let handle = node["h"] as? String, let type = (node["t"] as? NSNumber)?.intValue else { continue }
            if type == 2 { cloudRoot = handle; continue }
            if type == 3 || type == 4 { hiddenRoots.insert(handle); continue }
            guard type == 0 || type == 1,
                  let keyField = node["k"] as? String,
                  let attrBlob = (node["a"] as? String).flatMap({ Data(base64URL: $0) }) else { continue }

            // "owner:key/owner2:key2" – any entry we can decrypt will do.
            for entry in keyField.split(separator: "/") {
                let pair = entry.split(separator: ":", maxSplits: 1)
                guard pair.count == 2, let encrypted = Data(base64URL: String(pair[1])),
                      encrypted.count == 16 || encrypted.count == 32 else { continue }
                let decryptWith = shareKeys[String(pair[0])] ?? masterKey
                let key = MegaCrypto.decryptECB(encrypted, key: decryptWith)
                guard let parts = MegaCrypto.fileKeyParts(key),
                      let attrs = MegaCrypto.decryptAttributes(attrBlob, aesKey: parts.aesKey),
                      let name = attrs["n"] as? String else { continue }
                let ts = (node["ts"] as? NSNumber)?.doubleValue
                nodes[handle] = MegaNode(handle: handle, parent: node["p"] as? String, isFolder: type == 1, name: name,
                                         size: (node["s"] as? NSNumber)?.int64Value ?? 0,
                                         modified: ts.map { Date(timeIntervalSince1970: $0) },
                                         aesKey: parts.aesKey, nonce: parts.nonce)
                break
            }
        }

        var children: [String: [String]] = [:]
        var topLevel: [String] = []
        for node in nodes.values {
            if let parent = node.parent { children[parent, default: []].append(node.handle) }
            let parentKnown = node.parent.map { nodes[$0] != nil } ?? false
            if !parentKnown && node.parent != cloudRoot && !hiddenRoots.contains(node.parent ?? "") {
                // Root of a public folder link, or a folder someone shared with us.
                topLevel.append(node.handle)
            }
        }
        if let cloudRoot { topLevel += children[cloudRoot] ?? [] }

        // A public folder link: show the shared folder's contents directly.
        if cloudRoot == nil, topLevel.count == 1, let only = nodes[topLevel[0]], only.isFolder {
            topLevel = children[only.handle] ?? []
        }
        return (nodes, children, topLevel)
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        try await loadTree(force: folderID == nil)
        let handles = folderID.map { children[$0] ?? [] } ?? topLevel
        return handles.compactMap { nodes[$0] }.map {
            RemoteItem(id: $0.handle, name: $0.name, isFolder: $0.isFolder, size: $0.size, modified: $0.modified)
        }
    }

    func node(_ handle: String) async throws -> MegaNode {
        if let node = nodes[handle] { return node }
        try await loadTree(force: true)
        guard let node = nodes[handle] else { throw SourceError.notConfigured(String(localized: "This file is no longer in MEGA.")) }
        return node
    }

    /// Drops a saved download link, so the next request asks MEGA for a fresh one.
    func forgetLink(_ handle: String) {
        downloadLinks[handle] = nil
    }

    /// The same, but only if `url` is still the saved one: another request may have replaced it already.
    func forgetLink(_ handle: String, ifStill url: String) {
        if downloadLinks[handle]?.url == url { downloadLinks[handle] = nil }
    }

    /// A temporary download URL for the (encrypted) file bytes.
    func downloadLink(_ handle: String) async throws -> (url: String, size: Int64) {
        if let cached = downloadLinks[handle], Date().timeIntervalSince(cached.at) < 20 * 60 {
            return (cached.url, cached.size)
        }
        var command: [String: Any] = ["a": "g", "g": 1, "ssl": 2]
        command["n"] = handle
        guard let response = try await call(command) as? [String: Any] else { throw SourceError.badResponse }
        if let e = (response["e"] as? NSNumber)?.intValue, e < 0 { throw MegaError(code: e) }
        guard let url = response["g"] as? String, !url.isEmpty else { throw MegaError(code: -17) }
        let size = (response["s"] as? NSNumber)?.int64Value ?? 0
        downloadLinks[handle] = (url, size, Date())
        return (url, size)
    }
}

final class MegaSource: MediaSource, AccountLabeling {
    private let client: MegaClient
    private let label: String

    init(accountID: UUID) throws {
        let key = "mega.\(accountID.uuidString)"
        guard let session = Keychain.get(MegaSession.self, for: key) else { throw SourceError.notSignedIn }
        client = MegaClient(session: session, keychainKey: key)
        label = session.email ?? "Shared folder"
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        try await client.list(folderID: folderID)
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let node = try await client.node(item.id)
        let client = self.client
        // A link saved from an earlier play may have stopped working (e.g. after the app was in
        // the background): start each play with a fresh one.
        await client.forgetLink(node.handle)
        let contentType = VideoFormats.mimeType(item.name)
        // Placeholder URL: the planner fetches a fresh MEGA link per range request.
        return PlaybackRequest(url: URL(string: MegaAPI.endpoint)!, headers: nil, fileName: item.name,
                               planner: { rangeHeader in
            let link = try await client.downloadLink(node.handle)
            let size = link.size > 0 ? link.size : node.size
            var plan = ProxyResponse.rangedPlan(
                rangeHeader: rangeHeader, size: size, contentType: contentType,
                makeRequest: { start, end in
                    // MEGA decrypts in 16-byte blocks: fetch from the block boundary.
                    let aligned = start - start % 16
                    return URLRequest(url: URL(string: "\(link.url)/\(aligned)-\(end)")!)
                },
                transform: { start in
                    let aligned = start - start % 16
                    let decryptor = MegaCTRDecryptor(aesKey: node.aesKey, nonce: node.nonce, startOffset: aligned)
                    return DroppingTransform(decryptor, drop: Int(start - aligned))
                })
            plan.refused = { await client.forgetLink(node.handle, ifStill: link.url) }
            return plan
        })
    }

    func accountLabel() async throws -> String { label }
}
