import Foundation
import AVFoundation

/// Reads byte ranges over HTTP (the local stream proxy or a direct cloud URL).
struct HTTPByteSource: RemuxByteSource {
    let url: URL
    let size: Int64
    private let session: URLSession

    private init(url: URL, size: Int64, session: URLSession) {
        self.url = url
        self.size = size
        self.session = session
    }

    static func open(_ url: URL) async throws -> HTTPByteSource {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.httpMaximumConnectionsPerHost = 16
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        // A dropped connection on the very first request is often just a stale one: try twice more, like reads do.
        var attempt = 0
        let response: URLResponse
        while true {
            do { (_, response) = try await session.data(for: request); break }
            catch {
                attempt += 1
                if Task.isCancelled || attempt >= 3 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            }
        }
        guard let http = response as? HTTPURLResponse else { throw RemuxError.badResponse(0) }
        guard http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
              let size = range.split(separator: "/").last.flatMap({ Int64($0) }), size > 0 else {
            throw http.statusCode == 206 || http.statusCode == 200
                ? RemuxError.unsupported("the server can't send parts of the file")
                : RemuxError.badResponse(http.statusCode)
        }
        return HTTPByteSource(url: url, size: size, session: session)
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        let length = range.upperBound - range.lowerBound
        guard length > 0 else { return Data() }
        // Big reads go out as several requests at once: cloud servers limit each connection.
        let partSize: Int64 = 4 << 20
        guard length > partSize else { return try await fetch(range) }
        var parts: [Range<Int64>] = []
        var start = range.lowerBound
        while start < range.upperBound {
            let end = min(start + partSize, range.upperBound)
            parts.append(start ..< end)
            start = end
        }
        return try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var results = [Data?](repeating: nil, count: parts.count)
            var next = 0
            var running = 0
            while next < parts.count && running < 6 {
                let index = next, part = parts[index]
                group.addTask { (index, try await fetch(part)) }
                next += 1; running += 1
            }
            while let (index, data) = try await group.next() {
                results[index] = data
                running -= 1
                if next < parts.count {
                    let i = next, part = parts[i]
                    group.addTask { (i, try await fetch(part)) }
                    next += 1; running += 1
                }
            }
            var out = Data(capacity: Int(length))
            for data in results { if let data { out.append(data) } }
            return out
        }
    }

    private func fetch(_ range: Range<Int64>) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        var attempt = 0
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw RemuxError.badResponse(0) }
                guard http.statusCode == 206 else { throw RemuxError.badResponse(http.statusCode) }
                guard Int64(data.count) == range.upperBound - range.lowerBound else { throw RemuxError.malformed("short read") }
                return data
            } catch {
                attempt += 1
                if Task.isCancelled || attempt >= 3 { throw error }
                try await Task.sleep(nanoseconds: UInt64(attempt) * 700_000_000)
            }
        }
    }
}

/// Reads byte ranges from a downloaded file.
struct FileByteSource: RemuxByteSource {
    let url: URL
    let size: Int64

    init(url: URL) throws {
        self.url = url
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    func read(_ range: Range<Int64>) async throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        return try handle.read(upToCount: Int(range.upperBound - range.lowerBound)) ?? Data()
    }
}

/// Everything decided when the file was opened. Immutable, so segments can be built in parallel.
struct RemuxPlan: @unchecked Sendable {
    struct Segment {
        let byteRange: Range<Int64>
        let startNs: Int64
        let duration: Double
    }

    let source: RemuxByteSource
    let timestampScale: UInt64
    let videoTrack: UInt64
    let audioTrack: UInt64
    let video: RemuxVideoConfig
    let audio: RemuxAudioConfig
    let segments: [Segment]
    let masterPlaylist: String
    let mediaPlaylist: String
    let initSegment: Data
    /// Why Apple's player is worth it for this file ("Dolby Vision", "Dolby Atmos", "HDR10"…).
    let features: [String]
    /// Audio tracks Apple's player can play, for the track picker.
    let audioChoices: [RemuxTrackChoice]
    /// Text subtitle tracks inside the file; their cues land in `cueStore` as segments are built.
    let subtitleTracks: [RemuxTrackChoice]
    let cueStore: SubtitleCueStore
}

