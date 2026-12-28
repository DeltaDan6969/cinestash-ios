import Foundation
import SwiftData

enum SourceKind: String, Codable, CaseIterable, Identifiable {
    case files, googleDrive, dropbox, oneDrive, box, mega, s3, webDAV, smb, jellyfin, plex
    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return String(localized: "Files & iCloud Drive")
        case .googleDrive: return "Google Drive"
        case .dropbox: return "Dropbox"
        case .oneDrive: return "OneDrive"
        case .box: return "Box"
        case .mega: return "MEGA"
        case .s3: return "S3-compatible storage"
        case .webDAV: return "WebDAV"
        case .smb: return String(localized: "Network drive (SMB)")
        case .jellyfin: return "Jellyfin"
        case .plex: return "Plex"
        }
    }

    var symbol: String {
        switch self {
        case .files: return "folder.fill"
        case .googleDrive: return "triangle.fill"
        case .dropbox: return "shippingbox.fill"
        case .oneDrive: return "cloud.fill"
        case .box: return "archivebox.fill"
        case .mega: return "lock.icloud.fill"
        case .s3: return "cylinder.split.1x2.fill"
        case .webDAV: return "server.rack"
        case .smb: return "externaldrive.connected.to.line.below.fill"
        case .jellyfin: return "play.square.stack.fill"
        case .plex: return "play.rectangle.on.rectangle.fill"
        }
    }

    /// Nil when the provider can be used; otherwise why not (developer detail, shown in the info pop-up).
    var unavailableReason: String? {
        switch self {
        case .files, .webDAV, .mega, .s3, .smb, .jellyfin, .plex: return nil
        case .box:
            return AppConfig.boxClientID == nil || AppConfig.boxClientSecret == nil
                ? "Add BOX_CLIENT_ID and BOX_CLIENT_SECRET to Config/Secrets.xcconfig." : nil
        case .googleDrive: return AppConfig.googleClientID == nil ? "Add GOOGLE_CLIENT_ID to Config/Secrets.xcconfig." : nil
        case .dropbox: return AppConfig.dropboxAppKey == nil ? "Add DROPBOX_APP_KEY to Config/Secrets.xcconfig." : nil
        case .oneDrive: return AppConfig.microsoftClientID == nil ? "Add MICROSOFT_CLIENT_ID to Config/Secrets.xcconfig." : nil
        }
    }

    /// Where the app developer registers Cinestash with this provider.
    var developerConsole: (title: String, url: URL)? {
        switch self {
        case .googleDrive: return ("Google Cloud Console", URL(string: "https://console.cloud.google.com/apis/credentials")!)
        case .dropbox: return ("Dropbox App Console", URL(string: "https://www.dropbox.com/developers/apps")!)
        case .oneDrive: return ("Microsoft Entra app registrations", URL(string: "https://entra.microsoft.com/")!)
        case .box: return ("Box Developer Console", URL(string: "https://app.box.com/developers/console")!)
        default: return nil
        }
    }

    /// The provider's own app, which can add itself to the Files app (a no-setup alternative).
    var filesAppAlternative: String? {
        switch self {
        case .googleDrive: return "Google Drive"
        case .dropbox: return "Dropbox"
        case .oneDrive: return "OneDrive"
        case .box: return "Box"
        default: return nil
        }
    }
}

/// Non-secret per-account settings. Secrets (tokens, passwords) live in the Keychain.
struct SourceConfig: Codable {
    var bookmark: Data?
    var webDAVURL: String?
    /// Network drive or media server address.
    var serverURL: String?
    /// WebDAV user name, S3 access key ID or MEGA e-mail.
    var username: String?
    var s3Endpoint: String?
    var s3Region: String?
    var s3Bucket: String?
    var s3Prefix: String?
    var s3PathStyle: Bool?
}

@Model
final class SourceAccount {
    @Attribute(.unique) var id: UUID
    var kindRaw: String
    var name: String
    var detail: String
    var configData: Data
    var createdAt: Date

    init(kind: SourceKind, name: String, detail: String = "", config: SourceConfig = SourceConfig()) {
        self.id = UUID()
        self.kindRaw = kind.rawValue
        self.name = name
        self.detail = detail
        self.configData = (try? JSONEncoder().encode(config)) ?? Data()
        self.createdAt = Date()
    }

    var kind: SourceKind { SourceKind(rawValue: kindRaw) ?? .files }

    var config: SourceConfig {
        get { (try? JSONDecoder().decode(SourceConfig.self, from: configData)) ?? SourceConfig() }
        set { configData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }
}

/// A folder the user added to the library; it gets scanned recursively.
@Model
final class LibraryFolder {
    @Attribute(.unique) var id: UUID
    var sourceID: UUID
    var folderID: String
    var folderName: String
    var lastScanned: Date?

