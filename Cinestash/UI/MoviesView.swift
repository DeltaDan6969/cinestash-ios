import SwiftUI
import SwiftData

/// A movie collection (e.g. "The Dark Knight Collection") built from TMDB data.
struct MovieCollection: Identifiable, Hashable {
    let id: Int
    let name: String
    let posterPath: String?
    let backdropPath: String?
}

struct MoviesView: View {
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }, sort: \LibraryItem.title)
    private var allMovieItems: [LibraryItem]
    @ObservedObject private var profiles = ProfileStore.shared
    private var movies: [LibraryItem] { allMovieItems.allowedForProfile() }
    @Query private var progress: [PlaybackProgress]
    @Query(filter: #Predicate<DownloadRecord> { $0.stateRaw == "done" }) private var saved: [DownloadRecord]
    @AppStorage("moviesSort") private var sortRaw = GridSort.title.rawValue
    @AppStorage("moviesUnwatchedOnly") private var unwatchedOnly = false
    @AppStorage("moviesGroupCollections") private var groupCollections = true
    @State private var genre: String?
    /// 4K, HDR, decade, rating, length, recently added (More Filters…).
    @State private var smart = SmartFilter()
    @State private var showFilters = false
    @Namespace private var zoom

    private var sort: GridSort { GridSort(rawValue: sortRaw) ?? .title }
    private var watch: WatchIndex { WatchIndex(progress) }
    private var offlineKeys: Set<String> { Set(saved.map(\.key)) }
    private var genres: [String] { Array(Set(movies.flatMap(\.genreList))).sorted() }

    private var filtered: [LibraryItem] {
        let w = watch
        let extras = smart
        return movies.oneVersionEach().filter { item in
            (!unwatchedOnly || !w.isWatched(item)) && (genre == nil || item.genreList.contains(genre!))
                && extras.matches(item, watched: false)
        }
        .sorted(by: sort, watch: w)
    }

    /// Collections with at least two of the user's movies.
    private var collections: [MovieCollection] {
        let grouped = Dictionary(grouping: movies.oneVersionEach().filter { $0.collectionID != nil }, by: { $0.collectionID! })
        return grouped.compactMap { id, items in
            guard items.count >= 2, let first = items.first else { return nil }
            return MovieCollection(id: id, name: first.collectionName ?? String(localized: "Collection"),
                                   posterPath: first.collectionPosterPath ?? first.posterPath,
                                   backdropPath: first.collectionBackdropPath)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The sheet edits genre and unwatched along with the rest.
    private var smartBinding: Binding<SmartFilter> {
        Binding(get: {
            var filter = smart
            filter.genre = genre
            filter.unwatchedOnly = unwatchedOnly
            return filter
        }, set: { filter in
            genre = filter.genre
            unwatchedOnly = filter.unwatchedOnly
            var extras = filter
            extras.genre = nil
            extras.unwatchedOnly = false
            smart = extras
        })
    }

    var body: some View {
        let shown = filtered
        let firstForLetter = sort == .title ? Dictionary(shown.map { (AlphabetIndex.letter(for: $0.title), $0.key) },
                                                         uniquingKeysWith: { a, _ in a }) : [:]
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LibraryStatusBanner(hasItems: !movies.isEmpty).padding(.top, 8)
                if groupCollections && !collections.isEmpty && genre == nil && !unwatchedOnly && !smart.hasExtras {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Collections").font(.title3.bold()).padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(collections) { collection in
                                    NavigationLink(value: collection) {
                                        PosterCard(title: collection.name,
                                                   subtitle: "\(movies.oneVersionEach().filter { $0.collectionID == collection.id }.count) movies",
                                                   posterPath: collection.posterPath)
                                            .frame(width: 110)
                                            .zoomSource("c:\(collection.id)", in: zoom)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                    .padding(.top, 8)
                }
                if genre != nil || unwatchedOnly || smart.hasExtras {
                    FilterSummary(genre: $genre, unwatchedOnly: $unwatchedOnly, extras: smart.labels) { smart = SmartFilter() }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(shown) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: subtitle(item), posterPath: item.posterPath,
                                       progress: watch.inProgress(item)?.fraction, watched: watch.isWatched(item),
                                       offline: offlineKeys.contains(item.key))
                                .zoomSource("m:" + item.key, in: zoom)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { WatchedMenu(items: [item], watched: watch.isWatched(item)) }
                        .id(item.key)
                    }
                }
                .padding()
                .padding(.trailing, firstForLetter.count > 1 ? 16 : 0)
            }
            .overlay(alignment: .trailing) {
                if firstForLetter.count > 1 && shown.count > 24 {
                    AlphabetIndex(letters: firstForLetter.keys.sorted { a, b in a == "#" ? false : (b == "#" ? true : a < b) }) { letter in
                        if let key = firstForLetter[letter] { proxy.scrollTo(key, anchor: .top) }
                    }
                    .padding(.trailing, 2)
                }
            }
            }
            .overlay {
                if movies.isEmpty {
                    EmptyStateView(symbol: "film", title: String(localized: "No movies yet"),
                                   message: String(localized: "Add a folder with movies to your library from the Sources tab."))
                } else if filtered.isEmpty {
                    EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: String(localized: "Nothing matches"),
                                   message: String(localized: "Try clearing the filters."))
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    GridOptionsMenu(sortRaw: $sortRaw, unwatchedOnly: $unwatchedOnly, genre: $genre, genres: genres,
                                    groupCollections: $groupCollections, extrasActive: smart.hasExtras) { showFilters = true }
                }
            }
            .navigationTitle("Movies")
            .sheet(isPresented: $showFilters) { SmartFilterSheet(filter: smartBinding, genres: genres) }
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0).zoomDestination("m:" + $0.key, in: zoom) }
            .navigationDestination(for: MovieCollection.self) {
                CollectionDetailView(collection: $0).zoomDestination("c:\($0.id)", in: zoom)
            }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
            .navigationDestination(for: PersonLink.self) { PersonView(personID: $0.id, name: $0.name, profilePath: $0.profilePath) }
        }
    }

    private func subtitle(_ item: LibraryItem) -> String? {
        switch sort {
        case .rating: return item.rating.map { "★ " + Format.rating($0) } ?? item.year.map(String.init)
        case .releaseDate: return item.releaseDate?.formatted(.dateTime.month(.abbreviated).year()) ?? item.year.map(String.init)
        case .runtime: return item.runtime.map { Format.runtime(minutes: $0) } ?? item.year.map(String.init)
        case .size: return item.size > 0 ? Format.size(item.size) : item.year.map(String.init)
        case .recentlyPlayed:
            return watch.progress(item).map { $0.updatedAt.formatted(.relative(presentation: .named)) } ?? item.year.map(String.init)
        default: return item.year.map(String.init)
        }
    }
}

