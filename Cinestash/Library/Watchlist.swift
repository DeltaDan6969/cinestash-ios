import Foundation
import SwiftUI

/// Films and shows you want to watch, whether or not they're in your library yet. Kept on the
/// device and, when Trakt is connected, in step with your Trakt watchlist.
@MainActor
final class Watchlist: ObservableObject {
    static let shared = Watchlist()

    enum Kind: String, Codable { case movie, show }

    struct Entry: Codable, Identifiable, Hashable {
        let kind: Kind
        let tmdbID: Int
        var title: String
        var year: Int?
        var posterPath: String?
        var backdropPath: String?
        var overview: String?
        var addedAt: Date
        var id: String { "\(kind.rawValue):\(tmdbID)" }
    }

    @Published private(set) var entries: [Entry] = []
    /// Set by AppServices: mirrors changes to Trakt when connected.
    var trakt: TraktService?

    private static var file: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("watchlist.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.file), let list = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = list
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { try? data.write(to: Self.file, options: .atomic) }
    }

    func contains(_ kind: Kind, _ tmdbID: Int?) -> Bool {
        guard let tmdbID else { return false }
        return entries.contains { $0.kind == kind && $0.tmdbID == tmdbID }
    }

    func add(_ entry: Entry) {
        guard !contains(entry.kind, entry.tmdbID) else { return }
        entries.insert(entry, at: 0)
        save()
        trakt?.setOnWatchlist(kind: entry.kind, tmdbID: entry.tmdbID, true)
    }

    func remove(_ kind: Kind, _ tmdbID: Int) {
        entries.removeAll { $0.kind == kind && $0.tmdbID == tmdbID }
        save()
        trakt?.setOnWatchlist(kind: kind, tmdbID: tmdbID, false)
    }

    func toggle(_ entry: Entry) {
        if contains(entry.kind, entry.tmdbID) { remove(entry.kind, entry.tmdbID) } else { add(entry) }
    }

    /// Adds what's on Trakt but not here (names and posters looked up on TMDB).
    func merge(fromTrakt remote: [(kind: Kind, tmdbID: Int, title: String, year: Int?)]) async {
        var added = false
        for item in remote where !contains(item.kind, item.tmdbID) {
            var entry = Entry(kind: item.kind, tmdbID: item.tmdbID, title: item.title, year: item.year, addedAt: Date())
            if let client = TMDBClient() {
                if item.kind == .movie, let movie = try? await client.movie(id: item.tmdbID) {
                    entry.posterPath = movie.poster_path
                    entry.backdropPath = movie.backdrop_path
                    entry.overview = movie.overview
                } else if item.kind == .show, let show = try? await client.show(id: item.tmdbID) {
                    entry.posterPath = show.poster_path
                    entry.backdropPath = show.backdrop_path
                    entry.overview = show.overview
                }
            }
            entries.append(entry)
            added = true
        }
        if added { save() }
    }

    static func entry(movie item: LibraryItem) -> Entry? {
        guard let id = item.tmdbID else { return nil }
        return Entry(kind: .movie, tmdbID: id, title: item.title, year: item.year, posterPath: item.posterPath,
                     backdropPath: item.backdropPath, overview: item.overview, addedAt: Date())
    }

    static func entry(movie: TMDBClient.Movie) -> Entry {
        Entry(kind: .movie, tmdbID: movie.id, title: movie.title, year: movie.release_date.flatMap { Int($0.prefix(4)) },
              posterPath: movie.poster_path, backdropPath: movie.backdrop_path, overview: movie.overview, addedAt: Date())
    }

    static func entry(show: TMDBClient.Show) -> Entry {
        Entry(kind: .show, tmdbID: show.id, title: show.name, year: show.first_air_date.flatMap { Int($0.prefix(4)) },
              posterPath: show.poster_path, backdropPath: show.backdrop_path, overview: show.overview, addedAt: Date())
    }

    static func entry(part: TMDBClient.CollectionPart) -> Entry {
        Entry(kind: .movie, tmdbID: part.id, title: part.title, year: part.release_date.flatMap { Int($0.prefix(4)) },
              posterPath: part.poster_path, backdropPath: part.backdrop_path, overview: part.overview, addedAt: Date())
    }
}

/// A film or show from TMDB that isn't in the library: poster, story, trailer and watchlist.
struct TMDBTitleView: View {
    let entry: Watchlist.Entry
    @ObservedObject private var watchlist = Watchlist.shared
    @State private var trailer: TMDBClient.Video?
    @State private var tagline: String?
    @State private var genres: [String] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailHero(backdropPath: entry.backdropPath, posterPath: entry.posterPath)
                VStack(alignment: .leading, spacing: 12) {
                    Text(entry.title).font(.largeTitle.bold())
                    if let tagline, !tagline.isEmpty {
                        Text(tagline).font(.subheadline.italic()).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        if let year = entry.year { Text(String(year)) }
                        Text(entry.kind == .movie ? "Movie" : "TV Show")
                        Text("Not in your library")
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                    if !genres.isEmpty { GenreChips(genres: genres) }
                    HStack {
                        Button { watchlist.toggle(entry) } label: {
                            Label(watchlist.contains(entry.kind, entry.tmdbID) ? "On Watchlist" : "Add to Watchlist",
                                  systemImage: watchlist.contains(entry.kind, entry.tmdbID) ? "checkmark" : "plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        if let trailer {
                            TrailerButton(video: trailer)
                        }
                    }
                    .controlSize(.large)
                    .sensoryFeedback(.success, trigger: watchlist.contains(entry.kind, entry.tmdbID))
                    if let overview = entry.overview, !overview.isEmpty { Text(overview) }
                }
                .padding(.horizontal)
            }
            .padding(.bottom, 30)
        }
        .ignoresSafeArea(edges: .top)
        .task {
            if entry.kind == .movie, let details = await DetailsCache.shared.movie(entry.tmdbID) {
                trailer = TMDBClient.bestTrailer(details.videos)
                tagline = details.tagline
                genres = details.genres?.map(\.name) ?? []
            } else if entry.kind == .show, let details = await DetailsCache.shared.show(entry.tmdbID) {
                trailer = TMDBClient.bestTrailer(details.videos)
                tagline = details.tagline
                genres = details.genres?.map(\.name) ?? []
            }
        }
    }
}

/// Opens a YouTube trailer (in the YouTube app when it's installed).
struct TrailerButton: View {
    let video: TMDBClient.Video
    var compact = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if let url = URL(string: "https://www.youtube.com/watch?v=\(video.key)") { openURL(url) }
        } label: {
            if compact {
                Image(systemName: "play.rectangle").frame(height: 30)
            } else {
                Label("Trailer", systemImage: "play.rectangle")
            }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("Play Trailer")
    }
}
