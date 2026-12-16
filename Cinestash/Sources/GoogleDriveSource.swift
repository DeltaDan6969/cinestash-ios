import Foundation

final class GoogleDriveSource: MediaSource, AccountLabeling {
    private let tokens: TokenProvider
    private let api = "https://www.googleapis.com/drive/v3"

    init(tokens: TokenProvider) { self.tokens = tokens }

    private struct FileList: Decodable {
        struct File: Decodable {
            let id: String
            let name: String
            let mimeType: String
            let size: String?
            let modifiedTime: String?
        }
        let files: [File]
        let nextPageToken: String?
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let parent = folderID ?? "root"
        var results: [RemoteItem] = []
        var pageToken: String?
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        repeat {
            var c = URLComponents(string: "\(api)/files")!
            var q = [
                URLQueryItem(name: "q", value: "'\(parent)' in parents and trashed = false"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime)"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "includeItemsFromAllDrives", value: "true"),
            ]
            if let pageToken { q.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            c.queryItems = q
            let page = try await HTTP.json(FileList.self, try await tokens.authorizedRequest(c.url!))
            for f in page.files {
                let isFolder = f.mimeType == "application/vnd.google-apps.folder"
                // Skip Docs/Sheets etc. – they have no downloadable bytes.
                if !isFolder && f.mimeType.hasPrefix("application/vnd.google-apps.") { continue }
                results.append(RemoteItem(id: f.id, name: f.name, isFolder: isFolder,
                                          size: f.size.flatMap { Int64($0) },
                                          modified: f.modifiedTime.flatMap { iso.date(from: $0) }))
            }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return results
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let url = URL(string: "\(api)/files/\(item.id)?alt=media&supportsAllDrives=true")!
        let tokens = self.tokens
        return PlaybackRequest(url: url, headers: {
            let token = try await tokens.accessToken()
            return ["Authorization": "Bearer \(token)"]
        }, fileName: item.name)
    }

    func accountLabel() async throws -> String {
        struct About: Decodable {
            struct User: Decodable {
                let emailAddress: String?
                let displayName: String?
            }
            let user: User
        }
        let url = URL(string: "\(api)/about?fields=user(emailAddress,displayName)")!
        let about = try await HTTP.json(About.self, try await tokens.authorizedRequest(url))
        return about.user.emailAddress ?? about.user.displayName ?? ""
    }
}
