import Foundation
import Network

/// A tiny HTTP server on 127.0.0.1. It:
///  - forwards player range requests to cloud URLs, adding auth headers
///    (Google Drive, WebDAV, Box) so files stream without downloading first;
///  - runs source-specific plans that rewrite bytes on the way (MEGA decryption);
///  - receives OAuth redirects for providers that only allow loopback redirect URIs (Box).
final class LocalStreamProxy {
    static let shared = LocalStreamProxy()

    private struct Route {
        let upstream: URL
        let headers: (() async throws -> [String: String])?
        let planner: ((String?) async throws -> ProxyPlan)?
        let contentType: String?
        /// Bytes to change on the way (MP4 labels Apple's player won't show).
        var patches: [MP4SampleEntryFix.Patch] = []
    }

    private let queue = DispatchQueue(label: "cinestash.proxy")
    private let lock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var routes: [String: Route] = [:]
    private var callbacks: [String: (URL) -> Void] = [:]
    private var remuxes: [(token: String, session: HLSRemuxSession)] = []
    /// Second listener on the Wi-Fi network, started only for casting. It serves just the
    /// streams in `lanTokens` (never OAuth callbacks or anything else).
    private var lanListener: NWListener?
    private var lanPort: UInt16 = 0
    private var lanTokens: Set<String> = []
    /// Recent requests per repackaged stream ("GET seg0.m4s 200"), shown when Apple's player fails.
    private var remuxRequests: [String: [String]] = [:]

    /// What Apple's player asked for on a repackaged stream, and what it got back.
    func requestLog(for url: URL) -> [String] {
        let parts = url.path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "hls" else { return [] }
        return lock.withLock { remuxRequests[String(parts[1])] ?? [] }
    }

    private func logRemux(_ token: String, _ entry: String) {
        lock.withLock {
            var list = remuxRequests[token] ?? []
            list.append(entry)
            if list.count > 8 { list.removeFirst(list.count - 8) }
            remuxRequests[token] = list
        }
    }

    /// Returns a local URL that serves `request`'s bytes.
    func localURL(for request: PlaybackRequest) async throws -> URL {
        let port = try await ensureStarted()
        let token = UUID().uuidString
        let route = Route(upstream: request.url, headers: request.headers, planner: request.planner,
                          contentType: VideoFormats.mimeType(request.fileName))
        lock.withLock { routes[token] = route }
        // Keep the real extension so players can guess the container.
        let ext = VideoFormats.ext(request.fileName)
        return URL(string: "http://127.0.0.1:\(port)/stream/\(token)/video.\(ext.isEmpty ? "bin" : ext)")!
    }

    /// Makes the stream at `localURL` change these bytes whenever it sends them.
    func setPatches(_ patches: [MP4SampleEntryFix.Patch], for localURL: URL) {
        let parts = localURL.path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "stream" else { return }
        lock.withLock { routes[String(parts[1])]?.patches = patches }
    }

    /// Serves an MKV repackaged as HLS for Apple's player; returns the playlist URL.
    func localURL(for remux: HLSRemuxSession) async throws -> URL {
        let port = try await ensureStarted()
        let token = UUID().uuidString
        lock.withLock {
            remuxes.append((token, remux))
            if remuxes.count > 2 { remuxes.removeFirst(remuxes.count - 2) }   // one playing, one closing
        }
        return URL(string: "http://127.0.0.1:\(port)/hls/\(token)/master.m3u8")!
    }

    /// Registers a one-shot OAuth redirect handler and returns the redirect URI to give the provider.
    func oauthCallbackURL(name: String, handler: @escaping (URL) -> Void) async throws -> URL {
        let port = try await ensureStarted()
        lock.withLock { callbacks[name] = handler }
        return URL(string: "http://127.0.0.1:\(port)/oauth/\(name)")!
    }

