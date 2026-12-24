import Foundation
import AudioToolbox
import AVFoundation
import CoreMedia

/// Sound decoded in software through FFAudio.framework (FFmpeg's decoders, built by
/// scripts/build-ffaudio.sh): TrueHD and DTS (with FFmpeg's parsers), and by name FLAC, Opus,
/// Vorbis, MP3, PCM, ALAC, WMA… The framework is loaded at runtime: builds without it simply
/// can't play those soundtracks in Cinestash Player.
final class SoftAudioDecoder: @unchecked Sendable {
    enum Kind: Int32 {
        /// Any other codec, decoded by FFmpeg name (FLAC, Opus, Vorbis, MP3, PCM, ALAC, WMA…).
        case other = 0
        case trueHD = 1, dts = 2, mlp = 3

        init?(codecID: String) {
            switch codecID {
            case "A_TRUEHD": self = .trueHD
            case "A_MLP": self = .mlp
            case let id where id.hasPrefix("A_DTS"): self = .dts
            default: return nil
            }
        }
    }

    struct Output {
        let pcm: Data          // interleaved Float32
        let frames: Int
        let channels: Int
        let sampleRate: Int
        /// WAVE / CoreAudio channel bits; 0 if unknown.
        let mask: UInt64
    }

    /// A codec opened by FFmpeg name.
    struct Codec {
        let name: String
        let extra: [UInt8]
        let sampleRate: Int
        let channels: Int
        let bits: Int
        let blockAlign: Int
        /// For the badge and details, e.g. "FLAC".
        let label: String
    }

