import Foundation
import AVFoundation
import CoreMedia

/// How the video track is decoded.
struct EngineVideo: @unchecked Sendable {
    let trackNumber: UInt64
    let width: Int
    let height: Int
    let frameDurationNs: Int64
    /// Bytes in each NAL length prefix (HEVC/H.264); 0 for AV1.
    let lengthSize: Int
    let format: CMVideoFormatDescription
    /// HDR10 description of a Dolby Vision stream, used if the decoder refuses Dolby Vision.
    let plainFormat: CMVideoFormatDescription?
    let isDolbyVision: Bool
    /// Blu-ray Dolby Vision (profile 7) rewritten to profile 8.1 frame by frame.
    let convertDolbyVision: Bool
    /// Dolby Vision data the decoder can't use, removed from each frame.
    let stripDolbyVision: Bool
}

/// How one audio track is decoded.
struct EngineAudio: @unchecked Sendable {
    let track: MKVTrack
    /// Dolby Digital (Plus) and AAC: passed to Apple's decoder as they are. Nil for decoded audio.
    let config: RemuxAudioConfig?
    let format: CMAudioFormatDescription
    /// TrueHD and DTS: decoded here and sent on as PCM.
    var decoder: SoftAudioDecoder?
    let sampleRate: Int
    let channels: Int
    var isAtmos: Bool { config?.isAtmos ?? false }

    /// For the badge and details, e.g. "Dolby TrueHD 7.1".
    var label: String {
        switch track.codecID {
        case "A_TRUEHD": return "Dolby TrueHD " + SoftAudioDecoder.channelName(channels)
        case "A_MLP": return "MLP " + SoftAudioDecoder.channelName(channels)
        case "A_DTS/LOSSLESS": return "DTS-HD MA " + SoftAudioDecoder.channelName(channels)
        case let id where id.hasPrefix("A_DTS"): return "DTS " + SoftAudioDecoder.channelName(channels)
        default: return isAtmos ? "Dolby Atmos" : track.codecID
        }
    }
}

/// Everything decided when a file is opened.
struct EngineSetup: @unchecked Sendable {
    struct Chunk {
        /// Byte ranges to read: one for MKV; one or more for MP4 (where tracks may be apart).
        let ranges: [Range<Int64>]
        let startNs: Int64
        /// MP4 only: the samples inside `ranges`, in file order.
        var samples: [MP4Sample]? = nil

        var byteRange: Range<Int64> { ranges[0] }
        var byteCount: Int64 { ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
    }

    let source: RemuxByteSource
    let header: MKVHeader
    let video: EngineVideo
    let playableAudio: [MKVTrack]
    let initialAudio: EngineAudio?
    let chunks: [Chunk]
    let features: [String]
    /// MP4 only: each track's first sample (audio set-up reads the first frame).
    var firstSamples: [UInt64: MP4Sample] = [:]

    static let videoCodecs: Set<String> = ["V_MPEGH/ISO/HEVC", "V_MPEG4/ISO/AVC", "V_AV1"]

