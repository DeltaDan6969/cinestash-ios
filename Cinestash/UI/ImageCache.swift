import SwiftUI
import UIKit

/// Keeps decoded posters in memory and on disk so scrolling doesn't reload them.
actor ImageCache {
    static let shared = ImageCache()

    nonisolated private let memory = MemoryCache()
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 20 * 1024 * 1024, diskCapacity: 500 * 1024 * 1024)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    nonisolated func cached(_ url: URL) -> UIImage? { memory.object(forKey: url as NSURL) }

    func image(for url: URL) async -> UIImage? {
        if let hit = memory.object(forKey: url as NSURL) { return hit }
        if let task = inFlight[url] { return await task.value }
        let task = Task<UIImage?, Never> { [session] in
            guard let (data, _) = try? await session.data(from: url),
                  let image = UIImage(data: data) else { return nil }
            return await image.byPreparingForDisplay() ?? image
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { memory.setObject(image, forKey: url as NSURL) }
        return image
    }
}

/// NSCache is thread-safe, so lookups can skip the actor and return instantly.
final class MemoryCache: @unchecked Sendable {
    private let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 400
        return cache
    }()
    func object(forKey key: NSURL) -> UIImage? { cache.object(forKey: key) }
    func setObject(_ image: UIImage, forKey key: NSURL) { cache.setObject(image, forKey: key) }
}

/// A gently pulsing placeholder shown while artwork loads.
struct ShimmerPlaceholder: View {
    var symbol: String? = nil
    @State private var sweep = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
            if let symbol {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            } else if !reduceMotion {
                // A soft band of light that slides across while the picture loads.
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.12), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .rotationEffect(.degrees(12))
                        .offset(x: sweep ? geo.size.width * 1.2 : -geo.size.width * 0.8)
                }
                .clipped()
            }
        }
        .onAppear {
            withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { sweep = true }
        }
    }
}

/// Grey placeholder shelves shown while the library is first being scanned.
struct SkeletonShelf: View {
    var width: CGFloat = 124

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RoundedRectangle(cornerRadius: 6).fill(Color(white: 0.18)).frame(width: 160, height: 20)
                .padding(.horizontal, 20)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(0..<6, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 6) {
                            ShimmerPlaceholder()
                                .frame(width: width, height: width * 1.5)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.18)).frame(width: width * 0.8, height: 12)
                            RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.14)).frame(width: width * 0.4, height: 10)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollDisabled(true)
        }
        .accessibilityHidden(true)
    }
}

/// A film's or show's title logo from TMDB, remembered so the banner doesn't flicker.
@MainActor
enum TitleLogos {
    private static let key = "titleLogos"
    private static var memory: [String: String] = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]

    static func cached(_ id: String) -> String? { memory[id] }

    /// The best English (or text-free) logo; "" when there's none.
    static func path(movie: Bool, tmdbID: Int) async -> String? {
        let id = (movie ? "m:" : "s:") + String(tmdbID)
        if let hit = memory[id] { return hit.isEmpty ? nil : hit }
        guard let client = TMDBClient() else { return nil }
        let images: TMDBClient.Images?
        if movie {
            images = try? await client.images(movie: tmdbID)
        } else {
            images = try? await client.images(show: tmdbID)
        }
        guard let images else { return nil }
        let logos = images.logos ?? []
        let best = logos.filter { $0.iso_639_1 == "en" }.max { ($0.vote_average ?? 0) < ($1.vote_average ?? 0) }
            ?? logos.max { ($0.vote_average ?? 0) < ($1.vote_average ?? 0) }
        memory[id] = best?.file_path ?? ""
        if memory.count > 600 { memory = [id: best?.file_path ?? ""] }
        UserDefaults.standard.set(memory, forKey: key)
        return best?.file_path
    }
}