extension Array where Element == LibraryItem {
    func sorted(by sort: GridSort, watch: WatchIndex? = nil) -> [LibraryItem] {
        switch sort {
        case .title: return sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .dateAdded: return sorted { $0.addedAt > $1.addedAt }
        case .releaseDate: return sorted { $0.releaseSortDate > $1.releaseSortDate }
        case .rating: return sorted { ($0.rating ?? -1) > ($1.rating ?? -1) }
        case .runtime: return sorted { ($0.runtime ?? -1) > ($1.runtime ?? -1) }
        case .size: return sorted { $0.size > $1.size }
        case .recentlyPlayed:
            let played = { (item: LibraryItem) in watch?.progress(item)?.updatedAt ?? .distantPast }
            return sorted { played($0) > played($1) }
        }
    }
}

/// Sort and filter menu shared by Movies and TV Shows.
struct GridOptionsMenu: View {
    @Binding var sortRaw: String
    @Binding var unwatchedOnly: Bool
    @Binding var genre: String?
    let genres: [String]
    var groupCollections: Binding<Bool>? = nil
    var extrasActive = false
    var onMoreFilters: (() -> Void)? = nil

    var body: some View {
        Menu {
            Picker("Sort By", selection: $sortRaw) {
                ForEach(GridSort.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("Unwatched Only", systemImage: "eye.slash", isOn: $unwatchedOnly)
            if let groupCollections {
                Toggle("Show Collections", systemImage: "square.stack", isOn: groupCollections)
            }
            if !genres.isEmpty {
                Menu("Genre") {
                    Button { genre = nil } label: {
                        if genre == nil { Label("All Genres", systemImage: "checkmark") } else { Text("All Genres") }
                    }
                    ForEach(genres, id: \.self) { g in
                        Button { genre = g } label: {
                            if genre == g { Label(g, systemImage: "checkmark") } else { Text(g) }
                        }
                    }
                }
            }
            if let onMoreFilters {
                Button("More Filters…", systemImage: "slider.horizontal.3", action: onMoreFilters)
            }
        } label: {
            Label("Sort & Filter", systemImage: (unwatchedOnly || genre != nil || extrasActive)
                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
    }
}

struct FilterSummary: View {
    @Binding var genre: String?
    @Binding var unwatchedOnly: Bool
    var extras: [String] = []
    var clearExtras: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            if !extras.isEmpty, let clearExtras {
                chip(extras.joined(separator: " · "), clear: clearExtras)
            }
            if let genre {
                chip(genre) { self.genre = nil }
            }
            if unwatchedOnly {
                chip(String(localized: "Unwatched")) { unwatchedOnly = false }
            }
            Spacer()
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private func chip(_ text: String, clear: @escaping () -> Void) -> some View {
        Button(action: clear) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.orange.opacity(0.25), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Context-menu entries to mark items watched or unwatched.
struct WatchedMenu: View {
    let items: [LibraryItem]
    let watched: Bool
    @EnvironmentObject private var playback: PlaybackCoordinator

    var body: some View {
        if watched {
            Button("Mark as Unwatched", systemImage: "eye.slash") {
                playback.setWatched(items, false)
                UISelectionFeedbackGenerator().selectionChanged()
            }
        } else {
            Button("Mark as Watched", systemImage: "checkmark.circle") {
                playback.setWatched(items, true)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }
}

struct MovieDetailView: View {
    let item: LibraryItem
    @EnvironmentObject private var playback: PlaybackCoordinator
    @Query private var progress: [PlaybackProgress]
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }) private var allMovies: [LibraryItem]
    @State private var details: TMDBClient.MovieDetails?
    @State private var showFixMatch = false
    @State private var showPosterPicker = false
    @State private var playTick = 0
    @State private var choosingVersion = false
    @State private var showEditDetails = false
    @State private var showVersions = false
    @ObservedObject private var watchlist = Watchlist.shared
    @ObservedObject private var layout = HomeLayout.shared

    init(item: LibraryItem) {
        self.item = item
        _progress = Query(sort: \PlaybackProgress.updatedAt, order: .reverse)
    }

    /// Every file of this movie, best (largest) first.
    private var versions: [LibraryItem] {
        let group = item.versionGroupKey
        let all = allMovies.filter { $0.versionGroupKey == group }.sorted { $0.size > $1.size }
        return all.isEmpty ? [item] : all
    }
    /// The newest progress on any version of this movie.
    private var record: PlaybackProgress? {
        let keys = Set(versions.map(\.key))
        return progress.first { keys.contains($0.key) }
    }
    /// The version being watched, or the one opened.
    private var current: LibraryItem {
        record.flatMap { r in versions.first { $0.key == r.key } } ?? item
    }
    private var resume: PlaybackProgress? { record.flatMap { $0.isInProgress && !$0.isWatched ? $0 : nil } }
    /// The copy Play will use.
    private var shownVersion: LibraryItem { resume == nil ? (preferredVersion ?? current) : current }
    /// The copy chosen to always play (Manage Versions), if any.
    private var preferredVersion: LibraryItem? {
        PreferredVersion.key(for: item.versionGroupKey).flatMap { key in versions.first { $0.key == key } }
    }
    private var watched: Bool { record?.isWatched == true }
    private var collectionMates: [LibraryItem] {
        guard let id = item.collectionID else { return [] }
        return allMovies.filter { $0.collectionID == id && $0.versionGroupKey != item.versionGroupKey }.oneVersionEach()
            .sorted { $0.releaseSortDate < $1.releaseSortDate }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DetailHero(backdropPath: item.backdropPath, posterPath: item.posterPath)

                VStack(alignment: .leading, spacing: 14) {
                    Text(item.title).font(.largeTitle.bold())
                    if let tagline = details?.tagline, !tagline.isEmpty {
                        Text(tagline).font(.subheadline.italic()).foregroundStyle(.secondary)
                    }
                    if !item.infoLine.isEmpty {
                        Text(item.infoLine).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                    ScoresRow(imdbID: details?.imdb_id)
                    if !item.genreList.isEmpty { GenreChips(genres: item.genreList) }

                    HStack {
                        Button {
                            playTick += 1
                            if resume == nil, let preferredVersion {
                                playback.play(preferredVersion.playable())
                            } else if resume == nil && versions.count > 1 {
                                choosingVersion = true
                            } else {
                                playback.play(current.playable())
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Label(resume == nil ? "Play" : "Resume", systemImage: "play.fill").font(.headline)
                                if let resume, resume.duration > 0 {
                                    Text(Format.remaining(seconds: resume.remaining)).font(.caption2)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        if resume != nil {
                            Button { playback.play(current.playable(), fromStart: true) } label: {
                                Image(systemName: "backward.end.fill").frame(height: 30)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("Play from start")
                        }
                        if let trailer = TMDBClient.bestTrailer(details?.videos) {
                            TrailerButton(video: trailer, compact: true)
                        }
                        Button {
                            playTick += 1
                            playback.setWatched(versions, !watched)
                            // Watched it: it's done with the watchlist.
                            if !watched, let id = item.tmdbID { watchlist.remove(.movie, id) }
                        } label: {
                            Image(systemName: watched ? "checkmark.circle.fill" : "checkmark.circle").frame(height: 30)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(watched ? "Mark as unwatched" : "Mark as watched")
                    }
                    .controlSize(.large)
                    .sensoryFeedback(.impact, trigger: playTick)
                    .confirmationDialog("Which version?", isPresented: $choosingVersion, titleVisibility: .visible) {
                        ForEach(versions) { version in
                            Button(version.versionLabel) { playback.play(version.playable()) }
                        }
                    } message: {
                        Text("You have \(versions.count) copies of \(item.title).")
                    }
                    if versions.count > 1 {
                        Button { showVersions = true } label: {
                            Label("\(versions.count) versions · \(shownVersion.versionLabel)",
                                  systemImage: preferredVersion == nil ? "square.stack" : "star.square.on.square")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }

                    if let resume, resume.duration > 0 {
                        ProgressView(value: resume.fraction).tint(.orange)
                    }
                    DownloadStatusRow(item: current)

                    if let overview = item.overview, !overview.isEmpty { Text(overview).font(.body) }
                }
                .padding(.horizontal)

                CastRow(cast: details?.credits?.cast ?? [])

                if !collectionMates.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        if let id = item.collectionID {
                            NavigationLink(value: MovieCollection(id: id, name: item.collectionName ?? String(localized: "Collection"),
                                                                  posterPath: item.collectionPosterPath ?? item.posterPath,
                                                                  backdropPath: item.collectionBackdropPath)) {
                                HStack(spacing: 4) {
                                    Text(item.collectionName ?? String(localized: "Collection")).font(.title3.bold())
                                    Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal)
                        }
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(collectionMates) { mate in
                                    NavigationLink(value: mate) {
                                        PosterCard(title: mate.title, subtitle: mate.year.map(String.init), posterPath: mate.posterPath)
                                            .frame(width: 110)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                }

                ForEach(versions.count > 1 ? versions : [current]) { FileInfo(item: $0).padding(.horizontal) }
            }
            .padding(.bottom, 30)
        }
        .ignoresSafeArea(edges: .top)
        .toolbar {
            TVToolbarItem()
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    WatchedMenu(items: versions, watched: watched)
                    if let entry = Watchlist.entry(movie: item) {
                        Button(watchlist.contains(.movie, item.tmdbID) ? "Remove from Watchlist" : "Add to Watchlist",
                               systemImage: watchlist.contains(.movie, item.tmdbID) ? "bookmark.slash" : "bookmark") {
                            watchlist.toggle(entry)
                        }
                    }
                    DownloadMenu(items: [item])
                    Button("Fix Match…", systemImage: "wand.and.stars") { showFixMatch = true }
                    if item.tmdbID != nil {
                        Button("Choose Poster…", systemImage: "photo.on.rectangle") { showPosterPicker = true }
                    }
                    Button(layout.isPinned("m:" + item.versionGroupKey) ? "Unpin from Home" : "Pin to Home",
                           systemImage: layout.isPinned("m:" + item.versionGroupKey) ? "pin.slash" : "pin") {
                        layout.togglePin("m:" + item.versionGroupKey)
                    }
                    Button("Edit Details…", systemImage: "pencil") { showEditDetails = true }
                    Button(versions.count > 1 ? "Manage Versions…" : "Merge With Another Copy…", systemImage: "square.stack") {
                        showVersions = true
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showFixMatch) { FixMatchView(target: .movie(item)) }
        .sheet(isPresented: $showPosterPicker) { PosterPickerView(items: versions) }
        .sheet(isPresented: $showEditDetails) { EditDetailsView(items: versions) }
        .sheet(isPresented: $showVersions) { ManageVersionsView(item: item) }
        .task(id: item.tmdbID) {
            if let id = item.tmdbID { details = await DetailsCache.shared.movie(id) }
        }
    }
}

/// Big backdrop with the poster overlapping it, fading into the page.
struct DetailHero: View {
    let backdropPath: String?
    let posterPath: String?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Artwork(path: backdropPath ?? posterPath, size: "w1280")
                .frame(height: 300)
                .frame(maxWidth: .infinity)
                .clipped()
                .overlay(LinearGradient(colors: [.black.opacity(0.3), .clear, .black], startPoint: .top, endPoint: .bottom))
            if backdropPath != nil, posterPath != nil {
                Artwork(path: posterPath, size: "w342")
                    .frame(width: 100, height: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .shadow(radius: 12)
                    .padding(.leading)
                    .offset(y: 30)
            }
        }
        .padding(.bottom, backdropPath != nil && posterPath != nil ? 30 : 0)
    }
}

struct FileInfo: View {
    let item: LibraryItem
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("File").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(item.fileName).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
            Text("\(VideoFormats.ext(item.fileName).uppercased()) · \(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }
}

struct CollectionDetailView: View {
    let collection: MovieCollection
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }) private var allMovieItems: [LibraryItem]
    private var movies: [LibraryItem] { allMovieItems.allowedForProfile() }
    @Query private var progress: [PlaybackProgress]
    @ObservedObject private var watchlist = Watchlist.shared
    @State private var details: TMDBClient.CollectionDetails?
    @State private var missingEntry: Watchlist.Entry?

    private var items: [LibraryItem] {
        movies.filter { $0.collectionID == collection.id }.oneVersionEach().sorted { $0.releaseSortDate < $1.releaseSortDate }
    }

    /// Every film in the collection in release order: yours, and the ones you don't have.
    private enum Slot: Identifiable {
        case owned(LibraryItem)
        case missing(TMDBClient.CollectionPart)
        var id: String {
            switch self {
            case .owned(let item): return "o:" + item.key
            case .missing(let part): return "m:\(part.id)"
            }
        }
    }

    private var slots: [Slot] {
        let owned = items
        guard let parts = details?.parts, !parts.isEmpty else { return owned.map { Slot.owned($0) } }
        let byID = Dictionary(owned.compactMap { item in item.tmdbID.map { ($0, item) } }, uniquingKeysWith: { a, _ in a })
        let ordered = parts.sorted { ($0.release_date ?? "9999") < ($1.release_date ?? "9999") }
        var result: [Slot] = ordered.map { part in byID[part.id].map { Slot.owned($0) } ?? Slot.missing(part) }
        // Anything of yours TMDB doesn't list (rare), at the end.
        let listed = Set(parts.map(\.id))
        result += owned.filter { $0.tmdbID == nil || !listed.contains($0.tmdbID!) }.map { Slot.owned($0) }
        return result
    }

    var body: some View {
        let watch = WatchIndex(progress)
        let all = slots
        let ownedCount = all.filter { if case .owned = $0 { return true } else { return false } }.count
        let watchedCount = items.filter { watch.isWatched($0) }.count
        ScrollView {
            DetailHero(backdropPath: collection.backdropPath ?? details?.backdrop_path, posterPath: collection.posterPath)
            VStack(alignment: .leading, spacing: 8) {
                Text(details?.name ?? collection.name).font(.largeTitle.bold())
                Text(details?.parts.isEmpty == false
                     ? String(localized: "You have \(ownedCount) of \(all.count) · \(watchedCount) watched")
                     : "\(ownedCount) movies · \(watchedCount) watched")
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                if ownedCount > 0 {
                    ProgressView(value: Double(watchedCount), total: Double(max(1, ownedCount))).tint(.orange)
                }
                if let overview = details?.overview, !overview.isEmpty {
                    Text(overview).font(.callout).foregroundStyle(.secondary).lineLimit(4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                ForEach(Array(all.enumerated()), id: \.element.id) { index, slot in
                    switch slot {
                    case .owned(let item):
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: "\(index + 1) · " + (item.year.map(String.init) ?? ""),
                                       posterPath: item.posterPath,
                                       progress: watch.inProgress(item)?.fraction, watched: watch.isWatched(item))
                        }
                        .buttonStyle(.plain)
                        .contextMenu { WatchedMenu(items: [item], watched: watch.isWatched(item)) }
                    case .missing(let part):
                        Button { missingEntry = Watchlist.entry(part: part) } label: {
                            PosterCard(title: part.title,
                                       subtitle: "\(index + 1) · " + (part.release_date.map { String($0.prefix(4)) } ?? "") + String(localized: " · Not in library"),
                                       posterPath: part.poster_path)
                                .opacity(0.45)
                                .overlay(alignment: .topTrailing) {
                                    if watchlist.contains(.movie, part.id) {
                                        Image(systemName: "bookmark.fill").foregroundStyle(.orange).padding(6)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding()
        }
        .ignoresSafeArea(edges: .top)
        .sheet(item: $missingEntry) { entry in
            NavigationStack { TMDBTitleView(entry: entry) }
                .presentationDetents([.large])
        }
        .task(id: collection.id) {
            if let client = TMDBClient() { details = try? await client.collection(id: collection.id) }
        }
    }
}
