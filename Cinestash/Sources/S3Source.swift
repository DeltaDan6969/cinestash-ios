import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Any S3-compatible bucket: Amazon S3, Backblaze B2, Wasabi, Cloudflare R2, DigitalOcean Spaces,
/// Google Cloud Storage (HMAC keys), Scaleway, iDrive e2, Storj, MinIO…
/// Playback uses presigned URLs, so the players fetch directly from the bucket with no proxy.
final class S3Source: MediaSource {
    struct Settings {
        var endpoint: URL         // e.g. https://s3.us-west-004.backblazeb2.com
        var region: String
        var bucket: String
        var rootPrefix: String    // optional sub-folder, "" or "Movies/"
        var pathStyle: Bool
        var accessKey: String
        var secretKey: String
    }

    private let settings: Settings

    init(settings: Settings) {
        self.settings = settings
    }

    convenience init(accountID: UUID, config: SourceConfig) throws {
        guard let endpoint = config.s3Endpoint.flatMap(S3Source.normalizeEndpoint),
              let bucket = config.s3Bucket, !bucket.isEmpty else {
            throw SourceError.notConfigured("Missing S3 endpoint or bucket.")
        }
        let secret = Keychain.get(String.self, for: "s3.\(accountID.uuidString)") ?? ""
        var prefix = (config.s3Prefix ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if !prefix.isEmpty { prefix += "/" }
        self.init(settings: Settings(endpoint: endpoint, region: config.s3Region ?? "us-east-1", bucket: bucket,
                                     rootPrefix: prefix, pathStyle: config.s3PathStyle ?? true,
                                     accessKey: config.username ?? "", secretKey: secret))
    }

    static func normalizeEndpoint(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        guard let url = URL(string: s), url.host != nil else { return nil }
        return url
    }

    // MARK: Addressing & signing

    private func objectURL(key: String, query: [(String, String)], expires: Int = 24 * 3600, date: Date = Date()) -> URL {
        var host = settings.endpoint.host!
        var path = "/"
        if settings.pathStyle {
            path += SigV4.encodePath(settings.bucket) + (key.isEmpty ? "" : "/" + SigV4.encodePath(key))
            if key.isEmpty { path += "/" }
        } else {
            host = "\(settings.bucket).\(host)"
            path += SigV4.encodePath(key)
        }
        return SigV4.presign(method: "GET", scheme: settings.endpoint.scheme ?? "https", host: host,
                             port: settings.endpoint.port, path: path, query: query,
                             region: settings.region, accessKey: settings.accessKey, secretKey: settings.secretKey,
                             date: date, expires: expires)
    }

    func list(folderID: String?) async throws -> [RemoteItem] {
        let prefix = folderID ?? settings.rootPrefix
        var items: [RemoteItem] = []
        var token: String?
        repeat {
            var query: [(String, String)] = [("list-type", "2"), ("delimiter", "/"), ("prefix", prefix), ("max-keys", "1000")]
            if let token { query.append(("continuation-token", token)) }
            let data = try await HTTP.send(URLRequest(url: objectURL(key: "", query: query, expires: 600)))
            let page = S3ListParser.parse(data)
            for folder in page.folders where folder != prefix {
                let name = String(folder.dropFirst(prefix.count).dropLast())
                items.append(RemoteItem(id: folder, name: name, isFolder: true, size: nil, modified: nil))
            }
            for object in page.objects where object.key != prefix && !object.key.hasSuffix("/") {
                items.append(RemoteItem(id: object.key, name: String(object.key.dropFirst(prefix.count)),
                                        isFolder: false, size: object.size, modified: object.modified))
            }
            token = page.isTruncated ? page.nextToken : nil
        } while token != nil
        return items
    }

    func playbackRequest(for item: RemoteItem) async throws -> PlaybackRequest {
        PlaybackRequest(url: objectURL(key: item.id, query: []), headers: nil, fileName: item.name)
    }
}

/// AWS Signature Version 4, query-string ("presigned URL") variant.
enum SigV4 {
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    /// Encodes each path segment, keeping the slashes.
    static func encodePath(_ s: String) -> String {
        s.split(separator: "/", omittingEmptySubsequences: false).map { encode(String($0)) }.joined(separator: "/")
    }

