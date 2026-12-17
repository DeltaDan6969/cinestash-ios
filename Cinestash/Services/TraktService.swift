import Foundation
import SwiftData

/// Optional Trakt.tv account: scrobbles what you watch and imports your watched history.
@MainActor
final class TraktService: ObservableObject {
    struct DeviceCode: Decodable {
        let device_code: String
        let user_code: String
        let verification_url: String
        let expires_in: Int
        let interval: Int
    }
    private struct Tokens: Codable {
        let access_token: String
        let refresh_token: String
        let created_at: Int
        let expires_in: Int
        var expiresAt: Date { Date(timeIntervalSince1970: TimeInterval(created_at + expires_in)) }
    }

    @Published private(set) var isConnected = false
    @Published private(set) var username: String?
    @Published var pendingCode: DeviceCode?
    @Published var status: String?

    private let context: ModelContext
    private static let base = "https://api.trakt.tv"
    private static let keychainKey = "trakt.tokens"

    var isConfigured: Bool { AppConfig.traktClientID != nil && AppConfig.traktClientSecret != nil }

    init(context: ModelContext) {
        self.context = context
        isConnected = Keychain.get(Tokens.self, for: Self.keychainKey) != nil
        username = UserDefaults.standard.string(forKey: "traktUsername")
    }

    // MARK: Requests

