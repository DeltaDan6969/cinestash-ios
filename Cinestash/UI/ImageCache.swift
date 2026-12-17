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
    @State private var pulse = false

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
                .opacity(pulse ? 0.6 : 1)
            if let symbol {
                Image(systemName: symbol).font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
        }
    }
}
