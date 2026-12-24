import SwiftUI
import SwiftData
import AVKit
import MediaPlayer
import CoreMedia
import os

private let remuxLog = Logger(subsystem: "Cinestash", category: "Remux")

enum EnginePreference: String, CaseIterable, Identifiable {
    case automatic, alwaysVLC
    var id: String { rawValue }
    var title: String { self == .automatic ? "Automatic" : "Always use VLC engine" }
}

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

/// Resolves a file into a playable URL, picks an engine and presents the player full screen.
@MainActor
final class PlaybackCoordinator: ObservableObject {
    @Published var isPreparing = false
    @Published var errorMessage: String?
    /// The player's loading log when a file couldn't be opened (for "Copy Details").
    @Published var errorDetails: String?

    private let registry: SourceRegistry
    private let context: ModelContext

    /// Hooks for sync, Trakt, downloads and the widget (set by AppServices).
    var onProgressSaved: ((PlaybackProgress) -> Void)?
    var onWatchedChanged: (([LibraryItem], Bool) -> Void)?
    var onPlaybackEnded: ((PlayableItem, Double, Double) -> Void)?
    var localFile: ((String) -> URL?)?

    init(registry: SourceRegistry, context: ModelContext) {
        self.registry = registry
        self.context = context
    }

    func play(_ item: PlayableItem, fromStart: Bool = false) {
        guard !isPreparing else { return }
        isPreparing = true
        Task {
            defer { isPreparing = false }
            do {
                if CastManager.shared.isConnected, item.sourceID != OpenedFiles.sourceID {
                    try await cast(item, fromStart: fromStart)
                    return
                }
                // An AirPlay TV is picked: send it the video itself (full quality), not a mirror of the screen.
                if AirPlayRoute.isActive, !AirPlayRoute.isMirroring, try await airPlay(item, fromStart: fromStart) {
                    return
                }
                // Everything plays in Cinestash Player: no other player is used.
                var url: URL
                if let opened = OpenedFiles.url(for: item) {
                    // Opened from the Files app (Open With): plays straight from where it is.
                    url = opened
                } else if let downloaded = localFile?(item.progressKey) {
                    // Saved on the device: plays offline, no cloud needed.
                    url = downloaded
                } else {
                    let source = try registry.source(id: item.sourceID)
                    let request = try await source.playbackRequest(for: item.file)
                    url = request.needsProxy ? try await LocalStreamProxy.shared.localURL(for: request) : request.url
                }
                let progress = progressRecord(for: item)
                let resume = fromStart || progress.isWatched ? 0 : (progress.isInProgress ? progress.position : 0)
                let playerSession = session(for: item)
                let log = EngineLog()
                do {
                    let key = item.progressKey
                    let engine = try await withTimeout(seconds: 25) {
                        try await CinestashEngine.open(url: url, cacheKey: key, log: log)
                    }
                    presentEngine(engine, url: url, session: playerSession, resumeAt: resume)
                } catch {
                    log.add("Couldn't open: \(error.localizedDescription)")
                    remuxLog.notice("Cinestash Player couldn't open: \(error.localizedDescription, privacy: .public)")
                    errorDetails = (["Cinestash Player", item.file.name] + log.all).joined(separator: "\n")
                    errorMessage = "Cinestash Player can't play this file yet (\(error.localizedDescription))."
                }
            } catch SourceError.cancelled {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Plays a video another app handed over ("Open With" in the Files app).
    func play(openedFile url: URL) {
        guard let item = OpenedFiles.add(url) else {
            errorMessage = "Cinestash couldn't open this file. Try again from the Files app."
            return
        }
        play(item)
    }

    /// Plays on the connected Chromecast. The Chromecast fetches the video from this phone over Wi-Fi.
    private func cast(_ item: PlayableItem, fromStart: Bool) async throws {
        let source = try registry.source(id: item.sourceID)
        let request = try await source.playbackRequest(for: item.file)
        let local = try await LocalStreamProxy.shared.localURL(for: request)
        let progress = progressRecord(for: item)
        let resume = fromStart || progress.isWatched ? 0 : (progress.isInProgress ? progress.position : 0)
        let library = libraryItem(key: item.progressKey)

        var url = try await LocalStreamProxy.shared.lanURL(for: local)
        var contentType = VideoFormats.mimeType(item.file.name) ?? "video/mp4"
        var isHLS = false
        // Chromecasts can't open MKV files; repackage HEVC and H.264 ones as HLS.
        if VideoFormats.ext(item.file.name) == "mkv",
           let stream = try? await openRemux(sourceURL: local, cacheKey: item.progressKey) {
            url = try await LocalStreamProxy.shared.lanURL(for: stream.url)
            contentType = "application/x-mpegurl"
            isHLS = true
        }
        let started = CastManager.shared.load(url: url, contentType: contentType, isHLS: isHLS,
                                              title: item.title, subtitle: item.subtitle,
                                              posterPath: library?.posterPath ?? item.artworkPath,
                                              isEpisode: library?.kind == .episode, startAt: resume)
        if !started { throw CastError.notConnected }
    }

    /// Plays on the AirPlay device that's picked: the TV fetches the stream from this iPhone over
    /// Wi-Fi and decodes it itself. MKV files are repackaged as HLS on the way (the TV can't open
    /// MKV over AirPlay). Returns false when the file can't be sent, so it plays here instead
    /// (the TV then shows a mirror of the screen).
    private func airPlay(_ item: PlayableItem, fromStart: Bool) async throws -> Bool {
        var local: URL
        if let opened = OpenedFiles.url(for: item) {
            local = opened
        } else if let downloaded = localFile?(item.progressKey) {
            local = downloaded
        } else {
            let source = try registry.source(id: item.sourceID)
            let request = try await source.playbackRequest(for: item.file)
            // A file on this iPhone (a Files folder) is read directly: sending it through the local
            // web server first could drop the connection part-way ("The network connection was lost").
            local = request.url.isFileURL ? request.url : try await LocalStreamProxy.shared.localURL(for: request)
        }
        let progress = progressRecord(for: item)
        let resume = fromStart || progress.isWatched ? 0 : (progress.isInProgress ? progress.position : 0)
        let playerSession = session(for: item)
        let proxy = LocalStreamProxy.shared

        if VideoFormats.isNative(item.file.name) {
            // MP4/MOV: the TV reads the file as it is (files on the iPhone are sent by iOS itself).
            let url = local.isFileURL ? local : try await proxy.lanURL(for: local)
            present(url: url, session: playerSession, resumeAt: resume, forceNative: true, airPlay: true)
            return true
        }
        do {
            var stream = try await openRemux(sourceURL: local, cacheKey: item.progressKey)
            // Use the audio track picked last time for this show or movie.
            if let name = TrackMemory.load(playerSession.memoryKey).audio,
               let track = stream.session.plan.audioChoices.first(where: { $0.title == name }),
               track.number != stream.session.plan.audioTrack,
               let chosen = try? await openRemux(sourceURL: local, cacheKey: item.progressKey, audioTrack: track.number,
                                                 cueStore: stream.session.plan.cueStore) {
                stream = chosen
            }
            let lan = RemuxedStream(url: try await proxy.lanURL(for: stream.url), session: stream.session)
            present(url: local, session: playerSession, resumeAt: resume, remux: lan, forceNative: true, airPlay: true)
            return true
        } catch {
            // Playing in Cinestash Player now would send only the sound to the TV, so say why
            // instead. Screen Mirroring still works: the player then shows on the TV as it is.
            remuxLog.notice("AirPlay repackaging failed: \(error.localizedDescription, privacy: .public)")
            let tv = AirPlayRoute.deviceName.map { "“\($0)”" } ?? "the TV"
            errorMessage = "This video can't be sent to \(tv) over AirPlay (\(Self.airPlayReason(error))). "
                + "Use Screen Mirroring in Control Center instead, or turn AirPlay off to watch it on this device."
            return true
        }
    }

    /// A short reason a file can't go over AirPlay, in plain words.
    private static func airPlayReason(_ error: Error) -> String {
        guard let remux = error as? RemuxError else { return error.localizedDescription }
        switch remux {
        case .notMatroska: return "the file type isn't supported"
        case .unsupported(let what) where what.hasPrefix("audio"):
            return "its sound is \(what.contains("DTS") ? "DTS" : what.contains("TRUEHD") ? "Dolby TrueHD" : "a format") TVs can't receive over AirPlay"
        case .unsupported(let what): return "unsupported \(what)"
        case .malformed(let what): return "the file looks damaged: \(what)"
        case .badResponse(let code): return "the cloud returned error \(code)"
        }
    }

    enum CastError: LocalizedError {
        case notConnected
        var errorDescription: String? { "Couldn't reach the Chromecast. Check it's on the same Wi-Fi and try again." }
    }

    /// Closes the current player and starts the next episode.
    func playNext(_ next: PlayableItem) {
        guard let top = Self.topViewController(), top is NativePlayerController || top is UIHostingController<VLCPlayerScreen> else {
            play(next, fromStart: true)
            return
        }
        top.dismiss(animated: true) { [weak self] in
            self?.play(next, fromStart: true)
        }
    }

    // MARK: Session

    private func libraryItem(key: String) -> LibraryItem? {
        try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first
    }

    private func session(for item: PlayableItem) -> PlayerSession {
        guard let library = libraryItem(key: item.progressKey) else {
            return PlayerSession(item: item, next: nil, isEpisode: false, memoryKey: item.progressKey,
                                 sidecarSubtitles: [], movieTMDB: nil, showTMDB: nil, season: nil, episode: nil)
        }
        var next: PlayableItem?
        if library.kind == .episode {
            let group = library.showGroupKey
            let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(
                predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? [])
                .filter { $0.showGroupKey == group }
                .sortedByEpisode()
            if let index = episodes.firstIndex(where: { $0.key == library.key }), index + 1 < episodes.count {
                next = episodes[index + 1].playable()
            }
        }
        var session = PlayerSession(item: item, next: next, isEpisode: library.kind == .episode,
                                    memoryKey: library.kind == .episode ? library.showGroupKey : library.key,
                                    sidecarSubtitles: library.subtitleFiles,
                                    movieTMDB: library.kind == .movie ? library.tmdbID : nil,
                                    showTMDB: library.kind == .episode ? library.tmdbID : nil,
                                    season: library.season, episode: library.episode)
        if library.kind == .movie, let pick = suggestion(after: library) {
            session.suggestion = pick.0.playable()
            session.suggestionReason = pick.1
        }
        return session
    }

    /// What to watch after a film: the next one in its collection, else an unwatched film that
    /// shares the most genres (best rated first). Only films the current profile may see.
    private func suggestion(after movie: LibraryItem) -> (LibraryItem, String)? {
        let movies = ((try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.kindRaw == "movie" }))) ?? []).allowedForProfile()
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let watchedKeys = Set(progress.filter(\.isWatched).map(\.key))
        // A film counts as watched when any copy of it is.
        let watchedGroups = Set(movies.filter { watchedKeys.contains($0.key) }.map(\.versionGroupKey))
        let candidates = movies.oneVersionEach().filter {
            $0.versionGroupKey != movie.versionGroupKey && !watchedGroups.contains($0.versionGroupKey)
        }
        if let collection = movie.collectionID {
            let next = candidates
                .filter { $0.collectionID == collection && $0.releaseSortDate > movie.releaseSortDate }
                .min { $0.releaseSortDate < $1.releaseSortDate }
            if let next { return (next, "Next in \(movie.collectionName ?? "the collection")") }
        }
        let genres = Set(movie.genreList)
        guard !genres.isEmpty else { return nil }
        let scored = candidates.compactMap { other -> (LibraryItem, Int)? in
            let shared = genres.intersection(other.genreList).count
            return shared > 0 ? (other, shared) : nil
        }
        let best = scored.max { a, b in
            a.1 != b.1 ? a.1 < b.1 : (a.0.rating ?? 0) < (b.0.rating ?? 0)
        }
        guard let pick = best?.0 else { return nil }
        return (pick, "Because you watched \(movie.title)")
    }

