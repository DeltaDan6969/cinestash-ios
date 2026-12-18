import Foundation
import MetricKit

/// Collects crash and hang reports from iOS (MetricKit) so users can send them to you.
/// Nothing leaves the device unless the user shares a report.
final class Diagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = Diagnostics()

    static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent("Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func start() {
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            let hangs = payload.hangDiagnostics?.count ?? 0
            guard crashes + hangs > 0 else { continue }
            let kind = crashes > 0 ? "crash" : "hang"
            let stamp = ISO8601DateFormatter().string(from: payload.timeStampEnd).replacingOccurrences(of: ":", with: "-")
            let url = Self.folder.appendingPathComponent("\(kind)-\(stamp).json")
            try? payload.jsonRepresentation().write(to: url)
        }
    }

    static func reports() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    // MARK: Last playback log (for Send Feedback)

    private static var lastPlaybackFile: URL { folder.appendingPathComponent("last-playback.txt") }

    /// Keeps the log of the last video played. Web addresses lose everything after "?" so
    /// signed links and tokens never end up in a report.
    static func saveLastPlayback(title: String, fileName: String, report: String) {
        let cleaned = report.replacingOccurrences(of: #"(https?://[^\s?]+)\?[^\s]*"#, with: "$1?…", options: .regularExpression)
        let text = "\(title)\nFile: \(fileName)\nPlayed: \(Date().formatted())\n\n\(cleaned)"
        try? text.write(to: lastPlaybackFile, atomically: true, encoding: .utf8)
    }

    static func lastPlaybackLog() -> String? {
        try? String(contentsOf: lastPlaybackFile, encoding: .utf8)
    }

    static func deleteAll() {
        for file in reports() { try? FileManager.default.removeItem(at: file) }
    }
}
