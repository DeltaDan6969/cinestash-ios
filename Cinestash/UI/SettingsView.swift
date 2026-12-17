import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""
    @AppStorage(SettingsKeys.enginePreference) private var engine = EnginePreference.automatic.rawValue
    var isSheet = false
    @Environment(\.dismiss) private var dismiss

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
                    ArtworkKeyEditor()
                    Button("Fetch Missing Artwork") { scanner.refreshMetadata() }
                        .disabled(AppConfig.tmdbKey == nil)
                } header: {
                    Text("Artwork & Info")
                } footer: {
                    Text("Posters and descriptions come from themoviedb.org. Get a free API key at themoviedb.org → Settings → API.")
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
            .navigationTitle("Settings")
            .toolbar {
                if isSheet {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }
}
