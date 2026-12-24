import Foundation
import SwiftData

/// Optional Trakt.tv account: scrobbles what you watch and imports your watched history.
@MainActor
final class TraktService: ObservableObject {
    @Published private(set) var isConnected = false
    @Published private(set) var username: String?
    @Published var status: String?

    private let context: ModelContext
    private static let base = "https://api.trakt.tv"
    private static let keychainKey = "trakt.oauth"
    /// Must also be added under Redirect URIs in the Trakt app's settings.
    static let redirectURI = "cinestash://trakt"

    var isConfigured: Bool { AppConfig.traktClientID != nil }

    /// Trakt signs apps in with OAuth + PKCE: only the public Client ID is needed.
    private static func oauthConfig(clientID: String) -> OAuthConfig {
        OAuthConfig(authorizeURL: URL(string: "https://trakt.tv/oauth/authorize")!,
                    tokenURL: URL(string: "https://api.trakt.tv/oauth/token")!,
                    clientID: clientID, redirectURI: redirectURI, scopes: [])
    }

    init(context: ModelContext) {
        self.context = context
        isConnected = Keychain.get(OAuthTokens.self, for: Self.keychainKey) != nil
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
        guard var tokens = Keychain.get(OAuthTokens.self, for: Self.keychainKey) else { throw SourceError.notSignedIn }
        if tokens.expiresAt < Date().addingTimeInterval(3600), let refresh = tokens.refreshToken,
           let id = AppConfig.traktClientID {
            tokens = try await OAuthTokenEndpoint.request(config: Self.oauthConfig(clientID: id), params: [
                "grant_type": "refresh_token", "refresh_token": refresh,
                "client_id": id, "redirect_uri": Self.redirectURI,
            ], previousRefreshToken: refresh)
            Keychain.set(tokens, for: Self.keychainKey)
        }
        return tokens.accessToken
    }

    // MARK: Sign in (Trakt's page opens in a browser sheet, PKCE)

    func connect() async {
        guard let id = AppConfig.traktClientID else {
            status = "Trakt isn't set up in this build (TRAKT_CLIENT_ID)."
            return
        }
        status = nil
        do {
            let tokens = try await OAuthSignIn().signIn(with: Self.oauthConfig(clientID: id))
            Keychain.set(tokens, for: Self.keychainKey)
            isConnected = true
            await loadUsername()
            await importWatched()
            await importWatchlist()
        } catch SourceError.cancelled {
            // closed the sign-in sheet
        } catch {
            status = String(localized: "Couldn't connect: \(error.localizedDescription)")
        }
    }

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
        guard isConnected, ProfileStore.isMain, Store.isProCached, duration > 0, position > 0, let item = libraryItem(key: key), var body = body(for: item) else { return }
        body["progress"] = min(100, position / duration * 100)
        Task { _ = try? await request("/scrobble/stop", method: "POST", body: body) }
    }

    /// Mirrors "Mark as Watched / Unwatched" to Trakt's history.
    func setWatched(_ items: [LibraryItem], _ watched: Bool) {
        guard isConnected, ProfileStore.isMain, Store.isProCached else { return }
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

    // MARK: Watchlist

    /// Adds to or removes from the Trakt watchlist.
    func setOnWatchlist(kind: Watchlist.Kind, tmdbID: Int, _ on: Bool) {
        guard isConnected, ProfileStore.isMain else { return }
        let entry: [String: Any] = ["ids": ["tmdb": tmdbID]]
        let body: [String: Any] = kind == .movie ? ["movies": [entry]] : ["shows": [entry]]
        Task { _ = try? await request(on ? "/sync/watchlist" : "/sync/watchlist/remove", method: "POST", body: body) }
    }

    /// Brings Trakt's watchlist into the app's.
    func importWatchlist() async {
        guard isConnected, ProfileStore.isMain else { return }
        struct Ids: Decodable { let tmdb: Int? }
        struct Item: Decodable { let title: String?; let year: Int?; let ids: Ids }
        struct Entry: Decodable { let type: String; let movie: Item?; let show: Item? }
        guard let data = try? await request("/sync/watchlist"),
              let list = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        let remote: [(kind: Watchlist.Kind, tmdbID: Int, title: String, year: Int?)] = list.compactMap { entry in
            if entry.type == "movie", let m = entry.movie, let id = m.ids.tmdb { return (.movie, id, m.title ?? "Movie", m.year) }
            if entry.type == "show", let s = entry.show, let id = s.ids.tmdb { return (.show, id, s.title ?? "Show", s.year) }
            return nil
        }
        await Watchlist.shared.merge(fromTrakt: remote)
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
        guard ProfileStore.isMain else { return }
        status = String(localized: "Importing your Trakt history…")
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
            status = count > 0 ? String(localized: "Marked \(count) items as watched from Trakt.") : String(localized: "Your library matches your Trakt history.")
        } catch {
            status = String(localized: "Couldn't import from Trakt: \(error.localizedDescription)")
        }
    }
}
