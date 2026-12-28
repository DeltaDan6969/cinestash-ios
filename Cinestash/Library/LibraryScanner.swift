import Foundation
import SwiftData

/// Walks library folders, adds new video files and fetches their artwork.
///
/// Network work (listing folders, TMDB lookups) happens first; results are
/// written to the database in batches so the UI isn't redrawn for every file.
@MainActor
final class LibraryScanner: ObservableObject {
    @Published private(set) var isScanning = false
    @Published private(set) var status = ""
    /// Shown after a scan: what it found, or something that needs the user's attention.
    @Published private(set) var notice: ScanNotice?

    private let registry: SourceRegistry
    private let context: ModelContext
    private let maxDepth = 8
    /// Bump when the artwork lookup starts filling new fields, so existing items get them too.
    /// 5: fetch again the movie details (franchise collection, genres, runtime) that an earlier
    /// failed lookup left out.
    static let metadataVersion = 6
    private var scanTask: Task<Void, Never>?
    /// True while the running task lists folders (not just fetching artwork).
    private var runningFullScan = false
    /// A rescan asked for while a full scan was already running: run it once that one ends,
    /// so a file added part-way through is still picked up.
    private var rescanRequested = false

    init(registry: SourceRegistry, context: ModelContext) {
        self.registry = registry
        self.context = context
    }

    // MARK: Folders

    func addFolder(sourceID: UUID, folderID: String?, name: String) {
        let id = folderID ?? ""
        let existing = (try? context.fetch(FetchDescriptor<LibraryFolder>())) ?? []
        guard !existing.contains(where: { $0.sourceID == sourceID && $0.folderID == id }) else { return }
        context.insert(LibraryFolder(sourceID: sourceID, folderID: id, folderName: name))
        try? context.save()
        scanAll()
    }

