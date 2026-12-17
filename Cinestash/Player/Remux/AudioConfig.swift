import Foundation

/// Reads bits most-significant first.
struct BitReader {
    private let bytes: [UInt8]
    private(set) var position = 0   // in bits

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var remaining: Int { bytes.count * 8 - position }

    mutating func read(_ count: Int) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0 ..< count {
            let byte = position / 8
            let bit = byte < bytes.count ? (bytes[byte] >> (7 - UInt8(position % 8))) & 1 : 0
            value = value << 1 | UInt32(bit)
            position += 1
        }
        return value
    }

    mutating func flag() -> Bool { read(1) == 1 }
    mutating func skip(_ count: Int) { position += count }
}

/// Writes bits most-significant first.
struct BitWriter {
    private(set) var bytes: [UInt8] = []
    private var used = 0

    mutating func write(_ value: UInt32, _ count: Int) {
        for i in stride(from: count - 1, through: 0, by: -1) {
            if used % 8 == 0 { bytes.append(0) }
            if (value >> UInt32(i)) & 1 == 1 { bytes[bytes.count - 1] |= 1 << (7 - UInt8(used % 8)) }
            used += 1
        }
    }
}

/// Audio track description for the MP4 sample entry and the HLS CODECS attribute.
struct RemuxAudioConfig {
    enum Codec { case eac3, ac3, aac }

    let codec: Codec
    let sampleRate: Int
    let channels: Int
    /// Box placed inside the sample entry ("dec3", "dac3" or "esds") with its payload.
    let configBox: (type: String, payload: [UInt8])
    let codecString: String
    let isAtmos: Bool
    /// Samples per frame of the first frame (used to time frames).
    let samplesPerFrame: Int

    var sampleEntryType: String {
        switch codec {
        case .eac3: return "ec-3"
        case .ac3: return "ac-3"
        case .aac: return "mp4a"
        }
    }

    /// Duration of one MKV frame (block) in samples.
    func duration(of frame: Data) -> Int {
        switch codec {
        case .aac: return 1024
        case .ac3: return DolbyAudio.ac3FrameCount(frame) * 1536
        case .eac3: return DolbyAudio.eac3Samples(frame, fallback: samplesPerFrame)
        }
    }

    static func make(track: MKVTrack, firstFrame: Data?) -> RemuxAudioConfig? {
        switch track.codecID {
        case "A_EAC3":
            guard let frame = firstFrame else { return nil }
            return DolbyAudio.eac3Config(frame, channels: track.channels)
        case "A_AC3":
            guard let frame = firstFrame else { return nil }
            return DolbyAudio.ac3Config(frame, channels: track.channels)
        case let id where id.hasPrefix("A_AAC"):
            return aacConfig(track)
        default:
            return nil
        }
    }

    private static func aacConfig(_ track: MKVTrack) -> RemuxAudioConfig? {
        var asc = track.codecPrivate
        if asc.count < 2 {
            // Old-style "A_AAC/MPEG4/LC" without an AudioSpecificConfig: build one.
            let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
            guard let index = rates.firstIndex(of: Int(track.sampleRate)) else { return nil }
            let objectType: UInt32 = track.codecID.contains("MAIN") ? 1 : 2
            var w = BitWriter()
            w.write(objectType, 5); w.write(UInt32(index), 4); w.write(UInt32(min(7, track.channels)), 4); w.write(0, 3)
            asc = w.bytes
        }
        var r = BitReader(asc)
        let objectType = r.read(5)
        let rate = Int(track.sampleRate > 0 ? track.sampleRate : 48000)

        // esds: ES_Descriptor > DecoderConfigDescriptor > DecoderSpecificInfo, SLConfigDescriptor.
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] { [tag, UInt8(body.count)] + body }
        var decoderConfig: [UInt8] = [0x40, 0x15, 0, 0, 0]
        decoderConfig += [0, 0, 0, 0]       // max bitrate
        decoderConfig += [0, 0, 0, 0]       // average bitrate
        decoderConfig += descriptor(0x05, asc)
        var es: [UInt8] = [0, 0, 0]         // ES_ID, flags
        es += descriptor(0x04, decoderConfig)
        es += descriptor(0x06, [0x02])
        let esds: [UInt8] = [0, 0, 0, 0] + descriptor(0x03, es)
        return RemuxAudioConfig(codec: .aac, sampleRate: rate, channels: track.channels,
                                configBox: ("esds", esds), codecString: "mp4a.40.\(objectType)",
                                isAtmos: false, samplesPerFrame: 1024)
    }
}

enum DolbyAudio {
    static let ac3Rates = [48000, 44100, 32000]
    static let ac3Bitrates = [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512, 576, 640]

