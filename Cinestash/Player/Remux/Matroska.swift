import Foundation

/// Minimal Matroska (MKV) reader: enough to find the tracks, the seek index (Cues)
/// and the frames inside clusters, so they can be repackaged for Apple's player.
enum RemuxError: LocalizedError {
    case notMatroska
    case malformed(String)
    case unsupported(String)
    case badResponse(Int)

    var errorDescription: String? {
        switch self {
        case .notMatroska: return String(localized: "Not a Matroska file.")
        case .malformed(let what): return String(localized: "The file looks damaged (\(what)).")
        case .unsupported(let what): return String(localized: "Not supported for Apple's player: \(what).")
        case .badResponse(let code): return String(localized: "The cloud returned error \(code).")
        }
    }
}

enum MKVID {
    static let ebml: UInt32 = 0x1A45DFA3
    static let segment: UInt32 = 0x18538067
    static let seekHead: UInt32 = 0x114D9B74
    static let seek: UInt32 = 0x4DBB
    static let seekID: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549A966
    static let timestampScale: UInt32 = 0x2AD7B1
    static let duration: UInt32 = 0x4489
    static let tracks: UInt32 = 0x1654AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let defaultDuration: UInt32 = 0x23E383
    static let flagDefault: UInt32 = 0x88
    static let flagEnabled: UInt32 = 0xB9
    static let language: UInt32 = 0x22B59C
    static let languageBCP47: UInt32 = 0x22B59D
    static let name: UInt32 = 0x536E
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let colour: UInt32 = 0x55B0
    static let transferCharacteristics: UInt32 = 0x55BA
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let channels: UInt32 = 0x9F
    static let bitDepth: UInt32 = 0x6264
    static let blockAdditionMapping: UInt32 = 0x41E4
    static let blockAddIDType: UInt32 = 0x41E7
    static let blockAddIDExtraData: UInt32 = 0x41ED
    static let contentEncodings: UInt32 = 0x6D80
    static let cues: UInt32 = 0x1C53BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1
    static let cluster: UInt32 = 0x1F43B675
    static let timestamp: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let referenceBlock: UInt32 = 0xFB
    static let blockDuration: UInt32 = 0x9B
    static let tags: UInt32 = 0x1254C367
    static let chapters: UInt32 = 0x1043A770
    static let attachments: UInt32 = 0x1941A469
    static let attachedFile: UInt32 = 0x61A7
    static let fileName: UInt32 = 0x466E
    static let fileMimeType: UInt32 = 0x4660
    static let fileData: UInt32 = 0x465C

    /// IDs that sit directly inside Segment (used to find where clusters end).
    static let topLevel: Set<UInt32> = [seekHead, info, tracks, cues, cluster, tags, chapters, attachments]
}

/// One EBML element header found in a byte buffer.
struct EBMLElement {
    let id: UInt32
    /// Payload size, or nil when the writer left it "unknown" (live-style clusters).
    let size: Int?
    let headerStart: Int
    let dataStart: Int

    var dataEnd: Int? { size.map { dataStart + $0 } }
}

