import SwiftUI
import SwiftData

/// Creates the app's services once and wires them together. Also reachable from
/// Siri/Shortcuts intents and widget links, which run outside the SwiftUI view tree.
@MainActor
final class AppServices {
    static private(set) var shared: AppServices!

    let container: ModelContainer
    let registry: SourceRegistry
    let playback: PlaybackCoordinator
    let scanner: LibraryScanner
    let downloads: DownloadManager
    let sync: CloudSync
    let trakt: TraktService
    let lock: AppLock
    let widget: WidgetPublisher

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(for: SourceAccount.self, LibraryFolder.self, LibraryItem.self,
                                           PlaybackProgress.self, DownloadRecord.self)
        } catch {
            fatalError("Could not open the database: \(error)")
        }
        self.container = container
        let context = container.mainContext
        registry = SourceRegistry(context: context)
        playback = PlaybackCoordinator(registry: registry, context: context)
        scanner = LibraryScanner(registry: registry, context: context)
        downloads = DownloadManager(registry: registry, context: context)
        sync = CloudSync(context: context)
        trakt = TraktService(context: context)
        lock = AppLock()
        widget = WidgetPublisher(context: context)

        playback.localFile = { [downloads] key in downloads.localURL(for: key) }
        playback.onProgressSaved = { [sync, widget] record in
            sync.push(record)
            widget.scheduleUpdate()
        }
        Watchlist.shared.trakt = trakt
        playback.onWatchedChanged = { [trakt, downloads] items, watched in
            trakt.setWatched(items, watched)
            if watched { downloads.removeWatched(keys: items.map(\.key)) }
        }
        playback.onPlaybackEnded = { [trakt, downloads, container] item, position, duration in
            trakt.scrobbleStop(key: item.progressKey, position: position, duration: duration)
            Task { await LinkedTVs.shared.syncProgress(context: container.mainContext) }
            downloads.removeIfWatched(item.progressKey)
            // Finished an episode: fetch the next ones while on Wi-Fi.
            SmartDownloads.run()
        }
        Self.shared = self
    }

    private var launched = false

    /// Runs once the first window is up.
    func didLaunch() {
        guard !launched else { return }
        launched = true
        Diagnostics.shared.start()
        CastManager.shared.setUp()
        sync.pull()
        downloads.resumeInterrupted()
        downloads.removeAllWatched()
        lock.lockIfEnabled()
        Task { await widget.update() }
    }

    // MARK: Entry points for widgets, Siri and Shortcuts

    func handle(url: URL) {
        // A video handed over by another app ("Open With" in Files).
        if url.isFileURL {
            whenReady { self.playback.play(openedFile: url) }
            return
        }
        if url.scheme == "cinestash" && url.host == "tv" {
            guard let link = TVLink(url: url) else { return }
            whenReady { OpenRequest.shared.tvLink = link }
            return
        }
        if url.scheme == "cinestash" && url.host == "downloads" {
            whenReady { OpenRequest.shared.showDownloads = true }
            return
        }
        guard url.scheme == "cinestash",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        switch url.host {
        case "play":
            guard let key = items.first(where: { $0.name == "key" })?.value else { return }
            whenReady { self.playback.play(libraryKey: key) }
        case "open":
            // cinestash://open?id=m:<key> or s:<show>
            guard let id = items.first(where: { $0.name == "id" })?.value else { return }
            whenReady { OpenRequest.shared.open(id, context: self.container.mainContext) }
        default:
            break
        }
    }

    func play(libraryKey key: String) {
        whenReady { self.playback.play(libraryKey: key) }
    }

    /// Opens a film's ("m:<key>") or show's ("s:<group>") page.
    func open(id: String) {
        whenReady { OpenRequest.shared.open(id, context: self.container.mainContext) }
    }

    func continueWatching() -> Bool {
        let context = container.mainContext
        guard let latest = ((try? context.fetch(FetchDescriptor<PlaybackProgress>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))) ?? [])
            .first(where: { $0.isInProgress && !$0.isWatched }) else { return false }
        let key = latest.key
        whenReady { self.playback.play(libraryKey: key) }
        return true
    }

    func playNextEpisode(showKey: String) -> Bool {
        let context = container.mainContext
        let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? [])
            .filter { $0.showGroupKey == showKey }
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        guard let next = WatchIndex(progress).upNext(episodes) ?? episodes.sortedByEpisode().first else { return false }
        let key = next.key
        whenReady { self.playback.play(libraryKey: key) }
        return true
    }

    /// Waits until the app has a window to present the player from.
    private func whenReady(_ action: @escaping () -> Void) {
        Task {
            for _ in 0..<30 {
                if PlaybackCoordinator.topViewController() != nil && !lock.isLocked { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            action()
        }
    }
}
