import Foundation
import SwiftData
import UIKit

/// Saves videos to the device for offline viewing.
///
/// Files are fetched through the local stream proxy, so every source works the same
/// way (including MEGA, which needs decrypting). Downloads continue for a while after
/// leaving the app and pick up again the next time it opens.
@MainActor
final class DownloadManager: NSObject, ObservableObject {
    /// Progress (0…1) of running downloads, by library key.
    @Published private(set) var progress: [String: Double] = [:]
    /// Bytes and speed of running downloads, by library key.
    @Published private(set) var transfers: [String: Transfer] = [:]
    @Published private(set) var revision = 0

    private let registry: SourceRegistry
    private let context: ModelContext
    private var tasks: [String: URLSessionDownloadTask] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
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
        super.init()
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
        tasks[key]?.cancel()
        tasks[key] = nil
        progress[key] = nil
        transfers[key] = nil
        if let record = record(key) { context.delete(record) }
        try? context.save()
        revision += 1
        startQueued()
    }

    func delete(_ key: String) {
        if tasks[key] != nil { cancel(key); return }
        if let record = record(key) {
            if let name = record.localName { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name)) }
            context.delete(record)
            try? context.save()
        }
        revision += 1
    }

    func deleteAll() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        progress.removeAll()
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
        var running = tasks.count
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
        progress[key] = 0
        transfers[key] = nil
        beginBackgroundTime()
        Task {
            do {
                let source = try registry.source(id: sourceID)
                let request = try await source.playbackRequest(for: file)
                let url = request.needsProxy ? try await LocalStreamProxy.shared.localURL(for: request) : request.url
                let task = session.downloadTask(with: url)
                task.taskDescription = key
                tasks[key] = task
                task.resume()
            } catch {
                fail(key, error.localizedDescription)
            }
        }
    }

    private func fail(_ key: String, _ message: String) {
        tasks[key] = nil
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
        tasks[key] = nil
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
        if tasks.isEmpty { endBackgroundTime() }
    }

    private func endBackgroundTime() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        MainActor.assumeIsolated {
            let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (record(key)?.expectedBytes ?? 0)
            guard expected > 0 else { return }
            let fraction = min(1, Double(totalBytesWritten) / Double(expected))
            let now = Date()
            let last = transfers[key]
            // Publish about twice a second so the UI isn't redrawn for every chunk.
            guard last == nil || fraction == 1 || now.timeIntervalSince(last!.updatedAt) >= 0.5 else { return }
            var speed = last?.bytesPerSecond ?? 0
            if let last, now > last.updatedAt {
                let instant = Double(totalBytesWritten - last.written) / now.timeIntervalSince(last.updatedAt)
                speed = speed > 0 ? speed * 0.7 + instant * 0.3 : instant   // smoothed
            }
            transfers[key] = Transfer(written: totalBytesWritten, expected: expected,
                                      bytesPerSecond: max(0, speed), updatedAt: now)
            if abs(fraction - (progress[key] ?? 0)) >= 0.005 || fraction == 1 { progress[key] = fraction }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            MainActor.assumeIsolated { fail(key, "Server returned \(http.statusCode).") }
            return
        }
        // The temporary file is deleted when this method returns, so move it now.
        let ext = (downloadTask.originalRequest?.url?.pathExtension).flatMap { $0.isEmpty ? nil : $0 } ?? "mkv"
        let name = "\(UUID().uuidString).\(ext)"
        let target = Self.folder.appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: location, to: target)
            MainActor.assumeIsolated { finish(key, localName: name) }
        } catch {
            MainActor.assumeIsolated { fail(key, error.localizedDescription) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let key = task.taskDescription else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        MainActor.assumeIsolated { fail(key, error.localizedDescription) }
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