/// Reads EBML from a byte array. Offsets are indexes into `bytes`.
struct EBMLBuffer {
    let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }
    init(bytes: [UInt8]) { self.bytes = bytes }

    var count: Int { bytes.count }

    private func vintLength(_ first: UInt8) -> Int? {
        guard first != 0 else { return nil }
        return first.leadingZeroBitCount + 1
    }

    /// Element ID, marker bits kept (as written in the Matroska spec).
    func readID(at p: Int) -> (UInt32, Int)? {
        guard p < bytes.count, let len = vintLength(bytes[p]), len <= 4, p + len <= bytes.count else { return nil }
        var v: UInt32 = 0
        for i in 0 ..< len { v = v << 8 | UInt32(bytes[p + i]) }
        return (v, len)
    }

    /// Element size with the marker bit removed; `nil` value means unknown size.
    func readSize(at p: Int) -> (Int?, Int)? {
        guard p < bytes.count, let len = vintLength(bytes[p]), len <= 8, p + len <= bytes.count else { return nil }
        var v = UInt64(bytes[p]) & (0xFF >> UInt64(len))
        var allOnes = v == (0xFF >> UInt64(len))
        for i in 1 ..< len {
            v = v << 8 | UInt64(bytes[p + i])
            if bytes[p + i] != 0xFF { allOnes = false }
        }
        if allOnes { return (nil, len) }
        guard v < UInt64(Int.max / 2) else { return nil }
        return (Int(v), len)
    }

    func element(at p: Int) -> EBMLElement? {
        guard let (id, idLen) = readID(at: p), let (size, sizeLen) = readSize(at: p + idLen) else { return nil }
        return EBMLElement(id: id, size: size, headerStart: p, dataStart: p + idLen + sizeLen)
    }

    /// Children of the range [start, end), skipping anything malformed at the tail.
    func children(from start: Int, to end: Int) -> [EBMLElement] {
        var result: [EBMLElement] = []
        var p = start
        while p < end, let e = element(at: p) {
            result.append(e)
            guard let size = e.size else { break }
            p = e.dataStart + size
        }
        return result
    }

    func uint(_ e: EBMLElement) -> UInt64 {
        guard let size = e.size, size <= 8, e.dataStart + size <= bytes.count else { return 0 }
        var v: UInt64 = 0
        for i in 0 ..< size { v = v << 8 | UInt64(bytes[e.dataStart + i]) }
        return v
    }

    func float(_ e: EBMLElement) -> Double {
        guard let size = e.size, e.dataStart + size <= bytes.count else { return 0 }
        if size == 4 {
            return Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(e))))
        } else if size == 8 {
            return Double(bitPattern: uint(e))
        }
        return 0
    }

    func string(_ e: EBMLElement) -> String {
        let raw = data(e)
        let trimmed = raw.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    func data(_ e: EBMLElement) -> [UInt8] {
        guard let size = e.size, e.dataStart + size <= bytes.count else { return [] }
        return Array(bytes[e.dataStart ..< e.dataStart + size])
    }
}

/// Dolby Vision configuration record ("dvcC" or "dvvC" box type and its payload).
struct DolbyVisionConfig: Codable {
    let boxType: String
    let record: [UInt8]
}

struct MKVTrack: Codable {
    enum Kind: UInt64, Codable { case video = 1, audio = 2, subtitle = 17, other = 0 }

    var number: UInt64 = 0
    var kind: Kind = .other
    var codecID = ""
    var codecPrivate: [UInt8] = []
    var defaultDurationNs: UInt64 = 0
    var isDefault = true
    var isEnabled = true
    var language = "eng"
    var name = ""
    var width = 0
    var height = 0
    var transfer: UInt64 = 0          // 16 = PQ, 18 = HLG
    var sampleRate: Double = 0
    var channels = 0
    var dolbyVision: DolbyVisionConfig?
    var hasContentEncoding = false
    /// PCM sample size in bits (optional so older cached headers still load).
    var bitDepth: Int?
    /// Bytes per audio block (WMA and PCM read by FFmpeg).
    var blockAlign: Int?
    /// ContentCompression: 0 zlib, 3 header stripping (with `strippedHeader`); nil when none or unknown.
    var compression: Int?
    var strippedHeader: [UInt8]?

    /// False when frames are encoded in a way Cinestash Player can't undo (encryption, bzlib…).
    var framesReadable: Bool { !hasContentEncoding || compression != nil }

    /// Undoes the track's content compression on one frame.
    func decodedFrame(_ data: Data) -> Data {
        guard hasContentEncoding, let compression else { return data }
        if compression == 3 { return Data(strippedHeader ?? []) + data }
        // zlib: Apple's decoder takes raw deflate, so the two-byte zlib header is skipped.
        guard data.count > 2, let out = try? NSData(data: Data(data.dropFirst(2))).decompressed(using: .zlib)
        else { return Data() }
        return out as Data
    }
}

/// A chapter mark: where it starts and its name ("Chapter 3", "The Heist"…).
struct MKVChapter: Codable, Hashable {
    let startNs: Int64
    let title: String
}

