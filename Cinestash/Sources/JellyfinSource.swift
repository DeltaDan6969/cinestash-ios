import Foundation

/// A Jellyfin media server. Item IDs are Jellyfin's own.
final class JellyfinSource: MediaSource {
    struct Session: Codable {
        let token: String
        let userID: String
    }

    private let server: URL
    private let session: Session

    init(accountID: UUID, config: SourceConfig) throws {
        guard let raw = config.serverURL, let url = URL(string: raw) else {
            throw SourceError.notConfigured("Missing server address.")
        }
        guard let session = Keychain.get(Session.self, for: "jellyfin.\(accountID.uuidString)") else { throw SourceError.notSignedIn }
        self.server = url
        self.session = session
    }

    init(server: URL, session: Session) {
        self.server = server
        self.session = session
    }

    private static func authorization(token: String?) -> String {
        "MediaBrowser Client=\"Cinestash\", Device=\"Cinestash\", DeviceId=\"\(DeviceIdentity.id)\", Version=\"1.0\""
            + (token.map { ", Token=\"\($0)\"" } ?? "")
    }

    static func signIn(server: URL, username: String, password: String) async throws -> (Session, serverName: String?) {
        struct Login: Encodable { let Username: String; let Pw: String }
        struct Reply: Decodable {
            struct User: Decodable { let Id: String }
            let AccessToken: String
            let User: User
        }
        struct Info: Decodable { let ServerName: String? }
        var request = URLRequest(url: server.appendingPathComponent("Users/AuthenticateByName"))
        request.httpMethod = "POST"
        request.setValue(authorization(token: nil), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Login(Username: username, Pw: password))
        let reply: Reply
        do {
            reply = try await HTTP.json(Reply.self, request)
        } catch SourceError.http(401, _) {
            throw SourceError.notConfigured(String(localized: "Jellyfin didn't accept that user name or password."))
        }
        let info = try? await HTTP.json(Info.self, URLRequest(url: server.appendingPathComponent("System/Info/Public")))
        return (Session(token: reply.AccessToken, userID: reply.User.Id), info?.ServerName)
    }

    // MARK: Listing

    struct Item: Decodable {
        struct Media: Decodable { let Size: Int64?; let Container: String?; let Path: String? }
        let Id: String
        let Name: String?
        let `Type`: String?
        let CollectionType: String?
        let IsFolder: Bool?
        let ProductionYear: Int?
        let SeriesName: String?
        let ParentIndexNumber: Int?
        let IndexNumber: Int?
        let LocationType: String?
        let DateCreated: String?
        let MediaSources: [Media]?
    }

    private struct Page: Decodable { let Items: [Item] }

    private func get(_ path: String, _ query: [String: String] = [:]) async throws -> [Item] {
        var c = URLComponents(url: server.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var request = URLRequest(url: c.url!)
        request.setValue(Self.authorization(token: session.token), forHTTPHeaderField: "Authorization")
        do {
            return try await HTTP.json(Page.self, request).Items
        } catch SourceError.http(401, _) { throw SourceError.notSignedIn }
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        guard let folderID else {
            // Collections and playlists only repeat what the libraries hold.
            let video: Set<String> = ["movies", "tvshows", "homevideos", "musicvideos", "mixed", "unknown"]
            return try await get("Users/\(session.userID)/Views")
                .filter { $0.CollectionType.map { video.contains($0.lowercased()) } ?? true }
                .compactMap(Self.remoteItem)
        }
        return try await get("Users/\(session.userID)/Items", ["ParentId": folderID, "Fields": "MediaSources,DateCreated"])
            .compactMap(Self.remoteItem)
    }

    static func remoteItem(_ item: Item) -> RemoteItem? {
        guard let name = item.Name, item.LocationType != "Virtual" else { return nil }
        // DateCreated has seven decimals, which date formatters don't take.
        let modified = item.DateCreated.flatMap { ISO8601DateFormatter().date(from: String($0.prefix(19)) + "Z") }
        if item.IsFolder == true { return RemoteItem(id: item.Id, name: name, isFolder: true, size: nil, modified: modified) }
        guard ["Movie", "Episode", "Video", "MusicVideo"].contains(item.Type ?? "") else { return nil }
        let media = item.MediaSources?.first
        let ext = MediaServerNames.ext(path: media?.Path, container: media?.Container)
        let fileName: String
        if item.Type == "Episode", let show = item.SeriesName, let number = item.IndexNumber {
            fileName = MediaServerNames.episode(show: show, season: item.ParentIndexNumber ?? 1, episode: number, title: name, ext: ext)
        } else {
            fileName = MediaServerNames.movie(name, year: item.ProductionYear, ext: ext)
        }
        return RemoteItem(id: item.Id, name: fileName, isFolder: false, size: media?.Size, modified: modified)
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        // static: the file exactly as it is, so Dolby Vision and Atmos arrive untouched.
        var c = URLComponents(url: server.appendingPathComponent("Videos/\(item.id)/stream"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "static", value: "true")]
        let header = Self.authorization(token: session.token)
        return PlaybackRequest(url: c.url!, headers: { ["Authorization": header] }, fileName: item.name)
    }
}