    static func make(source: RemuxByteSource, cacheKey: String, log: EngineLog) async throws -> EngineSetup {
        let head = try await source.read(0 ..< min(source.size, 16))
        var mp4Tracks: [MP4Track]?
        var mp4Duration: Int64 = 0
        if MP4Reader.looksLikeMP4(head) {
            let began = Date()
            let movie = try await MP4Reader.read(source)
            mp4Tracks = movie.tracks
            mp4Duration = movie.durationNs
            log.add(String(format: "MP4: read sample tables in %.2f s (%ld samples)", Date().timeIntervalSince(began),
                           movie.tracks.reduce(0) { $0 + $1.samples.count }))
        }
        let cached = mp4Tracks == nil ? RemuxCache.load(cacheKey, size: source.size) : nil
        let header: MKVHeader
        if let mp4Tracks {
            header = mp4Header(mp4Tracks, durationNs: mp4Duration)
        } else if let cached {
            header = cached.header
            log.add("Track list and index from cache")
        } else {
            let began = Date()
            header = try await MatroskaReader.readHeader(source)
            log.add(String(format: "Read track list and index in %.2f s", Date().timeIntervalSince(began)))
        }
        log.add(String(format: "%ld tracks, %ld index points, %.0f min", header.tracks.count, header.cues.count,
                       Double(header.durationNs) / 6e10))
        var entry = cached ?? RemuxCache.Entry(header: header, firstAudio: [:])

        guard let videoTrack = header.tracks.first(where: { $0.kind == .video && $0.isEnabled }) else {
            throw RemuxError.unsupported("no video track")
        }
        guard videoCodecs.contains(videoTrack.codecID), !videoTrack.codecPrivate.isEmpty else {
            throw RemuxError.unsupported("video codec \(videoTrack.codecID)")
        }
        guard !videoTrack.hasContentEncoding else { throw RemuxError.unsupported("compressed video track") }

        let chunks = mp4Tracks.map { makeMP4Chunks($0, videoTrack: videoTrack.number) } ?? makeChunks(header)
        guard !chunks.isEmpty else { throw RemuxError.unsupported("empty seek index") }
        var firstSamples: [UInt64: MP4Sample] = [:]
        for t in mp4Tracks ?? [] { if let first = t.samples.first { firstSamples[t.id] = first } }

        let allAudio = header.tracks.filter { $0.kind == .audio && $0.isEnabled }
        let playable = allAudio.filter { audioRank($0) != nil }
        if !allAudio.isEmpty && playable.isEmpty {
            throw RemuxError.unsupported("audio format \(allAudio.first?.codecID ?? "")")
        }
        let preferred = allAudio.first { $0.isDefault } ?? allAudio.first
        var chosen: MKVTrack?
        if let preferred, audioRank(preferred) != nil {
            chosen = preferred
        } else {
            let sameLanguage = playable.filter { $0.language == preferred?.language }
            chosen = (sameLanguage.isEmpty ? playable : sameLanguage).min { audioRank($0)! < audioRank($1)! }
        }

        // The first frames: the audio frame describes the Dolby stream (channels, Atmos), and
        // the video frames show whether there's Dolby Vision data in the picture.
        let isHEVC = videoTrack.codecID == "V_MPEGH/ISO/HEVC"
        let lengthSize: Int
        switch videoTrack.codecID {
        case "V_MPEGH/ISO/HEVC": lengthSize = videoTrack.codecPrivate.count > 21 ? Int(videoTrack.codecPrivate[21] & 3) + 1 : 4
        case "V_MPEG4/ISO/AVC": lengthSize = videoTrack.codecPrivate.count > 4 ? Int(videoTrack.codecPrivate[4] & 3) + 1 : 4
        default: lengthSize = 0
        }
        var firstAudio = chosen.flatMap { entry.firstAudio[String($0.number)] }
        var rpuProfile = isHEVC ? entry.rpuProfile : 0
        if let mp4Tracks {
            if let chosen, let first = firstSamples[chosen.number] {
                firstAudio = try await source.read(first.offset ..< first.offset + Int64(first.size))
            }
            if isHEVC, let samples = mp4Tracks.first(where: { $0.id == videoTrack.number })?.samples.prefix(8), !samples.isEmpty {
                let start = samples.map(\.offset).min()!
                let end = samples.map { $0.offset + Int64($0.size) }.max()!
                if end - start < 64 << 20 {
                    let data = try await source.read(start ..< end)
                    rpuProfile = samples.lazy.compactMap { s -> Int? in
                        let from = Int(s.offset - start)
                        return DolbyVisionRPU.profile(inSample: data.subdata(in: from ..< from + Int(s.size)), lengthSize: lengthSize)
                    }.first ?? 0
                }
            }
            rpuProfile = rpuProfile ?? 0
        }
        for chunk in chunks.prefix(3) where mp4Tracks == nil && ((chosen != nil && firstAudio == nil) || rpuProfile == nil) {
            let range = chunk.byteRange.lowerBound ..< min(chunk.byteRange.upperBound, chunk.byteRange.lowerBound + (4 << 20))
            let began = Date()
            let data = try await source.read(range)
            log.add(String(format: "Probe read %.1f MB in %.2f s", Double(data.count) / 1e6, Date().timeIntervalSince(began)))
            var wanted: Set<UInt64> = [videoTrack.number]
            if let chosen { wanted.insert(chosen.number) }
            let frames = MatroskaReader.frames(in: data, scale: header.timestampScale, tracks: wanted)
            if let chosen, firstAudio == nil { firstAudio = frames.first { $0.track == chosen.number }?.data }
            if rpuProfile == nil {
                let video = frames.filter { $0.track == videoTrack.number }.prefix(8)
                if !video.isEmpty {
                    rpuProfile = video.lazy.compactMap { DolbyVisionRPU.profile(inSample: $0.data, lengthSize: lengthSize) }.first ?? 0
                }
            }
        }
        var initialAudio: EngineAudio?
        if let chosen {
            guard let audio = makeAudio(track: chosen, firstFrame: firstAudio) else {
                throw RemuxError.unsupported("audio \(chosen.codecID)")
            }
            initialAudio = audio
            if let firstAudio { entry.firstAudio[String(chosen.number)] = firstAudio }
        }
        if isHEVC { entry.rpuProfile = rpuProfile }
        if mp4Tracks == nil { RemuxCache.save(entry, key: cacheKey, size: source.size) }

        let (video, features) = try makeVideo(videoTrack, lengthSize: lengthSize, rpuProfile: rpuProfile ?? 0)
        let dv = videoTrack.dolbyVision.flatMap { FragmentedMP4.dolbyVisionInfo($0.record) }
        log.add("Video: \(videoTrack.codecID) \(videoTrack.width)×\(videoTrack.height), transfer \(videoTrack.transfer), "
                + "header DV profile \(dv.map { String($0.profile) } ?? "none"), stream DV profile \(rpuProfile ?? 0)")
        log.add("Decoding as: " + (features.isEmpty ? "SDR" : features.joined(separator: ", "))
                + (video.convertDolbyVision ? " · converting 7→8.1" : "") + (video.stripDolbyVision ? " · DV data removed" : ""))
        if let audio = initialAudio {
            log.add("Audio: \(audio.track.codecID) \(audio.sampleRate) Hz, \(audio.channels) ch"
                    + (audio.isAtmos ? ", Atmos" : "")
                    + (audio.config.map { ", \($0.samplesPerFrame) samples/frame" } ?? ", decoded here (\(audio.label))"))
        } else {
            log.add("Audio: none")
        }
        log.add("\(chunks.count) parts of about 4 s; " + String(format: "average %.0f Mbit/s",
                Double(source.size) * 8 / max(1, Double(header.durationNs) / 1e9) / 1e6))
        return EngineSetup(source: source, header: header, video: video, playableAudio: playable,
                           initialAudio: initialAudio, chunks: chunks, features: features, firstSamples: firstSamples)
    }

