import SwiftUI
import SwiftData

struct HomeView: View {
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @Query(sort: \PlaybackProgress.updatedAt, order: .reverse) private var progress: [PlaybackProgress]
    @Query(sort: \LibraryItem.addedAt, order: .reverse) private var allItems: [LibraryItem]
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var showProfiles = false
    @State private var showEditHome = false
    @State private var showStats = false
    @Query(filter: #Predicate<DownloadRecord> { $0.stateRaw == "done" }) private var savedDownloads: [DownloadRecord]
    @Query private var downloadRecords: [DownloadRecord]
    @ObservedObject private var layout = HomeLayout.shared
    @ObservedObject private var savedFilters = SavedFilters.shared
    private var items: [LibraryItem] { allItems.allowedForProfile() }
    @Query private var accounts: [SourceAccount]
    @AppStorage(SettingsKeys.homeSort) private var sortRaw = LibrarySort.dateAdded.rawValue

    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .dateAdded }

    @State private var showSettings = false
    @State private var watchlistEntry: Watchlist.Entry?
    @ObservedObject private var watchlist = Watchlist.shared
    @Environment(\.horizontalSizeClass) private var sizeClass

    /// One card per movie, even when there are several copies of it (4K and HD, or the same
    /// file in two folders): the most recently played one.
    private var continueWatching: [PlaybackProgress] {
        let byKey = Dictionary(allItems.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<String>()
        return Array(progress.filter { p in
            guard p.isInProgress && !p.isWatched else { return false }
            return seen.insert(byKey[p.key]?.versionGroupKey ?? p.key).inserted
        }.prefix(20))
    }

    /// Next episode of each show the user has been watching (finished the last one).
    private var upNext: [LibraryItem] {
        let watch = WatchIndex(progress)
        let episodes = items.filter { $0.kind == .episode }
        let grouped = Dictionary(grouping: episodes, by: \.showGroupKey)
        var lastActivity: [String: Date] = [:]
        for ep in episodes {
            if let p = watch.progress(ep), p.position > 0 || p.isWatched {
                lastActivity[ep.showGroupKey] = max(lastActivity[ep.showGroupKey] ?? .distantPast, p.updatedAt)
            }
        }
        return lastActivity.sorted { $0.value > $1.value }.compactMap { entry -> LibraryItem? in
            let key = entry.key
            guard let next = watch.upNext(grouped[key] ?? []), watch.inProgress(next) == nil else { return nil }
            return next
        }
        .prefix(20).map { $0 }
    }

    /// Big banner: things in progress first, then the newest additions with artwork.
    private var featured: [LibraryItem] {
        let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [LibraryItem] = []
        var seen = Set<String>()
        func add(_ item: LibraryItem) {
            guard item.backdropPath != nil, seen.insert(item.kind == .movie ? item.versionGroupKey : item.showGroupKey).inserted else { return }
            result.append(item)
        }
        for p in continueWatching { if let item = byKey[p.key] { add(item) } }
        for item in upNext { add(item) }
        for item in items.prefix(60) { add(item) }
        return Array(result.prefix(6))
    }

    /// Why each banner item is featured, shown as a small label above its title.
    private var featuredReasons: [String: String] {
        let resuming = Set(continueWatching.map(\.key))
        let next = Set(upNext.map(\.key))
        var reasons: [String: String] = [:]
        for item in featured {
            reasons[item.key] = resuming.contains(item.key) ? String(localized: "Continue Watching")
                : next.contains(item.key) ? String(localized: "Up Next") : String(localized: "New in Your Library")
        }
        return reasons
    }

    /// The best-rated movies in the library (needs TMDB ratings).
    private var topRated: [LibraryItem] {
        let rated = items.filter { $0.kind == .movie && ($0.rating ?? 0) >= 7 }.oneVersionEach()
            .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
        return rated.count >= 4 ? Array(rated.prefix(20)) : []
    }

    private var byKey: [String: LibraryItem] {
        Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private var showsStatus: Bool {
        scanner.isScanning || scanner.notice != nil || (!items.isEmpty && AppConfig.tmdbKey == nil)
    }

    /// Movies and shows watched lately, newest first, one entry per movie or show.
    private var recentlyWatched: [WatchedEntry] {
        let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let inProgress = Set(continueWatching.map { byKey[$0.key]?.versionGroupKey ?? $0.key })
        var seen = Set<String>()
        var result: [WatchedEntry] = []
        for p in progress where p.position > 0 && !inProgress.contains(byKey[p.key]?.versionGroupKey ?? p.key) {
            let entry: WatchedEntry
            if let item = byKey[p.key] {
                if item.kind == .movie {
                    entry = WatchedEntry(id: "movie:" + item.versionGroupKey, progress: p, destination: .movie(item))
                } else {
                    let episodes = items.filter { $0.showGroupKey == item.showGroupKey }
                    guard let show = ShowGroup.groups(from: episodes).first else { continue }
                    entry = WatchedEntry(id: "show:" + show.id, progress: p, destination: .show(show))
                }
            } else {
                entry = WatchedEntry(id: "file:" + p.key, progress: p, destination: .file)
            }
            if seen.insert(entry.id).inserted { result.append(entry) }
            if result.count >= 20 { break }
        }
        return result
    }

    // MARK: Smarter rows

    /// Unwatched movies, one version each.
    private var unwatchedMovies: [LibraryItem] {
        let watch = WatchIndex(progress)
        return items.filter { $0.kind == .movie && !watch.isWatched($0) && watch.inProgress($0) == nil }.oneVersionEach()
    }

    /// "Because You Watched …": unwatched movies sharing the most genres with the last movie finished.
    private var becauseYouWatched: (title: String, items: [LibraryItem])? {
        let watch = WatchIndex(progress)
        let lookup = byKey
        guard let seed = progress.lazy.compactMap({ p -> LibraryItem? in
            guard let item = lookup[p.key], item.kind == .movie, !item.genreList.isEmpty,
                  p.isWatched || p.fraction > 0.5 else { return nil }
            return item
        }).first else { return nil }
        let genres = Set(seed.genreList)
        let scored = unwatchedMovies.compactMap { item -> (LibraryItem, Int)? in
            guard item.versionGroupKey != seed.versionGroupKey, !watch.isWatched(item) else { return nil }
            let shared = genres.intersection(item.genreList).count
            // Same collection counts extra: the next film in a series is the obvious pick.
            let bonus = item.collectionID != nil && item.collectionID == seed.collectionID ? 3 : 0
            return shared + bonus > 0 ? (item, shared + bonus) : nil
        }
        let picks = scored.sorted { a, b in a.1 != b.1 ? a.1 > b.1 : (a.0.rating ?? 0) > (b.0.rating ?? 0) }.prefix(20).map(\.0)
        return picks.count >= 3 ? (seed.title, Array(picks)) : nil
    }

    /// Unwatched films in 4K, HDR or Dolby Vision (from their file names).
    private var unwatchedPremium: [LibraryItem] {
        let list = unwatchedMovies.filter { Self.isPremium($0.fileName) }.sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
        return list.count >= 3 ? Array(list.prefix(20)) : []
    }

    static func isPremium(_ name: String) -> Bool {
        let lower = name.lowercased()
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let set = Set(tokens)
        return set.contains("2160p") || set.contains("4k") || set.contains("uhd") || set.contains("dv")
            || set.contains("dovi") || set.contains("hdr") || set.contains("hdr10") || lower.contains("dolby.vision")
            || lower.contains("dolby vision")
    }

    /// Unwatched films under 1 h 40, best rated first.
    private var shortOnTime: [LibraryItem] {
        let list = unwatchedMovies.filter { ($0.runtime ?? 0) > 0 && ($0.runtime ?? 0) <= 100 }
            .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
        return list.count >= 3 ? Array(list.prefix(20)) : []
    }

    /// The library movie or show for a watchlist entry, when you have it.
    private func owned(_ entry: Watchlist.Entry) -> LibraryItem? {
        switch entry.kind {
        case .movie: return items.first { $0.kind == .movie && $0.tmdbID == entry.tmdbID }
        case .show: return items.first { $0.kind == .episode && $0.tmdbID == entry.tmdbID }
        }
    }

    @ViewBuilder
    private func watchlistCard(_ entry: Watchlist.Entry) -> some View {
        if let item = owned(entry) {
            if item.kind == .movie {
                NavigationLink(value: item) {
                    PosterCard(title: entry.title, subtitle: String(localized: "In your library"), posterPath: item.posterPath ?? entry.posterPath)
                        .frame(width: posterWidth)
                }
            } else if let show = ShowGroup.groups(from: items.filter { $0.showGroupKey == item.showGroupKey }).first {
                NavigationLink(value: show) {
                    PosterCard(title: entry.title, subtitle: String(localized: "In your library"), posterPath: show.posterPath ?? entry.posterPath)
                        .frame(width: posterWidth)
                }
            }
        } else {
            Button { watchlistEntry = entry } label: {
                PosterCard(title: entry.title, subtitle: entry.year.map(String.init), posterPath: entry.posterPath)
                    .frame(width: posterWidth)
            }
            .contextMenu {
                Button("Remove from Watchlist", systemImage: "bookmark.slash") { watchlist.remove(entry.kind, entry.tmdbID) }
            }
        }
    }

    private var newMovies: [LibraryItem] {
        let movies = items.filter { $0.kind == .movie }.oneVersionEach()
        let sorted = sort == .dateAdded ? movies
            : movies.sorted { $0.releaseSortDate > $1.releaseSortDate }
        return Array(sorted.prefix(20))
    }

    private var newShows: [ShowGroup] {
        let episodes = items.filter { $0.kind == .episode }
        var latest: [String: Date] = [:]
        for ep in episodes {
            let date = sort == .dateAdded ? ep.addedAt : ep.releaseSortDate
            latest[ep.showGroupKey] = max(latest[ep.showGroupKey] ?? .distantPast, date)
        }
        let shows = ShowGroup.groups(from: episodes)
            .sorted { (latest[$0.id] ?? .distantPast) > (latest[$1.id] ?? .distantPast) }
        return Array(shows.prefix(20))
    }

    var body: some View {
        let hasHero = !featured.isEmpty
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: isRegular ? 26 : 30) {
                    if hasHero {
                        HeroBanner(items: featured, reasons: featuredReasons, progress: WatchIndex(progress))
                    }
                    if showsStatus {
                        LibraryStatusBanner(hasItems: !items.isEmpty)
                    }
                    if items.isEmpty && scanner.isScanning {
                        // First scan: placeholder shelves instead of a blank page.
                        ForEach(0..<3, id: \.self) { _ in SkeletonShelf(width: posterWidth) }
                    }
                    ForEach(layout.visibleRowIDs, id: \.self) { id in
                        homeRow(id)
                    }
                }
                .padding(.top, hasHero ? 0 : 8)
                .padding(.bottom, 32)
                .buttonStyle(.plain)
            }
            .ignoresSafeArea(edges: hasHero ? .top : [])
            .scrollIndicators(.hidden)
            .overlay {
                if accounts.isEmpty {
                    EmptyStateView(symbol: "externaldrive.badge.plus", title: String(localized: "Add your first source"),
                                   message: String(localized: "Go to Sources and connect iCloud Drive, Google Drive, Dropbox, OneDrive, MEGA or a WebDAV server."))
                } else if items.isEmpty && progress.isEmpty && !scanner.isScanning {
                    EmptyStateView(symbol: "rectangle.stack.badge.plus", title: String(localized: "Your library is empty"),
                                   message: String(localized: "Open a source, browse to your movies or TV folder and choose “Add to Library”."))
                }
            }
            .navigationTitle("Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(hasHero ? .hidden : .automatic, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 6) {
                        Image("Logo").resizable().scaledToFit().frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        Text("Cinestash").font(.headline)
                    }
                    .shadow(color: .black.opacity(hasHero ? 0.6 : 0), radius: 6)
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarLeading) {
                    if !profiles.current.isKids {
                        Button { showSettings = true } label: { Image(systemName: "gearshape") }
                            .accessibilityLabel("Settings")
                    }
                }
                if profiles.profiles.count > 1 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showProfiles = true } label: { ProfileAvatar(profile: profiles.current, size: 28) }
                            .accessibilityLabel("Profile: \(profiles.current.name)")
                    }
                }
                TVToolbarItem()
                if !downloadRecords.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { OpenRequest.shared.showDownloads = true } label: {
                            Image(systemName: downloadRecords.contains { $0.state == .downloading || $0.state == .queued }
                                  ? "arrow.down.circle.dotted" : "arrow.down.circle")
                        }
                        .accessibilityLabel("Downloads")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort New Movies & Shows By", selection: $sortRaw) {
                            ForEach(LibrarySort.allCases) { option in
                                Text(option.title).tag(option.rawValue)
                            }
                        }
                        if !profiles.current.isKids {
                            Button("Edit Home…", systemImage: "rectangle.grid.1x2") { showEditHome = true }
                        }
                        Button("Your Stats", systemImage: "chart.bar.xaxis") { showStats = true }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                }
            }
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: MovieCollection.self) { CollectionDetailView(collection: $0) }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
            .navigationDestination(for: PersonLink.self) { PersonView(personID: $0.id, name: $0.name, profilePath: $0.profilePath) }
            .refreshable { scanner.scanAll() }
            .sheet(isPresented: $showSettings) { SettingsView(isSheet: true) }
            .sheet(isPresented: $showProfiles) { ProfilePicker() }
            .sheet(isPresented: $showEditHome) { EditHomeView() }
            .navigationDestination(isPresented: $showStats) { StatsView() }
            .sheet(item: $watchlistEntry) { entry in NavigationStack { TMDBTitleView(entry: entry) } }
        }
    }

    /// One Home row by its id (the order and which ones show are set in Edit Home).
    @ViewBuilder
    private func homeRow(_ id: String) -> some View {
        switch id {
        case "favourites":
            if !favourites.isEmpty {
                shelf(String(localized: "Favourites")) {
                    ForEach(favourites, id: \.id) { favourite in favouriteCard(favourite) }
                }
            }
        case "continue":
            if !continueWatching.isEmpty {
                let lookup = byKey
                shelf(String(localized: "Continue Watching")) {
                    ForEach(continueWatching) { p in
                        Button { play(p) } label: {
                            ContinueCard(progress: p, item: lookup[p.key])
                        }
                        .contextMenu {
                            Button("Remove from Continue Watching", systemImage: "xmark") { p.position = 0 }
                        }
                    }
                }
            }
        case "upNext":
            if !upNext.isEmpty {
                shelf(String(localized: "Up Next")) {
                    ForEach(upNext) { ep in
                        Button { playback.play(ep.playable()) } label: {
                            EpisodeCard(episode: ep)
                        }
                        .contextMenu { WatchedMenu(items: [ep], watched: false) }
                    }
                }
            }
        case "recent":
            if !recentlyWatched.isEmpty {
                shelf(String(localized: "Recently Watched")) {
                    ForEach(recentlyWatched) { entry in
                        watchedCard(entry)
                    }
                }
            }
        case "watchlist":
            if !watchlist.entries.isEmpty {
                shelf(String(localized: "Watchlist")) {
                    ForEach(watchlist.entries) { entry in watchlistCard(entry) }
                }
            }
        case "because":
            if let because = becauseYouWatched {
                shelf(String(localized: "Because You Watched \(because.title)")) {
                    ForEach(because.items) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "newMovies":
            if !newMovies.isEmpty {
                shelf(sort == .dateAdded ? String(localized: "Recently Added Movies") : String(localized: "Latest Movie Releases")) {
                    ForEach(newMovies) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "newShows":
            if !newShows.isEmpty {
                shelf(sort == .dateAdded ? String(localized: "Recently Added TV Shows") : String(localized: "Latest TV Episodes")) {
                    ForEach(newShows) { show in
                        NavigationLink(value: show) {
                            PosterCard(title: show.title, subtitle: "\(show.episodeCount) episodes", posterPath: show.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "premium":
            if !unwatchedPremium.isEmpty {
                shelf(String(localized: "Unwatched in 4K & HDR")) {
                    ForEach(unwatchedPremium) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "short":
            if !shortOnTime.isEmpty {
                shelf(String(localized: "Short on Time")) {
                    ForEach(shortOnTime) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: item.runtime.map { Format.runtime(minutes: $0) },
                                       posterPath: item.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "topRated":
            if !topRated.isEmpty {
                shelf(String(localized: "Top Rated in Your Library")) {
                    ForEach(topRated) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title,
                                       subtitle: item.rating.map { "★ " + Format.rating($0) },
                                       posterPath: item.posterPath)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        case "downloaded":
            if !downloaded.isEmpty {
                shelf(String(localized: "Downloaded")) {
                    ForEach(downloaded) { item in
                        Button { playback.play(item.playable()) } label: {
                            PosterCard(title: item.kind == .episode ? (item.showTitle ?? item.title) : item.title,
                                       subtitle: item.kind == .episode ? item.displayTitle : movieSubtitle(item),
                                       posterPath: item.posterPath, offline: true)
                                .frame(width: posterWidth)
                        }
                    }
                }
            }
        default:
            if id.hasPrefix("filter:"), let filter = savedFilters.rows.first(where: { "filter:" + $0.id.uuidString == id }) {
                let list = filteredRow(filter)
                if !list.isEmpty {
                    shelf(filter.name) {
                        ForEach(list) { item in
                            NavigationLink(value: item) {
                                PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                                    .frame(width: posterWidth)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Saved on the device and not watched yet: what plays on a plane.
    private var downloaded: [LibraryItem] {
        let keys = Set(savedDownloads.map(\.key))
        guard !keys.isEmpty else { return [] }
        let watch = WatchIndex(progress)
        return items.filter { keys.contains($0.key) && !watch.isWatched($0) }.sorted { a, b in
            a.kind == b.kind ? (a.showTitle ?? a.title, a.season ?? 0, a.episode ?? 0) < (b.showTitle ?? b.title, b.season ?? 0, b.episode ?? 0)
                : a.kind == .movie
        }
    }

    /// Films for a saved filter row, newest first.
    private func filteredRow(_ filter: SmartFilter) -> [LibraryItem] {
        let watch = WatchIndex(progress)
        return Array(items.filter { $0.kind == .movie }.oneVersionEach()
            .filter { filter.matches($0, watched: watch.isWatched($0)) }
            .sorted { $0.addedAt > $1.addedAt }
            .prefix(20))
    }

    private enum Favourite {
        case movie(LibraryItem)
        case show(ShowGroup)
        var id: String {
            switch self {
            case .movie(let item): "m:" + item.versionGroupKey
            case .show(let show): "s:" + show.id
            }
        }
    }

    /// Films and shows pinned to Home, in the order they were pinned.
    private var favourites: [Favourite] {
        let pins = layout.pinned
        guard !pins.isEmpty else { return [] }
        let movies = Dictionary(items.filter { $0.kind == .movie }.oneVersionEach().map { ("m:" + $0.versionGroupKey, $0) },
                                uniquingKeysWith: { a, _ in a })
        let shows = Dictionary(ShowGroup.groups(from: items.filter { $0.kind == .episode }).map { ("s:" + $0.id, $0) },
                               uniquingKeysWith: { a, _ in a })
        return pins.compactMap { pin in
            if let movie = movies[pin] { return .movie(movie) }
            if let show = shows[pin] { return .show(show) }
            return nil
        }
    }

    @ViewBuilder
    private func favouriteCard(_ favourite: Favourite) -> some View {
        switch favourite {
        case .movie(let item):
            NavigationLink(value: item) {
                PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                    .frame(width: posterWidth)
            }
            .contextMenu { Button("Unpin from Home", systemImage: "pin.slash") { layout.togglePin(favourite.id) } }
        case .show(let show):
            NavigationLink(value: show) {
                PosterCard(title: show.title, subtitle: "\(show.episodeCount) episodes", posterPath: show.posterPath)
                    .frame(width: posterWidth)
            }
            .contextMenu { Button("Unpin from Home", systemImage: "pin.slash") { layout.togglePin(favourite.id) } }
        }
    }

    static let posterWidth: CGFloat = 124
    private var isRegular: Bool { sizeClass == .regular }
    /// Slightly bigger posters on iPad; the wider screen still fits many more per row.
    private var posterWidth: CGFloat { isRegular ? 138 : Self.posterWidth }
    private var edge: CGFloat { isRegular ? 32 : 20 }

    @ViewBuilder
    private func watchedCard(_ entry: WatchedEntry) -> some View {
        let p = entry.progress
        switch entry.destination {
        case .movie(let item):
            NavigationLink(value: item) {
                PosterCard(title: item.title, subtitle: watchedSubtitle(p), posterPath: item.posterPath ?? p.artworkPath)
                    .frame(width: posterWidth)
            }
        case .show(let show):
            NavigationLink(value: show) {
                PosterCard(title: show.title, subtitle: p.subtitle ?? watchedSubtitle(p), posterPath: show.posterPath ?? p.artworkPath)
                    .frame(width: posterWidth)
            }
        case .file:
            Button { play(p) } label: {
                PosterCard(title: p.title, subtitle: watchedSubtitle(p), posterPath: p.artworkPath)
                    .frame(width: posterWidth)
            }
        }
    }

    private func play(_ p: PlaybackProgress) {
        playback.play(PlayableItem(sourceID: p.sourceID,
                                   file: RemoteItem(id: p.fileID, name: p.fileName, isFolder: false, size: nil, modified: nil),
                                   title: p.title, subtitle: p.subtitle, artworkPath: p.artworkPath))
    }

    private func movieSubtitle(_ item: LibraryItem) -> String? {
        if sort == .releaseDate, let date = item.releaseDate {
            return date.formatted(.dateTime.month(.abbreviated).year())
        }
        return item.year.map(String.init)
    }

    private func watchedSubtitle(_ p: PlaybackProgress) -> String {
        p.updatedAt.formatted(.relative(presentation: .named))
    }

    private func shelf<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title3.weight(.bold))
                .padding(.horizontal, edge)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: isRegular ? 18 : 14) { content() }
                    .padding(.horizontal, edge)
                    .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
        }
    }
}

/// One card in the Recently Watched shelf.
private struct WatchedEntry: Identifiable {
    enum Destination {
        case movie(LibraryItem)
        case show(ShowGroup)
        case file
    }
    let id: String
    let progress: PlaybackProgress
    let destination: Destination
}

/// Landscape card for an episode (Up Next).
struct EpisodeCard: View {
    let episode: LibraryItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: episode.stillPath ?? episode.backdropPath ?? episode.posterPath, size: "w500", placeholderSymbol: "tv")
                .frame(width: LandscapeCard.width, height: LandscapeCard.height)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .bottomLeading) {
                    Label("Play", systemImage: "play.fill")
                        .labelStyle(.iconOnly)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .padding(10)
                }
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.08)))
            Text(episode.showTitle ?? episode.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            Text(episode.displayTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: LandscapeCard.width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(episode.showTitle ?? episode.title), \(episode.displayTitle)")
        .accessibilityHint("Plays this episode")
    }
}

enum LandscapeCard {
    static let width: CGFloat = 250
    static let height: CGFloat = 141
}

/// Landscape card with a progress bar and time left (Continue Watching).
struct ContinueCard: View {
    let progress: PlaybackProgress
    let item: LibraryItem?

    private var title: String {
        guard let item else { return progress.title }
        return item.kind == .episode ? (item.showTitle ?? item.title) : item.title
    }

    private var detail: String {
        var parts: [String] = []
        if let item, item.kind == .episode, let s = item.season, let e = item.episode {
            parts.append(String(format: "S%d E%d", s, e))
        } else if let subtitle = progress.subtitle, item == nil {
            parts.append(subtitle)
        }
        if progress.duration > 0 { parts.append(Format.remaining(seconds: progress.remaining)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: item?.stillPath ?? item?.backdropPath ?? progress.artworkPath, size: "w500")
                .frame(width: LandscapeCard.width, height: LandscapeCard.height)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .center, endPoint: .bottom))
                .overlay(alignment: .bottom) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.25))
                            Capsule().fill(Color.orange).frame(width: max(6, geo.size.width * progress.fraction))
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                }
                .overlay(alignment: .center) {
                    Image(systemName: "play.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.08)))
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            if !detail.isEmpty {
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).monospacedDigit()
            }
        }
        .frame(width: LandscapeCard.width)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Resumes playback")
    }
}

/// Swipeable full-bleed banner at the top of Home.
struct HeroBanner: View {
    let items: [LibraryItem]
    let reasons: [String: String]
    let progress: WatchIndex
    @EnvironmentObject private var playback: PlaybackCoordinator
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var page = 0
    @State private var tick = 0
    @State private var drifting = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 580
    /// iPad: a shorter banner, so the shelves below start on the first screen.
    static let regularHeight: CGFloat = 420
    private var isRegular: Bool { sizeClass == .regular }

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $page) {
                ForEach(Array(items.enumerated()), id: \.element.key) { index, item in
                    slide(item).tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            if items.count > 1 {
                HStack(spacing: 6) {
                    ForEach(items.indices, id: \.self) { index in
                        Capsule()
                            .fill(index == page ? Color.orange : Color.white.opacity(0.35))
                            .frame(width: index == page ? 18 : 6, height: 6)
                    }
                }
                .animation(.spring(duration: 0.3), value: page)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            }
        }
        .frame(height: isRegular ? Self.regularHeight : Self.height)
        .sensoryFeedback(.impact, trigger: tick)
        .onChange(of: page) { _, _ in
            drifting = false
            withAnimation(.easeInOut(duration: 9)) { drifting = true }
        }
        .onAppear { drifting = true }
        .task(id: "\(items.count):\(page)") {
            // Auto-advance every 8 seconds; swiping by hand restarts the wait.
            guard items.count > 1 else { return }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.6)) { page = (page + 1) % items.count }
        }
    }

    @ViewBuilder
    private func slide(_ item: LibraryItem) -> some View {
        let resume = progress.inProgress(item)
        ZStack(alignment: .bottomLeading) {
            Artwork(path: item.backdropPath, size: "w1280")
                // A slow drift on the picture of the slide that's showing.
                .scaleEffect(drifting && items.indices.contains(page) && items[page].key == item.key && !reduceMotion ? 1.08 : 1)
                .animation(.easeInOut(duration: 9), value: drifting)
                // Parallax: the picture moves slower than the page, and stretches when pulled down.
                .visualEffect { content, proxy in
                    let y = proxy.frame(in: .global).minY
                    return content
                        .scaleEffect(y > 0 ? 1 + y / 500 : 1, anchor: .bottom)
                        .offset(y: y < 0 ? -y * 0.4 : 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay {
                    // Dark at the top for the toolbar, fading into the page at the bottom.
                    LinearGradient(stops: [
                        .init(color: .black.opacity(0.55), location: 0),
                        .init(color: .clear, location: 0.22),
                        .init(color: .clear, location: 0.45),
                        .init(color: .black.opacity(0.75), location: 0.75),
                        .init(color: .black, location: 1),
                    ], startPoint: .top, endPoint: .bottom)
                }
            VStack(alignment: .leading, spacing: 10) {
                if let reason = reasons[item.key] {
                    Text(reason.uppercased())
                        .font(.caption.weight(.heavy)).tracking(1.2)
                        .foregroundStyle(.orange)
                }
                TitleLogo(item: item, isRegular: isRegular)
                Text(item.kind == .episode ? item.displayTitle : metaLine(item))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                if let resume, resume.duration > 0 {
                    HStack(spacing: 10) {
                        ProgressView(value: resume.fraction).tint(.orange).frame(maxWidth: 160)
                        Text(Format.remaining(seconds: resume.remaining))
                            .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.85)).monospacedDigit()
                    }
                }
                HStack(spacing: 12) {
                    Button {
                        tick += 1
                        playback.play(item.playable())
                    } label: {
                        Label(resume == nil ? "Play" : "Resume", systemImage: "play.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, isRegular ? 11 : 14)
                            .foregroundStyle(.black)
                            .background(Color.orange, in: Capsule())
                    }
                    secondaryButton(item)
                }
                .frame(maxWidth: isRegular ? 400 : .infinity)
                .padding(.top, 6)
            }
            .frame(maxWidth: isRegular ? 560 : .infinity, alignment: .leading)
            .foregroundStyle(.white)
            .padding(.horizontal, isRegular ? 32 : 20)
            .padding(.bottom, items.count > 1 ? 30 : 16)
        }
    }

    @ViewBuilder
    private func secondaryButton(_ item: LibraryItem) -> some View {
        let label: (String, String) = item.kind == .movie ? (String(localized: "Details"), "info.circle") : (String(localized: "Episodes"), "list.bullet")
        let content = Label(label.0, systemImage: label.1)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, isRegular ? 11 : 14)
            .foregroundStyle(.white)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.15)))
        if item.kind == .movie {
            NavigationLink(value: item) { content }
        } else if let show = ShowGroup.groups(from: [item]).first {
            NavigationLink(value: show) { content }
        }
    }

    /// "2026 · 1h 46m · ★ 7.2 · Thriller"
    private func metaLine(_ item: LibraryItem) -> String {
        var parts = [item.infoLine]
        if let genre = item.genreList.first { parts.append(genre) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}


/// The film's title artwork when TMDB has one, else its name in big type.
private struct TitleLogo: View {
    let item: LibraryItem
    let isRegular: Bool
    @State private var path: String?

    private var title: String { item.kind == .episode ? (item.showTitle ?? item.title) : item.title }
    private var cacheID: String? { item.tmdbID.map { (item.kind == .movie ? "m:" : "s:") + String($0) } }

    var body: some View {
        Group {
            if let path, let url = TMDBClient.imageURL(path, size: "w500") {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFit()
                            .shadow(color: .black.opacity(0.6), radius: 10, y: 2)
                    } else {
                        text
                    }
                }
                .frame(maxWidth: isRegular ? 380 : 280, maxHeight: isRegular ? 120 : 100, alignment: .leading)
            } else {
                text
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
        .task(id: item.tmdbID) {
            if let cacheID, let hit = TitleLogos.cached(cacheID) {
                path = hit.isEmpty ? nil : hit
                return
            }
            guard let id = item.tmdbID else { return }
            path = await TitleLogos.path(movie: item.kind == .movie, tmdbID: id)
        }
    }

    private var text: some View {
        Text(title)
            .font(.system(size: isRegular ? 40 : 36, weight: .heavy))
            .lineLimit(2).minimumScaleFactor(0.7)
            .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
    }
}
