import Foundation

/// Looks up posters and descriptions on themoviedb.org.
struct TMDBClient {
    struct Movie: Decodable { let id: Int; let title: String; let overview: String?; let poster_path: String?; let backdrop_path: String?; let release_date: String? }
    struct Show: Decodable { let id: Int; let name: String; let overview: String?; let poster_path: String?; let backdrop_path: String?; let first_air_date: String? }
    struct Episode: Decodable {
        let episode_number: Int
        let air_date: String?
        let name: String?
        let overview: String?
        let still_path: String?
    }
    private struct Season: Decodable { let episodes: [Episode] }
    struct Genre: Decodable, Hashable { let id: Int; let name: String }
    struct CollectionRef: Decodable { let id: Int; let name: String; let poster_path: String?; let backdrop_path: String? }
    struct CastMember: Decodable, Identifiable, Hashable {
        let id: Int
        let name: String
        let character: String?
        let profile_path: String?
    }
    struct Credits: Decodable { let cast: [CastMember] }
    struct Video: Decodable, Hashable {
        let key: String
        let site: String
        let type: String
        let name: String?
        let official: Bool?
        let iso_639_1: String?
    }
    struct Videos: Decodable { let results: [Video] }
    struct ImageInfo: Decodable, Hashable, Identifiable {
        let file_path: String
        let iso_639_1: String?
        let vote_average: Double?
        let width: Int?
        let height: Int?
        var id: String { file_path }
    }
    struct Images: Decodable {
        let posters: [ImageInfo]?
        let backdrops: [ImageInfo]?
        /// Title artwork (the film's logo), with a see-through background.
        let logos: [ImageInfo]?
    }
    struct CollectionPart: Decodable, Identifiable, Hashable {
        let id: Int
        let title: String
        let overview: String?
        let poster_path: String?
        let backdrop_path: String?
        let release_date: String?
    }
    struct CollectionDetails: Decodable {
        let id: Int
        let name: String
        let overview: String?
        let poster_path: String?
        let backdrop_path: String?
        let parts: [CollectionPart]
    }
    struct MovieDetails: Decodable {
        let id: Int
        let runtime: Int?
        let vote_average: Double?
        let genres: [Genre]?
        let tagline: String?
        let belongs_to_collection: CollectionRef?
        let credits: Credits?
        let videos: Videos?
        let release_dates: ReleaseDates?
        /// For IMDb and Rotten Tomatoes scores (OMDb).
        let imdb_id: String?
    }
    struct ReleaseDates: Decodable {
        struct Country: Decodable {
            struct Release: Decodable { let certification: String? }
            let iso_3166_1: String
            let release_dates: [Release]
        }
        let results: [Country]
    }
    struct ContentRatings: Decodable {
        struct CountryRating: Decodable { let iso_3166_1: String; let rating: String? }
        let results: [CountryRating]
    }
    struct NextEpisode: Decodable, Hashable {
        let air_date: String?
        let season_number: Int?
        let episode_number: Int?
        let name: String?
    }
    struct ShowDetails: Decodable {
        let id: Int
        let status: String?
        let next_episode_to_air: NextEpisode?
        let vote_average: Double?
        let genres: [Genre]?
        let overview: String?
        let episode_run_time: [Int]?
        let tagline: String?
        let number_of_seasons: Int?
        let credits: Credits?
        let videos: Videos?
        let content_ratings: ContentRatings?
        let external_ids: ExternalIDs?
    }
    struct ExternalIDs: Decodable { let imdb_id: String? }
    /// Someone's films and shows (for cast pages).
    struct PersonCredit: Decodable, Identifiable, Hashable {
        let id: Int
        let media_type: String?
        let title: String?
        let name: String?
        let character: String?
        let poster_path: String?
        let backdrop_path: String?
        let overview: String?
        let release_date: String?
        let first_air_date: String?
        let popularity: Double?
        let episode_count: Int?

        var displayTitle: String { title ?? name ?? "" }
        var year: Int? { (release_date ?? first_air_date).flatMap { Int($0.prefix(4)) } }
        var isMovie: Bool { media_type == "movie" }
    }
    struct PersonCredits: Decodable { let cast: [PersonCredit] }
    struct Person: Decodable {
        let id: Int
        let name: String
        let biography: String?
        let birthday: String?
        let place_of_birth: String?
        let profile_path: String?
        let known_for_department: String?
        let combined_credits: PersonCredits?
    }
    private struct Page<T: Decodable>: Decodable { let results: [T] }

