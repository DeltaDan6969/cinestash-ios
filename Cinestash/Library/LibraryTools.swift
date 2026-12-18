import SwiftUI
import SwiftData

// MARK: - Edited details

/// Titles, years and descriptions typed in by the user. Kept across library refreshes.
enum DetailOverrides {
    private static let key = "detailOverrides"

    private static var all: [String: [String: String]] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func values(for item: LibraryItem) -> [String: String]? { all[item.key] }

    static func set(_ item: LibraryItem, title: String?, year: Int?, overview: String?) {
        var entry: [String: String] = [:]
        entry["title"] = title
        entry["year"] = year.map(String.init)
        entry["overview"] = overview
        var entries = all
        entries[item.key] = entry.isEmpty ? nil : entry
        all = entries
        apply(to: item)
    }

    static func clear(_ item: LibraryItem) {
        var entries = all
        entries[item.key] = nil
        all = entries
    }

    static func apply(to item: LibraryItem) {
        guard let entry = all[item.key] else { return }
        if let title = entry["title"], !title.isEmpty {
            item.title = title
            if item.kind == .episode { item.showTitle = title }
        }
        if let year = entry["year"].flatMap(Int.init) { item.year = year }
        if let overview = entry["overview"] { item.overview = overview }
    }
}

/// The copy of a film to play when there are several (e.g. always the 4K one).
enum PreferredVersion {
    private static let key = "preferredVersions"

    static func key(for group: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: key) as? [String: String])?[group]
    }

    static func set(_ itemKey: String?, for group: String) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        all[group] = itemKey
        UserDefaults.standard.set(all, forKey: key)
    }
}

struct EditDetailsView: View {
    let items: [LibraryItem]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @State private var title = ""
    @State private var year = ""
    @State private var overview = ""

    private var first: LibraryItem? { items.first }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $title)
                }
                Section("Year") {
                    TextField("Year", text: $year).keyboardType(.numberPad)
                }
                Section("Description") {
                    TextField("Description", text: $overview, axis: .vertical).lineLimit(4...12)
                }
                if let first, DetailOverrides.values(for: first) != nil {
                    Section {
                        Button("Use the Original Details", role: .destructive) {
                            for item in items { DetailOverrides.clear(item) }
                            dismiss()
                        }
                    } footer: {
                        Text("The details from The Movie Database come back at the next library refresh.")
                    }
                }
            }
            .navigationTitle("Edit Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                guard let first else { return }
                title = first.kind == .episode ? (first.showTitle ?? first.title) : first.title
                year = first.year.map(String.init) ?? ""
                overview = first.overview ?? ""
            }
        }
    }

    private func save() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        for item in items {
            // Episodes share the show's title; their own descriptions stay.
            DetailOverrides.set(item, title: cleanTitle, year: Int(year),
                                overview: item.kind == .movie ? cleanOverview : nil)
        }
        try? context.save()
        dismiss()
    }
}

// MARK: - Versions

/// The copies of one film: choose the one to play, split a wrong one off, or merge another in.
struct ManageVersionsView: View {
    let item: LibraryItem
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }) private var movies: [LibraryItem]
    @State private var preferred: String?
    @State private var merging = false
    @State private var group = ""

    private var versions: [LibraryItem] {
        movies.filter { $0.versionGroupKey == group }.sorted { $0.size > $1.size }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(versions) { version in
                        Button {
                            preferred = preferred == version.key ? nil : version.key
                            PreferredVersion.set(preferred, for: group)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(version.versionLabel).font(.subheadline.weight(.semibold))
                                    Text(version.fileName).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer()
                                if preferred == version.key {
                                    Image(systemName: "star.fill").foregroundStyle(.orange)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            if versions.count > 1 {
                                Button("Split Off") { split(version) }.tint(.orange)
                            }
                        }
                    }
                } header: {
                    Text("Versions")
                } footer: {
                    Text("Tap a version to always play it (★). Swipe one to split it off if it isn't really this film.")
                }
                Section {
                    Button("Merge Another Movie Into This…", systemImage: "square.stack.3d.down.forward") { merging = true }
                } footer: {
                    Text("For when the same film was matched twice, e.g. a director's cut with a different name.")
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $merging) {
                MergePicker(exclude: group) { other in merge(other) }
            }
            .onAppear {
                group = item.versionGroupKey
                preferred = PreferredVersion.key(for: group)
            }
        }
    }

    private func split(_ version: LibraryItem) {
        version.versionGroup = "solo:" + version.key
        if preferred == version.key {
            preferred = nil
            PreferredVersion.set(nil, for: group)
        }
        try? context.save()
    }

    private func merge(_ otherGroup: String) {
        for movie in movies where movie.versionGroupKey == otherGroup { movie.versionGroup = group }
        try? context.save()
    }
}