    func removeFolder(_ folder: LibraryFolder) {
        let fid = folder.id
        try? context.delete(model: LibraryItem.self, where: #Predicate<LibraryItem> { $0.folderID == fid })
        context.delete(folder)
        try? context.save()
    }

    // MARK: Scanning

    /// Scans on launch / when returning to the app, but only if it's been a while.
    /// Folders from the Files app are read on the phone, so they're checked again after 10 minutes;
    /// cloud sources only after `interval`.
    func scanIfStale(olderThan interval: TimeInterval = 6 * 3600) {
        let folders = (try? context.fetch(FetchDescriptor<LibraryFolder>())) ?? []
        let filesSources = Set(((try? context.fetch(FetchDescriptor<SourceAccount>())) ?? []).filter { $0.kind == .files }.map(\.id))
        let stale = folders.contains { folder in
            let limit = filesSources.contains(folder.sourceID) ? min(interval, 10 * 60) : interval
            return (folder.lastScanned ?? .distantPast).timeIntervalSinceNow < -limit
        }
        if stale { scanAll() } else { fetchArtworkOnly() }
    }

    func scanAll() {
        if isScanning {
            if runningFullScan {
                rescanRequested = true
                return
            }
            // Only artwork was being fetched: stop that and look at the folders now (the scan fetches artwork after).
            let previous = scanTask
            previous?.cancel()
            scanTask = Task {
                await previous?.value
                await self.startFullScan()
            }
            return
        }
        Task { await startFullScan() }
    }

    private func startFullScan() async {
        isScanning = true
        runningFullScan = true
        notice = nil
        let task = Task { await runFullScan() }
        scanTask = task
        await task.value
        runningFullScan = false
        finish()
        if rescanRequested {
            rescanRequested = false
            scanAll()
        }
    }

    /// Used by background refresh: scans everything and returns the videos that are new.
    func backgroundRefresh() async -> [LibraryItem] {
        guard !isScanning else { return [] }
        let before = Set(((try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []).map(\.key))
        isScanning = true
        runningFullScan = true
        notice = nil
        let task = Task { await runFullScan() }
        scanTask = task
        await task.value
        runningFullScan = false
        finish()
        return ((try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []).filter { !before.contains($0.key) }
    }

    private func runFullScan() async {
        do {   // (scope only)
            let folders = (try? context.fetch(FetchDescriptor<LibraryFolder>())) ?? []
            let started = Date()
            var added = 0
            var scanned = 0
            for folder in folders {
                if Task.isCancelled { break }
                if let count = await scan(folder) {
                    added += count
                    scanned += 1
                }
            }
            if notice == nil && scanned > 0 {
                let seconds = Int(Date().timeIntervalSince(started).rounded())
                let took = seconds < 60 ? "\(max(1, seconds)) s" : "\(seconds / 60) min \(seconds % 60) s"
                let total = (try? context.fetchCount(FetchDescriptor<LibraryItem>())) ?? 0
                let checked = scanned == 1
                    ? String(localized: "1 folder checked in \(took)")
                    : String(localized: "\(scanned) folders checked in \(took)")
                let inLibrary = total == 1
                    ? String(localized: "1 video in your library")
                    : String(localized: "\(total.formatted()) videos in your library")
                let detail = "\(checked) · \(inLibrary)"
                notice = added > 0
                    ? ScanNotice(.added, added == 1 ? String(localized: "1 new video added")
                                                    : String(localized: "\(added.formatted()) new videos added"), detail)
                    : ScanNotice(.upToDate, String(localized: "Library up to date"), detail)
            }
            if !Task.isCancelled { await fetchMissingMetadata() }
        }
    }

    /// Only looks up artwork for items that don't have it yet (no folder listing).
    func fetchArtworkOnly() {
        guard !isScanning else { return }
        isScanning = true
        notice = nil
        scanTask = Task {
            await fetchMissingMetadata()
            finish()
        }
    }

    /// Hides the last scan's message (the close button on the card).
    func dismissNotice() { notice = nil }

    func cancel() {
        scanTask?.cancel()
        status = "Stopping…"
    }

    private func finish() {
        try? context.save()
        isScanning = false
        status = ""
        scanTask = nil
    }

    /// Scans one library folder. New videos are saved as they're found (every 25),
    /// so a long scan that is stopped or interrupted keeps what it found.
    /// Returns how many new videos were added, or nil if the folder couldn't be scanned.
    @discardableResult
    private func scan(_ folder: LibraryFolder) async -> Int? {
        let folderName = folder.folderName
        guard let source = try? registry.source(id: folder.sourceID) else {
            notice = ScanNotice(.problem, String(localized: "“\(folderName)” can't be scanned"),
                                String(localized: "Its source was removed. Remove this folder in Sources and add it again."))
            return nil
        }
        // "MEGA · Movies" so it's clear which storage is being read.
        let sourceUUIDForName = folder.sourceID
        let sourceName = (try? context.fetch(FetchDescriptor<SourceAccount>(
            predicate: #Predicate<SourceAccount> { $0.id == sourceUUIDForName })))?.first?.name
        let label = sourceName.map { "\($0) · \(folderName)" } ?? folderName
        status = String(localized: "Scanning \(label)…")

        let folderUUID = folder.id
        let sourceUUID = folder.sourceID
        // Items already in this folder (to update or remove), and every key this source
        // already has in any folder (so overlapping folders never insert duplicates).
        let mine = (try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.folderID == folderUUID }))) ?? []
        let inFolder = Dictionary(mine.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var knownKeys = Set(((try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.sourceID == sourceUUID }))) ?? []).map(\.key))

        var seenKeys = Set<String>()
        var visited = Set<String>()
        var hadErrors = false
        var foldersListed = 0
        var videosFound = 0
        var added = 0
        var unsaved = 0
        var queue: [(String?, Int)] = [(folder.folderID.isEmpty ? nil : folder.folderID, 0)]

        func save() -> Bool {
            guard context.hasChanges else { return true }
            do {
                try context.save()
                return true
            } catch {
                context.rollback()
                notice = ScanNotice(.problem, String(localized: "Couldn't save videos from “\(folderName)”"), error.localizedDescription)
                return false
            }
        }

        // Several folders are listed at once (cloud listings are mostly waiting on the network).
        let width = 4
        while !queue.isEmpty {
            if Task.isCancelled {
                _ = save()
                return added
            }
            var batch: [(String?, Int)] = []
            while batch.count < width, !queue.isEmpty {
                let next = queue.removeFirst()
                if let id = next.0 {
                    guard !visited.contains(id) else { continue }   // guards against loops/symlinks
                    visited.insert(id)
                }
                batch.append(next)
            }
            guard !batch.isEmpty else { continue }
            let listings: [(index: Int, items: [RemoteItem]?, error: Error?)] = await withTaskGroup(
                of: (Int, [RemoteItem]?, Error?).self
            ) { group in
                for (index, entry) in batch.enumerated() {
                    let folderID = entry.0
                    group.addTask {
                        do { return (index, try await source.list(folderID: folderID), nil) }
                        catch { return (index, nil, error) }
                    }
                }
                var results: [(index: Int, items: [RemoteItem]?, error: Error?)] = []
                for await result in group { results.append((index: result.0, items: result.1, error: result.2)) }
                return results.sorted { $0.index < $1.index }
            }
            for listing in listings {
                let depth = batch[listing.index].1
                guard let items = listing.items else {
                    // Offline, expired sign-in… keep what's in the library.
                    if depth == 0 {
                        notice = ScanNotice(.problem, String(localized: "Couldn't open “\(folderName)”"),
                                            listing.error?.localizedDescription ?? String(localized: "Check your connection and sign-in, then try again."))
                        return nil
                    }
                    hadErrors = true
                    continue
                }
                foldersListed += 1
                var videosHere: [RemoteItem] = []
                var subtitlesHere: [RemoteItem] = []
                for item in items {
                    if item.isFolder {
                        if depth < maxDepth { queue.append((item.id, depth + 1)) }
                    } else if item.isVideo, !Self.isExtra(item.name) {
                        videosHere.append(item)
                    } else if VideoFormats.isSubtitle(item.name) {
                        subtitlesHere.append(item)
                    }
                }

                for video in videosHere {
                    let key = ProgressKey.make(sourceID: sourceUUID, fileID: video.id)
                    // The same file can be listed twice (shortcuts, shared folders…).
                    guard seenKeys.insert(key).inserted else { continue }
                    videosFound += 1
                    // Pair subtitles: same base name ("Movie.2020.en.srt" → "Movie.2020.mkv"),
                    // or every subtitle when the folder holds a single video.
                    let base = (video.name as NSString).deletingPathExtension.lowercased()
                    let subs = subtitlesHere.filter { videosHere.count == 1 || $0.name.lowercased().hasPrefix(base) }
                    if let existing = inFolder[key] {
                        if existing.subtitleFiles != subs { existing.subtitleFiles = subs }
                    } else if !knownKeys.contains(key) {
                        let item = LibraryItem(sourceID: sourceUUID, folderID: folderUUID, file: video,
                                               parsed: FileNameParser.parse(video.name))
                        item.subtitleFiles = subs
                        context.insert(item)
                        knownKeys.insert(key)
                        added += 1
                        unsaved += 1
                    }
                }
                if unsaved >= 25 {
                    if !save() { return nil }
                    unsaved = 0
                }
                status = String(localized: "Scanning \(label)… \(foldersListed) folders, \(videosFound) videos, \(added) new")
            }
        }

        // Only remove missing files when every subfolder was read successfully.
        if !hadErrors {
            for (key, item) in inFolder where !seenKeys.contains(key) { context.delete(item) }
        }
        folder.lastScanned = Date()
        return save() ? added : nil
    }

    // MARK: Artwork

    private struct MetadataUpdate {
        var tmdbID: Int?
        var title: String?
        var showTitle: String?
        var year: Int?
        var overview: String?
        var posterPath: String?
        var backdropPath: String?
        var episodeTitle: String?
        var stillPath: String?
        var releaseDate: Date?
        var genres: String?
        var runtime: Int?
        var rating: Double?
        var collection: TMDBClient.CollectionRef?
        var cast: String?
        /// Age rating, tagged with its country ("GB:15", "US:TV-MA").
        var certification: String?
        /// False when the details lookup (collection, genres, runtime, cast) failed: what the item
        /// already has is kept, and it's tried again on the next scan.
        var hasDetails = true
    }

    private func fetchMissingMetadata() async {
        guard let tmdb = TMDBClient() else {
            let missing = (try? context.fetchCount(FetchDescriptor<LibraryItem>(
                predicate: #Predicate<LibraryItem> { $0.tmdbID == nil }))) ?? 0
            if missing > 0 {
                notice = ScanNotice(.info, String(localized: "Posters are off"), String(localized: "Add your free TMDB API key in Settings to get artwork and descriptions."))
            }
            return
        }
        let version = Self.metadataVersion
        let pending = ((try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []).filter {
            !$0.metadataAttempted || ($0.metadataVersion ?? 0) < version
        }
        guard !pending.isEmpty else { return }

        var shows: [String: TMDBClient.Show?] = [:]
        var showDetails: [Int: TMDBClient.ShowDetails] = [:]
        var seasons: [String: [Int: TMDBClient.Episode]] = [:]
        var batch: [(LibraryItem, MetadataUpdate?)] = []
        var failures = 0

        itemLoop: for (index, item) in pending.enumerated() {
            if Task.isCancelled { break }
            status = String(localized: "Fetching artwork \(index + 1) of \(pending.count)…")
            let locked = item.matchLocked == true && item.tmdbID != nil
            do {
                var update: MetadataUpdate?
                switch item.kind {
                case .movie:
                    let found: TMDBClient.Movie?
                    if locked, let id = item.tmdbID {
                        found = try await tmdb.movie(id: id)
                    } else {
                        found = try await tmdb.searchMovie(item.title, year: item.year)
                    }
                    if let movie = found {
                        var year = item.year
                        if let d = movie.release_date, d.count >= 4, locked || year == nil { year = Int(d.prefix(4)) }
                        var u = MetadataUpdate(tmdbID: movie.id, title: movie.title, year: year,
                                               overview: movie.overview, posterPath: movie.poster_path,
                                               backdropPath: movie.backdrop_path,
                                               releaseDate: TMDBClient.date(movie.release_date))
                        var details = try? await tmdb.movieDetails(id: movie.id, credits: true)
                        if details == nil {
                            // One more try: a single failed lookup used to wipe the movie's collection.
                            try? await Task.sleep(nanoseconds: 800_000_000)
                            details = try? await tmdb.movieDetails(id: movie.id, credits: true)
                        }
                        u.hasDetails = details != nil
                        if let details {
                            u.cast = Self.castNames(details.credits)
                            u.genres = details.genres?.map(\.name).joined(separator: ", ")
                            u.runtime = details.runtime.flatMap { $0 > 0 ? $0 : nil }
                            u.rating = details.vote_average.flatMap { $0 > 0 ? $0 : nil }
                            u.collection = details.belongs_to_collection
                            u.certification = TMDBClient.certification(details)
                        }
                        update = u
                    }
                case .episode:
                    let showName = item.showTitle ?? item.title
                    let cacheKey = locked ? "id:\(item.tmdbID!)" : showName.lowercased()
                    let show: TMDBClient.Show?
                    if let cached = shows[cacheKey] {
                        show = cached
                    } else if locked, let id = item.tmdbID {
                        show = try await tmdb.show(id: id)
                        shows[cacheKey] = show
                    } else {
                        show = try await tmdb.searchShow(showName, year: item.year)
                        shows[cacheKey] = show
                    }
                    if let show {
                        var u = MetadataUpdate(tmdbID: show.id, title: show.name, showTitle: show.name,
                                               overview: show.overview, posterPath: show.poster_path,
                                               backdropPath: show.backdrop_path,
                                               releaseDate: TMDBClient.date(show.first_air_date))
                        if showDetails[show.id] == nil, let d = try? await tmdb.showDetails(id: show.id, credits: true) {
                            showDetails[show.id] = d
                        }
                        if let d = showDetails[show.id] {
                            u.genres = d.genres?.map(\.name).joined(separator: ", ")
                            u.runtime = d.episode_run_time?.first
                            u.cast = Self.castNames(d.credits)
                            u.rating = d.vote_average.flatMap { $0 > 0 ? $0 : nil }
                            u.certification = TMDBClient.certification(d)
                        }
                        if let s = item.season, let e = item.episode {
                            // One request per season instead of one per episode.
                            let seasonKey = "\(show.id)-\(s)"
                            if seasons[seasonKey] == nil {
                                let episodes = (try? await tmdb.season(show: show.id, season: s)) ?? []
                                seasons[seasonKey] = Dictionary(episodes.map { ($0.episode_number, $0) },
                                                                uniquingKeysWith: { a, _ in a })
                            }
                            if let ep = seasons[seasonKey]?[e] {
                                u.episodeTitle = ep.name
                                if let o = ep.overview, !o.isEmpty { u.overview = o }
                                u.stillPath = ep.still_path
                                if let aired = TMDBClient.date(ep.air_date) { u.releaseDate = aired }
                            }
                        }
                        update = u
                    }
                }
                batch.append((item, update))
            } catch {
                // Leave it for next time (network error, rate limit…).
                failures += 1
                if case SourceError.http(let code, _) = error, code == 401 {
                    notice = ScanNotice(.problem, String(localized: "TMDB didn't accept the API key"), String(localized: "Check the key in Settings."))
                    break itemLoop
                }
            }
            if batch.count >= 25 {
                apply(batch)
                batch.removeAll()
            }
        }
        apply(batch)
        if failures > 0 && notice == nil {
            notice = ScanNotice(.info, String(localized: "Some artwork is still missing"), String(localized: "Cinestash will try again on the next scan."))
        }
    }

    private static func castNames(_ credits: TMDBClient.Credits?) -> String? {
        guard let cast = credits?.cast, !cast.isEmpty else { return nil }
        return cast.prefix(12).map(\.name).joined(separator: ", ")
    }

    /// Applies updates and saves once, so the library redraws once per batch.
    private func apply(_ batch: [(LibraryItem, MetadataUpdate?)]) {
        guard !batch.isEmpty else { return }
        for (item, update) in batch {
            item.metadataAttempted = true
            // Missing details are fetched again next time.
            if update?.hasDetails ?? true { item.metadataVersion = Self.metadataVersion }
            guard let u = update else { continue }
            let sameMovie = item.tmdbID == u.tmdbID
            item.tmdbID = u.tmdbID
            if let t = u.title { item.title = t }
            if let t = u.showTitle { item.showTitle = t }
            if let y = u.year { item.year = y }
            item.overview = u.overview
            item.posterPath = ArtworkOverrides.poster(for: item) ?? u.posterPath
            // Titles, years and descriptions the user typed in win over TMDB's.
            DetailOverrides.apply(to: item)
            item.backdropPath = u.backdropPath
            item.episodeTitle = u.episodeTitle
            item.stillPath = u.stillPath
            item.releaseDate = u.releaseDate
            // Keep what this movie already had when its details couldn't be fetched this time.
            if !u.hasDetails && sameMovie { continue }
            item.genres = u.genres
            item.runtime = u.runtime
            item.cast = u.cast
            item.rating = u.rating
            item.collectionID = u.collection?.id
            item.collectionName = u.collection?.name
            item.collectionPosterPath = u.collection?.poster_path
            item.collectionBackdropPath = u.collection?.backdrop_path
            item.certification = u.certification
        }
        try? context.save()
    }

    // MARK: Fix Match

    /// Points a movie at the TMDB entry the user picked and refreshes its info.
    func fixMatch(movie item: LibraryItem, tmdbID: Int) {
        lockMatch([item], tmdbID: tmdbID)
    }

    /// Points every episode of a show at the TMDB show the user picked.
    func fixMatch(showGroupKey: String, tmdbID: Int) {
        let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? [])
            .filter { $0.showGroupKey == showGroupKey }
        lockMatch(episodes, tmdbID: tmdbID)
    }

    private func lockMatch(_ items: [LibraryItem], tmdbID: Int) {
        for item in items {
            item.tmdbID = tmdbID
            item.matchLocked = true
            item.metadataAttempted = false
        }
        try? context.save()
        Task {
            if isScanning { cancel() }
            while isScanning { try? await Task.sleep(nanoseconds: 200_000_000) }
            fetchArtworkOnly()
        }
    }

    /// Skips samples and trailers that clutter the library.
    private static func isExtra(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("sample") || lower.contains("-trailer") || lower.hasPrefix("trailer")
    }

    /// Re-fetch artwork for everything still missing it (e.g. after entering a TMDB key).
    func refreshMetadata() {
        if isScanning { cancel() }
        let all = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
        for item in all where item.tmdbID == nil && item.matchLocked != true { item.metadataAttempted = false }
        try? context.save()
        Task {
            // Let a cancelled scan wind down first.
            while isScanning { try? await Task.sleep(nanoseconds: 200_000_000) }
            fetchArtworkOnly()
        }
    }
}

/// What the last scan found, for the status card on Home and in Sources.
struct ScanNotice: Equatable, Identifiable {
    enum Kind { case added, upToDate, info, problem }
    let id = UUID()
    let kind: Kind
    let title: String
    let detail: String

    init(_ kind: Kind, _ title: String, _ detail: String) {
        self.kind = kind
        self.title = title
        self.detail = detail
    }

    /// Good news clears itself after a few seconds; problems stay until closed.
    var clearsItself: Bool { kind == .added || kind == .upToDate }
}
