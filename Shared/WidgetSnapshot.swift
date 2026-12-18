import Foundation

/// What the Home Screen widget shows. Written by the app into the shared App Group.
struct WidgetSnapshot: Codable {
    struct Entry: Codable, Identifiable {
        let id: String          // library key
        let title: String
        let subtitle: String?
        let progress: Double    // 0…1, or 0 for "up next"
        let imageFile: String?  // file name inside the shared container
    }

    var entries: [Entry]
    var updated: Date
    /// Newest additions to the library (the Recently Added widget).
    var recent: [Entry]? = nil

    static let fileName = "widget.json"

    static func containerURL(group: String?) -> URL? {
        guard let group, !group.isEmpty else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    static func load(group: String?) -> WidgetSnapshot? {
        guard let dir = containerURL(group: group),
              let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// cinestash://play?key=… opens the app and plays the item.
    static func playURL(_ key: String) -> URL {
        var c = URLComponents()
        c.scheme = "cinestash"
        c.host = "play"
        c.queryItems = [URLQueryItem(name: "key", value: key)]
        return c.url!
    }
}