    private typealias OpenFn = @convention(c) (Int32, UnsafePointer<UInt8>?, Int32) -> UnsafeMutableRawPointer?
    private typealias OpenCodecFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<UInt8>?, Int32, Int32, Int32,
                                                    Int32, Int32) -> UnsafeMutableRawPointer?
    private typealias DecodeFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32,
                                                 UnsafeMutablePointer<Float>?, Int32, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<UInt64>?) -> Int32
    private typealias HandleFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

    private struct Library {
        let open: OpenFn
        let decode: DecodeFn
        let flush: HandleFn
        let close: HandleFn
    }

    private struct CodecLibrary {
        let open: OpenCodecFn
        let decode: DecodeFn
        let flush: HandleFn
        let close: HandleFn
    }

    private static let library: Library? = {
        guard let open = FFKit.symbol("ffa_open", OpenFn.self), let decode = FFKit.symbol("ffa_decode", DecodeFn.self),
              let flush = FFKit.symbol("ffa_flush", HandleFn.self), let close = FFKit.symbol("ffa_close", HandleFn.self)
        else { return nil }
        return Library(open: open, decode: decode, flush: flush, close: close)
    }()

    private static let codecLibrary: CodecLibrary? = {
        guard let open = FFKit.symbol("ffa_open_codec", OpenCodecFn.self),
              let decode = FFKit.symbol("ffa_decode_codec", DecodeFn.self),
              let flush = FFKit.symbol("ffa_flush_codec", HandleFn.self),
              let close = FFKit.symbol("ffa_close_codec", HandleFn.self) else { return nil }
        return CodecLibrary(open: open, decode: decode, flush: flush, close: close)
    }()

    /// True when this build includes the TrueHD/DTS decoders.
    static var isAvailable: Bool { library != nil }

    /// True when this track's sound is decoded here (rather than by Apple's decoder).
    static func canDecode(_ track: MKVTrack) -> Bool {
        if Kind(codecID: track.codecID) != nil { return isAvailable }
        return codecLibrary != nil && (codec(for: track) != nil || surroundCodec(for: track) != nil)
    }

    /// Dolby Digital (Plus) surround heard on the iPhone's own speaker or wired headphones is decoded
    /// here, so it gets the same fold-down to stereo and peak limiting as DTS. Apple's decoder let loud
    /// scenes go past full scale there (crackling). AirPlay, Bluetooth and AirPods keep Apple's decoder,
    /// for surround on the TV and spatial audio.
    static func surroundCodec(for t: MKVTrack) -> Codec? {
        guard t.channels > 2, ["A_AC3", "A_EAC3"].contains(t.codecID), playsOnDeviceOutput else { return nil }
        let rate = Int(t.sampleRate > 0 ? t.sampleRate : 48_000)
        let name = t.codecID == "A_AC3" ? "ac3" : "eac3"
        return Codec(name: name, extra: t.codecPrivate, sampleRate: rate, channels: t.channels, bits: 0,
                     blockAlign: 0, label: label(forFFmpeg: name))
    }

    /// Sound is going to the built-in speaker, earpiece or wired headphones only.
    static var playsOnDeviceOutput: Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let local: Set<AVAudioSession.Port> = [.builtInSpeaker, .builtInReceiver, .headphones]
        return !outputs.isEmpty && outputs.allSatisfy { local.contains($0.portType) }
    }

    /// FFmpeg's decoder for codecs Apple can't play from an MKV/MP4 sample.
    static func codec(for t: MKVTrack) -> Codec? {
        let rate = Int(t.sampleRate > 0 ? t.sampleRate : 48_000)
        let channels = max(1, t.channels)
        let bits = t.bitDepth ?? 0
        func make(_ name: String, _ label: String, extra: [UInt8]? = nil, bits size: Int? = nil, align: Int? = nil) -> Codec {
            Codec(name: name, extra: extra ?? t.codecPrivate, sampleRate: rate, channels: channels, bits: size ?? bits,
                  blockAlign: align ?? t.blockAlign ?? 0, label: label)
        }
        func pcm(_ littleEndian: Bool, float: Bool) -> Codec? {
            let size = bits > 0 ? bits : (float ? 32 : 16)
            let order = littleEndian ? "le" : "be"
            if float { return make(size == 64 ? "pcm_f64" + order : "pcm_f32" + order, "PCM", bits: size) }
            switch size {
            case 8: return make("pcm_u8", "PCM", bits: 8)
            case 16: return make("pcm_s16" + order, "PCM", bits: 16)
            case 24: return make("pcm_s24" + order, "PCM", bits: 24)
            case 32: return make("pcm_s32" + order, "PCM", bits: 32)
            default: return nil
            }
        }
        switch t.codecID {
        case let id where id.hasPrefix("FF/"):
            let name = String(id.dropFirst(3))
            return make(name, label(forFFmpeg: name))
        case "A_FLAC": return make("flac", "FLAC")
        case "A_OPUS": return make("opus", "Opus")
        case "A_VORBIS": return make("vorbis", "Vorbis")
        case "A_MPEG/L3": return make("mp3float", "MP3")
        case "A_MPEG/L2": return make("mp2float", "MP2")
        case "A_MPEG/L1": return make("mp1", "MP1")
        case "A_PCM/INT/LIT": return pcm(true, float: false)
        case "A_PCM/INT/BIG": return pcm(false, float: false)
        case "A_PCM/FLOAT/IEEE": return pcm(true, float: true)
        case "A_PCM/FLOAT/IEEE/BIG": return pcm(false, float: true)
        case "A_ALAC":
            // FFmpeg wants the 'alac' atom: size, "alac", version and flags, then the config.
            var extra: [UInt8] = t.codecPrivate
            if !(extra.count >= 8 && extra[4] == 0x61 && extra[5] == 0x6C && extra[6] == 0x61 && extra[7] == 0x63) {
                let size = UInt32(12 + extra.count)
                extra = [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF),
                         0x61, 0x6C, 0x61, 0x63, 0, 0, 0, 0] + extra
            }
            return make("alac", "ALAC", extra: extra)
        case "A_MS/ACM":
            // A WAVEFORMATEX: format tag, channels, rate, …, block align at 12, bits at 14, extra after 18.
            let w = t.codecPrivate
            guard w.count >= 16 else { return nil }
            let tag = Int(w[0]) | Int(w[1]) << 8
            let align = Int(w[12]) | Int(w[13]) << 8
            let size = Int(w[14]) | Int(w[15]) << 8
            var extra: [UInt8] = []
            if w.count >= 18 {
                let extraSize = Int(w[16]) | Int(w[17]) << 8
                extra = Array(w[18 ..< min(w.count, 18 + extraSize)])
            }
            let name: String
            switch tag {
            case 0x0001, 0xFFFE:
                var copy = t
                copy.bitDepth = size
                copy.codecID = "A_PCM/INT/LIT"
                return codec(for: copy)
            case 0x0003: name = size == 64 ? "pcm_f64le" : "pcm_f32le"
            case 0x0050: name = "mp2float"
            case 0x0055: name = "mp3float"
            case 0x0160: name = "wmav1"
            case 0x0161: name = "wmav2"
            case 0x0162: name = "wmapro"
            case 0x2000: name = "ac3"
            case 0x00FF, 0x1610: name = "aac"
            default: return nil
            }
            return make(name, label(forFFmpeg: name), extra: extra, bits: size, align: align)
        default:
            return nil
        }
    }

    static func label(forFFmpeg name: String) -> String {
        switch name {
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorbis": return "Vorbis"
        case "mp3", "mp3float": return "MP3"
        case "mp2", "mp2float": return "MP2"
        case "mp1": return "MP1"
        case "alac": return "ALAC"
        case "aac", "aac_latm": return "AAC"
        case "ac3": return "Dolby Digital"
        case "eac3": return "Dolby Digital Plus"
        case "truehd": return "Dolby TrueHD"
        case "mlp": return "MLP"
        case "dca": return "DTS"
        case "wmav1", "wmav2": return "WMA"
        case "wmapro": return "WMA Pro"
        case let n where n.hasPrefix("pcm_"): return "PCM"
        default: return name.uppercased()
        }
    }

    /// Up to a second of 8-channel 192 kHz audio per call.
    private static let capacity = 192_000
    private let decodeFn: DecodeFn
    private let flushFn: HandleFn
    private let closeFn: HandleFn
    private let handle: UnsafeMutableRawPointer
    private let buffer: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    let kind: Kind
    /// For decoders opened by name: "FLAC", "Opus"…
    let codecLabel: String?

    init?(codecID: String, codecPrivate: [UInt8]) {
        guard let lib = Self.library, let kind = Kind(codecID: codecID) else { return nil }
        let handle: UnsafeMutableRawPointer? = codecPrivate.withUnsafeBufferPointer {
            lib.open(kind.rawValue, $0.baseAddress, Int32($0.count))
        }
        guard let handle else { return nil }
        self.handle = handle
        decodeFn = lib.decode
        flushFn = lib.flush
        closeFn = lib.close
        self.kind = kind
        codecLabel = nil
        buffer = .allocate(capacity: Self.capacity * 8)
    }

    init?(codec: Codec) {
        guard let lib = Self.codecLibrary else { return nil }
        let handle: UnsafeMutableRawPointer? = codec.extra.withUnsafeBufferPointer { extra in
            codec.name.withCString {
                lib.open($0, extra.baseAddress, Int32(extra.count), Int32(codec.sampleRate), Int32(codec.channels),
                         Int32(codec.bits), Int32(codec.blockAlign))
            }
        }
        guard let handle else { return nil }
        self.handle = handle
        decodeFn = lib.decode
        flushFn = lib.flush
        closeFn = lib.close
        kind = .other
        codecLabel = codec.label
        buffer = .allocate(capacity: Self.capacity * 8)
    }

    /// The right decoder for a track, if it's one decoded here.
    static func make(for track: MKVTrack) -> SoftAudioDecoder? {
        if Kind(codecID: track.codecID) != nil { return SoftAudioDecoder(codecID: track.codecID, codecPrivate: track.codecPrivate) }
        return (codec(for: track) ?? surroundCodec(for: track)).flatMap { SoftAudioDecoder(codec: $0) }
    }

    deinit {
        closeFn(handle)
        buffer.deallocate()
    }

    /// Decodes a frame (or several) of the stream. Nil while waiting for a sync point.
    func decode(_ data: Data) -> Output? {
        lock.lock()
        defer { lock.unlock() }
        var channels: Int32 = 0, rate: Int32 = 0, mask: UInt64 = 0
        let frames: Int32 = data.withUnsafeBytes { raw in
            decodeFn(handle, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count),
                       buffer, Int32(Self.capacity), &channels, &rate, &mask)
        }
        guard frames > 0, channels > 0, channels <= 8, rate > 0 else { return nil }
        let pcm = Data(bytes: buffer, count: Int(frames) * Int(channels) * MemoryLayout<Float>.size)
        return Output(pcm: pcm, frames: Int(frames), channels: Int(channels), sampleRate: Int(rate), mask: mask)
    }

    /// Forgets buffered data (after a seek).
    func flush() {
        lock.lock()
        flushFn(handle)
        lock.unlock()
    }

    /// Float32 PCM in the given channel arrangement.
    static func pcmFormat(channels: Int, sampleRate: Int, mask: UInt64) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var layout = AudioChannelLayout()
        // FFmpeg's channel bits and order are the same as CoreAudio's bitmap for the first 18 channels.
        if mask != 0, mask < (1 << 18), mask.nonzeroBitCount == channels {
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap
            layout.mChannelBitmap = AudioChannelBitmap(rawValue: UInt32(mask))
        } else {
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        }
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                    layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// Folds surround sound into stereo (for the built-in speakers and headphones): centre and
    /// surrounds at -3 dB, LFE left out, as most players do.
    static func downmixToStereo(_ out: Output) -> Output {
        let channels = out.channels
        guard channels > 2 else { return out }
        // Each input channel's share of left and right, from its WAVE channel bit (or its position).
        var left = [Float](repeating: 0, count: channels)
        var right = [Float](repeating: 0, count: channels)
        let fallback: [UInt64] = [0x1, 0x2, 0x4, 0x8, 0x10, 0x20, 0x200, 0x400]
        var bit: UInt64 = 1
        var index = 0
        while index < channels {
            let speaker: UInt64
            if out.mask != 0 && out.mask.nonzeroBitCount == channels {
                while out.mask & bit == 0 { bit <<= 1 }
                speaker = bit
                bit <<= 1
            } else {
                speaker = index < fallback.count ? fallback[index] : 0
            }
            switch speaker {
            case 0x1, 0x40: left[index] = 1                     // front left, front left of centre
            case 0x2, 0x80: right[index] = 1                    // front right, front right of centre
            case 0x4: left[index] = 0.7071; right[index] = 0.7071   // centre
            case 0x8: break                                     // LFE
            case 0x10, 0x200: left[index] = 0.7071              // back / side left
            case 0x20, 0x400: right[index] = 0.7071             // back / side right
            default: left[index] = 0.5; right[index] = 0.5
            }
            index += 1
        }
        // Adding the channels together can go past full scale; clipping that is heard as crackling.
        // Turn the mix down so it rarely does (about -3.5 dB from 5.1), and round off what's left
        // smoothly instead of cutting it flat.
        let sum = max(left.reduce(0, +), right.reduce(0, +))
        let gain: Float = sum > 0 ? min(1, 1.6 / sum) : 1
        for c in 0 ..< channels { left[c] *= gain; right[c] *= gain }
        var stereo = [Float](repeating: 0, count: out.frames * 2)
        out.pcm.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: Float.self)
            for frame in 0 ..< out.frames {
                var l: Float = 0, r: Float = 0
                let base = frame * channels
                for c in 0 ..< channels {
                    let v = input[base + c]
                    l += v * left[c]
                    r += v * right[c]
                }
                stereo[frame * 2] = softLimit(l)
                stereo[frame * 2 + 1] = softLimit(r)
            }
        }
        let pcm = stereo.withUnsafeBufferPointer { Data(buffer: $0) }
        return Output(pcm: pcm, frames: out.frames, channels: 2, sampleRate: out.sampleRate, mask: 0x3)
    }

    /// Decoders can put out peaks past full scale, which the speaker clips (crackling). Rounds
    /// them off smoothly; sound that stays below 0.8 is passed on untouched.
    static func limitPeaks(_ out: Output) -> Output {
        var loud = false
        out.pcm.withUnsafeBytes { raw in
            for v in raw.bindMemory(to: Float.self) where abs(v) > 0.8 { loud = true; break }
        }
        guard loud else { return out }
        var samples = [Float](repeating: 0, count: out.pcm.count / MemoryLayout<Float>.size)
        out.pcm.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: Float.self)
            for i in 0 ..< samples.count { samples[i] = softLimit(input[i]) }
        }
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        return Output(pcm: pcm, frames: out.frames, channels: out.channels, sampleRate: out.sampleRate, mask: out.mask)
    }

    /// Leaves sound up to 0.8 as it is and bends louder peaks smoothly towards 1, so they never clip.
    @inline(__always) static func softLimit(_ x: Float) -> Float {
        let a = abs(x)
        guard a > 0.8 else { return x }
        let over = (a - 0.8) / 0.2
        let y = 0.8 + 0.2 * (over / (1 + over))   // approaches 1, never reaches past it
        return x < 0 ? -y : y
    }

    static func channelName(_ channels: Int) -> String {
        switch channels {
        case 1: return "mono"
        case 2: return "stereo"
        case 6: return "5.1"
        case 7: return "6.1"
        case 8: return "7.1"
        default: return "\(channels) ch"
        }
    }
}

