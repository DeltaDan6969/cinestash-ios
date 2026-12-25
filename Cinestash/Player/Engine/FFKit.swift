import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics

/// FFAudio.framework (FFmpeg, built by scripts/build-ffaudio.sh), loaded at runtime. Builds
/// without it play only what Apple's decoders handle.
enum FFKit {
    static let handle: UnsafeMutableRawPointer? = {
        guard let folder = Bundle.main.privateFrameworksPath else { return nil }
        let path = folder + "/FFAudio.framework/FFAudio"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return dlopen(path, RTLD_NOW | RTLD_LOCAL)
    }()

    static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    typealias HandleFn = @convention(c) (UnsafeMutableRawPointer?) -> Void

    /// FFmpeg's "unknown time".
    static let noTime = Int64.min

    /// FFmpeg colour codes → Core Video attachments.
    static func colorAttachments(primaries: Int32, transfer: Int32, matrix: Int32, height: Int) -> [CFString: CFString] {
        var result: [CFString: CFString] = [:]
        switch primaries {
        case 9: result[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_2020
        case 5: result[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_EBU_3213
        case 6, 7: result[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_SMPTE_C
        case 1: result[kCVImageBufferColorPrimariesKey] = kCVImageBufferColorPrimaries_ITU_R_709_2
        default:
            result[kCVImageBufferColorPrimariesKey] = height > 576 ? kCVImageBufferColorPrimaries_ITU_R_709_2
                                                                   : kCVImageBufferColorPrimaries_SMPTE_C
        }
        switch transfer {
        case 16: result[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case 18: result[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        default: result[kCVImageBufferTransferFunctionKey] = kCVImageBufferTransferFunction_ITU_R_709_2
        }
        switch matrix {
        case 9, 10: result[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        case 5, 6: result[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case 1: result[kCVImageBufferYCbCrMatrixKey] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        default:
            result[kCVImageBufferYCbCrMatrixKey] = height > 576 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2
                                                                : kCVImageBufferYCbCrMatrix_ITU_R_601_4
        }
        return result
    }
}

// MARK: - Video

/// What the software (or VideoToolbox-through-FFmpeg) video decoder needs.
struct SoftVideoSpec {
    /// FFmpeg decoder name: "mpeg2video", "vc1", "vp9", "mpeg4"…
    let name: String
    let extra: [UInt8]
    let fourCC: String?
    /// Shown in the details, e.g. "VC-1".
    let label: String
    /// Set when Apple's decoder has already refused this video, so asking it again through FFmpeg is pointless.
    var softwareOnly = false

    /// Video codecs Apple's decoder doesn't take directly, as FFmpeg names them.
    static func make(for track: MKVTrack) -> SoftVideoSpec? {
        let extra = track.codecPrivate
        func spec(_ name: String, _ label: String, extra custom: [UInt8]? = nil, fourCC: String? = nil) -> SoftVideoSpec {
            SoftVideoSpec(name: name, extra: custom ?? extra, fourCC: fourCC, label: label)
        }
        switch track.codecID {
        case let id where id.hasPrefix("FF/"):
            let name = String(id.dropFirst(3))
            return spec(name, label(forFFmpeg: name))
        case "V_MPEG2": return spec("mpeg2video", "MPEG-2")
        case "V_MPEG1": return spec("mpeg1video", "MPEG-1")
        case let id where id.hasPrefix("V_MPEG4/ISO/") && id != "V_MPEG4/ISO/AVC": return spec("mpeg4", "MPEG-4 Part 2")
        case "V_MPEG4/MS/V3": return spec("msmpeg4v3", "DivX 3")
        case "V_VP8": return spec("vp8", "VP8")
        case "V_VP9": return spec("vp9", "VP9")
        case "V_THEORA": return spec("theora", "Theora")
        case "V_MJPEG": return spec("mjpeg", "Motion JPEG")
        case "V_MPEGH/ISO/HEVC": return spec("hevc", "HEVC")
        case "V_MPEG4/ISO/AVC": return spec("h264", "H.264")
        case "V_MS/VFW/FOURCC":
            // A BITMAPINFOHEADER: the codec's four letters at 16, its own set-up data after 40 bytes.
            guard extra.count >= 40 else { return nil }
            let code = String(decoding: extra[16 ..< 20], as: UTF8.self)
            let rest = Array(extra[40...])
            guard let name = vfwCodec(code) else { return nil }
            return spec(name, label(forFFmpeg: name), extra: rest, fourCC: code)
        default:
            return nil
        }
    }

    static func vfwCodec(_ code: String) -> String? {
        switch code.uppercased() {
        case "WVC1", "WMVA": return "vc1"
        case "WMV3": return "wmv3"
        case "WMV2": return "wmv2"
        case "WMV1": return "wmv1"
        case "XVID", "DIVX", "DX50", "FMP4", "MP4V", "M4S2", "3IV2", "DIV4", "DIV5", "DIV6": return "mpeg4"
        case "DIV3", "MP43", "AP41", "COL1": return "msmpeg4v3"
        case "MP42", "DIV2": return "msmpeg4v2"
        case "MP41", "MPG4", "DIV1": return "msmpeg4v1"
        case "H264", "X264", "AVC1", "DAVC": return "h264"
        case "HEVC", "HVC1", "H265": return "hevc"
        case "MPG2", "MPEG", "MPG1": return "mpeg2video"
        case "MJPG", "AVRN", "LJPG": return "mjpeg"
        case "VP80": return "vp8"
        case "VP90": return "vp9"
        case "FLV1": return "flv"
        case "H263", "U263", "S263": return "h263"
        default: return nil
        }
    }

    static func label(forFFmpeg name: String) -> String {
        switch name {
        case "mpeg2video": return "MPEG-2"
        case "mpeg1video": return "MPEG-1"
        case "mpeg4": return "MPEG-4 Part 2 (DivX/Xvid)"
        case "msmpeg4v1", "msmpeg4v2", "msmpeg4v3": return "DivX 3"
        case "vc1": return "VC-1"
        case "wmv1", "wmv2", "wmv3": return "Windows Media Video"
        case "vp8": return "VP8"
        case "vp9": return "VP9"
        case "h264": return "H.264"
        case "hevc": return "HEVC"
        case "mjpeg": return "Motion JPEG"
        case "theora": return "Theora"
        case "flv": return "Sorenson Spark"
        case "h263": return "H.263"
        default: return name
        }
    }
}

/// Decodes video in FFmpeg (VideoToolbox where FFmpeg supports it, otherwise software) and hands
/// back pictures for the display layer.
final class SoftVideoDecoder: @unchecked Sendable {
    struct Picture {
        let buffer: CVPixelBuffer
        let ptsNs: Int64
    }

    private typealias OpenFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<UInt8>?, Int32, Int32, Int32,
                                               UnsafePointer<CChar>?, Int32) -> UnsafeMutableRawPointer?
    private typealias SendFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32, Int64, Int64, Int32) -> Int32
    private typealias FrameFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int64>?,
                                                UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?,
                                                UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
    private typealias CopyFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?, Int32,
                                               UnsafeMutableRawPointer?, Int32, Int32) -> Int32
    private typealias IsHardwareFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32

    private struct Library {
        let open: OpenFn
        let send: SendFn
        let frame: FrameFn
        let copy: CopyFn
        let isHardware: IsHardwareFn
        let flush: FFKit.HandleFn
        let close: FFKit.HandleFn
    }

    private static let library: Library? = {
        guard let open = FFKit.symbol("ffv_open", OpenFn.self), let send = FFKit.symbol("ffv_send", SendFn.self),
              let frame = FFKit.symbol("ffv_frame", FrameFn.self), let copy = FFKit.symbol("ffv_copy", CopyFn.self),
              let isHardware = FFKit.symbol("ffv_is_hardware", IsHardwareFn.self),
              let flush = FFKit.symbol("ffv_flush", FFKit.HandleFn.self),
              let close = FFKit.symbol("ffv_close", FFKit.HandleFn.self) else { return nil }
        return Library(open: open, send: send, frame: frame, copy: copy, isHardware: isHardware, flush: flush, close: close)
    }()

    static var isAvailable: Bool { library != nil }

    private typealias EffortFn = @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void
    /// Missing from decoder builds made before frame skipping: then nothing is skipped.
    private static let setEffort = FFKit.symbol("ffv_effort", EffortFn.self)

    private let lib: Library
    private let handle: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var pool: CVPixelBufferPool?
    private var poolShape: (width: Int, height: Int, format: OSType) = (0, 0, 0)
    private let frameNs: Int64
    private var lastPtsNs: Int64?
    let usesHardware: Bool

    init?(spec: SoftVideoSpec, width: Int, height: Int, frameDurationNs: Int64) {
        guard let lib = Self.library else { return nil }
        let hardware: Int32 = spec.softwareOnly ? 0 : 1
        let handle: UnsafeMutableRawPointer? = spec.extra.withUnsafeBufferPointer { extra in
            spec.name.withCString { name in
                if let fourCC = spec.fourCC {
                    return fourCC.withCString { code in
                        lib.open(name, extra.baseAddress, Int32(extra.count), Int32(width), Int32(height), code, hardware)
                    }
                }
                return lib.open(name, extra.baseAddress, Int32(extra.count), Int32(width), Int32(height), nil, hardware)
            }
        }
        guard let handle else { return nil }
        self.lib = lib
        self.handle = handle
        frameNs = max(1_000_000, frameDurationNs)
        usesHardware = lib.isHardware(handle) != 0
    }

    deinit { lib.close(handle) }

    /// Sends one compressed frame and returns the pictures that are ready (in display order).
    /// Pass nil data at the end of the file to get the last pictures out.
    func decode(_ data: Data?, ptsNs: Int64?, dtsNs: Int64?, keyframe: Bool) -> [Picture] {
        lock.lock()
        defer { lock.unlock() }
        let pts = ptsNs.map { $0 / 1000 } ?? FFKit.noTime
        let dts = dtsNs.map { $0 / 1000 } ?? FFKit.noTime
        var pictures: [Picture] = []
        for _ in 0 ..< 3 {
            let result: Int32
            if let data {
                result = data.withUnsafeBytes { raw in
                    lib.send(handle, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), pts, dts, keyframe ? 1 : 0)
                }
            } else {
                result = lib.send(handle, nil, 0, FFKit.noTime, FFKit.noTime, 0)
            }
            pictures += takePictures()
            // EAGAIN: the decoder wanted its pictures taken out first; send again.
            if result != -EAGAIN && result != -11 && result != -35 { break }
        }
        if data == nil { pictures += takePictures() }
        return pictures
    }

    /// How much of the work to do for the frames that follow.
    func set(_ effort: DecodeEffort) {
        lock.lock()
        Self.setEffort?(handle, effort.rawValue)
        lock.unlock()
    }

    func flush() {
        lock.lock()
        lib.flush(handle)
        lastPtsNs = nil
        lock.unlock()
    }

    private func takePictures() -> [Picture] {
        var pictures: [Picture] = []
        while true {
            var pts: Int64 = 0
            var width: Int32 = 0, height: Int32 = 0, tenBit: Int32 = 0
            var hardware: UnsafeMutableRawPointer?
            var primaries: Int32 = 2, transfer: Int32 = 2, matrix: Int32 = 2, fullRange: Int32 = 0
            guard lib.frame(handle, &pts, &width, &height, &tenBit, &hardware, &primaries, &transfer, &matrix, &fullRange) == 1
            else { break }
            let ptsNs: Int64
            if pts != FFKit.noTime {
                ptsNs = pts * 1000
            } else {
                ptsNs = (lastPtsNs ?? 0) + frameNs
            }
            lastPtsNs = ptsNs
            let buffer: CVPixelBuffer
            if let hardware {
                buffer = Unmanaged<CVPixelBuffer>.fromOpaque(hardware).takeRetainedValue()
            } else {
                guard width > 0, height > 0,
                      let made = copyPicture(width: Int(width), height: Int(height), tenBit: tenBit != 0, fullRange: fullRange != 0)
                else { continue }
                buffer = made
            }
            let attachments = FFKit.colorAttachments(primaries: primaries, transfer: transfer, matrix: matrix,
                                                     height: CVPixelBufferGetHeight(buffer))
            for (key, value) in attachments where CVBufferCopyAttachment(buffer, key, nil) == nil {
                CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
            }
            pictures.append(Picture(buffer: buffer, ptsNs: ptsNs))
        }
        return pictures
    }

    private func copyPicture(width: Int, height: Int, tenBit: Bool, fullRange: Bool) -> CVPixelBuffer? {
        let format: OSType = tenBit
            ? (fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            : (fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        if pool == nil || poolShape.width != width || poolShape.height != height || poolShape.format != format {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
            pool = made
            poolShape = (width, height, format)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let result = lib.copy(handle,
                              CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)),
                              CVPixelBufferGetBaseAddressOfPlane(buffer, 1), Int32(CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)),
                              tenBit ? 1 : 0)
        return result == 0 ? buffer : nil
    }
}

// MARK: - Image subtitles

/// One picture subtitle (Blu-ray PGS, DVD VobSub, DVB): an image placed on the subtitle canvas.
struct ImageCue {
    let startNs: Int64
    var endNs: Int64
    /// Nil for "clear the screen".
    let image: CGImage?
    /// Where the image sits on the canvas, and the canvas size (usually the video's size).
    let rect: CGRect
    let canvas: CGSize
}

/// Image subtitles decoded so far, per track.
final class ImageCueStore: @unchecked Sendable {
    private let lock = NSLock()
    private var cues: [UInt64: [ImageCue]] = [:]

    func add(_ track: UInt64, _ cue: ImageCue) {
        lock.withLock {
            var list = cues[track] ?? []
            // The same event read again (after a seek): keep the first.
            if list.contains(where: { $0.startNs == cue.startNs }) { return }
            let index = list.firstIndex { $0.startNs > cue.startNs } ?? list.count
            // A new event ends the one before it, unless that one already ended.
            if index > 0, list[index - 1].endNs > cue.startNs { list[index - 1].endNs = cue.startNs }
            var cue = cue
            if index < list.count, cue.endNs > list[index].startNs { cue.endNs = list[index].startNs }
            list.insert(cue, at: index)
            // Old pictures take memory: keep about 400.
            if list.count > 400 { list.removeFirst(list.count - 400) }
            cues[track] = list
        }
    }

    func clear(_ track: UInt64) { lock.withLock { cues[track] = nil } }

    func cue(_ track: UInt64, atNs time: Int64) -> ImageCue? {
        lock.withLock {
            guard let list = cues[track], !list.isEmpty else { return nil }
            var low = 0, high = list.count - 1, found = -1
            while low <= high {
                let mid = (low + high) / 2
                if list[mid].startNs <= time { found = mid; low = mid + 1 } else { high = mid - 1 }
            }
            guard found >= 0, list[found].endNs > time, list[found].image != nil else { return nil }
            return list[found]
        }
    }
}

final class SoftSubtitleDecoder: @unchecked Sendable {
    private typealias OpenFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<UInt8>?, Int32, Int32, Int32) -> UnsafeMutableRawPointer?
    private typealias DecodeFn = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int32, Int64,
                                                 UnsafeMutablePointer<UInt32>?, UnsafeMutablePointer<UInt32>?) -> Int32
    private typealias RectFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<Int32>?,
                                               UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                               UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<UnsafePointer<UInt8>?>?) -> Int32
    private typealias CanvasFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Void

