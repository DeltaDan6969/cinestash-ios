import SwiftUI
import SwiftData
import AVFoundation

@main
struct CinestashTVApp: App {
    private let container: ModelContainer
    @StateObject private var registry: SourceRegistry
    @StateObject private var scanner: LibraryScanner
    @StateObject private var player: TVPlayback

    init() {
        // Apple TV only lets apps keep files in Caches, which it may empty when it runs low on space.
        // TVBackup keeps what can't be worked out again.
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let configuration = ModelConfiguration(url: folder.appendingPathComponent("Cinestash.store"))
        do {
            container = try ModelContainer(for: SourceAccount.self, LibraryFolder.self, LibraryItem.self,
                                           PlaybackProgress.self, DownloadRecord.self, configurations: configuration)
        } catch {
            fatalError("Could not open the database: \(error)")
        }
        let context = container.mainContext
        TVBackup.restore(into: context)
        let registry = SourceRegistry(context: context)
        _registry = StateObject(wrappedValue: registry)
        _scanner = StateObject(wrappedValue: LibraryScanner(registry: registry, context: context))
        _player = StateObject(wrappedValue: TVPlayback(registry: registry, context: context))
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            TVRootView()
                .environmentObject(registry)
                .environmentObject(scanner)
                .environmentObject(player)
                .preferredColorScheme(.dark)
                .tint(.orange)
        }
        .modelContainer(container)
    }
}

/// A copy of the accounts, library folders and recent progress in the app's settings, which Apple TV
/// doesn't clear. Passwords are in the Keychain already; the library itself is found again by scanning.
@MainActor
enum TVBackup {
    private struct Copy: Codable {
        struct Account: Codable { var id: UUID, kind: String, name: String, detail: String, config: Data }
        struct Folder: Codable { var source: UUID, folder: String, name: String }
        struct Progress: Codable {
            var key: String, source: UUID, file: String, fileName: String, title: String
            var subtitle: String?, artwork: String?
            var position: Double, duration: Double, updated: Date, watched: Bool?
        }
        var accounts: [Account]
        var folders: [Folder]
        var progress: [Progress]
    }

    private static let key = "libraryBackup"

    static func save(_ context: ModelContext) {
        let accounts = (try? context.fetch(FetchDescriptor<SourceAccount>())) ?? []
        let folders = (try? context.fetch(FetchDescriptor<LibraryFolder>())) ?? []
        // Apple TV limits an app's settings to 500 KB.
        var recent = FetchDescriptor<PlaybackProgress>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        recent.fetchLimit = 400
        let progress = (try? context.fetch(recent)) ?? []
        let copy = Copy(
            accounts: accounts.map { .init(id: $0.id, kind: $0.kindRaw, name: $0.name, detail: $0.detail, config: $0.configData) },
            folders: folders.map { .init(source: $0.sourceID, folder: $0.folderID, name: $0.folderName) },
            progress: progress.map {
                .init(key: $0.key, source: $0.sourceID, file: $0.fileID, fileName: $0.fileName, title: $0.title, subtitle: $0.subtitle,
                      artwork: $0.artworkPath, position: $0.position, duration: $0.duration, updated: $0.updatedAt, watched: $0.watched)
            })
        if let data = try? JSONEncoder().encode(copy), data.count < 350_000 { UserDefaults.standard.set(data, forKey: key) }
    }

    static func restore(into context: ModelContext) {
        guard ((try? context.fetchCount(FetchDescriptor<SourceAccount>())) ?? 0) == 0,
              let data = UserDefaults.standard.data(forKey: key), let copy = try? JSONDecoder().decode(Copy.self, from: data) else { return }
        for a in copy.accounts {
            let account = SourceAccount(kind: SourceKind(rawValue: a.kind) ?? .webDAV, name: a.name, detail: a.detail)
            account.id = a.id
            account.configData = a.config
            context.insert(account)
        }
        for f in copy.folders { context.insert(LibraryFolder(sourceID: f.source, folderID: f.folder, folderName: f.name)) }
        for p in copy.progress {
            let record = PlaybackProgress(key: p.key, sourceID: p.source, fileID: p.file, fileName: p.fileName, title: p.title)
            (record.subtitle, record.artworkPath, record.watched) = (p.subtitle, p.artwork, p.watched)
            (record.position, record.duration, record.updatedAt) = (p.position, p.duration, p.updated)
            context.insert(record)
        }
        try? context.save()
    }
}

struct TVRootView: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @EnvironmentObject private var player: TVPlayback
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.modelContext) private var context
    @Query private var accounts: [SourceAccount]
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            TVHomeView(showSources: { tab = 3 }).tabItem { Text("Home") }.tag(0)
            TVGridView(kind: .movie).tabItem { Text("Movies") }.tag(1)
            TVGridView(kind: .episode).tabItem { Text("TV Shows") }.tag(2)
            TVSourcesView().tabItem { Text("Sources") }.tag(3)
        }
        .task { scanner.scanIfStale() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { scanner.scanIfStale() }
            if phase == .background { TVBackup.save(context) }
        }
        .fullScreenCover(item: $player.current) { TVPlayerView(session: $0) }
        .overlay {
            if player.isOpening { ProgressView("Opening…").padding(40).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24)) }
        }
        .alert("Couldn't play this", isPresented: Binding(get: { player.error != nil }, set: { if !$0 { player.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(player.error ?? "") }
    }
}