    /// Sets up another audio track (picked in the player).
    func audioSetup(for track: MKVTrack) async -> EngineAudio? {
        var firstFrame: Data?
        if let first = firstSamples[track.number] {
            firstFrame = try? await source.read(first.offset ..< first.offset + Int64(first.size))
        } else if track.codecID == "A_EAC3" || track.codecID == "A_AC3" || SoftAudioDecoder.canDecode(track.codecID) {
            for chunk in chunks.prefix(3) where firstFrame == nil {
                let range = chunk.byteRange.lowerBound ..< min(chunk.byteRange.upperBound, chunk.byteRange.lowerBound + (4 << 20))
                guard let data = try? await source.read(range) else { return nil }
                firstFrame = MatroskaReader.frames(in: data, scale: header.timestampScale, tracks: [track.number]).first?.data
            }
        }
        return Self.makeAudio(track: track, firstFrame: firstFrame)
    }

    // MARK: Video

    private static func makeVideo(_ track: MKVTrack, lengthSize: Int, rpuProfile: Int) throws -> (EngineVideo, [String]) {
        let frameDuration = track.defaultDurationNs > 0 ? Int64(track.defaultDurationNs) : 41_708_333
        var features: [String] = []

        switch track.codecID {
        case "V_MPEG4/ISO/AVC":
            guard let format = videoFormat(fourCC("avc1"), track, atoms: ["avcC": Data(track.codecPrivate)],
                                           transfer: Int(track.transfer)) else {
                throw RemuxError.malformed("H.264 configuration")
            }
            return (EngineVideo(trackNumber: track.number, width: track.width, height: track.height,
                                frameDurationNs: frameDuration, lengthSize: lengthSize, format: format, plainFormat: nil,
                                isDolbyVision: false, convertDolbyVision: false, stripDolbyVision: false), features)

        case "V_AV1":
            let transfer = Int(track.transfer)
            guard let format = videoFormat(fourCC("av01"), track, atoms: ["av1C": Data(track.codecPrivate)], transfer: transfer) else {
                throw RemuxError.malformed("AV1 configuration")
            }
            if transfer == 16 { features.append("HDR10") } else if transfer == 18 { features.append("HLG") }
            return (EngineVideo(trackNumber: track.number, width: track.width, height: track.height,
                                frameDurationNs: frameDuration, lengthSize: 0, format: format, plainFormat: nil,
                                isDolbyVision: false, convertDolbyVision: false, stripDolbyVision: false), features)

        default:
            break
        }

        // HEVC, with or without Dolby Vision. Profiles 5 and 8 play as they are; profile 7
        // (dual layer, from UHD Blu-rays) is converted to 8.1, as is Dolby Vision data in
        // files whose header doesn't mention it.
        let hvcC = track.codecPrivate
        guard hvcC.count >= 23 else { throw RemuxError.malformed("HEVC configuration") }
        let declared = Int(track.transfer)
        let transfer = declared != 0 && declared != 2 ? declared : (HEVCInfo.transfer(hvcC: hvcC) ?? declared)
        var dolbyVision = track.dolbyVision
        var info = dolbyVision.flatMap { FragmentedMP4.dolbyVisionInfo($0.record) }
        var convert = false
        let fps = 1e9 / Double(frameDuration)
        if info == nil || info?.profile == 7, rpuProfile == 7 || rpuProfile == 8 {
            convert = rpuProfile == 7
            let level = info?.level ?? DolbyVisionRPU.level(width: track.width, height: track.height, fps: fps)
            let compatibility = transfer == 18 ? 4 : 1
            dolbyVision = DolbyVisionConfig(boxType: "dvvC", record: DolbyVisionRPU.configRecord(
                profile: 8, level: level, compatibility: compatibility))
            info = (8, level, compatibility)
        } else if let current = info, current.profile != 5 && current.profile != 8 {
            dolbyVision = nil
            info = nil
        }
        let strip = track.dolbyVision != nil && dolbyVision == nil

        var plain: CMVideoFormatDescription?
        let hdrTransfer: Int? = transfer == 16 || transfer == 18 ? transfer : (info != nil && info?.profile != 5 ? 16 : nil)
        let format: CMVideoFormatDescription?
        if let dolbyVision, let info {
            var atoms: [String: Data] = ["hvcC": Data(hvcC)]
            atoms[dolbyVision.boxType] = Data(dolbyVision.record)
            format = videoFormat(fourCC("dvh1"), track, atoms: atoms, transfer: info.profile == 5 ? nil : hdrTransfer)
            if info.profile != 5 {
                plain = videoFormat(fourCC("hvc1"), track, atoms: ["hvcC": Data(hvcC)], transfer: hdrTransfer)
            }
            features.append(convert ? "Dolby Vision (converted from Blu-ray profile 7)" : "Dolby Vision")
        } else {
            format = videoFormat(fourCC("hvc1"), track, atoms: ["hvcC": Data(hvcC)], transfer: hdrTransfer)
            if transfer == 16 || track.dolbyVision != nil {
                features.append(track.dolbyVision != nil ? "HDR10 (its Dolby Vision layer couldn't be read)" : "HDR10")
            } else if transfer == 18 {
                features.append("HLG")
            }
        }
        guard let format else { throw RemuxError.malformed("HEVC configuration") }
        return (EngineVideo(trackNumber: track.number, width: track.width, height: track.height,
                            frameDurationNs: frameDuration, lengthSize: lengthSize, format: format, plainFormat: plain,
                            isDolbyVision: info != nil, convertDolbyVision: convert, stripDolbyVision: strip), features)
    }