struct RemuxTrackChoice: Identifiable, Hashable {
    let number: UInt64
    let title: String
    let codecID: String
    let defaultDurationNs: Int64
    var id: UInt64 { number }

    /// "English · Dolby Digital Plus 5.1" style label.
    static func label(_ t: MKVTrack) -> String {
        var parts: [String] = []
        let language = Locale.current.localizedString(forLanguageCode: t.language) ?? t.language
        if !t.name.isEmpty { parts.append(t.name) } else if t.language != "und" { parts.append(language) }
        if !t.name.isEmpty && t.language != "und" && !t.name.localizedCaseInsensitiveContains(language) { parts.append(language) }
        switch t.codecID {
        case "A_EAC3": parts.append("Dolby Digital Plus")
        case "A_AC3": parts.append("Dolby Digital")
        case let id where id.hasPrefix("A_AAC"): parts.append("AAC")
        case "A_TRUEHD": parts.append("Dolby TrueHD")
        case "A_DTS/LOSSLESS": parts.append("DTS-HD MA")
        case let id where id.hasPrefix("A_DTS"): parts.append("DTS")
        case "S_HDMV/PGS": parts.append("PGS")
        case "S_VOBSUB": parts.append("VobSub")
        case "S_DVBSUB": parts.append("DVB")
        case let id where id.hasPrefix("FF/") && t.kind == .audio:
            parts.append(SoftAudioDecoder.label(forFFmpeg: String(id.dropFirst(3))))
        default:
            if t.kind == .audio, let codec = SoftAudioDecoder.codec(for: t) { parts.append(codec.label) }
        }
        if t.kind == .audio {
            parts.append([1: "Mono", 2: "Stereo", 6: "5.1", 8: "7.1"][t.channels] ?? "\(t.channels) ch")
        }
        return parts.isEmpty ? String(localized: "Track \(t.number)") : parts.joined(separator: " · ")
    }
}

/// Remembers each file's track list and index so it opens instantly next time.
extension RemuxPlan {
    /// The main playlist's stream line (codecs, range, size) and whether Apple says this
    /// device can play those codecs, for the note shown when Apple's player gives up.
    var playlistSummary: String {
        let line = masterPlaylist.split(separator: "\n").first { $0.hasPrefix("#EXT-X-STREAM-INF:") }
            .map { String($0.dropFirst("#EXT-X-STREAM-INF:".count)) } ?? "none"
        var summary = "Playlist: \(line)"
        if let start = line.range(of: "CODECS=\""),
           let end = line[start.upperBound...].firstIndex(of: "\"") {
            let codecs = String(line[start.upperBound ..< end])
            let playable = AVURLAsset.isPlayableExtendedMIMEType("video/mp4; codecs=\"\(codecs)\"")
            summary += " · Apple says these codecs \(playable ? "are" : "are NOT") playable here"
        }
        return summary
    }
}

enum RemuxCache {
    struct Entry: Codable {
        var header: MKVHeader
        var firstAudio: [String: Data]
        /// Dolby Vision profile found in the video itself (0: none), for files whose
        /// header doesn't declare it.
        var rpuProfile: Int?
        /// Entries from older builds (without track compression details or chapters) are read again.
        var version: Int?
    }

    private static let currentVersion = 4

    private static var folder: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Remux", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ key: String, size: Int64) -> URL {
        let safe = "\(key)-\(size)".map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return folder.appendingPathComponent(String(String(safe).suffix(120)) + ".json")
    }

    static func load(_ key: String, size: Int64) -> Entry? {
        guard let data = try? Data(contentsOf: file(key, size: size)) else { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == currentVersion else { return nil }
        return entry
    }

    static func save(_ entry: Entry, key: String, size: Int64) {
        var entry = entry
        entry.version = currentVersion
        if let data = try? JSONEncoder().encode(entry) { try? data.write(to: file(key, size: size), options: .atomic) }
    }
}