extension MKVChapter {
    /// Sorted, duplicates removed, and blank names filled in ("Chapter 4").
    static func tidy(_ list: [MKVChapter]) -> [MKVChapter] {
        var result: [MKVChapter] = []
        for chapter in list.sorted(by: { $0.startNs < $1.startNs }) where result.last?.startNs != chapter.startNs {
            result.append(chapter)
        }
        // A single chapter at the start isn't worth showing.
        if result.count < 2 { return [] }
        return result.enumerated().map { index, chapter in
            chapter.title.isEmpty ? MKVChapter(startNs: chapter.startNs, title: String(localized: "Chapter \(index + 1)")) : chapter
        }
    }
}

struct MKVCue: Codable {
    let timeNs: Int64
    let clusterPosition: Int64   // absolute file offset
}

/// A frame (or laced sub-frame) from a cluster.
struct MKVFrame {
    let track: UInt64
    let timeNs: Int64
    let keyframe: Bool
    let data: Data
    /// From BlockDuration (subtitles), in nanoseconds; 0 when not given.
    var durationNs: Int64 = 0
    /// Decode time, where the container gives one (FFmpeg-read files).
    var dtsNs: Int64? = nil
    /// False when the container gave only a decode time (`timeNs` is then that).
    var ptsKnown = true
}

/// Everything needed to cut the file into segments.
struct MKVHeader: Codable {
    var timestampScale: UInt64 = 1_000_000
    var durationNs: Int64 = 0
    var tracks: [MKVTrack] = []
    var cues: [MKVCue] = []
    var segmentDataStart: Int64 = 0
    /// Where the last cluster's data ends (start of the next top-level element after it, or EOF).
    var clustersEnd: Int64 = 0
    /// Chapter marks, in time order (nil when the file has none).
    var chapters: [MKVChapter]?
    /// Where the attached files (fonts for styled subtitles) are, if there are any.
    var attachmentsAt: Int64?
}

/// Random access to the file's bytes.
protocol RemuxByteSource: Sendable {
    var size: Int64 { get }
    func read(_ range: Range<Int64>) async throws -> Data
}

enum MatroskaReader {
    /// Reads the file's header, tracks and cue index.
    static func readHeader(_ source: RemuxByteSource) async throws -> MKVHeader {
        let headLength = min(source.size, 1 << 20)
        let head = EBMLBuffer(try await source.read(0 ..< headLength))
        guard let ebml = head.element(at: 0), ebml.id == MKVID.ebml, let ebmlSize = ebml.size else { throw RemuxError.notMatroska }
        guard let segment = head.element(at: ebml.dataStart + ebmlSize), segment.id == MKVID.segment else {
            throw RemuxError.malformed("no segment")
        }
        var header = MKVHeader()
        header.segmentDataStart = Int64(segment.dataStart)
        let segmentEnd: Int64 = segment.size.map { Int64(segment.dataStart + $0) } ?? source.size

        // Top-level elements found in the first megabyte, plus SeekHead entries.
        var positions: [UInt32: Int64] = [:]
        var seekHeads: [Int64] = []
        var p = segment.dataStart
        while p < head.count, let e = head.element(at: p) {
            if e.id == MKVID.cluster { positions[MKVID.cluster] = positions[MKVID.cluster] ?? Int64(p); break }
            if positions[e.id] == nil { positions[e.id] = Int64(p) }
            if e.id == MKVID.seekHead, let end = e.dataEnd, end <= head.count {
                for (id, pos) in parseSeekHead(head, e) {
                    let absolute = header.segmentDataStart + pos
                    if id == MKVID.seekHead { seekHeads.append(absolute) } else if positions[id] == nil { positions[id] = absolute }
                }
            }
            guard let size = e.size else { break }
            p = e.dataStart + size
        }
        // A second SeekHead (often at the end of the file) can point at the Cues.
        for position in seekHeads where position != positions[MKVID.seekHead] {
            if let (buffer, e) = try? await readElement(source, at: position), e.id == MKVID.seekHead {
                for (id, pos) in parseSeekHead(buffer, e) where positions[id] == nil {
                    positions[id] = header.segmentDataStart + pos
                }
            }
        }

        guard let infoPos = positions[MKVID.info], let tracksPos = positions[MKVID.tracks] else {
            throw RemuxError.malformed("missing track list")
        }
        let (infoBuffer, info) = try await element(in: head, orReadAt: infoPos, from: source)
        for e in infoBuffer.children(from: info.dataStart, to: info.dataEnd ?? infoBuffer.count) {
            switch e.id {
            case MKVID.timestampScale: header.timestampScale = max(1, infoBuffer.uint(e))
            case MKVID.duration: header.durationNs = Int64(infoBuffer.float(e) * Double(header.timestampScale))
            default: break
            }
        }
        let (tracksBuffer, tracks) = try await element(in: head, orReadAt: tracksPos, from: source)
        header.tracks = parseTracks(tracksBuffer, tracks)

        if let chaptersPos = positions[MKVID.chapters],
           let (buffer, e) = try? await element(in: head, orReadAt: chaptersPos, from: source), e.id == MKVID.chapters {
            let chapters = parseChapters(buffer, e)
            if !chapters.isEmpty { header.chapters = chapters }
        }

        header.attachmentsAt = positions[MKVID.attachments]

        guard let cuesPos = positions[MKVID.cues] else { throw RemuxError.unsupported("no seek index in this file") }
        let (cuesBuffer, cues) = try await readElement(source, at: cuesPos)
        guard cues.id == MKVID.cues else { throw RemuxError.malformed("seek index") }
        let videoNumber = header.tracks.first { $0.kind == .video }?.number
        header.cues = parseCues(cuesBuffer, cues, videoTrack: videoNumber, scale: header.timestampScale,
                                segmentStart: header.segmentDataStart)
        guard !header.cues.isEmpty else { throw RemuxError.unsupported("empty seek index") }

        // Clusters end where the next top-level element after the last cue begins.
        let lastCluster = header.cues.last!.clusterPosition
        let after = positions.values.filter { $0 > lastCluster }.min()
        header.clustersEnd = min(after ?? segmentEnd, source.size)
        if header.durationNs <= 0 { header.durationNs = header.cues.last!.timeNs + 10_000_000_000 }
        return header
    }

