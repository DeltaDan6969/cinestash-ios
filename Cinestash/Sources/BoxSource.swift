import Foundation

final class BoxSource: MediaSource, AccountLabeling {
    private let tokens: TokenProvider
    private let api = "https://api.box.com/2.0"

    init(tokens: TokenProvider) { self.tokens = tokens }

    private struct Items: Decodable {
        struct Entry: Decodable {
            let type: String
            let id: String
            let name: String
            let size: Int64?
            let modified_at: String?
        }
        let entries: [Entry]
        let total_count: Int
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let folder = folderID ?? "0"
        let iso = ISO8601DateFormatter()
        var results: [RemoteItem] = []
        var offset = 0
        while true {
            let url = URL(string: "\(api)/folders/\(folder)/items?fields=id,type,name,size,modified_at&limit=1000&offset=\(offset)")!
            let page = try await HTTP.json(Items.self, try await tokens.authorizedRequest(url))
            for e in page.entries where e.type == "file" || e.type == "folder" {
                results.append(RemoteItem(id: e.id, name: e.name, isFolder: e.type == "folder", size: e.size,
                                          modified: e.modified_at.flatMap { iso.date(from: $0) }))
            }
            offset += page.entries.count
            if page.entries.isEmpty || offset >= page.total_count { break }
        }
        return results
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        // /content redirects to a short-lived download server; the proxy follows it per range request.
        let tokens = self.tokens
        return PlaybackRequest(url: URL(string: "\(api)/files/\(item.id)/content")!, headers: {
            let token = try await tokens.accessToken()
            return ["Authorization": "Bearer \(token)"]
        }, fileName: item.name)
    }

    func accountLabel() async throws -> String {
        struct Me: Decodable { let login: String }
        return try await HTTP.json(Me.self, try await tokens.authorizedRequest(URL(string: "\(api)/users/me")!)).login
    }
}
