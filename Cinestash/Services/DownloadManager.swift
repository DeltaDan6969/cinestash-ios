import Foundation
import SwiftData
import UIKit

/// Saves videos to the device for offline viewing.
///
/// Files are fetched through the local stream proxy, so every source works the same
/// way (including MEGA, which needs decrypting). Downloads carry on after leaving the app
/// (only briefly before iOS 26) and pick up again the next time it opens.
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
    /// Stopped jobs that may still be closing their part file, by library key.
    private var stopping: [String: Task<Void, Never>] = [:]
    /// Recent byte counts of running downloads, for a steady speed.
    private var speedSamples: [String: [(at: Date, bytes: Int64)]] = [:]
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        // Two downloads of six pieces each. iOS allows only a few connections per host by default, and
        // everything that goes through the local proxy counts as one host, so pieces waited for a turn.
        config.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: config)
    }()

    /// Finished downloads: Documents/Downloads, so they show in the Files app
    /// (On My iPhone › Cinestash › Downloads) with readable names, e.g. "Avengers Doomsday (2026).mkv".
    nonisolated static let folder: URL = {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var url = base.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    /// Part-downloaded files, kept out of sight (and where finished downloads were kept before).
    nonisolated static let partsFolder: URL = {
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
        let files = [Self.folder, Self.partsFolder].flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        }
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
                guard existing.state == .failed || existing.state == .paused else { continue }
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

    /// Stops a download but keeps what's been fetched, to carry on later.
    func pause(_ key: String) {
        guard let record = record(key), record.state == .downloading || record.state == .queued else { return }
        stopJob(key)
        progress[key] = nil
        transfers[key] = nil
        stopCounting(key)
        record.state = .paused
        try? context.save()
        revision += 1
        endBackgroundTimeIfIdle()
        startQueued()
        updateLiveActivity(force: true)
    }

    func resume(_ key: String) {
        guard let record = record(key), record.state == .paused || record.state == .failed else { return }
        record.state = .queued
        record.errorMessage = nil
        try? context.save()
        revision += 1
        startQueued()
    }

    var hasActiveDownloads: Bool { !jobs.isEmpty }

    func pauseAll() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        for record in records where record.state == .downloading || record.state == .queued { pause(record.key) }
    }

    func resumeAll() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        for record in records where record.state == .paused { record.state = .queued; record.errorMessage = nil }
        try? context.save()
        revision += 1
        startQueued()
    }

    /// Removes downloads of things that have been watched (when the setting is on).
    func removeWatched(keys: [String]) {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoDeleteWatched) else { return }
        for key in keys where state(of: key) == .done { delete(key) }
    }

    /// After playback ends: removes the download if it now counts as watched.
    func removeIfWatched(_ key: String) {
        let progress = try? context.fetch(FetchDescriptor<PlaybackProgress>(predicate: #Predicate<PlaybackProgress> { $0.key == key })).first
        if progress?.isWatched == true { removeWatched(keys: [key]) }
    }

    /// Run at launch: clears out downloads already watched.
    func removeAllWatched() {
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoDeleteWatched) else { return }
        let watched = ((try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []).filter(\.isWatched).map(\.key)
        removeWatched(keys: watched)
    }

    /// Stops a running job. A new job for the same video waits for this one to let go of the part file.
    private func stopJob(_ key: String) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        job.cancel()
        stopping[key] = job
    }

    func cancel(_ key: String) {
        stopJob(key)
        try? FileManager.default.removeItem(at: Self.partsFolder.appendingPathComponent(Self.partialName(for: key)))
        progress[key] = nil
        transfers[key] = nil
        stopCounting(key)
        if let record = record(key) { context.delete(record) }
        try? context.save()
        revision += 1
        startQueued()
    }

    func delete(_ key: String) {
        if jobs[key] != nil { cancel(key); return }
        try? FileManager.default.removeItem(at: Self.partsFolder.appendingPathComponent(Self.partialName(for: key)))
        if let record = record(key) {
            if let name = record.localName { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name)) }
            context.delete(record)
            try? context.save()
        }
        revision += 1
    }

    func deleteAll() {
        for key in Array(jobs.keys) { stopJob(key); stopCounting(key) }
        progress.removeAll()
        transfers.removeAll()
        // Only Cinestash's own files: anything else put in the folder through the Files app stays.
        let names = ((try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []).compactMap(\.localName)
        for name in names { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name)) }
        let parts = (try? FileManager.default.contentsOfDirectory(at: Self.partsFolder, includingPropertiesForKeys: nil)) ?? []
        for file in parts { try? FileManager.default.removeItem(at: file) }
        try? context.delete(model: DownloadRecord.self)
        try? context.save()
        revision += 1
        endBackgroundTimeIfIdle()
        updateLiveActivity(force: true)
    }

    /// Downloads deleted in the Files app: forget them, so they show as not downloaded.
    func forgetMissingFiles() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        var changed = false
        for record in records where record.state == .done {
            guard let name = record.localName,
                  FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(name).path)
                    // Still in the old hidden folder (moving it failed): keep it, to move next time.
                    || FileManager.default.fileExists(atPath: Self.partsFolder.appendingPathComponent(name).path) else {
                context.delete(record); changed = true; continue
            }
        }
        if changed { try? context.save(); revision += 1 }
    }

    /// Frees space taken by files no download uses any more (left by older versions, or by a crash).
    /// Only looks in the hidden folder, never in the one the Files app shows, and only at names Cinestash made.
    private func removeLeftovers() {
        // If the list of downloads can't be read, everything would look unused: leave it all alone.
        guard let records = try? context.fetch(FetchDescriptor<DownloadRecord>()),
              let files = try? FileManager.default.contentsOfDirectory(at: Self.partsFolder, includingPropertiesForKeys: nil) else { return }
        var inUse = Set(records.compactMap(\.localName))
        for record in records where record.state != .done { inUse.insert(Self.partialName(for: record.key)) }
        for file in files where !inUse.contains(file.lastPathComponent) {
            let name = file.lastPathComponent
            let isPart = name.hasPrefix("partial-") && name.hasSuffix(".part")
            let isOldDownload = UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil
            if isPart || isOldDownload { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Before downloads showed in the Files app they were kept hidden with made-up names.
    /// Moves them into the Files folder with readable names (once).
    func moveOldDownloadsToFiles() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        var changed = false
        for record in records where record.state == .done {
            guard let name = record.localName else { continue }
            let old = Self.partsFolder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: old.path),
                  !FileManager.default.fileExists(atPath: Self.folder.appendingPathComponent(name).path) else { continue }
            let ext = (name as NSString).pathExtension
            let readable = Self.readableName(title: record.title, subtitle: record.subtitle, ext: ext.isEmpty ? "mkv" : ext)
            if (try? FileManager.default.moveItem(at: old, to: Self.folder.appendingPathComponent(readable))) != nil {
                record.localName = readable
                changed = true
            }
        }
        if changed { try? context.save(); revision += 1 }
    }

    /// "Avengers Doomsday (2026).mkv", "The Bear - S2 E3 Sundae.mkv"; "… 2.mkv" if the name is taken.
    nonisolated static func readableName(title: String, subtitle: String?, ext: String) -> String {
        var base = title
        if let sub = subtitle?.trimmingCharacters(in: .whitespaces), !sub.isEmpty {
            base += sub.count == 4 && Int(sub) != nil ? " (\(sub))" : " - \(sub)"
        }
        let bad = CharacterSet(charactersIn: "/\\:?*\"<>|").union(.newlines).union(.controlCharacters)
        base = base.components(separatedBy: bad).joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ").trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".")))
        if base.isEmpty { base = "Video" }
        base = String(base.prefix(150))
        var name = "\(base).\(ext)"
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) {
            name = "\(base) \(n).\(ext)"; n += 1
        }
        return name
    }

    /// Restarts downloads that were interrupted (app closed, network lost).
    func resumeInterrupted() {
        moveOldDownloadsToFiles()
        forgetMissingFiles()
        removeLeftovers()
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>())) ?? []
        // Only ones that really stopped: a download still running here must not be started a second time.
        for record in records where record.state == .downloading && jobs[record.key] == nil { record.state = .queued }
        // Downloads that failed only because the same video was being fetched twice at once (an old bug):
        // the message named the part file. Start them again.
        for record in records where record.state == .failed && (record.errorMessage ?? "").contains("partial-") {
            record.state = .queued
            record.errorMessage = nil
        }
        try? context.save()
        startQueued()
    }

    /// Runs up to two downloads at a time.
    private func startQueued() {
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        var running = jobs.count
        for record in records where record.state == .queued && running < 2 {
            if jobs[record.key] != nil { record.state = .downloading; continue }   // already running
            if let problem = spaceProblem(for: record) {
                record.state = .failed
                record.errorMessage = problem
                revision += 1
                continue
            }
            running += 1
            record.state = .downloading
            start(record)
        }
        try? context.save()
        keepRunningInBackground()
        updateLiveActivity(force: true)
    }

    /// Why a download can't start for lack of room, if it can't.
    private func spaceProblem(for record: DownloadRecord) -> String? {
        let needed = max(0, record.expectedBytes - record.bytes)
        let limitGB = UserDefaults.standard.integer(forKey: SettingsKeys.downloadLimitGB)
        if limitGB > 0 {
            let limit = Int64(limitGB) * 1_000_000_000
            let inUse = usedBytes
            if inUse + needed > limit {
                return String(localized: "Downloads would go over your \(limitGB) GB limit. Delete some downloads or raise the limit in Settings.")
            }
        }
        let free = freeBytes
        if free > 0 && needed + 1_000_000_000 > free {
            return String(localized: "Not enough free space on this device (\(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) needed).")
        }
        return nil
    }

    private func start(_ record: DownloadRecord) {
        let key = record.key
        guard jobs[key] == nil else { return }
        let file = RemoteItem(id: record.fileID, name: record.fileName, isFolder: false, size: record.expectedBytes, modified: nil)
        let sourceID = record.sourceID
        let expected = record.expectedBytes
        progress[key] = 0
        transfers[key] = nil
        speedSamples[key] = nil
        beginBackgroundTime()
        let previous = stopping.removeValue(forKey: key)
        jobs[key] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            if previous != nil { transfers[key] = nil; speedSamples[key] = nil }   // its last report
            do {
                try Task.checkCancellation()
                let source = try registry.source(id: sourceID)
                let request = try await source.playbackRequest(for: file)
                let url = request.needsProxy ? try await LocalStreamProxy.shared.localURL(for: request) : request.url
                let name = try await fetchInChunks(key: key, url: url, fileName: file.name, expected: expected)
                if Task.isCancelled { try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent(name)); return }
                finish(key, localName: name)
            } catch is CancellationError {
                // Cancelled or deleted: cancel() already cleaned up.
            } catch {
                if Task.isCancelled { return }
                fail(key, Self.describe(error))
            }
        }
    }

    /// Downloads `url` as 16 MB ranges, six at a time, into a partial file. Several
    /// connections are much faster than one (MEGA in particular limits each connection),
    /// a dropped connection only costs one piece, and a stopped download resumes from
    /// the last piece that was fully written.
    private func fetchInChunks(key: String, url: URL, fileName: String, expected: Int64) async throws -> String {
        let ext = VideoFormats.ext(fileName).isEmpty ? "mkv" : VideoFormats.ext(fileName)
        let partial = Self.partsFolder.appendingPathComponent(Self.partialName(for: key))
        let title = record(key)?.title ?? (fileName as NSString).deletingPathExtension
        let subtitle = record(key)?.subtitle
        let session = self.session

        let probe = try await Self.probe(session: session, url: url)
        guard probe.supportsRanges, probe.size > 0 else {
            // The server can't send pieces: fetch the whole file in one go.
            let temp = try await Self.fetchPiece(session: session, url: url, range: nil)
            try? FileManager.default.removeItem(at: partial)
            let finalName = Self.readableName(title: title, subtitle: subtitle, ext: ext)
            try FileManager.default.moveItem(at: temp, to: Self.folder.appendingPathComponent(finalName))
            return finalName
        }
        let total = probe.size

        if !FileManager.default.fileExists(atPath: partial.path) {
            FileManager.default.createFile(atPath: partial.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: partial)
        defer { try? handle.close() }
        // Resume from the last point known to be complete (pieces finish out of order).
        let onDisk = Int64(try handle.seekToEnd())
        var done = min(onDisk, record(key)?.bytes ?? 0, total)
        try handle.truncate(atOffset: UInt64(done))
        // The saved count must never be ahead of the file, or a later resume would leave a gap in the video.
        if let record = record(key), record.bytes != done {
            record.bytes = done
            try? context.save()
        }
        // When paused or interrupted, remember exactly how far it got.
        defer {
            if let record = record(key), record.state != .done, done > record.bytes {
                record.bytes = done
                try? context.save()
            }
        }

        let pieceSize: Int64 = 16 * 1024 * 1024
        let parallel = 6
        var nextStart = done
        var finished: [Int64: Int64] = [:]     // start → length, waiting to join `done`
        var lastSaved = done
        report(key, written: done, total: total)

        // Pieces are 16 MB and tend to finish in bunches, so count bytes as they arrive instead:
        // otherwise progress jumps and the speed swings between very high and nothing.
        let meter = PieceMeter(completed: done)
        let ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                self?.report(key, written: min(total, meter.received), total: total)
            }
        }
        defer { ticker.cancel() }

        try await withThrowingTaskGroup(of: (Int64, Int64, URL).self) { group in
            var inFlight = 0
            while inFlight < parallel && nextStart < total {
                let start = nextStart, end = min(nextStart + pieceSize, total) - 1
                group.addTask { (start, end - start + 1, try await Self.fetchPiece(session: session, url: url, range: (start, end), meter: meter)) }
                nextStart = end + 1
                inFlight += 1
            }
            while let (start, length, temp) = try await group.next() {
                inFlight -= 1
                defer { try? FileManager.default.removeItem(at: temp) }
                try Task.checkCancellation()
                // Off the main thread, so writing doesn't hold up the app or the other pieces.
                try await Task.detached(priority: .utility) {
                    let data = try Data(contentsOf: temp, options: .alwaysMapped)
                    try handle.seek(toOffset: UInt64(start))
                    try handle.write(contentsOf: data)
                }.value
                finished[start] = length
                meter.finish(start, length: length)
                while let joined = finished.removeValue(forKey: done) { done += joined }
                if done - lastSaved >= 64 * 1024 * 1024, let record = record(key) {
                    record.bytes = done
                    try? context.save()
                    lastSaved = done
                }

                if nextStart < total {
                    let start = nextStart, end = min(nextStart + pieceSize, total) - 1
                    group.addTask { (start, end - start + 1, try await Self.fetchPiece(session: session, url: url, range: (start, end), meter: meter)) }
                    nextStart = end + 1
                    inFlight += 1
                }
            }
        }

        try handle.close()
        let finalName = Self.readableName(title: title, subtitle: subtitle, ext: ext)
        try FileManager.default.moveItem(at: partial, to: Self.folder.appendingPathComponent(finalName))
        return finalName
    }

    /// Asks for the first byte to learn the file's size and whether ranges work.
    nonisolated private static func probe(session: URLSession, url: URL) async throws -> (size: Int64, supportsRanges: Bool) {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 60
        var attempt = 0
        while true {
            do {
                let (_, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(nil, nil) }
                if http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
                   let size = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                    return (size, true)
                }
                if http.statusCode == 200 { return (http.expectedContentLength, false) }
                throw DownloadError.badResponse(http.statusCode, http.value(forHTTPHeaderField: "X-Upstream-Status"))
            } catch {
                attempt += 1
                try Self.rethrowIfFinal(error, attempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
            }
        }
    }

    /// Fetches one range (or the whole file) to a temporary file, retrying a few times.
    nonisolated private static func fetchPiece(session: URLSession, url: URL, range: (Int64, Int64)?,
                                               meter: PieceMeter? = nil) async throws -> URL {
        let watcher = range.flatMap { range in meter.map { PieceWatcher(meter: $0, start: range.0) } }
        var request = URLRequest(url: url)
        if let range { request.setValue("bytes=\(range.0)-\(range.1)", forHTTPHeaderField: "Range") }
        request.timeoutInterval = 60
        var attempt = 0
        while true {
            do {
                let (temp, response) = try await session.download(for: request, delegate: watcher)
                guard let http = response as? HTTPURLResponse else { throw DownloadError.badResponse(nil, nil) }
                let ok = range == nil ? (200..<300).contains(http.statusCode) : http.statusCode == 206
                guard ok else {
                    try? FileManager.default.removeItem(at: temp)
                    throw DownloadError.badResponse(http.statusCode, http.value(forHTTPHeaderField: "X-Upstream-Status"))
                }
                // Keep the file: move it somewhere we own before the next await.
                let kept = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: temp, to: kept)
                if let range {
                    let size = (try? kept.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    guard size == range.1 - range.0 + 1 else {
                        try? FileManager.default.removeItem(at: kept)
                        throw DownloadError.badResponse(nil, nil)   // cut short: retry
                    }
                }
                return kept
            } catch {
                attempt += 1
                try rethrowIfFinal(error, attempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(attempt) * 1_500_000_000)
            }
        }
    }

    /// Gives up on cancellation, on errors retrying can't fix, or after 5 attempts.
    nonisolated private static func rethrowIfFinal(_ error: Error, attempt: Int) throws {
        if error is CancellationError || Task.isCancelled { throw CancellationError() }
        if case DownloadError.badResponse(let status, let upstream)? = error as? DownloadError,
           let code = Int(upstream ?? "") ?? status, [401, 403, 404, 509].contains(code) {
            throw error
        }
        if attempt >= 5 { throw error }
    }

    private func report(_ key: String, written: Int64, total: Int64) {
        // Paused or cancelled while this was on its way: don't bring its progress back.
        guard total > 0, jobs[key] != nil else { return }
        let now = Date()
        let last = transfers[key]
        // A retried piece starts again from nothing: hold still rather than going backwards.
        let written = max(written, last?.written ?? 0)
        // Average over the last ten seconds.
        var samples = speedSamples[key] ?? []
        samples.append((now, written))
        samples.removeAll { now.timeIntervalSince($0.at) > 10 }
        speedSamples[key] = samples
        var speed = last?.bytesPerSecond ?? 0
        if let first = samples.first, now.timeIntervalSince(first.at) >= 2 {
            speed = Double(written - first.bytes) / now.timeIntervalSince(first.at)
        }
        transfers[key] = Transfer(written: written, expected: total, bytesPerSecond: max(0, speed), updatedAt: now)
        progress[key] = min(1, Double(written) / Double(total))
        if #available(iOS 26.0, *) { ContinuedDownloads.shared.report(key, written: written, expected: total) }
        updateLiveActivity()
    }

    // MARK: Live Activity

    private var lastActivityUpdate = Date.distantPast

    /// Shows the running download on the Lock Screen and in the Dynamic Island.
    private func updateLiveActivity(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastActivityUpdate) >= 5 else { return }
        lastActivityUpdate = Date()
        let records = (try? context.fetch(FetchDescriptor<DownloadRecord>(sortBy: [SortDescriptor(\.createdAt)]))) ?? []
        let running = records.filter { $0.state == .downloading }
        let waiting = records.filter { $0.state == .queued }.count
        guard let current = running.first(where: { transfers[$0.key] != nil }) ?? running.first else {
            // Paused or failed isn't finished: just take the card away.
            let stopped = records.contains { $0.state == .paused || $0.state == .failed }
            if #available(iOS 26.0, *) { ContinuedDownloads.shared.finish() }
            DownloadActivityController.shared.end(finished: !stopped)
            return
        }
        let transfer = transfers[current.key]
        let state = DownloadActivityState(
            title: current.title, subtitle: current.subtitle,
            fraction: transfer?.fraction ?? 0,
            detail: transfer?.summary ?? "Starting…",
            othersCount: running.count - 1 + waiting)
        if #available(iOS 26.0, *), ContinuedDownloads.shared.isActive {
            // iOS shows its own card for these: two would be confusing.
            for record in records where record.state == .queued {
                ContinuedDownloads.shared.report(record.key, written: record.bytes, expected: record.expectedBytes)
            }
            let more = state.othersCount > 0 ? " · \(state.othersCount) more" : ""
            ContinuedDownloads.shared.describe(title: String(localized: "Downloading \(state.title)"), detail: state.detail + more)
            DownloadActivityController.shared.end(finished: false)
            return
        }
        DownloadActivityController.shared.show(state)
    }

    nonisolated static func partialName(for key: String) -> String {
        let safe = key.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return "partial-\(String(safe)).part"
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? DownloadError { return error.localizedDescription }
        if let mega = error as? MegaError { return mega.localizedDescription }
        if error is CocoaError || (error as NSError).domain == NSCocoaErrorDomain || (error as NSError).domain == NSPOSIXErrorDomain {
            // A file problem on the phone (e.g. the part-downloaded file went missing): not the user's to read.
            return String(localized: "The download was interrupted. Tap Retry to try again.")
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost:
                return String(localized: "The connection dropped. Tap Retry to carry on where it stopped.")
            default: break
            }
        }
        return error.localizedDescription
    }

    private func fail(_ key: String, _ message: String) {
        jobs[key] = nil
        progress[key] = nil
        transfers[key] = nil
        stopCounting(key)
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
            if #available(iOS 26.0, *) {
                ContinuedDownloads.shared.report(key, written: record.bytes, expected: record.bytes)
            }
        }
        try? context.save()
        revision += 1
        endBackgroundTimeIfIdle()
        startQueued()
    }

    /// iOS 26 and later: keeps downloads going for as long as they need while other apps are in use.
    private func keepRunningInBackground() {
        guard #available(iOS 26.0, *), let key = jobs.keys.first else { return }
        ContinuedDownloads.shared.begin(title: "Downloading \(record(key)?.title ?? "video")") { [weak self] in
            self?.jobs.isEmpty == false
        }
    }

    private func stopCounting(_ key: String) {
        if #available(iOS 26.0, *) { ContinuedDownloads.shared.forget(key) }
    }

    // Ask iOS for extra time so downloads keep going briefly after leaving the app.
    private func beginBackgroundTime() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Downloads") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundTimeRanOut() }
        }
    }

    /// iOS is about to suspend the app: take the download out of the Dynamic Island first,
    /// or it stays there frozen on its last numbers.
    private func backgroundTimeRanOut() {
        Task {
            await DownloadActivityController.shared.suspend()
            endBackgroundTime()
        }
    }

    /// Back in the app: ask for background time again (the last lot may be used up) and show progress again.
    func appBecameActive() {
        guard !jobs.isEmpty else { return }
        beginBackgroundTime()
        keepRunningInBackground()
        updateLiveActivity(force: true)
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
        case 509: return String(localized: "MEGA's transfer quota is used up. Free accounts can transfer a limited amount every few hours; try again later.")
        case 401, 403: return String(localized: "The cloud refused access to this file. Try signing in to the source again.")
        case 404: return String(localized: "This file is no longer in the cloud.")
        case 0: return String(localized: "The server sent an unexpected response.")
        case let code: return String(localized: "The cloud returned error \(code). Tap Retry to continue where it stopped.")
        }
    }
}

/// Adds up what a download has received: finished pieces plus what the running ones have so far.
private final class PieceMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var completed: Int64
    private var tasks: [Int64: URLSessionTask] = [:]   // by the piece's start

    init(completed: Int64) { self.completed = completed }

    func set(_ task: URLSessionTask, for start: Int64) { lock.withLock { tasks[start] = task } }
    func finish(_ start: Int64, length: Int64) { lock.withLock { tasks[start] = nil; completed += length } }
    var received: Int64 { lock.withLock { tasks.values.reduce(completed) { $0 + $1.countOfBytesReceived } } }
}

/// Hands a piece's URLSession task to the meter (a retry replaces the one before).
private final class PieceWatcher: NSObject, URLSessionTaskDelegate {
    private let meter: PieceMeter
    private let start: Int64

    init(meter: PieceMeter, start: Int64) {
        self.meter = meter
        self.start = start
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) { meter.set(task, for: start) }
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