/// Night mode for decoded sound: dialogue (the centre channel) lifted, the bass channel turned
/// down, and a compressor that brings quiet parts up and loud ones down, so a film can be
/// watched at low volume without reaching for the remote.
final class NightProcessor: @unchecked Sendable {
    private var envelope: Float = 0
    private var gain: Float = 1
    private static let thresholdDB: Float = -30
    private static let ratio: Float = 3
    private static let makeupDB: Float = 9
    private static let ceiling: Float = 0.95

    func process(_ out: SoftAudioDecoder.Output) -> SoftAudioDecoder.Output {
        let channels = out.channels
        guard channels > 0, out.frames > 0 else { return out }
        // Per-channel weights from the speaker each channel feeds.
        var weights = [Float](repeating: 1, count: channels)
        let fallback: [UInt64] = channels == 6 ? [0x1, 0x2, 0x4, 0x8, 0x10, 0x20] : channels == 8
            ? [0x1, 0x2, 0x4, 0x8, 0x10, 0x20, 0x200, 0x400] : []
        var bit: UInt64 = 1
        for index in 0 ..< channels {
            var speaker: UInt64 = 0
            if out.mask != 0 && out.mask.nonzeroBitCount == channels {
                while out.mask & bit == 0 { bit <<= 1 }
                speaker = bit
                bit <<= 1
            } else if index < fallback.count {
                speaker = fallback[index]
            }
            if speaker == 0x4 { weights[index] = 1.41 }     // centre: dialogue, +3 dB
            if speaker == 0x8 { weights[index] = 0.5 }      // LFE: -6 dB
        }
        let rate = Float(max(1, out.sampleRate))
        let attack = expf(-1 / (0.005 * rate))
        let release = expf(-1 / (0.3 * rate))
        let smoothing = expf(-1 / (0.002 * rate))
        let makeup = powf(10, Self.makeupDB / 20)
        var samples = [Float](repeating: 0, count: out.frames * channels)
        out.pcm.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: Float.self)
            let count = min(input.count, samples.count)
            for i in 0 ..< count { samples[i] = input[i] * weights[i % channels] }
        }
        var env = envelope
        var g = gain
        for frame in 0 ..< out.frames {
            let base = frame * channels
            var peak: Float = 0
            for c in 0 ..< channels { peak = max(peak, abs(samples[base + c])) }
            env = peak > env ? attack * env + (1 - attack) * peak : release * env + (1 - release) * peak
            let level = 20 * log10f(max(env, 1e-6))
            let over = level - Self.thresholdDB
            var target = makeup * (over > 0 ? powf(10, -over * (1 - 1 / Self.ratio) / 20) : 1)
            // Never push the loudest part past the ceiling.
            if env * target > Self.ceiling { target = Self.ceiling / max(env, 1e-6) }
            g = smoothing * g + (1 - smoothing) * target
            for c in 0 ..< channels {
                let v = samples[base + c] * g
                samples[base + c] = max(-1, min(1, v))
            }
        }
        envelope = env
        gain = g
        let pcm = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        return SoftAudioDecoder.Output(pcm: pcm, frames: out.frames, channels: channels, sampleRate: out.sampleRate, mask: out.mask)
    }
}
