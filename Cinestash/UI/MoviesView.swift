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
    private var movies: [LibraryItem]
    @Query private var progress: [PlaybackProgress]
    @AppStorage("moviesSort") private var sortRaw = GridSort.title.rawValue
    @AppStorage("moviesUnwatchedOnly") private var unwatchedOnly = false
    @AppStorage("moviesGroupCollections") private var groupCollections = true
    @State private var genre: String?

    private var sort: GridSort { GridSort(rawValue: sortRaw) ?? .title }
    private var watch: WatchIndex { WatchIndex(progress) }
    private var genres: [String] { Array(Set(movies.flatMap(\.genreList))).sorted() }

    private var filtered: [LibraryItem] {
        let w = watch
        return movies.oneVersionEach().filter { item in
            (!unwatchedOnly || !w.isWatched(item)) && (genre == nil || item.genreList.contains(genre!))
        }
        .sorted(by: sort, watch: w)
    }

    /// Collections with at least two of the user's movies.
    private var collections: [MovieCollection] {
        let grouped = Dictionary(grouping: movies.oneVersionEach().filter { $0.collectionID != nil }, by: { $0.collectionID! })
        return grouped.compactMap { id, items in
            guard items.count >= 2, let first = items.first else { return nil }
            return MovieCollection(id: id, name: first.collectionName ?? "Collection",
                                   posterPath: first.collectionPosterPath ?? first.posterPath,
                                   backdropPath: first.collectionBackdropPath)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        let shown = filtered
        let firstForLetter = sort == .title ? Dictionary(shown.map { (AlphabetIndex.letter(for: $0.title), $0.key) },
                                                         uniquingKeysWith: { a, _ in a }) : [:]
        NavigationStack {
            ScrollViewReader { proxy in
            ScrollView {
                LibraryStatusBanner(hasItems: !movies.isEmpty).padding(.top, 8)
                if groupCollections && !collections.isEmpty && genre == nil && !unwatchedOnly {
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
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                    .padding(.top, 8)
                }
                if genre != nil || unwatchedOnly {
                    FilterSummary(genre: $genre, unwatchedOnly: $unwatchedOnly)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(shown) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: subtitle(item), posterPath: item.posterPath,
                                       progress: watch.inProgress(item)?.fraction, watched: watch.isWatched(item))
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
                    EmptyStateView(symbol: "film", title: "No movies yet",
                                   message: "Add a folder with movies to your library from the Sources tab.")
                } else if filtered.isEmpty {
                    EmptyStateView(symbol: "line.3.horizontal.decrease.circle", title: "Nothing matches",
                                   message: "Try clearing the filters.")
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    GridOptionsMenu(sortRaw: $sortRaw, unwatchedOnly: $unwatchedOnly, genre: $genre, genres: genres,
                                    groupCollections: $groupCollections)
                }
            }
            .navigationTitle("Movies")
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: MovieCollection.self) { CollectionDetailView(collection: $0) }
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
        } label: {
            Label("Sort & Filter", systemImage: (unwatchedOnly || genre != nil)
                  ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
        }
    }
}

struct FilterSummary: View {
    @Binding var genre: String?
    @Binding var unwatchedOnly: Bool

    var body: some View {
        HStack(spacing: 8) {
            if let genre {
                chip(genre) { self.genre = nil }
            }
            if unwatchedOnly {
                chip("Unwatched") { unwatchedOnly = false }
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
            Button("Mark as Unwatched", systemImage: "eye.slash") { playback.setWatched(items, false) }
        } else {
            Button("Mark as Watched", systemImage: "checkmark.circle") { playback.setWatched(items, true) }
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
    @State private var playTick = 0
    @State private var choosingVersion = false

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
                    if !item.genreList.isEmpty { GenreChips(genres: item.genreList) }

                    HStack {
                        Button {
                            playTick += 1
                            if resume == nil && versions.count > 1 {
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
                        Button {
                            playTick += 1
                            playback.setWatched(versions, !watched)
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
                        Label("\(versions.count) versions · \(current.versionLabel)", systemImage: "square.stack")
                            .font(.caption).foregroundStyle(.secondary)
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
                        Text(item.collectionName ?? "Collection").font(.title3.bold()).padding(.horizontal)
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
            ToolbarItem(placement: .topBarTrailing) { CastButton() }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    WatchedMenu(items: versions, watched: watched)
                    DownloadMenu(items: [item])
                    Button("Fix Match…", systemImage: "wand.and.stars") { showFixMatch = true }
                } label: { Image(systemName: "ellipsis.circle") }
            }
        }
        .sheet(isPresented: $showFixMatch) { FixMatchView(target: .movie(item)) }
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
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }) private var movies: [LibraryItem]
    @Query private var progress: [PlaybackProgress]

    private var items: [LibraryItem] {
        movies.filter { $0.collectionID == collection.id }.oneVersionEach().sorted { $0.releaseSortDate < $1.releaseSortDate }
    }

    var body: some View {
        let watch = WatchIndex(progress)
        ScrollView {
            DetailHero(backdropPath: collection.backdropPath, posterPath: collection.posterPath)
            Text(collection.name).font(.largeTitle.bold()).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                ForEach(items) { item in
                    NavigationLink(value: item) {
                        PosterCard(title: item.title, subtitle: item.year.map(String.init), posterPath: item.posterPath,
                                   progress: watch.inProgress(item)?.fraction, watched: watch.isWatched(item))
                    }
                    .buttonStyle(.plain)
                    .contextMenu { WatchedMenu(items: [item], watched: watch.isWatched(item)) }
                }
            }
            .padding()
        }
        .ignoresSafeArea(edges: .top)
    }
}
