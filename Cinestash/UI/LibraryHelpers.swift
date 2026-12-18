import SwiftUI
import SwiftData

/// Fast lookups of watch progress by library key.
struct WatchIndex {
    let byKey: [String: PlaybackProgress]

    init(_ progress: [PlaybackProgress]) {
        byKey = Dictionary(progress.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func progress(_ item: LibraryItem) -> PlaybackProgress? { byKey[item.key] }
    func isWatched(_ item: LibraryItem) -> Bool { byKey[item.key]?.isWatched == true }
    func inProgress(_ item: LibraryItem) -> PlaybackProgress? {
        guard let p = byKey[item.key], p.isInProgress, !p.isWatched else { return nil }
        return p
    }
    func unwatchedCount(_ episodes: [LibraryItem]) -> Int { episodes.filter { !isWatched($0) }.count }

    /// The episode to play next: one already started, else the one after the last
    /// watched, else the first unwatched.
    func upNext(_ episodes: [LibraryItem]) -> LibraryItem? {
        let ordered = episodes.sortedByEpisode()
        if let started = ordered.filter({ inProgress($0) != nil })
            .max(by: { (byKey[$0.key]?.updatedAt ?? .distantPast) < (byKey[$1.key]?.updatedAt ?? .distantPast) }) {
            return started
        }
        if let lastWatched = ordered.lastIndex(where: isWatched), lastWatched + 1 < ordered.count {
            return ordered[(lastWatched + 1)...].first { !isWatched($0) } ?? ordered[lastWatched + 1]
        }
        return ordered.first { !isWatched($0) }
    }
}

extension Array where Element == LibraryItem {
    func sortedByEpisode() -> [LibraryItem] {
        sorted { ($0.season ?? 0, $0.episode ?? 0, $0.fileName) < ($1.season ?? 0, $1.episode ?? 0, $1.fileName) }
    }
}

enum Format {
    static func runtime(minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    static func remaining(seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(max(1, minutes))m left"
    }

    static func rating(_ value: Double) -> String { String(format: "%.1f", value) }
}

extension LibraryItem {
    /// "2024 · 2h 10m · ★ 7.8"
    var infoLine: String {
        var parts: [String] = []
        if let year { parts.append(String(year)) }
        if let runtime, runtime > 0 { parts.append(Format.runtime(minutes: runtime)) }
        if let rating { parts.append("★ " + Format.rating(rating)) }
        return parts.joined(separator: " · ")
    }
}

/// Fetched-on-demand extras (cast, taglines), kept for the session.
@MainActor
final class DetailsCache {
    static let shared = DetailsCache()
    private var movies: [Int: TMDBClient.MovieDetails] = [:]
    private var shows: [Int: TMDBClient.ShowDetails] = [:]

    func movie(_ id: Int) async -> TMDBClient.MovieDetails? {
        if let hit = movies[id] { return hit }
        guard let client = TMDBClient(), let d = try? await client.movieDetails(id: id, credits: true) else { return nil }
        movies[id] = d
        return d
    }

    func show(_ id: Int) async -> TMDBClient.ShowDetails? {
        if let hit = shows[id] { return hit }
        guard let client = TMDBClient(), let d = try? await client.showDetails(id: id, credits: true) else { return nil }
        shows[id] = d
        return d
    }
}

struct CastRow: View {
    let cast: [TMDBClient.CastMember]

    var body: some View {
        if !cast.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Cast").font(.title3.bold()).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(cast.prefix(20)) { person in
                            VStack(spacing: 6) {
                                Artwork(path: person.profile_path, size: "w185", placeholderSymbol: "person.fill")
                                    .frame(width: 78, height: 78)
                                    .clipShape(Circle())
                                Text(person.name).font(.caption.weight(.semibold)).lineLimit(2)
                                    .multilineTextAlignment(.center)
                                if let character = person.character, !character.isEmpty {
                                    Text(character).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            .frame(width: 90)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}

/// Wrapping row of genre chips.
struct GenreChips: View {
    let genres: [String]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(genres, id: \.self) { genre in
                    Text(genre).font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.white.opacity(0.12), in: Capsule())
                }
            }
        }
    }
}

/// Search TMDB and pick the right movie or show when the automatic match is wrong.
struct FixMatchView: View {
    enum Target {
        case movie(LibraryItem)
        case show(key: String, title: String)
    }

    let target: Target
    var onChoose: ((Int) -> Void)? = nil
    @EnvironmentObject private var scanner: LibraryScanner
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Result] = []
    @State private var searching = false
    @State private var message: String?

    struct Result: Identifiable {
        let id: Int
        let title: String
        let year: String?
        let posterPath: String?
        let overview: String?
    }

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Text(message).foregroundStyle(.secondary)
                }
                ForEach(results) { result in
                    Button { choose(result) } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Artwork(path: result.posterPath, size: "w185")
                                .frame(width: 56, height: 84)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(result.title).font(.headline)
                                if let year = result.year { Text(year).font(.subheadline).foregroundStyle(.secondary) }
                                if let overview = result.overview {
                                    Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .overlay { if searching { ProgressView() } }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search The Movie Database")
            .onSubmit(of: .search) { Task { await search() } }
            .navigationTitle("Fix Match")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task {
                switch target {
                case .movie(let item): query = item.title
                case .show(_, let title): query = title
                }
                await search()
            }
        }
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        guard let client = TMDBClient() else {
            message = "Add your TMDB API key in Settings first."
            return
        }
        searching = true
        defer { searching = false }
        do {
            switch target {
            case .movie:
                results = try await client.searchMovies(q).map {
                    Result(id: $0.id, title: $0.title, year: $0.release_date.map { String($0.prefix(4)) },
                           posterPath: $0.poster_path, overview: $0.overview)
                }
            case .show:
                results = try await client.searchShows(q).map {
                    Result(id: $0.id, title: $0.name, year: $0.first_air_date.map { String($0.prefix(4)) },
                           posterPath: $0.poster_path, overview: $0.overview)
                }
            }
            message = results.isEmpty ? "No matches. Try a different title." : nil
        } catch {
            message = "Search failed: \(error.localizedDescription)"
        }
    }