    static func presign(method: String, scheme: String, host: String, port: Int?, path: String,
                        query: [(String, String)], region: String, service: String = "s3",
                        accessKey: String, secretKey: String, date: Date, expires: Int) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = formatter.string(from: date)
        let day = String(amzDate.prefix(8))
        let scope = "\(day)/\(region)/\(service)/aws4_request"

        let defaultPort = scheme == "https" ? 443 : 80
        let hostHeader = (port != nil && port != defaultPort) ? "\(host):\(port!)" : host

        var params: [(String, String)] = query
        params.append(("X-Amz-Algorithm", "AWS4-HMAC-SHA256"))
        params.append(("X-Amz-Credential", accessKey + "/" + scope))
        params.append(("X-Amz-Date", amzDate))
        params.append(("X-Amz-Expires", String(expires)))
        params.append(("X-Amz-SignedHeaders", "host"))

        var pairs: [String] = []
        let encodedParams: [(String, String)] = params.map { (pair: (String, String)) -> (String, String) in
            (encode(pair.0), encode(pair.1))
        }
        let sortedParams = encodedParams.sorted { (a: (String, String), b: (String, String)) -> Bool in
            if a.0 != b.0 { return a.0 < b.0 }
            return a.1 < b.1
        }
        for pair in sortedParams { pairs.append(pair.0 + "=" + pair.1) }
        let canonicalQuery: String = pairs.joined(separator: "&")

        let requestLines: [String] = [method, path, canonicalQuery, "host:" + hostHeader + "\n", "host", "UNSIGNED-PAYLOAD"]
        let canonicalRequest: String = requestLines.joined(separator: "\n")
        let hashedRequest: String = Digest.sha256(Data(canonicalRequest.utf8)).hexString
        let signLines: [String] = ["AWS4-HMAC-SHA256", amzDate, scope, hashedRequest]
        let stringToSign: String = signLines.joined(separator: "\n")

        var key = Data("AWS4\(secretKey)".utf8)
        for part in [day, region, service, "aws4_request"] { key = Digest.hmacSHA256(key: key, Data(part.utf8)) }
        let signature = Digest.hmacSHA256(key: key, Data(stringToSign.utf8)).hexString

        let url: String = scheme + "://" + hostHeader + path + "?" + canonicalQuery + "&X-Amz-Signature=" + signature
        return URL(string: url)!
    }
}

/// Parses a ListObjectsV2 response.
final class S3ListParser: NSObject, XMLParserDelegate {
    struct Object { var key = ""; var size: Int64 = 0; var modified: Date? }
    struct Page { var objects: [Object] = []; var folders: [String] = []; var isTruncated = false; var nextToken: String? }

    private var page = Page()
    private var current: Object?
    private var inPrefixes = false
    private var text = ""
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ data: Data) -> Page {
        let delegate = S3ListParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.page
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        text = ""
        if elementName == "Contents" { current = Object() }
        if elementName == "CommonPrefixes" { inPrefixes = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch elementName {
        case "Key": current?.key = text
        case "Size": current?.size = Int64(text) ?? 0
        case "LastModified": current?.modified = iso.date(from: text) ?? ISO8601DateFormatter().date(from: text)
        case "Contents": if let current { page.objects.append(current) }; current = nil
        case "Prefix": if inPrefixes { page.folders.append(text) }
        case "CommonPrefixes": inPrefixes = false
        case "IsTruncated": page.isTruncated = text == "true"
        case "NextContinuationToken": page.nextToken = text
        default: break
        }
        text = ""
    }
}