/// Repackages an MKV into HLS (fragmented MP4) on the fly, without re-encoding, so
/// Apple's player can show Dolby Vision / HDR and pass Dolby Atmos through.
actor HLSRemuxSession {
    nonisolated let plan: RemuxPlan
    private var cache: [Int: Task<Data, Error>] = [:]

    private init(plan: RemuxPlan) { self.plan = plan }

    static let targetSegmentSeconds = 4.0

    // MARK: Opening

    /// - Parameters:
    ///   - cacheKey: identifies the file, so its index is read from disk next time.
    ///   - audioTrack: a track picked in the player; otherwise the default is chosen.
    static func prepare(source: RemuxByteSource, cacheKey: String? = nil, audioTrack preferredAudio: UInt64? = nil,
                        cueStore: SubtitleCueStore = SubtitleCueStore()) async throws -> HLSRemuxSession {
        let cached = cacheKey.flatMap { RemuxCache.load($0, size: source.size) }
        let header: MKVHeader
        if let cached { header = cached.header } else { header = try await MatroskaReader.readHeader(source) }
        var entry = cached ?? RemuxCache.Entry(header: header, firstAudio: [:])

        guard let videoTrack = header.tracks.first(where: { $0.kind == .video && $0.isEnabled }) else {
            throw RemuxError.unsupported("no video track")
        }
        // HEVC (hvcC record) or H.264 (avcC record): both go into fMP4 untouched.
        let isAVC = videoTrack.codecID == "V_MPEG4/ISO/AVC"
        guard (videoTrack.codecID == "V_MPEGH/ISO/HEVC" && videoTrack.codecPrivate.count >= 23)
                || (isAVC && videoTrack.codecPrivate.count >= 7) else {
            throw RemuxError.unsupported("video codec \(videoTrack.codecID)")
        }
        guard !videoTrack.hasContentEncoding else { throw RemuxError.unsupported("compressed video track") }

        let audioTrack = try pickAudio(header.tracks, preferred: preferredAudio)
        let segments = makeSegments(header)
        guard !segments.isEmpty else { throw RemuxError.unsupported("no segments") }

        // The first audio frame describes the Dolby stream (channels, Atmos…), and the
        // first video frames show whether there's Dolby Vision metadata in the video.
        var firstAudio: Data? = entry.firstAudio[String(audioTrack.number)]
        // H.264 never carries Dolby Vision metadata, so there's nothing to look for.
        var rpuProfile = isAVC ? 0 : entry.rpuProfile
        let nalLengthSize = Int(videoTrack.codecPrivate[isAVC ? 4 : 21] & 3) + 1
        for segment in segments.prefix(3) where firstAudio == nil || rpuProfile == nil {
            let probeRange = segment.byteRange.lowerBound ..< min(segment.byteRange.upperBound,
                                                                  segment.byteRange.lowerBound + (4 << 20))
            let data = try await source.read(probeRange)
            let frames = MatroskaReader.frames(in: data, scale: header.timestampScale,
                                               tracks: [audioTrack.number, videoTrack.number])
            if firstAudio == nil { firstAudio = frames.first { $0.track == audioTrack.number }?.data }
            if rpuProfile == nil {
                let video = frames.filter { $0.track == videoTrack.number }.prefix(8)
                if !video.isEmpty {
                    rpuProfile = video.lazy.compactMap { DolbyVisionRPU.profile(inSample: $0.data, lengthSize: nalLengthSize) }
                        .first ?? 0
                }
            }
        }
        guard let audio = RemuxAudioConfig.make(track: audioTrack, firstFrame: firstAudio) else {
            throw RemuxError.unsupported("audio \(audioTrack.codecID)")
        }
        if let cacheKey, let firstAudio,
           cached == nil || entry.firstAudio[String(audioTrack.number)] == nil || entry.rpuProfile != rpuProfile {
            entry.firstAudio[String(audioTrack.number)] = firstAudio
            entry.rpuProfile = rpuProfile
            RemuxCache.save(entry, key: cacheKey, size: source.size)
        }

        // Dolby Vision: profiles 5 and 8 play on Apple devices. Profile 7 (dual layer, from
        // UHD Blu-rays) is converted to 8.1, as is metadata in files whose header doesn't
        // mention it.
        let declared = Int(videoTrack.transfer)
        let transfer = (declared != 0 && declared != 2) || isAVC ? declared : (HEVCInfo.transfer(hvcC: videoTrack.codecPrivate) ?? declared)
        var dolbyVision = isAVC ? nil : videoTrack.dolbyVision
        var dvInfo = dolbyVision.flatMap { FragmentedMP4.dolbyVisionInfo($0.record) }
        var convertDV = false
        let fps = videoTrack.defaultDurationNs > 0 ? 1e9 / Double(videoTrack.defaultDurationNs) : 24
        let streamProfile = rpuProfile ?? 0
        if dvInfo == nil || dvInfo?.profile == 7, streamProfile == 7 || streamProfile == 8 {
            convertDV = streamProfile == 7
            let level = dvInfo?.level ?? DolbyVisionRPU.level(width: videoTrack.width, height: videoTrack.height, fps: fps)
            let compatibility = transfer == 18 ? 4 : 1
            dolbyVision = DolbyVisionConfig(boxType: "dvvC", record: DolbyVisionRPU.configRecord(
                profile: 8, level: level, compatibility: compatibility))
            dvInfo = (8, level, compatibility)
        } else if let info = dvInfo, info.profile != 5 && info.profile != 8 {
            dolbyVision = nil
            dvInfo = nil
        }
        let isProfile5 = dvInfo?.profile == 5
        let stripDV = !isAVC && videoTrack.dolbyVision != nil && dolbyVision == nil
        let (timescale, frameDuration) = videoTiming(defaultDurationNs: videoTrack.defaultDurationNs)
        var video = RemuxVideoConfig(sampleEntryType: isAVC ? "avc1" : (isProfile5 ? "dvh1" : "hvc1"),
                                     configBoxType: isAVC ? "avcC" : "hvcC", hvcC: videoTrack.codecPrivate,
                                     dolbyVision: dolbyVision, width: videoTrack.width, height: videoTrack.height,
                                     timescale: timescale, frameDuration: frameDuration,
                                     stripDolbyVisionNALs: stripDV)
        video.convertDolbyVisionToProfile81 = convertDV

        // HLS attributes.
        let videoCodec = isAVC ? FragmentedMP4.avcCodecString(videoTrack.codecPrivate)
                               : FragmentedMP4.hevcCodecString(videoTrack.codecPrivate)
        guard let hevcCodec = videoCodec else {
            throw RemuxError.malformed(isAVC ? "H.264 configuration" : "HEVC configuration")
        }
        var codecs = hevcCodec
        var supplemental: String?
        var range = "SDR"
        var features: [String] = []
        if let info = dvInfo {
            let level = String(format: "%02d", info.level)
            features.append(convertDV ? "Dolby Vision (converted from Blu-ray profile 7)" : "Dolby Vision")
            if info.profile == 5 {
                codecs = "dvh1.05.\(level)"
                range = "PQ"
            } else {
                switch info.compatibility {
                case 4: supplemental = "dvh1.08.\(level)/db4h"; range = "HLG"
                case 2: supplemental = "dvh1.08.\(level)/db2g"; range = "SDR"
                default: supplemental = "dvh1.08.\(level)/db1p"; range = "PQ"
                }
            }
        } else if transfer == 16 || (!isAVC && videoTrack.dolbyVision != nil) {
            range = "PQ"
            // Dual-layer Dolby Vision (profile 7, from Blu-rays) isn't playable on Apple
            // devices; its HDR10 base layer is.
            features.append(videoTrack.dolbyVision != nil ? "HDR10 (its Dolby Vision layer couldn't be read)" : "HDR10")
        } else if transfer == 18 {
            range = "HLG"
            features.append("HLG")
        }
        if audio.isAtmos { features.append("Dolby Atmos") }
        // Profile 5 uses its own colour space, which the dvh1 entry already says.
        if !isProfile5, range == "PQ" || range == "HLG" { video.colourTransfer = range == "PQ" ? 16 : 18 }

        let totalBytes = segments.reduce(Int64(0)) { $0 + ($1.byteRange.upperBound - $1.byteRange.lowerBound) }
        let totalSeconds = max(1, segments.reduce(0) { $0 + $1.duration })
        let peak = segments.map { Double($0.byteRange.upperBound - $0.byteRange.lowerBound) * 8 / max(0.5, $0.duration) }.max() ?? 0
        let average = Double(totalBytes) * 8 / totalSeconds

        var master = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        master += "#EXT-X-STREAM-INF:BANDWIDTH=\(Int(peak)),AVERAGE-BANDWIDTH=\(Int(average))"
        master += ",CODECS=\"\(codecs),\(audio.codecString)\""
        if let supplemental { master += ",SUPPLEMENTAL-CODECS=\"\(supplemental)\"" }
        if videoTrack.width > 0 && videoTrack.height > 0 { master += ",RESOLUTION=\(videoTrack.width)x\(videoTrack.height)" }
        master += ",VIDEO-RANGE=\(range)\nmedia.m3u8\n"

        let target = Int((segments.map(\.duration).max() ?? targetSegmentSeconds).rounded(.up))
        var media = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:0\n"
        media += "#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n"
        for (index, segment) in segments.enumerated() {
            media += "#EXTINF:\(String(format: "%.5f", segment.duration)),\nseg\(index).m4s\n"
        }
        media += "#EXT-X-ENDLIST\n"

        let plan = RemuxPlan(source: source, timestampScale: header.timestampScale, videoTrack: videoTrack.number,
                             audioTrack: audioTrack.number, video: video, audio: audio, segments: segments,
                             masterPlaylist: master, mediaPlaylist: media,
                             initSegment: FragmentedMP4.initSegment(video: video, audio: audio), features: features,
                             audioChoices: header.tracks.filter { $0.kind == .audio && $0.isEnabled && audioRank($0) != nil }
                                .map { RemuxTrackChoice(number: $0.number, title: RemuxTrackChoice.label($0), codecID: $0.codecID,
                                                        defaultDurationNs: Int64($0.defaultDurationNs)) },
                             subtitleTracks: header.tracks.filter {
                                 $0.kind == .subtitle && SubtitleParser.textCodecs.contains($0.codecID) && !$0.hasContentEncoding
                             }.map { RemuxTrackChoice(number: $0.number, title: RemuxTrackChoice.label($0), codecID: $0.codecID,
                                                      defaultDurationNs: Int64($0.defaultDurationNs)) },
                             cueStore: cueStore)
        return HLSRemuxSession(plan: plan)
    }

    /// The default audio track if Apple's player can play it; otherwise the best playable
    /// track in the same language (Dolby Digital Plus first, then Dolby Digital, then AAC).
    private static func audioRank(_ t: MKVTrack) -> Int? {
        guard !t.hasContentEncoding else { return nil }
        switch t.codecID {
        case "A_EAC3": return 0
        case "A_AC3": return 1
        case let id where id.hasPrefix("A_AAC"): return 2
        default: return nil
        }
    }

    private static func pickAudio(_ tracks: [MKVTrack], preferred chosen: UInt64?) throws -> MKVTrack {
        let audio = tracks.filter { $0.kind == .audio && $0.isEnabled }
        let rank = audioRank
        if let chosen, let track = audio.first(where: { $0.number == chosen }), rank(track) != nil { return track }
        let preferred = audio.first { $0.isDefault } ?? audio.first
        if let preferred, rank(preferred) != nil { return preferred }
        let playable = audio.filter { rank($0) != nil }
        let sameLanguage = playable.filter { $0.language == preferred?.language }
        if let best = (sameLanguage.isEmpty ? playable : sameLanguage).min(by: { rank($0)! < rank($1)! }) {
            return best
        }
        throw RemuxError.unsupported("audio format (\(preferred?.codecID ?? "none"))")
    }

    /// Joins cue points into segments of about four seconds.
    private static func makeSegments(_ header: MKVHeader) -> [RemuxPlan.Segment] {
        let cues = header.cues
        var segments: [RemuxPlan.Segment] = []
        var i = 0
        while i < cues.count {
            var j = i + 1
            while j < cues.count && Double(cues[j].timeNs - cues[i].timeNs) / 1e9 < targetSegmentSeconds { j += 1 }
            let endByte = j < cues.count ? cues[j].clusterPosition : header.clustersEnd
            let endNs = j < cues.count ? cues[j].timeNs : max(header.durationNs, cues[i].timeNs + 1_000_000_000)
            let duration = Double(endNs - cues[i].timeNs) / 1e9
            if endByte > cues[i].clusterPosition && duration > 0 {
                segments.append(.init(byteRange: cues[i].clusterPosition ..< endByte, startNs: cues[i].timeNs, duration: duration))
            }
            i = j
        }
        return segments
    }

    /// Picks a timescale in which every frame lasts a whole number of ticks.
    private static func videoTiming(defaultDurationNs: UInt64) -> (UInt32, Int64) {
        guard defaultDurationNs > 0 else { return (90000, 0) }
        let d = Double(defaultDurationNs)
        let rates: [(UInt32, Int64)] = [(24000, 1001), (24000, 1000), (25000, 1000), (30000, 1001), (30000, 1000),
                                        (50000, 1000), (60000, 1001), (60000, 1000)]
        for (timescale, ticks) in rates where abs(d - 1e9 * Double(ticks) / Double(timescale)) < 20_000 {
            return (timescale, ticks)
        }
        return (90000, Int64((d * 90000 / 1e9).rounded()))
    }

    // MARK: Serving

    func response(for name: String) async throws -> (Data, String) {
        switch name {
        case "master.m3u8": return (Data(plan.masterPlaylist.utf8), "application/vnd.apple.mpegurl")
        case "media.m3u8": return (Data(plan.mediaPlaylist.utf8), "application/vnd.apple.mpegurl")
        case "init.mp4": return (plan.initSegment, "video/mp4")
        default:
            guard name.hasPrefix("seg"), name.hasSuffix(".m4s"),
                  let index = Int(name.dropFirst(3).dropLast(4)), plan.segments.indices.contains(index) else {
                throw RemuxError.malformed("unknown segment")
            }
            let data = try await segment(index)
            // Fetch the next two while the player works through this one, so big 4K
            // remuxes (80+ Mbit/s) don't run dry.
            for ahead in 1 ... 2 where index + ahead < plan.segments.count { _ = task(for: index + ahead) }
            return (data, "video/mp4")
        }
    }

    private func segment(_ index: Int) async throws -> Data {
        do {
            return try await task(for: index).value
        } catch {
            cache[index] = nil   // let a retry start over
            throw error
        }
    }

    private func task(for index: Int) -> Task<Data, Error> {
        if let existing = cache[index] { return existing }
        let plan = self.plan
        let task = Task.detached(priority: .userInitiated) { try await Self.build(index, plan: plan) }
        cache[index] = task
        // Keep memory in check: drop segments the player has moved past (or skipped
        // over when seeking). 4K segments can be 40 MB each.
        for key in cache.keys where key < index - 3 || key > index + 3 { cache[key] = nil }
        return task
    }

    private static func build(_ index: Int, plan: RemuxPlan) async throws -> Data {
        let segment = plan.segments[index]
        let data = try await plan.source.read(segment.byteRange)
        try Task.checkCancellation()
        var wanted: Set<UInt64> = [plan.videoTrack, plan.audioTrack]
        for t in plan.subtitleTracks { wanted.insert(t.number) }
        let frames = MatroskaReader.frames(in: data, scale: plan.timestampScale, tracks: wanted)
        for t in plan.subtitleTracks {
            let cues = frames.filter { $0.track == t.number }.compactMap {
                SubtitleParser.cue(fromMKV: $0, codecID: t.codecID, defaultDurationNs: t.defaultDurationNs)
            }
            plan.cueStore.add("mkv:\(t.number)", cues)
        }
        let videoFrames = frames.filter { $0.track == plan.videoTrack }
        let audioFrames = frames.filter { $0.track == plan.audioTrack }

        var runs: [FragmentedMP4.TrackRun] = []
        if !videoFrames.isEmpty { runs.append(videoRun(videoFrames, plan.video)) }
        if !audioFrames.isEmpty { runs.append(audioRun(audioFrames, plan.audio)) }
        guard !runs.isEmpty else { throw RemuxError.malformed("empty segment") }
        return FragmentedMP4.mediaSegment(sequence: UInt32(index + 1), runs: runs)
    }

    /// Frames arrive in decode order with presentation times. Decode times are the
    /// presentation times sorted, so frame order and timing stay continuous across segments.
    private static func videoRun(_ frames: [MKVFrame], _ v: RemuxVideoConfig) -> FragmentedMP4.TrackRun {
        let lengthSize = v.nalLengthSize
        let payloads: [Data]
        if v.convertDolbyVisionToProfile81 {
            payloads = frames.map { DolbyVisionRPU.convertSample($0.data, lengthSize: lengthSize) }
        } else if v.stripDolbyVisionNALs {
            payloads = frames.map { removeDolbyVisionNALs($0.data, lengthSize: lengthSize) }
        } else {
            payloads = frames.map(\.data)
        }
        let scale = Double(v.timescale) / 1e9
        let pts: [Int64] = frames.map { frame in
            let ticks = Double(max(0, frame.timeNs)) * scale
            if v.frameDuration > 0 {
                return Int64((ticks / Double(v.frameDuration)).rounded()) * v.frameDuration
            }
            return Int64(ticks.rounded())
        }
        let dts = pts.sorted()
        var diffs: [Int64] = []
        for i in 0 ..< max(0, dts.count - 1) { diffs.append(dts[i + 1] - dts[i]) }
        let median: Int64? = diffs.filter { $0 > 0 }.sorted().dropFirst(diffs.count / 2).first
        let fallback: Int64 = v.frameDuration > 0 ? v.frameDuration : (median ?? Int64(v.timescale) / 24)

        var samples: [RemuxSample] = []
        for i in frames.indices {
            let duration = i + 1 < dts.count ? max(1, dts[i + 1] - dts[i]) : fallback
            samples.append(RemuxSample(duration: UInt32(clamping: duration), size: UInt32(payloads[i].count),
                                       flags: frames[i].keyframe ? FragmentedMP4.syncSampleFlags : FragmentedMP4.nonSyncSampleFlags,
                                       compositionOffset: Int32(clamping: pts[i] - dts[i])))
        }
        return .init(trackID: FragmentedMP4.videoTrackID, baseDecodeTime: UInt64(max(0, dts.first ?? 0)),
                     samples: samples, data: payloads)
    }

    /// Copies a length-prefixed HEVC sample without NAL types 62 and 63 (Dolby Vision RPU
    /// and enhancement layer). Returns the sample unchanged if it can't be parsed.
    static func removeDolbyVisionNALs(_ data: Data, lengthSize: Int) -> Data {
        let bytes = [UInt8](data)
        var out = Data(capacity: bytes.count)
        var i = 0
        while i + lengthSize <= bytes.count {
            var length = 0
            for k in 0 ..< lengthSize { length = length << 8 | Int(bytes[i + k]) }
            let start = i + lengthSize
            guard length > 0, start + length <= bytes.count else { return data }
            let type = (bytes[start] >> 1) & 0x3F
            if type != 62 && type != 63 { out.append(contentsOf: bytes[i ..< start + length]) }
            i = start + length
        }
        return i == bytes.count && !out.isEmpty ? out : data
    }

    private static func audioRun(_ frames: [MKVFrame], _ a: RemuxAudioConfig) -> FragmentedMP4.TrackRun {
        let base = Double(max(0, frames[0].timeNs)) * Double(a.sampleRate) / 1e9
        let samples = frames.map { frame in
            RemuxSample(duration: UInt32(a.duration(of: frame.data)), size: UInt32(frame.data.count),
                        flags: FragmentedMP4.syncSampleFlags, compositionOffset: 0)
        }
        return .init(trackID: FragmentedMP4.audioTrackID, baseDecodeTime: UInt64(base.rounded()),
                     samples: samples, data: frames.map(\.data))
    }
}