    /// Downloads a subtitle file that sits next to the video into a temporary file.
    func localSubtitle(_ file: RemoteItem, sourceID: UUID) async -> URL? {
        guard let source = try? registry.source(id: sourceID),
              let request = try? await source.playbackRequest(for: file) else { return nil }
        let url: URL
        if request.needsProxy {
            guard let local = try? await LocalStreamProxy.shared.localURL(for: request) else { return nil }
            url = local
        } else {
            url = request.url
        }
        guard let data = try? await HTTP.send(URLRequest(url: url)) else { return nil }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidecar-\(UUID().uuidString)-\(file.name)")
        guard (try? data.write(to: target)) != nil else { return nil }
        return target
    }

    // MARK: Progress

    private func progressRecord(for item: PlayableItem) -> PlaybackProgress {
        let key = item.progressKey
        let descriptor = FetchDescriptor<PlaybackProgress>(predicate: #Predicate<PlaybackProgress> { $0.key == key })
        if let existing = try? context.fetch(descriptor).first {
            existing.title = item.title
            existing.subtitle = item.subtitle
            existing.artworkPath = item.artworkPath ?? existing.artworkPath
            return existing
        }
        let record = PlaybackProgress(key: key, sourceID: item.sourceID, fileID: item.file.id,
                                      fileName: item.file.name, title: item.title)
        record.subtitle = item.subtitle
        record.artworkPath = item.artworkPath
        context.insert(record)
        return record
    }

    func saveProgress(for item: PlayableItem, position: Double, duration: Double) {
        guard position.isFinite, duration.isFinite else { return }
        let record = progressRecord(for: item)
        record.position = position
        if duration > 0 { record.duration = duration }
        if duration > 0, position >= duration * 0.93 { record.watched = true }
        record.updatedAt = Date()
        try? context.save()
        onProgressSaved?(record)
    }

    /// Called once when a player closes (or moves to the next episode).
    func playbackEnded(_ item: PlayableItem, position: Double, duration: Double) {
        onPlaybackEnded?(item, position, duration)
    }

    /// Plays a library item by its key (widget, Siri).
    func play(libraryKey key: String) {
        guard let item = libraryItem(key: key) else { return }
        play(item.playable())
    }

    /// Marks library items watched or unwatched by hand.
    func setWatched(_ items: [LibraryItem], _ watched: Bool) {
        for item in items {
            let record = progressRecord(for: item.playable())
            record.watched = watched
            record.position = 0
            record.updatedAt = Date()
            onProgressSaved?(record)
        }
        try? context.save()
        onWatchedChanged?(items, watched)
    }

    // MARK: Presentation

    private var enginePreference: EnginePreference {
        EnginePreference(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.enginePreference) ?? "") ?? .automatic
    }

