import WidgetKit
import SwiftUI

private let appGroup = Bundle.main.object(forInfoDictionaryKey: "CinestashAppGroup") as? String

struct ContinueEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
}

struct ContinueProvider: TimelineProvider {
    func placeholder(in context: Context) -> ContinueEntry {
        ContinueEntry(date: Date(), snapshot: WidgetSnapshot(entries: [
            .init(id: "1", title: "Your Movie", subtitle: "2024", progress: 0.4, imageFile: nil),
            .init(id: "2", title: "Your Show", subtitle: "S01E03", progress: 0.7, imageFile: nil),
            .init(id: "3", title: "Another One", subtitle: nil, progress: 0.2, imageFile: nil),
        ], updated: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (ContinueEntry) -> Void) {
        completion(ContinueEntry(date: Date(), snapshot: WidgetSnapshot.load(group: appGroup)) )
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ContinueEntry>) -> Void) {
        let entry = ContinueEntry(date: Date(), snapshot: WidgetSnapshot.load(group: appGroup))
        // The app reloads the widget whenever progress changes; refresh hourly as a fallback.
        completion(Timeline(entries: [entry], policy: .after(Date().addingTimeInterval(3600))))
    }
}

private func poster(_ entry: WidgetSnapshot.Entry) -> Image? {
    guard let file = entry.imageFile,
          let dir = WidgetSnapshot.containerURL(group: appGroup),
          let image = UIImage(contentsOfFile: dir.appendingPathComponent(file).path) else { return nil }
    return Image(uiImage: image)
}

private struct PosterTile: View {
    let entry: WidgetSnapshot.Entry
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .bottom) {
                if let image = poster(entry) {
                    Color.clear.overlay { image.resizable().scaledToFill() }.clipped()
                } else {
                    LinearGradient(colors: [Color(white: 0.25), Color(white: 0.1)], startPoint: .top, endPoint: .bottom)
                        .overlay(Image(systemName: "film").foregroundStyle(.secondary))
                }
                if entry.progress > 0 {
                    ProgressView(value: entry.progress).tint(.orange).padding(4)
                }
            }
            .aspectRatio(2/3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(entry.title).font(.caption2.weight(.semibold)).lineLimit(1)
        }
    }
}

struct ContinueWatchingView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ContinueEntry

    var body: some View {
        let items = entry.snapshot?.entries ?? []
        Group {
            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "play.rectangle.fill").font(.title).foregroundStyle(.orange)
                    Text("Nothing in progress").font(.caption).multilineTextAlignment(.center)
                }
            } else if family == .systemSmall, let first = items.first {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CONTINUE").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
                    HStack(alignment: .top, spacing: 8) {
                        PosterTile(entry: first).frame(width: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(first.title).font(.caption.weight(.semibold)).lineLimit(3)
                            if let subtitle = first.subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2) }
                        }
                    }
                }
                .widgetURL(WidgetSnapshot.playURL(first.id))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("CONTINUE WATCHING").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(items.prefix(family == .systemLarge ? 6 : 4)) { item in
                            Link(destination: WidgetSnapshot.playURL(item.id)) { PosterTile(entry: item) }
                        }
                    }
                }
            }
        }
        .containerBackground(Color.black, for: .widget)
    }
}

@main
struct CinestashWidgets: WidgetBundle {
    var body: some Widget {
        CinestashWidget()
        DownloadLiveActivity()
    }
}

struct CinestashWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ContinueWatching", provider: ContinueProvider()) { entry in
            ContinueWatchingView(entry: entry)
        }
        .configurationDisplayName("Continue Watching")
        .description("Jump back into what you're watching.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
