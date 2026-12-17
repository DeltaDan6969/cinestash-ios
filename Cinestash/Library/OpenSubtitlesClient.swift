import Foundation

/// Finds and downloads subtitles from opensubtitles.com (REST API v1).
struct OpenSubtitlesClient {
    struct Result: Identifiable, Hashable {
        let id: Int          // file_id
        let fileName: String
        let language: String
        let release: String
        let downloads: Int
        let hearingImpaired: Bool
    }

    private struct SearchResponse: Decodable {
        struct Item: Decodable { let attributes: Attributes }
        struct Attributes: Decodable {
            let language: String?
            let release: String?
            let download_count: Int?
            let hearing_impaired: Bool?
            let files: [File]
        }
        struct File: Decodable { let file_id: Int; let file_name: String? }
        let data: [Item]
    }

    private static let base = "https://api.opensubtitles.com/api/v1"
    let apiKey: String

    init?() {
        guard let key = AppConfig.openSubtitlesKey else { return nil }
        apiKey = key
    }

    private func request(_ path: String, query: [String: String] = [:], method: String = "GET", body: [String: Any]? = nil,
                         token: String? = nil) -> URLRequest {
        var c = URLComponents(string: Self.base + path)!
        if !query.isEmpty {
            // The API wants parameters sorted and lower-case.
            c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value.lowercased()) }
        }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        r.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        r.setValue("Cinestash v1.0", forHTTPHeaderField: "User-Agent")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return r
    }

    /// Searches by TMDB id when we have one, otherwise by title.
    func search(movieTMDB: Int?, showTMDB: Int?, season: Int?, episode: Int?, query: String, languages: String) async throws -> [Result] {
        var q = ["languages": languages]
        if let showTMDB {
            q["parent_tmdb_id"] = String(showTMDB)
            if let season { q["season_number"] = String(season) }
            if let episode { q["episode_number"] = String(episode) }
        } else if let movieTMDB {
            q["tmdb_id"] = String(movieTMDB)
        } else {
            q["query"] = query
            if let season { q["season_number"] = String(season) }
            if let episode { q["episode_number"] = String(episode) }
        }
        let response = try await HTTP.json(SearchResponse.self, request("/subtitles", query: q))
        return response.data.compactMap { item in
            guard let file = item.attributes.files.first else { return nil }
            return Result(id: file.file_id, fileName: file.file_name ?? "subtitle.srt",
                          language: item.attributes.language ?? "?", release: item.attributes.release ?? "",
                          downloads: item.attributes.download_count ?? 0,
                          hearingImpaired: item.attributes.hearing_impaired ?? false)
        }
        .sorted { $0.downloads > $1.downloads }
    }

    /// Downloads a subtitle into a temporary file and returns its location.
    func download(_ result: Result) async throws -> URL {
        struct Link: Decodable { let link: String; let file_name: String? }
        let token = try? await loginIfConfigured()
        let link = try await HTTP.json(Link.self, request("/download", method: "POST", body: ["file_id": result.id], token: token))
        guard let url = URL(string: link.link) else { throw SourceError.badResponse }
        let data = try await HTTP.send(URLRequest(url: url))
        let name = link.file_name ?? result.fileName
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("subs-\(result.id)-\(name)")
        try data.write(to: file)
        return file
    }

    /// Signs in with the account from Settings (optional; raises the daily download limit).
    private func loginIfConfigured() async throws -> String? {
        guard let user = UserDefaults.standard.string(forKey: SettingsKeys.openSubtitlesUser), !user.isEmpty,
              let password = Keychain.get(String.self, for: "opensubtitles.password") else { return nil }
        struct Login: Decodable { let token: String }
        return try await HTTP.json(Login.self, request("/login", method: "POST", body: ["username": user, "password": password])).token
    }
}
