import SwiftUI
import StoreKit

struct SettingsView: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKeys.autoPlayNext) private var autoPlayNext = true
    @AppStorage(SettingsKeys.hdrFullBrightness) private var hdrFullBrightness = true
    @AppStorage(SettingsKeys.playerDebugInfo) private var playerDebugInfo = false
    @AppStorage(SettingsKeys.nightMode) private var nightMode = false
    @State private var showPlaybackInfo = false
    @State private var showTVRemote = false
    @ObservedObject private var linkedTVs = LinkedTVs.shared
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
    @ObservedObject private var profiles = ProfileStore.shared
    @AppStorage(SettingsKeys.omdbKey) private var omdbKey = ""
    @AppStorage(SmartDownloads.enabledKey) private var smartDownloads = false
    @AppStorage(SmartDownloads.countKey) private var smartCount = 2
    /// A key built into the app (Codemagic) hides the field.
    private var hasBundledOMDb: Bool { omdbKey.isEmpty && AppConfig.omdbKey != nil }
    @State private var showProfilePicker = false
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

                Section {
                    NavigationLink {
                        ProfilesSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            ProfileAvatar(profile: profiles.current, size: 30)
                            VStack(alignment: .leading) {
                                Text("Profiles")
                                Text("Watching as \(profiles.current.name)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Give each person their own Continue Watching, and make Kids profiles that only show titles rated for their age.")
                }

                Section {
                    // Everything plays in Cinestash Player, so there's no player to choose.
                    Toggle(isOn: $playerDebugInfo) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Show Playback Details")
                            Text("Shows what Cinestash Player is doing while it loads and plays, to help fix problems.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $nightMode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Night Mode")
                            Text("Quiet parts louder, loud parts quieter and dialogue clearer, for watching at low volume. Atmos plays as its surround mix while it's on.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $hdrFullBrightness) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Full Brightness for HDR")
                            Text("Turns the screen up while HDR or Dolby Vision plays, then puts it back.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Play Next Episode Automatically", isOn: $autoPlayNext)
                    Stepper("Skip Intro jumps \(Int(skipIntro))s when it can't find the intro", value: $skipIntro, in: 30...180, step: 5)
                } header: {
                    Text("Playback")
                } footer: {
                    Button { showPlaybackInfo = true } label: {
                        Label("How playback works", systemImage: "info.circle").font(.footnote)
                    }
                }

                Section {
                    NavigationLink { SubtitleStyleSettings() } label: {
                        Label("Subtitle Style", systemImage: "textformat")
                    }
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
                    if !hasBundledOMDb {
                        SecureField("OMDb API key (optional)", text: $omdbKey)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } header: {
                    Text("Artwork & Info")
                } footer: {
                    Text((AppConfig.bundledTMDBKey == nil
                         ? String(localized: "Posters and descriptions come from themoviedb.org. Get a free API key at themoviedb.org → Settings → API.")
                         : String(localized: "Posters and descriptions come from themoviedb.org."))
                         + (hasBundledOMDb ? "" : String(localized: " Add a free key from omdbapi.com to see IMDb, Rotten Tomatoes and Metacritic scores.")))
                }

                Section {
                    Toggle(isOn: Binding(get: { store.isPro && iCloudSync },
                                         set: { on in store.requirePro(String(localized: "iCloud Sync")) { iCloudSync = on } })) {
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
                         ? String(localized: "Tracks what you watch on trakt.tv and imports what you've already seen.")
                         : String(localized: "Trakt isn't available in this version yet."))
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { store.isPro && appLockEnabled },
                        set: { on in
                            if on {
                                store.requirePro(String(localized: "App Lock")) {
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
                         + String(localized: "If notifications are turned off for Cinestash in the Settings app, no alerts appear."))
                }

                Section {
                    Button { showTVRemote = true } label: { Label("TV Remote", systemImage: "av.remote") }
                    ForEach(linkedTVs.all) { tv in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tv.name)
                            Text(tv.lastSeen.map { "Last reached " + $0.formatted(.relative(presentation: .named)) } ?? "Linked " + tv.linkedAt.formatted(date: .abbreviated, time: .omitted))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .swipeActions { Button("Unlink", role: .destructive) { linkedTVs.remove(tv) } }
                    }
                } header: {
                    Text("LG TV")
                } footer: {
                    Text(linkedTVs.all.isEmpty
                         ? "To link this iPhone, open Cinestash on the TV, go to Settings, Linked iPhones, Link an iPhone, and scan the code with the Camera."
                         : "Linked TVs share what you watch with this iPhone when you open the app. Swipe left to unlink one.")
                }

                Section {
                    NavigationLink { DownloadsView() } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                    NavigationLink { DuplicatesView() } label: { Label("Duplicates", systemImage: "square.on.square") }
                    NavigationLink { StatsView() } label: { Label("Your Stats", systemImage: "chart.bar.xaxis") }
                    Toggle(isOn: Binding(get: { store.isPro && smartDownloads },
                                         set: { on in store.requirePro(String(localized: "Smart Downloads")) { smartDownloads = on; SmartDownloads.schedule(); SmartDownloads.run() } })) {
                        HStack { Text("Smart Downloads"); if !store.isPro { ProBadge() } }
                    }
                    if smartDownloads {
                        Stepper("Keep \(smartCount) episodes ready per show", value: $smartCount, in: 1...5)
                    }
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Smart Downloads keeps the next episodes of the shows you're watching on this device, so they play offline. It downloads on Wi-Fi only, when you leave the app and overnight while charging.")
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
                    NavigationLink { FeedbackView() } label: { Label("Send Feedback", systemImage: "envelope") }
                } header: {
                    Text("Feedback & Crash Reports")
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
                    Text("Video playback powered by FFmpeg and AMSMB2 (LGPL) and AVFoundation.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .sheet(isPresented: $showPlaybackInfo) { PlaybackInfoSheet() }
            .sheet(isPresented: $showTVRemote) { TVRemoteView() }
            .overlay {
                // Kids can't change settings: only switch back to another profile.
                if profiles.current.isKids {
                    ContentUnavailableView {
                        Label("Settings Are Locked", systemImage: "lock.fill")
                    } description: {
                        Text("\(profiles.current.name) is a Kids profile.")
                    } actions: {
                        Button("Switch Profile") { showProfilePicker = true }.buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                }
            }
            .sheet(isPresented: $showProfilePicker) { ProfilePicker() }
            .navigationTitle("Settings")
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }
}

/// How playback works, in its own pop-up instead of a long footer.
private struct PlaybackInfoSheet: View {
    var body: some View {
        InfoSheet(
            title: String(localized: "How Playback Works"),
            intro: String(localized: "Every video plays in Cinestash Player, Cinestash's own player, using the hardware decoders in your device."),
            items: [
                .init(symbol: "sparkles.tv", title: String(localized: "Picture"),
                      text: String(localized: "Dolby Vision, HDR10, HDR10+ and HLG in HEVC, plus H.264 and AV1, from MKV, MP4 and MOV files. Nothing is re-encoded.")),
                .init(symbol: "hifispeaker.2.fill", title: String(localized: "Sound"),
                      text: String(localized: "Dolby Atmos (Dolby Digital Plus), Dolby Digital, AAC, Dolby TrueHD, DTS and DTS-HD MA.")),
                .init(symbol: "captions.bubble", title: String(localized: "Subtitles"),
                      text: String(localized: "Text subtitles inside the file and subtitle files next to the video.")),
                .init(symbol: "exclamationmark.bubble", title: String(localized: "If a file can't play"),
                      text: String(localized: "Cinestash says why, with details you can copy and send so support for it can be added.")),
                .init(symbol: "hand.tap", title: String(localized: "Gestures"),
                      text: String(localized: "Double-tap the sides to skip. Swipe up or down on the left for brightness and on the right for volume. Pinch to fill the screen.")),
            ],
            links: [
                (String(localized: "About Dolby Vision"), URL(string: "https://www.dolby.com/technologies/dolby-vision/")!),
                (String(localized: "About Dolby Atmos"), URL(string: "https://www.dolby.com/technologies/dolby-atmos/")!),
            ])
    }
}
