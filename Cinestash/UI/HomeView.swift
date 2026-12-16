import SwiftUI
import SwiftData

struct HomeView: View {
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @Query(sort: \PlaybackProgress.updatedAt, order: .reverse) private var progress: [PlaybackProgress]
    @Query(sort: \LibraryItem.addedAt, order: .reverse) private var items: [LibraryItem]
    @Query private var accounts: [SourceAccount]

    private var continueWatching: [PlaybackProgress] { Array(progress.filter(\.isInProgress).prefix(20)) }
    private var recentMovies: [LibraryItem] { Array(items.filter { $0.kind == .movie }.prefix(20)) }
    private var recentEpisodes: [LibraryItem] { Array(items.filter { $0.kind == .episode }.prefix(20)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if scanner.isScanning {
                        Label(scanner.status, systemImage: "arrow.triangle.2.circlepath")
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    if !continueWatching.isEmpty {
                        shelf("Continue Watching") {
                            ForEach(continueWatching) { p in
                                Button {
                                    playback.play(PlayableItem(sourceID: p.sourceID,
                                                               file: RemoteItem(id: p.fileID, name: p.fileName, isFolder: false, size: nil, modified: nil),
                                                               title: p.title, subtitle: p.subtitle, artworkPath: p.artworkPath))
                                } label: {
                                    PosterCard(title: p.title, subtitle: p.subtitle, posterPath: p.artworkPath, progress: p.fraction)
                                        .frame(width: 120)
                                }
                                .contextMenu {
                                    Button("Remove from Continue Watching", systemImage: "xmark") { p.position = 0 }
                                }
                            }
                        }
                    }
                    if !recentMovies.isEmpty {
                        shelf("Recently Added Movies") {
                            ForEach(recentMovies) { item in
                                NavigationLink(value: item) {
                                    PosterCard(title: item.title, subtitle: item.year.map(String.init), posterPath: item.posterPath)
                                        .frame(width: 120)
                                }
                            }
                        }
                    }
                    if !recentEpisodes.isEmpty {
                        shelf("Recently Added Episodes") {
                            ForEach(recentEpisodes) { item in
                                Button { playback.play(item.playable()) } label: {
                                    PosterCard(title: item.showTitle ?? item.title, subtitle: item.displayTitle, posterPath: item.posterPath)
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
                } else if items.isEmpty && continueWatching.isEmpty && !scanner.isScanning {
                    EmptyStateView(symbol: "rectangle.stack.badge.plus", title: "Your library is empty",
                                   message: "Open a source, browse to your movies or TV folder and choose “Add to Library”.")
                }
            }
            .navigationTitle("Cinestash")
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .refreshable { scanner.scanAll() }
        }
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
