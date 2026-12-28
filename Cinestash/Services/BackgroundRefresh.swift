import Foundation
import BackgroundTasks
import UserNotifications
import SwiftData

/// Checks the library for new videos while the app is closed (iOS decides when, usually
/// a few times a day) and posts a notification for new episodes and movies.
enum BackgroundRefresh {
    /// Listed under BGTaskSchedulerPermittedIdentifiers in Info.plist.
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "cinestash") + ".refresh" }

    static var isEnabled: Bool { UserDefaults.standard.object(forKey: SettingsKeys.backgroundRefresh) as? Bool ?? true }
    static var notifies: Bool { UserDefaults.standard.bool(forKey: SettingsKeys.notifyNewVideos) }

    /// Call once while the app launches.
    @MainActor
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: launch)
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
    }

    /// Asks iOS to wake the app in a few hours. Call when the app goes to the background.
    static func schedule() {
        guard isEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 4 * 3600)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Asks for permission to post notifications. Returns whether it was granted.
    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    /// Runs on a background queue when iOS wakes the app.
    private static func launch(_ task: BGTask) {
        guard let task = task as? BGAppRefreshTask else {
            task.setTaskCompleted(success: false)
            return
        }
        schedule()   // the next one
        let work = Task { @MainActor in
            let added = await AppServices.shared.scanner.backgroundRefresh()
            if notifies { await notify(added) }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            work.cancel()
            Task { @MainActor in AppServices.shared.scanner.cancel() }
        }
    }

    /// One notification per show ("2 new episodes of Severance") and one for movies.
    @MainActor
    private static func notify(_ items: [LibraryItem]) async {
        guard !items.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }

        let episodes = items.filter { $0.kind == .episode }
        for (_, group) in Dictionary(grouping: episodes, by: \.showGroupKey).prefix(5) {
            let sorted = group.sortedByEpisode()
            guard let first = sorted.first else { continue }
            let show = first.showTitle ?? first.title
            let content = UNMutableNotificationContent()
            if sorted.count == 1 {
                content.title = String(localized: "New episode of \(show)")
                content.body = first.displayTitle
            } else {
                content.title = "\(sorted.count) new episodes of \(show)"
                content.body = String(localized: "\(sorted[0].displayTitle) and more are ready to watch.")
            }
            content.sound = .default
            content.threadIdentifier = first.showGroupKey
            content.userInfo = ["key": first.key]
            try? await center.add(UNNotificationRequest(identifier: "new-\(first.key)", content: content, trigger: nil))
        }

        let movies = items.filter { $0.kind == .movie }
        if let movie = movies.first {
            let content = UNMutableNotificationContent()
            content.title = movies.count == 1 ? String(localized: "New movie added") : String(localized: "\(movies.count) new movies added")
            content.body = movies.count == 1 ? movie.title
                : movies.prefix(3).map(\.title).joined(separator: ", ") + (movies.count > 3 ? "…" : "")
            content.sound = .default
            content.threadIdentifier = "movies"
            if movies.count == 1 { content.userInfo = ["key": movie.key] }
            try? await center.add(UNNotificationRequest(identifier: "new-movies-\(movie.key)", content: content, trigger: nil))
        }
    }
}

/// Opens the episode or movie from a tapped notification, and shows banners while the app is open.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let key = response.notification.request.content.userInfo["key"] as? String
        Task { @MainActor in
            if let key, var components = URLComponents(string: "cinestash://play") {
                components.queryItems = [URLQueryItem(name: "key", value: key)]
                if let url = components.url { AppServices.shared.handle(url: url) }
            }
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