    /// For MKV files with Dolby Vision, HDR or Dolby Atmos: repackages the file on the fly
    /// so Apple's player (which has Dolby's decoders) can play it. Nil means use VLC.
    /// Returns the repackaged stream, or (for MKVs) why VLC is used instead.
    /// Opens an MKV, MP4 or MOV in Cinestash's own player; nil when it's off or can't play this file.
    /// The engine, or why it couldn't open the file (nil reason when it's simply not used).
    private func cinestashEngine(for item: PlayableItem, url: URL) async -> (CinestashEngine?, String?) {
        guard ["mkv", "mp4", "m4v", "mov"].contains(VideoFormats.ext(item.file.name)), enginePreference == .automatic,
              UserDefaults.standard.object(forKey: SettingsKeys.cinestashPlayer) as? Bool ?? true else { return (nil, nil) }
        let key = item.progressKey
        do {
            return (try await withTimeout(seconds: 25) { try await CinestashEngine.open(url: url, cacheKey: key) }, nil)
        } catch {
            remuxLog.notice("Cinestash Player skipped: \(error.localizedDescription, privacy: .public)")
            return (nil, error.localizedDescription)
        }
    }

    /// Plays with Cinestash's own engine, inside the usual player screen. Problems are shown
    /// on screen (with playback details) rather than handed to another player.
    private func presentEngine(_ engine: CinestashEngine, url: URL, session: PlayerSession, resumeAt: Double) {
        let item = session.item
        let model = VLCPlayerModel(url: url, session: session, resumeAt: resumeAt, engine: engine,
                                   onProgress: { [weak self] position, duration in
                                       self?.saveProgress(for: item, position: position, duration: duration)
                                   },
                                   onPlayNext: { [weak self] next in self?.playNext(next) })
        model.loadSidecar = { [weak self] file in await self?.localSubtitle(file, sourceID: item.sourceID) }
        model.onEnded = { [weak self] position, duration in self?.playbackEnded(item, position: position, duration: duration) }
        // An AirPlay TV picked during playback: carry on there from the same spot, at full quality.
        model.onAirPlayChosen = { [weak self] in
            PlaybackCoordinator.topViewController()?.dismiss(animated: true) {
                self?.play(item)
            }
        }
        let host = UIHostingController(rootView: VLCPlayerScreen(model: model, title: item.title))
        host.view.backgroundColor = .black
        host.modalPresentationStyle = .fullScreen
        Self.topViewController()?.present(host, animated: true)
    }

    private func appleRemux(for item: PlayableItem, sourceURL: URL, memoryKey: String) async -> (RemuxedStream?, String?) {
        guard VideoFormats.ext(item.file.name) == "mkv" else { return (nil, nil) }
        let enabled = UserDefaults.standard.object(forKey: SettingsKeys.appleRemux) as? Bool ?? true
        guard enabled else { return (nil, "“Dolby Vision & Atmos for MKV” is off in Settings.") }
        guard enginePreference == .automatic else { return (nil, "Settings say to always use the VLC engine.") }
        do {
            var stream = try await openRemux(sourceURL: sourceURL, cacheKey: item.progressKey)
            guard !stream.session.plan.features.isEmpty else {
                return (nil, nil)   // standard-range video with regular audio: nothing to gain over VLC
            }
            // Use the audio track picked last time for this show or movie.
            if let name = TrackMemory.load(memoryKey).audio,
               let track = stream.session.plan.audioChoices.first(where: { $0.title == name }),
               track.number != stream.session.plan.audioTrack,
               let chosen = try? await openRemux(sourceURL: sourceURL, cacheKey: item.progressKey, audioTrack: track.number,
                                                 cueStore: stream.session.plan.cueStore) {
                stream = chosen
            }
            return (stream, nil)
        } catch RemuxError.unsupported(let what) where what.hasPrefix("video codec") {
            return (nil, nil)   // not HEVC (e.g. H.264): never HDR, VLC is the right player
        } catch {
            remuxLog.notice("Apple player repackaging skipped: \(error.localizedDescription, privacy: .public)")
            return (nil, "Reason: \(error.localizedDescription)")
        }
    }

    /// Finds `hev1`/`dvhe` video labels in an MP4 that Apple's player won't show.
    private func sampleEntryPatches(at url: URL) async -> [MP4SampleEntryFix.Patch]? {
        try? await withTimeout(seconds: 10) {
            let source = try await HTTPByteSource.open(url)
            return try await MP4SampleEntryFix.patches(in: source)
        }
    }

    private func openRemux(sourceURL: URL, cacheKey: String, audioTrack: UInt64? = nil,
                           cueStore: SubtitleCueStore = SubtitleCueStore()) async throws -> RemuxedStream {
        let session = try await withTimeout(seconds: 25) { () async throws -> HLSRemuxSession in
            let source: RemuxByteSource
            if sourceURL.isFileURL {
                source = try FileByteSource(url: sourceURL)
            } else {
                source = try await HTTPByteSource.open(sourceURL)
            }
            return try await HLSRemuxSession.prepare(source: source, cacheKey: cacheKey, audioTrack: audioTrack, cueStore: cueStore)
        }
        return RemuxedStream(url: try await LocalStreamProxy.shared.localURL(for: session), session: session)
    }

