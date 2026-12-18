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
        playback.onPlaybackEnded = { [trakt, downloads] item, position, duration in
            trakt.scrobbleStop(key: item.progressKey, position: position, duration: duration)
            downloads.removeIfWatched(item.progressKey)
        }
        Self.shared = self
    }

    /// Runs once the first window is up.
    func didLaunch() {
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
        guard url.scheme == "cinestash", url.host == "play",
              let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "key" })?.value else { return }
        whenReady { self.playback.play(libraryKey: key) }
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