    private func request(_ path: String, method: String = "GET", body: Any? = nil, auth: Bool = true) async throws -> Data {
        guard let clientID = AppConfig.traktClientID else { throw SourceError.notConfigured("Trakt isn't set up in this build.") }
        var r = URLRequest(url: URL(string: Self.base + path)!)
        r.httpMethod = method
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("2", forHTTPHeaderField: "trakt-api-version")
        r.setValue(clientID, forHTTPHeaderField: "trakt-api-key")
        if auth { r.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization") }
        if let body { r.httpBody = try JSONSerialization.data(withJSONObject: body) }
        return try await HTTP.send(r)
    }

    private func accessToken() async throws -> String {
        guard var tokens = Keychain.get(Tokens.self, for: Self.keychainKey) else { throw SourceError.notSignedIn }
        if tokens.expiresAt < Date().addingTimeInterval(3600),
           let id = AppConfig.traktClientID, let secret = AppConfig.traktClientSecret {
            let data = try await request("/oauth/token", method: "POST", body: [
                "refresh_token": tokens.refresh_token, "client_id": id, "client_secret": secret,
                "redirect_uri": "urn:ietf:wg:oauth:2.0:oob", "grant_type": "refresh_token"
            ], auth: false)
            tokens = try JSONDecoder().decode(Tokens.self, from: data)
            Keychain.set(tokens, for: Self.keychainKey)
        }
        return tokens.access_token
    }

    // MARK: Sign in (device code: the user types a short code on trakt.tv)

    func connect() async {
        guard let id = AppConfig.traktClientID, let secret = AppConfig.traktClientSecret else {
            status = "Trakt isn't set up in this build (TRAKT_CLIENT_ID / TRAKT_CLIENT_SECRET)."
            return
        }
        do {
            let data = try await request("/oauth/device/code", method: "POST", body: ["client_id": id], auth: false)
            let code = try JSONDecoder().decode(DeviceCode.self, from: data)
            pendingCode = code
            status = nil
            let deadline = Date().addingTimeInterval(TimeInterval(code.expires_in))
            while Date() < deadline, pendingCode != nil {
                try await Task.sleep(nanoseconds: UInt64(max(code.interval, 5)) * 1_000_000_000)
                do {
                    let tokenData = try await request("/oauth/device/token", method: "POST", body: [
                        "code": code.device_code, "client_id": id, "client_secret": secret
                    ], auth: false)
                    let tokens = try JSONDecoder().decode(Tokens.self, from: tokenData)
                    Keychain.set(tokens, for: Self.keychainKey)
                    pendingCode = nil
                    isConnected = true
                    await loadUsername()
                    await importWatched()
                    return
                } catch SourceError.http(let status, _) where status == 400 || status == 429 {
                    continue   // not approved yet / polling too fast
                }
            }
            if pendingCode != nil { status = "The code expired. Try again." }
            pendingCode = nil
        } catch {
            pendingCode = nil
            status = "Couldn't connect: \(error.localizedDescription)"
        }
    }

    func cancelConnect() { pendingCode = nil }

    func disconnect() {
        Keychain.delete(Self.keychainKey)
        UserDefaults.standard.removeObject(forKey: "traktUsername")
        isConnected = false
        username = nil
    }

    private func loadUsername() async {
        struct Settings: Decodable { struct User: Decodable { let username: String }; let user: User }
        if let data = try? await request("/users/settings"),
           let settings = try? JSONDecoder().decode(Settings.self, from: data) {
            username = settings.user.username
            UserDefaults.standard.set(settings.user.username, forKey: "traktUsername")
        }
    }

    // MARK: Scrobbling and history

    private func body(for item: LibraryItem) -> [String: Any]? {
        guard let tmdb = item.tmdbID else { return nil }
        if item.kind == .movie { return ["movie": ["ids": ["tmdb": tmdb]]] }
        guard let season = item.season, let episode = item.episode else { return nil }
        return ["show": ["ids": ["tmdb": tmdb]], "episode": ["season": season, "number": episode]]
    }

    private func libraryItem(key: String) -> LibraryItem? {
        try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first
    }

    /// Tells Trakt where playback stopped. Trakt marks it watched past 80%.
    func scrobbleStop(key: String, position: Double, duration: Double) {
        guard isConnected, Store.isProCached, duration > 0, position > 0, let item = libraryItem(key: key), var body = body(for: item) else { return }
        body["progress"] = min(100, position / duration * 100)
        Task { _ = try? await request("/scrobble/stop", method: "POST", body: body) }
    }

    /// Mirrors "Mark as Watched / Unwatched" to Trakt's history.
    func setWatched(_ items: [LibraryItem], _ watched: Bool) {
        guard isConnected, Store.isProCached else { return }
        var movies: [[String: Any]] = []
        var shows: [Int: [Int: [Int]]] = [:]
        for item in items {
            guard let tmdb = item.tmdbID else { continue }
            if item.kind == .movie {
                movies.append(["ids": ["tmdb": tmdb]])
            } else if let s = item.season, let e = item.episode {
                shows[tmdb, default: [:]][s, default: []].append(e)
            }
        }
        let showBody: [[String: Any]] = shows.map { tmdb, seasons in
            ["ids": ["tmdb": tmdb],
             "seasons": seasons.map { ["number": $0.key, "episodes": $0.value.map { ["number": $0] }] }]
        }
        guard !movies.isEmpty || !showBody.isEmpty else { return }
        let path = watched ? "/sync/history" : "/sync/history/remove"
        Task { _ = try? await request(path, method: "POST", body: ["movies": movies, "shows": showBody]) }
    }

    /// Marks everything Trakt says you've watched as watched here.
    func importWatched() async {
        struct Ids: Decodable { let tmdb: Int? }
        struct MovieEntry: Decodable { struct M: Decodable { let ids: Ids }; let movie: M }
        struct ShowEntry: Decodable {
            struct S: Decodable { let ids: Ids }
            struct Season: Decodable { struct Ep: Decodable { let number: Int }; let number: Int; let episodes: [Ep] }
            let show: S
            let seasons: [Season]?
        }
        status = "Importing your Trakt history…"
        do {
            let movies = try JSONDecoder().decode([MovieEntry].self, from: try await request("/sync/watched/movies"))
            let shows = try JSONDecoder().decode([ShowEntry].self, from: try await request("/sync/watched/shows"))
            var watched = Set(movies.compactMap { $0.movie.ids.tmdb.map { "m:\($0)" } })
            for show in shows {
                guard let tmdb = show.show.ids.tmdb else { continue }
                for season in show.seasons ?? [] {
                    for ep in season.episodes { watched.insert("e:\(tmdb):\(season.number):\(ep.number)") }
                }
            }
            let items = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
            let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
            let byKey = Dictionary(progress.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            var count = 0
            for item in items where watched.contains(item.syncID) && byKey[item.key]?.isWatched != true {
                let record: PlaybackProgress
                if let existing = byKey[item.key] {
                    record = existing
                } else {
                    let playable = item.playable()
                    record = PlaybackProgress(key: item.key, sourceID: item.sourceID, fileID: item.fileID,
                                              fileName: item.fileName, title: playable.title)
                    record.subtitle = playable.subtitle
                    record.artworkPath = playable.artworkPath
                    context.insert(record)
                }
                record.watched = true
                record.position = 0
                count += 1
            }
            try? context.save()
            status = count > 0 ? "Marked \(count) items as watched from Trakt." : "Your library matches your Trakt history."
        } catch {
            status = "Couldn't import from Trakt: \(error.localizedDescription)"
        }
    }
}