    /// Makes a stream from `localURL(for:)` reachable by a Chromecast on the same Wi-Fi.
    func lanURL(for local: URL) async throws -> URL {
        let parts = local.path.split(separator: "/")
        guard parts.count >= 2, let ip = Self.wifiAddress() else { throw URLError(.notConnectedToInternet) }
        lock.withLock { _ = lanTokens.insert(String(parts[1])) }
        let port = try await ensureLANStarted()
        var components = URLComponents(url: local, resolvingAgainstBaseURL: false)
        components?.host = ip
        components?.port = Int(port)
        guard let url = components?.url else { throw URLError(.badURL) }
        return url
    }

    /// Stops serving cast streams on the network.
    func stopLAN() {
        let listener = lock.withLock { () -> NWListener? in
            let l = lanListener
            lanListener = nil
            lanPort = 0
            lanTokens.removeAll()
            return l
        }
        listener?.cancel()
    }

    private func ensureLANStarted() async throws -> UInt16 {
        let running: UInt16? = lock.withLock { lanListener != nil && lanPort != 0 ? lanPort : nil }
        if let running { return running }
        let started = try await startListener(port: .any, lan: true)
        lock.withLock {
            lanListener = started.0
            lanPort = started.1
        }
        return started.1
    }

    /// This device's IPv4 address on Wi-Fi (en0).
    static func wifiAddress() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var result: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: ifa.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result = String(cString: host)
                break
            }
        }
        return result
    }

    /// Preferred port, so loopback OAuth redirect URIs stay the same between launches.
    static let preferredPort: UInt16 = 53682

    private func ensureStarted() async throws -> UInt16 {
        let running: (NWListener, UInt16)? = lock.withLock {
            if let listener, port != 0 { return (listener, port) }
            return nil
        }
        if let running {
            let (current, runningPort) = running
            // iOS can quietly close the listening socket while the app is in the background,
            // leaving a listener that never answers: check it still takes connections.
            if await Self.answers(port: runningPort) { return runningPort }
            current.cancel()
            reset(current)
        }

        let started: (NWListener, UInt16)
        do {
            started = try await startListener(port: NWEndpoint.Port(rawValue: Self.preferredPort)!)
        } catch {
            started = try await startListener(port: .any)
        }
        lock.withLock {
            self.listener = started.0
            self.port = started.1
        }
        return started.1
    }

    private func startListener(port requested: NWEndpoint.Port, lan: Bool = false) async throws -> (NWListener, UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        if lan {
            listener = try NWListener(using: params, on: requested)
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: requested)
            listener = try NWListener(using: params)
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection, lan: lan)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            // All state updates arrive on `queue`, so this flag is only touched there.
            let once = ResumeOnce()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard once.claim() else { return }
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.cancel()
                    guard once.claim() else { if !lan { self?.reset(listener) }; return }
                    continuation.resume(throwing: error)
                case .cancelled:
                    if once.isClaimed && !lan { self?.reset(listener) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        return (listener, port)
    }

    /// Forgets `old` if it's still the current listener (a replacement is left alone).
    private func reset(_ old: NWListener) {
        lock.lock()
        if listener === old {
            listener = nil
            port = 0
        }
        lock.unlock()
    }

    /// True if something accepts a connection on 127.0.0.1:`port` within a second.
    private static func answers(port: UInt16) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        let probeQueue = DispatchQueue(label: "cinestash.proxy.probe")
        return await withCheckedContinuation { continuation in
            let once = ResumeOnce()
            func finish(_ ok: Bool) {
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: ok)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled, .waiting: finish(false)
                default: break
                }
            }
            connection.start(queue: probeQueue)
            probeQueue.asyncAfter(deadline: .now() + 1.0) { finish(false) }
        }
    }

    // MARK: Connections

    private func handle(_ connection: NWConnection, lan: Bool) {
        connection.start(queue: queue)
        readHead(connection, buffer: Data(), lan: lan)
    }

    private func readHead(_ connection: NWConnection, buffer: Data, lan: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection, lan: lan)
            } else if error != nil || isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.readHead(connection, buffer: buffer, lan: lan)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection, lan: Bool) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return send(connection, ProxyResponse.head(status: 400, contentLength: 0)) }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let pathParts = target.split(separator: "?", maxSplits: 1)[0].split(separator: "/")

        if lan {
            // Only streams handed to a Chromecast are visible on the network.
            let allowed = pathParts.count >= 2 && (pathParts[0] == "hls" || pathParts[0] == "stream")
                && lock.withLock { lanTokens.contains(String(pathParts[1])) }
            if method == "OPTIONS" && allowed {
                return send(connection, "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\n"
                            + "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\nAccess-Control-Allow-Headers: Range\r\n"
                            + "Content-Length: 0\r\nConnection: close\r\n\r\n")
            }
            guard allowed else { return send(connection, ProxyResponse.head(status: 404, contentLength: 0)) }
        }

        if pathParts.count == 2, pathParts[0] == "oauth" {
            return handleOAuth(name: String(pathParts[1]), target: target, on: connection)
        }

        if pathParts.count == 3, pathParts[0] == "hls", method == "GET" || method == "HEAD" {
            let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
                .map { String($0.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
            return handleRemux(token: String(pathParts[1]), file: String(pathParts[2]), method: method,
                               range: range, on: connection)
        }

        guard method == "GET" || method == "HEAD", pathParts.count >= 2, pathParts[0] == "stream" else {
            return send(connection, ProxyResponse.head(status: 404, contentLength: 0))
        }
        lock.lock()
        let route = routes[String(pathParts[1])]
        lock.unlock()
        guard let route else { return send(connection, ProxyResponse.head(status: 404, contentLength: 0)) }

        var incoming: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            incoming[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        Task {
            do {
                if let planner = route.planner {
                    let plan = try await planner(incoming["range"])
                    guard method == "GET", let request = plan.request else {
                        return self.send(connection, plan.responseHead ?? ProxyResponse.head(status: 200, contentLength: 0))
                    }
                    // Big reads go out over several connections at once: MEGA and other clouds
                    // limit each connection, which made high-bitrate 4K MP4s stutter.
                    if let head = plan.responseHead, let span = ParallelForwarder.span(of: head),
                       plan.reader != nil || plan.refused != nil || span.upperBound - span.lowerBound >= ParallelForwarder.minimumLength {
                        ParallelForwarder(connection: connection, head: head, span: span,
                                          planner: planner, patches: route.patches).start()
                        return
                    }
                    StreamForwarder(connection: connection, contentType: route.contentType,
                                    fixedHead: plan.responseHead, transform: plan.transform,
                                    patches: route.patches).start(request)
                    return
                }
                var request = URLRequest(url: route.upstream)
                request.httpMethod = method
                if let range = incoming["range"] { request.setValue(range, forHTTPHeaderField: "Range") }
                if let headers = route.headers {
                    for (k, v) in try await headers() { request.setValue(v, forHTTPHeaderField: k) }
                }
                StreamForwarder(connection: connection, contentType: route.contentType,
                                fixedHead: nil, transform: nil, patches: route.patches).start(request)
            } catch {
                var head = ProxyResponse.head(status: 502, contentLength: 0)
                if let mega = error as? MegaError, mega.code == -17 {
                    // Transfer quota exceeded: report it like MEGA's own HTTP 509.
                    head = head.replacingOccurrences(of: "\r\n\r\n", with: "\r\nX-Upstream-Status: 509\r\n\r\n")
                }
                self.send(connection, head)
            }
        }
    }

    private func handleRemux(token: String, file: String, method: String, range: String?, on connection: NWConnection) {
        let remux = lock.withLock { remuxes.first { $0.token == token }?.session }
        let label = "\(method) \(file)" + (range.map { " (\($0))" } ?? "")
        guard let remux else {
            logRemux(token, label + " → 404 (stream closed)")
            return send(connection, ProxyResponse.head(status: 404, contentLength: 0))
        }
        Task {
            do {
                let (body, type) = try await remux.response(for: file)
                // Answer byte-range requests with just the part asked for.
                var status = "200 OK"
                var slice = body
                var extra = ""
                if let range, let bounds = Self.parseRange(range, total: body.count) {
                    status = "206 Partial Content"
                    slice = body.subdata(in: bounds.0 ..< bounds.1 + 1)
                    extra = "Content-Range: bytes \(bounds.0)-\(bounds.1)/\(body.count)\r\n"
                }
                var head = "HTTP/1.1 \(status)\r\nContent-Length: \(slice.count)\r\nContent-Type: \(type)\r\n" + extra
                // Chromecasts fetch playlists and segments from a web page, which needs CORS.
                head += "Accept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                self.logRemux(token, label + " → \(status.prefix(3)) \(slice.count) bytes")
                var payload = Data(head.utf8)
                if method != "HEAD" { payload.append(slice) }
                connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } catch {
                self.logRemux(token, label + " → 502 \(error.localizedDescription)")
                self.send(connection, ProxyResponse.head(status: 502, contentLength: 0))
            }
        }
    }

    /// "bytes=100-199" / "bytes=100-" / "bytes=-50" → inclusive offsets within `total`.
    static func parseRange(_ header: String, total: Int) -> (Int, Int)? {
        guard header.hasPrefix("bytes="), total > 0 else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty, let suffix = Int(parts[1]), suffix > 0 {
            return (max(0, total - suffix), total - 1)
        }
        guard let start = Int(parts[0]), start < total else { return nil }
        let end = Int(parts[1]).map { min($0, total - 1) } ?? total - 1
        return end >= start ? (start, end) : nil
    }

    private func handleOAuth(name: String, target: String, on connection: NWConnection) {
        lock.lock()
        let handler = callbacks.removeValue(forKey: name)
        lock.unlock()
        if let handler, let url = URL(string: "http://127.0.0.1\(target)") { handler(url) }
        let body = Data("<html><body style='font-family:-apple-system;text-align:center;padding-top:40px'>Signed in. You can return to Cinestash.</body></html>".utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func send(_ connection: NWConnection, _ head: String) {
        connection.send(content: Data(head.utf8), isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

/// Thread-safe "only the first caller wins" flag for resuming a continuation once.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    var isClaimed: Bool { lock.withLock { claimed } }

    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Pipes one upstream URLSession response into one local connection, with backpressure.
private final class StreamForwarder: NSObject, URLSessionDataDelegate {
    private let connection: NWConnection
    private let contentType: String?
    private let fixedHead: String?
    private let transform: StreamTransform?
    private let patches: [MP4SampleEntryFix.Patch]
    /// File offset of the next byte sent to the player.
    private var position: Int64 = 0
    private var session: URLSession?
    private var task: URLSessionDataTask?

    init(connection: NWConnection, contentType: String?, fixedHead: String?, transform: StreamTransform?,
         patches: [MP4SampleEntryFix.Patch] = []) {
        self.connection = connection
        self.contentType = contentType
        self.fixedHead = fixedHead
        self.transform = transform
        self.patches = patches
    }

    /// Start of "Content-Range: bytes 100-199/1000", or 0 for a whole-file response.
    private static func rangeStart(_ value: String?) -> Int64 {
        guard let value, let bytes = value.range(of: "bytes ") else { return 0 }
        return Int64(value[bytes.upperBound...].prefix { $0.isNumber }) ?? 0
    }

    func start(_ request: URLRequest) {
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // The session retains this delegate until it's invalidated in didCompleteWithError.
        let session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        self.session = session
        let task = session.dataTask(with: request)
        self.task = task
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.task?.cancel()
            default: break
            }
        }
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        let head: String
        if let fixedHead {
            guard (200..<300).contains(http.statusCode) else {
                // Upstream refused (expired link, quota exceeded…): tell the player.
                // Pass the cloud's status on so downloads can explain the failure.
                let refusal = ProxyResponse.head(status: 502, contentLength: 0)
                    .replacingOccurrences(of: "\r\n\r\n", with: "\r\nX-Upstream-Status: \(http.statusCode)\r\n\r\n")
                connection.send(content: Data(refusal.utf8), isComplete: true,
                                completion: .contentProcessed { [connection] _ in connection.cancel() })
                completionHandler(.cancel)
                return
            }
            head = fixedHead
            let line = fixedHead.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-range:") }
            position = Self.rangeStart(line)
        } else {
            var h = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))\r\n"
            for name in ["Content-Length", "Content-Range", "Last-Modified", "ETag"] {
                if let value = http.value(forHTTPHeaderField: name) { h += "\(name): \(value)\r\n" }
            }
            let upstreamType = http.value(forHTTPHeaderField: "Content-Type")
            var type = upstreamType ?? "application/octet-stream"
            if let contentType, upstreamType == nil || type.contains("octet-stream") || type.contains("binary") {
                type = contentType
            }
            position = http.statusCode == 206 ? Self.rangeStart(http.value(forHTTPHeaderField: "Content-Range")) : 0
            h += "Content-Type: \(type)\r\nAccept-Ranges: bytes\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
            head = h
        }
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.task?.cancel() }
        })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var out = transform?.process(data) ?? data
        guard !out.isEmpty else { return }
        if !patches.isEmpty { out = MP4SampleEntryFix.apply(patches, to: out, at: position) }
        position += Int64(out.count)
        // Pause the download until the player has consumed this chunk.
        dataTask.suspend()
        connection.send(content: out, completion: .contentProcessed { error in
            if error != nil { dataTask.cancel() } else { dataTask.resume() }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let connection = self.connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
        session.finishTasksAndInvalidate()
        self.session = nil
    }
}

/// Streams one big byte range to the player by fetching it in parts over several
/// connections at once, then sending the parts in order.
private final class ParallelForwarder: @unchecked Sendable {
    static let minimumLength: Int64 = 8 << 20
    private static let firstPart: Int64 = 1 << 20
    private static let partSize: Int64 = 4 << 20
    private static let parallel = 4

    private struct UpstreamRefused: Error { let status: Int }

    private let connection: NWConnection
    private let head: String
    private let span: ClosedRange<Int64>
    private let planner: (String?) async throws -> ProxyPlan
    private let patches: [MP4SampleEntryFix.Patch]
    /// Shared, so connections to the cloud stay open from one range to the next. Downloads ask for a
    /// new range every 16 MB; reconnecting each time kept dropping the speed back to a slow start.
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        // Two downloads of six ranges each, plus playback, without waiting for one another.
        config.httpMaximumConnectionsPerHost = 64
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
    private let lock = NSLock()
    private var closed = false
    private var runner: Task<Void, Never>?

    init(connection: NWConnection, head: String, span: ClosedRange<Int64>,
         planner: @escaping (String?) async throws -> ProxyPlan, patches: [MP4SampleEntryFix.Patch]) {
        self.connection = connection
        self.head = head
        self.span = span
        self.planner = planner
        self.patches = patches
    }

    /// The bytes a response head promises: its Content-Range, or the whole Content-Length.
    static func span(of head: String) -> ClosedRange<Int64>? {
        let lines = head.components(separatedBy: "\r\n")
        func value(_ name: String) -> String? {
            lines.first { $0.lowercased().hasPrefix(name + ":") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
        }
        if lines.first?.contains(" 206 ") == true, let range = value("content-range"),
           let bytes = range.split(separator: " ").last?.split(separator: "/").first {
            let ends = bytes.split(separator: "-").compactMap { Int64($0) }
            guard ends.count == 2, ends[1] >= ends[0] else { return nil }
            return ends[0] ... ends[1]
        }
        if lines.first?.contains(" 200 ") == true, let length = value("content-length").flatMap({ Int64($0) }), length > 0 {
            return 0 ... length - 1
        }
        return nil
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        runner = Task { await self.run() }
    }

    private var isClosed: Bool { lock.withLock { closed } }

    private func close() {
        let task: Task<Void, Never>? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            return runner
        }
        task?.cancel()
    }

    private func run() async {
        var next = span.lowerBound
        var size = Self.firstPart
        var pending: [(start: Int64, task: Task<Data, Error>)] = []
        func launch() {
            let start = next, end = min(next + size - 1, span.upperBound)
            next = end + 1
            size = Self.partSize
            pending.append((start, Task { try await self.fetch(start ... end) }))
        }
        defer {
            for part in pending { part.task.cancel() }
        }
        while pending.count < Self.parallel && next <= span.upperBound { launch() }

        var sentHead = false
        while !pending.isEmpty, !isClosed {
            let part = pending.removeFirst()
            if next <= span.upperBound { launch() }
            let data: Data
            do {
                data = try await part.task.value
            } catch {
                if !sentHead {
                    // Nothing sent yet: tell the player the cloud refused (expired link, quota…).
                    var refusal = ProxyResponse.head(status: 502, contentLength: 0)
                    if let refused = error as? UpstreamRefused {
                        refusal = refusal.replacingOccurrences(of: "\r\n\r\n", with: "\r\nX-Upstream-Status: \(refused.status)\r\n\r\n")
                    } else if let mega = error as? MegaError, mega.code == -17 {
                        refusal = refusal.replacingOccurrences(of: "\r\n\r\n", with: "\r\nX-Upstream-Status: 509\r\n\r\n")
                    }
                    _ = await send(Data(refusal.utf8))
                }
                connection.cancel()
                return
            }
            if !sentHead {
                guard await send(Data(head.utf8)) else { connection.cancel(); return }
                sentHead = true
            }
            let out = patches.isEmpty ? data : MP4SampleEntryFix.apply(patches, to: data, at: part.start)
            guard await send(out) else { connection.cancel(); return }
        }
        guard !isClosed else { return }
        let connection = self.connection
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func fetch(_ range: ClosedRange<Int64>) async throws -> Data {
        var attempt = 0
        var replacedLink = false
        while true {
            try Task.checkCancellation()
            do {
                let plan = try await planner("bytes=\(range.lowerBound)-\(range.upperBound)")
                if let reader = plan.reader {
                    let data = try await reader(range)
                    guard Int64(data.count) == range.upperBound - range.lowerBound + 1 else { throw UpstreamRefused(status: 0) }
                    return data
                }
                guard let request = plan.request else { throw UpstreamRefused(status: 0) }
                let (data, response) = try await Self.session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    // A saved link can stop working early. Get a new one, once. 509 is a used-up allowance.
                    if let refused = plan.refused, !replacedLink, status != 509 {
                        replacedLink = true
                        await refused()
                        continue
                    }
                    throw UpstreamRefused(status: status)
                }
                let out = plan.transform?.process(data) ?? data
                guard Int64(out.count) == range.upperBound - range.lowerBound + 1 else {
                    throw UpstreamRefused(status: status)
                }
                return out
            } catch {
                attempt += 1
                // Quota and permission refusals won't go away by asking again.
                if let refused = error as? UpstreamRefused, [401, 403, 404, 509].contains(refused.status) { throw error }
                if error is CancellationError || attempt >= 3 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000)
            }
        }
    }

    private func send(_ data: Data) async -> Bool {
        guard !isClosed else { return false }
        return await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { error in
                continuation.resume(returning: error == nil)
            })
        }
    }
}
