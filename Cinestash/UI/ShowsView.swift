import SwiftUI
import SwiftData

struct ShowGroup: Identifiable, Hashable {
    let id: String
    let title: String
    let posterPath: String?
    let backdropPath: String?
    let episodeCount: Int
    var tmdbID: Int? = nil

    /// Groups episodes into shows (unsorted).
    static func groups(from episodes: [LibraryItem]) -> [ShowGroup] {
        Dictionary(grouping: episodes, by: \.showGroupKey).map { key, eps in
            let first = eps.first { $0.posterPath != nil } ?? eps[0]
            return ShowGroup(id: key, title: first.showTitle ?? first.title, posterPath: first.posterPath,
                             backdropPath: first.backdropPath, episodeCount: eps.count, tmdbID: first.tmdbID)
        }
    }
}

struct ShowsView: View {
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "episode" }) private var episodes: [LibraryItem]
    @Query private var progress: [PlaybackProgress]
    @AppStorage("showsSort") private var sortRaw = GridSort.title.rawValue
    @AppStorage("showsUnwatchedOnly") private var unwatchedOnly = false
    @State private var genre: String?

    private var sort: GridSort { GridSort(rawValue: sortRaw) ?? .title }
    private var genres: [String] { Array(Set(episodes.flatMap(\.genreList))).sorted() }

    private struct Entry: Identifiable {
        let show: ShowGroup
        let unwatched: Int
        let added: Date
        let released: Date
        let rating: Double
        var id: String { show.id }
    }

    private var entries: [Entry] {
        let watch = WatchIndex(progress)
        let grouped = Dictionary(grouping: episodes, by: \.showGroupKey)
        return ShowGroup.groups(from: episodes).compactMap { show in
            let eps = grouped[show.id] ?? []
            if let genre, !(eps.first?.genreList.contains(genre) ?? false) { return nil }
            let unwatched = watch.unwatchedCount(eps)
            if unwatchedOnly && unwatched == 0 { return nil }
            return Entry(show: show, unwatched: unwatched,
                         added: eps.map(\.addedAt).max() ?? .distantPast,
                         released: eps.map(\.releaseSortDate).max() ?? .distantPast,
                         rating: eps.first?.rating ?? -1)
        }
        .sorted { a, b in
            switch sort {
            case .title: return a.show.title.localizedStandardCompare(b.show.title) == .orderedAscending
            case .dateAdded: return a.added > b.added
            case .releaseDate: return a.released > b.released
            case .rating: return a.rating > b.rating
            }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LibraryStatusBanner(hasItems: !episodes.isEmpty).padding(.top, 8)
                if genre != nil || unwatchedOnly {
                    FilterSummary(genre: $genre, unwatchedOnly: $unwatchedOnly)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(entries) { entry in
                        NavigationLink(value: entry.show) {
                            PosterCard(title: entry.show.title,
                                       subtitle: entry.unwatched > 0 ? "\(entry.unwatched) unwatched" : "\(entry.show.episodeCount) episodes",
                                       posterPath: entry.show.posterPath,
                                       watched: entry.unwatched == 0, badge: entry.unwatched)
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
                } else if entries.isEmpty {
                    EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: "Nothing matches",
                                   message: "Try clearing the filters.")
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    GridOptionsMenu(sortRaw: $sortRaw, unwatchedOnly: $unwatchedOnly, genre: $genre, genres: genres)
                }
            }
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
    @State private var groupKey: String
    @State private var selectedSeason: Int?
    @State private var details: TMDBClient.ShowDetails?
    @State private var showFixMatch = false
    @State private var playTick = 0

    init(show: ShowGroup) {
        self.show = show
        _groupKey = State(initialValue: show.id)
    }

    private var episodes: [LibraryItem] {
        allEpisodes.filter { $0.showGroupKey == groupKey }.sortedByEpisode()
    }
    private var seasons: [Int] { Array(Set(episodes.map { $0.season ?? 0 })).sorted() }
    private var first: LibraryItem? { episodes.first { $0.posterPath != nil } ?? episodes.first }

    var body: some View {
        let watch = WatchIndex(progress)
        let eps = episodes
        let season = selectedSeason ?? watch.upNext(eps)?.season ?? seasons.first ?? 0
        let next = watch.upNext(eps)

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                DetailHero(backdropPath: first?.backdropPath, posterPath: first?.posterPath)

                VStack(alignment: .leading, spacing: 12) {
                    Text(first?.showTitle ?? show.title).font(.largeTitle.bold())
                    let info = [first?.rating.map { "★ " + Format.rating($0) },
                                "\(seasons.filter { $0 > 0 }.count) seasons",
                                "\(watch.unwatchedCount(eps)) unwatched"].compactMap { $0 }
                    Text(info.joined(separator: " · ")).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    if let genres = first?.genreList, !genres.isEmpty { GenreChips(genres: genres) }

                    if let next {
                        Button {
                            playTick += 1
                            playback.play(next.playable())
                        } label: {
                            VStack(spacing: 2) {
                                Label(watch.inProgress(next) != nil ? "Resume" : "Play", systemImage: "play.fill").font(.headline)
                                Text(next.displayTitle).font(.caption2).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .sensoryFeedback(.impact, trigger: playTick)
                    }

                    if let overview = details?.overview, !overview.isEmpty {
                        Text(overview).font(.body)
                    }
                }
                .padding(.horizontal)

                if seasons.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(seasons, id: \.self) { s in
                                Button { withAnimation { selectedSeason = s } } label: {
                                    Text(s == 0 ? "Specials" : "Season \(s)")
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 14).padding(.vertical, 8)
                                        .background(s == season ? Color.orange : Color.white.opacity(0.12), in: Capsule())
                                        .foregroundStyle(s == season ? .black : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }

                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(eps.filter { ($0.season ?? 0) == season }) { ep in
                        EpisodeRow(episode: ep, progress: watch.progress(ep))
                    }
                }
                .padding(.horizontal)

                CastRow(cast: details?.credits?.cast ?? [])
            }
            .padding(.bottom, 30)
        }
        .ignoresSafeArea(edges: .top)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Mark Show as Watched", systemImage: "checkmark.circle") { playback.setWatched(eps, true) }
                    Button("Mark Show as Unwatched", systemImage: "eye.slash") { playback.setWatched(eps, false) }
                    Button("Mark Season \(season) as Watched", systemImage: "checkmark.circle") {
                        playback.setWatched(eps.filter { ($0.season ?? 0) == season }, true)
                    }
                    DownloadMenu(items: eps.filter { ($0.season ?? 0) == season })
                    Button("Fix Match…", systemImage: "wand.and.stars") { showFixMatch = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showFixMatch) {
            FixMatchView(target: .show(key: groupKey, title: first?.showTitle ?? show.title)) { id in
                groupKey = "tmdb:\(id)"
            }
        }
        .task(id: first?.tmdbID) {
            if let id = first?.tmdbID { details = await DetailsCache.shared.show(id) }
        }
    }
}

struct EpisodeRow: View {
    let episode: LibraryItem
    let progress: PlaybackProgress?
    @EnvironmentObject private var playback: PlaybackCoordinator

    private var watched: Bool { progress?.isWatched == true }

    var body: some View {
        Button { playback.play(episode.playable()) } label: {
            HStack(alignment: .top, spacing: 12) {
                Artwork(path: episode.stillPath ?? episode.backdropPath ?? episode.posterPath, size: "w300", placeholderSymbol: "tv")
                    .frame(width: 140, height: 79)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(alignment: .bottom) {
                        if let p = progress, p.isInProgress, !watched {
                            ProgressView(value: p.fraction).tint(.orange).padding(5)
                        }
                    }
                    .overlay(alignment: .topTrailing) { if watched { WatchedTick().padding(4) } }
                    .overlay {
                        Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.white.opacity(0.85)).shadow(radius: 4)
                    }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(episode.displayTitle).font(.subheadline.weight(.semibold)).lineLimit(2)
                        DownloadBadge(key: episode.key).font(.caption)
                    }
                    HStack(spacing: 6) {
                        if let date = episode.releaseDate { Text(date.formatted(date: .abbreviated, time: .omitted)) }
                        if let p = progress, p.isInProgress, !watched, p.duration > 0 { Text(Format.remaining(seconds: p.remaining)) }
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                    if let overview = episode.overview {
                        Text(overview).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            WatchedMenu(items: [episode], watched: watched)
            DownloadMenu(items: [episode])
            Button("Play from Start", systemImage: "backward.end.fill") { playback.play(episode.playable(), fromStart: true) }
        }
    }
}
