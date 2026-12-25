import Foundation
import ActivityKit

/// What the download Live Activity shows.
struct DownloadActivityState {
    var title: String
    var subtitle: String?
    var fraction: Double
    var detail: String
    var othersCount: Int
}

/// Starts, updates and ends the download Live Activity. Does nothing when the widget
/// extension (which draws it) isn't part of the build, or Live Activities are turned off.
@MainActor
final class DownloadActivityController {
    static let shared = DownloadActivityController()
    private var activity: Activity<DownloadActivityAttributes>?

    private lazy var isAvailable: Bool = {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let contents = try? FileManager.default.contentsOfDirectory(atPath: plugins.path) else { return false }
        return contents.contains { $0.hasSuffix(".appex") }
    }()

    func show(_ state: DownloadActivityState) {
        guard isAvailable, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let content = ActivityContent(state: DownloadActivityAttributes.ContentState(
            title: state.title, subtitle: state.subtitle, fraction: state.fraction,
            detail: state.detail, othersCount: state.othersCount), staleDate: Date().addingTimeInterval(60))
        // Keep exactly one. After the app is relaunched, or once the last one has gone stale (no update for
        // a minute while the app was in the background), carry on with the one already on the Lock Screen
        // instead of starting another: that's what left several copies at different percentages.
        let live = Activity<DownloadActivityAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        if activity == nil || !(live.contains { $0.id == activity?.id }) { activity = live.first }
        // Every other one, including a "Paused" card left on the Lock Screen by suspend().
        for extra in Activity<DownloadActivityAttributes>.activities where extra.id != activity?.id {
            Task { await extra.end(nil, dismissalPolicy: .immediate) }
        }
        if let activity {
            Task { await activity.update(content) }
        } else {
            activity = try? Activity.request(attributes: DownloadActivityAttributes(), content: content, pushType: nil)
        }
    }

    /// The app is about to be suspended: leaves the Dynamic Island now, and says so on the Lock Screen for a while.
    func suspend() async {
        guard let activity else { return }
        self.activity = nil
        var paused = activity.content.state
        paused.detail = String(localized: "Paused · open Cinestash to carry on")
        await activity.end(ActivityContent(state: paused, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(15 * 60)))
    }

    func end(finished: Bool) {
        let others = Activity<DownloadActivityAttributes>.activities.filter { $0.id != activity?.id }
        for old in others { Task { await old.end(nil, dismissalPolicy: .immediate) } }
        guard let activity else { return }
        self.activity = nil
        guard finished else {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        var final = activity.content.state
        final.finished = true
        final.fraction = 1
        final.detail = String(localized: "Downloads finished")
        Task { await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(30))) }
    }
}
