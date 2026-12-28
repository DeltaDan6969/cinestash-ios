import SwiftUI
import UniformTypeIdentifiers

struct AddSourceView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var registry: SourceRegistry
    @State private var pickingFolder = false
    @State private var working = false
    @State private var error: String?
    @State private var setupInfo: SourceKind?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { pickingFolder = true } label: {
                        row(.files, detail: String(localized: "iCloud Drive, On My iPhone, USB drives"))
                    }
                } header: {
                    Text("On this device")
                } footer: {
                    Text("Works with no setup. Any cloud app that adds itself to the Files app (Proton Drive, Sync.com, Tresorit, Synology Drive, Nextcloud…) can be picked here too.")
                }

                Section("At home") {
                    NavigationLink { SMBForm(onDone: { dismiss() }) } label: {
                        row(.smb, detail: String(localized: "A NAS, or a shared folder on a PC or Mac"))
                    }
                    NavigationLink { JellyfinForm(onDone: { dismiss() }) } label: {
                        row(.jellyfin, detail: String(localized: "Your own Jellyfin server"))
                    }
                    Button { run { _ = try await registry.addPlex(token: OAuthSignIn().signInToPlex()) } } label: {
                        row(.plex, detail: String(localized: "Your own Plex Media Server"))
                    }
                }

                Section("Sign in") {
                    ForEach([SourceKind.googleDrive, .dropbox, .oneDrive, .box]) { kind in
                        if kind.unavailableReason == nil {
                            Button { signIn(kind) } label: { row(kind, detail: String(localized: "Sign in with your account")) }
                        } else {
                            Button { setupInfo = kind } label: {
                                HStack {
                                    row(kind, detail: String(localized: "Not available yet"))
                                    Spacer()
                                    Image(systemName: "info.circle").foregroundStyle(.orange)
                                }
                            }
                            .tint(.primary)
                            .accessibilityHint("Shows why this isn't available and what to use instead")
                        }
                    }
                }

                Section("Log in with your details") {
                    NavigationLink { MegaForm(onDone: { dismiss() }) } label: {
                        row(.mega, detail: String(localized: "Your account or a shared folder link"))
                    }
                    NavigationLink { WebDAVForm(onDone: { dismiss() }) } label: {
                        row(.webDAV, detail: String(localized: "pCloud, Yandex Disk, Koofr, 4shared, Icedrive, Nextcloud, NAS…"))
                    }
                    NavigationLink { S3Form(onDone: { dismiss() }) } label: {
                        row(.s3, detail: String(localized: "Amazon S3, IDrive e2, Backblaze B2, Wasabi, Cloudflare R2…"))
                    }
                }
            }
            .disabled(working)
            .overlay { if working { ProgressView() } }
            .sheet(item: $setupInfo) { kind in setupSheet(kind) }
            .navigationTitle("Add Source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url):
                    do { _ = try registry.addFolder(url: url); dismiss() }
                    catch { self.error = error.localizedDescription }
                case .failure(let err):
                    self.error = err.localizedDescription
                }
            }
            .alert("Couldn't add source", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    private func setupSheet(_ kind: SourceKind) -> some View {
        var items: [InfoSheet.Item] = []
        if let app = kind.filesAppAlternative {
            items.append(.init(symbol: "folder", title: "Use it now through Files",
                               text: "Install the \(app) app from the App Store and sign in there. Then choose Files & iCloud Drive above, tap Browse, and pick your \(app) folder. No setup needed."))
        }
        items.append(.init(symbol: "key", title: "Direct sign-in (app developer)",
                           text: "Signing in to \(kind.title) from Cinestash needs the app to be registered with \(kind.title) first. Create an app in the developer console below, then: \(kind.unavailableReason ?? "")"))
        var links: [(title: String, url: URL)] = []
        if let console = kind.developerConsole { links.append(console) }
        return InfoSheet(title: kind.title, intro: "\(kind.title) sign-in isn't switched on in this version of Cinestash.",
                         items: items, links: links)
    }

    private func row(_ kind: SourceKind, detail: String) -> some View {
        Label {
            VStack(alignment: .leading) {
                Text(kind.title).foregroundStyle(.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: kind.symbol) }
    }

    private func signIn(_ kind: SourceKind) {
        run { _ = try await registry.addOAuthAccount(kind: kind) }
    }

    private func run(_ add: @escaping () async throws -> Void) {
        working = true
        Task {
            defer { working = false }
            do {
                try await add()
                dismiss()
            } catch SourceError.cancelled {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Shared "Connect" button + error area for the login forms.
private struct ConnectSection: View {
    let title: String
    let disabled: Bool
    let action: () async throws -> Void
    @State private var working = false
    @State private var error: String?

    var body: some View {
        if let error { Section { Text(error).foregroundStyle(.red) } }
        Section {
            Button {
                working = true
                error = nil
                Task {
                    defer { working = false }
                    do { try await action() } catch { self.error = error.localizedDescription }
                }
            } label: {
                HStack { Text(title); if working { Spacer(); ProgressView() } }
            }
            .disabled(disabled || working)
        }
    }
}

// MARK: - Network drives and Jellyfin

struct SMBForm: View {
    let onDone: () -> Void
    @EnvironmentObject private var registry: SourceRegistry
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section {
                TextField("192.168.1.20 or nas.local/Movies", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: {
                Text("Address")
            } footer: {
                Text("The name or IP address of the computer or NAS. Add a shared folder after it, or leave it out to see them all.")
            }
            Section {
                TextField("User name", text: $username)
                    .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
            } footer: {
                Text("Use the login for that computer or NAS, or leave both empty for guest access. Your password is stored in the iOS Keychain.")
            }
            ConnectSection(title: String(localized: "Connect"), disabled: address.isEmpty) {
                _ = try await registry.addSMB(address: address, username: username, password: password)
                onDone()
            }
        }
        .navigationTitle("Network Drive")
    }
}

struct JellyfinForm: View {
    let onDone: () -> Void
    @EnvironmentObject private var registry: SourceRegistry
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section {
                TextField("192.168.1.20 or https://jellyfin.example.com", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("User name", text: $username)
                    .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $password).textContentType(.password)
            } footer: {
                Text("Away from home, the server's address must start with https. Your password isn't kept, only the access Jellyfin gives this app.")
            }
            ConnectSection(title: String(localized: "Connect"), disabled: address.isEmpty || username.isEmpty) {
                _ = try await registry.addJellyfin(address: address, username: username, password: password)
                onDone()
            }
        }
        .navigationTitle("Jellyfin")
    }
}

// MARK: - MEGA

struct MegaForm: View {
    let onDone: () -> Void
    @EnvironmentObject private var registry: SourceRegistry
    @State private var mode = 0
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var link = ""
    @State private var name = ""

    var body: some View {
        Form {
            Picker("Connect with", selection: $mode) {
                Text("Account").tag(0)
                Text("Folder link").tag(1)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)

            if mode == 0 {
                Section {
                    TextField("E-mail", text: $email)
                        .keyboardType(.emailAddress).textContentType(.username)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                    TextField("2FA code (if enabled)", text: $code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                } footer: {
                    Text("Your password never leaves this device in readable form. Like the official MEGA app, Cinestash derives your keys locally and decrypts names and files on the phone.")
                }
                ConnectSection(title: String(localized: "Log In"), disabled: email.isEmpty || password.isEmpty) {
                    _ = try await registry.addMega(email: email, password: password, twoFactorCode: code)
                    onDone()
                }
            } else {
                Section {
                    TextField("https://mega.nz/folder/…#…", text: $link, axis: .vertical)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Name (optional)", text: $name)
                } footer: {
                    Text("Paste a MEGA folder link including the part after #. No account needed.")
                }
                ConnectSection(title: String(localized: "Add Folder"), disabled: link.isEmpty) {
                    _ = try await registry.addMegaFolderLink(link, name: name)
                    onDone()
                }
            }
        }
        .navigationTitle("MEGA")
    }
}

// MARK: - WebDAV

struct WebDAVPreset: Identifiable, Hashable {
    let name: String
    let url: String
    let note: String
    var id: String { name }

    static let all: [WebDAVPreset] = [
        WebDAVPreset(name: "Custom", url: "", note: "Enter your server's WebDAV address."),
        WebDAVPreset(name: "Nextcloud / ownCloud", url: "https://YOUR-SERVER/remote.php/dav/files/USERNAME/",
                     note: "Replace YOUR-SERVER and USERNAME. Use an app password (Settings → Security)."),
        WebDAVPreset(name: "pCloud (US)", url: "https://webdav.pcloud.com/", note: "Use your pCloud e-mail and password."),
        WebDAVPreset(name: "pCloud (EU)", url: "https://ewebdav.pcloud.com/", note: "For accounts stored in Europe."),
        WebDAVPreset(name: "Yandex Disk", url: "https://webdav.yandex.com/",
                     note: "Create an app password in Yandex ID → Security → App passwords (Files)."),
        WebDAVPreset(name: "Koofr", url: "https://app.koofr.net/dav/Koofr/",
                     note: "Create an app password in Koofr → Preferences → Password."),
        WebDAVPreset(name: "Icedrive", url: "https://webdav.icedrive.io/",
                     note: "Paid plans. Use the WebDAV access key from Icedrive settings as the password."),
        WebDAVPreset(name: "4shared", url: "https://webdav.4shared.com/", note: "Use your 4shared e-mail and password."),
        WebDAVPreset(name: "HiDrive (STRATO)", url: "https://webdav.hidrive.strato.com/", note: "Use your HiDrive user name."),
        WebDAVPreset(name: "OpenDrive", url: "https://webdav.opendrive.com/", note: "Use your OpenDrive e-mail and password."),
        WebDAVPreset(name: "Mail.ru Cloud", url: "https://webdav.cloud.mail.ru/", note: "Requires an app password for external apps."),
        WebDAVPreset(name: "MagentaCLOUD", url: "https://magentacloud.de/remote.php/webdav/", note: "Use your Telekom login or an app password."),
        WebDAVPreset(name: "Jianguoyun (坚果云)", url: "https://dav.jianguoyun.com/dav/", note: "Create an app password in account security settings."),
        WebDAVPreset(name: "InfiniCLOUD / TeraCLOUD", url: "https://SERVER.teracloud.jp/dav/",
                     note: "Replace SERVER with your server name and use the Apps password from My Page."),
        WebDAVPreset(name: "Hetzner Storage Box", url: "https://USERNAME.your-storagebox.de/", note: "Enable WebDAV for the Storage Box first."),
        WebDAVPreset(name: "Seafile", url: "https://YOUR-SERVER/seafdav/", note: "SeafDAV must be enabled on the server."),
        WebDAVPreset(name: "DriveHQ", url: "https://webdav.drivehq.com/", note: "Use your DriveHQ user name."),
        WebDAVPreset(name: "Synology / QNAP NAS", url: "https://YOUR-NAS:5006/", note: "Enable the WebDAV server on the NAS (Synology uses port 5006 for HTTPS)."),
        WebDAVPreset(name: "rclone serve webdav", url: "http://YOUR-COMPUTER:8080/",
                     note: "Serve any of rclone's 70+ cloud backends to Cinestash from a computer."),
    ]
}

struct WebDAVForm: View {
    let onDone: () -> Void
    @EnvironmentObject private var registry: SourceRegistry
    @State private var preset = WebDAVPreset.all[0]
    @State private var url = ""
    @State private var username = ""
    @State private var password = ""

    var body: some View {
        Form {
            Section {
                Picker("Service", selection: $preset) {
                    ForEach(WebDAVPreset.all) { Text($0.name).tag($0) }
                }
                .onChange(of: preset) { _, newValue in url = newValue.url }
            } footer: {
                Text(preset.note)
            }
            Section {
                TextField("https://server/path/", text: $url)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("User name or e-mail", text: $username)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password or app password", text: $password)
            } footer: {
                Text("Your password is stored in the iOS Keychain.")
            }
            ConnectSection(title: String(localized: "Connect"), disabled: url.isEmpty || url.contains("YOUR-") || url.contains("SERVER.")) {
                _ = try await registry.addWebDAV(url: url, username: username, password: password)
                onDone()
            }
        }
        .navigationTitle("WebDAV")
    }
}

// MARK: - S3

struct S3Preset: Identifiable, Hashable {
    let name: String
    let endpoint: String
    let region: String
    let pathStyle: Bool
    let note: String
    var id: String { name }

    static let all: [S3Preset] = [
        S3Preset(name: "Amazon S3", endpoint: "s3.us-east-1.amazonaws.com", region: "us-east-1", pathStyle: false,
                 note: "Change us-east-1 in both fields to your bucket's region. Use an IAM key with s3:ListBucket and s3:GetObject."),
        S3Preset(name: "IDrive e2", endpoint: "YOUR-ENDPOINT.idrivee2.com", region: "us-east-1", pathStyle: true,
                 note: "In the IDrive e2 console, create an access key under Access Keys and copy your region's endpoint (it looks like abcd.va.idrivee2-12.com). The region can stay us-east-1."),
        S3Preset(name: "Backblaze B2", endpoint: "s3.us-west-004.backblazeb2.com", region: "us-west-004", pathStyle: true,
                 note: "Copy the S3 endpoint from your bucket's details; the region is the part after “s3.”. Use an application key."),
        S3Preset(name: "Wasabi", endpoint: "s3.us-east-1.wasabisys.com", region: "us-east-1", pathStyle: true,
                 note: "Use your bucket's region in both fields."),
        S3Preset(name: "Cloudflare R2", endpoint: "ACCOUNT_ID.r2.cloudflarestorage.com", region: "auto", pathStyle: true,
                 note: "Replace ACCOUNT_ID. Create an R2 API token with Object Read access."),
        S3Preset(name: "Google Cloud Storage", endpoint: "storage.googleapis.com", region: "auto", pathStyle: true,
                 note: "Create HMAC keys under Cloud Storage → Settings → Interoperability."),
        S3Preset(name: "DigitalOcean Spaces", endpoint: "nyc3.digitaloceanspaces.com", region: "us-east-1", pathStyle: true,
                 note: "Replace nyc3 with your Space's region."),
        S3Preset(name: "Scaleway", endpoint: "s3.fr-par.scw.cloud", region: "fr-par", pathStyle: true, note: "Use your bucket's region."),
        S3Preset(name: "Storj", endpoint: "gateway.storjshare.io", region: "us-1", pathStyle: true, note: "Create S3 credentials in the Storj console."),
        S3Preset(name: "MinIO / other", endpoint: "", region: "us-east-1", pathStyle: true, note: "Any S3-compatible server."),
    ]
}

struct S3Form: View {
    let onDone: () -> Void
    @EnvironmentObject private var registry: SourceRegistry
    @State private var preset = S3Preset.all[0]
    @State private var endpoint = S3Preset.all[0].endpoint
    @State private var region = S3Preset.all[0].region
    @State private var pathStyle = S3Preset.all[0].pathStyle
    @State private var bucket = ""
    @State private var prefix = ""
    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var name = ""

    var body: some View {
        Form {
            Section {
                Picker("Service", selection: $preset) {
                    ForEach(S3Preset.all) { Text($0.name).tag($0) }
                }
                .onChange(of: preset) { _, p in
                    endpoint = p.endpoint
                    region = p.region
                    pathStyle = p.pathStyle
                }
            } footer: {
                Text(preset.note)
            }
            Section("Bucket") {
                TextField("Endpoint", text: $endpoint)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Region", text: $region).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Bucket name", text: $bucket).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Folder inside bucket (optional)", text: $prefix).textInputAutocapitalization(.never).autocorrectionDisabled()
                Toggle("Path-style URLs", isOn: $pathStyle)
            }
            Section {
                TextField("Access key ID", text: $accessKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Secret access key", text: $secretKey)
                TextField("Display name (optional)", text: $name)
            } header: {
                Text("Credentials")
            } footer: {
                Text("A read-only key is enough. The secret is stored in the iOS Keychain; videos play through short-lived signed links.")
            }
            ConnectSection(title: String(localized: "Connect"),
                           disabled: endpoint.isEmpty || bucket.isEmpty || accessKey.isEmpty || secretKey.isEmpty) {
                _ = try await registry.addS3(name: name, endpoint: endpoint, region: region, bucket: bucket, prefix: prefix,
                                             pathStyle: pathStyle, accessKey: accessKey, secretKey: secretKey)
                onDone()
            }
        }
        .navigationTitle("S3-compatible")
    }
}
