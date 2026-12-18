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
    var showsPlay = false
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
            .overlay {
                if showsPlay {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white.opacity(0.85))
                        .shadow(radius: 4)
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
            switch family {
            case .accessoryRectangular:
                if let first = items.first {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Continue", systemImage: "play.fill").font(.caption2.weight(.bold))
                        Text(first.title).font(.headline).lineLimit(1)
                        ProgressView(value: first.progress)
                    }
                    .widgetURL(WidgetSnapshot.playURL(first.id))
                } else {
                    Label("Nothing in progress", systemImage: "play.rectangle")
                }
            case .accessoryCircular:
                if let first = items.first {
                    Gauge(value: first.progress) { Image(systemName: "play.fill") }
                        .gaugeStyle(.accessoryCircularCapacity)
                        .widgetURL(WidgetSnapshot.playURL(first.id))
                } else {
                    Image(systemName: "play.rectangle.fill")
                }
            case .accessoryInline:
                Text(items.first.map { "▶ " + $0.title } ?? "Cinestash")
            default:
                homeScreen(items)
            }
        }
        .containerBackground(Color.black, for: .widget)
    }

    @ViewBuilder
    private func homeScreen(_ items: [WidgetSnapshot.Entry]) -> some View {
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
                        Spacer(minLength: 0)
                        PlayPill()
                    }
                }
            }
            .widgetURL(WidgetSnapshot.playURL(first.id))
        } else if family == .systemLarge {
            VStack(alignment: .leading, spacing: 8) {
                Text("CONTINUE WATCHING").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(items.prefix(6)) { item in
                        Link(destination: WidgetSnapshot.playURL(item.id)) { PosterTile(entry: item, showsPlay: true) }
                    }
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("CONTINUE WATCHING").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
                HStack(alignment: .top, spacing: 10) {
                    ForEach(items.prefix(4)) { item in
                        Link(destination: WidgetSnapshot.playURL(item.id)) { PosterTile(entry: item, showsPlay: true) }
                    }
                }
            }
        }
    }
}

/// A small "Play" capsule: the whole widget opens and plays when tapped.
private struct PlayPill: View {
    var body: some View {
        Label("Play", systemImage: "play.fill")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.orange, in: Capsule())
            .foregroundStyle(.black)
    }
}

/// The newest films and shows in the library.
struct RecentlyAddedView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ContinueEntry

    var body: some View {
        let items = entry.snapshot?.recent ?? []
        Group {
            if items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "sparkles.tv").font(.title).foregroundStyle(.orange)
                    Text("New films and shows show up here").font(.caption).multilineTextAlignment(.center)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("RECENTLY ADDED").font(.system(size: 10, weight: .heavy)).foregroundStyle(.orange)
                    if family == .systemLarge {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                            ForEach(items.prefix(6)) { item in
                                Link(destination: WidgetSnapshot.playURL(item.id)) { PosterTile(entry: item) }
                            }
                        }
                        Spacer(minLength: 0)
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(items.prefix(4)) { item in
                                Link(destination: WidgetSnapshot.playURL(item.id)) { PosterTile(entry: item) }
                            }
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
        RecentlyAddedWidget()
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
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

struct RecentlyAddedWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "RecentlyAdded", provider: ContinueProvider()) { entry in
            RecentlyAddedView(entry: entry)
        }
        .configurationDisplayName("Recently Added")
        .description("The newest films and shows in your library.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