    private func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw RemuxError.unsupported("took too long to open")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func present(url: URL, session: PlayerSession, resumeAt: Double, remux: RemuxedStream? = nil,
                         forceVLC: Bool = false, vlcReason: String? = nil, forceNative: Bool = false, airPlay: Bool = false) {
        let item = session.item
        let useNative = !forceVLC && (forceNative || remux != nil
            || (enginePreference == .automatic && VideoFormats.isNative(item.file.name)))
        let onProgress: (Double, Double) -> Void = { [weak self] position, duration in
            self?.saveProgress(for: item, position: position, duration: duration)
        }
        let onPlayNext: (PlayableItem) -> Void = { [weak self] next in self?.playNext(next) }

        let controller: UIViewController
        if useNative {
            // Apple's player can refuse the main playlist; the media playlist on its own plays.
            let mediaPlaylist = remux.map { $0.url.deletingLastPathComponent().appendingPathComponent("media.m3u8") }
            let native = NativePlayerController(url: mediaPlaylist ?? url, session: session, resumeAt: resumeAt,
                                                onProgress: onProgress, onPlayNext: onPlayNext)
            native.formatBadge = remux?.session.plan.features ?? []
            if let remux {
                native.retryURL = remux.url
                native.playlistInfo = remux.session.plan.playlistSummary
            }
            native.onEnded = { [weak self] position, duration in self?.playbackEnded(item, position: position, duration: duration) }

            // Subtitles: files next to the video, plus text tracks inside a repackaged MKV.
            var choices = session.sidecarSubtitles.map {
                SubtitleChoice(id: "file:\($0.id)", title: SubtitleChoice.title(forFile: $0.name), origin: .sidecar($0))
            }
            if let plan = remux?.session.plan {
                choices += plan.subtitleTracks.map { SubtitleChoice(id: "mkv:\($0.number)", title: $0.title, origin: .embedded($0.number)) }
            }
            let audioChoices = remux?.session.plan.audioChoices ?? []
            let cueStore = remux?.session.plan.cueStore ?? SubtitleCueStore()
            native.configureTracks(
                subtitles: choices, cueStore: cueStore,
                loadSidecar: { [weak self] file in await self?.localSubtitle(file, sourceID: item.sourceID) },
                audio: audioChoices.count > 1 ? audioChoices : [], currentAudio: remux?.session.plan.audioTrack,
                switchAudio: { [weak self] track in
                    guard let self else { return nil }
                    guard var switched = try? await self.openRemux(sourceURL: url, cacheKey: item.progressKey, audioTrack: track, cueStore: cueStore).url
                    else { return nil }
                    // On AirPlay the TV fetches the stream, so it needs the Wi-Fi address.
                    if airPlay, let lan = try? await LocalStreamProxy.shared.lanURL(for: switched) { switched = lan }
                    return switched.deletingLastPathComponent().appendingPathComponent("media.m3u8")
                })
            // If Apple's player can't handle the video, carry on in VLC.
            native.onFailed = { [weak self, weak native] position, detail in
                let resume = position > 1 ? position : resumeAt
                if let detail { remuxLog.error("Apple player failed: \(detail, privacy: .public)") }
                let reason = detail.flatMap { $0.hasSuffix("so VLC took over.") ? $0 : nil }
                    ?? "Apple's player stopped with an error, so VLC took over." + (detail.map { " Details: \($0)" } ?? "")
                native?.dismiss(animated: false) {
                    self?.present(url: url, session: session, resumeAt: resume, forceVLC: true, vlcReason: reason)
                }
            }
            if airPlay {
                // The TV couldn't play the stream: say so rather than quietly mirroring this screen.
                native.onFailed = { [weak self, weak native] _, detail in
                    if let detail { remuxLog.error("AirPlay failed: \(detail, privacy: .public)") }
                    native?.dismiss(animated: true) {
                        self?.errorDetails = detail
                        self?.errorMessage = "The TV couldn't play this video over AirPlay. Turn AirPlay off (Control Center) to play it on this device instead."
                    }
                }
            }
            controller = native
        } else {
            let model = VLCPlayerModel(url: url, session: session, resumeAt: resumeAt,
                                       onProgress: onProgress, onPlayNext: onPlayNext)
            model.loadSidecar = { [weak self] file in await self?.localSubtitle(file, sourceID: item.sourceID) }
            model.engineNote = vlcReason.map { "Playing with VLC: HDR and Dolby Vision show in standard range. \($0)" }
            model.onEnded = { [weak self] position, duration in self?.playbackEnded(item, position: position, duration: duration) }
            let host = UIHostingController(rootView: VLCPlayerScreen(model: model, title: item.title))
            host.view.backgroundColor = .black
            controller = host
        }
        controller.modalPresentationStyle = .fullScreen
        Self.topViewController()?.present(controller, animated: true)
    }

    static func topViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .sorted { $0.activationState == .foregroundActive && $1.activationState != .foregroundActive }
            .flatMap { $0.windows }
        // Just after coming back to the app there may briefly be no key window.
        let window = windows.first { $0.isKeyWindow } ?? windows.first
        var top = window?.rootViewController
        // A player screen still closing can't present anything: stop below it.
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

/// An MKV repackaged for Apple's player, and the local address it plays from.
struct RemuxedStream {
    let url: URL
    let session: HLSRemuxSession
}

/// Apple's player: best for MP4/MOV/HLS, HDR, Dolby Vision, AirPlay and Picture in Picture.
final class NativePlayerController: AVPlayerViewController, UIGestureRecognizerDelegate {
    private let session: PlayerSession
    private let onProgress: (Double, Double) -> Void
    private let onPlayNext: (PlayableItem) -> Void
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var lastReport = Date.distantPast
    private var introSkipped = false
    private var nextCancelled = false
    private var advanced = false
    private var ended = false
    var onEnded: ((Double, Double) -> Void)?
    /// What makes this stream special ("Dolby Vision", "Dolby Atmos"…), shown briefly at the start.
    var formatBadge: [String] = []
    /// Called (once) with the current position if the stream can't be played.
    var onFailed: ((Double, String?) -> Void)?
    private var failedOver = false
    private var failObserver: NSObjectProtocol?
    /// A second address to try once before giving up (the repackaged stream's main playlist).
    var retryURL: URL?
    /// The playlist's codec line and whether Apple says it can play those codecs, for the error note.
    var playlistInfo: String?
    private var firstFailure: String?
    private let startAt: Double