    private struct Library {
        let open: OpenFn
        let decode: DecodeFn
        let rect: RectFn
        let canvas: CanvasFn
        let flush: FFKit.HandleFn
        let close: FFKit.HandleFn
    }

    private static let library: Library? = {
        guard let open = FFKit.symbol("ffs_open", OpenFn.self), let decode = FFKit.symbol("ffs_decode", DecodeFn.self),
              let rect = FFKit.symbol("ffs_rect", RectFn.self), let canvas = FFKit.symbol("ffs_canvas", CanvasFn.self),
              let flush = FFKit.symbol("ffs_flush", FFKit.HandleFn.self),
              let close = FFKit.symbol("ffs_close", FFKit.HandleFn.self) else { return nil }
        return Library(open: open, decode: decode, rect: rect, canvas: canvas, flush: flush, close: close)
    }()

    static var isAvailable: Bool { library != nil }

    /// MKV codec → FFmpeg decoder.
    static func ffmpegName(_ codecID: String) -> String? {
        switch codecID {
        case "S_HDMV/PGS": return "pgssub"
        case "S_VOBSUB": return "dvdsub"
        case "S_DVBSUB": return "dvbsub"
        default: return nil
        }
    }

    static func canDecode(_ codecID: String) -> Bool { isAvailable && ffmpegName(codecID) != nil }