/// Pick a film to merge in.
private struct MergePicker: View {
    let exclude: String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }, sort: \LibraryItem.title) private var movies: [LibraryItem]
    @State private var query = ""

    private var shown: [LibraryItem] {
        let list = movies.oneVersionEach().filter { $0.versionGroupKey != exclude }
        guard !query.isEmpty else { return list }
        return list.filter { $0.title.localizedCaseInsensitiveContains(query) || $0.fileName.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List(shown) { movie in
                Button {
                    onPick(movie.versionGroupKey)
                    dismiss()
                } label: {
                    HStack(spacing: 12) {
                        Artwork(path: movie.posterPath, size: "w185").frame(width: 40, height: 60)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        VStack(alignment: .leading) {
                            Text(movie.title).font(.headline)
                            Text(movie.fileName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Merge With…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

// MARK: - Smart filters

enum QualityTag: String, Codable, CaseIterable, Identifiable, Hashable {
    case uhd, hdr, dolbyVision, atmos, remux
    var id: String { rawValue }
    var title: String {
        switch self {
        case .uhd: "4K"
        case .hdr: "HDR"
        case .dolbyVision: "Dolby Vision"
        case .atmos: "Atmos"
        case .remux: "Remux"
        }
    }
}

/// Filters beyond genre and unwatched. Can be saved as a Home row.
struct SmartFilter: Codable, Equatable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    var quality: Set<QualityTag> = []
    var decade: Int?
    var minRating: Double?
    var maxRuntime: Int?
    var addedWithinDays: Int?
    var genre: String?
    var unwatchedOnly = false

    var isEmpty: Bool {
        quality.isEmpty && decade == nil && minRating == nil && maxRuntime == nil && addedWithinDays == nil
            && genre == nil && !unwatchedOnly
    }

    /// Filters other than genre and unwatched (those have their own menu items).
    var hasExtras: Bool {
        !quality.isEmpty || decade != nil || minRating != nil || maxRuntime != nil || addedWithinDays != nil
    }

    func matches(_ item: LibraryItem, watched: Bool) -> Bool {
        if unwatchedOnly && watched { return false }
        if let genre, !item.genreList.contains(genre) { return false }
        if !quality.isEmpty && !quality.isSubset(of: item.qualityTags) { return false }
        if let decade {
            guard let year = item.year, year >= decade, year < decade + 10 else { return false }
        }
        if let minRating, (item.rating ?? 0) < minRating { return false }
        if let maxRuntime {
            guard let runtime = item.runtime, runtime <= maxRuntime else { return false }
        }
        if let days = addedWithinDays, item.addedAt < Date().addingTimeInterval(-Double(days) * 86_400) { return false }
        return true
    }

    /// Short labels for the chips over the grid.
    var labels: [String] {
        var list = QualityTag.allCases.filter { quality.contains($0) }.map(\.title)
        if let decade { list.append("\(decade)s") }
        if let minRating { list.append("★ \(Format.rating(minRating))+") }
        if let maxRuntime { list.append("Under \(Format.runtime(minutes: maxRuntime))") }
        if let days = addedWithinDays { list.append(days <= 7 ? "Added this week" : days <= 31 ? "Added this month" : "Added lately") }
        return list
    }
}

/// Filters saved as Home rows.
@MainActor
final class SavedFilters: ObservableObject {
    static let shared = SavedFilters()
    @Published private(set) var rows: [SmartFilter] = []
    private static let key = "savedFilters"

    private init() {
        rows = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([SmartFilter].self, from: $0) } ?? []
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rows) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    func add(_ filter: SmartFilter) {
        var copy = filter
        copy.id = UUID()
        rows.append(copy)
        save()
        HomeLayout.shared.ensure(rowID: "filter:" + copy.id.uuidString)
    }

    func remove(_ id: UUID) {
        rows.removeAll { $0.id == id }
        save()
    }

    func rename(_ id: UUID, to name: String) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].name = name
        save()
    }
}

/// Movies → Sort & Filter → More Filters…
struct SmartFilterSheet: View {
    @Binding var filter: SmartFilter
    let genres: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var rowName = ""
    @State private var saved = false

    private static let decades = [1950, 1960, 1970, 1980, 1990, 2000, 2010, 2020]

    var body: some View {
        NavigationStack {
            Form {
                Section("Picture & Sound") {
                    ForEach(QualityTag.allCases) { tag in
                        Toggle(tag.title, isOn: Binding(
                            get: { filter.quality.contains(tag) },
                            set: { on in if on { filter.quality.insert(tag) } else { filter.quality.remove(tag) } }))
                    }
                }
                Section {
                    Picker("Decade", selection: $filter.decade) {
                        Text("Any").tag(Int?.none)
                        ForEach(Self.decades, id: \.self) { Text("\(String($0))s").tag(Int?.some($0)) }
                    }
                    Picker("Rating", selection: $filter.minRating) {
                        Text("Any").tag(Double?.none)
                        ForEach([6.0, 7.0, 7.5, 8.0], id: \.self) { Text("★ \(Format.rating($0)) and up").tag(Double?.some($0)) }
                    }
                    Picker("Length", selection: $filter.maxRuntime) {
                        Text("Any").tag(Int?.none)
                        ForEach([90, 100, 120, 150], id: \.self) { Text("Under \(Format.runtime(minutes: $0))").tag(Int?.some($0)) }
                    }
                    Picker("Added", selection: $filter.addedWithinDays) {
                        Text("Any time").tag(Int?.none)
                        Text("This week").tag(Int?.some(7))
                        Text("This month").tag(Int?.some(31))
                        Text("Last 3 months").tag(Int?.some(92))
                    }
                    if !genres.isEmpty {
                        Picker("Genre", selection: $filter.genre) {
                            Text("Any").tag(String?.none)
                            ForEach(genres, id: \.self) { Text($0).tag(String?.some($0)) }
                        }
                    }
                    Toggle("Unwatched Only", isOn: $filter.unwatchedOnly)
                }
                Section {
                    Button(saved ? "Saved to Home" : "Save as Home Row…", systemImage: saved ? "checkmark" : "house") {
                        rowName = filter.labels.first ?? filter.genre ?? "My Movies"
                        naming = true
                    }
                    .disabled(filter.isEmpty || saved)
                    Button("Clear Filters", role: .destructive) {
                        filter = SmartFilter()
                    }
                    .disabled(filter.isEmpty)
                } footer: {
                    Text("Saved rows show on Home. Reorder or hide them with Home → Edit Home.")
                }
            }
            .navigationTitle("Filters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("Name This Row", isPresented: $naming) {
                TextField("Name", text: $rowName)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    var row = filter
                    row.name = rowName.trimmingCharacters(in: .whitespaces).isEmpty ? "My Movies" : rowName
                    SavedFilters.shared.add(row)
                    saved = true
                }
            }
            .sensoryFeedback(.success, trigger: saved)
        }
    }
}

// MARK: - Cast pages

/// Everything with one actor: what's in your library first, then the rest of their work.
struct PersonView: View {
    let personID: Int
    let name: String
    let profilePath: String?
    @Query private var items: [LibraryItem]
    @State private var person: TMDBClient.Person?
    @State private var loading = true
    @State private var selectedEntry: Watchlist.Entry?
    @State private var showFullBio = false

    private var library: [LibraryItem] { items.allowedForProfile() }

    private var credits: [TMDBClient.PersonCredit] {
        var seen = Set<String>()
        return (person?.combined_credits?.cast ?? [])
            .filter { ($0.media_type == "movie" || $0.media_type == "tv") && seen.insert("\($0.media_type ?? ""):\($0.id)").inserted }
            // Talk shows and award nights pad out the list.
            .filter { !($0.media_type == "tv" && ($0.character ?? "").localizedCaseInsensitiveContains("self")) }
            .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }
    }

    private var ownedMovies: [LibraryItem] {
        let ids = Set(credits.filter(\.isMovie).map(\.id))
        return library.filter { $0.kind == .movie && $0.tmdbID.map { ids.contains($0) } == true }.oneVersionEach()
            .sorted { $0.releaseSortDate > $1.releaseSortDate }
    }

    private var ownedShows: [ShowGroup] {
        let ids = Set(credits.filter { !$0.isMovie }.map(\.id))
        let episodes = library.filter { $0.kind == .episode && $0.tmdbID.map { ids.contains($0) } == true }
        return ShowGroup.groups(from: episodes)
    }

    private var missing: [TMDBClient.PersonCredit] {
        let ownedMovieIDs = Set(library.filter { $0.kind == .movie }.compactMap(\.tmdbID))
        let ownedShowIDs = Set(library.filter { $0.kind == .episode }.compactMap(\.tmdbID))
        return credits.filter { credit in
            credit.poster_path != nil
                && !(credit.isMovie ? ownedMovieIDs.contains(credit.id) : ownedShowIDs.contains(credit.id))
        }
        .prefix(30).map { $0 }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 16) {
                    Artwork(path: person?.profile_path ?? profilePath, size: "w342", placeholderSymbol: "person.fill")
                        .frame(width: 110, height: 150)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(name).font(.title.bold())
                        if let department = person?.known_for_department { Text(department).foregroundStyle(.secondary) }
                        if let birthday = person?.birthday, let date = TMDBClient.date(birthday) {
                            Text("Born \(date.formatted(date: .long, time: .omitted))").font(.subheadline).foregroundStyle(.secondary)
                        }
                        if let place = person?.place_of_birth {
                            Text(place).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal)

                if let bio = person?.biography, !bio.isEmpty {
                    Text(bio).font(.callout).lineLimit(showFullBio ? nil : 5)
                        .onTapGesture { withAnimation { showFullBio.toggle() } }
                        .padding(.horizontal)
                }

                if !ownedMovies.isEmpty || !ownedShows.isEmpty {
                    section("In Your Library") {
                        ForEach(ownedMovies) { movie in
                            NavigationLink(value: movie) {
                                PosterCard(title: movie.title, subtitle: movie.year.map(String.init), posterPath: movie.posterPath)
                                    .frame(width: 110)
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(ownedShows) { show in
                            NavigationLink(value: show) {
                                PosterCard(title: show.title, subtitle: "\(show.episodeCount) episodes", posterPath: show.posterPath)
                                    .frame(width: 110)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !missing.isEmpty {
                    section("More with \(name.components(separatedBy: " ").first ?? name)") {
                        ForEach(missing) { credit in
                            Button { selectedEntry = entry(for: credit) } label: {
                                PosterCard(title: credit.displayTitle, subtitle: credit.year.map(String.init), posterPath: credit.poster_path)
                                    .frame(width: 110)
                                    .opacity(0.85)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if loading && person == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedEntry) { entry in NavigationStack { TMDBTitleView(entry: entry) } }
        .task(id: personID) {
            loading = true
            if let client = TMDBClient() { person = try? await client.person(id: personID) }
            loading = false
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.title3.bold()).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) { content() }.padding(.horizontal)
            }
        }
    }

    private func entry(for credit: TMDBClient.PersonCredit) -> Watchlist.Entry {
        Watchlist.Entry(kind: credit.isMovie ? .movie : .show, tmdbID: credit.id, title: credit.displayTitle, year: credit.year,
                        posterPath: credit.poster_path, backdropPath: credit.backdrop_path, overview: credit.overview, addedAt: Date())
    }
}

/// Pushes a cast page (used by CastRow).
struct PersonLink: Hashable {
    let id: Int
    let name: String
    let profilePath: String?
}

// MARK: - Duplicates

/// Films stored more than once, so space can be freed in the cloud.
struct DuplicatesView: View {
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "movie" }) private var movies: [LibraryItem]
    @Query(filter: #Predicate<LibraryItem> { $0.kindRaw == "episode" }) private var episodes: [LibraryItem]
    @Query private var sources: [SourceAccount]
    @Environment(\.modelContext) private var context

    private struct DupGroup: Identifiable {
        let id: String
        let title: String
        let posterPath: String?
        let files: [LibraryItem]
        /// Space used by every copy but the biggest.
        var spare: Int64 { files.dropFirst().reduce(0) { $0 + $1.size } }
        /// Same name and size: almost certainly the very same file stored twice.
        var identical: Bool {
            guard let first = files.first else { return false }
            return files.dropFirst().contains { $0.size == first.size && $0.fileName == first.fileName }
        }
    }

    private var groups: [DupGroup] {
        let movieGroups = Dictionary(grouping: movies, by: \.versionGroupKey)
            .filter { $0.value.count > 1 }
            .map { key, files in
                DupGroup(id: key, title: files[0].title, posterPath: files[0].posterPath, files: files.sorted { $0.size > $1.size })
            }
        let episodeGroups = Dictionary(grouping: episodes.filter { $0.season != nil && $0.episode != nil }, by: \.syncID)
            .filter { $0.value.count > 1 }
            .map { key, files in
                DupGroup(id: key, title: "\(files[0].showTitle ?? files[0].title) · \(files[0].displayTitle)",
                      posterPath: files[0].posterPath, files: files.sorted { $0.size > $1.size })
            }
        return (movieGroups + episodeGroups).sorted { $0.spare > $1.spare }
    }

    private func sourceName(_ id: UUID) -> String {
        sources.first { $0.id == id }?.name ?? "Unknown source"
    }

    var body: some View {
        let list = groups
        List {
            if !list.isEmpty {
                Section {
                    LabeledContent("Titles stored more than once", value: "\(list.count)")
                    LabeledContent("Space used by extra copies", value: Format.size(list.reduce(0) { $0 + $1.spare }))
                } footer: {
                    Text("Cinestash never deletes files from your cloud. Remove the copies you don't need in your storage's own app; they leave the library at the next scan.")
                }
            }
            ForEach(list) { group in
                Section {
                    ForEach(Array(group.files.enumerated()), id: \.element.key) { index, file in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(file.versionLabel).font(.subheadline.weight(.semibold))
                                if index == 0 { Text("Biggest").font(.caption2.bold()).foregroundStyle(.orange) }
                            }
                            Text(file.fileName).font(.caption).lineLimit(2)
                            Text(sourceName(file.sourceID)).font(.caption2).foregroundStyle(.secondary)
                        }
                        .swipeActions {
                            if file.kind == .movie {
                                Button("Not the Same Film") {
                                    file.versionGroup = "solo:" + file.key
                                    try? context.save()
                                }
                                .tint(.orange)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(group.title)
                        Spacer()
                        if group.identical { Text("Same file twice").foregroundStyle(.orange) }
                        Text("+\(Format.size(group.spare))")
                    }
                }
            }
        }
        .overlay {
            if list.isEmpty {
                ContentUnavailableView("No Duplicates", systemImage: "checkmark.seal",
                                       description: Text("Every film and episode is stored once."))
            }
        }
        .navigationTitle("Duplicates")
    }
}
