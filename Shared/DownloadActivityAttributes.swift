import Foundation
#if canImport(ActivityKit) && os(iOS)
import ActivityKit

/// The Live Activity shown while videos download (Lock Screen and Dynamic Island).
/// Shared by the app (which starts and updates it) and the widget extension (which draws it).
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var title: String
        var subtitle: String?
        var fraction: Double
        /// "1.2 GB left · about 4 min · 6.1 MB/s"
        var detail: String
        /// Other downloads running or waiting.
        var othersCount: Int
        var finished: Bool = false
    }
}
#endif