    private let lib: Library
    private let handle: UnsafeMutableRawPointer
    private let videoSize: CGSize
    private let lock = NSLock()

    init?(codecID: String, codecPrivate: [UInt8], videoWidth: Int, videoHeight: Int) {
        guard let lib = Self.library, let name = Self.ffmpegName(codecID) else { return nil }
        let handle: UnsafeMutableRawPointer? = codecPrivate.withUnsafeBufferPointer { extra in
            name.withCString { lib.open($0, extra.baseAddress, Int32(extra.count), Int32(videoWidth), Int32(videoHeight)) }
        }
        guard let handle else { return nil }
        self.lib = lib
        self.handle = handle
        videoSize = CGSize(width: videoWidth, height: videoHeight)
    }

    deinit { lib.close(handle) }

    func flush() {
        lock.lock()
        lib.flush(handle)
        lock.unlock()
    }

    /// Decodes one subtitle packet; nil when it doesn't change what's shown.
    func decode(_ data: Data, ptsNs: Int64, durationNs: Int64) -> ImageCue? {
        lock.lock()
        defer { lock.unlock() }
        var startMs: UInt32 = 0, endMs: UInt32 = 0
        let count: Int32 = data.withUnsafeBytes { raw in
            lib.decode(handle, raw.bindMemory(to: UInt8.self).baseAddress, Int32(raw.count), ptsNs / 1_000_000, &startMs, &endMs)
        }
        guard count >= 0 else { return nil }
        let start = ptsNs + Int64(startMs) * 1_000_000
        var end = Int64.max
        if endMs > 0 { end = ptsNs + Int64(endMs) * 1_000_000 } else if durationNs > 0 { end = ptsNs + durationNs }

        var canvasW: Int32 = 0, canvasH: Int32 = 0
        lib.canvas(handle, &canvasW, &canvasH)
        let canvas = canvasW > 0 && canvasH > 0 ? CGSize(width: Int(canvasW), height: Int(canvasH)) : videoSize
        guard count > 0 else { return ImageCue(startNs: start, endNs: start, image: nil, rect: .zero, canvas: canvas) }

        // Several pictures (e.g. two lines placed apart) are drawn into one image over their union.
        var pieces: [(rect: CGRect, image: CGImage)] = []
        for i in 0 ..< count {
            var x: Int32 = 0, y: Int32 = 0, w: Int32 = 0, h: Int32 = 0
            var rgba: UnsafePointer<UInt8>?
            guard lib.rect(handle, i, &x, &y, &w, &h, &rgba) == 1, let rgba, w > 0, h > 0 else { continue }
            let bytes = Data(bytes: rgba, count: Int(w) * Int(h) * 4)
            guard let provider = CGDataProvider(data: bytes as CFData),
                  let image = CGImage(width: Int(w), height: Int(h), bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(w) * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { continue }
            pieces.append((CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)), image))
        }
        guard let first = pieces.first else { return ImageCue(startNs: start, endNs: start, image: nil, rect: .zero, canvas: canvas) }
        if pieces.count == 1 { return ImageCue(startNs: start, endNs: end, image: first.image, rect: first.rect, canvas: canvas) }
        let union = pieces.dropFirst().reduce(first.rect) { $0.union($1.rect) }
        guard let context = CGContext(data: nil, width: Int(union.width), height: Int(union.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for piece in pieces {
            // Core Graphics counts y from the bottom.
            let r = CGRect(x: piece.rect.minX - union.minX, y: union.maxY - piece.rect.maxY,
                           width: piece.rect.width, height: piece.rect.height)
            context.draw(piece.image, in: r)
        }
        guard let image = context.makeImage() else { return nil }
        return ImageCue(startNs: start, endNs: end, image: image, rect: union, canvas: canvas)
    }
}

// MARK: - Other containers

/// Reads containers other than MKV and MP4 (AVI, MPEG-TS/M2TS, WebM fallback, WMV/ASF, FLV, Ogg,
/// MPEG-PS/VOB…) through FFmpeg's demuxers.
final class FFDemuxer: @unchecked Sendable {
    struct Stream {
        let index: Int
        /// 0 video, 1 audio, 2 subtitle, -1 other.
        let kind: Int
        let codec: String
        let language: String
        let width: Int
        let height: Int
        let sampleRate: Int
        let channels: Int
        let bits: Int
        let blockAlign: Int
        let extra: [UInt8]
        let isDefault: Bool
        let primaries: Int
        let transfer: Int
        let matrix: Int
        let frameUs: Int64
    }

