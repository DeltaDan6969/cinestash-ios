import SwiftUI
import SwiftData

struct HomeView: View {
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @Query(sort: \PlaybackProgress.updatedAt, order: .reverse) private var progress: [PlaybackProgress]
    @Query(sort: \LibraryItem.addedAt, order: .reverse) private var items: [LibraryItem]
    @Query private var accounts: [SourceAccount]
    @AppStorage(SettingsKeys.homeSort) private var sortRaw = LibrarySort.dateAdded.rawValue

    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .dateAdded }

    private var continueWatching: [PlaybackProgress] { Array(progress.filter(\.isInProgress).prefix(20)) }

    /// Movies and shows watched lately, newest first, one entry per movie or show.
    private var recentlyWatched: [WatchedEntry] {
        let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let inProgress = Set(continueWatching.map(\.key))
        var seen = Set<String>()
        var result: [WatchedEntry] = []
        for p in progress where p.position > 0 && !inProgress.contains(p.key) {
            let entry: WatchedEntry
            if let item = byKey[p.key] {
                if item.kind == .movie {
                    entry = WatchedEntry(id: "movie:" + item.key, progress: p, destination: .movie(item))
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

    private var newMovies: [LibraryItem] {
        let movies = items.filter { $0.kind == .movie }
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
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    LibraryStatusBanner(hasItems: !items.isEmpty)
                    if !continueWatching.isEmpty {
                        shelf("Continue Watching") {
                            ForEach(continueWatching) { p in
                                Button { play(p) } label: {
                                    PosterCard(title: p.title, subtitle: p.subtitle, posterPath: p.artworkPath, progress: p.fraction)
                                        .frame(width: 120)
                                }
                                .contextMenu {
                                    Button("Remove from Continue Watching", systemImage: "xmark") { p.position = 0 }
                                }
                            }
                        }
                    }
                    if !recentlyWatched.isEmpty {
                        shelf("Recently Watched") {
                            ForEach(recentlyWatched) { entry in
                                watchedCard(entry)
                            }
                        }
                    }
                    if !newMovies.isEmpty {
                        shelf(sort == .dateAdded ? "Recently Added Movies" : "Latest Movie Releases") {
                            ForEach(newMovies) { item in
                                NavigationLink(value: item) {
                                    PosterCard(title: item.title, subtitle: movieSubtitle(item), posterPath: item.posterPath)
                                        .frame(width: 120)
                                }
                            }
                        }
                    }
                    if !newShows.isEmpty {
                        shelf(sort == .dateAdded ? "Recently Added TV Shows" : "Latest TV Episodes") {
                            ForEach(newShows) { show in
                                NavigationLink(value: show) {
                                    PosterCard(title: show.title, subtitle: "\(show.episodeCount) episodes", posterPath: show.posterPath)
                                        .frame(width: 120)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical)
                .buttonStyle(.plain)
            }
            .overlay {
                if accounts.isEmpty {
                    EmptyStateView(symbol: "externaldrive.badge.plus", title: "Add your first source",
                                   message: "Go to Sources and connect iCloud Drive, Google Drive, Dropbox, OneDrive or a WebDAV server.")
                } else if items.isEmpty && progress.isEmpty && !scanner.isScanning {
                    EmptyStateView(symbol: "rectangle.stack.badge.plus", title: "Your library is empty",
                                   message: "Open a source, browse to your movies or TV folder and choose “Add to Library”.")
                }
            }
            .navigationTitle("Cinestash")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort New Movies & Shows By", selection: $sortRaw) {
                            ForEach(LibrarySort.allCases) { option in
                                Text(option.title).tag(option.rawValue)
                            }
                        }
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                }
            }
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
            .refreshable { scanner.scanAll() }
        }
    }

    @ViewBuilder
    private func watchedCard(_ entry: WatchedEntry) -> some View {
        let p = entry.progress
        switch entry.destination {
        case .movie(let item):
            NavigationLink(value: item) {
                PosterCard(title: item.title, subtitle: watchedSubtitle(p), posterPath: item.posterPath ?? p.artworkPath)
                    .frame(width: 120)
            }
        case .show(let show):
            NavigationLink(value: show) {
                PosterCard(title: show.title, subtitle: p.subtitle ?? watchedSubtitle(p), posterPath: show.posterPath ?? p.artworkPath)
                    .frame(width: 120)
            }
        case .file:
            Button { play(p) } label: {
                PosterCard(title: p.title, subtitle: watchedSubtitle(p), posterPath: p.artworkPath)
                    .frame(width: 120)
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
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) { content() }.padding(.horizontal)
            }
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
