import SwiftUI
import SwiftData
import AVFoundation

@main
struct CinestashApp: App {
    let container: ModelContainer
    @StateObject private var registry: SourceRegistry
    @StateObject private var playback: PlaybackCoordinator
    @StateObject private var scanner: LibraryScanner

    init() {
        let container: ModelContainer
        do {
            container = try ModelContainer(for: SourceAccount.self, LibraryFolder.self, LibraryItem.self, PlaybackProgress.self)
        } catch {
            fatalError("Could not open the database: \(error)")
        }
        self.container = container
        let registry = SourceRegistry(context: container.mainContext)
        _registry = StateObject(wrappedValue: registry)
        _playback = StateObject(wrappedValue: PlaybackCoordinator(registry: registry, context: container.mainContext))
        _scanner = StateObject(wrappedValue: LibraryScanner(registry: registry, context: container.mainContext))

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(registry)
                .environmentObject(playback)
                .environmentObject(scanner)
                .preferredColorScheme(.dark)
        }
        .modelContainer(container)
    }
}

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        tabs
        .tint(.orange)
        // Keep the library fresh without the user having to press Rescan.
        .task { scanner.scanIfStale() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { scanner.scanIfStale() }
        }
        .overlay {
            if playback.isPreparing {
                ZStack {
                    Color.black.opacity(0.5).ignoresSafeArea()
                    ProgressView("Opening…")
                        .padding(24)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
        }
        .alert("Can't play this file", isPresented: Binding(
            get: { playback.errorMessage != nil },
            set: { if !$0 { playback.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(playback.errorMessage ?? "")
        }
    }
}

extension RootView {
    /// iPhone: five tabs (Settings opens from Home and Sources).
    /// iPad on iOS 18+: a sidebar that can collapse into tabs, with Settings included.
    @ViewBuilder
    var tabs: some View {
        if #available(iOS 18.0, *), sizeClass == .regular {
            TabView {
                Tab("Home", systemImage: "house.fill") { HomeView() }
                Tab("Movies", systemImage: "film") { MoviesView() }
                Tab("TV Shows", systemImage: "tv") { ShowsView() }
                Tab("Sources", systemImage: "externaldrive.connected.to.line.below") { SourcesView() }
                Tab("Settings", systemImage: "gearshape") { SettingsView() }
                Tab(role: .search) { SearchView() }
            }
            .tabViewStyle(.sidebarAdaptable)
        } else {
            TabView {
                HomeView()
                    .tabItem { Label("Home", systemImage: "house.fill") }
                MoviesView()
                    .tabItem { Label("Movies", systemImage: "film") }
                ShowsView()
                    .tabItem { Label("TV Shows", systemImage: "tv") }
                SearchView()
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                SourcesView()
                    .tabItem { Label("Sources", systemImage: "externaldrive.connected.to.line.below") }
            }
        }
    }
}
