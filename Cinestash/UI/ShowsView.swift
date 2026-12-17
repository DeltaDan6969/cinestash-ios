import SwiftUI
import SwiftData

struct ShowGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let posterPath: String?
    let backdropPath: String?
    let episodeCount: Int

    /// Groups episodes into shows (unsorted).
    static func groups(from episodes: [LibraryItem]) -> [ShowGroup] {
        Dictionary(grouping: episodes, by: \.showGroupKey).map { key, eps in
            let first = eps.first { $0.posterPath != nil } ?? eps[0]
            return ShowGroup(id: key, title: first.showTitle ?? first.title, posterPath: first.posterPath,
                             backdropPath: first.backdropPath, episodeCount: eps.count)
        }
    }
}

struct ShowsView: View {
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "episode" }) private var episodes: [LibraryItem]
    @State private var search = ""

    private var shows: [ShowGroup] {
        ShowGroup.groups(from: episodes)
            .filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LibraryStatusBanner(hasItems: !episodes.isEmpty).padding(.top, 8)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(shows) { show in
                        NavigationLink(value: show) {
                            PosterCard(title: show.title, subtitle: "\(show.episodeCount) episodes", posterPath: show.posterPath)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
            .overlay {
                if episodes.isEmpty {
                    EmptyStateView(symbol: "tv", title: "No TV shows yet",
                                   message: "Add a folder with episodes (named like Show.S01E01.mkv) to your library.")
                }
            }
            .searchable(text: $search)
            .navigationTitle("TV Shows")
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
        }
    }
}

struct ShowDetailView: View {
    let show: ShowGroup
    @EnvironmentObject private var playback: PlaybackCoordinator
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "episode" }) private var allEpisodes: [LibraryItem]
    @Query private var progress: [PlaybackProgress]

    private var episodes: [LibraryItem] {
        allEpisodes.filter { $0.showGroupKey == show.id }
            .sorted { ($0.season ?? 0, $0.episode ?? 0) < ($1.season ?? 0, $1.episode ?? 0) }
    }

    private var seasons: [Int] { Array(Set(episodes.map { $0.season ?? 0 })).sorted() }

    private func fraction(_ item: LibraryItem) -> Double? {
        progress.first { $0.key == item.key }.map(\.fraction)
    }

    var body: some View {
        List {
            Section {
                Artwork(path: show.backdropPath ?? show.posterPath, size: "w780")
                    .frame(height: 200).clipped()
                    .listRowInsets(EdgeInsets())
            }
            ForEach(seasons, id: \.self) { season in
                Section(season == 0 ? "Specials" : "Season \(season)") {
                    ForEach(episodes.filter { ($0.season ?? 0) == season }) { ep in
                        Button { playback.play(ep.playable()) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                Artwork(path: ep.stillPath ?? ep.posterPath, size: "w300", placeholderSymbol: "tv")
                                    .frame(width: 120, height: 68)
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(alignment: .bottom) {
                                        if let f = fraction(ep), f > 0 { ProgressView(value: f).tint(.orange).padding(4) }
                                    }
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(ep.displayTitle).font(.subheadline.weight(.semibold))
                                    if let overview = ep.overview {
                                        Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle(show.title)
    }
}