    struct Packet {
        let stream: Int
        let ptsUs: Int64?
        let dtsUs: Int64?
        let durationUs: Int64
        let keyframe: Bool
        let data: Data
    }

    private typealias ReadFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt8>?, Int32) -> Int32
    private typealias SeekFn = @convention(c) (UnsafeMutableRawPointer?, Int64, Int32) -> Int64
    private typealias OpenFn = @convention(c) (UnsafeMutableRawPointer?, ReadFn, SeekFn, UnsafeMutablePointer<CChar>?, Int32) -> UnsafeMutableRawPointer?
    private typealias FormatFn = @convention(c) (UnsafeMutableRawPointer?) -> UnsafePointer<CChar>?
    private typealias CountFn = @convention(c) (UnsafeMutableRawPointer?) -> Int32
    private typealias DurationFn = @convention(c) (UnsafeMutableRawPointer?) -> Int64
    private typealias StreamFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<CChar>?, Int32, UnsafeMutablePointer<CChar>?, Int32,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<UnsafePointer<UInt8>?>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int64>?) -> Int32
    private typealias PacketFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int64>?, UnsafeMutablePointer<Int64>?,
                                                 UnsafeMutablePointer<Int64>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<UnsafePointer<UInt8>?>?, UnsafeMutablePointer<Int32>?) -> Int32
    private typealias SeekToFn = @convention(c) (UnsafeMutableRawPointer?, Int64) -> Int32

    private struct Library {
        let open: OpenFn
        let format: FormatFn
        let streams: CountFn
        let duration: DurationFn
        let stream: StreamFn
        let read: PacketFn
        let seek: SeekToFn
        let close: FFKit.HandleFn
    }

    private static let library: Library? = {
        guard let open = FFKit.symbol("ffd_open", OpenFn.self), let format = FFKit.symbol("ffd_format", FormatFn.self),
              let streams = FFKit.symbol("ffd_streams", CountFn.self), let duration = FFKit.symbol("ffd_duration", DurationFn.self),
              let stream = FFKit.symbol("ffd_stream", StreamFn.self), let read = FFKit.symbol("ffd_read", PacketFn.self),
              let seek = FFKit.symbol("ffd_seek", SeekToFn.self), let close = FFKit.symbol("ffd_close", FFKit.HandleFn.self)
        else { return nil }
        return Library(open: open, format: format, streams: streams, duration: duration, stream: stream, read: read,
                       seek: seek, close: close)
    }()

    static var isAvailable: Bool { library != nil }

    private let lib: Library
    private let reader: BlockingReader
    private let handle: UnsafeMutableRawPointer
    private let queue: DispatchQueue
    let format: String
    let streams: [Stream]
    let durationUs: Int64

    private init(lib: Library, reader: BlockingReader, handle: UnsafeMutableRawPointer, queue: DispatchQueue) {
        self.lib = lib
        self.reader = reader
        self.handle = handle
        self.queue = queue
        format = lib.format(handle).map { String(cString: $0) } ?? ""
        durationUs = lib.duration(handle)
        var list: [Stream] = []
        for i in 0 ..< lib.streams(handle) {
            var kind: Int32 = -1, width: Int32 = 0, height: Int32 = 0, rate: Int32 = 0, channels: Int32 = 0
            var bits: Int32 = 0, align: Int32 = 0, extraSize: Int32 = 0, isDefault: Int32 = 0
            var primaries: Int32 = 2, transfer: Int32 = 2, matrix: Int32 = 2, frameUs: Int64 = 0
            var extra: UnsafePointer<UInt8>?
            var codec = [CChar](repeating: 0, count: 64)
            var language = [CChar](repeating: 0, count: 16)
            let ok = lib.stream(handle, i, &kind, &codec, 64, &language, 16, &width, &height, &rate, &channels, &bits, &align,
                                &extra, &extraSize, &isDefault, &primaries, &transfer, &matrix, &frameUs)
            guard ok == 1 else { continue }
            let extraBytes = extra.map { Array(UnsafeBufferPointer(start: $0, count: Int(max(0, extraSize)))) } ?? []
            list.append(Stream(index: Int(i), kind: Int(kind), codec: String(cString: codec), language: String(cString: language),
                               width: Int(width), height: Int(height), sampleRate: Int(rate), channels: Int(channels),
                               bits: Int(bits), blockAlign: Int(align), extra: extraBytes, isDefault: isDefault != 0,
                               primaries: Int(primaries), transfer: Int(transfer), matrix: Int(matrix), frameUs: frameUs))
        }
        streams = list
    }

    deinit {
        let lib = self.lib, handle = self.handle, reader = self.reader
        queue.async {
            lib.close(handle)
            _ = reader
        }
    }

    /// Opens the file and reads its stream list (this reads the start of the file).
    static func open(_ source: RemuxByteSource) async throws -> FFDemuxer {
        guard let lib = library else { throw RemuxError.unsupported("this build has no FFmpeg") }
        let reader = BlockingReader(source: source)
        let queue = DispatchQueue(label: "cinestash.demux", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var error = [CChar](repeating: 0, count: 256)
                let opaque = Unmanaged.passUnretained(reader).toOpaque()
                let read: ReadFn = { opaque, buffer, size in
                    guard let opaque, let buffer else { return -1 }
                    return Unmanaged<BlockingReader>.fromOpaque(opaque).takeUnretainedValue().read(into: buffer, count: Int(size))
                }
                let seek: SeekFn = { opaque, offset, whence in
                    guard let opaque else { return -1 }
                    return Unmanaged<BlockingReader>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence: whence)
                }
                guard let handle = lib.open(opaque, read, seek, &error, 256) else {
                    let reason = String(cString: error)
                    continuation.resume(throwing: RemuxError.unsupported("FFmpeg couldn't open the file" + (reason.isEmpty ? "" : " (\(reason))")))
                    return
                }
                continuation.resume(returning: FFDemuxer(lib: lib, reader: reader, handle: handle, queue: queue))
            }
        }
    }

    /// Reads up to `count` packets (fewer at the end). `ended` is true at the end of the file.
    /// `isCurrent` is checked on the reading thread first, so a read queued by an earlier start
    /// doesn't take packets after a newer seek.
    func read(_ count: Int, isCurrent: @escaping () -> Bool = { true }) async -> (packets: [Packet], ended: Bool, error: String?) {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard isCurrent() else {
                    continuation.resume(returning: ([], false, nil))
                    return
                }
                var packets: [Packet] = []
                packets.reserveCapacity(count)
                var ended = false
                var failure: String?
                for _ in 0 ..< count {
                    var stream: Int32 = 0, key: Int32 = 0, size: Int32 = 0
                    var pts: Int64 = 0, dts: Int64 = 0, duration: Int64 = 0
                    var data: UnsafePointer<UInt8>?
                    let r = lib.read(handle, &stream, &pts, &dts, &duration, &key, &data, &size)
                    if r == 1 { ended = true; break }
                    if r < 0 {
                        // A damaged packet is skipped; a broken read ends it.
                        if reader.failed { failure = reader.failure ?? "read error"; break }
                        if r == -EAGAIN || r == -11 || r == -35 { continue }
                        ended = true
                        break
                    }
                    guard let data, size > 0 else { continue }
                    packets.append(Packet(stream: Int(stream), ptsUs: pts == FFKit.noTime ? nil : pts,
                                          dtsUs: dts == FFKit.noTime ? nil : dts, durationUs: duration, keyframe: key != 0,
                                          data: Data(bytes: data, count: Int(size))))
                }
                continuation.resume(returning: (packets, ended, failure))
            }
        }
    }

    /// Jumps to the keyframe at or before `ns`.
    func seek(toNs ns: Int64) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                reader.failed = false
                _ = lib.seek(handle, max(0, ns / 1000))
                continuation.resume()
            }
        }
    }
}

