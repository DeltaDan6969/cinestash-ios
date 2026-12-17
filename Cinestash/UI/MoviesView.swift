import SwiftUI
import SwiftData

struct MoviesView: View {
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }, sort: \LibraryItem.title)
    private var movies: [LibraryItem]
    @State private var search = ""

    private var filtered: [LibraryItem] {
        search.isEmpty ? movies : movies.filter { $0.title.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LibraryStatusBanner(hasItems: !movies.isEmpty).padding(.top, 8)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
                    ForEach(filtered) { item in
                        NavigationLink(value: item) {
                            PosterCard(title: item.title, subtitle: item.year.map(String.init), posterPath: item.posterPath)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
            .overlay {
                if movies.isEmpty {
                    EmptyStateView(symbol: "film", title: "No movies yet",
                                   message: "Add a folder with movies to your library from the Sources tab.")
                }
            }
            .searchable(text: $search)
            .navigationTitle("Movies")
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
        }
    }
}

struct MovieDetailView: View {
    let item: LibraryItem
    @EnvironmentObject private var playback: PlaybackCoordinator
    @Query private var progress: [PlaybackProgress]

    init(item: LibraryItem) {
        self.item = item
        let key = item.key
        _progress = Query(filter: #Predicate<PlaybackProgress> { $0.key == key })
    }

    private var resume: PlaybackProgress? { progress.first.flatMap { $0.isInProgress ? $0 : nil } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Artwork(path: item.backdropPath ?? item.posterPath, size: "w780")
                    .frame(height: 220)
                    .clipped()
                    .overlay(LinearGradient(colors: [.clear, .black], startPoint: .center, endPoint: .bottom))

                VStack(alignment: .leading, spacing: 12) {
                    Text(item.title).font(.largeTitle.bold())
                    HStack {
                        if let year = item.year { Text(String(year)) }
                        Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                        Text(VideoFormats.ext(item.fileName).uppercased())
                    }
                    .font(.subheadline).foregroundStyle(.secondary)

                    HStack {
                        Button {
                            playback.play(item.playable())
                        } label: {
                            Label(resume == nil ? "Play" : "Resume \(VLCPlayerScreen.format(resume!.position))", systemImage: "play.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        if resume != nil {
                            Button { playback.play(item.playable(), fromStart: true) } label: {
                                Label("From Start", systemImage: "backward.end.fill")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .controlSize(.large)

                    if let overview = item.overview { Text(overview).font(.body) }
                    Text(item.fileName).font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.horizontal)
            }
        }
        .ignoresSafeArea(edges: .top)
    }
}
