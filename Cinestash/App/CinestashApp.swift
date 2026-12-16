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
    @EnvironmentObject private var playback: PlaybackCoordinator

    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label("Home", systemImage: "house.fill") }
            MoviesView()
                .tabItem { Label("Movies", systemImage: "film") }
            ShowsView()
                .tabItem { Label("TV Shows", systemImage: "tv") }
            SourcesView()
                .tabItem { Label("Sources", systemImage: "externaldrive.connected.to.line.below") }
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .tint(.orange)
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
