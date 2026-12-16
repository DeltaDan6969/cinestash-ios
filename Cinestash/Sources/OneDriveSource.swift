import Foundation

final class OneDriveSource: MediaSource, AccountLabeling {
    private let tokens: TokenProvider
    private let api = "https://graph.microsoft.com/v1.0"

    init(tokens: TokenProvider) { self.tokens = tokens }

    private struct Children: Decodable {
        struct Item: Decodable {
            struct Folder: Decodable {}
            let id: String
            let name: String
            let size: Int64?
            let lastModifiedDateTime: String?
            let folder: Folder?
        }
        let value: [Item]
        let nextLink: String?
        enum CodingKeys: String, CodingKey { case value, nextLink = "@odata.nextLink" }
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let path = folderID.map { "me/drive/items/\($0)/children" } ?? "me/drive/root/children"
        var next: URL? = URL(string: "\(api)/\(path)?$top=999&$select=id,name,size,lastModifiedDateTime,folder,file")
        var results: [RemoteItem] = []
        let iso = ISO8601DateFormatter()
        while let url = next {
            let page = try await HTTP.json(Children.self, try await tokens.authorizedRequest(url))
            results += page.value.map {
                RemoteItem(id: $0.id, name: $0.name, isFolder: $0.folder != nil, size: $0.size,
                           modified: $0.lastModifiedDateTime.flatMap { iso.date(from: $0) })
            }
            next = page.nextLink.flatMap { URL(string: $0) }
        }
        return results
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        struct DownloadInfo: Decodable {
            let downloadUrl: String?
            enum CodingKeys: String, CodingKey { case downloadUrl = "@microsoft.graph.downloadUrl" }
        }
        let url = URL(string: "\(api)/me/drive/items/\(item.id)?$select=id,@microsoft.graph.downloadUrl")!
        let info = try await HTTP.json(DownloadInfo.self, try await tokens.authorizedRequest(url))
        if let link = info.downloadUrl, let direct = URL(string: link) {
            // Pre-authenticated, short-lived URL: no header needed.
            return PlaybackRequest(url: direct, headers: nil, fileName: item.name)
        }
        let tokens = self.tokens
        return PlaybackRequest(url: URL(string: "\(api)/me/drive/items/\(item.id)/content")!, headers: {
            let token = try await tokens.accessToken()
            return ["Authorization": "Bearer \(token)"]
        }, fileName: item.name)
    }

    func accountLabel() async throws -> String {
        struct Me: Decodable { let mail: String?; let userPrincipalName: String?; let displayName: String? }
        let me = try await HTTP.json(Me.self, try await tokens.authorizedRequest(URL(string: "\(api)/me")!))
        return me.mail ?? me.userPrincipalName ?? me.displayName ?? ""
    }
}