    static func fourCC(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    private static func videoFormat(_ codec: FourCharCode, _ track: MKVTrack, atoms: [String: Data],
                                    transfer: Int?) -> CMVideoFormatDescription? {
        var extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: atoms,
        ]
        if let transfer, transfer == 16 || transfer == 18 {
            extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
            extensions[kCMFormatDescriptionExtension_TransferFunction as String] = transfer == 16
                ? kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
                : kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
            extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: codec,
                                                    width: Int32(track.width), height: Int32(track.height),
                                                    extensions: extensions as CFDictionary,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    // MARK: Audio

    static func audioRank(_ t: MKVTrack) -> Int? {
        guard !t.hasContentEncoding else { return nil }
        switch t.codecID {
        case "A_EAC3": return 0
        case "A_AC3": return 1
        case let id where id.hasPrefix("A_AAC"): return 2
        case "A_TRUEHD", "A_MLP": return SoftAudioDecoder.isAvailable ? 3 : nil
        case let id where id.hasPrefix("A_DTS"): return SoftAudioDecoder.isAvailable ? 4 : nil
        default: return nil
        }
    }

    static func makeAudio(track: MKVTrack, firstFrame: Data?) -> EngineAudio? {
        if SoftAudioDecoder.canDecode(track.codecID) { return makeDecodedAudio(track: track, firstFrame: firstFrame) }
        guard let config = RemuxAudioConfig.make(track: track, firstFrame: firstFrame) else { return nil }
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = Float64(config.sampleRate)
        asbd.mChannelsPerFrame = UInt32(max(1, config.channels))
        var cookie: [UInt8] = []
        switch config.codec {
        case .eac3:
            asbd.mFormatID = kAudioFormatEnhancedAC3
            asbd.mFramesPerPacket = UInt32(max(256, config.samplesPerFrame))
        case .ac3:
            asbd.mFormatID = kAudioFormatAC3
            asbd.mFramesPerPacket = 1536
        case .aac:
            asbd.mFormatID = kAudioFormatMPEG4AAC
            asbd.mFramesPerPacket = 1024
            // The ES descriptor from the esds box (after its version and flags).
            cookie = Array(config.configBox.payload.dropFirst(4))
        }
        var description: CMAudioFormatDescription?
        let status: OSStatus = cookie.withUnsafeBytes { raw in
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: cookie.count, magicCookie: cookie.isEmpty ? nil : raw.baseAddress,
                                           extensions: nil, formatDescriptionOut: &description)
        }
        guard status == noErr, let description else { return nil }
        return EngineAudio(track: track, config: config, format: description, decoder: nil,
                           sampleRate: config.sampleRate, channels: config.channels)
    }

    /// TrueHD / DTS: the first frame is decoded to learn the real channel layout and rate.
    private static func makeDecodedAudio(track: MKVTrack, firstFrame: Data?) -> EngineAudio? {
        var channels = max(1, min(8, track.channels))
        var rate = Int(track.sampleRate > 0 ? track.sampleRate : 48_000)
        var mask: UInt64 = 0
        if let firstFrame, let probe = SoftAudioDecoder(codecID: track.codecID, codecPrivate: track.codecPrivate),
           // DTS frames are only passed on once the next one starts: give it the frame twice.
           let out = probe.decode(firstFrame) ?? probe.decode(firstFrame) {
            channels = out.channels
            rate = out.sampleRate
            mask = out.mask
        }
        guard let decoder = SoftAudioDecoder(codecID: track.codecID, codecPrivate: track.codecPrivate),
              let format = SoftAudioDecoder.pcmFormat(channels: channels, sampleRate: rate, mask: mask) else { return nil }
        return EngineAudio(track: track, config: nil, format: format, decoder: decoder, sampleRate: rate, channels: channels)
    }

    // MARK: MP4

    /// The MP4's tracks described the way the MKV reader describes them.
    private static func mp4Header(_ tracks: [MP4Track], durationNs: Int64) -> MKVHeader {
        var header = MKVHeader()
        header.timestampScale = 1
        header.durationNs = durationNs
        for t in tracks where !t.samples.isEmpty && (t.handler == "vide" || t.handler == "soun") {
            var m = MKVTrack()
            m.number = t.id
            m.language = t.language
            m.name = t.name
            m.defaultDurationNs = UInt64(max(0, t.defaultDurationNs))
            if t.handler == "vide" {
                m.kind = .video
                m.width = t.width
                m.height = t.height
                switch t.entryType {
                case "hvc1", "hev1", "dvh1", "dvhe":
                    m.codecID = "V_MPEGH/ISO/HEVC"
                    m.codecPrivate = t.entryBoxes["hvcC"] ?? []
                case "avc1", "avc3":
                    m.codecID = "V_MPEG4/ISO/AVC"
                    m.codecPrivate = t.entryBoxes["avcC"] ?? []
                case "av01":
                    m.codecID = "V_AV1"
                    m.codecPrivate = t.entryBoxes["av1C"] ?? []
                default:
                    m.codecID = "V_MP4/" + t.entryType
                }
                if let record = t.entryBoxes["dvvC"] ?? t.entryBoxes["dvcC"] ?? t.entryBoxes["dvwC"], record.count >= 5 {
                    let type = t.entryBoxes["dvvC"] != nil ? "dvvC" : t.entryBoxes["dvcC"] != nil ? "dvcC" : "dvwC"
                    m.dolbyVision = DolbyVisionConfig(boxType: type, record: record)
                }
                // colr "nclx"/"nclc": primaries, transfer, matrix.
                if let colr = t.entryBoxes["colr"], colr.count >= 10 {
                    let kind = String(decoding: colr[0 ..< 4], as: UTF8.self)
                    if kind == "nclx" || kind == "nclc" { m.transfer = UInt64(MP4Reader.be16(colr, 6)) }
                }
            } else {
                m.kind = .audio
                m.channels = max(1, t.channels)
                m.sampleRate = t.sampleRate
                switch t.entryType {
                case "ec-3": m.codecID = "A_EAC3"
                case "mlpa": m.codecID = "A_TRUEHD"
                case "dtsl": m.codecID = "A_DTS/LOSSLESS"
                case "dtsc", "dtsh", "dtse", "dtsx", "dts-": m.codecID = "A_DTS"
                case "ac-3": m.codecID = "A_AC3"
                case "mp4a":
                    m.codecID = "A_AAC"
                    m.codecPrivate = t.entryBoxes["esds"].flatMap { MP4Reader.audioSpecificConfig(esds: $0) } ?? []
                default: m.codecID = "A_MP4/" + t.entryType
                }
            }
            header.tracks.append(m)
        }
        return header
    }

    /// Splits an MP4 into reads of about four seconds, each starting at a video keyframe.
    private static func makeMP4Chunks(_ tracks: [MP4Track], videoTrack: UInt64) -> [Chunk] {
        guard let video = tracks.first(where: { $0.id == videoTrack })?.samples, !video.isEmpty else { return [] }
        var starts = [0]
        var chunkStart = video[0].ptsNs
        for i in 1 ..< max(1, video.count) where video[i].keyframe && video[i].ptsNs - chunkStart >= 4_000_000_000 {
            starts.append(i)
            chunkStart = video[i].ptsNs
        }
        let boundaries = starts.map { video[$0].ptsNs }
        var buckets = [[MP4Sample]](repeating: [], count: starts.count)
        for (c, start) in starts.enumerated() {
            let end = c + 1 < starts.count ? starts[c + 1] : video.count
            buckets[c].append(contentsOf: video[start ..< end])
        }
        for track in tracks where track.id != videoTrack && track.handler == "soun" {
            var c = 0
            for sample in track.samples {
                while c + 1 < boundaries.count && sample.ptsNs >= boundaries[c + 1] { c += 1 }
                buckets[c].append(sample)
            }
        }
        var chunks: [Chunk] = []
        for (c, bucket) in buckets.enumerated() {
            let sorted = bucket.sorted { $0.offset < $1.offset }
            // Neighbouring samples are read together; tracks stored far apart get their own reads.
            var ranges: [Range<Int64>] = []
            for s in sorted {
                let end = s.offset + Int64(s.size)
                if let last = ranges.last, s.offset >= last.lowerBound, s.offset - last.upperBound < 1 << 20 {
                    ranges[ranges.count - 1] = last.lowerBound ..< max(last.upperBound, end)
                } else {
                    ranges.append(s.offset ..< end)
                }
            }
            guard !ranges.isEmpty else { continue }
            chunks.append(Chunk(ranges: ranges, startNs: c == 0 ? min(0, boundaries[0]) : boundaries[c], samples: sorted))
        }
        return chunks
    }

    // MARK: Chunks

    /// Groups the seek index into reads of about four seconds.
    private static func makeChunks(_ header: MKVHeader) -> [Chunk] {
        let cues = header.cues
        var chunks: [Chunk] = []
        var i = 0
        while i < cues.count {
            var j = i + 1
            while j < cues.count && Double(cues[j].timeNs - cues[i].timeNs) / 1e9 < 4 { j += 1 }
            let end = j < cues.count ? cues[j].clusterPosition : header.clustersEnd
            if end > cues[i].clusterPosition {
                chunks.append(Chunk(ranges: [cues[i].clusterPosition ..< end], startNs: cues[i].timeNs))
            }
            i = j
        }
        return chunks
    }
}