/// Lets FFmpeg's blocking reads come from Cinestash's async byte sources: the file is read in
/// 4 MB blocks, a few ahead, while FFmpeg's thread waits.
final class BlockingReader: @unchecked Sendable {
    private static let blockSize: Int64 = 4 << 20
    private let source: RemuxByteSource
    private let size: Int64
    private var position: Int64 = 0
    private let lock = NSLock()
    private var blocks: [Int64: Data] = [:]
    private var fetches: [Int64: Task<Data, Error>] = [:]
    var failed = false
    private(set) var failure: String?

    init(source: RemuxByteSource) {
        self.source = source
        size = source.size
    }

    func read(into buffer: UnsafeMutablePointer<UInt8>, count: Int) -> Int32 {
        guard position < size else { return 0 }
        let index = position / Self.blockSize
        guard let block = block(index) else { return -1 }
        let offset = Int(position - index * Self.blockSize)
        guard offset < block.count else { return 0 }
        let n = min(count, block.count - offset)
        block.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            buffer.update(from: base.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: n)
        }
        position += Int64(n)
        return Int32(n)
    }

    func seek(_ offset: Int64, whence: Int32) -> Int64 {
        if whence & 0x10000 != 0 { return size }        // AVSEEK_SIZE
        switch whence & 0xFFFF {
        case 0: position = offset                        // SEEK_SET
        case 1: position += offset                       // SEEK_CUR
        case 2: position = size + offset                 // SEEK_END
        default: return -1
        }
        position = max(0, position)
        return position
    }

    private func block(_ index: Int64) -> Data? {
        if let cached = lock.withLock({ blocks[index] }) {
            for ahead: Int64 in 1 ... 2 { _ = fetch(index + ahead) }
            return cached
        }
        guard let task = fetch(index) else { return nil }
        for ahead: Int64 in 1 ... 2 { _ = fetch(index + ahead) }
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox()
        Task.detached(priority: .userInitiated) {
            do { box.data = try await task.value } catch { box.error = error }
            done.signal()
        }
        done.wait()
        guard let data = box.data else {
            lock.withLock { fetches[index] = nil }
            failed = true
            failure = box.error?.localizedDescription
            return nil
        }
        lock.withLock {
            blocks[index] = data
            fetches[index] = nil
            // Keep the block before (FFmpeg often steps back a little) and the ones ahead.
            for key in blocks.keys where key < index - 1 || key > index + 3 { blocks[key] = nil }
        }
        return data
    }

    @discardableResult
    private func fetch(_ index: Int64) -> Task<Data, Error>? {
        let start = index * Self.blockSize
        guard start < size else { return nil }
        return lock.withLock {
            if let existing = fetches[index] { return existing }
            if blocks[index] != nil { return nil }
            let source = self.source
            let range = start ..< min(size, start + Self.blockSize)
            let task = Task.detached(priority: .userInitiated) { try await source.read(range) }
            fetches[index] = task
            for (key, fetch) in fetches where key < index - 1 || key > index + 3 {
                fetch.cancel()
                fetches[key] = nil
            }
            return task
        }
    }

    private final class ResultBox: @unchecked Sendable {
        var data: Data?
        var error: Error?
    }
}
