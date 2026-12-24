import Foundation

/// Values injected from Config/Secrets.xcconfig through Info.plist.
enum AppConfig {
    private static func value(_ key: String) -> String? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: key) as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unset build variable can come through literally as "$(NAME)".
        if trimmed.isEmpty || trimmed.hasPrefix("$(") { return nil }
        return trimmed
    }

    static var googleClientID: String? { value("CinestashGoogleClientID") }
    static var dropboxAppKey: String? { value("CinestashDropboxAppKey") }
    static var microsoftClientID: String? { value("CinestashMicrosoftClientID") }
    static var boxClientID: String? { value("CinestashBoxClientID") }
    static var boxClientSecret: String? { value("CinestashBoxClientSecret") }
    static var bundledTMDBKey: String? { value("CinestashTMDBKey") }

    static var traktClientID: String? { value("CinestashTraktClientID") }
    static var traktClientSecret: String? { value("CinestashTraktClientSecret") }
    static var appGroup: String? { value("CinestashAppGroup") }
    static var privacyPolicyURL: URL? { value("CinestashPrivacyURL").flatMap(URL.init(string:)) }

    /// OpenSubtitles API key: typed in Settings, or bundled at build time.
    static var openSubtitlesKey: String? {
        let user = UserDefaults.standard.string(forKey: SettingsKeys.openSubtitlesKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let user, !user.isEmpty { return user }
        return value("CinestashOpenSubtitlesKey")
    }

    /// OMDb key for IMDb, Rotten Tomatoes and Metacritic scores: typed in Settings, or bundled.
    static var omdbKey: String? {
        let user = UserDefaults.standard.string(forKey: SettingsKeys.omdbKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let user, !user.isEmpty { return user }
        return value("CinestashOMDbKey")
    }

    static var bundleID: String { Bundle.main.bundleIdentifier ?? "com.example.cinestash" }

    /// The key the user typed in Settings wins over the bundled one.
    static var tmdbKey: String? {
        let user = UserDefaults.standard.string(forKey: SettingsKeys.tmdbKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let user, !user.isEmpty { return user }
        return bundledTMDBKey
    }
}

enum SettingsKeys {
    static let tmdbKey = "tmdbKey"
    static let enginePreference = "enginePreference"
    static let appleRemux = "appleRemux"
    /// Turn the screen up to full brightness while HDR or Dolby Vision video plays.
    static let hdrFullBrightness = "hdrFullBrightness"
    /// Play MKV files with Cinestash's own engine (hardware decoding, Dolby Vision, Atmos).
    static let cinestashPlayer = "cinestashPlayer"
    /// Show the Cinestash Player's loading details and log over the picture.
    static let playerDebugInfo = "showPlaybackDetails"
    /// Night mode: evens out loud and quiet parts and lifts dialogue.
    static let nightMode = "nightMode"
    static let homeSort = "homeSort"
    static let openSubtitlesKey = "openSubtitlesKey"
    static let openSubtitlesUser = "openSubtitlesUser"
    static let subtitleLanguages = "subtitleLanguages"
    static let subtitleScale = "subtitleScale"
    /// Draw styled (ASS) subtitles the way the file says, not in the user's subtitle style.
    static let styledSubtitles = "styledSubtitles"
    static let autoPlayNext = "autoPlayNext"
    static let skipIntroSeconds = "skipIntroSeconds"
    static let iCloudSync = "iCloudSync"
    static let appLock = "appLock"
    static let notifyNewVideos = "notifyNewVideos"
    static let autoDeleteWatched = "autoDeleteWatched"
    /// Most space downloads may use, in GB (0 = no limit).
    static let downloadLimitGB = "downloadLimitGB"
    static let backgroundRefresh = "backgroundRefresh"
    static let omdbKey = "omdbKey"
}
