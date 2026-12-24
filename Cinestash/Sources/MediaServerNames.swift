import Foundation

/// Media servers know what each file is, so their items are named from that rather than from the
/// file: Cinestash's library then recognises them whatever the file is called.
enum MediaServerNames {
    static func movie(_ title: String, year: Int?, ext: String) -> String {
        // Some titles come with their year already.
        let named = title.range(of: "\\((19|20)\\d{2}\\)$", options: .regularExpression) != nil
        return tidy(title) + (named ? "" : year.map { " (\($0))" } ?? "") + "." + ext
    }

    static func episode(show: String, season: Int, episode: Int, title: String?, ext: String) -> String {
        let code = String(format: "S%02dE%02d", season, episode)
        let name = title.map { " - " + tidy($0) } ?? ""
        return "\(tidy(show)) \(code)\(name).\(ext)"
    }

    private static func tidy(_ s: String) -> String { s.replacingOccurrences(of: "/", with: "-") }

    /// The file's own extension when it's a video's, otherwise a fitting one for the container.
    static func ext(path: String?, container: String?) -> String {
        // Windows servers send backslashes.
        let name = path?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        if VideoFormats.isVideo(name) { return VideoFormats.ext(name) }
        let first = container?.split(separator: ",").first.map { $0.lowercased() } ?? ""
        switch first {
        case "matroska", "": return "mkv"
        case "mpegts": return "ts"
        default: return VideoFormats.all.contains(first) ? first : "mkv"
        }
    }

    /// "http://nas:8096" from what the user typed; `port` is added to a bare host name or address.
    static func serverURL(_ raw: String, port: Int) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        let bare = !s.contains("://")
        if bare { s = "http://" + s }
        guard var c = URLComponents(string: s), ["http", "https"].contains(c.scheme?.lowercased() ?? ""),
              let host = c.host, !host.isEmpty else { return nil }
        if bare && c.port == nil { c.port = port }
        return c.url
    }
}

/// One ID per installation, which media servers list as a device.
enum DeviceIdentity {
    static let id: String = {
        let key = "mediaServerDeviceID"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: key)
        return made
    }()
}
