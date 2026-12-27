import Foundation
import CryptoKit
import SwiftData

/// A TV running Cinestash for LG TVs that this iPhone was linked to (by scanning its code with
/// "Link this iPhone" on). Messages to it are encrypted with the key the TV made for this iPhone,
/// so nobody else on the Wi-Fi can read or fake them.
struct LinkedTV: Codable, Identifiable, Equatable {
    var id: String          // the TV's id for this link
    var host: String        // "192.168.1.20:9311"
    var key: Data           // 32 bytes
    var name: String
    var linkedAt: Date
    var lastSeen: Date?

    /// Sends one message and returns the TV's answer.
    func send(_ message: [String: Any]) async throws -> [String: Any] {
        var body = message
        body["t"] = Int(Date().timeIntervalSince1970 * 1000)
        let json = try JSONSerialization.data(withJSONObject: body)
        let symmetric = SymmetricKey(data: key)
        guard let box = try AES.GCM.seal(json, using: symmetric).combined else { throw SourceError.badResponse }
        var request = URLRequest(url: URL(string: "http://\(host)/link/\(id)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["box": box.base64EncodedString()])
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw SourceError.notConfigured(String(localized: "Couldn't reach the TV. Check Cinestash is open on it and both are on the same Wi-Fi."))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200, let text = reply?["box"] as? String, let sealed = Data(base64Encoded: text),
              let opened = try? AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: symmetric),
              let answer = (try? JSONSerialization.jsonObject(with: opened)) as? [String: Any] else {
            if status == 404 || status == 400 {
                throw SourceError.notConfigured(String(localized: "The TV doesn't know this iPhone any more. Link it again: on the TV, Settings, Linked iPhones, Link an iPhone."))
            }
            throw SourceError.notConfigured(String(localized: "The TV answered \(status)."))
        }
        return answer
    }
}

@MainActor
final class LinkedTVs: ObservableObject {
    static let shared = LinkedTVs()
    private static let account = "linkedTVs"

    @Published private(set) var all: [LinkedTV]

    private init() {
        all = Keychain.get([LinkedTV].self, for: Self.account) ?? []
    }

    private func save() { Keychain.set(all, for: Self.account) }

    func add(_ tv: LinkedTV) {
        // One link per TV address: a new code from the same TV replaces the old link.
        all.removeAll { $0.host == tv.host || $0.id == tv.id }
        all.append(tv)
        save()
    }

    func remove(_ tv: LinkedTV) {
        all.removeAll { $0.id == tv.id }
        save()
    }

    func markSeen(_ tv: LinkedTV) {
        guard let i = all.firstIndex(where: { $0.id == tv.id }) else { return }
        all[i].lastSeen = Date()
        save()
    }

    // MARK: Watch progress

    private var syncing = false

    /// Swaps progress with every linked TV: each side keeps whichever change is newer.
    /// Only the main profile is shared (the TV shares its main profile too).
    func syncProgress(context: ModelContext) async {
        guard !all.isEmpty, !syncing, ProfileStore.isMain else { return }
        syncing = true
        defer { syncing = false }
        let items = (try? context.fetch(FetchDescriptor<LibraryItem>())) ?? []
        let byKey = Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        var mine: [String: [String: Any]] = [:]
        for record in progress {
            guard let item = byKey[record.key] else { continue }
            mine[item.syncID] = ["p": record.position, "d": record.duration, "w": record.isWatched,
                                 "u": Int(record.updatedAt.timeIntervalSince1970 * 1000)]
        }
        for tv in all {
            guard let answer = try? await tv.send(["type": "progress", "items": mine]) else { continue }
            markSeen(tv)
            if let theirs = answer["items"] as? [String: [String: Any]] { apply(theirs, items: items, context: context) }
        }
    }

    private func apply(_ remote: [String: [String: Any]], items: [LibraryItem], context: ModelContext) {
        guard !remote.isEmpty else { return }
        let progress = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let local = Dictionary(progress.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var changed = false
        for item in items {
            guard let entry = remote[item.syncID], let ms = (entry["u"] as? NSNumber)?.doubleValue else { continue }
            let updated = Date(timeIntervalSince1970: ms / 1000)
            let position = (entry["p"] as? NSNumber)?.doubleValue ?? 0
            let duration = (entry["d"] as? NSNumber)?.doubleValue ?? 0
            let watched = (entry["w"] as? NSNumber)?.boolValue ?? false
            if let record = local[item.key] {
                guard record.updatedAt < updated.addingTimeInterval(-1) else { continue }
                record.position = position
                if duration > 0 { record.duration = duration }
                record.watched = watched
                record.updatedAt = updated
            } else {
                let playable = item.playable()
                let record = PlaybackProgress(key: item.key, sourceID: item.sourceID, fileID: item.fileID,
                                              fileName: item.fileName, title: playable.title)
                record.subtitle = playable.subtitle
                record.artworkPath = playable.artworkPath
                record.position = position
                record.duration = duration
                record.watched = watched
                record.updatedAt = updated
                context.insert(record)
            }
            changed = true
        }
        if changed { try? context.save() }
    }
}