    init(url: URL, session: PlayerSession, resumeAt: Double,
         onProgress: @escaping (Double, Double) -> Void, onPlayNext: @escaping (PlayableItem) -> Void) {
        self.session = session
        self.onProgress = onProgress
        self.onPlayNext = onPlayNext
        self.startAt = resumeAt
        super.init(nibName: nil, bundle: nil)

        let item = makeItem(url)
        let player = AVPlayer(playerItem: item)
        // AirPlay: let the TV play the stream itself instead of mirroring this screen.
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        self.player = player
        allowsPictureInPicturePlayback = true
        canStartPictureInPictureAutomaticallyFromInline = true
        speeds = [0.5, 0.75, 1, 1.25, 1.5, 2].map { AVPlaybackSpeed(rate: $0, localizedName: "\($0)×") }
        observe(item, resumeAt: resumeAt)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        player.play()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = session.item.title as NSString
        var metadata: [AVMetadataItem] = [titleItem]
        if let subtitle = session.item.subtitle {
            let sub = AVMutableMetadataItem()
            sub.identifier = .iTunesMetadataTrackSubTitle
            sub.value = subtitle as NSString
            metadata.append(sub)
        }
        item.externalMetadata = metadata
        return item
    }

    /// Watches an item for readiness (then seeks to `resumeAt`), its end, and failures.
    private func observe(_ item: AVPlayerItem, resumeAt: Double) {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.failOver() } }
                return
            }
            if item.status == .readyToPlay {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.videoStarted(item) } }
            }
            guard item.status == .readyToPlay, resumeAt > 0 else { return }
            DispatchQueue.main.async {
                item.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600), completionHandler: nil)
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didFinish() }
        }
        failObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            MainActor.assumeIsolated { self?.failOver(error) }
        }
    }

    // MARK: Subtitles and audio tracks

    private var subtitleChoices: [SubtitleChoice] = []
    private var cueStore = SubtitleCueStore()
    private var loadSidecar: ((RemoteItem) async -> URL?)?
    private var activeSubtitle: String?
    private var audioChoices: [RemuxTrackChoice] = []
    private var currentAudio: UInt64?
    private var switchAudio: ((UInt64) async -> URL?)?
    private var subtitleObserver: Any?
    private var hideTask: Task<Void, Never>?
    private var switchingAudio = false

    /// Sets up the CC and audio menus. Call before presenting.
    func configureTracks(subtitles: [SubtitleChoice], cueStore: SubtitleCueStore,
                         loadSidecar: @escaping (RemoteItem) async -> URL?,
                         audio: [RemuxTrackChoice], currentAudio: UInt64?,
                         switchAudio: @escaping (UInt64) async -> URL?) {
        subtitleChoices = subtitles
        self.cueStore = cueStore
        self.loadSidecar = loadSidecar
        audioChoices = audio
        self.currentAudio = currentAudio
        self.switchAudio = switchAudio
        guard !subtitles.isEmpty, let player else { return }

        subtitleObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.showSubtitle(at: time.seconds) }
        }
        // Turn on the remembered choice, or the first subtitle file next to the video.
        switch TrackMemory.load(session.memoryKey).subtitle {
        case "off"?: break
        case let name?: selectSubtitle(subtitles.first { $0.title == name }, remember: false)
        case nil:
            if let first = subtitles.first, case .sidecar = first.origin { selectSubtitle(first, remember: false) }
        }
    }

    private lazy var subtitleLabel: UILabel = {
        let label = UILabel()
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = .white
        let scale = UserDefaults.standard.object(forKey: SettingsKeys.subtitleScale) as? Int ?? 16
        let size: CGFloat = [20: 18, 16: 22, 12: 27, 8: 34][scale] ?? 22
        label.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: size, weight: .semibold))
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = 1
        label.layer.shadowRadius = 2.5
        label.layer.shadowOffset = .zero
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isAccessibilityElement = false
        return label
    }()

    private func showSubtitle(at time: Double) {
        let text = activeSubtitle.flatMap { cueStore.text($0, at: time) }
        if subtitleLabel.text != text { subtitleLabel.text = text }
    }

    private func selectSubtitle(_ choice: SubtitleChoice?, remember: Bool = true) {
        activeSubtitle = choice?.id
        if remember { TrackMemory.save(session.memoryKey, subtitle: choice?.title ?? "off") }
        updateTrackMenus()
        subtitleLabel.text = nil
        guard let choice, case .sidecar(let file) = choice.origin, !cueStore.has(choice.id), let loadSidecar else { return }
        let store = cueStore
        let id = choice.id
        Task {
            guard let url = await loadSidecar(file), let data = try? Data(contentsOf: url) else { return }
            store.set(id, SubtitleParser.parse(data, fileName: file.name))
        }
    }

    private func selectAudio(_ choice: RemuxTrackChoice) {
        guard choice.number != currentAudio, !switchingAudio, let switchAudio, let player else { return }
        let previous = currentAudio
        currentAudio = choice.number
        switchingAudio = true
        TrackMemory.save(session.memoryKey, audio: choice.title)
        updateTrackMenus()
        let seconds = player.currentTime().seconds
        let position = seconds.isFinite ? seconds : 0
        let wasPlaying = player.rate > 0
        Task { [weak self] in
            let url = await switchAudio(choice.number)
            guard let self else { return }
            self.switchingAudio = false
            guard let url, let player = self.player else {
                self.currentAudio = previous
                self.updateTrackMenus()
                return
            }
            let item = self.makeItem(url)
            self.observe(item, resumeAt: position)
            player.replaceCurrentItem(with: item)
            if wasPlaying { player.play() }
        }
    }

    private lazy var subtitleButton = trackButton(symbol: "captions.bubble", label: "Subtitles")
    private lazy var audioButton = trackButton(symbol: "waveform", label: "Audio")
    private lazy var trackStack: UIStackView = {
        let stack = UIStackView(arrangedSubviews: [audioButton, subtitleButton])
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }()

    private func trackButton(symbol: String, label: String) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.45)
        config.baseForegroundColor = .white
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        let button = UIButton(configuration: config)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = label
        button.isHidden = true
        return button
    }

    private func updateTrackMenus() {
        subtitleButton.isHidden = subtitleChoices.isEmpty
        audioButton.isHidden = audioChoices.isEmpty
        var subtitleActions = [UIAction(title: "Off", state: activeSubtitle == nil ? .on : .off) { [weak self] _ in
            self?.selectSubtitle(nil)
        }]
        subtitleActions += subtitleChoices.map { choice in
            UIAction(title: choice.title, state: activeSubtitle == choice.id ? .on : .off) { [weak self] _ in
                self?.selectSubtitle(choice)
            }
        }
        subtitleButton.menu = UIMenu(title: "Subtitles", children: subtitleActions)
        var config = subtitleButton.configuration
        config?.image = UIImage(systemName: activeSubtitle == nil ? "captions.bubble" : "captions.bubble.fill",
                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        subtitleButton.configuration = config
        audioButton.menu = UIMenu(title: "Audio", children: audioChoices.map { choice in
            UIAction(title: choice.title, state: currentAudio == choice.number ? .on : .off) { [weak self] _ in
                self?.selectAudio(choice)
            }
        })
    }

    /// The track buttons show with Apple's controls: on a tap, then fade after a few seconds.
    @objc private func revealTrackButtons() {
        UIView.animate(withDuration: 0.2) { self.trackStack.alpha = 1 }
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            UIView.animate(withDuration: 0.3) { self.trackStack.alpha = 0 }
        }
    }

    /// "Dolby Vision · Dolby Atmos" at the top for a few seconds, plus a warning when the
    /// phone won't show HDR right now (iOS turns HDR off in Low Power Mode).
    private var badgeShown = false

    // MARK: Full brightness for HDR

    /// The brightness to go back to, while the screen is turned up for HDR.
    private var savedBrightness: CGFloat?
    private weak var boostedScreen: UIScreen?
    private var brightnessObservers: [NSObjectProtocol] = []
    /// Set once the video turns out to be HDR; the boost is retried when the player appears,
    /// since the video can be ready before the player is on screen.
    private var wantsBrightnessBoost = false
    /// What happened when turning the screen up, for the start badge.
    private var brightnessNote: String? {
        guard let screen = boostedScreen, let before = brightnessBefore else { return nil }
        return screen.brightness > 0.99
            ? "Brightness turned up to full (was \(Int((before * 100).rounded()))%)."
            : "iPadOS didn't allow the brightness change (still \(Int((screen.brightness * 100).rounded()))%)."
    }
    private var brightnessBefore: CGFloat?
    private var brightnessFailure: String?

    /// Turns the screen up to full while HDR plays (Settings → Full Brightness for HDR).
    /// Undone when the player closes or the app goes to the background, and redone on return.
    private func boostBrightness() {
        let activeScene = UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
        guard UserDefaults.standard.object(forKey: SettingsKeys.hdrFullBrightness) as? Bool ?? true,
              savedBrightness == nil, brightnessObservers.isEmpty else { return }
        guard let screen = view.window?.windowScene?.screen ?? activeScene?.screen else {
            brightnessFailure = "Couldn't turn the brightness up: no screen found yet."
            return
        }
        boostedScreen = screen
        let before = screen.brightness
        applyBoost()
        brightnessBefore = before
        let center = NotificationCenter.default
        brightnessObservers = [
            // Only when leaving the app: pulling down Control Center shouldn't undo it.
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.undoBoost() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyBoost() }
            },
        ]
    }

    private func applyBoost() {
        guard let screen = boostedScreen, savedBrightness == nil else { return }
        savedBrightness = screen.brightness
        screen.brightness = 1
        // Ask again once the screen has settled into HDR, in case the first request was dropped.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard self?.savedBrightness != nil, screen.brightness < 0.99 else { return }
            screen.brightness = 1
        }
    }

    private func undoBoost() {
        guard let screen = boostedScreen, let saved = savedBrightness else { return }
        savedBrightness = nil
        // Only put it back if the user hasn't changed it themselves meanwhile.
        guard screen.brightness > 0.99 else { return }
        screen.brightness = saved
        // iPadOS can ignore the change while the HDR picture is still on screen,
        // so ask again once the player has gone (unless the boost was turned back on).
        for delay in [0.5, 1.2, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard self?.savedBrightness == nil, screen.brightness > 0.99 else { return }
                screen.brightness = saved
            }
        }
    }

    private func endBrightnessBoost() {
        undoBoost()
        for observer in brightnessObservers { NotificationCenter.default.removeObserver(observer) }
        brightnessObservers = []
        boostedScreen = nil
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if wantsBrightnessBoost { boostBrightness() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isMovingFromParent { endBrightnessBoost() }
    }

    /// Once the video is ready, says what it is: "Dolby Vision", "HDR10", "Dolby Atmos"…
    private func videoStarted(_ item: AVPlayerItem) {
        guard !badgeShown else { return }
        badgeShown = true
        Task { @MainActor [weak self] in
            let format = await NativePlayerController.videoFormat(of: item)
            let seen = format.range
            if let self, self.formatBadge.contains(where: { $0.hasPrefix("Dolby Vision") || $0.hasPrefix("HDR") || $0 == "HLG" })
                || (seen != nil && seen != "SDR") {
                self.wantsBrightnessBoost = true
                self.boostBrightness()
            }
            // Give the screen a moment to switch into HDR before measuring it.
            // Dolby Vision profiles 4 and 7 (dual layer, from Blu-rays) can't be decoded by Apple
            // devices. Repackaged MKVs are converted already; anything else goes straight to VLC.
            if let profile = format.dolbyVisionProfile, profile == 4 || profile == 7,
               let self, self.formatBadge.isEmpty {
                self.failOver(note: "Apple devices can't play Dolby Vision profile \(profile) in this kind of file, so VLC took over.")
                return
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.showFormatBadge(seen: seen)
            // Apple's player shows a placeholder when it has no picture: video it can't decode,
            // or data arriving too slowly. If there's still no picture after 10 seconds, hand over.
            for _ in 0 ..< 9 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, item === self.player?.currentItem, item.status == .readyToPlay else { return }
                // Playing on an AirPlay TV: the picture is on the TV, not here.
                if self.player?.isExternalPlaybackActive == true { return }
                if item.presentationSize != .zero { return }
            }
            guard let self, item === self.player?.currentItem, item.presentationSize == .zero,
                  self.player?.isExternalPlaybackActive != true,
                  item.tracks.contains(where: { $0.assetTrack?.mediaType == .video }) else { return }
            var facts: [String] = []
            if let profile = format.dolbyVisionProfile { facts.append("Dolby Vision profile \(profile)") }
            let buffered = item.loadedTimeRanges.map(\.timeRangeValue).reduce(0.0) { $0 + $1.duration.seconds }
            facts.append(String(format: "%.0fs loaded", buffered))
            facts.append(String(format: "position %.0fs", self.player?.currentTime().seconds ?? 0))
            if let waiting = self.player?.reasonForWaitingToPlay { facts.append("waiting: \(waiting.rawValue)") }
            self.failOver(note: "Apple's player showed no picture after 10 seconds (\(facts.joined(separator: ", "))), so VLC took over.")
        }
    }

    /// What Apple's player itself found in the video: "Dolby Vision", "HDR10", "HLG",
    /// "SDR", or nil if it doesn't say.
    private static func videoRange(of item: AVPlayerItem) async -> String? {
        await videoFormat(of: item).range
    }

    /// The video's range as Apple's player sees it, plus its Dolby Vision profile if any.
    private static func videoFormat(of item: AVPlayerItem) async -> (range: String?, dolbyVisionProfile: Int?) {
        var tracks = item.tracks.compactMap(\.assetTrack).filter { $0.mediaType == .video }
        if tracks.isEmpty { tracks = (try? await item.asset.loadTracks(withMediaType: .video)) ?? [] }
        for track in tracks {
            guard let descriptions = try? await track.load(.formatDescriptions) else { continue }
            for description in descriptions {
                let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
                let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]
                let record = (atoms?["dvcC"] ?? atoms?["dvvC"]) as? Data
                let profile = record.flatMap { $0.count > 2 ? Int($0[$0.startIndex + 2] >> 1) : nil }
                let subtype = CMFormatDescriptionGetMediaSubType(description)
                if record != nil || subtype == FourCharCode(0x6476_6831) || subtype == FourCharCode(0x6476_6865) {
                    return ("Dolby Vision", profile)
                }
            }
        }
        return (await legacyRange(of: item), nil)
    }

    private static func legacyRange(of item: AVPlayerItem) async -> String? {
        var tracks = item.tracks.compactMap(\.assetTrack).filter { $0.mediaType == .video }
        if tracks.isEmpty { tracks = (try? await item.asset.loadTracks(withMediaType: .video)) ?? [] }
        for track in tracks {
            guard let descriptions = try? await track.load(.formatDescriptions) else { continue }
            for description in descriptions {
                let subtype = CMFormatDescriptionGetMediaSubType(description)
                if subtype == FourCharCode(0x6476_6831) || subtype == FourCharCode(0x6476_6865) {   // dvh1, dvhe
                    return "Dolby Vision"
                }
                let extensions = CMFormatDescriptionGetExtensions(description) as? [String: Any] ?? [:]
                if extensions.keys.contains(where: { $0.contains("dvcC") || $0.contains("dvvC") }) {
                    return "Dolby Vision"
                }
                let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any]
                if atoms?.keys.contains(where: { $0 == "dvcC" || $0 == "dvvC" }) == true { return "Dolby Vision" }
                let transfer = CMFormatDescriptionGetExtension(description,
                    extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) { return "HDR10" }
                if transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String) { return "HLG" }
                if transfer != nil { return "SDR" }
            }
        }
        return nil
    }

    private func showFormatBadge(seen: String?) {
        var edrHeadroom: CGFloat?
        if #available(iOS 16.0, *), let screen = view.window?.windowScene?.screen {
            edrHeadroom = screen.currentEDRHeadroom
        }
        // Title: what the file is, or failing that what Apple's player found.
        // "Dolby Vision (converted from…)": the part in brackets becomes a note underneath.
        var features = formatBadge.map { $0.components(separatedBy: " (")[0] }
        if features.isEmpty, let seen, seen != "SDR" { features = [seen] }
        guard !features.isEmpty else { return }
        let video = features.first { $0.hasPrefix("Dolby Vision") || $0.hasPrefix("HDR") || $0 == "HLG" }

        var notes: [String] = []
        for feature in formatBadge {
            guard let open = feature.range(of: " ("), feature.hasSuffix(")") else { continue }
            let note = feature[open.upperBound...].dropLast()
            notes.append(note.prefix(1).uppercased() + note.dropFirst() + ".")
        }
        if video != nil {
            if ProcessInfo.processInfo.isLowPowerModeEnabled {
                notes.append("Low Power Mode is on, so iPadOS shows this in standard range.")
            } else if !AVPlayer.eligibleForHDRPlayback {
                notes.append("This screen can't show HDR right now, so it plays in standard range.")
            } else if seen == "SDR" {
                notes.append("Apple's player is treating this video as standard range.")
            } else if let headroom = edrHeadroom {
                // How much brighter than normal white the screen is allowed to go right now:
                // the real sign that it switched into HDR.
                notes.append(headroom > 1.05
                    ? String(format: "HDR is on: bright highlights can go up to %.1f× brighter than normal white.", headroom)
                    : "The video is HDR, but the screen hasn't switched into HDR mode.")
            } else if seen != nil {
                notes.append("HDR is on.")
            }
            if let note = brightnessNote ?? brightnessFailure { notes.append(note) }
        }

        let title = UILabel()
        title.text = features.joined(separator: "  ·  ")
        // The badges (Dolby Vision, HDR10…), drawn in SwiftUI.
        let badges = UIHostingController(rootView: FormatBadgeRow(features: features))
        badges.view.backgroundColor = .clear
        badges.sizingOptions = .intrinsicContentSize
        let header = badges.view!
        header.setContentHuggingPriority(.required, for: .horizontal)
        header.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [header])
        stack.axis = .vertical
        stack.alignment = .trailing
        stack.spacing = 8
        if !notes.isEmpty {
            let detail = UILabel()
            detail.text = notes.joined(separator: "\n")
            detail.font = .preferredFont(forTextStyle: .footnote)
            detail.textColor = UIColor.white.withAlphaComponent(0.85)
            detail.textAlignment = .right
            detail.layer.shadowColor = UIColor.black.cgColor
            detail.layer.shadowOpacity = 0.7
            detail.layer.shadowRadius = 3
            detail.layer.shadowOffset = CGSize(width: 0, height: 1)
            detail.numberOfLines = 0
            stack.addArrangedSubview(detail)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false

        // No box behind it: just the badges, top right, like other players.
        let pill = UIView()
        pill.backgroundColor = .clear
        pill.isUserInteractionEnabled = false
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(stack)
        pill.accessibilityLabel = ([title.text ?? ""] + notes).joined(separator: ". ")
        pill.alpha = 0
        pill.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
        view.addSubview(pill)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: pill.topAnchor),
            stack.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            pill.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -28),
            pill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            pill.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.5),
        ])
        UIAccessibility.post(notification: .announcement, argument: pill.accessibilityLabel)
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0) {
            pill.alpha = 1
            pill.transform = .identity
        }
        UIView.animate(withDuration: 0.6, delay: 7, options: [.allowUserInteraction]) {
            pill.alpha = 0
        } completion: { _ in
            pill.removeFromSuperview()
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    private func failOver(_ reported: NSError? = nil, note: String? = nil) {
        guard let onFailed, !failedOver else { return }
        if note == nil, let retry = retryURL, let player {
            // Try once more, skipping the main playlist, before handing over to VLC.
            retryURL = nil
            firstFailure = failureDetail(reported)
            let now = player.currentTime().seconds
            let item = makeItem(retry)
            player.replaceCurrentItem(with: item)
            observe(item, resumeAt: now.isFinite && now > 1 ? now : startAt)
            player.play()
            return
        }
        failedOver = true
        ended = true   // not a real end of playback: don't report it
        let position = player?.currentTime().seconds ?? 0
        var detail = failureDetail(reported)
        if let firstFailure {
            detail = "First try (media playlist): \(firstFailure) · Second try (main playlist): \(detail ?? "no details")"
        }
        if let playlistInfo { detail = (detail.map { $0 + " · " } ?? "") + playlistInfo }
        if let note { detail = note }
        report()
        player?.pause()
        onFailed(position.isFinite ? position : 0, detail)
    }

    /// Apple's own words for what went wrong, with error codes, to show and to report.
    private func failureDetail(_ reported: NSError?) -> String? {
        var parts: [String] = []
        if let error = reported ?? (player?.currentItem?.error as NSError?) {
            parts.append(error.localizedDescription)
            if let reason = error.localizedFailureReason { parts.append(reason) }
            var codes = "\(error.domain) \(error.code)"
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                codes += ", \(underlying.domain) \(underlying.code)"
            }
            parts.append(codes)
        }
        if let event = player?.currentItem?.errorLog()?.events.last {
            var log = "\(event.errorDomain) \(event.errorStatusCode)"
            if let comment = event.errorComment, !comment.isEmpty { log += " \(comment)" }
            if let uri = event.uri { log += " at \(uri)" }
            parts.append(log)
        }
        if let url = (player?.currentItem?.asset as? AVURLAsset)?.url {
            let requests = LocalStreamProxy.shared.requestLog(for: url)
            parts.append(requests.isEmpty ? "Requests: none reached Cinestash (\(url.absoluteString))"
                                          : "Requests: " + requests.joined(separator: "; "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var autoPlayNext: Bool { UserDefaults.standard.object(forKey: SettingsKeys.autoPlayNext) as? Bool ?? true }

    private func tick() {
        guard let player, let item = player.currentItem else { return }
        let position = player.currentTime().seconds
        let duration = item.duration.seconds.isFinite ? item.duration.seconds : 0
        if Date().timeIntervalSince(lastReport) >= 5 {
            lastReport = Date()
            onProgress(position, duration)
        }

        skipIntroButton.isHidden = !(session.isEpisode && !introSkipped && position > 5 && position < 600)
        nextButton.isHidden = !(session.next != nil && duration > 0 && duration - position <= 40 && !nextCancelled)
    }

    // Skip Intro / Next Episode buttons over Apple's player.
    private lazy var skipIntroButton = overlayButton("Skip Intro", symbol: "forward.fill") { [weak self] in
        guard let self, let player = self.player else { return }
        self.introSkipped = true   // the next tick hides the button
        let skip = UserDefaults.standard.object(forKey: SettingsKeys.skipIntroSeconds) as? Double ?? 85
        player.seek(to: CMTime(seconds: player.currentTime().seconds + skip, preferredTimescale: 600))
    }
    private lazy var nextButton = overlayButton("Next Episode", symbol: "forward.end.fill") { [weak self] in
        guard let self, let next = self.session.next else { return }
        self.goToNext(next)
    }

    private func overlayButton(_ title: String, symbol: String, action: @escaping () -> Void) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.image = UIImage(systemName: symbol)
        config.imagePadding = 8
        config.baseBackgroundColor = UIColor.black.withAlphaComponent(0.6)
        config.baseForegroundColor = .white
        config.cornerStyle = .medium
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
        button.isHidden = true
        button.translatesAutoresizingMaskIntoConstraints = false
        return button
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let stack = UIStackView(arrangedSubviews: [skipIntroButton, nextButton])
        stack.axis = .vertical
        stack.spacing = 10
        stack.alignment = .trailing
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -90),
        ])

        // Subtitles sit over the picture, under Apple's controls.
        if let overlay = contentOverlayView {
            overlay.addSubview(subtitleLabel)
            NSLayoutConstraint.activate([
                subtitleLabel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.safeAreaLayoutGuide.leadingAnchor, constant: 24),
                subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: overlay.safeAreaLayoutGuide.trailingAnchor, constant: -24),
                subtitleLabel.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -28),
            ])
        }

        view.addSubview(trackStack)
        NSLayoutConstraint.activate([
            trackStack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            trackStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
        ])
        updateTrackMenus()
        let tap = UITapGestureRecognizer(target: self, action: #selector(revealTrackButtons))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        view.addGestureRecognizer(tap)
        revealTrackButtons()
    }

    private func didFinish() {
        report()
        if let next = session.next, autoPlayNext, !nextCancelled { goToNext(next) }
    }

    private func goToNext(_ next: PlayableItem) {
        guard !advanced else { return }
        advanced = true
        report()
        reportEnded()
        onPlayNext(next)
    }

    private func report() {
        guard let player, let item = player.currentItem else { return }
        let position = player.currentTime().seconds
        let duration = item.duration.seconds
        onProgress(position, duration.isFinite ? duration : 0)
    }

    private func reportEnded() {
        guard !ended, let player, let item = player.currentItem else { return }
        ended = true
        let duration = item.duration.seconds
        onEnded?(player.currentTime().seconds, duration.isFinite ? duration : 0)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        report()
        reportEnded()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let subtitleObserver { player?.removeTimeObserver(subtitleObserver) }
        subtitleObserver = nil
        hideTask?.cancel()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        timeObserver = nil
        endObserver = nil
        statusObserver = nil
        player?.pause()
        // Without this, Control Center keeps showing an empty Cinestash player after closing.
        player?.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}

