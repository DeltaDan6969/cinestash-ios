import Foundation
import BackgroundTasks
import Network
import SwiftData

/// Keeps the next few episodes of the shows you're watching saved on the device, so they play
/// offline. Runs on Wi-Fi when the app goes to the background, and overnight while charging.
/// Watched episodes are removed as before (Settings → Downloads → remove when watched).
@MainActor
enum SmartDownloads {
    static let enabledKey = "smartDownloads"
    static let countKey = "smartDownloadsCount"

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    /// Episodes to keep ready per show.
    static var perShow: Int { max(1, min(5, UserDefaults.standard.object(forKey: countKey) as? Int ?? 2)) }

    /// Listed under BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "cinestash") + ".smartdownloads" }

    nonisolated(unsafe) private static let monitor: NWPathMonitor = {
        let monitor = NWPathMonitor()
        monitor.start(queue: DispatchQueue(label: "cinestash.network"))
        return monitor
    }()

    /// On Wi-Fi or Ethernet, not a phone hotspot or mobile data.
    static var onUnmeteredNetwork: Bool {
        let path = monitor.currentPath
        return path.status == .satisfied && !path.isExpensive && !path.isConstrained
    }

    static func register() {
        _ = monitor
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: launch)
    }

    /// Runs on a background queue when iOS wakes the app.
    nonisolated private static func launch(_ task: BGTask) {
        guard let task = task as? BGProcessingTask else {
            task.setTaskCompleted(success: false)
            return
        }
        let work = Task { @MainActor in
            run()
            // Give the downloads time to get going.
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            schedule()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }

    /// Asks iOS for time overnight, on power and a network.
    static func schedule() {
        guard isEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// The episodes that should be on the device: for every show watched in the last month,
    /// the next few unwatched ones.
    static func plan(context: ModelContext) -> [LibraryItem] {
        let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? []).allowedForProfile()
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let watch = WatchIndex(progress)
        let recent = Date().addingTimeInterval(-30 * 86_400)
        let activeKeys = Set(progress.filter { $0.updatedAt > recent && ($0.position > 0 || $0.isWatched) }.map(\.key))
        var wanted: [LibraryItem] = []
        for (_, show) in Dictionary(grouping: episodes, by: \.showGroupKey) {
            guard show.contains(where: { activeKeys.contains($0.key) }) else { continue }
            let ordered = show.sortedByEpisode()
            guard let next = watch.upNext(show), let start = ordered.firstIndex(where: { $0.key == next.key }) else { continue }
            wanted += ordered[start...].filter { !watch.isWatched($0) }.prefix(perShow)
        }
        return wanted
    }

    /// Queues what's missing. Needs Pro (downloads are a Pro feature) and an unmetered network.
    static func run() {
        guard isEnabled, Store.isProCached, onUnmeteredNetwork, let services = AppServices.shared else { return }
        let downloads = services.downloads
        let missing = plan(context: services.container.mainContext).filter { item in
            switch downloads.state(of: item.key) {
            case .done?, .downloading?, .queued?: return false
            default: return true
            }
        }
        if !missing.isEmpty { downloads.download(missing) }
    }
}
