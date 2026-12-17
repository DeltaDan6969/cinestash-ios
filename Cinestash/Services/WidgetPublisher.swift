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
            var imageFile: String?
            if let url = TMDBClient.imageURL(p.artworkPath, size: "w342"),
               let image = await ImageCache.shared.image(for: url),
               let data = image.preparingThumbnail(of: CGSize(width: 240, height: 360))?.jpegData(compressionQuality: 0.8) {
                let name = "poster-\(p.key.utf8.reduce(UInt64(5381)) { ($0 << 5) &+ $0 &+ UInt64($1) }).jpg"
                try? data.write(to: dir.appendingPathComponent(name))
                imageFile = name
            }
            entries.append(.init(id: p.key, title: p.title, subtitle: p.subtitle, progress: p.fraction, imageFile: imageFile))
        }
        let snapshot = WidgetSnapshot(entries: entries, updated: Date())
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: dir.appendingPathComponent(WidgetSnapshot.fileName), options: .atomic)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }
}