    // MARK: AC-3

    static func ac3FrameSize(fscod: Int, frmsizecod: Int) -> Int? {
        let index = frmsizecod >> 1
        guard index < ac3Bitrates.count else { return nil }
        let kbps = ac3Bitrates[index]
        switch fscod {
        case 0: return kbps * 4
        case 1: return (kbps * 320 / 147 + (frmsizecod & 1)) * 2
        case 2: return kbps * 6
        default: return nil
        }
    }

    /// How many AC-3 frames are in a block (usually one).
    static func ac3FrameCount(_ data: Data) -> Int {
        let b = [UInt8](data)
        var p = 0
        var count = 0
        while p + 5 <= b.count, b[p] == 0x0B, b[p + 1] == 0x77 {
            let fscod = Int(b[p + 4] >> 6), frmsizecod = Int(b[p + 4] & 0x3F)
            guard let size = ac3FrameSize(fscod: fscod, frmsizecod: frmsizecod), size > 0 else { break }
            count += 1
            p += size
        }
        return max(1, count)
    }

    static func ac3Config(_ frame: Data, channels: Int) -> RemuxAudioConfig? {
        let b = [UInt8](frame.prefix(16))
        guard b.count >= 8, b[0] == 0x0B, b[1] == 0x77 else { return nil }
        var r = BitReader(Array(b[4...]))
        let fscod = r.read(2)
        let frmsizecod = r.read(6)
        let bsid = r.read(5)
        let bsmod = r.read(3)
        let acmod = r.read(3)
        if (acmod & 1) != 0 && acmod != 1 { r.skip(2) }
        if (acmod & 4) != 0 { r.skip(2) }
        if acmod == 2 { r.skip(2) }
        let lfeon = r.read(1)
        guard fscod < 3 else { return nil }
        var w = BitWriter()
        w.write(fscod, 2); w.write(bsid, 5); w.write(bsmod, 3); w.write(acmod, 3); w.write(lfeon, 1)
        w.write(frmsizecod >> 1, 5); w.write(0, 5)
        return RemuxAudioConfig(codec: .ac3, sampleRate: ac3Rates[Int(fscod)], channels: channels,
                                configBox: ("dac3", w.bytes), codecString: "ac-3", isAtmos: false, samplesPerFrame: 1536)
    }

    // MARK: E-AC-3

    struct EAC3Frame {
        var strmtyp = 0
        var substreamid = 0
        var size = 0
        var fscod = 0
        var sampleRate = 48000
        var numblks = 6
        var acmod = 0
        var lfeon = 0
        var bsid = 16
        var bsmod = 0
        var chanmap: Int?
        var atmos = false
        var complexity = 0
    }

    /// Parses one E-AC-3 syncframe header (ETSI TS 102 366 Annex E), including the
    /// additional bitstream info where Dolby Atmos (JOC) is flagged.
    static func parseEAC3(_ b: [UInt8], at offset: Int) -> EAC3Frame? {
        guard offset + 6 <= b.count, b[offset] == 0x0B, b[offset + 1] == 0x77 else { return nil }
        var r = BitReader(Array(b[(offset + 2) ..< min(b.count, offset + 2 + 128)]))
        var f = EAC3Frame()
        f.strmtyp = Int(r.read(2))
        f.substreamid = Int(r.read(3))
        f.size = (Int(r.read(11)) + 1) * 2
        f.fscod = Int(r.read(2))
        var numblkscod = 3
        if f.fscod == 3 {
            let fscod2 = Int(r.read(2))
            guard fscod2 < 3 else { return nil }
            f.sampleRate = ac3Rates[fscod2] / 2
        } else {
            numblkscod = Int(r.read(2))
            f.sampleRate = ac3Rates[f.fscod]
        }
        f.numblks = [1, 2, 3, 6][numblkscod]
        f.acmod = Int(r.read(3))
        f.lfeon = Int(r.read(1))
        f.bsid = Int(r.read(5))
        guard f.bsid > 10 && f.bsid <= 16 else { return f.bsid <= 8 ? nil : f }
        r.skip(5)                                    // dialnorm
        if r.flag() { r.skip(8) }                    // compr
        if f.acmod == 0 {
            r.skip(5)                                // dialnorm2
            if r.flag() { r.skip(8) }                // compr2
        }
        if f.strmtyp == 1, r.flag() { f.chanmap = Int(r.read(16)) }
        if r.flag() {                                // mixmdate
            if f.acmod > 2 { r.skip(2) }
            if (f.acmod & 1) != 0 && f.acmod > 2 { r.skip(6) }
            if (f.acmod & 4) != 0 { r.skip(6) }
            if f.lfeon == 1, r.flag() { r.skip(5) }
            if f.strmtyp == 0 {
                if r.flag() { r.skip(6) }            // pgmscl
                if f.acmod == 0, r.flag() { r.skip(6) }
                if r.flag() { r.skip(6) }            // extpgmscl
                switch r.read(2) {                   // mixdef
                case 1: r.skip(5)
                case 2: r.skip(12)
                case 3: r.skip((Int(r.read(5)) + 2) * 8)
                default: break
                }
                if f.acmod < 2 {
                    if r.flag() { r.skip(14) }       // paninfo
                    if f.acmod == 0, r.flag() { r.skip(14) }
                }
                if r.flag() {                        // frmmixcfginfoe
                    if numblkscod == 0 {
                        r.skip(5)
                    } else {
                        for _ in 0 ..< f.numblks where r.flag() { r.skip(5) }
                    }
                }
            }
        }
        if r.flag() {                                // infomdate
            f.bsmod = Int(r.read(3))
            r.skip(2)                                // copyrightb, origbs
            if f.acmod == 2 { r.skip(4) }
            if f.acmod >= 6 { r.skip(2) }
            if r.flag() { r.skip(8) }                // audprodi
            if f.acmod == 0, r.flag() { r.skip(8) }
            if f.fscod < 3 { r.skip(1) }             // sourcefscod
        }
        if f.strmtyp == 0 && numblkscod != 3 { r.skip(1) }   // convsync
        if f.strmtyp == 2 {
            let blkid = numblkscod == 3 ? true : r.flag()
            if blkid { r.skip(6) }
        }
        if r.flag() {                                // addbsie
            let addbsil = Int(r.read(6))
            r.skip(7)
            f.atmos = r.flag()                       // flag_ec3_extension_type_a
            if f.atmos && addbsil >= 1 { f.complexity = Int(r.read(8)) }
        }
        return f
    }

