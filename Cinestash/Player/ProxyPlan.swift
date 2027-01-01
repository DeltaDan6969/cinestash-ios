import Foundation

/// Rewrites bytes on their way from the cloud to the player (e.g. MEGA decryption).
protocol StreamTransform: AnyObject {
    func process(_ data: Data) -> Data
}

/// Drops the first `count` output bytes of another transform (used to start mid-block).
final class DroppingTransform: StreamTransform {
    private let inner: StreamTransform?
    private var remaining: Int

    init(_ inner: StreamTransform?, drop count: Int) {
        self.inner = inner
        self.remaining = count
    }

    func process(_ data: Data) -> Data {
        let out = inner?.process(data) ?? data
        guard remaining > 0 else { return out }
        let n = min(remaining, out.count)
        remaining -= n
        return Data(out.dropFirst(n))
    }
}

/// How the local proxy should answer one player request.
struct ProxyPlan {
    /// Upstream request to stream from; nil to send only `responseHead`.
    var request: URLRequest?
    /// HTTP head to send to the player instead of the upstream's own.
    var responseHead: String?
    var transform: StreamTransform?
<<<<<<< ours
=======
    /// Reads the bytes itself instead of `request`, for places that don't speak HTTP (network drives).
    var reader: ((ClosedRange<Int64>) async throws -> Data)?
    /// Called when the cloud refuses `request`: forgets its link, so the next plan gets a new one.
    var refused: (() async -> Void)?
>>>>>>> theirs
}

enum ByteRange: Equatable {
    case full
    case partial(start: Int64, end: Int64)
    case unsatisfiable

    /// Parses a `Range: bytes=…` header against a resource of `size` bytes.
    static func parse(_ header: String?, size: Int64) -> ByteRange {
        guard let header = header?.trimmingCharacters(in: .whitespaces).lowercased(),
              header.hasPrefix("bytes=") else { return .full }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return .full }
        if parts[0].isEmpty {
            // "bytes=-500": the last 500 bytes.
            guard let suffix = Int64(parts[1]), suffix > 0 else { return .full }
            if size == 0 { return .unsatisfiable }
            return .partial(start: max(0, size - suffix), end: size - 1)
        }
        guard let start = Int64(parts[0]) else { return .full }
        if start >= size { return .unsatisfiable }
        var end = size - 1
        if !parts[1].isEmpty {
            guard let e = Int64(parts[1]), e >= start else { return .full }
            end = min(e, size - 1)
        }
        return .partial(start: start, end: end)
    }
}

enum ProxyResponse {
    static func head(status: Int, contentLength: Int64, contentRange: String? = nil, contentType: String? = nil) -> String {
        var h = "HTTP/1.1 \(status) \(reason(status))\r\n"
        h += "Content-Length: \(contentLength)\r\n"
        if let contentRange { h += "Content-Range: \(contentRange)\r\n" }
        h += "Content-Type: \(contentType ?? "application/octet-stream")\r\n"
        h += "Accept-Ranges: bytes\r\nConnection: close\r\n\r\n"
        return h
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 416: return "Range Not Satisfiable"
        case 502: return "Bad Gateway"
        default: return "Status"
        }
    }

    /// Builds the plan for serving a `size`-byte file that the upstream can fetch in byte ranges.
    /// `makeRequest(start, end)` builds the upstream request; `transform(start)` builds the
    /// byte transform for data starting at `start` (already aligned by the caller if needed).
    static func rangedPlan(rangeHeader: String?, size: Int64, contentType: String?,
                           makeRequest: (Int64, Int64) -> URLRequest,
                           transform: (Int64) -> StreamTransform?) -> ProxyPlan {
        let range = ByteRange.parse(rangeHeader, size: size)
        switch range {
        case .unsatisfiable:
            var h = "HTTP/1.1 416 \(reason(416))\r\nContent-Range: bytes */\(size)\r\n"
            h += "Content-Length: 0\r\nConnection: close\r\n\r\n"
            return ProxyPlan(request: nil, responseHead: h, transform: nil)
        case .full where size == 0:
            return ProxyPlan(request: nil, responseHead: head(status: 200, contentLength: 0, contentType: contentType))
        case .full:
            return ProxyPlan(request: makeRequest(0, size - 1),
                             responseHead: head(status: 200, contentLength: size, contentType: contentType),
                             transform: transform(0))
        case .partial(let start, let end):
            return ProxyPlan(request: makeRequest(start, end),
                             responseHead: head(status: 206, contentLength: end - start + 1,
                                                contentRange: "bytes \(start)-\(end)/\(size)", contentType: contentType),
                             transform: transform(start))
        }
    }
}
