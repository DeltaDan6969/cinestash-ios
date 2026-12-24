import Foundation

/// Plex Media Server, found through the user's Plex account. Item IDs are "<server>|<path on it>",
/// and files' "<server>|<path of the file>".
final class PlexSource: MediaSource {
    struct Connection: Decodable, Equatable {
        let uri: String
        let local: Bool?
        let relay: Bool?
    }

    struct Server: Decodable {
        let name: String
        let clientIdentifier: String
        let provides: String?
        let accessToken: String?
        let connections: [Connection]?
    }

    private let plex: PlexServers

    init(accountID: UUID) throws {
        guard let token = Keychain.get(String.self, for: "plex.\(accountID.uuidString)") else { throw SourceError.notSignedIn }
        plex = PlexServers(token: token)
    }

    /// A server whose address is already known.
    init(server: Server) { plex = PlexServers(token: "", servers: [server]) }

    static func headers(token: String?) -> [String: String] {
        var h = ["Accept": "application/json", "X-Plex-Client-Identifier": DeviceIdentity.id,
                 "X-Plex-Product": "Cinestash", "X-Plex-Version": "1.0"]
        if let token, !token.isEmpty { h["X-Plex-Token"] = token }
        return h
    }

    static func request(_ url: URL, token: String?, method: String = "GET") -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        for (k, v) in headers(token: token) { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    // MARK: Signing in

    struct Pin: Decodable {
        let id: Int
        let code: String
        let authToken: String?

        var signInURL: URL {
            var c = URLComponents()
            c.queryItems = [URLQueryItem(name: "clientID", value: DeviceIdentity.id), URLQueryItem(name: "code", value: code),
                            URLQueryItem(name: "context[device][product]", value: "Cinestash"),
                            URLQueryItem(name: "forwardUrl", value: "cinestash://plex")]
            return URL(string: "https://app.plex.tv/auth#?" + (c.percentEncodedQuery ?? ""))!
        }
    }

    /// - short: a four-letter code to type in at plex.tv/link, for the Apple TV.
    static func makePin(short: Bool = false) async throws -> Pin {
        let url = URL(string: "https://plex.tv/api/v2/pins" + (short ? "" : "?strong=true"))!
        return try await HTTP.json(Pin.self, request(url, token: nil, method: "POST"))
    }

    /// The account's token once the user has signed in on Plex's page.
    static func token(for pin: Pin) async throws -> String? {
        try await HTTP.json(Pin.self, request(URL(string: "https://plex.tv/api/v2/pins/\(pin.id)")!, token: nil)).authToken
    }

    // MARK: Listing

    struct Entry: Decodable {
        struct Media: Decodable { let Part: [Part]?; let container: String? }
        struct Part: Decodable { let key: String?; let size: Int64?; let file: String?; let container: String? }
        let key: String
        let title: String?
        let type: String?
        let year: Int?
        let grandparentTitle: String?
        let parentIndex: Int?
        let index: Int?
        let updatedAt: Double?
        let Media: [Media]?
    }

    private struct Reply: Decodable {
        struct Container: Decodable { let Directory: [Entry]?; let Metadata: [Entry]? }
        let MediaContainer: Container
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        guard let folderID else {
            let servers = try await plex.servers()
            guard !servers.isEmpty else { throw SourceError.notConfigured(String(localized: "There's no Plex Media Server on this account.")) }
            if servers.count == 1 { return try await list(folderID: servers[0].clientIdentifier + "|") }
            return servers.map { RemoteItem(id: $0.clientIdentifier + "|", name: $0.name, isFolder: true, size: nil, modified: nil) }
        }
        let (server, path) = try Self.split(folderID)
        let (base, token) = try await plex.address(of: server)
        guard let url = URL(string: base + (path.isEmpty ? "/library/sections" : path)) else { throw SourceError.badResponse }
        let reply: Reply
        do {
            reply = try await HTTP.json(Reply.self, Self.request(url, token: token))
        } catch {
            // The server may have moved to another address: look again next time.
            await plex.forget(server)
            throw error
        }
        if path.isEmpty {
            return (reply.MediaContainer.Directory ?? []).filter { $0.type == "movie" || $0.type == "show" }.map {
                RemoteItem(id: "\(server)|/library/sections/\($0.key)/all", name: $0.title ?? $0.key, isFolder: true, size: nil, modified: nil)
            }
        }
        return (reply.MediaContainer.Metadata ?? []).compactMap { Self.remoteItem($0, server: server) }
    }

    static func split(_ id: String) throws -> (server: String, path: String) {
        guard let bar = id.firstIndex(of: "|") else { throw SourceError.badResponse }
        return (String(id[..<bar]), String(id[id.index(after: bar)...]))
    }

    static func remoteItem(_ e: Entry, server: String) -> RemoteItem? {
        guard let title = e.title else { return nil }
        let modified = e.updatedAt.map { Date(timeIntervalSince1970: $0) }
        if e.type == "show" || e.type == "season" {
            return RemoteItem(id: "\(server)|\(e.key)", name: title, isFolder: true, size: nil, modified: modified)
        }
        guard let media = e.Media?.first, let part = media.Part?.first, let key = part.key else { return nil }
        let ext = MediaServerNames.ext(path: part.file, container: part.container ?? media.container)
        let name: String
        if e.type == "episode", let show = e.grandparentTitle, let number = e.index {
            name = MediaServerNames.episode(show: show, season: e.parentIndex ?? 1, episode: number, title: title, ext: ext)
        } else {
            name = MediaServerNames.movie(title, year: e.year, ext: ext)
        }
        return RemoteItem(id: "\(server)|\(key)", name: name, isFolder: false, size: part.size, modified: modified)
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let (server, path) = try Self.split(item.id)
        let (base, token) = try await plex.address(of: server)
        guard let url = URL(string: base + path) else { throw SourceError.badResponse }
        var headers = Self.headers(token: token)
        headers["Accept"] = nil
        return PlaybackRequest(url: url, headers: { headers }, fileName: item.name)
    }
}

/// The account's servers, and which of each one's addresses works from here (home network first).
private actor PlexServers {
    private let token: String
    private var known: [PlexSource.Server]?
    private var working: [String: String] = [:]

    init(token: String, servers: [PlexSource.Server]? = nil) {
        self.token = token
        known = servers
    }

    func servers() async throws -> [PlexSource.Server] {
        if let known { return known }
        let url = URL(string: "https://plex.tv/api/v2/resources?includeHttps=1&includeRelay=1")!
        let all: [PlexSource.Server]
        do {
            all = try await HTTP.json([PlexSource.Server].self, PlexSource.request(url, token: token))
        } catch SourceError.http(401, _) { throw SourceError.notSignedIn }
        let servers = all.filter { $0.provides?.contains("server") == true }
        known = servers
        return servers
    }

    func forget(_ id: String) {
        working[id] = nil
        if !token.isEmpty { known = nil }
    }

    func address(of id: String) async throws -> (String, token: String?) {
        guard let server = try await servers().first(where: { $0.clientIdentifier == id }) else {
            throw SourceError.notConfigured(String(localized: "That Plex server isn't on this account any more."))
        }
        let token = server.accessToken ?? self.token
        if let base = working[id] { return (base, token) }
        func rank(_ c: PlexSource.Connection) -> Int { c.relay == true ? 2 : c.local == true ? 0 : 1 }
        let connections = server.connections ?? []
        // Everything of one kind is tried at once; Plex's own relay is slow, so it comes last.
        for kind in 0 ... 2 {
            let bases = connections.filter { rank($0) == kind }.map(\.uri)
            let found = await withTaskGroup(of: String?.self) { group -> String? in
                for base in bases {
                    group.addTask {
                        guard let url = URL(string: base + "/identity") else { return nil }
                        var r = PlexSource.request(url, token: token)
                        r.timeoutInterval = 4
                        return (try? await HTTP.send(r)) == nil ? nil : base
                    }
                }
                for await base in group { if let base { group.cancelAll(); return base } }
                return nil
            }
            if let found {
                working[id] = found
                return (found, token)
            }
        }
        throw SourceError.notConfigured(String(localized: "Couldn't reach \(server.name). Check it's switched on and signed in to Plex."))
    }
}
