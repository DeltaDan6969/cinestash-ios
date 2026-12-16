import Foundation

/// WebDAV covers Nextcloud, ownCloud, Synology/QNAP NAS, pCloud, Box, Koofr, rclone serve and more.
final class WebDAVSource: MediaSource {
    private let baseURL: URL
    private let authHeader: String

    init(accountID: UUID, config: SourceConfig) throws {
        guard let s = config.webDAVURL, let url = URL(string: s) else {
            throw SourceError.notConfigured("Missing WebDAV address.")
        }
        let password = Keychain.get(String.self, for: "webdav.\(accountID.uuidString)") ?? ""
        let credentials = Data("\(config.username ?? ""):\(password)".utf8).base64EncodedString()
        self.baseURL = url
        self.authHeader = "Basic \(credentials)"
    }

    /// Item IDs are server paths (the `href` of each entry), e.g. "/remote.php/dav/files/me/Movies/".
    private func url(forPath path: String) -> URL {
        var c = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        // Re-encode defensively: some servers return hrefs with raw spaces etc.
        let decoded = path.removingPercentEncoding ?? path
        c.percentEncodedPath = decoded.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        c.query = nil
        return c.url!
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let folderURL = folderID.map { url(forPath: $0) } ?? baseURL
        var request = URLRequest(url: folderURL)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop>
        <d:displayname/><d:resourcetype/><d:getcontentlength/><d:getlastmodified/>
        </d:prop></d:propfind>
        """.utf8)
        let data = try await HTTP.send(request)
        let entries = WebDAVParser.parse(data)

        let selfPath = Self.normalize(folderURL.path)
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

        return entries.compactMap { (e: WebDAVParser.Entry) -> RemoteItem? in
            // The href may be absolute ("https://host/path") or just a path.
            let rawPath: String
            if let components = URLComponents(string: e.href), components.host != nil {
                rawPath = components.percentEncodedPath
            } else {
                rawPath = e.href
            }
            let decoded = rawPath.removingPercentEncoding ?? rawPath
            if Self.normalize(decoded) == selfPath { return nil }   // the folder itself
            let trimmed = decoded.hasSuffix("/") ? String(decoded.dropLast()) : decoded
            let name = e.displayName?.isEmpty == false ? e.displayName! : (trimmed as NSString).lastPathComponent
            if name.hasPrefix(".") { return nil }
            return RemoteItem(id: rawPath, name: name, isFolder: e.isCollection, size: e.contentLength,
                              modified: e.lastModified.flatMap { dateFormatter.date(from: $0) })
        }
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        let header = authHeader
        return PlaybackRequest(url: url(forPath: item.id), headers: { ["Authorization": header] }, fileName: item.name)
    }

    private static func normalize(_ path: String) -> String {
        var p = path.removingPercentEncoding ?? path
        while p.hasSuffix("/") && p.count > 1 { p.removeLast() }
        return p
    }
}

/// Minimal namespace-agnostic PROPFIND multistatus parser.
final class WebDAVParser: NSObject, XMLParserDelegate {
    struct Entry {
        var href = ""
        var displayName: String?
        var isCollection = false
        var contentLength: Int64?
        var lastModified: String?
    }

    private var entries: [Entry] = []
    private var current: Entry?
    private var text = ""

    static func parse(_ data: Data) -> [Entry] {
        let delegate = WebDAVParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        parser.parse()
        return delegate.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        switch Self.local(elementName) {
        case "response": current = Entry()
        case "collection": current?.isCollection = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Self.local(elementName) {
        case "href": if current?.href.isEmpty == true { current?.href = value }
        case "displayname": current?.displayName = value
        case "getcontentlength": current?.contentLength = Int64(value)
        case "getlastmodified": current?.lastModified = value
        case "response":
            if let current { entries.append(current) }
            current = nil
        default: break
        }
        text = ""
    }

    private static func local(_ name: String) -> String {
        name.components(separatedBy: ":").last?.lowercased() ?? name.lowercased()
    }
}
