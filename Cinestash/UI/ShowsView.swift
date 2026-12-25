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
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "episode" }) private var allEpisodeItems: [LibraryItem]
    @ObservedObject private var profiles = ProfileStore.shared
    private var episodes: [LibraryItem] { allEpisodeItems.allowedForProfile() }
    @Query private var progress: [PlaybackProgress]
    @AppStorage("showsSort") private var sortRaw = GridSort.title.rawValue
    @AppStorage("showsUnwatchedOnly") private var unwatchedOnly = false
    @Namespace private var zoom
    @State private var genre: String?

    private var sort: GridSort { GridSort(rawValue: sortRaw) ?? .title }
    private var genres: [String] { Array(Set(episodes.flatMap(\.genreList))).sorted() }

    private struct Entry: Identifiable {
        let show: ShowGroup
        let unwatched: Int
        let added: Date
        let released: Date
        let rating: Double
        let played: Date
        let size: Int64
        let runtime: Int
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
                         rating: eps.first?.rating ?? -1,
                         played: eps.compactMap { watch.progress($0)?.updatedAt }.max() ?? .distantPast,
                         size: eps.reduce(0) { $0 + $1.size },
                         runtime: eps.reduce(0) { $0 + ($1.runtime ?? 0) })
        }
        .sorted { a, b in
            switch sort {
            case .title: return a.show.title.localizedStandardCompare(b.show.title) == .orderedAscending
            case .dateAdded: return a.added > b.added
            case .releaseDate: return a.released > b.released
            case .rating: return a.rating > b.rating
            case .recentlyPlayed: return a.played > b.played
            case .size: return a.size > b.size
            case .runtime: return a.runtime > b.runtime
            }
        }
    }

    var body: some View {
        let shown = entries
        let firstForLetter = sort == .title ? Dictionary(shown.map { (AlphabetIndex.letter(for: $0.show.title), $0.id) },
                                                         uniquingKeysWith: { a, _ in a }) : [:]
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LibraryStatusBanner(hasItems: !episodes.isEmpty).padding(.top, 8)
                if genre != nil || unwatchedOnly {
                    FilterSummary(genre: $genre, unwatchedOnly: $unwatchedOnly)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(shown) { entry in
                        NavigationLink(value: entry.show) {
                            PosterCard(title: entry.show.title,
                                       subtitle: entry.unwatched > 0 ? "\(entry.unwatched) unwatched" : "\(entry.show.episodeCount) episodes",
                                       posterPath: entry.show.posterPath,
                                       watched: entry.unwatched == 0, badge: entry.unwatched)
                                .zoomSource("s:" + entry.show.id, in: zoom)
                        }
                        .buttonStyle(.plain)
                        .id(entry.id)
                    }
                }
                .padding()
                .padding(.trailing, firstForLetter.count > 1 ? 16 : 0)
            }
            .overlay(alignment: .trailing) {
                if firstForLetter.count > 1 && shown.count > 24 {
                    AlphabetIndex(letters: firstForLetter.keys.sorted { a, b in a == "#" ? false : (b == "#" ? true : a < b) }) { letter in
                        if let id = firstForLetter[letter] { proxy.scrollTo(id, anchor: .top) }
                    }
                    .padding(.trailing, 2)
                }
            }
            }
            .overlay {
                if episodes.isEmpty {
                    EmptyStateView(symbol: "tv", title: String(localized: "No TV shows yet"),
                                   message: String(localized: "Add a folder with episodes (named like Show.S01E01.mkv) to your library."))
                } else if shown.isEmpty {
                    EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: String(localized: "Nothing matches"),
                                   message: String(localized: "Try clearing the filters."))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    GridOptionsMenu(sortRaw: $sortRaw, unwatchedOnly: $unwatchedOnly, genre: $genre, genres: genres)
                }
            }
            .navigationTitle("TV Shows")
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0).zoomDestination("s:" + $0.id, in: zoom) }
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: MovieCollection.self) { CollectionDetailView(collection: $0) }
            .navigationDestination(for: PersonLink.self) { PersonView(personID: $0.id, name: $0.name, profilePath: $0.profilePath) }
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
    @State private var showPosterPicker = false
    @State private var showEditDetails = false
    @State private var playTick = 0
    @ObservedObject private var watchlist = Watchlist.shared
    @ObservedObject private var layout = HomeLayout.shared

    init(show: ShowGroup) {
        self.show = show
        _groupKey = State(initialValue: show.id)
    }

    private var episodes: [LibraryItem] {
        allEpisodes.filter { $0.showGroupKey == groupKey }.sortedByEpisode()
    }
    private var seasons: [Int] { Array(Set(episodes.map { $0.season ?? 0 })).sorted() }
    private var first: LibraryItem? { episodes.first { $0.posterPath != nil } ?? episodes.first }

    /// "Next episode: S03E04 · Fri 12 Jan" when TMDB knows one is coming.
    private var nextAiring: String? {
        guard let next = details?.next_episode_to_air, let date = TMDBClient.date(next.air_date) else { return nil }
        var text = String(localized: "Next episode")
        if let s = next.season_number, let e = next.episode_number { text += String(format: " S%02dE%02d", s, e) }
        let day = Calendar.current.isDateInToday(date) ? "today"
            : Calendar.current.isDateInTomorrow(date) ? "tomorrow"
            : date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        return text + " · " + day
    }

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
                    ScoresRow(imdbID: details?.external_ids?.imdb_id)
                    if let genres = first?.genreList, !genres.isEmpty { GenreChips(genres: genres) }
                    if let upcoming = nextAiring {
                        Label(upcoming, systemImage: "calendar.badge.clock")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    } else if details?.status == "Ended" || details?.status == "Canceled" {
                        Label(details?.status == "Ended" ? "Series ended" : "Series cancelled", systemImage: "flag.checkered")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }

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
                    let trailer = TMDBClient.bestTrailer(details?.videos)
                    if trailer != nil || first?.tmdbID != nil {
                        HStack {
                            if let trailer { TrailerButton(video: trailer) }
                            if let first, let id = first.tmdbID {
                                let on = watchlist.contains(.show, id)
                                Button {
                                    watchlist.toggle(Watchlist.Entry(kind: .show, tmdbID: id, title: first.showTitle ?? show.title,
                                                                     year: first.year, posterPath: first.posterPath,
                                                                     backdropPath: first.backdropPath, overview: details?.overview,
                                                                     addedAt: Date()))
                                } label: {
                                    Label(on ? "On Watchlist" : "Watchlist", systemImage: on ? "bookmark.fill" : "bookmark")
                                }
                                .buttonStyle(.bordered)
                            }
                        }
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
                                let inSeason = eps.filter { ($0.season ?? 0) == s }
                                let watched = inSeason.count - watch.unwatchedCount(inSeason)
                                Button { withAnimation { selectedSeason = s } } label: {
                                    VStack(spacing: 4) {
                                        HStack(spacing: 4) {
                                            Text(s == 0 ? "Specials" : "Season \(s)")
                                            if watched == inSeason.count { Image(systemName: "checkmark.circle.fill").font(.caption) }
                                        }
                                        .font(.subheadline.weight(.semibold))
                                        Text("\(watched)/\(inSeason.count)").font(.caption2.monospacedDigit()).opacity(0.75)
                                    }
                                    .padding(.horizontal, 14).padding(.vertical, 7)
                                    .background(alignment: .bottomLeading) {
                                        GeometryReader { geo in
                                            Rectangle()
                                                .fill(s == season ? Color.black.opacity(0.18) : Color.orange.opacity(0.35))
                                                .frame(width: geo.size.width * CGFloat(watched) / CGFloat(max(1, inSeason.count)))
                                        }
                                    }
                                    .background(s == season ? Color.orange : Color.white.opacity(0.12))
                                    .clipShape(Capsule())
                                    .foregroundStyle(s == season ? .black : .primary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(s == 0 ? "Specials" : "Season \(s)")
                                .accessibilityValue("\(watched) of \(inSeason.count) watched")
                                .accessibilityAddTraits(s == season ? .isSelected : [])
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
            TVToolbarItem()
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Mark Show as Watched", systemImage: "checkmark.circle") { playback.setWatched(eps, true) }
                    Button("Mark Show as Unwatched", systemImage: "eye.slash") { playback.setWatched(eps, false) }
                    Button("Mark Season \(season) as Watched", systemImage: "checkmark.circle") {
                        playback.setWatched(eps.filter { ($0.season ?? 0) == season }, true)
                    }
                    Button("Mark Season \(season) as Unwatched", systemImage: "eye.slash") {
                        playback.setWatched(eps.filter { ($0.season ?? 0) == season }, false)
                    }
                    DownloadMenu(items: eps.filter { ($0.season ?? 0) == season })
                    if let next, let start = eps.firstIndex(where: { $0.key == next.key }) {
                        let upcoming = Array(eps[start...].prefix(3))
                        if upcoming.count > 1 {
                            Button("Download Next \(upcoming.count) Episodes", systemImage: "arrow.down.circle") {
                                Store.shared.requirePro("Downloads") { AppServices.shared.downloads.download(upcoming) }
                            }
                        }
                    }
                    Button(layout.isPinned("s:" + groupKey) ? "Unpin from Home" : "Pin to Home",
                           systemImage: layout.isPinned("s:" + groupKey) ? "pin.slash" : "pin") {
                        layout.togglePin("s:" + groupKey)
                    }
                    Button("Fix Match…", systemImage: "wand.and.stars") { showFixMatch = true }
                    if first?.tmdbID != nil {
                        Button("Choose Poster…", systemImage: "photo.on.rectangle") { showPosterPicker = true }
                        // Unmatched shows are grouped by name, so renaming them would split them up.
                        Button("Edit Details…", systemImage: "pencil") { showEditDetails = true }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showFixMatch) {
            FixMatchView(target: .show(key: groupKey, title: first?.showTitle ?? show.title)) { id in
                groupKey = "tmdb:\(id)"
            }
        }
        .sheet(isPresented: $showPosterPicker) { PosterPickerView(items: eps) }
        .sheet(isPresented: $showEditDetails) { EditDetailsView(items: eps) }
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
        .accessibilityElement(children: .combine)
        .accessibilityValue(watched ? "Watched" : (progress?.isInProgress == true ? "In progress" : ""))
        .accessibilityHint("Plays this episode")
        .contextMenu {
            WatchedMenu(items: [episode], watched: watched)
            DownloadMenu(items: [episode])
            Button("Play from Start", systemImage: "backward.end.fill") { playback.play(episode.playable(), fromStart: true) }
        }
    }
}
