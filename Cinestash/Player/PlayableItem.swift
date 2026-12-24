import Foundation

/// What the user asked to play, with display info for "Continue Watching".
struct PlayableItem {
    let sourceID: UUID
    let file: RemoteItem
    let title: String
    var subtitle: String?
    var artworkPath: String?

    var progressKey: String { ProgressKey.make(sourceID: sourceID, fileID: file.id) }
}

/// Everything a player needs beyond the URL: what comes next, subtitles, lookups.
struct PlayerSession {
    let item: PlayableItem
    let next: PlayableItem?
    let isEpisode: Bool
    /// Where audio/subtitle choices are remembered: the show for episodes, the movie otherwise.
    let memoryKey: String
    let sidecarSubtitles: [RemoteItem]
    let movieTMDB: Int?
    let showTMDB: Int?
    let season: Int?
    let episode: Int?
    /// Movies: something to watch next from the library (shown during the end credits).
    var suggestion: PlayableItem? = nil
    /// Why it's suggested ("Next in The Dark Knight Collection").
    var suggestionReason: String? = nil

    var searchTitle: String { item.title }
}

/// Remembers the audio and subtitle track names chosen per show or movie.
enum TrackMemory {
    private static let key = "trackMemory"

    static func load(_ id: String) -> (audio: String?, subtitle: String?) {
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        return (all[id]?["audio"], all[id]?["subtitle"])
    }

    static func save(_ id: String, audio: String? = nil, subtitle: String? = nil) {
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: [String: String]] ?? [:]
        var entry = all[id] ?? [:]
        if let audio { entry["audio"] = audio }
        if let subtitle { entry["subtitle"] = subtitle }
        all[id] = entry
        UserDefaults.standard.set(all, forKey: key)
    }
}
