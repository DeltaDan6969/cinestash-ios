import SwiftUI
import SwiftData
import AVFoundation
import CoreSpotlight

@main
struct CinestashApp: App {
    private let services: AppServices
    @StateObject private var registry: SourceRegistry
    @StateObject private var playback: PlaybackCoordinator
    @StateObject private var scanner: LibraryScanner
    @StateObject private var downloads: DownloadManager
    @StateObject private var trakt: TraktService
    @StateObject private var lock: AppLock
    @StateObject private var store = Store.shared

    init() {
        let services = AppServices()
        self.services = services
        _registry = StateObject(wrappedValue: services.registry)
        _playback = StateObject(wrappedValue: services.playback)
        _scanner = StateObject(wrappedValue: services.scanner)
        _downloads = StateObject(wrappedValue: services.downloads)
        _trakt = StateObject(wrappedValue: services.trakt)
        _lock = StateObject(wrappedValue: services.lock)

        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        BackgroundRefresh.register()
        SmartDownloads.register()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(registry)
                .environmentObject(playback)
                .environmentObject(scanner)
                .environmentObject(downloads)
                .environmentObject(trakt)
                .environmentObject(lock)
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .onOpenURL { services.handle(url: $0) }
                .task { services.didLaunch() }
        }
        .modelContainer(services.container)
    }
}

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @EnvironmentObject private var lock: AppLock
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("hasOnboarded") private var hasOnboarded = false
    @Query private var sources: [SourceAccount]
    @State private var showOnboarding = false
    @ObservedObject private var openRequest = OpenRequest.shared

    var body: some View {
        tabs
        .tint(.orange)
        // Keep the library fresh without the user having to press Rescan.
        .task { scanner.scanIfStale() }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                AppServices.shared.downloads.appBecameActive()
                scanner.scanIfStale()
                AppServices.shared.sync.pull()
                Task { await AppServices.shared.trakt.importWatchlist() }
                Task { await LinkedTVs.shared.syncProgress(context: AppServices.shared.container.mainContext) }
            case .background:
                lock.lockIfEnabled()
                BackgroundRefresh.schedule()
                SmartDownloads.run()
                SmartDownloads.schedule()
            default: break
            }
        }
        .onChange(of: scanner.isScanning) { _, scanning in
            // Let Siri learn the names of new films and shows, and Spotlight find them.
            if !scanning {
                CinestashShortcuts.updateAppShortcutParameters()
                Spotlight.update(context: AppServices.shared.container.mainContext)
                AppServices.shared.widget.scheduleUpdate()
            }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let id = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return }
            openRequest.open(id, context: AppServices.shared.container.mainContext)
        }
        .sheet(item: $openRequest.target) { OpenedTitleView(target: $0) }
        .sheet(item: $openRequest.tvLink) { SendToTVView(link: $0) }
        .sheet(isPresented: $openRequest.showDownloads) {
            NavigationStack {
                DownloadsView()
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { openRequest.showDownloads = false } } }
            }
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
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView {
                hasOnboarded = true
                showOnboarding = false
            }
        }
        .task {
            // First launch only; people who already have storage connected skip it.
            guard !hasOnboarded else { return }
            if sources.isEmpty { showOnboarding = true } else { hasOnboarded = true }
        }
        .alert("Can't play this file", isPresented: Binding(
            get: { playback.errorMessage != nil },
            set: { if !$0 { playback.errorMessage = nil; playback.errorDetails = nil } }
        )) {
            if let details = playback.errorDetails {
                Button("Copy Details") { UIPasteboard.general.string = details }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(playback.errorMessage ?? "")
        }
    }
}

extension RootView {
    /// iPhone: five tabs (Settings opens from Home and Sources).
    /// iPad: the library full screen with a floating Liquid Glass menu at the bottom
    /// (Settings opens from the gear on Home).
    @ViewBuilder
    var tabs: some View {
        if sizeClass == .regular {
            GlassTabContainer()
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
