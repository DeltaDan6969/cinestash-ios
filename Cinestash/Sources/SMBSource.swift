import Foundation
import AMSMB2

/// A Windows, Mac or NAS shared folder, read directly over SMB 2/3.
/// Item IDs are "share/folder/file"; without a share in the settings, the root lists the server's shares.
final class SMBSource: MediaSource {
    /// What the user typed, taken apart: "nas", "smb://nas/Movies/Films", "\\nas\Movies".
    struct Address: Equatable {
        var server: String
        /// "Movies/Films", or "" for every share.
        var path: String

        init?(_ raw: String) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
            if s.lowercased().hasPrefix("smb:") { s = String(s.dropFirst(4)) }
            let parts = s.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
            guard let host = parts.first, !host.contains(" "), !host.contains("@") else { return nil }
            server = host
            path = parts.dropFirst().joined(separator: "/")
        }

        var url: URL? { URL(string: "smb://\(server)") }
    }

    private let root: String
    private let connections: SMBConnections

    init(accountID: UUID, config: SourceConfig) throws {
        guard let raw = config.serverURL, let address = Address(raw), let url = address.url else {
            throw SourceError.notConfigured("Missing server address.")
        }
        root = address.path
        let password = Keychain.get(String.self, for: "smb.\(accountID.uuidString)") ?? ""
        connections = SMBConnections(url: url, user: config.username ?? "", password: password)
    }

    static func split(_ id: String) -> (share: String, path: String) {
        let parts = id.split(separator: "/", maxSplits: 1).map(String.init)
        return (parts.first ?? "", parts.count > 1 ? parts[1] : "")
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let folder = folderID ?? root
        guard !folder.isEmpty else {
            return try await connections.shares().map { RemoteItem(id: $0, name: $0, isFolder: true, size: nil, modified: nil) }
        }
        let (share, path) = Self.split(folder)
        let entries = try await connections.use(share) { try await $0.contentsOfDirectory(atPath: path) }
        return entries.compactMap { entry -> RemoteItem? in
            guard let name = entry[.nameKey] as? String, !name.hasPrefix("."), !name.hasPrefix("$") else { return nil }
            let isFolder = entry[.isDirectoryKey] as? Bool
                ?? ((entry[.fileResourceTypeKey] as? URLFileResourceType) == .directory)
            return RemoteItem(id: folder + "/" + name, name: name, isFolder: isFolder,
                              size: (entry[.fileSizeKey] as? NSNumber)?.int64Value,
                              modified: entry[.contentModificationDateKey] as? Date)
        }
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let (share, path) = Self.split(item.id)
        // Asked afresh, in case the file has been replaced since the library was scanned.
        let attributes = try await connections.use(share) { try await $0.attributesOfItem(atPath: path) }
        guard let size = (attributes[.fileSizeKey] as? NSNumber)?.int64Value else { throw SourceError.badResponse }
        let contentType = VideoFormats.mimeType(item.name)
        let connections = self.connections
        let placeholder = URL(string: "smb://server")!
        return PlaybackRequest(url: placeholder, headers: nil, fileName: item.name, planner: { rangeHeader in
            var plan = ProxyResponse.rangedPlan(rangeHeader: rangeHeader, size: size, contentType: contentType,
                                                makeRequest: { _, _ in URLRequest(url: placeholder) }, transform: { _ in nil })
            if plan.request != nil {
                plan.reader = { range in
                    try await connections.use(share) {
                        try await $0.contents(atPath: path, range: range.lowerBound ..< range.upperBound + 1, progress: nil)
                    }
                }
            }
            return plan
        })
    }
}

/// One signed-in connection per share, made again when it has dropped (the phone slept, or the server restarted).
private actor SMBConnections {
    private let url: URL
    private let credential: URLCredential
    private var open: [String: Task<SMB2Manager, Error>] = [:]

    init(url: URL, user: String, password: String) {
        self.url = url
        credential = URLCredential(user: user.isEmpty ? "guest" : user, password: password, persistence: .none)
    }

    private func manager() throws -> SMB2Manager {
        guard let manager = SMB2Manager(url: url, credential: credential) else {
            throw SourceError.notConfigured(String(localized: "That doesn't look like a valid address."))
        }
        manager.timeout = 20
        return manager
    }

    func shares() async throws -> [String] {
        do {
            return try await manager().listShares().map(\.name).filter { !$0.hasSuffix("$") }
        } catch { throw Self.explain(error) }
    }

    private func connection(_ share: String) -> Task<SMB2Manager, Error> {
        if let task = open[share] { return task }
        let task = Task {
            let manager = try self.manager()
            try await manager.connectShare(name: share)
            return manager
        }
        open[share] = task
        return task
    }

    /// Only drops the connection that failed, not one another request has already replaced it with.
    private func drop(_ task: Task<SMB2Manager, Error>, _ share: String) {
        if open[share] == task { open[share] = nil }
    }

    nonisolated func use<T>(_ share: String, _ work: (SMB2Manager) async throws -> T) async throws -> T {
        for attempt in 0 ..< 2 {
            let task = await connection(share)
            do {
                return try await work(try await task.value)
            } catch {
                await drop(task, share)
                try Task.checkCancellation()
                // "Not found" and "not allowed" would be the same again.
                if attempt == 1 || Self.isFinal(error) { throw Self.explain(error) }
            }
        }
        throw SourceError.badResponse
    }

    private static func isFinal(_ error: Error) -> Bool {
        guard let code = (error as? POSIXError)?.code else { return false }
        return [.ENOENT, .EACCES].contains(code)
    }

    private static func explain(_ error: Error) -> Error {
        guard let code = (error as? POSIXError)?.code else { return error }
        switch code {
        case .EACCES: return SourceError.notConfigured(String(localized: "This login isn't allowed to open that folder or file."))
        // The SMB library reports every failed connection as EPERM, whatever the cause.
        case .EPERM:
            return SourceError.notConfigured(String(localized: "Couldn't connect. Check the address, user name, password and folder name, and that you're on the same network as the server."))
        case .ENOENT: return SourceError.notConfigured(String(localized: "That shared folder or file isn't on the server."))
        case .EIO, .ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ECONNREFUSED:
            return SourceError.notConfigured(String(localized: "Couldn't reach the server. Check the address, and that you're on the same network."))
        default: return error
        }
    }
}