    init(sourceID: UUID, folderID: String, folderName: String) {
        self.id = UUID()
        self.sourceID = sourceID
        self.folderID = folderID
        self.folderName = folderName
    }
}

enum LibraryKind: String, Codable { case movie, episode }

@Model
final class LibraryItem {
    @Attribute(.unique) var key: String
    var sourceID: UUID
    var folderID: UUID
    var fileID: String
    var fileName: String
    var size: Int64
    var kindRaw: String
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var showTitle: String?

    var tmdbID: Int?
    var overview: String?
    var posterPath: String?
    var backdropPath: String?
    var episodeTitle: String?
    var stillPath: String?
    var metadataAttempted: Bool
    var addedAt: Date
    /// Movie release date or episode air date, from TMDB.
    var releaseDate: Date?
    /// Which version of the artwork lookup filled this item (lets new fields be backfilled).
    var metadataVersion: Int?
    /// Comma-separated genre names from TMDB.
    var genres: String?
    /// Runtime in minutes (movies) or typical episode length (shows).
    var runtime: Int?
    /// TMDB average vote, 0–10.
    var rating: Double?
    var collectionID: Int?
    var collectionName: String?
    var collectionPosterPath: String?
    var collectionBackdropPath: String?
    /// Set when the user picked the match by hand; automatic lookups leave it alone.
    var matchLocked: Bool?
    /// Subtitle files found next to the video (JSON-encoded [RemoteItem]).
    var subtitleData: Data?
    /// Comma-separated names of the main cast, from TMDB (for search).
    var cast: String?
    /// Age rating with its country ("GB:15", "US:PG-13"), for Kids profiles.
    var certification: String?
    /// Set when the user merged this file with another film's versions, or split it off
    /// ("solo:…"). Overrides the automatic grouping by TMDB match.
    var versionGroup: String?

    init(sourceID: UUID, folderID: UUID, file: RemoteItem, parsed: ParsedName) {
        self.key = ProgressKey.make(sourceID: sourceID, fileID: file.id)
        self.sourceID = sourceID
        self.folderID = folderID
        self.fileID = file.id
        self.fileName = file.name
        self.size = file.size ?? 0
        self.kindRaw = parsed.kind.rawValue
        self.title = parsed.title
        self.year = parsed.year
        self.season = parsed.season
        self.episode = parsed.episode
        self.showTitle = parsed.kind == .episode ? parsed.title : nil
        self.metadataAttempted = false
        self.addedAt = Date()
    }

    var kind: LibraryKind { LibraryKind(rawValue: kindRaw) ?? .movie }

