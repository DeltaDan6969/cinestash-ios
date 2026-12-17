import SwiftUI
import SwiftData
import AVKit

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

/// Resolves a file into a playable URL, picks an engine and presents the player full screen.
@MainActor
final class PlaybackCoordinator: ObservableObject {
    @Published var isPreparing = false
    @Published var errorMessage: String?

    private let registry: SourceRegistry
    private let context: ModelContext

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
                let source = try registry.source(id: item.sourceID)
                let request = try await source.playbackRequest(for: item.file)
                let url: URL
                if !request.needsProxy {
                    url = request.url
                } else {
                    url = try await LocalStreamProxy.shared.localURL(for: request)
                }
                let progress = progressRecord(for: item)
                let resume = fromStart ? 0 : (progress.isInProgress ? progress.position : 0)
                present(url: url, item: item, resumeAt: resume)
            } catch SourceError.cancelled {
            } catch {
                errorMessage = error.localizedDescription
            }
        }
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
    }

    /// Marks library items watched or unwatched by hand.
    func setWatched(_ items: [LibraryItem], _ watched: Bool) {
        for item in items {
            let record = progressRecord(for: item.playable())
            record.watched = watched
            record.position = 0
            if watched { record.updatedAt = Date() }
        }
        try? context.save()
    }

    // MARK: Presentation

    private func present(url: URL, item: PlayableItem, resumeAt: Double) {
        let preference = EnginePreference(rawValue: UserDefaults.standard.string(forKey: SettingsKeys.enginePreference) ?? "") ?? .automatic
        let useNative = preference == .automatic && VideoFormats.isNative(item.file.name)
        let onProgress: (Double, Double) -> Void = { [weak self] position, duration in
            self?.saveProgress(for: item, position: position, duration: duration)
        }

        let controller: UIViewController
        if useNative {
            controller = NativePlayerController(url: url, title: item.title, resumeAt: resumeAt, onProgress: onProgress)
        } else {
            let model = VLCPlayerModel(url: url, resumeAt: resumeAt, onProgress: onProgress)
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
    private let onProgress: (Double, Double) -> Void
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?

    init(url: URL, title: String, resumeAt: Double, onProgress: @escaping (Double, Double) -> Void) {
        self.onProgress = onProgress
        super.init(nibName: nil, bundle: nil)

        let item = AVPlayerItem(url: url)
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        item.externalMetadata = [titleItem]

        let player = AVPlayer(playerItem: item)
        self.player = player
        allowsPictureInPicturePlayback = true
        canStartPictureInPictureAutomaticallyFromInline = true

        statusObserver = item.observe(\.status, options: [.new]) { item, _ in
            guard item.status == .readyToPlay else { return }
            DispatchQueue.main.async {
                if resumeAt > 0 {
                    player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600))
                }
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] time in
            self?.report()
        }
        player.play()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func report() {
        guard let player, let item = player.currentItem else { return }
        let position = player.currentTime().seconds
        let duration = item.duration.seconds
        onProgress(position, duration.isFinite ? duration : 0)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        report()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObserver = nil
        player?.pause()
    }
}
