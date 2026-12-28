import Foundation
import SwiftData

/// One place media can come from (a cloud account, a WebDAV server, a local folder).
protocol MediaSource: AnyObject {
    /// Lists a folder. `nil` means the root.
    func list(folderID: String?) async throws -> [RemoteItem]
    /// How to fetch a file's bytes for playback.
    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest
}

extension MediaSource {
    /// Lists a folder and sorts it folders-first, then by name.
    func sortedList(folderID: String?) async throws -> [RemoteItem] {
        try await list(folderID: folderID).sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}

/// Creates and caches a live `MediaSource` per saved account.
@MainActor
final class SourceRegistry: ObservableObject {
    let context: ModelContext
    private var cache: [UUID: MediaSource] = [:]

    init(context: ModelContext) {
        self.context = context
    }

    func account(id: UUID) -> SourceAccount? {
        let descriptor = FetchDescriptor<SourceAccount>(predicate: #Predicate<SourceAccount> { $0.id == id })
        return try? context.fetch(descriptor).first
    }

    func source(for account: SourceAccount) throws -> MediaSource {
        if let cached = cache[account.id] { return cached }
        let source: MediaSource
        switch account.kind {
        #if os(tvOS)
        case .files: throw SourceError.notConfigured("Apple TV has no Files app.")
        #else
        case .files:
            let files = try FilesSource(config: account.config)
            if let fresh = files.refreshedBookmark {
                var config = account.config
                config.bookmark = fresh
                account.config = config
                try? context.save()
            }
            source = files
        #endif
        case .webDAV:
            source = try WebDAVSource(accountID: account.id, config: account.config)
        case .googleDrive:
            let config = try OAuthProviders.google()
            source = GoogleDriveSource(tokens: TokenProvider(accountID: account.id, config: config))
        case .dropbox:
            let config = try OAuthProviders.dropbox()
            source = DropboxSource(tokens: TokenProvider(accountID: account.id, config: config))
        case .oneDrive:
            let config = try OAuthProviders.microsoft()
            source = OneDriveSource(tokens: TokenProvider(accountID: account.id, config: config))
        case .box:
            let config = try OAuthProviders.box()
            source = BoxSource(tokens: TokenProvider(accountID: account.id, config: config))
        case .mega:
            source = try MegaSource(accountID: account.id)
        case .s3:
            source = try S3Source(accountID: account.id, config: account.config)
        case .smb:
            source = try SMBSource(accountID: account.id, config: account.config)
        case .jellyfin:
            source = try JellyfinSource(accountID: account.id, config: account.config)
        case .plex:
            source = try PlexSource(accountID: account.id)
        }
        cache[account.id] = source
        return source
    }

    func source(id: UUID) throws -> MediaSource {
        guard let account = account(id: id) else { throw SourceError.notConfigured(String(localized: "This source was removed.")) }
        return try source(for: account)
    }

    /// Removes an account, its secrets and everything in the library that came from it.
    func remove(_ account: SourceAccount) {
        let id = account.id
        cache[id] = nil
        Keychain.delete("oauth.\(id.uuidString)")
        Keychain.delete("webdav.\(id.uuidString)")
        Keychain.delete("mega.\(id.uuidString)")
        Keychain.delete("s3.\(id.uuidString)")
        for kind in ["smb", "jellyfin", "plex"] { Keychain.delete("\(kind).\(id.uuidString)") }
        try? context.delete(model: LibraryItem.self, where: #Predicate<LibraryItem> { $0.sourceID == id })
        try? context.delete(model: LibraryFolder.self, where: #Predicate<LibraryFolder> { $0.sourceID == id })
        try? context.delete(model: PlaybackProgress.self, where: #Predicate<PlaybackProgress> { $0.sourceID == id })
        context.delete(account)
        try? context.save()
    }

    // MARK: Adding accounts

    #if !os(tvOS)
    func addOAuthAccount(kind: SourceKind) async throws -> SourceAccount {
        let config = try OAuthProviders.config(for: kind)
        let tokens = try await OAuthSignIn().signIn(with: config)
        let account = SourceAccount(kind: kind, name: kind.title)
        TokenProvider.store(tokens, accountID: account.id)
        let source = try source(for: account)
        if let labeled = source as? AccountLabeling, let label = try? await labeled.accountLabel() {
            account.detail = label
        }
        context.insert(account)
        try context.save()
        return account
    }
    #endif

    func addWebDAV(url: String, username: String, password: String) async throws -> SourceAccount {
        var trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.lowercased().hasPrefix("http") { trimmed = "https://" + trimmed }
        if !trimmed.hasSuffix("/") { trimmed += "/" }
        guard let parsed = URL(string: trimmed), let host = parsed.host else {
            throw SourceError.notConfigured(String(localized: "That doesn't look like a valid address."))
        }
        let account = SourceAccount(kind: .webDAV, name: host, detail: username,
                                    config: SourceConfig(webDAVURL: trimmed, username: username))
        Keychain.set(password, for: "webdav.\(account.id.uuidString)")
        do {
            let source = try WebDAVSource(accountID: account.id, config: account.config)
            _ = try await source.list(folderID: nil)
        } catch {
            Keychain.delete("webdav.\(account.id.uuidString)")
            throw error
        }
        context.insert(account)
        try context.save()
        return account
    }

    func addMega(email: String, password: String, twoFactorCode: String?) async throws -> SourceAccount {
        let session = try await MegaAPI.login(email: email, password: password, mfaCode: twoFactorCode)
        let account = SourceAccount(kind: .mega, name: "MEGA", detail: session.email ?? "",
                                    config: SourceConfig(username: session.email))
        Keychain.set(session, for: "mega.\(account.id.uuidString)")
        context.insert(account)
        try context.save()
        return account
    }

    func addMegaFolderLink(_ link: String, name: String) async throws -> SourceAccount {
        guard let parsed = MegaAPI.parseFolderLink(link) else {
            throw SourceError.notConfigured(String(localized: "That isn't a MEGA folder link. It should look like https://mega.nz/folder/…#…"))
        }
        let session = MegaSession(email: nil, password: nil, sid: nil, masterKey: parsed.key, folderHandle: parsed.handle)
        let account = SourceAccount(kind: .mega, name: name.isEmpty ? "MEGA shared folder" : name, detail: "Shared folder link")
        Keychain.set(session, for: "mega.\(account.id.uuidString)")
        do {
            _ = try await MegaSource(accountID: account.id).list(folderID: nil)
        } catch {
            Keychain.delete("mega.\(account.id.uuidString)")
            throw error
        }
        context.insert(account)
        try context.save()
        return account
    }

    func addS3(name: String, endpoint: String, region: String, bucket: String, prefix: String,
               pathStyle: Bool, accessKey: String, secretKey: String) async throws -> SourceAccount {
        guard let url = S3Source.normalizeEndpoint(endpoint) else {
            throw SourceError.notConfigured("That endpoint doesn't look right.")
        }
        let config = SourceConfig(username: accessKey.trimmingCharacters(in: .whitespaces),
                                  s3Endpoint: url.absoluteString,
                                  s3Region: region.isEmpty ? "us-east-1" : region.trimmingCharacters(in: .whitespaces),
                                  s3Bucket: bucket.trimmingCharacters(in: .whitespaces),
                                  s3Prefix: prefix, s3PathStyle: pathStyle)
        let account = SourceAccount(kind: .s3, name: name.isEmpty ? bucket : name, detail: url.host ?? "", config: config)
        Keychain.set(secretKey.trimmingCharacters(in: .whitespaces), for: "s3.\(account.id.uuidString)")
        do {
            _ = try await S3Source(accountID: account.id, config: config).list(folderID: nil)
        } catch {
            Keychain.delete("s3.\(account.id.uuidString)")
            throw error
        }
        context.insert(account)
        try context.save()
        return account
    }

    /// Saves a new account once its root can be listed; `key` holds its secret in the Keychain.
    private func save(_ account: SourceAccount, key: String) async throws -> SourceAccount {
        do {
            _ = try await source(for: account).list(folderID: nil)
        } catch {
            cache[account.id] = nil
            Keychain.delete(key)
            throw error
        }
        context.insert(account)
        try context.save()
        return account
    }

    func addSMB(address: String, username: String, password: String) async throws -> SourceAccount {
        guard let parsed = SMBSource.Address(address), parsed.url != nil else {
            throw SourceError.notConfigured(String(localized: "That doesn't look like a valid address."))
        }
        let user = username.trimmingCharacters(in: .whitespaces)
        let account = SourceAccount(kind: .smb, name: parsed.path.split(separator: "/").last.map(String.init) ?? parsed.server,
                                    detail: user.isEmpty ? parsed.server : "\(user) on \(parsed.server)",
                                    config: SourceConfig(serverURL: address, username: user))
        let key = "smb.\(account.id.uuidString)"
        Keychain.set(password, for: key)
        return try await save(account, key: key)
    }

    func addJellyfin(address: String, username: String, password: String) async throws -> SourceAccount {
        guard let server = MediaServerNames.serverURL(address, port: 8096) else {
            throw SourceError.notConfigured(String(localized: "That doesn't look like a valid address."))
        }
        let user = username.trimmingCharacters(in: .whitespaces)
        let (session, name) = try await JellyfinSource.signIn(server: server, username: user, password: password)
        let account = SourceAccount(kind: .jellyfin, name: name ?? "Jellyfin", detail: user,
                                    config: SourceConfig(serverURL: server.absoluteString, username: user))
        let key = "jellyfin.\(account.id.uuidString)"
        Keychain.set(session, for: key)
        return try await save(account, key: key)
    }

    func addPlex(token: String) async throws -> SourceAccount {
        let account = SourceAccount(kind: .plex, name: "Plex")
        let key = "plex.\(account.id.uuidString)"
        Keychain.set(token, for: key)
        return try await save(account, key: key)
    }

    func addFolder(url: URL) throws -> SourceAccount {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let account = SourceAccount(kind: .files, name: url.lastPathComponent, detail: "On this device / iCloud",
                                    config: SourceConfig(bookmark: bookmark))
        context.insert(account)
        try context.save()
        return account
    }
}

/// Sources that can tell which account they're signed in as.
protocol AccountLabeling {
    func accountLabel() async throws -> String
}
