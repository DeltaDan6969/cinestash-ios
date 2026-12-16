import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKeys.enginePreference) private var engine = EnginePreference.automatic.rawValue

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Player engine", selection: $engine) {
                        ForEach(EnginePreference.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                } header: {
                    Text("Playback")
                } footer: {
                    Text("Automatic uses Apple's player for MP4/MOV (HDR, AirPlay, Picture in Picture) and VLC for everything else (MKV, AVI, DTS, TrueHD, PGS subtitles…).")
                }

                Section {
                    SecureField(AppConfig.bundledTMDBKey == nil ? "TMDB API key" : "Using built-in key", text: $tmdbKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Refresh Artwork") { scanner.refreshMetadata() }
                        .disabled(AppConfig.tmdbKey == nil || scanner.isScanning)
                } header: {
                    Text("Artwork & Info")
                } footer: {
                    Text("Posters and descriptions come from themoviedb.org. Get a free API key at themoviedb.org → Settings → API.")
                }

                Section("About") {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    Text("Cinestash streams directly from your own storage. Nothing is uploaded anywhere and there is no Cinestash server.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