    private static func element(in head: EBMLBuffer, orReadAt position: Int64, from source: RemuxByteSource)
        async throws -> (EBMLBuffer, EBMLElement) {
        if position < head.count, let e = head.element(at: Int(position)), let end = e.dataEnd, end <= head.count {
            return (head, e)
        }
        return try await readElement(source, at: position)
    }

    /// Reads one whole element at an absolute offset. The returned element's offsets index the returned buffer.
    static func readElement(_ source: RemuxByteSource, at position: Int64) async throws -> (EBMLBuffer, EBMLElement) {
        let probe = EBMLBuffer(try await source.read(position ..< min(source.size, position + 16)))
        guard let e = probe.element(at: 0), let size = e.size else { throw RemuxError.malformed("element header") }
        guard size < 64 << 20 else { throw RemuxError.malformed("oversized element") }
        let total = Int64(e.dataStart + size)
        let buffer = EBMLBuffer(try await source.read(position ..< min(source.size, position + total)))
        guard let full = buffer.element(at: 0) else { throw RemuxError.malformed("element") }
        return (buffer, full)
    }

    /// The fonts attached to the file.
    static func fonts(_ source: RemuxByteSource, at position: Int64) async -> [Data] {
        guard let (b, e) = try? await readElement(source, at: position), e.id == MKVID.attachments else { return [] }
        return b.children(from: e.dataStart, to: min(e.dataEnd ?? b.count, b.count)).compactMap { file -> Data? in
            guard file.id == MKVID.attachedFile, let end = file.dataEnd, end <= b.count else { return nil }
            var name = "", type = ""
            var data: EBMLElement?
            for c in b.children(from: file.dataStart, to: end) {
                switch c.id {
                case MKVID.fileName: name = b.string(c).lowercased()
                case MKVID.fileMimeType: type = b.string(c).lowercased()
                case MKVID.fileData: data = c
                default: break
                }
            }
            let isFont = type.contains("font") || type.contains("opentype") || [".ttf", ".otf", ".ttc"].contains { name.hasSuffix($0) }
            guard isFont, let data, let dataEnd = data.dataEnd, dataEnd <= b.count else { return nil }
            return Data(b.bytes[data.dataStart ..< dataEnd])
        }
    }

