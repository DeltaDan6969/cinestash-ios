import Foundation

/// A folder picked in the Files app: iCloud Drive, On My iPhone, USB drives, SMB servers
/// connected in Files, or any cloud app that ships a Files extension.
final class FilesSource: MediaSource {
    private let root: URL

    init(config: SourceConfig) throws {
        guard let bookmark = config.bookmark else { throw SourceError.notConfigured("Missing folder.") }
        var stale = false
        root = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        // Keep access for the lifetime of the app session.
        _ = root.startAccessingSecurityScopedResource()
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let folder = folderID.map { URL(fileURLWithPath: $0) } ?? root
        return try await Task.detached(priority: .userInitiated) { () throws -> [RemoteItem] in
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .nameKey]
            let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                   options: [.skipsHiddenFiles])
            return urls.map { url in
                let values = try? url.resourceValues(forKeys: Set(keys))
                var name = values?.name ?? url.lastPathComponent
                var realURL = url
                // Not-yet-downloaded iCloud files can appear as ".Name.ext.icloud".
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    name = String(name.dropFirst().dropLast(".icloud".count))
                    realURL = url.deletingLastPathComponent().appendingPathComponent(name)
                }
                return RemoteItem(id: realURL.path, name: name, isFolder: values?.isDirectory ?? false,
                                  size: values?.fileSize.map { Int64($0) },
                                  modified: values?.contentModificationDate)
            }
        }.value
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let url = URL(fileURLWithPath: item.id)
        // Make sure the file is actually on disk (downloads it from iCloud / the provider if needed).
        let localURL: URL = try await Task.detached(priority: .userInitiated) { () throws -> URL in
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            var coordinationError: NSError?
            var result: URL?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
                result = readURL
            }
            if let coordinationError { throw coordinationError }
            return result ?? url
        }.value
        return PlaybackRequest(url: localURL, headers: nil, fileName: item.name)
    }
}
