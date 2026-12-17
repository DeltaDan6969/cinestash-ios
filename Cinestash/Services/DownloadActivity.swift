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
        if let activity, activity.activityState == .active {
            Task { await activity.update(content) }
        } else {
            activity = try? Activity.request(attributes: DownloadActivityAttributes(), content: content, pushType: nil)
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        var final = activity.content.state
        final.finished = true
        final.fraction = 1
        final.detail = "Downloads finished"
        Task { await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: .after(Date().addingTimeInterval(30))) }
    }
}
