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

    @State private var showSettings = false

    private var continueWatching: [PlaybackProgress] {
        Array(progress.filter { $0.isInProgress && !$0.isWatched }.prefix(20))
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
            guard item.backdropPath != nil, seen.insert(item.kind == .movie ? item.key : item.showGroupKey).inserted else { return }
            result.append(item)
        }
        for p in continueWatching { if let item = byKey[p.key] { add(item) } }
        for item in upNext { add(item) }
        for item in items.prefix(60) { add(item) }
        return Array(result.prefix(6))
    }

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
                    if !featured.isEmpty {
                        HeroBanner(items: featured, progress: WatchIndex(progress))
                    }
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
                    if !upNext.isEmpty {
                        shelf("Up Next") {
                            ForEach(upNext) { ep in
                                Button { playback.play(ep.playable()) } label: {
                                    EpisodeCard(episode: ep)
                                }
                                .contextMenu { WatchedMenu(items: [ep], watched: false) }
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
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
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
            .sheet(isPresented: $showSettings) { SettingsView(isSheet: true) }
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

/// Landscape card for an episode (Up Next).
struct EpisodeCard: View {
    let episode: LibraryItem
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: episode.stillPath ?? episode.backdropPath ?? episode.posterPath, size: "w300", placeholderSymbol: "tv")
                .frame(width: 220, height: 124)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white.opacity(0.9)).shadow(radius: 4)
                }
            Text(episode.showTitle ?? episode.title).font(.caption.weight(.semibold)).lineLimit(1)
            Text(episode.displayTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 220)
    }
}

/// Swipeable full-width banner at the top of Home.
struct HeroBanner: View {
    let items: [LibraryItem]
    let progress: WatchIndex
    @EnvironmentObject private var playback: PlaybackCoordinator
    @State private var page = 0
    @State private var tick = 0

    var body: some View {
        TabView(selection: $page) {
            ForEach(Array(items.enumerated()), id: \.element.key) { index, item in
                slide(item).tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: items.count > 1 ? .always : .never))
        .frame(height: 420)
        .sensoryFeedback(.impact, trigger: tick)
        .task(id: items.count) {
            // Auto-advance every 8 seconds.
            while !Task.isCancelled && items.count > 1 {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if Task.isCancelled { break }
                withAnimation(.easeInOut) { page = (page + 1) % items.count }
            }
        }
    }

    @ViewBuilder
    private func slide(_ item: LibraryItem) -> some View {
        let resume = progress.inProgress(item)
        ZStack(alignment: .bottomLeading) {
            Artwork(path: item.backdropPath, size: "w1280")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .overlay(LinearGradient(colors: [.clear, .clear, .black.opacity(0.95)], startPoint: .top, endPoint: .bottom))
            VStack(alignment: .leading, spacing: 8) {
                Text(item.kind == .episode ? (item.showTitle ?? item.title) : item.title)
                    .font(.title.bold()).lineLimit(2)
                Text(item.kind == .episode ? item.displayTitle : item.infoLine)
                    .font(.subheadline.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 10) {
                    Button {
                        tick += 1
                        playback.play(item.playable())
                    } label: {
                        Label(resume == nil ? "Play" : "Resume", systemImage: "play.fill")
                            .font(.headline).frame(minWidth: 110)
                    }
                    .buttonStyle(.borderedProminent)
                    if item.kind == .movie {
                        NavigationLink(value: item) {
                            Label("Details", systemImage: "info.circle").font(.headline)
                        }
                        .buttonStyle(.bordered)
                    } else if let show = ShowGroup.groups(from: [item]).first {
                        NavigationLink(value: show) {
                            Label("Episodes", systemImage: "list.bullet").font(.headline)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .controlSize(.large)
                if let resume { ProgressView(value: resume.fraction).tint(.orange).frame(maxWidth: 240) }
            }
            .padding()
            .padding(.bottom, 24)
        }
    }
}
