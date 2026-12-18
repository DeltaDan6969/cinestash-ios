import Foundation

/// One sample (frame) of an MP4/MOV track: where it is in the file and when it shows.
struct MP4Sample {
    let track: UInt64
    let offset: Int64
    let size: Int32
    /// Presentation time in nanoseconds, after the track's edit list.
    let ptsNs: Int64
    let keyframe: Bool
}

/// What Cinestash Player needs from one MP4 track.
struct MP4Track {
    var id: UInt64 = 0
    /// "vide", "soun", "sbtl", "text"…
    var handler = ""
    var name = ""
    var language = "und"
    var timescale: UInt32 = 0
    /// Sample entry type: "hvc1", "hev1", "dvh1", "avc1", "av01", "ec-3", "ac-3", "mp4a"…
    var entryType = ""
    /// The sample entry's child boxes ("hvcC", "dvvC", "colr", "esds"…) by type, payload only.
    var entryBoxes: [String: [UInt8]] = [:]
    var width = 0
    var height = 0
    var channels = 0
    var sampleRate: Double = 0
    /// Audio sample size in bits (from the sample entry).
    var bits = 0
    var defaultDurationNs: Int64 = 0
    /// Samples in decode order.
    var samples: [MP4Sample] = []
    /// Track IDs of QuickTime chapter tracks this track points at ("tref"/"chap").
    var chapterRefs: [UInt64] = []
}

/// Reads the sample tables of an MP4/MOV file (not fragmented ones), so its frames can be
/// fetched straight from the file.
enum MP4Reader {
    /// True when the file starts like an MP4/MOV ("ftyp", "moov", "free"… box at offset 0).
    static func looksLikeMP4(_ head: Data) -> Bool {
        guard head.count >= 8 else { return false }
        let type = String(decoding: head[head.startIndex + 4 ..< head.startIndex + 8], as: UTF8.self)
        return ["ftyp", "moov", "free", "wide", "mdat", "skip"].contains(type)
    }

    static func read(_ source: RemuxByteSource, cacheKey: String? = nil) async throws
        -> (durationNs: Int64, tracks: [MP4Track], chapters: [MKVChapter], chapterSamples: [MP4Sample]) {
        let moov: [UInt8]
        if let cacheKey, let cached = MoovCache.load(cacheKey, size: source.size) {
            moov = [UInt8](cached)
        } else {
            guard let (start, size) = try await findMoov(source) else { throw RemuxError.malformed("no movie header (moov)") }
            guard size <= 96 << 20 else { throw RemuxError.unsupported("movie header too big") }
            let data = try await source.read(start ..< start + size)
            // Big files have big headers (tens of MB for a long 4K film): keep them for next time.
            if let cacheKey, size >= 1 << 20 { MoovCache.save(data, key: cacheKey, size: source.size) }
            moov = [UInt8](data)
        }
        var movieTimescale: UInt32 = 1000
        var movieDuration: UInt64 = 0
        var tracks: [MP4Track] = []
        var textTracks: [MP4Track] = []
        var chapters: [MKVChapter] = []
        for box in boxes(moov, 8, moov.count) {
            switch box.type {
            case "mvhd":
                let v = moov[box.payload]
                if v == 1 {
                    movieTimescale = be32(moov, box.payload + 20)
                    movieDuration = be64(moov, box.payload + 24)
                } else {
                    movieTimescale = be32(moov, box.payload + 12)
                    movieDuration = UInt64(be32(moov, box.payload + 16))
                }
            case "trak":
                if let track = try parseTrack(moov, box.payload, box.end, movieTimescale: movieTimescale) {
                    if track.handler == "text" { textTracks.append(track) } else { tracks.append(track) }
                }
            case "udta":
                // Nero chapters ("chpl"), written by many tools alongside or instead of a chapter track.
                for u in boxes(moov, box.payload, box.end) where u.type == "chpl" { chapters = parseChpl(moov, u.payload, u.end) }
            case "mvex":
                // Fragmented files keep their samples in moof boxes, which aren't read here.
                if tracks.allSatisfy({ $0.samples.isEmpty }) { throw RemuxError.unsupported("fragmented MP4") }
            default: break
            }
        }
        guard tracks.contains(where: { !$0.samples.isEmpty }) else { throw RemuxError.unsupported("fragmented or empty MP4") }
        let durationNs = movieTimescale > 0 ? Int64(Double(movieDuration) * 1e9 / Double(movieTimescale)) : 0
        // A QuickTime chapter track: a text track the video or sound points at. Its samples (the
        // names) are read later, so they don't hold up the start.
        let referenced = Set(tracks.flatMap(\.chapterRefs))
        let chapterTrack = textTracks.first { referenced.contains($0.id) }
        let chapterSamples = chapters.isEmpty ? (chapterTrack?.samples ?? []) : []
        return (durationNs, tracks, MKVChapter.tidy(chapters), chapterSamples)
    }

