import Foundation
import SwiftData

// Shared by the iPhone, iPad and Apple TV apps.

/// Fast lookups of watch progress by library key.
struct WatchIndex {
    let byKey: [String: PlaybackProgress]

    init(_ progress: [PlaybackProgress]) {
        byKey = Dictionary(progress.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    func progress(_ item: LibraryItem) -> PlaybackProgress? { byKey[item.key] }
    func isWatched(_ item: LibraryItem) -> Bool { byKey[item.key]?.isWatched == true }
    func inProgress(_ item: LibraryItem) -> PlaybackProgress? {
        guard let p = byKey[item.key], p.isInProgress, !p.isWatched else { return nil }
        return p
    }
    func unwatchedCount(_ episodes: [LibraryItem]) -> Int { episodes.filter { !isWatched($0) }.count }

    /// The episode to play next: one already started, else the one after the last
    /// watched, else the first unwatched.
    func upNext(_ episodes: [LibraryItem]) -> LibraryItem? {
        let ordered = episodes.sortedByEpisode()
        if let started = ordered.filter({ inProgress($0) != nil })
            .max(by: { (byKey[$0.key]?.updatedAt ?? .distantPast) < (byKey[$1.key]?.updatedAt ?? .distantPast) }) {
            return started
        }
        if let lastWatched = ordered.lastIndex(where: isWatched), lastWatched + 1 < ordered.count {
            return ordered[(lastWatched + 1)...].first { !isWatched($0) } ?? ordered[lastWatched + 1]
        }
        return ordered.first { !isWatched($0) }
    }
}

extension Array where Element == LibraryItem {
    func sortedByEpisode() -> [LibraryItem] {
        sorted { ($0.season ?? 0, $0.episode ?? 0, $0.fileName) < ($1.season ?? 0, $1.episode ?? 0, $1.fileName) }
    }
}

enum Format {
    static func runtime(minutes: Int) -> String {
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    static func remaining(seconds: Double) -> String {
        let minutes = Int(seconds / 60)
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m left" : "\(max(1, minutes))m left"
    }

    static func rating(_ value: Double) -> String { String(format: "%.1f", value) }

    /// "2h 10m" from seconds.
    static func duration(_ seconds: Double) -> String { runtime(minutes: Int((seconds / 60).rounded())) }
}

extension LibraryItem {
    /// "2024 · 2h 10m · ★ 7.8"
    var infoLine: String {
        var parts: [String] = []
        if let year { parts.append(String(year)) }
        if let runtime, runtime > 0 { parts.append(Format.runtime(minutes: runtime)) }
        if let rating { parts.append("★ " + Format.rating(rating)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Several files of the same movie

extension LibraryItem {
    /// Files of the same movie (a 4K and an HD copy…) share their TMDB match.
    var versionGroupKey: String {
        if let versionGroup, !versionGroup.isEmpty { return versionGroup }
        guard kind == .movie, let tmdbID else { return key }
        return "tmdb:\(tmdbID)"
    }
}

extension Array where Element == LibraryItem {
    /// One entry per movie when the library holds several files of it (keeps the first one seen).
    func oneVersionEach() -> [LibraryItem] {
        var seen = Set<String>()
        return filter { seen.insert($0.versionGroupKey).inserted }
    }
}

/// Posters the user picked instead of TMDB's default, kept across library refreshes.
enum ArtworkOverrides {
    private static let key = "posterOverrides"

    private static var all: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// "m:603" for a movie, "s:1399" for a show (its episodes share the show's TMDB id).
    static func id(for item: LibraryItem) -> String? {
        guard let tmdb = item.tmdbID else { return nil }
        return (item.kind == .movie ? "m:" : "s:") + String(tmdb)
    }

    static func poster(for item: LibraryItem) -> String? { id(for: item).flatMap { all[$0] } }

    static func set(_ path: String?, for item: LibraryItem) {
        guard let id = id(for: item) else { return }
        all[id] = path
    }
}

extension LibraryItem {
    func playable() -> PlayableItem {
        PlayableItem(sourceID: sourceID, file: remoteItem,
                     title: kind == .episode ? (showTitle ?? title) : title,
                     subtitle: kind == .episode ? displayTitle : year.map(String.init),
                     artworkPath: posterPath)
    }
}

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
