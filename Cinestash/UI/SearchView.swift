import SwiftUI
import SwiftData

/// One search across movies, shows and episodes.
struct SearchView: View {
    @Query private var allItems: [LibraryItem]
    @ObservedObject private var profiles = ProfileStore.shared
    private var items: [LibraryItem] { allItems.allowedForProfile() }
    @Query private var progress: [PlaybackProgress]
    @EnvironmentObject private var playback: PlaybackCoordinator
    @State private var query = ""
    @AppStorage("recentSearches") private var recentData = ""
    @ObservedObject private var watchlist = Watchlist.shared
    /// Titles on The Movie Database that aren't in the library, for the watchlist.
    @State private var online: [Watchlist.Entry] = []
    @State private var onlineEntry: Watchlist.Entry?

    private func matches(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespaces))
    }

    /// A four-digit year ("1999") or a decade ("90s", "1990s").
    private var yearRange: ClosedRange<Int>? {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.count == 4, let year = Int(q), (1900...2100).contains(year) { return year...year }
        if q.hasSuffix("s"), let n = Int(q.dropLast()) {
            if (1900...2090).contains(n), n % 10 == 0 { return n...(n + 9) }
            if (0...90).contains(n), n % 10 == 0, q.count == 3 { let start = n >= 30 ? 1900 + n : 2000 + n; return start...(start + 9) }
        }
        return nil
    }

    private func matchesItem(_ item: LibraryItem, title: String?) -> Bool {
        if let range = yearRange, let year = item.year ?? item.releaseDate.map({ Calendar.current.component(.year, from: $0) }) {
            return range.contains(year)
        }
        return matches(title) || matches(item.genres) || matches(item.cast)
    }

    private var recents: [String] {
        recentData.split(separator: "\n").map(String.init)
    }

    private func remember(_ text: String) {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard q.count >= 2 else { return }
        let list = [q] + recents.filter { $0.caseInsensitiveCompare(q) != .orderedSame }
        recentData = list.prefix(8).joined(separator: "\n")
    }

    /// Who in the cast matched, for the result's second line.
    private func castHit(_ item: LibraryItem) -> String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard yearRange == nil, q.count >= 3, !matches(item.title), !matches(item.showTitle) else { return nil }
        return item.cast?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces)
        let watch = WatchIndex(progress)
        let movies = q.isEmpty ? [] : items.filter { $0.kind == .movie && matchesItem($0, title: $0.title) }.oneVersionEach()
            .sorted(by: yearRange == nil ? GridSort.title : GridSort.releaseDate)
        let episodes = q.isEmpty ? [] : items.filter { $0.kind == .episode }
        let showHits = episodes.filter { matchesItem($0, title: $0.showTitle ?? $0.title) }
        let castByShow = Dictionary(showHits.map { ($0.showGroupKey, castHit($0)) }, uniquingKeysWith: { a, _ in a })
        let shows = ShowGroup.groups(from: showHits)
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let episodeHits = yearRange != nil ? [] : episodes.filter { matches($0.episodeTitle) || matches($0.fileName) }.sortedByEpisode().prefix(30)
        let libraryGenres = Dictionary(grouping: items.flatMap(\.genreList), by: { $0 })
            .sorted { $0.value.count > $1.value.count }.prefix(12).map(\.key)

        NavigationStack {
            List {
                if q.isEmpty {
                    if !recents.isEmpty {
                        Section {
                            ForEach(recents, id: \.self) { recent in
                                Button { query = recent } label: {
                                    Label(recent, systemImage: "clock.arrow.circlepath").foregroundStyle(.primary)
                                }
                            }
                        } header: {
                            HStack {
                                Text("Recent")
                                Spacer()
                                Button("Clear") { recentData = "" }.font(.caption.weight(.semibold)).textCase(nil)
                            }
                        }
                    }
                    if !libraryGenres.isEmpty {
                        Section("Browse by Genre") {
                            ForEach(libraryGenres, id: \.self) { genre in
                                Button { query = genre; remember(genre) } label: {
                                    Label(genre, systemImage: "tag").foregroundStyle(.primary)
                                }
                            }
                        }
                    }
                }
                if !movies.isEmpty {
                    Section("Movies") {
                        ForEach(movies) { item in
                            NavigationLink(value: item) {
                                row(title: item.title, subtitle: castHit(item).map { String(localized: "With \($0)") } ?? item.infoLine,
                                    poster: item.posterPath, watched: watch.isWatched(item))
                            }
                            .simultaneousGesture(TapGesture().onEnded { remember(q) })
                        }
                    }
                }
                if !shows.isEmpty {
                    Section("TV Shows") {
                        ForEach(shows) { show in
                            NavigationLink(value: show) {
                                row(title: show.title,
                                    subtitle: (castByShow[show.id] ?? nil).map { String(localized: "With \($0)") } ?? String(localized: "\(show.episodeCount) episodes"),
                                    poster: show.posterPath, watched: false)
                            }
                            .simultaneousGesture(TapGesture().onEnded { remember(q) })
                        }
                    }
                }
                let ownedIDs = Set(items.compactMap(\.tmdbID))
                let notOwned = online.filter { !ownedIDs.contains($0.tmdbID) }
                if !notOwned.isEmpty && yearRange == nil {
                    Section {
                        ForEach(notOwned) { entry in
                            HStack {
                                Button { onlineEntry = entry } label: {
                                    row(title: entry.title,
                                        subtitle: [entry.year.map(String.init), entry.kind == .movie ? String(localized: "Movie") : String(localized: "TV Show")]
                                            .compactMap { $0 }.joined(separator: " · "),
                                        poster: entry.posterPath, watched: false)
                                }
                                .buttonStyle(.plain)
                                Button { watchlist.toggle(entry) } label: {
                                    Image(systemName: watchlist.contains(entry.kind, entry.tmdbID) ? "bookmark.fill" : "bookmark")
                                        .foregroundStyle(.orange)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(watchlist.contains(entry.kind, entry.tmdbID) ? "Remove from Watchlist" : "Add to Watchlist")
                            }
                        }
                    } header: {
                        Text("Not in Your Library")
                    } footer: {
                        Text("From The Movie Database. Add them to your watchlist for later.")
                    }
                }
                if !episodeHits.isEmpty {
                    Section("Episodes") {
                        ForEach(Array(episodeHits)) { ep in
                            Button { playback.play(ep.playable()) } label: {
                                row(title: ep.showTitle ?? ep.title, subtitle: ep.displayTitle, poster: ep.stillPath ?? ep.posterPath,
                                    watched: watch.isWatched(ep))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .overlay {
                if q.isEmpty && recents.isEmpty && libraryGenres.isEmpty {
                    EmptyStateView(symbol: "magnifyingglass", title: String(localized: "Search your library"),
                                   message: String(localized: "Find movies, shows and episodes by title, actor, genre or year."))
                } else if movies.isEmpty && shows.isEmpty && episodeHits.isEmpty && online.isEmpty {
                    ContentUnavailableView.search(text: q)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Titles, actors, genres, years")
            .onSubmit(of: .search) { remember(query) }
            .searchSuggestions {
                if !q.isEmpty && yearRange == nil {
                    ForEach(suggestions(for: q), id: \.self) { name in
                        Label(name, systemImage: "person").searchCompletion(name)
                    }
                }
            }
            .task(id: q) { await searchOnline(q) }
            .sheet(item: $onlineEntry) { entry in NavigationStack { TMDBTitleView(entry: entry) } }
            .navigationTitle("Search")
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: MovieCollection.self) { CollectionDetailView(collection: $0) }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
            .navigationDestination(for: PersonLink.self) { PersonView(personID: $0.id, name: $0.name, profilePath: $0.profilePath) }
        }
    }

    /// Looks the words up on TMDB (after a short pause in typing).
    private func searchOnline(_ q: String) async {
        guard q.count >= 3, yearRange == nil, !profiles.current.isKids, let client = TMDBClient() else {
            online = []
            return
        }
        try? await Task.sleep(nanoseconds: 450_000_000)
        guard !Task.isCancelled else { return }
        async let movies = try? client.searchMovies(q)
        async let shows = try? client.searchShows(q)
        let found = ((await movies) ?? []).prefix(8).map { Watchlist.entry(movie: $0) }
            + ((await shows) ?? []).prefix(5).map { Watchlist.entry(show: $0) }
        guard !Task.isCancelled else { return }
        online = found
    }

    /// Actor names in the library that start with (or contain) what's typed.
    private func suggestions(for q: String) -> [String] {
        guard q.count >= 2 else { return [] }
        var seen = Set<String>()
        var names: [String] = []
        for item in items {
            for raw in (item.cast ?? "").split(separator: ",") {
                let name = raw.trimmingCharacters(in: .whitespaces)
                guard !seen.contains(name), name.localizedCaseInsensitiveContains(q) else { continue }
                seen.insert(name)
                names.append(name)
            }
        }
        let lower = q.lowercased()
        return Array(names.sorted { a, b in
            let pa = a.lowercased().hasPrefix(lower), pb = b.lowercased().hasPrefix(lower)
            return pa != pb ? pa : a < b
        }.prefix(5))
    }

    private func row(title: String, subtitle: String, poster: String?, watched: Bool) -> some View {
        HStack(spacing: 12) {
            Artwork(path: poster, size: "w185")
                .frame(width: 46, height: 69)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if !subtitle.isEmpty { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if watched { WatchedTick() }
        }
    }
}