    /// Nero "chpl": version, flags, (4 reserved bytes in version 1), count, then for each chapter
    /// a 64-bit start in 100 ns units and a length-prefixed UTF-8 name.
    private static func parseChpl(_ b: [UInt8], _ start: Int, _ end: Int) -> [MKVChapter] {
        guard start + 5 <= end else { return [] }
        var p = start + 4
        if b[start] != 0 { p += 4 }
        guard p < end else { return [] }
        let count = Int(b[p])
        p += 1
        var result: [MKVChapter] = []
        for _ in 0 ..< count {
            guard p + 9 <= end else { break }
            let time = Int64(bitPattern: be64(b, p))
            let length = Int(b[p + 8])
            p += 9
            guard p + length <= end else { break }
            let title = String(decoding: b[p ..< p + length], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            p += length
            result.append(MKVChapter(startNs: time * 100, title: title))
        }
        return result
    }

    /// The name in a QuickTime text sample: a 16-bit length, then UTF-8 (or UTF-16 with a byte-order mark).
    static func chapterTitle(_ data: Data) -> String {
        let b = [UInt8](data)
        guard b.count >= 2 else { return "" }
        let length = min(Int(be16(b, 0)), b.count - 2)
        let text = Array(b[2 ..< 2 + length])
        if text.count >= 2, (text[0] == 0xFE && text[1] == 0xFF) || (text[0] == 0xFF && text[1] == 0xFE) {
            let encoding: String.Encoding = text[0] == 0xFE ? .utf16BigEndian : .utf16LittleEndian
            return (String(data: Data(text[2...]), encoding: encoding) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(decoding: text, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Tracks

    private static func parseTrack(_ b: [UInt8], _ start: Int, _ end: Int, movieTimescale: UInt32) throws -> MP4Track? {
        var track = MP4Track()
        var mediaTime: Int64 = 0
        var emptyEdit: Int64 = 0      // movie timescale
        var stbl: (Int, Int)?
        for box in boxes(b, start, end) {
            switch box.type {
            case "tkhd":
                track.id = UInt64(be32(b, box.payload + (b[box.payload] == 1 ? 20 : 12)))
            case "tref":
                for r in boxes(b, box.payload, box.end) where r.type == "chap" {
                    var p = r.payload
                    while p + 4 <= r.end { track.chapterRefs.append(UInt64(be32(b, p))); p += 4 }
                }
            case "edts":
                for e in boxes(b, box.payload, box.end) where e.type == "elst" {
                    let v = b[e.payload]
                    let count = Int(be32(b, e.payload + 4))
                    var p = e.payload + 8
                    for _ in 0 ..< count {
                        let duration = v == 1 ? Int64(bitPattern: be64(b, p)) : Int64(be32(b, p))
                        let time = v == 1 ? Int64(bitPattern: be64(b, p + 8)) : Int64(Int32(bitPattern: be32(b, p + 4)))
                        p += v == 1 ? 20 : 12
                        if time == -1 { emptyEdit += duration } else { mediaTime = time; break }
                    }
                }
            case "mdia":
                for m in boxes(b, box.payload, box.end) {
                    switch m.type {
                    case "mdhd":
                        let v = b[m.payload]
                        track.timescale = be32(b, m.payload + (v == 1 ? 20 : 12))
                        let lang = Int(be16(b, m.payload + (v == 1 ? 32 : 20)))
                        let chars = [(lang >> 10) & 31, (lang >> 5) & 31, lang & 31].map { UInt8($0 + 0x60) }
                        if chars.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }) { track.language = String(decoding: chars, as: UTF8.self) }
                    case "hdlr":
                        track.handler = fourCC(b, m.payload + 8)
                        if m.payload + 24 < m.end {
                            track.name = String(decoding: b[(m.payload + 24) ..< m.end].prefix { $0 != 0 }, as: UTF8.self)
                        }
                    case "minf":
                        for i in boxes(b, m.payload, m.end) where i.type == "stbl" { stbl = (i.payload, i.end) }
                    default: break
                    }
                }
            default: break
            }
        }
        guard let stbl, track.timescale > 0, ["vide", "soun", "text"].contains(track.handler) else { return nil }
        // The edit list's start and any leading gap, in the track's timescale.
        let shift = Int64(Double(emptyEdit) * Double(track.timescale) / Double(max(1, movieTimescale))) - mediaTime
        try parseSampleTable(b, stbl.0, stbl.1, shift: shift, into: &track)
        return track
    }

    private static func parseSampleTable(_ b: [UInt8], _ start: Int, _ end: Int, shift: Int64, into track: inout MP4Track) throws {
        var stts: [(count: Int, delta: Int64)] = []
        var ctts: [(count: Int, offset: Int64)] = []
        var sync: Set<Int>?
        var sizes: [Int32] = []
        var stsc: [(first: Int, perChunk: Int)] = []
        var chunkOffsets: [Int64] = []
        for box in boxes(b, start, end) {
            let p = box.payload
            switch box.type {
            case "stsd":
                parseSampleEntry(b, p + 8, box.end, into: &track)
            case "stts":
                let n = Int(be32(b, p + 4))
                for i in 0 ..< n where p + 16 + 8 * i <= box.end {
                    stts.append((Int(be32(b, p + 8 + 8 * i)), Int64(be32(b, p + 12 + 8 * i))))
                }
            case "ctts":
                let n = Int(be32(b, p + 4))
                for i in 0 ..< n where p + 16 + 8 * i <= box.end {
                    ctts.append((Int(be32(b, p + 8 + 8 * i)), Int64(Int32(bitPattern: be32(b, p + 12 + 8 * i)))))
                }
            case "stss":
                let n = Int(be32(b, p + 4))
                var set = Set<Int>()
                set.reserveCapacity(n)
                for i in 0 ..< n where p + 12 + 4 * i <= box.end { set.insert(Int(be32(b, p + 8 + 4 * i)) - 1) }
                sync = set
            case "stsz":
                let fixed = be32(b, p + 4)
                let n = Int(be32(b, p + 8))
                if fixed != 0 {
                    sizes = Array(repeating: Int32(bitPattern: fixed), count: n)
                } else {
                    sizes.reserveCapacity(n)
                    for i in 0 ..< n where p + 16 + 4 * i <= box.end { sizes.append(Int32(bitPattern: be32(b, p + 12 + 4 * i))) }
                }
            case "stz2":
                throw RemuxError.unsupported("compact sample sizes (stz2)")
            case "stsc":
                let n = Int(be32(b, p + 4))
                for i in 0 ..< n where p + 20 + 12 * i <= box.end {
                    stsc.append((Int(be32(b, p + 8 + 12 * i)), Int(be32(b, p + 12 + 12 * i))))
                }
            case "stco":
                let n = Int(be32(b, p + 4))
                chunkOffsets.reserveCapacity(n)
                for i in 0 ..< n where p + 12 + 4 * i <= box.end { chunkOffsets.append(Int64(be32(b, p + 8 + 4 * i))) }
            case "co64":
                let n = Int(be32(b, p + 4))
                chunkOffsets.reserveCapacity(n)
                for i in 0 ..< n where p + 16 + 8 * i <= box.end { chunkOffsets.append(Int64(bitPattern: be64(b, p + 8 + 8 * i))) }
            default: break
            }
        }
        guard !sizes.isEmpty, !chunkOffsets.isEmpty, !stsc.isEmpty else { return }

        // File offset of every sample, from the chunk table.
        var offsets: [Int64] = []
        offsets.reserveCapacity(sizes.count)
        var sample = 0
        for (index, chunkOffset) in chunkOffsets.enumerated() where sample < sizes.count {
            let chunkNumber = index + 1
            let entry = stsc.last { $0.first <= chunkNumber } ?? stsc[0]
            var offset = chunkOffset
            for _ in 0 ..< entry.perChunk where sample < sizes.count {
                offsets.append(offset)
                offset += Int64(sizes[sample])
                sample += 1
            }
        }

        let scale = 1e9 / Double(track.timescale)
        var samples: [MP4Sample] = []
        samples.reserveCapacity(offsets.count)
        var dts: Int64 = 0
        var sttsIndex = 0, sttsLeft = stts.first?.count ?? 0
        var cttsIndex = 0, cttsLeft = ctts.first?.count ?? 0
        for i in 0 ..< offsets.count {
            var composition: Int64 = 0
            if !ctts.isEmpty, cttsIndex < ctts.count {
                composition = ctts[cttsIndex].offset
                cttsLeft -= 1
                if cttsLeft <= 0 { cttsIndex += 1; cttsLeft = cttsIndex < ctts.count ? ctts[cttsIndex].count : 0 }
            }
            let pts = Int64(Double(dts + composition + shift) * scale)
            samples.append(MP4Sample(track: track.id, offset: offsets[i], size: sizes[i], ptsNs: pts,
                                     keyframe: sync?.contains(i) ?? true))
            var delta: Int64 = 0
            if sttsIndex < stts.count {
                delta = stts[sttsIndex].delta
                sttsLeft -= 1
                if sttsLeft <= 0 { sttsIndex += 1; sttsLeft = sttsIndex < stts.count ? stts[sttsIndex].count : 0 }
            }
            dts += delta
        }
        track.samples = samples
        if let first = stts.first { track.defaultDurationNs = Int64(Double(first.delta) * scale) }
    }

    private static func parseSampleEntry(_ b: [UInt8], _ start: Int, _ end: Int, into track: inout MP4Track) {
        guard let entry = boxes(b, start, end).first else { return }
        track.entryType = entry.type
        let p = entry.payload
        let childrenStart: Int
        if track.handler == "vide" {
            guard p + 78 <= entry.end else { return }
            track.width = Int(be16(b, p + 24))
            track.height = Int(be16(b, p + 26))
            childrenStart = p + 78
        } else {
            guard p + 28 <= entry.end else { return }
            let version = be16(b, p + 8)
            track.channels = Int(be16(b, p + 16))
            track.bits = Int(be16(b, p + 18))
            track.sampleRate = Double(be32(b, p + 24) >> 16)
            childrenStart = p + (version == 1 ? 44 : version == 2 ? 64 : 28)
        }
        for child in boxes(b, childrenStart, entry.end) {
            track.entryBoxes[child.type] = Array(b[child.payload ..< child.end])
        }
    }

    // MARK: Helpers

    private struct Box {
        let type: String
        let payload: Int
        let end: Int
    }

    private static func boxes(_ b: [UInt8], _ start: Int, _ end: Int) -> [Box] {
        var result: [Box] = []
        var p = start
        while p + 8 <= end {
            var size = Int(be32(b, p))
            var header = 8
            if size == 1 {
                guard p + 16 <= end else { break }
                size = Int(clamping: be64(b, p + 8))
                header = 16
            } else if size == 0 {
                size = end - p
            }
            guard size >= header, p + size <= end else { break }
            result.append(Box(type: fourCC(b, p + 4), payload: p + header, end: p + size))
            p += size
        }
        return result
    }

    private static func findMoov(_ source: RemuxByteSource) async throws -> (Int64, Int64)? {
        var offset: Int64 = 0
        for _ in 0 ..< 64 {
            guard offset + 8 <= source.size else { return nil }
            let head = [UInt8](try await source.read(offset ..< min(offset + 16, source.size)))
            guard head.count >= 8 else { return nil }
            var size = Int64(be32(head, 0))
            if size == 1 {
                guard head.count >= 16 else { return nil }
                size = Int64(bitPattern: be64(head, 8))
            } else if size == 0 {
                size = source.size - offset
            }
            guard size >= 8 else { return nil }
            if fourCC(head, 4) == "moov" { return (offset, min(size, source.size - offset)) }
            offset += size
        }
        return nil
    }

    static func be16(_ b: [UInt8], _ i: Int) -> UInt16 {
        guard i + 2 <= b.count else { return 0 }
        return UInt16(b[i]) << 8 | UInt16(b[i + 1])
    }

    static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i + 4 <= b.count else { return 0 }
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    static func be64(_ b: [UInt8], _ i: Int) -> UInt64 {
        UInt64(be32(b, i)) << 32 | UInt64(be32(b, i + 4))
    }

    static func fourCC(_ b: [UInt8], _ i: Int) -> String {
        guard i + 4 <= b.count else { return "" }
        return String(decoding: b[i ..< i + 4], as: UTF8.self)
    }

    /// The esds's objectTypeIndication (0x40 AAC, 0x6B MP3, 0x20 MPEG-4 video, 0x60–0x65 MPEG-2 video…).
    static func objectType(esds: [UInt8]) -> UInt8? {
        // ES_Descriptor (tag 3) → DecoderConfigDescriptor (tag 4), whose first byte is the type.
        var p = 4
        func skipHeader() -> Bool {
            guard p < esds.count else { return false }
            p += 1
            for _ in 0 ..< 4 {
                guard p < esds.count else { return false }
                let byte = esds[p]; p += 1
                if byte & 0x80 == 0 { break }
            }
            return true
        }
        guard p < esds.count, esds[p] == 3, skipHeader(), p + 3 <= esds.count else { return nil }
        let flags = esds[p + 2]
        p += 3
        if flags & 0x80 != 0 { p += 2 }
        if flags & 0x40 != 0, p < esds.count { p += 1 + Int(esds[p]) }
        if flags & 0x20 != 0 { p += 2 }
        guard p < esds.count, esds[p] == 4, skipHeader(), p < esds.count else { return nil }
        return esds[p]
    }

    /// The AudioSpecificConfig inside an esds payload (version/flags, then ES_Descriptor).
    static func audioSpecificConfig(esds: [UInt8]) -> [UInt8]? {
        var p = 4
        func readDescriptor() -> (tag: UInt8, start: Int, end: Int)? {
            guard p < esds.count else { return nil }
            let tag = esds[p]; p += 1
            var length = 0
            for _ in 0 ..< 4 {
                guard p < esds.count else { return nil }
                let byte = esds[p]; p += 1
                length = length << 7 | Int(byte & 0x7F)
                if byte & 0x80 == 0 { break }
            }
            return (tag, p, min(esds.count, p + length))
        }
        guard let es = readDescriptor(), es.tag == 3 else { return nil }
        guard p + 3 <= esds.count else { return nil }
        let flags = esds[p + 2]
        p += 3
        if flags & 0x80 != 0 { p += 2 }                          // dependsOn_ES_ID
        if flags & 0x40 != 0, p < esds.count { p += 1 + Int(esds[p]) } // URL
        if flags & 0x20 != 0 { p += 2 }                          // OCR_ES_ID
        while p < es.end, let d = readDescriptor() {
            if d.tag == 4 {
                p = d.start + 13
                while p < d.end, let inner = readDescriptor() {
                    if inner.tag == 5 { return Array(esds[inner.start ..< inner.end]) }
                    p = inner.end
                }
                return nil
            }
            p = d.end
        }
        return nil
    }
}

/// Movie headers of large MP4 files, kept on disk so opening (or resuming) them again skips
/// downloading the header. Oldest are removed past 400 MB.
enum MoovCache {
    private static let limit: Int64 = 400 << 20

    private static var folder: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Moov", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ key: String, size: Int64) -> URL {
        let safe = "\(key)-\(size)".map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return folder.appendingPathComponent(String(String(safe).suffix(120)) + ".moov")
    }

    static func load(_ key: String, size: Int64) -> Data? {
        let url = file(key, size: size)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count >= 8 else { return nil }
        // Mark as recently used.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    static func save(_ data: Data, key: String, size: Int64) {
        try? data.write(to: file(key, size: size), options: .atomic)
        trim()
    }

    private static func trim() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { return }
        var entries = files.compactMap { url -> (URL, Int64, Date)? in
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        entries.sort { $0.2 < $1.2 }
        for entry in entries where total > limit {
            try? FileManager.default.removeItem(at: entry.0)
            total -= entry.1
        }
    }
}
