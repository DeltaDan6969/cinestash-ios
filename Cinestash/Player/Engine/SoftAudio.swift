import Foundation
import AudioToolbox
import CoreMedia

/// TrueHD and DTS decoding in software, through FFAudio.framework (FFmpeg's decoders, built by
/// scripts/build-ffaudio.sh). The framework is loaded at runtime: builds without it simply
/// can't play those soundtracks in Cinestash Player.
final class SoftAudioDecoder: @unchecked Sendable {
    enum Kind: Int32 {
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

    private typealias OpenFn = @convention(c) (Int32, UnsafePointer<UInt8>?, Int32) -> UnsafeMutableRawPointer?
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

    private static let library: Library? = {
        guard let folder = Bundle.main.privateFrameworksPath else { return nil }
        let path = folder + "/FFAudio.framework/FFAudio"
        guard FileManager.default.fileExists(atPath: path), let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL) else { return nil }
        guard let open = dlsym(handle, "ffa_open"), let decode = dlsym(handle, "ffa_decode"),
              let flush = dlsym(handle, "ffa_flush"), let close = dlsym(handle, "ffa_close") else { return nil }
        return Library(open: unsafeBitCast(open, to: OpenFn.self), decode: unsafeBitCast(decode, to: DecodeFn.self),
                       flush: unsafeBitCast(flush, to: HandleFn.self), close: unsafeBitCast(close, to: HandleFn.self))
    }()

    /// True when this build includes the TrueHD/DTS decoders.
    static var isAvailable: Bool { library != nil }

    static func canDecode(_ codecID: String) -> Bool { isAvailable && Kind(codecID: codecID) != nil }

    /// Up to a second of 8-channel 192 kHz audio per call.
    private static let capacity = 192_000
    private let lib: Library
    private let handle: UnsafeMutableRawPointer
    private let buffer: UnsafeMutablePointer<Float>
    private let lock = NSLock()
    let kind: Kind

    init?(codecID: String, codecPrivate: [UInt8]) {
        guard let lib = Self.library, let kind = Kind(codecID: codecID) else { return nil }
        let handle: UnsafeMutableRawPointer? = codecPrivate.withUnsafeBufferPointer {
            lib.open(kind.rawValue, $0.baseAddress, Int32($0.count))
        }
        guard let handle else { return nil }
        self.lib = lib
        self.handle = handle
        self.kind = kind
        buffer = .allocate(capacity: Self.capacity * 8)
    }

    deinit {
        lib.close(handle)
        buffer.deallocate()
    }

    /// Decodes a frame (or several) of the stream. Nil while waiting for a sync point.
    func decode(_ data: Data) -> Output? {
        lock.lock()
        defer { lock.unlock() }
        var channels: Int32 = 0, rate: Int32 = 0, mask: UInt64 = 0
        let frames: Int32 = data.withUnsafeBytes { raw in
            lib.decode(handle, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count),
                       buffer, Int32(Self.capacity), &channels, &rate, &mask)
        }
        guard frames > 0, channels > 0, channels <= 8, rate > 0 else { return nil }
        let pcm = Data(bytes: buffer, count: Int(frames) * Int(channels) * MemoryLayout<Float>.size)
        return Output(pcm: pcm, frames: Int(frames), channels: Int(channels), sampleRate: Int(rate), mask: mask)
    }

    /// Forgets buffered data (after a seek).
    func flush() {
        lock.lock()
        lib.flush(handle)
        lock.unlock()
    }

    /// 16-bit PCM in the given channel arrangement (the most widely accepted form).
    static func pcmFormat(channels: Int, sampleRate: Int, mask: UInt64) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var layout = AudioChannelLayout()
        switch channels {
        case 1: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        case 2: layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        // FFmpeg's order: L R C LFE then surrounds (side or back).
        case 6: layout.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
        case 8: layout.mChannelLayoutTag = kAudioChannelLayoutTag_WAVE_7_1
        default: layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
        }
        _ = mask
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
                                                    layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout,
                                                    magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                    formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// Float samples to 16-bit, and the loudest sample (0…1) for the log.
    static func int16(_ pcm: Data) -> (data: Data, peak: Float) {
        let count = pcm.count / 4
        var out = [Int16](repeating: 0, count: count)
        var peak: Float = 0
        pcm.withUnsafeBytes { raw in
            let input = raw.bindMemory(to: Float.self)
            for i in 0 ..< count {
                let v = max(-1, min(1, input[i]))
                peak = max(peak, abs(v))
                out[i] = Int16(v * 32767)
            }
        }
        return (out.withUnsafeBufferPointer { Data(buffer: $0) }, peak)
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
                stereo[frame * 2] = max(-1, min(1, l))
                stereo[frame * 2 + 1] = max(-1, min(1, r))
            }
        }
        let pcm = stereo.withUnsafeBufferPointer { Data(buffer: $0) }
        return Output(pcm: pcm, frames: out.frames, channels: 2, sampleRate: out.sampleRate, mask: 0x3)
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
