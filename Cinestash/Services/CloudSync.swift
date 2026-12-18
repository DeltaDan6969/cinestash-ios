import Foundation
import SwiftData

/// Syncs watch progress between the user's devices through iCloud key-value storage.
///
/// Items are matched by TMDB id (or file name), not by source, because the same
/// cloud account gets a different id on each device. Entries are spread over a few
/// keys to stay within iCloud's limits; the newest change wins.
@MainActor
final class CloudSync {
    private struct Entry: Codable {
        var p: Double       // position (seconds)
        var d: Double       // duration
        var w: Bool         // watched
        var u: Date         // updated
    }

    private let store = NSUbiquitousKeyValueStore.default
    private let context: ModelContext
    private static let buckets = 16
    private static let maxBucketBytes = 60_000

    var isEnabled: Bool {
        Store.isProCached && ProfileStore.isMain
            && (UserDefaults.standard.object(forKey: SettingsKeys.iCloudSync) as? Bool ?? true)
    }
    /// Whether this device is signed in to iCloud.
    var isAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    init(context: ModelContext) {
        self.context = context
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pull() }
        }
        store.synchronize()
    }

    private static func bucketKey(_ id: String) -> String {
        // FNV-1a: stable across launches, unlike hashValue.
        var hash: UInt32 = 2_166_136_261
        for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        return "progress.\(hash % UInt32(buckets))"
    }

    private func load(_ bucket: String) -> [String: Entry] {
        guard let data = store.data(forKey: bucket) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    private func libraryItem(key: String) -> LibraryItem? {
        try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first
    }

    /// Sends one progress change to iCloud.
    func push(_ record: PlaybackProgress) {
        guard isEnabled, let item = libraryItem(key: record.key) else { return }
        let id = item.syncID
        let bucket = Self.bucketKey(id)
        var entries = load(bucket)
        if let existing = entries[id], existing.u >= record.updatedAt { return }
        entries[id] = Entry(p: record.position, d: record.duration, w: record.isWatched, u: record.updatedAt)
        var data = (try? JSONEncoder().encode(entries)) ?? Data()
        // Drop the oldest entries if the bucket grows too large.
        while data.count > Self.maxBucketBytes, let oldest = entries.min(by: { $0.value.u < $1.value.u })?.key {
            entries[oldest] = nil
            data = (try? JSONEncoder().encode(entries)) ?? Data()
        }
        store.set(data, forKey: bucket)
    }

    /// Applies changes made on other devices.
    func pull() {
        guard isEnabled else { return }
        var remote: [String: Entry] = [:]
        for i in 0..<Self.buckets {
            remote.merge(load("progress.\(i)")) { a, b in a.u >= b.u ? a : b }
        }
        guard !remote.isEmpty else { return }
        let items = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let local = Dictionary(progress.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for item in items {
            guard let entry = remote[item.syncID] else { continue }
            if let record = local[item.key] {
                guard record.updatedAt < entry.u.addingTimeInterval(-1) else { continue }
                record.position = entry.p
                if entry.d > 0 { record.duration = entry.d }
                record.watched = entry.w
                record.updatedAt = entry.u
            } else {
                let playable = item.playable()
                let record = PlaybackProgress(key: item.key, sourceID: item.sourceID, fileID: item.fileID,
                                              fileName: item.fileName, title: playable.title)
                record.subtitle = playable.subtitle
                record.artworkPath = playable.artworkPath
                record.position = entry.p
                record.duration = entry.d
                record.watched = entry.w
                record.updatedAt = entry.u
                context.insert(record)
            }
            changed = true
        }
        if changed { try? context.save() }
    }

    /// Uploads everything (e.g. after turning sync on).
    func pushAll() {
        for record in (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? [] { push(record) }
    }
}
