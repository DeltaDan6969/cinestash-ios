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
    /// Codecs Apple's decoder doesn't take (MPEG-2, VC-1, VP9, DivX…): decoded by FFmpeg instead,
    /// and `format` is only a placeholder.
    var soft: SoftVideoSpec? = nil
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
        case "FF/truehd": return "Dolby TrueHD " + SoftAudioDecoder.channelName(channels)
        case "FF/dca": return "DTS " + SoftAudioDecoder.channelName(channels)
        default:
            if let name = decoder?.codecLabel { return name + " " + SoftAudioDecoder.channelName(channels) }
            return isAtmos ? "Dolby Atmos" : track.codecID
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
    /// Other containers: read through FFmpeg packet by packet (there are no `chunks`).
    var demuxer: FFDemuxer? = nil
    /// Other containers: each audio track's first packet.
    var firstFrames: [UInt64: Data] = [:]
    /// MP4 only: the samples of a QuickTime chapter track (each holds one chapter's name).
    var chapterSamples: [MP4Sample] = []

    static let videoCodecs: Set<String> = ["V_MPEGH/ISO/HEVC", "V_MPEG4/ISO/AVC", "V_AV1"]

    static func make(source: RemuxByteSource, cacheKey: String, log: EngineLog) async throws -> EngineSetup {
        do {
            return try await makeNative(source: source, cacheKey: cacheKey, log: log)
        } catch let error as RemuxError {
            // Not MKV/MP4, or something the MKV/MP4 reading can't handle: let FFmpeg read it.
            if case .badResponse = error { throw error }
            guard FFDemuxer.isAvailable else { throw error }
            log.add("Reading with FFmpeg instead: \(error.localizedDescription)")
            do {
                return try await makeWithFFmpeg(source: source, log: log)
            } catch {
                log.add("FFmpeg: \(error.localizedDescription)")
                throw error
            }
        }
    }

    private static func makeNative(source: RemuxByteSource, cacheKey: String, log: EngineLog) async throws -> EngineSetup {
        let head = try await source.read(0 ..< min(source.size, 16))
        var mp4Tracks: [MP4Track]?
        var mp4Duration: Int64 = 0
        var mp4Chapters: [MKVChapter] = []
        var chapterSamples: [MP4Sample] = []
        if MP4Reader.looksLikeMP4(head) {
            let began = Date()
            let movie = try await MP4Reader.read(source, cacheKey: cacheKey)
            mp4Tracks = movie.tracks
            mp4Duration = movie.durationNs
            mp4Chapters = movie.chapters
            chapterSamples = movie.chapterSamples
            log.add(String(format: "MP4: read sample tables in %.2f s (%ld samples)", Date().timeIntervalSince(began),
                           movie.tracks.reduce(0) { $0 + $1.samples.count }))
        }
        let cached = mp4Tracks == nil ? RemuxCache.load(cacheKey, size: source.size) : nil
        let header: MKVHeader
        if let mp4Tracks {
            var mp4 = mp4Header(mp4Tracks, durationNs: mp4Duration)
            if !mp4Chapters.isEmpty { mp4.chapters = mp4Chapters }
            header = mp4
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
        let nativeVideo = videoCodecs.contains(videoTrack.codecID) && !videoTrack.codecPrivate.isEmpty && !videoTrack.hasContentEncoding
        guard nativeVideo || (SoftVideoDecoder.isAvailable && SoftVideoSpec.make(for: videoTrack) != nil) else {
            throw RemuxError.unsupported("video codec \(videoTrack.codecID)")
        }
        guard videoTrack.framesReadable else { throw RemuxError.unsupported("encrypted video track") }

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
        let isHEVC = nativeVideo && videoTrack.codecID == "V_MPEGH/ISO/HEVC"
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
            if !isHEVC { rpuProfile = 0 }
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
            if let chosen, firstAudio == nil {
                firstAudio = frames.first { $0.track == chosen.number }.map { chosen.decodedFrame($0.data) }
            }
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

        var (video, features) = nativeVideo
            ? try makeVideo(videoTrack, lengthSize: lengthSize, rpuProfile: rpuProfile ?? 0)
            : try makeSoftVideo(videoTrack)
        // Some versions of a codec (10-bit H.264, for one) are beyond Apple's decoder: use FFmpeg from the start.
        if nativeVideo, !video.isDolbyVision, SoftVideoDecoder.isAvailable, AppleVideoSupport.refuses(videoTrack, format: video.format),
           let (software, softFeatures) = try? makeSoftVideo(videoTrack, softwareOnly: true) {
            log.add("Apple's decoder doesn't take this kind of \(software.soft?.label ?? "video")")
            video = software
            if features.isEmpty { features = softFeatures }
        }
        let dv = videoTrack.dolbyVision.flatMap { FragmentedMP4.dolbyVisionInfo($0.record) }
        log.add("Video: \(videoTrack.codecID) \(videoTrack.width)×\(videoTrack.height), transfer \(videoTrack.transfer), "
                + "header DV profile \(dv.map { String($0.profile) } ?? "none"), stream DV profile \(rpuProfile ?? 0)")
        if let soft = video.soft { log.add("Video decoded by FFmpeg: \(soft.label) (\(soft.name))") }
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
        var setup = EngineSetup(source: source, header: header, video: video, playableAudio: playable,
                                initialAudio: initialAudio, chunks: chunks, features: features, firstSamples: firstSamples)
        setup.chapterSamples = chapterSamples
        return setup
    }

    /// Sets up another audio track (picked in the player).
    func audioSetup(for track: MKVTrack) async -> EngineAudio? {
        var firstFrame: Data? = firstFrames[track.number]
        if firstFrame != nil {
        } else if let first = firstSamples[track.number] {
            firstFrame = try? await source.read(first.offset ..< first.offset + Int64(first.size))
        } else if track.codecID == "A_EAC3" || track.codecID == "A_AC3" || SoftAudioDecoder.canDecode(track) {
            for chunk in chunks.prefix(3) where firstFrame == nil {
                let range = chunk.byteRange.lowerBound ..< min(chunk.byteRange.upperBound, chunk.byteRange.lowerBound + (4 << 20))
                guard let data = try? await source.read(range) else { return nil }
                firstFrame = MatroskaReader.frames(in: data, scale: header.timestampScale, tracks: [track.number]).first
                    .map { track.decodedFrame($0.data) }
            }
        }
        return Self.makeAudio(track: track, firstFrame: firstFrame)
    }

    // MARK: Video

    /// FFmpeg's decoder for a video Apple's decoder has just refused; nil when there isn't one.
    var softwareFallback: SoftVideoSpec? {
        guard SoftVideoDecoder.isAvailable, let track = header.tracks.first(where: { $0.number == video.trackNumber }),
              var spec = SoftVideoSpec.make(for: track) else { return nil }
        spec.softwareOnly = true
        return spec
    }

    /// Video decoded by FFmpeg (VideoToolbox where it can, otherwise in software).
    private static func makeSoftVideo(_ track: MKVTrack, softwareOnly: Bool = false) throws -> (EngineVideo, [String]) {
        guard var spec = SoftVideoSpec.make(for: track) else { throw RemuxError.unsupported("video codec \(track.codecID)") }
        spec.softwareOnly = softwareOnly
        var placeholder: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       width: Int32(max(16, track.width)), height: Int32(max(16, track.height)),
                                       extensions: nil, formatDescriptionOut: &placeholder)
        guard let placeholder else { throw RemuxError.malformed("video size") }
        var features: [String] = []
        if track.transfer == 16 { features.append("HDR10") } else if track.transfer == 18 { features.append("HLG") }
        let frameDuration = track.defaultDurationNs > 0 ? Int64(track.defaultDurationNs) : 41_708_333
        return (EngineVideo(trackNumber: track.number, width: track.width, height: track.height, frameDurationNs: frameDuration,
                            lengthSize: 0, format: placeholder, plainFormat: nil, isDolbyVision: false,
                            convertDolbyVision: false, stripDolbyVision: false, soft: spec), features)
    }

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
        guard t.framesReadable else { return nil }
        switch t.codecID {
        case "A_EAC3": return 0
        case "A_AC3": return 1
        case let id where id.hasPrefix("A_AAC"): return 2
        case "A_TRUEHD", "A_MLP": return SoftAudioDecoder.isAvailable ? 3 : nil
        case let id where id.hasPrefix("A_DTS"): return SoftAudioDecoder.isAvailable ? 4 : nil
        default: return SoftAudioDecoder.canDecode(t) ? 5 : nil
        }
    }

    static func makeAudio(track: MKVTrack, firstFrame: Data?) -> EngineAudio? {
        if SoftAudioDecoder.canDecode(track) { return makeDecodedAudio(track: track, firstFrame: firstFrame) }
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

    /// TrueHD, DTS, FLAC, Opus…: the first frame is decoded to learn the real channel layout and rate.
    private static func makeDecodedAudio(track: MKVTrack, firstFrame: Data?) -> EngineAudio? {
        var channels = max(1, min(8, track.channels))
        var rate = Int(track.sampleRate > 0 ? track.sampleRate : 48_000)
        var mask: UInt64 = 0
        if let firstFrame, let probe = SoftAudioDecoder.make(for: track),
           // DTS frames are only passed on once the next one starts: give it the frame twice.
           let out = probe.decode(firstFrame) ?? probe.decode(firstFrame) {
            channels = out.channels
            rate = out.sampleRate
            mask = out.mask
        }
        guard let decoder = SoftAudioDecoder.make(for: track),
              let format = SoftAudioDecoder.pcmFormat(channels: channels, sampleRate: rate, mask: mask) else { return nil }
        return EngineAudio(track: track, config: nil, format: format, decoder: decoder, sampleRate: rate, channels: channels)
    }

    // MARK: Other containers

    /// FFmpeg's codec names that aren't also its decoders' names.
    private static func decoderName(_ codec: String) -> String {
        switch codec {
        case "dts": return "dca"
        case "flv1": return "flv"
        case "mp3": return "mp3float"
        case "mp2": return "mp2float"
        default: return codec
        }
    }

    /// AVI, MPEG-TS/M2TS, MPEG-PS/VOB, WMV/ASF, FLV, Ogg, WebM… read through FFmpeg.
    private static func makeWithFFmpeg(source: RemuxByteSource, log: EngineLog) async throws -> EngineSetup {
        let began = Date()
        let demuxer = try await FFDemuxer.open(source)
        log.add(String(format: "FFmpeg opened it as %@ in %.2f s (%ld streams)", demuxer.format,
                       Date().timeIntervalSince(began), demuxer.streams.count))
        var header = MKVHeader()
        header.timestampScale = 1
        header.durationNs = demuxer.durationUs * 1000
        for s in demuxer.streams where s.kind >= 0 {
            var m = MKVTrack()
            m.number = UInt64(s.index + 1)
            m.language = s.language
            m.isDefault = s.isDefault
            m.codecPrivate = s.extra
            switch s.kind {
            case 0:
                m.kind = .video
                m.codecID = "FF/" + decoderName(s.codec)
                m.width = s.width
                m.height = s.height
                m.transfer = UInt64(max(0, s.transfer))
                m.defaultDurationNs = UInt64(max(0, s.frameUs) * 1000)
            case 1:
                m.kind = .audio
                // Dolby Digital (Plus) goes to Apple's decoder, so Atmos still works; the rest is decoded here.
                switch s.codec {
                case "eac3": m.codecID = "A_EAC3"
                case "ac3": m.codecID = "A_AC3"
                default: m.codecID = "FF/" + decoderName(s.codec)
                }
                m.channels = s.channels
                m.sampleRate = Double(s.sampleRate)
                m.bitDepth = s.bits > 0 ? s.bits : nil
                m.blockAlign = s.blockAlign > 0 ? s.blockAlign : nil
            default:
                m.kind = .subtitle
                switch s.codec {
                case "subrip", "text": m.codecID = "S_TEXT/UTF8"
                case "ass", "ssa": m.codecID = "S_TEXT/ASS"
                case "webvtt": m.codecID = "S_TEXT/WEBVTT"
                case "hdmv_pgs_subtitle": m.codecID = "S_HDMV/PGS"
                case "dvd_subtitle": m.codecID = "S_VOBSUB"
                case "dvb_subtitle": m.codecID = "S_DVBSUB"
                default: continue
                }
            }
            header.tracks.append(m)
        }
        guard let videoTrack = header.tracks.first(where: { $0.kind == .video }) else {
            throw RemuxError.unsupported("no video track")
        }
        guard SoftVideoSpec.make(for: videoTrack) != nil, SoftVideoDecoder.isAvailable else {
            throw RemuxError.unsupported("video codec \(videoTrack.codecID)")
        }

        // Each audio track's first packet (to learn its layout), then back to the start.
        let audioNumbers = Set(header.tracks.filter { $0.kind == .audio }.map(\.number))
        var firstFrames: [UInt64: Data] = [:]
        var looked = 0
        var bytes = 0
        while firstFrames.count < audioNumbers.count && looked < 4000 && bytes < 48 << 20 {
            let (packets, ended, _) = await demuxer.read(200)
            for p in packets {
                looked += 1
                bytes += p.data.count
                let number = UInt64(p.stream + 1)
                if audioNumbers.contains(number) && firstFrames[number] == nil { firstFrames[number] = p.data }
            }
            if ended || packets.isEmpty { break }
        }
        await demuxer.seek(toNs: 0)

        var allAudio = header.tracks.filter { $0.kind == .audio }
        // Dolby Digital that Apple's decoder won't take is decoded by FFmpeg instead.
        for i in allAudio.indices where allAudio[i].codecID == "A_EAC3" || allAudio[i].codecID == "A_AC3" {
            if makeAudio(track: allAudio[i], firstFrame: firstFrames[allAudio[i].number]) == nil {
                allAudio[i].codecID = allAudio[i].codecID == "A_EAC3" ? "FF/eac3" : "FF/ac3"
                if let j = header.tracks.firstIndex(where: { $0.number == allAudio[i].number }) {
                    header.tracks[j].codecID = allAudio[i].codecID
                }
            }
        }
        let playable = allAudio.filter { audioRank($0) != nil }
        let chosen = playable.first { $0.isDefault } ?? playable.first
        var initialAudio: EngineAudio?
        if let chosen {
            initialAudio = makeAudio(track: chosen, firstFrame: firstFrames[chosen.number])
        }
        if !allAudio.isEmpty && initialAudio == nil {
            throw RemuxError.unsupported("audio format \(allAudio.first?.codecID ?? "")")
        }
        let (video, features) = try makeSoftVideo(videoTrack)
        log.add("Video: \(video.soft?.label ?? videoTrack.codecID) \(videoTrack.width)×\(videoTrack.height), transfer \(videoTrack.transfer)")
        if let audio = initialAudio {
            log.add("Audio: \(audio.track.codecID) \(audio.sampleRate) Hz, \(audio.channels) ch"
                    + (audio.decoder != nil ? ", decoded here (\(audio.label))" : ""))
        } else {
            log.add("Audio: none")
        }
        var setup = EngineSetup(source: source, header: header, video: video, playableAudio: playable,
                                initialAudio: initialAudio, chunks: [], features: features)
        setup.demuxer = demuxer
        setup.firstFrames = firstFrames
        return setup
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
                case "mp4v":
                    let esds = t.entryBoxes["esds"] ?? []
                    switch MP4Reader.objectType(esds: esds) ?? 0x20 {
                    case 0x60 ... 0x65: m.codecID = "V_MPEG2"
                    case 0x6A: m.codecID = "V_MPEG1"
                    default: m.codecID = "V_MPEG4/ISO/ASP"
                    }
                    m.codecPrivate = MP4Reader.audioSpecificConfig(esds: esds) ?? []
                case "vp09": m.codecID = "V_VP9"
                case "vp08": m.codecID = "V_VP8"
                case "jpeg", "mjpa", "mjpb": m.codecID = "V_MJPEG"
                case "mp2v", "m2v1", "xdv2", "xdvc", "xd54", "xd55", "xd5a", "xd5b", "xd5c", "xd5d", "xd5e", "xd5f":
                    m.codecID = "V_MPEG2"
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
                    let type = t.entryBoxes["esds"].flatMap { MP4Reader.objectType(esds: $0) }
                    if type == 0x6B || type == 0x69 {
                        m.codecID = "A_MPEG/L3"
                    } else {
                        m.codecID = "A_AAC"
                        m.codecPrivate = t.entryBoxes["esds"].flatMap { MP4Reader.audioSpecificConfig(esds: $0) } ?? []
                    }
                case ".mp3": m.codecID = "A_MPEG/L3"
                case "fLaC":
                    // dfLa: version and flags, then FLAC metadata blocks; FFmpeg takes "fLaC" + blocks.
                    m.codecID = "A_FLAC"
                    m.codecPrivate = Array("fLaC".utf8) + Array((t.entryBoxes["dfLa"] ?? []).dropFirst(4))
                case "Opus":
                    m.codecID = "A_OPUS"
                    m.codecPrivate = t.entryBoxes["dOps"].map { opusHead(dOps: $0) } ?? []
                case "alac":
                    m.codecID = "A_ALAC"
                    m.codecPrivate = Array((t.entryBoxes["alac"] ?? []).dropFirst(4))
                case "sowt", "twos", "in24", "in32", "fl32", "fl64", "raw ", "NONE":
                    // QuickTime PCM: big-endian unless "sowt" or an enda box says little.
                    let little = t.entryType == "sowt" || t.entryType == "raw " || (t.entryBoxes["enda"]?.last ?? 0) != 0
                    switch t.entryType {
                    case "in24": m.bitDepth = 24
                    case "in32", "fl32": m.bitDepth = 32
                    case "fl64": m.bitDepth = 64
                    case "raw ": m.bitDepth = 8
                    default: m.bitDepth = t.bits > 0 ? t.bits : 16
                    }
                    let float = t.entryType.hasPrefix("fl")
                    m.codecID = float ? (little ? "A_PCM/FLOAT/IEEE" : "A_PCM/FLOAT/IEEE/BIG")
                                      : (little ? "A_PCM/INT/LIT" : "A_PCM/INT/BIG")
                default: m.codecID = "A_MP4/" + t.entryType
                }
            }
            header.tracks.append(m)
        }
        return header
    }

    /// MP4's dOps box as the OpusHead packet FFmpeg's decoder takes (little-endian fields).
    static func opusHead(dOps d: [UInt8]) -> [UInt8] {
        guard d.count >= 11 else { return [] }
        var head = Array("OpusHead".utf8)
        head.append(1)                          // version
        head.append(d[1])                       // channels
        head += [d[3], d[2]]                    // pre-skip
        head += [d[7], d[6], d[5], d[4]]        // input sample rate
        head += [d[9], d[8]]                    // output gain
        head.append(d[10])                      // mapping family
        if d[10] != 0 { head += d.dropFirst(11) }
        return head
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
