import SwiftUI
import SwiftData

/// One search across movies, shows and episodes.
struct SearchView: View {
    @Query private var items: [LibraryItem]
    @Query private var progress: [PlaybackProgress]
    @EnvironmentObject private var playback: PlaybackCoordinator
    @State private var query = ""

    private func matches(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        let watch = WatchIndex(progress)
        let movies = q.isEmpty ? [] : items.filter { $0.kind == .movie && (matches($0.title) || matches($0.genres)) }
            .sorted(by: .title)
        let episodes = q.isEmpty ? [] : items.filter { $0.kind == .episode }
        let shows = ShowGroup.groups(from: episodes.filter { matches($0.showTitle ?? $0.title) || matches($0.genres) })
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let episodeHits = episodes.filter { matches($0.episodeTitle) || matches($0.fileName) }.sortedByEpisode().prefix(30)

        NavigationStack {
            List {
                if !movies.isEmpty {
                    Section("Movies") {
                        ForEach(movies) { item in
                            NavigationLink(value: item) {
                                row(title: item.title, subtitle: item.infoLine, poster: item.posterPath, watched: watch.isWatched(item))
                            }
                        }
                    }
                }
                if !shows.isEmpty {
                    Section("TV Shows") {
                        ForEach(shows) { show in
                            NavigationLink(value: show) {
                                row(title: show.title, subtitle: "\(show.episodeCount) episodes", poster: show.posterPath, watched: false)
                            }
                        }
                    }
                }
                if !episodeHits.isEmpty {
                    Section("Episodes") {
                        ForEach(Array(episodeHits)) { ep in
                            Button { playback.play(ep.playable()) } label: {
                                row(title: ep.showTitle ?? ep.title, subtitle: ep.displayTitle, poster: ep.stillPath ?? ep.posterPath,
                                    watched: watch.isWatched(ep))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .overlay {
                if q.isEmpty {
                    EmptyStateView(symbol: "magnifyingglass", title: "Search your library",
                                   message: "Find movies, shows, episodes and genres.")
                } else if movies.isEmpty && shows.isEmpty && episodeHits.isEmpty {
                    ContentUnavailableView.search(text: q)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, shows, episodes")
            .navigationTitle("Search")
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
        }
    }

    private func row(title: String, subtitle: String, poster: String?, watched: Bool) -> some View {
        HStack(spacing: 12) {
            Artwork(path: poster, size: "w185")
                .frame(width: 46, height: 69)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if watched { WatchedTick() }
        }
    }
}
