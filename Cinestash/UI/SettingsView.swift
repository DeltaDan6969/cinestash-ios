import SwiftUI
import StoreKit

struct SettingsView: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKeys.enginePreference) private var engine = EnginePreference.automatic.rawValue
    @AppStorage(SettingsKeys.autoPlayNext) private var autoPlayNext = true
    @AppStorage(SettingsKeys.appleRemux) private var appleRemux = true
    @AppStorage(SettingsKeys.hdrFullBrightness) private var hdrFullBrightness = true
    @AppStorage(SettingsKeys.cinestashPlayer) private var cinestashPlayer = true
    @AppStorage(SettingsKeys.playerDebugInfo) private var playerDebugInfo = true
    @State private var showPlaybackInfo = false
    @AppStorage(SettingsKeys.skipIntroSeconds) private var skipIntro = 85.0
    @AppStorage(SettingsKeys.openSubtitlesKey) private var openSubtitlesKey = ""
    @AppStorage(SettingsKeys.openSubtitlesUser) private var openSubtitlesUser = ""
    @AppStorage(SettingsKeys.subtitleLanguages) private var subtitleLanguages = "en"
    @State private var openSubtitlesPassword = Keychain.get(String.self, for: "opensubtitles.password") ?? ""
    @AppStorage(SettingsKeys.iCloudSync) private var iCloudSync = true
    @AppStorage(SettingsKeys.appLock) private var appLockEnabled = false
    @AppStorage(SettingsKeys.backgroundRefresh) private var backgroundRefresh = true
    @AppStorage(SettingsKeys.notifyNewVideos) private var notifyNewVideos = false
    @EnvironmentObject private var trakt: TraktService
    @EnvironmentObject private var lock: AppLock
    @EnvironmentObject private var store: Store
    @State private var reports = Diagnostics.reports()
    var isSheet = false
    @Environment(\.dismiss) private var dismiss

    private func savePassword() {
        if openSubtitlesPassword.isEmpty {
            Keychain.delete("opensubtitles.password")
        } else {
            Keychain.set(openSubtitlesPassword, for: "opensubtitles.password")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.isPro {
                        Label("Cinestash Pro is active", systemImage: "checkmark.seal.fill").foregroundStyle(.orange)
                        Button("Manage Subscription") {
                            Task {
                                if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                                    try? await AppStore.showManageSubscriptions(in: scene)
                                }
                            }
                        }
                    } else {
                        Button { store.presentPaywall() } label: {
                            HStack(spacing: 14) {
                                Image("Logo").resizable().frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Get Cinestash Pro").font(.headline)
                                    Text("\(store.trialText ?? "Downloads, sync, subtitles & more") · \(store.priceText)")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    Button("Restore Purchases") { Task { await store.restore() } }
                    if let message = store.message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }

                if store.isTestBuild {
                    Section {
                        Toggle("Unlock Pro for Testing", isOn: $store.testerUnlock)
                    } header: {
                        Text("Tester")
                    } footer: {
                        Text("Only in TestFlight builds. App Store downloads never show this.")
                    }
                }

                Section {
                    Picker("Player engine", selection: $engine) {
                        ForEach(EnginePreference.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Toggle(isOn: $cinestashPlayer) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cinestash Player (Beta)")
                            Text("Plays MKV files with Cinestash's own player: Dolby Vision, HDR and Atmos, quick to start and seek.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(engine != EnginePreference.automatic.rawValue)
                    if cinestashPlayer {
                        Toggle(isOn: $playerDebugInfo) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Show Playback Details")
                                Text("Shows what Cinestash Player is doing while it loads and plays, to help fix problems.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Toggle("Dolby Vision & Atmos for MKV", isOn: $appleRemux)
                        .disabled(engine != EnginePreference.automatic.rawValue)
                    Toggle(isOn: $hdrFullBrightness) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Full Brightness for HDR")
                            Text("Turns the screen up while HDR or Dolby Vision plays, then puts it back.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Play Next Episode Automatically", isOn: $autoPlayNext)
                    Stepper("Skip Intro jumps \(Int(skipIntro))s", value: $skipIntro, in: 30...180, step: 5)
                } header: {
                    Text("Playback")
                } footer: {
                    Button { showPlaybackInfo = true } label: {
                        Label("How playback works", systemImage: "info.circle").font(.footnote)
                    }
                }

                Section {
                    TextField("Languages, e.g. en,es", text: $subtitleLanguages)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("OpenSubtitles API key", text: $openSubtitlesKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("OpenSubtitles username (optional)", text: $openSubtitlesUser)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("OpenSubtitles password (optional)", text: $openSubtitlesPassword)
                        .onSubmit(savePassword)
                        .onChange(of: openSubtitlesPassword) { _, _ in savePassword() }
                } header: {
                    Text("Subtitles")
                } footer: {
                    Text("Subtitle files next to your videos (.srt, .ass, .vtt) load automatically. To search online, create a free API consumer at opensubtitles.com → API. Signing in raises the daily download limit.")
                }

                Section {
                    if AppConfig.bundledTMDBKey == nil {
                        ArtworkKeyEditor()
                    }
                    Button("Fetch Missing Artwork") { scanner.refreshMetadata() }
                        .disabled(AppConfig.tmdbKey == nil)
                } header: {
                    Text("Artwork & Info")
                } footer: {
                    Text(AppConfig.bundledTMDBKey == nil
                         ? "Posters and descriptions come from themoviedb.org. Get a free API key at themoviedb.org → Settings → API."
                         : "Posters and descriptions come from themoviedb.org.")
                }

                Section {
                    Toggle(isOn: Binding(get: { store.isPro && iCloudSync },
                                         set: { on in store.requirePro("iCloud Sync") { iCloudSync = on } })) {
                        HStack { Text("Sync Watch Progress with iCloud"); if !store.isPro { ProBadge() } }
                    }
                        .onChange(of: iCloudSync) { _, on in if on { AppServices.shared.sync.pushAll(); AppServices.shared.sync.pull() } }
                    if FileManager.default.ubiquityIdentityToken == nil {
                        Text("Sign in to iCloud in the Settings app to sync between your devices.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                } header: {
                    Text("Sync")
                } footer: {
                    Text("Keeps Continue Watching and watched marks the same on your iPhone and iPad. Add the same sources on each device.")
                }

                Section {
                    if trakt.isConnected {
                        LabeledContent("Connected", value: trakt.username ?? "Trakt")
                        Button("Import Watched History") { Task { await trakt.importWatched() } }
                        Button("Disconnect Trakt", role: .destructive) { trakt.disconnect() }
                    } else {
                        Button {
                            store.requirePro("Trakt") { Task { await trakt.connect() } }
                        } label: {
                            HStack { Text("Connect Trakt"); if !store.isPro { ProBadge() } }
                        }
                        .disabled(!trakt.isConfigured)
                    }
                    if let status = trakt.status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                } header: {
                    Text("Trakt")
                } footer: {
                    Text(trakt.isConfigured
                         ? "Tracks what you watch on trakt.tv and imports what you've already seen."
                         : "Trakt isn't available in this version yet.")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { store.isPro && appLockEnabled },
                        set: { on in
                            if on {
                                store.requirePro("App Lock") {
                                    Task { if await lock.verifyBeforeEnabling() { appLockEnabled = true } }
                                }
                            } else {
                                appLockEnabled = false
                            }
                        })) {
                        HStack { Text("Require \(AppLock.biometryName)"); if !store.isPro { ProBadge() } }
                    }
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Locks Cinestash whenever you leave the app.")
                }

                Section {
                    Toggle("Check for New Videos in the Background", isOn: $backgroundRefresh)
                        .onChange(of: backgroundRefresh) { _, _ in BackgroundRefresh.schedule() }
                    Toggle("Notify Me About New Episodes", isOn: Binding(
                        get: { notifyNewVideos },
                        set: { on in
                            if on {
                                Task { notifyNewVideos = await BackgroundRefresh.requestPermission() }
                            } else {
                                notifyNewVideos = false
                            }
                        }))
                        .disabled(!backgroundRefresh)
                } header: {
                    Text("Library Updates")
                } footer: {
                    Text("iOS decides when to check, usually a few times a day when your phone is on Wi-Fi or charging. "
                         + "If notifications are turned off for Cinestash in the Settings app, no alerts appear.")
                }

                Section("Storage") {
                    NavigationLink { DownloadsView() } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                }

                Section {
                    if reports.isEmpty {
                        Text("No crash reports. 🎉").foregroundStyle(.secondary)
                    } else {
                        ForEach(reports, id: \.self) { url in
                            ShareLink(item: url) {
                                Label(url.deletingPathExtension().lastPathComponent, systemImage: "doc.text")
                            }
                        }
                        Button("Delete Reports", role: .destructive) {
                            Diagnostics.deleteAll()
                            reports = []
                        }
                    }
                } header: {
                    Text("Crash Reports")
                } footer: {
                    Text("iOS collects crash and freeze reports privately on this device. Tap one to share it with the developer.")
                }

                Section("About") {
                    HStack(spacing: 14) {
                        Image("Logo")
                            .resizable()
                            .frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 12.5, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Cinestash").font(.headline)
                            Text("Your movies, from your clouds.").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if let url = AppConfig.privacyPolicyURL {
                        Link("Privacy Policy", destination: url)
                    }
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    Text("Cinestash streams directly from your own storage. Nothing is uploaded anywhere and there is no Cinestash server.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section("Credits") {
                    HStack(alignment: .top, spacing: 12) {
                        Text("TMDB")
                            .font(.system(size: 15, weight: .heavy, design: .rounded))
                            .foregroundStyle(LinearGradient(colors: [Color(red: 0.56, green: 0.81, blue: 0.64), Color(red: 0.02, green: 0.71, blue: 0.89)],
                                                            startPoint: .leading, endPoint: .trailing))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color(red: 0.05, green: 0.15, blue: 0.25), in: RoundedRectangle(cornerRadius: 6))
                        Text("This product uses the TMDB API but is not endorsed or certified by TMDB. Movie and TV information and images are provided by The Movie Database.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Link("themoviedb.org", destination: URL(string: "https://www.themoviedb.org")!)
                    Text("Video playback powered by VLCKit (LGPL) and AVFoundation.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .sheet(isPresented: $showPlaybackInfo) { PlaybackInfoSheet() }
            .navigationTitle("Settings")
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }
}

/// What "Automatic" does, in its own pop-up instead of a long footer.
private struct PlaybackInfoSheet: View {
    var body: some View {
        InfoSheet(
            title: "How Playback Works",
            intro: "With the player engine on Automatic, Cinestash picks the best player for each file.",
            items: [
                .init(symbol: "apple.logo", title: "Apple's player",
                      text: "MP4 and MOV files: HDR, Dolby Vision, AirPlay and Picture in Picture."),
                .init(symbol: "sparkles.tv", title: "Dolby Vision & Atmos for MKV",
                      text: "MKV files with Dolby Vision, HDR10 or Dolby Atmos are repackaged as they play (nothing is re-encoded) so Apple's player can show them at their best. TrueHD and DTS audio, and subtitles inside the MKV, stay with VLC."),
                .init(symbol: "play.rectangle.on.rectangle", title: "VLC engine",
                      text: "Everything else: other MKVs, AVI, DTS, TrueHD, PGS subtitles and subtitle files next to the video. If Apple's player can't play a file, VLC takes over from the same point."),
                .init(symbol: "hand.tap", title: "VLC gestures",
                      text: "Double-tap the sides to skip. Swipe up or down on the left for brightness and on the right for volume. Pinch to fill the screen."),
            ],
            links: [
                ("About Dolby Vision", URL(string: "https://www.dolby.com/technologies/dolby-vision/")!),
                ("About Dolby Atmos", URL(string: "https://www.dolby.com/technologies/dolby-atmos/")!),
            ])
    }
}