    private static func parseSeekHead(_ b: EBMLBuffer, _ e: EBMLElement) -> [(UInt32, Int64)] {
        var result: [(UInt32, Int64)] = []
        for seek in b.children(from: e.dataStart, to: e.dataEnd ?? b.count) where seek.id == MKVID.seek {
            var id: UInt32?
            var pos: Int64?
            for c in b.children(from: seek.dataStart, to: seek.dataEnd ?? b.count) {
                if c.id == MKVID.seekID { id = UInt32(truncatingIfNeeded: b.uint(c)) }
                if c.id == MKVID.seekPosition { pos = Int64(b.uint(c)) }
            }
            if let id, let pos { result.append((id, pos)) }
        }
        return result
    }

    private static func parseTracks(_ b: EBMLBuffer, _ e: EBMLElement) -> [MKVTrack] {
        var tracks: [MKVTrack] = []
        for entry in b.children(from: e.dataStart, to: e.dataEnd ?? b.count) where entry.id == MKVID.trackEntry {
            var t = MKVTrack()
            for c in b.children(from: entry.dataStart, to: entry.dataEnd ?? b.count) {
                switch c.id {
                case MKVID.trackNumber: t.number = b.uint(c)
                case MKVID.trackType: t.kind = MKVTrack.Kind(rawValue: b.uint(c)) ?? .other
                case MKVID.codecID: t.codecID = b.string(c)
                case MKVID.codecPrivate: t.codecPrivate = b.data(c)
                case MKVID.defaultDuration: t.defaultDurationNs = b.uint(c)
                case MKVID.flagDefault: t.isDefault = b.uint(c) != 0
                case MKVID.flagEnabled: t.isEnabled = b.uint(c) != 0
                case MKVID.language: t.language = b.string(c)
                case MKVID.name: t.name = b.string(c)
                case MKVID.contentEncodings:
                    t.hasContentEncoding = true
                    // Compression we can undo: zlib (0) or header stripping (3). Encryption can't be played.
                    var encodings = 0
                    var algorithm: UInt64?
                    var settings: [UInt8] = []
                    var encrypted = false
                    for e in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) where e.id == 0x6240 {
                        encodings += 1
                        for f in b.children(from: e.dataStart, to: e.dataEnd ?? b.count) {
                            if f.id == 0x5035 { encrypted = true }
                            guard f.id == 0x5034 else { continue }
                            algorithm = 0
                            for g in b.children(from: f.dataStart, to: f.dataEnd ?? b.count) {
                                if g.id == 0x4254 { algorithm = b.uint(g) }
                                if g.id == 0x4255 { settings = b.data(g) }
                            }
                        }
                    }
                    if encodings == 1, !encrypted, let algorithm, algorithm == 0 || algorithm == 3 {
                        t.compression = Int(algorithm)
                        t.strippedHeader = algorithm == 3 ? settings : nil
                    }
                case MKVID.video:
                    for v in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) {
                        switch v.id {
                        case MKVID.pixelWidth: t.width = Int(b.uint(v))
                        case MKVID.pixelHeight: t.height = Int(b.uint(v))
                        case MKVID.colour:
                            for col in b.children(from: v.dataStart, to: v.dataEnd ?? b.count)
                            where col.id == MKVID.transferCharacteristics {
                                t.transfer = b.uint(col)
                            }
                        default: break
                        }
                    }
                case MKVID.audio:
                    for a in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) {
                        if a.id == MKVID.samplingFrequency { t.sampleRate = b.float(a) }
                        if a.id == MKVID.channels { t.channels = Int(b.uint(a)) }
                        if a.id == MKVID.bitDepth { t.bitDepth = Int(b.uint(a)) }
                    }
                case MKVID.blockAdditionMapping:
                    var type: UInt64 = 0
                    var extra: [UInt8] = []
                    for m in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) {
                        if m.id == MKVID.blockAddIDType { type = b.uint(m) }
                        if m.id == MKVID.blockAddIDExtraData { extra = b.data(m) }
                    }
                    let fourCC = String(bytes: (0 ..< 4).map { UInt8(truncatingIfNeeded: type >> (24 - 8 * $0)) }, encoding: .ascii) ?? ""
                    if (fourCC == "dvcC" || fourCC == "dvvC"), extra.count >= 5 {
                        t.dolbyVision = DolbyVisionConfig(boxType: fourCC, record: extra)
                    }
                default: break
                }
            }
            if t.channels == 0 { t.channels = 2 }
            tracks.append(t)
        }
        return tracks
    }

    /// The default edition's chapters (or the first edition's), hidden ones left out.
    static func parseChapters(_ b: EBMLBuffer, _ e: EBMLElement) -> [MKVChapter] {
        var editions: [(isDefault: Bool, chapters: [MKVChapter])] = []
        for edition in b.children(from: e.dataStart, to: e.dataEnd ?? b.count) where edition.id == 0x45B9 {
            var isDefault = false
            var hidden = false
            var chapters: [MKVChapter] = []
            for atom in b.children(from: edition.dataStart, to: edition.dataEnd ?? b.count) {
                if atom.id == 0x45DB { isDefault = b.uint(atom) != 0 }
                if atom.id == 0x45BD { hidden = b.uint(atom) != 0 }
                guard atom.id == 0xB6 else { continue }
                var start: Int64?
                var atomHidden = false
                var enabled = true
                var title = ""
                for c in b.children(from: atom.dataStart, to: atom.dataEnd ?? b.count) {
                    switch c.id {
                    case 0x91: start = Int64(clamping: b.uint(c))
                    case 0x98: atomHidden = b.uint(c) != 0
                    case 0x4598: enabled = b.uint(c) != 0
                    case 0x80:
                        // ChapterDisplay: the first name wins.
                        if title.isEmpty {
                            for d in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) where d.id == 0x85 {
                                title = b.string(d).trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                    default: break
                    }
                }
                if let start, !atomHidden, enabled {
                    chapters.append(MKVChapter(startNs: start, title: title))
                }
            }
            if !hidden || editions.isEmpty { editions.append((isDefault, chapters)) }
        }
        let chosen = editions.first(where: { $0.isDefault && !$0.chapters.isEmpty }) ?? editions.first(where: { !$0.chapters.isEmpty })
        return MKVChapter.tidy(chosen?.chapters ?? [])
    }

    private static func parseCues(_ b: EBMLBuffer, _ e: EBMLElement, videoTrack: UInt64?, scale: UInt64,
                                  segmentStart: Int64) -> [MKVCue] {
        var cues: [MKVCue] = []
        for point in b.children(from: e.dataStart, to: e.dataEnd ?? b.count) where point.id == MKVID.cuePoint {
            var time: UInt64 = 0
            var position: Int64?
            for c in b.children(from: point.dataStart, to: point.dataEnd ?? b.count) {
                if c.id == MKVID.cueTime { time = b.uint(c) }
                if c.id == MKVID.cueTrackPositions {
                    var track: UInt64 = 0
                    var cluster: Int64?
                    for t in b.children(from: c.dataStart, to: c.dataEnd ?? b.count) {
                        if t.id == MKVID.cueTrack { track = b.uint(t) }
                        if t.id == MKVID.cueClusterPosition { cluster = Int64(b.uint(t)) }
                    }
                    if let cluster, videoTrack == nil || track == videoTrack { position = cluster }
                }
            }
            if let position {
                cues.append(MKVCue(timeNs: Int64(time &* scale), clusterPosition: segmentStart + position))
            }
        }
        // Sorted, one entry per cluster (several cues can point at the same cluster).
        cues.sort { $0.clusterPosition < $1.clusterPosition }
        var unique: [MKVCue] = []
        for cue in cues where unique.last?.clusterPosition != cue.clusterPosition { unique.append(cue) }
        return unique
    }

    // MARK: Clusters

    /// Parses whole clusters in `data` and returns the frames of the wanted tracks in file order.
    static func frames(in data: Data, scale: UInt64, tracks wanted: Set<UInt64>) -> [MKVFrame] {
        let b = EBMLBuffer(data)
        var frames: [MKVFrame] = []
        var p = 0
        while p < b.count, let cluster = b.element(at: p) {
            guard cluster.id == MKVID.cluster else {
                guard let size = cluster.size else { break }
                p = cluster.dataStart + size
                continue
            }
            let end = min(cluster.dataEnd ?? b.count, b.count)
            var clusterTime: Int64 = 0
            var q = cluster.dataStart
            while q < end, let e = b.element(at: q) {
                // An unknown-size cluster ends where the next cluster starts.
                if cluster.size == nil && MKVID.topLevel.contains(e.id) { break }
                guard let size = e.size, e.dataStart + size <= b.count else { break }
                switch e.id {
                case MKVID.timestamp:
                    clusterTime = Int64(b.uint(e))
                case MKVID.simpleBlock:
                    parseBlock(b, start: e.dataStart, end: e.dataStart + size, clusterTime: clusterTime, scale: scale,
                               simple: true, keyframeHint: false, wanted: wanted, into: &frames)
                case MKVID.blockGroup:
                    var blockElement: EBMLElement?
                    var hasReference = false
                    var duration: UInt64 = 0
                    for c in b.children(from: e.dataStart, to: e.dataStart + size) {
                        if c.id == MKVID.block { blockElement = c }
                        if c.id == MKVID.referenceBlock { hasReference = true }
                        if c.id == MKVID.blockDuration { duration = b.uint(c) }
                    }
                    if let blk = blockElement, let blkEnd = blk.dataEnd {
                        let before = frames.count
                        parseBlock(b, start: blk.dataStart, end: blkEnd, clusterTime: clusterTime, scale: scale,
                                   simple: false, keyframeHint: !hasReference, wanted: wanted, into: &frames)
                        if duration > 0 {
                            for i in before ..< frames.count { frames[i].durationNs = Int64(duration &* scale) }
                        }
                    }
                default:
                    break
                }
                q = e.dataStart + size
            }
            p = cluster.size == nil ? q : end
        }
        return frames
    }

    private static func parseBlock(_ b: EBMLBuffer, start: Int, end: Int, clusterTime: Int64, scale: UInt64,
                                   simple: Bool, keyframeHint: Bool, wanted: Set<UInt64>, into frames: inout [MKVFrame]) {
        guard let (trackValue, trackLen) = b.readSize(at: start), let track = trackValue,
              wanted.contains(UInt64(track)), start + trackLen + 3 <= end else { return }
        var p = start + trackLen
        let relative = Int16(bitPattern: UInt16(b.bytes[p]) << 8 | UInt16(b.bytes[p + 1]))
        let flags = b.bytes[p + 2]
        p += 3
        let keyframe = simple ? (flags & 0x80) != 0 : keyframeHint
        let timeNs = (clusterTime + Int64(relative)) &* Int64(scale)
        let lacing = (flags >> 1) & 0x03

        var sizes: [Int] = []
        if lacing != 0 {
            guard p < end else { return }
            let count = Int(b.bytes[p]) + 1
            p += 1
            switch lacing {
            case 1: // Xiph
                for _ in 0 ..< count - 1 {
                    var size = 0
                    while p < end {
                        let v = Int(b.bytes[p]); p += 1
                        size += v
                        if v != 255 { break }
                    }
                    sizes.append(size)
                }
            case 3 where count > 1: // EBML
                guard let (firstValue, firstLen) = b.readSize(at: p), let first = firstValue else { return }
                p += firstLen
                sizes.append(first)
                var previous = first
                for _ in 0 ..< count - 2 {
                    guard let (rawValue, len) = b.readSize(at: p), let raw = rawValue else { return }
                    p += len
                    let bias = (1 << (7 * len - 1)) - 1
                    previous += raw - bias
                    sizes.append(previous)
                }
            case 3:
                break
            default: // fixed
                let each = (end - p) / count
                sizes = Array(repeating: each, count: count - 1)
            }
            let used = sizes.reduce(0, +)
            guard used <= end - p else { return }
            sizes.append(end - p - used)
        } else {
            sizes = [end - p]
        }

        for size in sizes {
            guard size >= 0, p + size <= end else { return }
            let data = Data(b.bytes[p ..< p + size])
            frames.append(MKVFrame(track: UInt64(track), timeNs: timeNs, keyframe: keyframe, data: data))
            p += size
        }
    }
}
