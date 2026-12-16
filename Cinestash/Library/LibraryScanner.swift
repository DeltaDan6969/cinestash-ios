import Foundation
import SwiftData

/// Walks library folders, adds new video files and fetches their metadata.
@MainActor
final class LibraryScanner: ObservableObject {
    @Published private(set) var isScanning = false
    @Published private(set) var status = ""

    private let registry: SourceRegistry
    private let context: ModelContext
    private let maxDepth = 8

    init(registry: SourceRegistry, context: ModelContext) {
        self.registry = registry
        self.context = context
    }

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

    func scanAll() {
        guard !isScanning else { return }
        isScanning = true
        Task {
            defer { isScanning = false; status = "" }
            let folders = (try? context.fetch(FetchDescriptor<LibraryFolder>())) ?? []
            for folder in folders {
                await scan(folder)
            }
            await fetchMissingMetadata()
        }
    }

    private func scan(_ folder: LibraryFolder) async {
        guard let source = try? registry.source(id: folder.sourceID) else { return }
        status = "Scanning \(folder.folderName)…"
        var found: [RemoteItem] = []
        var queue: [(String?, Int)] = [(folder.folderID.isEmpty ? nil : folder.folderID, 0)]
        while !queue.isEmpty {
            let (id, depth) = queue.removeFirst()
            guard let items = try? await source.list(folderID: id) else {
                // If the top folder can't be listed, don't wipe the library (offline, expired token…).
                if depth == 0 { return } else { continue }
            }
            for item in items {
                if item.isFolder {
                    if depth < maxDepth { queue.append((item.id, depth + 1)) }
                } else if item.isVideo, !Self.isExtra(item.name) {
                    found.append(item)
                }
            }
            status = "Scanning \(folder.folderName)… \(found.count) videos"
        }

        let folderUUID = folder.id
        let existing = (try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.folderID == folderUUID }))) ?? []
        var byKey = Dictionary(existing.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for file in found {
            let key = ProgressKey.make(sourceID: folder.sourceID, fileID: file.id)
            if byKey.removeValue(forKey: key) == nil {
                context.insert(LibraryItem(sourceID: folder.sourceID, folderID: folder.id, file: file,
                                           parsed: FileNameParser.parse(file.name)))
            }
        }
        // Whatever is left wasn't found anymore.
        for gone in byKey.values { context.delete(gone) }
        folder.lastScanned = Date()
        try? context.save()
    }

    private func fetchMissingMetadata() async {
        guard let tmdb = TMDBClient() else { return }
        let pending = (try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { !$0.metadataAttempted }))) ?? []
        var shows: [String: TMDBClient.Show?] = [:]
        for (index, item) in pending.enumerated() {
            status = "Fetching artwork \(index + 1) of \(pending.count)…"
            do {
                switch item.kind {
                case .movie:
                    if let movie = try await tmdb.searchMovie(item.title, year: item.year) {
                        item.tmdbID = movie.id
                        item.title = movie.title
                        item.overview = movie.overview
                        item.posterPath = movie.poster_path
                        item.backdropPath = movie.backdrop_path
                        if item.year == nil, let d = movie.release_date, d.count >= 4 { item.year = Int(d.prefix(4)) }
                    }
                case .episode:
                    let showName = item.showTitle ?? item.title
                    let cacheKey = showName.lowercased()
                    let show: TMDBClient.Show?
                    if let cached = shows[cacheKey] { show = cached } else {
                        show = try await tmdb.searchShow(showName, year: item.year)
                        shows[cacheKey] = show
                    }
                    if let show {
                        item.tmdbID = show.id
                        item.showTitle = show.name
                        item.title = show.name
                        item.posterPath = show.poster_path
                        item.backdropPath = show.backdrop_path
                        if let s = item.season, let e = item.episode,
                           let ep = try? await tmdb.episode(show: show.id, season: s, episode: e) {
                            item.episodeTitle = ep.name
                            item.overview = ep.overview?.isEmpty == false ? ep.overview : show.overview
                            item.stillPath = ep.still_path
                        } else {
                            item.overview = show.overview
                        }
                    }
                }
                item.metadataAttempted = true
            } catch {
                // Leave metadataAttempted false so the next scan retries (e.g. no network).
            }
            if index % 10 == 0 { try? context.save() }
        }
        try? context.save()
    }

    /// Skips samples and trailers that clutter the library.
    private static func isExtra(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("sample") || lower.contains("-trailer") || lower.hasPrefix("trailer")
    }

    /// Re-fetch artwork for everything (e.g. after entering a TMDB key).
    func refreshMetadata() {
        let all = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
        for item in all where item.tmdbID == nil { item.metadataAttempted = false }
        try? context.save()
        scanAll()
    }
}
