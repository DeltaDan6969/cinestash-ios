import Foundation

final class DropboxSource: MediaSource, AccountLabeling {
    private let tokens: TokenProvider
    private let api = "https://api.dropboxapi.com/2"

    init(tokens: TokenProvider) { self.tokens = tokens }

    private struct ListResult: Decodable {
        struct Entry: Decodable {
            let tag: String
            let id: String?
            let name: String
            let size: Int64?
            let server_modified: String?
            enum CodingKeys: String, CodingKey { case tag = ".tag", id, name, size, server_modified }
        }
        let entries: [Entry]
        let cursor: String
        let has_more: Bool
    }

    private func rpc<T: Decodable>(_ endpoint: String, _ body: [String: Any]?, as type: T.Type) async throws -> T {
        var request = try await tokens.authorizedRequest(URL(string: "\(api)/\(endpoint)")!, method: "POST")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await HTTP.json(T.self, request)
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let iso = ISO8601DateFormatter()
        var page = try await rpc("files/list_folder", ["path": folderID ?? "", "limit": 2000], as: ListResult.self)
        var entries = page.entries
        while page.has_more {
            page = try await rpc("files/list_folder/continue", ["cursor": page.cursor], as: ListResult.self)
            entries += page.entries
        }
        return entries.compactMap { e in
            guard e.tag == "file" || e.tag == "folder", let id = e.id else { return nil }
            return RemoteItem(id: id, name: e.name, isFolder: e.tag == "folder", size: e.size,
                              modified: e.server_modified.flatMap { iso.date(from: $0) })
        }
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        struct Link: Decodable { let link: String }
        // A temporary link (valid ~4h) needs no auth header, so players can open it directly.
        let link = try await rpc("files/get_temporary_link", ["path": item.id], as: Link.self)
        guard let url = URL(string: link.link) else { throw SourceError.badResponse }
        return PlaybackRequest(url: url, headers: nil, fileName: item.name)
    }

    func accountLabel() async throws -> String {
        struct Account: Decodable { let email: String }
        return try await rpc("users/get_current_account", nil, as: Account.self).email
    }
}
