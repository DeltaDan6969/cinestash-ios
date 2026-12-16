import SwiftUI

struct Artwork: View {
    let path: String?
    var size = "w342"
    var placeholderSymbol = "film"

    var body: some View {
        AsyncImage(url: TMDBClient.imageURL(path, size: size)) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
                    Image(systemName: placeholderSymbol).font(.largeTitle).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct PosterCard: View {
    let title: String
    let subtitle: String?
    let posterPath: String?
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: posterPath)
                .aspectRatio(2/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0 {
                        ProgressView(value: progress).tint(.orange).padding(6)
                    }
                }
            Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        }
    }
}

extension LibraryItem {
    func playable() -> PlayableItem {
        PlayableItem(sourceID: sourceID, file: remoteItem,
                     title: kind == .episode ? (showTitle ?? title) : title,
                     subtitle: kind == .episode ? displayTitle : year.map(String.init),
                     artworkPath: posterPath)
    }
}
