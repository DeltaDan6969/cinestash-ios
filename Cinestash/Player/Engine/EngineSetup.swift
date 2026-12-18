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
    let config: RemuxAudioConfig
    let format: CMAudioFormatDescription
    var isAtmos: Bool { config.isAtmos }
}

/// Everything decided when a file is opened.
struct EngineSetup: @unchecked Sendable {
    struct Chunk {
        let byteRange: Range<Int64>
        let startNs: Int64
    }

    let source: RemuxByteSource
    let header: MKVHeader
    let video: EngineVideo
    let playableAudio: [MKVTrack]
    let initialAudio: EngineAudio?
    let chunks: [Chunk]
    let features: [String]

    static let videoCodecs: Set<String> = ["V_MPEGH/ISO/HEVC", "V_MPEG4/ISO/AVC", "V_AV1"]

    static func make(source: RemuxByteSource, cacheKey: String, log: EngineLog) async throws -> EngineSetup {
        let cached = RemuxCache.load(cacheKey, size: source.size)
        let header: MKVHeader
        if let cached {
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

        let chunks = makeChunks(header)
        guard !chunks.isEmpty else { throw RemuxError.unsupported("empty seek index") }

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
        for chunk in chunks.prefix(3) where (chosen != nil && firstAudio == nil) || rpuProfile == nil {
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
        RemuxCache.save(entry, key: cacheKey, size: source.size)

        let (video, features) = try makeVideo(videoTrack, lengthSize: lengthSize, rpuProfile: rpuProfile ?? 0)
        let dv = videoTrack.dolbyVision.flatMap { FragmentedMP4.dolbyVisionInfo($0.record) }
        log.add("Video: \(videoTrack.codecID) \(videoTrack.width)×\(videoTrack.height), transfer \(videoTrack.transfer), "
                + "header DV profile \(dv.map { String($0.profile) } ?? "none"), stream DV profile \(rpuProfile ?? 0)")
        log.add("Decoding as: " + (features.isEmpty ? "SDR" : features.joined(separator: ", "))
                + (video.convertDolbyVision ? " · converting 7→8.1" : "") + (video.stripDolbyVision ? " · DV data removed" : ""))
        if let audio = initialAudio {
            log.add("Audio: \(audio.track.codecID) \(audio.config.sampleRate) Hz, \(audio.config.channels) ch"
                    + (audio.isAtmos ? ", Atmos" : "") + ", \(audio.config.samplesPerFrame) samples/frame")
        } else {
            log.add("Audio: none")
        }
        log.add("\(chunks.count) parts of about 4 s; " + String(format: "average %.0f Mbit/s",
                Double(source.size) * 8 / max(1, Double(header.durationNs) / 1e9) / 1e6))
        return EngineSetup(source: source, header: header, video: video, playableAudio: playable,
                           initialAudio: initialAudio, chunks: chunks, features: features)
    }

    /// Sets up another audio track (picked in the player).
    func audioSetup(for track: MKVTrack) async -> EngineAudio? {
        var firstFrame: Data?
        if track.codecID == "A_EAC3" || track.codecID == "A_AC3" {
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
        default: return nil
        }
    }

    static func makeAudio(track: MKVTrack, firstFrame: Data?) -> EngineAudio? {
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
        return EngineAudio(track: track, config: config, format: description)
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
                chunks.append(Chunk(byteRange: cues[i].clusterPosition ..< end, startNs: cues[i].timeNs))
            }
            i = j
        }
        return chunks
    }
}