    private func choose(_ result: Result) {
        switch target {
        case .movie(let item): scanner.fixMatch(movie: item, tmdbID: result.id)
        case .show(let key, _): scanner.fixMatch(showGroupKey: key, tmdbID: result.id)
        }
        onChoose?(result.id)
        dismiss()
    }
}

extension Format {
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The A–Z strip down the side of a title-sorted grid. Drag or tap a letter to jump.
struct AlphabetIndex: View {
    let letters: [String]
    let onSelect: (String) -> Void
    @State private var current: String?
    @State private var accessibilityIndex = 0

    private static let rowHeight: CGFloat = 16

    /// "Éclair" → "E", "2001" → "#".
    static func letter(for title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard let first = folded.first, first.isLetter, first.isASCII else { return "#" }
        return String(first).uppercased()
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(letters, id: \.self) { letter in
                Text(letter)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(letter == current ? Color.white : Color.orange)
                    .frame(width: 20, height: Self.rowHeight)
            }
        }
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let index = min(max(0, Int((value.location.y - 6) / Self.rowHeight)), letters.count - 1)
                    guard letters.indices.contains(index), letters[index] != current else { return }
                    current = letters[index]
                    onSelect(letters[index])
                }
                .onEnded { _ in current = nil }
        )
        .sensoryFeedback(.selection, trigger: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Jump to letter")
        .accessibilityValue(letters.indices.contains(accessibilityIndex) ? letters[accessibilityIndex] : "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: accessibilityIndex = min(accessibilityIndex + 1, letters.count - 1)
            case .decrement: accessibilityIndex = max(accessibilityIndex - 1, 0)
            @unknown default: break
            }
            if letters.indices.contains(accessibilityIndex) { onSelect(letters[accessibilityIndex]) }
        }
    }
}

// MARK: - Several files of the same movie

extension LibraryItem {
    /// Files of the same movie (a 4K and an HD copy…) share their TMDB match.
    var versionGroupKey: String {
        guard kind == .movie, let tmdbID else { return key }
        return "tmdb:\(tmdbID)"
    }

    /// What sets this file apart, read from its name: "4K · Dolby Vision · Atmos · MKV · 58.2 GB".
    var versionLabel: String {
        let name = fileName.lowercased()
        func has(_ words: String...) -> Bool {
            words.contains { word in
                name.range(of: "(^|[^a-z0-9])\(word)([^a-z0-9]|$)", options: .regularExpression) != nil
            }
        }
        var parts: [String] = []
        if has("2160p", "4k", "uhd") { parts.append("4K") }
        else if has("1080p", "1080i") { parts.append("1080p") }
        else if has("720p") { parts.append("720p") }
        else if has("480p", "576p", "dvd") { parts.append("SD") }
        if has("dv", "dovi", "dolby ?vision", "dolbyvision") { parts.append("Dolby Vision") }
        else if has("hdr10\\+", "hdr10plus") { parts.append("HDR10+") }
        else if has("hdr", "hdr10") { parts.append("HDR") }
        if has("atmos") { parts.append("Atmos") }
        if has("remux") { parts.append("Remux") }
        parts.append(VideoFormats.ext(fileName).uppercased())
        parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension Array where Element == LibraryItem {
    /// One entry per movie when the library holds several files of it (keeps the first one seen).
    func oneVersionEach() -> [LibraryItem] {
        var seen = Set<String>()
        return filter { seen.insert($0.versionGroupKey).inserted }
    }
}
