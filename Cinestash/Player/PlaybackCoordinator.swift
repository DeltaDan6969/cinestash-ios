import SwiftUI
import SwiftData
import AVKit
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
                let url: URL
                if let downloaded = localFile?(item.progressKey) {
                    // Saved on the device: plays offline, no cloud needed.
                    url = downloaded
                } else {
                    let source = try registry.source(id: item.sourceID)
                    let request = try await source.playbackRequest(for: item.file)
                    if request.needsProxy {
                        url = try await LocalStreamProxy.shared.localURL(for: request)
                    } else {
                        url = request.url
                    }
                }
                let progress = progressRecord(for: item)
                let resume = fromStart || progress.isWatched ? 0 : (progress.isInProgress ? progress.position : 0)
                let remuxed = await appleRemuxURL(for: item.file, sourceURL: url)
                present(url: url, session: session(for: item), resumeAt: resume, remuxed: remuxed)
            } catch SourceError.cancelled {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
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
        return PlayerSession(item: item, next: next, isEpisode: library.kind == .episode,
                             memoryKey: library.kind == .episode ? library.showGroupKey : library.key,
                             sidecarSubtitles: library.subtitleFiles,
                             movieTMDB: library.kind == .movie ? library.tmdbID : nil,
                             showTMDB: library.kind == .episode ? library.tmdbID : nil,
                             season: library.season, episode: library.episode)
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
    private func appleRemuxURL(for file: RemoteItem, sourceURL: URL) async -> URL? {
        let enabled = UserDefaults.standard.object(forKey: SettingsKeys.appleRemux) as? Bool ?? true
        guard enabled, enginePreference == .automatic, VideoFormats.ext(file.name) == "mkv" else { return nil }
        do {
            let session = try await withTimeout(seconds: 25) { () async throws -> HLSRemuxSession in
                let source: RemuxByteSource
                if sourceURL.isFileURL {
                    source = try FileByteSource(url: sourceURL)
                } else {
                    source = try await HTTPByteSource.open(sourceURL)
                }
                return try await HLSRemuxSession.prepare(source: source)
            }
            guard !session.plan.features.isEmpty else { return nil }   // nothing to gain over VLC
            return try await LocalStreamProxy.shared.localURL(for: session)
        } catch {
            remuxLog.notice("Apple player repackaging skipped: \(error.localizedDescription, privacy: .public)")
            return nil
        }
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

    private func present(url: URL, session: PlayerSession, resumeAt: Double, remuxed: URL? = nil, forceVLC: Bool = false) {
        let item = session.item
        // Apple's player can't load subtitle files from the cloud, so VLC takes files that have them.
        let useNative = !forceVLC && (remuxed != nil
            || (enginePreference == .automatic && VideoFormats.isNative(item.file.name) && session.sidecarSubtitles.isEmpty))
        let onProgress: (Double, Double) -> Void = { [weak self] position, duration in
            self?.saveProgress(for: item, position: position, duration: duration)
        }
        let onPlayNext: (PlayableItem) -> Void = { [weak self] next in self?.playNext(next) }

        let controller: UIViewController
        if useNative {
            let native = NativePlayerController(url: remuxed ?? url, session: session, resumeAt: resumeAt,
                                                onProgress: onProgress, onPlayNext: onPlayNext)
            native.onEnded = { [weak self] position, duration in self?.playbackEnded(item, position: position, duration: duration) }
            if remuxed != nil {
                // If Apple's player can't handle the repackaged stream, carry on in VLC.
                native.onFailed = { [weak self, weak native] position in
                    let resume = position > 1 ? position : resumeAt
                    native?.dismiss(animated: false) {
                        self?.present(url: url, session: session, resumeAt: resume, forceVLC: true)
                    }
                }
            }
            controller = native
        } else {
            let model = VLCPlayerModel(url: url, session: session, resumeAt: resumeAt,
                                       onProgress: onProgress, onPlayNext: onPlayNext)
            model.loadSidecar = { [weak self] file in await self?.localSubtitle(file, sourceID: item.sourceID) }
            model.onEnded = { [weak self] position, duration in self?.playbackEnded(item, position: position, duration: duration) }
            let host = UIHostingController(rootView: VLCPlayerScreen(model: model, title: item.title))
            host.view.backgroundColor = .black
            controller = host
        }
        controller.modalPresentationStyle = .fullScreen
        Self.topViewController()?.present(controller, animated: true)
    }

    static func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// Apple's player: best for MP4/MOV/HLS, HDR, Dolby Vision, AirPlay and Picture in Picture.
final class NativePlayerController: AVPlayerViewController {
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
    /// Called (once) with the current position if the stream can't be played.
    var onFailed: ((Double) -> Void)?
    private var failedOver = false
    private var failObserver: NSObjectProtocol?

    init(url: URL, session: PlayerSession, resumeAt: Double,
         onProgress: @escaping (Double, Double) -> Void, onPlayNext: @escaping (PlayableItem) -> Void) {
        self.session = session
        self.onProgress = onProgress
        self.onPlayNext = onPlayNext
        super.init(nibName: nil, bundle: nil)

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

        let player = AVPlayer(playerItem: item)
        self.player = player
        allowsPictureInPicturePlayback = true
        canStartPictureInPictureAutomaticallyFromInline = true
        speeds = [0.5, 0.75, 1, 1.25, 1.5, 2].map { AVPlaybackSpeed(rate: $0, localizedName: "\($0)×") }

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            if item.status == .failed {
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.failOver() } }
                return
            }
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                if resumeAt > 0 {
                    player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 1), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didFinish() }
        }
        failObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.failOver() }
        }
        player.play()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func failOver() {
        guard let onFailed, !failedOver else { return }
        failedOver = true
        ended = true   // not a real end of playback: don't report it
        let position = player?.currentTime().seconds ?? 0
        report()
        player?.pause()
        onFailed(position.isFinite ? position : 0)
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
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        failObserver = nil
        timeObserver = nil
        endObserver = nil
        statusObserver = nil
        player?.pause()
    }
}