private extension UIFont {
    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

/// Videos opened from other apps ("Open With" in Files). They play in place, without copying the
/// file, and are remembered by a bookmark so Continue Watching can resume them later.
@MainActor
enum OpenedFiles {
    /// Stands in for a source: progress keys of opened files use this ID.
    static let sourceID = UUID(uuidString: "0FE1F11E-0000-4000-8000-0000000F11E5")!
    private static let store = "openedFileBookmarks"
    /// Files we currently hold access to (released when the app quits).
    private static var accessing: [String: URL] = [:]

    /// Remembers the file and returns what to play, or nil if it can't be read.
    static func add(_ url: URL) -> PlayableItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return nil
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize.map(Int64.init)
        // Same name and size = same film, so resume works when it's opened again.
        let id = "\(url.lastPathComponent)|\(size ?? 0)"
        if scoped { accessing[id] = url }
        if let bookmark = try? url.bookmarkData() {
            var all = UserDefaults.standard.dictionary(forKey: store) as? [String: Data] ?? [:]
            all[id] = bookmark
            UserDefaults.standard.set(all, forKey: store)
        }
        let file = RemoteItem(id: id, name: url.lastPathComponent, isFolder: false, size: size,
                              modified: values?.contentModificationDate)
        return PlayableItem(sourceID: sourceID, file: file, title: url.deletingPathExtension().lastPathComponent)
    }

    /// The file's location if this item was opened from another app.
    static func url(for item: PlayableItem) -> URL? {
        guard item.sourceID == sourceID else { return nil }
        if let url = accessing[item.file.id] { return url }
        guard let data = (UserDefaults.standard.dictionary(forKey: store) as? [String: Data])?[item.file.id] else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if url.startAccessingSecurityScopedResource() { accessing[item.file.id] = url }
        return url
    }
}
