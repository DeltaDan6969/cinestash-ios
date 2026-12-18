import Foundation

/// A short, timestamped record of what the player did while loading and playing
/// ("+2.41 s  Read part 3: 38.2 MB in 1.9 s (161 Mbit/s)"), shown in the playback details.
final class EngineLog: @unchecked Sendable {
    private let start = Date()
    private let lock = NSLock()
    private var entries: [String] = []
    private static let limit = 60

    func add(_ message: String) {
        let line = String(format: "+%.2f s  ", Date().timeIntervalSince(start)) + message
        lock.withLock {
            entries.append(line)
            if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        }
    }

    func recent(_ count: Int) -> [String] { lock.withLock { Array(entries.suffix(count)) } }
    var all: [String] { lock.withLock { entries } }
}
