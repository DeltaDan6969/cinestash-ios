import CoreSpotlight
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Puts the library's films and shows in Spotlight search. Tapping a result opens its page.
@MainActor
enum Spotlight {
    private static let domain = "library"

    /// Re-indexes everything (a few thousand items at most; cheap). Called after scans.
    static func update(context: ModelContext) {
        let items = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
        var entries: [CSSearchableItem] = []
        for movie in items.filter({ $0.kind == .movie }).oneVersionEach() {
            let attributes = CSSearchableItemAttributeSet(contentType: .movie)
            attributes.title = movie.title
            attributes.contentDescription = [movie.year.map(String.init), movie.overview].compactMap { $0 }.joined(separator: " · ")
            attributes.keywords = movie.genreList + (movie.cast ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            attributes.thumbnailData = thumbnail(movie.posterPath)
            entries.append(CSSearchableItem(uniqueIdentifier: "m:" + movie.key, domainIdentifier: domain, attributeSet: attributes))
        }
        for show in ShowGroup.groups(from: items.filter { $0.kind == .episode }) {
            let attributes = CSSearchableItemAttributeSet(contentType: .movie)
            attributes.title = show.title
            attributes.contentDescription = "TV show · \(show.episodeCount) episodes"
            attributes.thumbnailData = thumbnail(show.posterPath)
            entries.append(CSSearchableItem(uniqueIdentifier: "s:" + show.id, domainIdentifier: domain, attributeSet: attributes))
        }
        let index = CSSearchableIndex.default()
        index.deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in
            index.indexSearchableItems(entries) { _ in }
        }
    }

    /// A poster already in the image cache (Spotlight shows a generic icon otherwise).
    private static func thumbnail(_ path: String?) -> Data? {
        guard let url = TMDBClient.imageURL(path, size: "w185"), let image = ImageCache.shared.cached(url) else { return nil }
        return image.preparingThumbnail(of: CGSize(width: 120, height: 180))?.jpegData(compressionQuality: 0.7)
    }

    static func removeAll() {
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain]) { _ in }
    }
}

/// A film or show page asked for from outside the app (Spotlight, Siri, a link).
@MainActor
final class OpenRequest: ObservableObject {
    static let shared = OpenRequest()

    enum Target: Identifiable {
        case movie(LibraryItem)
        case show(ShowGroup)
        var id: String {
            switch self {
            case .movie(let item): "m:" + item.key
            case .show(let show): "s:" + show.id
            }
        }
    }

    @Published var target: Target?
    /// Opens the Downloads page (Home's download button, or tapping the download on the Lock Screen).
    @Published var showDownloads = false
    /// Set by scanning the code on Cinestash for LG TVs.
    @Published var tvLink: TVLink?

    /// "m:<library key>" or "s:<show group>".
    func open(_ identifier: String, context: ModelContext) {
        if identifier.hasPrefix("m:") {
            let key = String(identifier.dropFirst(2))
            guard let item = try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first,
                  ProfileStore.allows(item, profile: ProfileStore.shared.current) else { return }
            target = .movie(item)
        } else if identifier.hasPrefix("s:") {
            let group = String(identifier.dropFirst(2))
            let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(
                predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? [])
                .filter { $0.showGroupKey == group }
                .allowedForProfile()
            guard let show = ShowGroup.groups(from: episodes).first else { return }
            target = .show(show)
        }
    }
}

/// The page a Spotlight result or Siri opens, over whatever tab is showing.
struct OpenedTitleView: View {
    let target: OpenRequest.Target
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch target {
                case .movie(let item): MovieDetailView(item: item)
                case .show(let show): ShowDetailView(show: show)
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .navigationDestination(for: LibraryItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: MovieCollection.self) { CollectionDetailView(collection: $0) }
            .navigationDestination(for: ShowGroup.self) { ShowDetailView(show: $0) }
            .navigationDestination(for: PersonLink.self) { PersonView(personID: $0.id, name: $0.name, profilePath: $0.profilePath) }
        }
    }
}