    /// Samples in a block: 256 × blocks for every independent substream 0 frame.
    static func eac3Samples(_ data: Data, fallback: Int) -> Int {
        let b = [UInt8](data)
        var p = 0
        var samples = 0
        while let f = parseEAC3(b, at: p), f.size > 0 {
            if f.strmtyp != 1 && f.substreamid == 0 { samples += f.numblks * 256 }
            p += f.size
        }
        return samples > 0 ? samples : fallback
    }

    /// Builds the "dec3" box from the frames in the first block.
    static func eac3Config(_ frame: Data, channels: Int) -> RemuxAudioConfig? {
        let b = [UInt8](frame)
        var p = 0
        var independent: [(frame: EAC3Frame, deps: Int, chanLoc: Int)] = []
        var totalBytes = 0
        var samples = 0
        var atmos = false
        var complexity = 0
        while let f = parseEAC3(b, at: p), f.size > 0 {
            totalBytes += f.size
            if f.strmtyp == 1 {
                if !independent.isEmpty {
                    independent[independent.count - 1].deps += 1
                    if let map = f.chanmap { independent[independent.count - 1].chanLoc |= (map >> 5) & 0x1FF }
                }
            } else {
                independent.append((f, 0, 0))
                if f.substreamid == 0 { samples += f.numblks * 256 }
            }
            if f.atmos { atmos = true; complexity = max(complexity, f.complexity) }
            p += f.size
        }
        guard let first = independent.first?.frame, samples > 0 else { return nil }
        let kbps = totalBytes * 8 * first.sampleRate / samples / 1000

        var w = BitWriter()
        w.write(UInt32(min(kbps, 8191)), 13)
        w.write(UInt32(independent.count - 1), 3)
        for sub in independent {
            w.write(UInt32(sub.frame.fscod == 3 ? 0 : sub.frame.fscod), 2)
            w.write(UInt32(sub.frame.bsid), 5)
            w.write(0, 1)                            // reserved
            w.write(0, 1)                            // asvc
            w.write(UInt32(sub.frame.bsmod), 3)
            w.write(UInt32(sub.frame.acmod), 3)
            w.write(UInt32(sub.frame.lfeon), 1)
            w.write(0, 3)                            // reserved
            w.write(UInt32(sub.deps), 4)
            if sub.deps > 0 { w.write(UInt32(sub.chanLoc), 9) } else { w.write(0, 1) }
        }
        if atmos {
            w.write(0, 7)
            w.write(1, 1)                            // flag_ec3_extension_type_a
            w.write(UInt32(complexity), 8)
        }
        return RemuxAudioConfig(codec: .eac3, sampleRate: first.sampleRate, channels: channels,
                                configBox: ("dec3", w.bytes), codecString: "ec-3", isAtmos: atmos,
                                samplesPerFrame: samples)
    }
}