    /// Groups episodes of the same show.
    /// Release date for sorting; falls back to 1 January of the year from the file name.
    var releaseSortDate: Date {
        if let releaseDate { return releaseDate }
        if let year, let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: 1, day: 1)) {
            return date
        }
        return .distantPast
    }

    var subtitleFiles: [RemoteItem] {
        get { subtitleData.flatMap { try? JSONDecoder().decode([RemoteItem].self, from: $0) } ?? [] }
        set { subtitleData = newValue.isEmpty ? nil : try? JSONEncoder().encode(newValue) }
    }

    /// Identifies the same movie/episode across devices (source IDs differ per device).
    var syncID: String {
        if kind == .movie, let tmdbID { return "m:\(tmdbID)" }
        if kind == .episode, let tmdbID, let season, let episode { return "e:\(tmdbID):\(season):\(episode)" }
        return "f:" + fileName.lowercased()
    }

    var genreList: [String] {
        (genres ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var showGroupKey: String {
        if let tmdbID { return "tmdb:\(tmdbID)" }
        return "name:\((showTitle ?? title).lowercased())"
    }

    var displayTitle: String {
        if kind == .episode, let season, let episode {
            let ep = String(format: "S%02dE%02d", season, episode)
            if let episodeTitle { return "\(ep) · \(episodeTitle)" }
            return ep
        }
        return title
    }

    var remoteItem: RemoteItem {
        RemoteItem(id: fileID, name: fileName, isFolder: false, size: size, modified: nil)
    }
}

@Model
final class PlaybackProgress {
    @Attribute(.unique) var key: String
    var sourceID: UUID
    var fileID: String
    var fileName: String
    var title: String
    var subtitle: String?
    var artworkPath: String?
    var position: Double
    var duration: Double
    var updatedAt: Date
    /// Finished, or marked as watched by hand.
    var watched: Bool?
    /// Audio/subtitle language picked by the user (remembered per show).
    var audioLanguage: String?
    var subtitleLanguage: String?

    init(key: String, sourceID: UUID, fileID: String, fileName: String, title: String) {
        self.key = key
        self.sourceID = sourceID
        self.fileID = fileID
        self.fileName = fileName
        self.title = title
        self.position = 0
        self.duration = 0
        self.updatedAt = Date()
    }

    var fraction: Double { duration > 0 ? min(1, position / duration) : 0 }
    var isInProgress: Bool { position > 30 && (duration <= 0 || position < duration * 0.93) }
    var isWatched: Bool { watched == true }
    var remaining: Double { max(0, duration - position) }
}

enum DownloadState: String, Codable { case queued, downloading, paused, done, failed }

/// A file saved on the device for offline viewing.
@Model
final class DownloadRecord {
    @Attribute(.unique) var key: String
    var sourceID: UUID
    var fileID: String
    var fileName: String
    var title: String
    var subtitle: String?
    var artworkPath: String?
    var stateRaw: String
    var bytes: Int64
    var expectedBytes: Int64
    var localName: String?
    var errorMessage: String?
    var createdAt: Date

    init(item: LibraryItem) {
        key = item.key
        sourceID = item.sourceID
        fileID = item.fileID
        fileName = item.fileName
        let playable = item.playable()
        title = playable.title
        subtitle = playable.subtitle
        artworkPath = item.posterPath
        stateRaw = DownloadState.queued.rawValue
        bytes = 0
        expectedBytes = item.size
        createdAt = Date()
    }

    var state: DownloadState {
        get { DownloadState(rawValue: stateRaw) ?? .failed }
        set { stateRaw = newValue.rawValue }
    }
}

/// How the Home page orders new movies and shows.
enum LibrarySort: String, CaseIterable, Identifiable {
    case dateAdded, releaseDate
    var id: String { rawValue }
    var title: String { self == .dateAdded ? "Date Added" : "Release Date" }
}

/// Orders for the Movies and TV Shows grids.
enum GridSort: String, CaseIterable, Identifiable {
    case title, dateAdded, releaseDate, rating, recentlyPlayed, runtime, size
    var id: String { rawValue }
    var title: String {
        switch self {
        case .title: return String(localized: "Title")
        case .dateAdded: return String(localized: "Date Added")
        case .releaseDate: return String(localized: "Release Date")
        case .rating: return String(localized: "Rating")
        case .recentlyPlayed: return String(localized: "Recently Played")
        case .runtime: return String(localized: "Runtime")
        case .size: return String(localized: "File Size")
        }
    }
}

enum ProgressKey {
    static func make(sourceID: UUID, fileID: String) -> String { "\(sourceID.uuidString)|\(fileID)" }
}

/// A file or folder as listed by a source.
struct RemoteItem: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let isFolder: Bool
    let size: Int64?
    let modified: Date?

    var isVideo: Bool { !isFolder && VideoFormats.isVideo(name) }
}

/// Where to fetch the bytes of a file. Headers are re-requested for every
/// HTTP range request, so expired OAuth tokens get refreshed mid-playback.
struct PlaybackRequest {
    let url: URL
    let headers: (() async throws -> [String: String])?
    let fileName: String
    /// For sources that need more than headers (e.g. MEGA's encrypted files): decides,
    /// per player range request, what to fetch and how to transform it.
    var planner: ((_ rangeHeader: String?) async throws -> ProxyPlan)? = nil

    var needsProxy: Bool { headers != nil || planner != nil }
}

enum VideoFormats {
    /// Containers Apple's own player handles well.
    static let native: Set<String> = ["mp4", "m4v", "mov", "m3u8", "3gp"]
    static let all: Set<String> = native.union([
        "mkv", "avi", "webm", "ts", "m2ts", "mts", "wmv", "flv", "mpg", "mpeg", "vob", "ogv", "divx", "rmvb", "asf", "f4v"
    ])

    static let subtitles: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi"]
    static func isSubtitle(_ name: String) -> Bool { subtitles.contains(ext(name)) }

    static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }
    static func isVideo(_ name: String) -> Bool { all.contains(ext(name)) }
    static func isNative(_ name: String) -> Bool { native.contains(ext(name)) }

    static func mimeType(_ name: String) -> String? {
        switch ext(name) {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "ts", "m2ts", "mts": return "video/mp2t"
        case "m3u8": return "application/vnd.apple.mpegurl"
        default: return nil
        }
    }
}

enum SourceError: LocalizedError {
    case notConfigured(String)
    case http(Int, String)
    case badResponse
    case notSignedIn
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notConfigured(let s): return s
        case .http(let code, let body): return "Server returned \(code). \(body.prefix(200))"
        case .badResponse: return String(localized: "Unexpected response from the server.")
        case .notSignedIn: return String(localized: "Not signed in. Remove the source and add it again.")
        case .cancelled: return String(localized: "Cancelled.")
        }
    }
}
