import ActivityKit
import WidgetKit
import SwiftUI

/// Lock Screen and Dynamic Island view for downloads in progress.
struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            LockScreenDownloadView(state: context.state, isStale: context.isStale)
                .padding(16)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.orange)
                .widgetURL(URL(string: "cinestash://downloads"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: context.state.finished ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                        .font(.title2).foregroundStyle(.orange)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.fraction, format: .percent.precision(.fractionLength(0)))
                        .font(.title3.weight(.semibold)).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.title).font(.headline).lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: context.state.fraction).tint(.orange)
                        Text(detail(context.state, isStale: context.isStale)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 8)   // clear of the rounded corners, which cut off the first digit
                }
            } compactLeading: {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
            } compactTrailing: {
                Text(context.state.fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.weight(.semibold)).monospacedDigit()
            } minimal: {
                ProgressView(value: context.state.fraction)
                    .progressViewStyle(.circular)
                    .tint(.orange)
            }
            .widgetURL(URL(string: "cinestash://downloads"))
        }
    }
}

private func detail(_ state: DownloadActivityAttributes.ContentState, isStale: Bool) -> String {
    // No news for a minute (e.g. the app was closed): old numbers would look like a download still running.
    if isStale, !state.finished { return "Paused · open Cinestash to carry on" }
    guard state.othersCount > 0, !state.finished else { return state.detail }
    return state.detail + " · \(state.othersCount) more"
}

private struct LockScreenDownloadView: View {
    let state: DownloadActivityAttributes.ContentState
    let isStale: Bool

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color.orange.opacity(0.25), lineWidth: 4)
                Circle().trim(from: 0, to: max(0.02, state.fraction))
                    .stroke(Color.orange, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: state.finished ? "checkmark" : "arrow.down")
                    .font(.system(size: 14, weight: .bold)).foregroundStyle(.orange)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.title).font(.headline).foregroundStyle(.white).lineLimit(1)
                if let subtitle = state.subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
                Text(detail(state, isStale: isStale)).font(.caption).foregroundStyle(.white.opacity(0.7)).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 0)
            if !state.finished {
                Text(state.fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.title3.weight(.semibold)).foregroundStyle(.white).monospacedDigit()
            }
        }
    }
}
