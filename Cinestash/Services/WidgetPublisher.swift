import Foundation
import SwiftData
import UIKit
import WidgetKit

/// Keeps the Home Screen widget's Continue Watching list up to date.
@MainActor
final class WidgetPublisher {
    private let context: ModelContext
    private var pending: Task<Void, Never>?

    init(context: ModelContext) { self.context = context }

    /// Coalesces bursts of progress saves into one update.
    func scheduleUpdate() {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await update()
        }
    }

    func update() async {
        guard let dir = WidgetSnapshot.containerURL(group: AppConfig.appGroup) else { return }
        let progress = ((try? context.fetch(FetchDescriptor<PlaybackProgress>(
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))) ?? [])
            .filter { $0.isInProgress && !$0.isWatched }
            .prefix(6)
        var entries: [WidgetSnapshot.Entry] = []
        for p in progress {
            let imageFile = await savePoster(p.artworkPath, key: p.key, in: dir)
            entries.append(.init(id: p.key, title: p.title, subtitle: p.subtitle, progress: p.fraction, imageFile: imageFile))
        }
        // Recently Added: one card per film, one per show (its newest episode).
        let items = ((try? context.fetch(FetchDescriptor<LibraryItem>(
            sortBy: [SortDescriptor(\.addedAt, order: .reverse)]))) ?? []).allowedForProfile()
        var seen = Set<String>()
        var recent: [WidgetSnapshot.Entry] = []
        for item in items {
            let group = item.kind == .movie ? item.versionGroupKey : item.showGroupKey
            guard seen.insert(group).inserted else { continue }
            let imageFile = await savePoster(item.posterPath, key: item.key, in: dir)
            recent.append(.init(id: item.key, title: item.kind == .movie ? item.title : (item.showTitle ?? item.title),
                                subtitle: item.kind == .movie ? item.year.map(String.init) : item.displayTitle,
                                progress: 0, imageFile: imageFile))
            if recent.count >= 6 { break }
        }
        let snapshot = WidgetSnapshot(entries: entries, updated: Date(), recent: recent)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: dir.appendingPathComponent(WidgetSnapshot.fileName), options: .atomic)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Writes a small poster into the shared folder for the widget to show.
    private func savePoster(_ path: String?, key: String, in dir: URL) async -> String? {
        guard let url = TMDBClient.imageURL(path, size: "w342") else { return nil }
        let name = "poster-\(key.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) }).jpg"
        let file = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: file.path) { return name }
        guard let image = await ImageCache.shared.image(for: url),
              let data = image.preparingThumbnail(of: CGSize(width: 240, height: 360))?.jpegData(compressionQuality: 0.8) else { return nil }
        try? data.write(to: file)
        return name
    }
}
