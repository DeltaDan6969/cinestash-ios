import SwiftUI
import SwiftData

struct TVPoster: View {
    let title: String
    let subtitle: String?
    let path: String?
    var fraction: Double = 0
    let action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: action) {
                AsyncImage(url: TMDBClient.imageURL(path, size: "w500")) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    ZStack {
                        Color(white: 0.16)
                        Text(title).font(.callout).multilineTextAlignment(.center).padding()
                    }
                }
                .frame(width: 240, height: 360)
                .overlay(alignment: .bottom) {
                    if fraction > 0 {
                        ProgressView(value: min(1, fraction)).tint(.orange).padding(12)
                    }
                }
            }
            .buttonStyle(.card)
            .accessibilityLabel([title, subtitle].compactMap { $0 }.joined(separator: ", "))
            Text(title).font(.caption).lineLimit(1)
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .frame(width: 240)
    }
}

struct TVHomeView: View {
    let showSources: () -> Void
    @EnvironmentObject private var player: TVPlayback
    @EnvironmentObject private var scanner: LibraryScanner
    @Query(sort: \LibraryItem.addedAt, order: .reverse) private var items: [LibraryItem]
    @Query(sort: \PlaybackProgress.updatedAt, order: .reverse) private var progress: [PlaybackProgress]
    @State private var show: TVShow?
    @State private var movie: LibraryItem?

    private var watching: [(LibraryItem, PlaybackProgress)] {
        let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        return progress.lazy.filter { $0.isInProgress && !$0.isWatched }.compactMap { p in byKey[p.key].map { ($0, p) } }.prefix(20).map { $0 }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 50) {
                    if items.isEmpty {
                        VStack(spacing: 30) {
                            Text(scanner.isScanning ? "Looking for films and shows…" : "Nothing here yet").font(.title2)
                            Text("Add a network drive, Jellyfin, Plex or a cloud drive to get started.").foregroundStyle(.secondary)
                            Button("Add a Source", action: showSources)
                        }
                        .frame(maxWidth: .infinity).padding(.top, 200)
                    }
                    if !watching.isEmpty {
                        shelf("Continue Watching") {
                            ForEach(watching, id: \.0.key) { item, p in
                                TVPoster(title: item.playable().title, subtitle: item.playable().subtitle, path: item.posterPath,
                                         fraction: p.fraction) { player.play(item.playable()) }
                            }
                        }
                    }
                    let movies = items.filter { $0.kind == .movie }.oneVersionEach().prefix(20)
                    if !movies.isEmpty {
                        shelf("New Movies") { ForEach(movies) { TVMoviePoster(item: $0, movie: $movie) } }
                    }
                    let shows = TVShow.group(items).prefix(20)
                    if !shows.isEmpty {
                        shelf("New TV Shows") {
                            ForEach(shows) { s in TVPoster(title: s.title, subtitle: nil, path: s.poster) { show = s } }
                        }
                    }
                }
                .padding(.vertical, 40)
            }
            .navigationDestination(item: $show) { TVShowView(show: $0) }
            .navigationDestination(item: $movie) { TVMovieView(item: $0) }
        }
    }

    private func shelf<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(title).font(.title3.bold())
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 44) { content() }.padding(.vertical, 30)
            }
            .scrollClipDisabled()
        }
    }
}

struct TVMoviePoster: View {
    let item: LibraryItem
    /// The film to open: the screen shows it, as destinations inside lazy rows and grids are ignored.
    @Binding var movie: LibraryItem?

    var body: some View {
        TVPoster(title: item.title, subtitle: item.year.map(String.init), path: item.posterPath) { movie = item }
    }
}

/// A show and its episodes, put together from the library.
struct TVShow: Identifiable, Hashable {
    let id: String
    let title: String
    let poster: String?
    let backdrop: String?
    let overview: String?

    /// In the order given, one entry per show.
    static func group(_ items: [LibraryItem]) -> [TVShow] {
        var seen = Set<String>()
        return items.filter { $0.kind == .episode && seen.insert($0.showGroupKey).inserted }.map {
            TVShow(id: $0.showGroupKey, title: $0.showTitle ?? $0.title, poster: $0.posterPath, backdrop: $0.backdropPath, overview: $0.overview)
        }
    }
}

