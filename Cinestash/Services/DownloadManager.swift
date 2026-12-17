import Foundation
import SwiftData
import UIKit

/// Saves videos to the device for offline viewing.
///
/// Files are fetched through the local stream proxy, so every source works the same
/// way (including MEGA, which needs decrypting). Downloads continue for a while after
/// leaving the app and pick up again the next time it opens.
@MainActor
final class DownloadManager: ObservableObject {
    /// Progress (0…1) of running downloads, by library key.
    @Published private(set) var progress: [String: Double] = [:]
    /// Bytes and speed of running downloads, by library key.
    @Published private(set) var transfers: [String: Transfer] = [:]
    @Published private(set) var revision = 0

    private let registry: SourceRegistry
    private let context: ModelContext
    private var jobs: [String: Task<Void, Never>] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: config)
    }()

    nonisolated static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var url = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    init(registry: SourceRegistry, context: ModelContext) {
        self.registry = registry
        self.context = context
    }

    // MARK: Queries

    private func record(_ key: String) -> DownloadRecord? {
        try? context.fetch(FetchDescriptor<DownloadRecord>(predicate: #Predicate<DownloadRecord> { $0.key == key })).first
    }

    /// The saved file for a library key, if it's fully downloaded.
    func localURL(for key: String) -> URL? {
        guard let record = record(key), record.state == .done, let name = record.localName else { return nil }
        let url = Self.folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func state(of key: String) -> DownloadState? { record(key)?.state }

    func errorMessage(of key: String) -> String? { record(key)?.errorMessage }

    var usedBytes: Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    var freeBytes: Int64 {
        let values = try? Self.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    // MARK: Actions

    func download(_ items: [LibraryItem]) {
        for item in items {
            if let existing = record(item.key) {
                guard existing.state == .failed else { continue }
                existing.state = .queued
                existing.errorMessage = nil
            } else {
                context.insert(DownloadRecord(item: item))
            }
        }
        try? context.save()
        revision += 1
        startQueued()
    }

    func cancel(_ key: String) {
        jobs[key]?.cancel()
        jobs[key] = nil
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(Self.partialName(for: key)))
        progress[key] = nil
        transfers[key] = nil
        if let record = record(key) { context.delete(record) }
        try? context.save()
        revision += 1
        startQueued()
    }

    func delete(_ key: String) {
        if jobs[key] != nil { cancel(key); return }
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(Self.partialName(for: key)))
        if let record = record(key) {
            if let name = record.localName { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name)) }
            context.delete(record)
            try? context.save()
        }
        revision += 1
    }

    func deleteAll() {
        for job in jobs.values { job.cancel() }
        jobs.removeAll()
        progress.removeAll()
        transfers.removeAll()
        try? context.delete(model: DownloadRecord.self)
        try? context.save()
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        for file in files { try? FileManager.default.removeItem(at: file) }
        revision += 1
    }

    /// Restarts downloads that were interrupted (app closed, network lost).
    func resumeInterrupted() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        for record in records where record.state == .downloading { record.state = .queued }
        try? context.save()
        startQueued()
    }

    /// Runs up to two downloads at a time.
    private func startQueued() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        var running = jobs.count
        for record in records where record.state == .queued && running < 2 {
            running += 1
            record.state = .downloading
            start(record)
        }
        try? context.save()
    }

    private func start(_ record: DownloadRecord) {
        let key = record.key
        let file = RemoteItem(id: record.fileID, name: record.fileName, isFolder: false, size: record.expectedBytes, modified: nil)
        let sourceID = record.sourceID
        let expected = record.expectedBytes
        progress[key] = 0
        transfers[key] = nil
        beginBackgroundTime()
        jobs[key] = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try registry.source(id: sourceID)
                let request = try await source.playbackRequest(for: file)
                let url = request.needsProxy ? try await LocalStreamProxy.shared.localURL(for: request) : request.url
                let name = try await fetchInChunks(key: key, url: url, fileName: file.name, expected: expected)
                finish(key, localName: name)
            } catch is CancellationError {
                // Cancelled or deleted: cancel() already cleaned up.
            } catch {
                if Task.isCancelled { return }
                fail(key, Self.describe(error))
            }
        }
    }

    /// Downloads `url` in 8 MB ranges into a partial file, resuming where an earlier
    /// attempt stopped. Small requests work with every source (MEGA refuses or throttles
    /// whole-file requests) and a dropped connection only costs one piece.
    private func fetchInChunks(key: String, url: URL, fileName: String, expected: Int64) async throws -> String {
        let ext = VideoFormats.ext(fileName).isEmpty ? "mkv" : VideoFormats.ext(fileName)
        let partial = Self.folder.appendingPathComponent(Self.partialName(for: key))
        if !FileManager.default.fileExists(atPath: partial.path) {
            FileManager.default.createFile(atPath: partial.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        var written = Int64(try handle.seekToEnd())
        var total = expected
        let chunk: Int64 = 8 * 1024 * 1024
        report(key, written: written, total: total)

        while total == 0 || written < total {
            try Task.checkCancellation()
            let end = total > 0 ? min(written + chunk, total) - 1 : written + chunk - 1
            var request = URLRequest(url: url)
            request.setValue("bytes=\(written)-\(end)", forHTTPHeaderField: "Range")
            request.timeoutInterval = 60

            var attempt = 0
            while true {
                do {
                    let (temp, response) = try await session.download(for: request)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(nil, nil) }
                    if http.statusCode == 416, total == 0 { total = written; break }   // past the end
                    guard http.statusCode == 206 || (http.statusCode == 200 && written == 0) else {
                        throw DownloadError.badResponse(http.statusCode, http.value(forHTTPHeaderField: "X-Upstream-Status"))
                    }
                    if total == 0, let range = http.value(forHTTPHeaderField: "Content-Range"),
                       let size = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                        total = size
                    }
                    let data = try Data(contentsOf: temp, options: .alwaysMapped)
                    if data.isEmpty { total = written; break }
                    try handle.write(contentsOf: data)
                    written += Int64(data.count)
                    if http.statusCode == 200 { total = written }   // server sent the whole file
                    break
                } catch let error as DownloadError {
                    // Quota or permission problems won't fix themselves by retrying now.
                    if case .badResponse(let status, let upstream) = error,
                       let code = Int(upstream ?? "") ?? status, [401, 403, 404, 509].contains(code) {
                        throw error
                    }
                    attempt += 1
                    if attempt >= 4 { throw error }
                } catch {
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    attempt += 1
                    if attempt >= 4 { throw error }
                }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            }
            report(key, written: written, total: total)
        }

        try handle.close()
        let name = "\(UUID().uuidString).\(ext)"
        try FileManager.default.moveItem(at: partial, to: Self.folder.appendingPathComponent(name))
        return name
    }

    private func report(_ key: String, written: Int64, total: Int64) {
        guard total > 0 else { return }
        let now = Date()
        let last = transfers[key]
        var speed = last?.bytesPerSecond ?? 0
        if let last, now > last.updatedAt, written > last.written {
            let instant = Double(written - last.written) / now.timeIntervalSince(last.updatedAt)
            speed = speed > 0 ? speed * 0.6 + instant * 0.4 : instant   // smoothed
        }
        transfers[key] = Transfer(written: written, expected: total, bytesPerSecond: max(0, speed), updatedAt: now)
        progress[key] = min(1, Double(written) / Double(total))
    }

    nonisolated static func partialName(for key: String) -> String {
        let safe = key.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "partial-\(String(safe)).part"
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? DownloadError { return error.localizedDescription }
        if let mega = error as? MegaError { return mega.localizedDescription }
        return error.localizedDescription
    }

    private func fail(_ key: String, _ message: String) {
        jobs[key] = nil
        progress[key] = nil
        transfers[key] = nil
        if let record = record(key) {
            record.state = .failed
            record.errorMessage = message
        }
        try? context.save()
        revision += 1
        endBackgroundTimeIfIdle()
        startQueued()
    }

    private func finish(_ key: String, localName: String) {
        jobs[key] = nil
        progress[key] = nil
        transfers[key] = nil
        if let record = record(key) {
            record.state = .done
            record.localName = localName
            let size = (try? Self.folder.appendingPathComponent(localName).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            record.bytes = Int64(size)
        }
        try? context.save()
        revision += 1
        endBackgroundTimeIfIdle()
        startQueued()
    }

    // Ask iOS for extra time so downloads keep going briefly after leaving the app.
    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTime() }
        }
    }

    private func endBackgroundTimeIfIdle() {
        if jobs.isEmpty { endBackgroundTime() }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

enum DownloadError: LocalizedError {
    /// HTTP status from the proxy, and the cloud's own status when the proxy passed it on.
    case badResponse(Int?, String?)

    var errorDescription: String? {
        let code: Int
        switch self {
        case .badResponse(let status, let upstream): code = Int(upstream ?? "") ?? status ?? 0
        }
        switch code {
        case 509: return "MEGA's transfer quota is used up. Free accounts can transfer a limited amount every few hours; try again later."
        case 401, 403: return "The cloud refused access to this file. Try signing in to the source again."
        case 404: return "This file is no longer in the cloud."
        case 0: return "The server sent an unexpected response."
        case let code: return "The cloud returned error \(code). Tap Retry to continue where it stopped."
        }
    }
}

/// A running download's progress.
struct Transfer: Equatable {
    var written: Int64
    var expected: Int64
    var bytesPerSecond: Double
    var updatedAt: Date

    var fraction: Double { expected > 0 ? min(1, Double(written) / Double(expected)) : 0 }
    var remainingBytes: Int64 { max(0, expected - written) }
    var secondsLeft: Double? { bytesPerSecond > 1024 ? Double(remainingBytes) / bytesPerSecond : nil }

    /// "1.2 GB left · about 4 min · 6.1 MB/s"
    var summary: String {
        var parts = ["\(ByteCountFormatter.string(fromByteCount: remainingBytes, countStyle: .file)) left"]
        if let seconds = secondsLeft {
            parts.append("about \(Transfer.duration(seconds))")
            parts.append("\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s")
        }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: Double) -> String {
        if seconds < 60 { return "\(max(1, Int(seconds))) sec" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min" }
        let h = Int(seconds) / 3600, m = (Int(seconds) % 3600) / 60
        return m > 0 ? "\(h) hr \(m) min" : "\(h) hr"
    }
}
