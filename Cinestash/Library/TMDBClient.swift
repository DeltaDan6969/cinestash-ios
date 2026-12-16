import Foundation

/// Looks up posters and descriptions on themoviedb.org.
struct TMDBClient {
    struct Movie: Decodable { let id: Int; let title: String; let overview: String?; let poster_path: String?; let backdrop_path: String?; let release_date: String? }
    struct Show: Decodable { let id: Int; let name: String; let overview: String?; let poster_path: String?; let backdrop_path: String?; let first_air_date: String? }
    struct Episode: Decodable { let name: String?; let overview: String?; let still_path: String? }
    private struct Page<T: Decodable>: Decodable { let results: [T] }

    let key: String

    init?() {
        guard let key = AppConfig.tmdbKey else { return nil }
        self.key = key
    }

    static func imageURL(_ path: String?, size: String = "w342") -> URL? {
        guard let path, !path.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")
    }

    private func get<T: Decodable>(_ path: String, _ query: [String: String] = [:], as type: T.Type) async throws -> T {
        var c = URLComponents(string: "https://api.themoviedb.org/3\(path)")!
        var items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        // v4 "read access tokens" are JWTs; v3 keys are short hex strings.
        let isBearer = key.hasPrefix("eyJ")
        if !isBearer { items.append(URLQueryItem(name: "api_key", value: key)) }
        c.queryItems = items
        var request = URLRequest(url: c.url!)
        if isBearer { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return try await HTTP.json(T.self, request)
    }

    func searchMovie(_ title: String, year: Int?) async throws -> Movie? {
        var q = ["query": title, "include_adult": "false"]
        if let year { q["year"] = String(year) }
        if let hit = try await get("/search/movie", q, as: Page<Movie>.self).results.first { return hit }
        if year != nil { return try await get("/search/movie", ["query": title], as: Page<Movie>.self).results.first }
        return nil
    }

    func searchShow(_ title: String, year: Int?) async throws -> Show? {
        var q = ["query": title]
        if let year { q["first_air_date_year"] = String(year) }
        if let hit = try await get("/search/tv", q, as: Page<Show>.self).results.first { return hit }
        if year != nil { return try await get("/search/tv", ["query": title], as: Page<Show>.self).results.first }
        return nil
    }

    func episode(show: Int, season: Int, episode: Int) async throws -> Episode {
        try await get("/tv/\(show)/season/\(season)/episode/\(episode)", as: Episode.self)
    }
}