    let key: String

    init?() {
        guard let key = AppConfig.tmdbKey else { return nil }
        self.key = key
    }

    /// Parses TMDB's "yyyy-MM-dd" dates.
    static func date(_ string: String?) -> Date? {
        guard let string, string.count >= 10 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(string.prefix(10)))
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
        do {
            return try await HTTP.json(T.self, request)
        } catch SourceError.http(let code, _) where code == 429 {
            // Rate limited: wait a moment and try once more.
            try await Task.sleep(nanoseconds: 1_500_000_000)
            return try await HTTP.json(T.self, request)
        }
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

    func searchMovies(_ query: String) async throws -> [Movie] {
        try await get("/search/movie", ["query": query, "include_adult": "false"], as: Page<Movie>.self).results
    }

    func searchShows(_ query: String) async throws -> [Show] {
        try await get("/search/tv", ["query": query], as: Page<Show>.self).results
    }

    func movie(id: Int) async throws -> Movie {
        try await get("/movie/\(id)", as: Movie.self)
    }

    func show(id: Int) async throws -> Show {
        try await get("/tv/\(id)", as: Show.self)
    }

    func movieDetails(id: Int, credits: Bool = false) async throws -> MovieDetails {
        try await get("/movie/\(id)", credits ? ["append_to_response": "credits,videos,release_dates"] : [:], as: MovieDetails.self)
    }

    func showDetails(id: Int, credits: Bool = false) async throws -> ShowDetails {
        try await get("/tv/\(id)", credits ? ["append_to_response": "credits,videos,content_ratings,external_ids"] : [:], as: ShowDetails.self)
    }

    /// An actor's details and everything they've been in.
    func person(id: Int) async throws -> Person {
        try await get("/person/\(id)", ["append_to_response": "combined_credits"], as: Person.self)
    }

    /// Posters and backdrops for a movie or show (English and text-free ones).
    func images(movie id: Int) async throws -> Images {
        try await get("/movie/\(id)/images", ["include_image_language": "en,null"], as: Images.self)
    }

    func images(show id: Int) async throws -> Images {
        try await get("/tv/\(id)/images", ["include_image_language": "en,null"], as: Images.self)
    }

    /// Every film in a collection ("The Dark Knight Collection").
    func collection(id: Int) async throws -> CollectionDetails {
        try await get("/collection/\(id)", as: CollectionDetails.self)
    }

    /// The age rating where the user lives (else the US one): "PG-13", "15", "TV-MA"…
    static func certification(_ details: MovieDetails?) -> String? {
        guard let countries = details?.release_dates?.results else { return nil }
        for code in Rating.regions {
            if let c = countries.first(where: { $0.iso_3166_1 == code }),
               let cert = c.release_dates.compactMap({ $0.certification }).first(where: { !$0.isEmpty }) {
                return Rating.tag(code, cert)
            }
        }
        return nil
    }

    static func certification(_ details: ShowDetails?) -> String? {
        guard let ratings = details?.content_ratings?.results else { return nil }
        for code in Rating.regions {
            if let r = ratings.first(where: { $0.iso_3166_1 == code })?.rating, !r.isEmpty { return Rating.tag(code, r) }
        }
        return nil
    }

    /// The best trailer to show: an official YouTube trailer, else any trailer or teaser.
    static func bestTrailer(_ videos: Videos?) -> Video? {
        let list = (videos?.results ?? []).filter { $0.site == "YouTube" }
        let ranked = list.sorted { a, b in
            func score(_ v: Video) -> Int {
                (v.type == "Trailer" ? 4 : v.type == "Teaser" ? 2 : 0) + (v.official == true ? 2 : 0) + (v.iso_639_1 == "en" ? 1 : 0)
            }
            return score(a) > score(b)
        }
        return ranked.first { $0.type == "Trailer" || $0.type == "Teaser" }
    }

    func season(show: Int, season: Int) async throws -> [Episode] {
        try await get("/tv/\(show)/season/\(season)", as: Season.self).episodes
    }

    /// Checks the key with a cheap request. Throws if TMDB rejects it.
    func verify() async throws {
        struct Configuration: Decodable {}
        _ = try await get("/configuration", as: Configuration.self)
    }
}
