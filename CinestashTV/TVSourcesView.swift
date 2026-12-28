import SwiftUI
import SwiftData

struct TVSourcesView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @EnvironmentObject private var scanner: LibraryScanner
    @Environment(\.modelContext) private var context
    @Query(sort: \SourceAccount.createdAt) private var accounts: [SourceAccount]
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""

    var body: some View {
        NavigationStack {
            List {
                if !accounts.isEmpty {
                    Section("Your sources") {
                        ForEach(accounts) { account in
                            NavigationLink { TVFolderView(account: account, folderID: nil, name: account.name) } label: {
                                Label { Text(account.name) } icon: { Image(systemName: account.kind.symbol) }
                            }
                            .contextMenu {
                                Button("Remove", role: .destructive) {
                                    registry.remove(account)
                                    TVBackup.save(context)
                                }
                            }
                        }
                    }
                }
                Section {
                    link(.smb) { TVLoginForm(kind: .smb) }
                    link(.jellyfin) { TVLoginForm(kind: .jellyfin) }
                    link(.plex) { TVPlexView() }
                    link(.webDAV) { TVLoginForm(kind: .webDAV) }
                    link(.mega) { TVLoginForm(kind: .mega) }
                } header: {
                    Text("Add a source")
                } footer: {
                    Text("Google Drive, Dropbox, OneDrive and Box need a web browser to sign in, which Apple TV doesn't have.")
                }
                Section("Library") {
                    Button(scanner.isScanning ? "Scanning…" : "Rescan Library") { scanner.scanAll() }.disabled(scanner.isScanning)
                    if AppConfig.bundledTMDBKey == nil {
                        TextField("TMDB key, for posters and descriptions", text: $tmdbKey)
                    }
                    Text("This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Sources")
        }
    }

    private func link<V: View>(_ kind: SourceKind, @ViewBuilder _ view: @escaping () -> V) -> some View {
        NavigationLink(destination: view) { Label { Text(kind.title) } icon: { Image(systemName: kind.symbol) } }
    }
}

/// A source's folders: pick what goes in the library, or play a file straight away.
struct TVFolderView: View {
    let account: SourceAccount
    let folderID: String?
    let name: String
    @EnvironmentObject private var registry: SourceRegistry
    @EnvironmentObject private var scanner: LibraryScanner
    @EnvironmentObject private var player: TVPlayback
    @Environment(\.modelContext) private var context
    @Query private var folders: [LibraryFolder]
    @State private var items: [RemoteItem]?
    @State private var error: String?

    private var saved: LibraryFolder? { folders.first { $0.sourceID == account.id && $0.folderID == (folderID ?? "") } }

    var body: some View {
        List {
            Section {
                if let saved {
                    Button("Remove This Folder from Library", role: .destructive) {
                        scanner.removeFolder(saved)
                        TVBackup.save(context)
                    }
                } else {
                    Button("Add This Folder to Library", systemImage: "plus") {
                        scanner.addFolder(sourceID: account.id, folderID: folderID, name: name)
                        TVBackup.save(context)
                    }
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            if items == nil && error == nil { ProgressView() }
            ForEach(items ?? []) { item in
                if item.isFolder {
                    NavigationLink { TVFolderView(account: account, folderID: item.id, name: item.name) } label: {
                        Label(item.name, systemImage: "folder")
                    }
                } else if item.isVideo {
                    Button { player.play(PlayableItem(sourceID: account.id, file: item, title: item.name)) } label: {
                        Label(item.name, systemImage: "film")
                    }
                }
            }
        }
        .navigationTitle(name)
        .task {
            do { items = try await registry.source(for: account).sortedList(folderID: folderID) }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct TVLoginForm: View {
    let kind: SourceKind
    @EnvironmentObject private var registry: SourceRegistry
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    private var addressHint: LocalizedStringKey {
        switch kind {
        case .smb: return "192.168.1.20 or nas.local/Movies"
        case .jellyfin: return "192.168.1.20 or https://jellyfin.example.com"
        default: return "https://server/path/"
        }
    }

    var body: some View {
        Form {
            if kind != .mega {
                TextField(addressHint, text: $address).keyboardType(.URL).autocorrectionDisabled()
            }
            TextField(kind == .mega ? "E-mail" : "User name", text: $username).textContentType(.username).autocorrectionDisabled()
            SecureField("Password", text: $password).textContentType(.password)
            if kind == .mega { TextField("2FA code (if enabled)", text: $code).keyboardType(.numberPad) }
            if let error { Text(error).foregroundStyle(.red) }
            Button(working ? "Connecting…" : "Connect") {
                working = true
                error = nil
                Task {
                    defer { working = false }
                    do {
                        try await connect()
                        TVBackup.save(context)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
            .disabled(working || (kind == .mega ? username.isEmpty : address.isEmpty))
        }
        .navigationTitle(kind.title)
    }

    private func connect() async throws {
        switch kind {
        case .smb: _ = try await registry.addSMB(address: address, username: username, password: password)
        case .jellyfin: _ = try await registry.addJellyfin(address: address, username: username, password: password)
        case .mega: _ = try await registry.addMega(email: username, password: password, twoFactorCode: code)
        default: _ = try await registry.addWebDAV(url: address, username: username, password: password)
        }
    }
}

/// Plex sign-in: a code to type in on a phone or computer.
struct TVPlexView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var code: String?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 40) {
            Text("On your phone or computer, go to **plex.tv/link** and enter:").font(.title3)
            if let code {
                Text(code).font(.system(size: 110, weight: .bold, design: .monospaced)).kerning(20)
            } else if error == nil {
                ProgressView()
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .navigationTitle("Plex")
        .task {
            do {
                let pin = try await PlexSource.makePin(short: true)
                code = pin.code
                // Codes last 15 minutes.
                for _ in 0 ..< 300 {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    if let token = try? await PlexSource.token(for: pin), !token.isEmpty {
                        _ = try await registry.addPlex(token: token)
                        TVBackup.save(context)
                        dismiss()
                        return
                    }
                }
                code = nil
                error = "That code has run out. Go back and try again."
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
}
