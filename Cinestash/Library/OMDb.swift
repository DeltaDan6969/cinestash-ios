import SwiftUI

/// IMDb, Rotten Tomatoes and Metacritic scores from omdbapi.com (needs a free OMDb key).
actor OMDb {
    static let shared = OMDb()

    struct Scores: Codable, Equatable {
        var imdb: String?          // "7.8"
        var rottenTomatoes: String? // "91%"
        var metacritic: String?    // "74"
        var isEmpty: Bool { imdb == nil && rottenTomatoes == nil && metacritic == nil }
    }

    private struct Reply: Decodable {
        struct Rating: Decodable {
            let source: String
            let value: String
            enum CodingKeys: String, CodingKey { case source = "Source", value = "Value" }
        }
        let response: String
        let imdbRating: String?
        let metascore: String?
        let ratings: [Rating]?
        enum CodingKeys: String, CodingKey {
            case response = "Response", imdbRating, metascore = "Metascore", ratings = "Ratings"
        }
    }

    private var memory: [String: Scores] = [:]
    private static let diskKey = "omdbScores"
    /// Scores are kept for a week, then fetched again.
    private static let maxAge: TimeInterval = 7 * 24 * 3600

    func scores(imdbID: String?) async -> Scores? {
        guard let imdbID, !imdbID.isEmpty, let key = AppConfig.omdbKey else { return nil }
        if let hit = memory[imdbID] { return hit }
        if let saved = Self.load(imdbID) {
            memory[imdbID] = saved
            return saved
        }
        var c = URLComponents(string: "https://www.omdbapi.com/")!
        c.queryItems = [URLQueryItem(name: "i", value: imdbID), URLQueryItem(name: "apikey", value: key)]
        guard let url = c.url, let response = try? await HTTP.json(Reply.self, URLRequest(url: url)),
              response.response == "True" else { return nil }
        func clean(_ value: String?) -> String? {
            guard let value, value != "N/A", !value.isEmpty else { return nil }
            return value
        }
        var scores = Scores()
        scores.imdb = clean(response.imdbRating)
        scores.metacritic = clean(response.metascore)
        scores.rottenTomatoes = clean(response.ratings?.first { $0.source == "Rotten Tomatoes" }?.value)
        memory[imdbID] = scores
        Self.save(imdbID, scores)
        return scores
    }

    private struct Saved: Codable { let scores: Scores; let at: Date }

    private static func load(_ id: String) -> Scores? {
        guard let all = UserDefaults.standard.dictionary(forKey: diskKey) as? [String: Data],
              let data = all[id], let saved = try? JSONDecoder().decode(Saved.self, from: data),
              Date().timeIntervalSince(saved.at) < maxAge else { return nil }
        return saved.scores
    }

    private static func save(_ id: String, _ scores: Scores) {
        var all = UserDefaults.standard.dictionary(forKey: diskKey) as? [String: Data] ?? [:]
        // Keep the list from growing forever.
        if all.count > 800 { all = [:] }
        all[id] = try? JSONEncoder().encode(Saved(scores: scores, at: Date()))
        UserDefaults.standard.set(all, forKey: diskKey)
    }
}

/// "IMDb 7.8 · 🍅 91% · Metacritic 74" under a title, when an OMDb key is set.
struct ScoresRow: View {
    let imdbID: String?
    var tmdbRating: Double?
    @State private var scores: OMDb.Scores?

    var body: some View {
        HStack(spacing: 14) {
            if let imdb = scores?.imdb {
                badge("IMDb", imdb, color: Color(red: 0.96, green: 0.77, blue: 0.09), dark: true)
            }
            if let tomato = scores?.rottenTomatoes {
                let fresh = (Int(tomato.dropLast()) ?? 0) >= 60
                Label(tomato, systemImage: fresh ? "leaf.fill" : "leaf")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(fresh ? .red : .green)
                    .accessibilityLabel("Rotten Tomatoes \(tomato)")
            }
            if let meta = scores?.metacritic {
                badge("Metacritic", meta, color: metaColor(meta), dark: false)
            }
            if scores?.imdb == nil, let tmdbRating, tmdbRating > 0 {
                Label(Format.rating(tmdbRating), systemImage: "star.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                    .accessibilityLabel("TMDB rating \(Format.rating(tmdbRating))")
            }
        }
        .task(id: imdbID) { scores = await OMDb.shared.scores(imdbID: imdbID) }
    }

    private func badge(_ name: String, _ value: String, color: Color, dark: Bool) -> some View {
        HStack(spacing: 5) {
            Text(name == "IMDb" ? "IMDb" : "MC")
                .font(.caption2.weight(.heavy))
                .padding(.horizontal, 4).padding(.vertical, 1)
                .background(color, in: RoundedRectangle(cornerRadius: 3))
                .foregroundStyle(dark ? .black : .white)
            Text(value).font(.subheadline.weight(.semibold))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name) \(value)")
    }

    private func metaColor(_ value: String) -> Color {
        let score = Int(value) ?? 0
        return score >= 61 ? Color(red: 0.4, green: 0.8, blue: 0.2) : score >= 40 ? Color(red: 1, green: 0.8, blue: 0.2) : .red
    }
}