struct TVGridView: View {
    let kind: LibraryKind
    @Query(sort: \LibraryItem.title) private var items: [LibraryItem]
    @State private var show: TVShow?
    @State private var movie: LibraryItem?
    @State private var search = ""

    private func matches(_ title: String) -> Bool { search.isEmpty || title.localizedCaseInsensitiveContains(search) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 44)], spacing: 60) {
                    if kind == .movie {
                        ForEach(items.filter { $0.kind == .movie && matches($0.title) }.oneVersionEach()) { TVMoviePoster(item: $0, movie: $movie) }
                    } else {
                        ForEach(TVShow.group(items).filter { matches($0.title) }) { s in
                            TVPoster(title: s.title, subtitle: nil, path: s.poster) { show = s }
                        }
                    }
                }
                .padding(40)
            }
            .searchable(text: $search)
            .navigationDestination(item: $show) { TVShowView(show: $0) }
            .navigationDestination(item: $movie) { TVMovieView(item: $0) }
        }
    }
}

private struct TVBackdrop: View {
    let path: String?

    var body: some View {
        AsyncImage(url: TMDBClient.imageURL(path, size: "w1280")) { $0.resizable().scaledToFill() } placeholder: { Color.black }
            .overlay(LinearGradient(colors: [.black.opacity(0.9), .black.opacity(0.35)], startPoint: .leading, endPoint: .trailing))
            .ignoresSafeArea()
    }
}

struct TVMovieView: View {
    let item: LibraryItem
    @EnvironmentObject private var player: TVPlayback
    @Query private var items: [LibraryItem]
    @Query private var progress: [PlaybackProgress]

    var body: some View {
        let versions = items.filter { $0.versionGroupKey == item.versionGroupKey }
        let watch = WatchIndex(progress)
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text(item.title).font(.largeTitle.bold())
                Text(item.infoLine).foregroundStyle(.secondary)
                if let overview = item.overview { Text(overview).font(.callout).frame(maxWidth: 1000, alignment: .leading) }
                ForEach(versions) { version in
                    let started = watch.inProgress(version)
                    HStack(spacing: 30) {
                        Button { player.play(version.playable()) } label: {
                            Label(started.map { "Resume · " + Format.remaining(seconds: $0.remaining) } ?? "Play", systemImage: "play.fill")
                        }
                        if started != nil {
                            Button("Start Again", systemImage: "backward.end.fill") { player.play(version.playable(), fromStart: true) }
                        }
                        if versions.count > 1 { Text(version.fileName).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 260)
        }
        .background { TVBackdrop(path: item.backdropPath) }
    }
}

struct TVShowView: View {
    let show: TVShow
    @EnvironmentObject private var player: TVPlayback
    @Query private var items: [LibraryItem]
    @Query private var progress: [PlaybackProgress]
    @State private var season: Int?

    var body: some View {
        let episodes = items.filter { $0.kind == .episode && $0.showGroupKey == show.id }.sortedByEpisode()
        let watch = WatchIndex(progress)
        let next = watch.upNext(episodes)
        let seasons = Array(Set(episodes.map { $0.season ?? 0 })).sorted()
        let shown = season ?? next?.season ?? seasons.first ?? 0
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text(show.title).font(.largeTitle.bold())
                if let overview = show.overview { Text(overview).font(.callout).lineLimit(4).frame(maxWidth: 1000, alignment: .leading) }
                if let next {
                    Button { player.play(next.playable()) } label: {
                        Label(watch.inProgress(next) == nil ? "Play \(next.displayTitle)" : "Resume \(next.displayTitle)", systemImage: "play.fill")
                    }
                }
                if seasons.count > 1 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 24) {
                            ForEach(seasons, id: \.self) { number in
                                Button { season = number } label: {
                                    Text(number == 0 ? "Specials" : "Season \(number)").fontWeight(number == shown ? .bold : .regular)
                                }
                            }
                        }
                        .padding(.vertical, 20)
                    }
                    .scrollClipDisabled()
                }
                ForEach(episodes.filter { ($0.season ?? 0) == shown }) { episode in
                    Button { player.play(episode.playable()) } label: {
                        HStack {
                            Text(episode.displayTitle)
                            Spacer()
                            if watch.isWatched(episode) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Watched")
                            } else if let p = watch.inProgress(episode) {
                                Text(Format.remaining(seconds: p.remaining)).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(.top, 120)
        }
        .background { TVBackdrop(path: show.backdrop) }
    }
}
