import Foundation

/// Rewrites Dolby Vision metadata (the RPU, HEVC NAL unit type 62) from profile 7 — the
/// dual-layer format on UHD Blu-rays, which Apple devices can't play — to profile 8.1,
/// which they can. The enhancement layer (NAL type 63) is dropped; the base layer is
/// plain HDR10 that the converted metadata then tone-maps as Dolby Vision.
///
/// Follows dovi_tool's conversion mode 2 (github.com/quietvoid/dovi_tool, MIT):
/// residual flags cleared, the NLQ section removed, profile 8.1 colour coefficients,
/// and for full enhancement layer (FEL) discs the reshaping curves set to identity,
/// because their curves assume the residual that is no longer there. Extension metadata
/// blocks (L1, L2, L5, L6, L8…) are copied unchanged. Checked byte for byte against
/// dovi_tool's own test files.
enum DolbyVisionRPU {
    struct Malformed: Error {}

    /// The Dolby Vision profile an RPU NAL unit describes (5, 7 or 8), or nil.
    static func profile(ofNAL nal: ArraySlice<UInt8>) -> Int? {
        guard let payload = payload(ofNAL: nal), let result = try? rewrite(payload) else { return nil }
        return result.profile
    }

    /// A profile 7 or 8 RPU NAL unit (2-byte header included) as profile 8.1, or nil if
    /// it can't be read.
    static func convertToProfile81(nal: ArraySlice<UInt8>) -> [UInt8]? {
        guard let payload = payload(ofNAL: nal), let result = try? rewrite(payload),
              result.profile == 7 || result.profile == 8 else { return nil }
        return Array(nal.prefix(2)) + escape(result.payload)
    }

    /// Rewrites one length-prefixed HEVC sample: RPUs converted to profile 8.1, the
    /// enhancement layer removed. An RPU that can't be converted is dropped.
    static func convertSample(_ data: Data, lengthSize: Int) -> Data {
        let bytes = [UInt8](data)
        var out = Data(capacity: bytes.count)
        var i = 0
        while i + lengthSize <= bytes.count {
            var length = 0
            for k in 0 ..< lengthSize { length = length << 8 | Int(bytes[i + k]) }
            let start = i + lengthSize
            guard length > 0, start + length <= bytes.count else { return data }
            let nal = bytes[start ..< start + length]
            switch (nal.first! >> 1) & 0x3F {
            case 63:
                break
            case 62:
                if let converted = convertToProfile81(nal: nal) {
                    var size = converted.count
                    var prefix = [UInt8](repeating: 0, count: lengthSize)
                    for k in stride(from: lengthSize - 1, through: 0, by: -1) {
                        prefix[k] = UInt8(size & 0xFF)
                        size >>= 8
                    }
                    out.append(contentsOf: prefix)
                    out.append(contentsOf: converted)
                }
            default:
                out.append(contentsOf: bytes[i ..< start + length])
            }
            i = start + length
        }
        return i == bytes.count && !out.isEmpty ? out : data
    }

    /// The profile of the first RPU in a length-prefixed HEVC sample, or nil if it has none.
    static func profile(inSample data: Data, lengthSize: Int) -> Int? {
        let bytes = [UInt8](data)
        var i = 0
        while i + lengthSize <= bytes.count {
            var length = 0
            for k in 0 ..< lengthSize { length = length << 8 | Int(bytes[i + k]) }
            let start = i + lengthSize
            guard length > 0, start + length <= bytes.count else { return nil }
            if (bytes[start] >> 1) & 0x3F == 62 { return profile(ofNAL: bytes[start ..< start + length]) }
            i = start + length
        }
        return nil
    }

    /// A configuration record (dvcC/dvvC payload) for the given profile.
    static func configRecord(profile: Int, level: Int, compatibility: Int) -> [UInt8] {
        var record = [UInt8](repeating: 0, count: 24)
        record[0] = 1                                                   // dv_version_major
        record[2] = UInt8(profile << 1 | (level >> 5) & 1)
        record[3] = UInt8((level & 0x1F) << 3 | 1 << 2 | 1)            // RPU and base layer present
        record[4] = UInt8(compatibility << 4)
        return record
    }

    /// The Dolby Vision level for a resolution and frame rate.
    static func level(width: Int, height: Int, fps: Double) -> Int {
        let fps = fps > 0 ? fps : 24
        if width > 1920 || height > 1080 {
            return fps <= 24.5 ? 6 : fps <= 30.5 ? 7 : fps <= 48.5 ? 8 : 9
        }
        if width > 1280 || height > 720 { return fps <= 24.5 ? 3 : fps <= 30.5 ? 4 : 5 }
        return fps <= 24.5 ? 1 : 2
    }

    // MARK: Rewriting

    private static func payload(ofNAL nal: ArraySlice<UInt8>) -> [UInt8]? {
        guard nal.count > 8, let first = nal.first, (first >> 1) & 0x3F == 62 else { return nil }
        return unescape(nal.dropFirst(2))
    }

    /// `payload` starts with the 0x19 prefix and has no emulation prevention bytes.
    private static func rewrite(_ payload: [UInt8]) throws -> (profile: Int, payload: [UInt8]) {
        var end = payload.count
        while end > 0 && payload[end - 1] == 0 { end -= 1 }
        let trailing = payload.count - end
        guard end >= 7, payload[end - 1] == 0x80 else { throw Malformed() }
        let data = Array(payload[..<end])
        let storedCRC = data[(end - 5) ..< (end - 1)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard storedCRC == crc32(data[1 ..< end - 5]) else { throw Malformed() }

        var r = RPUReader(data)
        var w = RPUWriter()
        guard try r.u(8) == 0x19 else { throw Malformed() }
        w.u(8, 0x19)

        // Header
        let rpuType = try r.u(6)
        guard rpuType == 2 else { throw Malformed() }
        let rpuFormat = try r.u(11)
        let vdrProfile = try r.u(4)
        let vdrLevel = try r.u(4)
        let seqInfo = try r.u(1)
        guard seqInfo == 1 else { throw Malformed() }
        w.u(6, rpuType); w.u(11, rpuFormat); w.u(4, vdrProfile); w.u(4, vdrLevel); w.u(1, seqInfo)
        let chromaFilter = try r.u(1)
        let coefficientType = try r.u(2)
        w.u(1, chromaFilter); w.u(2, coefficientType)
        var log2Denom: UInt64 = 0
        if coefficientType == 0 { log2Denom = try r.ue(); w.ue(log2Denom) }
        guard coefficientType <= 1, log2Denom <= 32 else { throw Malformed() }
        let denomBits = coefficientType == 0 ? Int(log2Denom) : 32
        let normalizedIdc = try r.u(2)
        let fullRange = try r.u(1)
        w.u(2, normalizedIdc); w.u(1, fullRange)
        var blBits = 10, elBits = 10, vdrBits = 0
        var reserved3: UInt64 = 0
        var elResampling: UInt64 = 0, disableResidual: UInt64 = 0
        let formatHasDepths = rpuFormat & 0x700 == 0
        if formatHasDepths {
            let bl = try r.ue(), el = try r.ue(), vdr = try r.ue()
            let spatial = try r.u(1)
            reserved3 = try r.u(3)
            elResampling = try r.u(1)
            disableResidual = try r.u(1)
            guard bl <= 8, vdr <= 8 else { throw Malformed() }
            blBits = Int(bl) + 8; elBits = Int(el & 0xFF) + 8; vdrBits = Int(vdr) + 8
            w.ue(bl); w.ue(el); w.ue(vdr); w.u(1, spatial); w.u(3, reserved3)
            w.u(1, 0)   // el_spatial_resampling_filter_flag
            w.u(1, 1)   // disable_residual_flag
        }
        var profile = 0
        if vdrProfile == 1 {
            profile = elResampling == 1 && disableResidual == 0 ? (vdrBits == 12 ? 7 : 4) : 8
        } else if vdrProfile == 0 && fullRange == 1 {
            profile = 5
        }

        let dmPresent = try r.u(1)
        let usePrevious = try r.u(1)
        w.u(1, dmPresent); w.u(1, usePrevious)
        if usePrevious == 1 {
            w.ue(try r.ue())
        } else {
            // Mapping
            for _ in 0 ..< 3 { w.ue(try r.ue()) }   // vdr_rpu_id, mapping colour space, chroma format
            var pivots: [[UInt64]] = []
            for _ in 0 ..< 3 {
                let count = try r.ue()
                guard count < 8 else { throw Malformed() }
                var list: [UInt64] = []
                for _ in 0 ..< Int(count) + 2 { list.append(try r.u(blBits)) }
                pivots.append(list)
            }
            let hasNLQ = formatHasDepths && disableResidual == 0
            if hasNLQ {
                guard try r.u(3) == 0 else { throw Malformed() }   // linear dead zone
                _ = try r.u(blBits); _ = try r.u(blBits)
            }
            _ = try r.ue(); _ = try r.ue()                         // partitions: written as 0 below
            let curvesStart = r.position
            for component in 0 ..< 3 {
                for _ in 0 ..< pivots[component].count - 1 {
                    switch try r.ue() {
                    case 0:
                        let order = try r.ue()
                        guard order <= 1 else { throw Malformed() }
                        if order == 0, try r.u(1) == 1 { throw Malformed() }   // interpolation: unsupported
                        for _ in 0 ..< Int(order) + 2 {
                            if coefficientType == 0 { _ = try r.se() }
                            _ = try r.u(denomBits)
                        }
                    case 1:
                        let order = try r.u(2)
                        guard order <= 2 else { throw Malformed() }
                        if coefficientType == 0 { _ = try r.se() }
                        _ = try r.u(denomBits)
                        for _ in 0 ..< (Int(order) + 1) * 7 {
                            if coefficientType == 0 { _ = try r.se() }
                            _ = try r.u(denomBits)
                        }
                    default:
                        throw Malformed()
                    }
                }
            }
            let curvesEnd = r.position
            var isFEL = false
            if hasNLQ {
                for _ in 0 ..< 3 {
                    let offset = try r.u(elBits)
                    let maxInt = try coefficientType == 0 ? r.ue() : 1
                    let maxFraction = try r.u(denomBits)
                    let slopeInt = try coefficientType == 0 ? r.ue() : 0
                    let slope = try r.u(denomBits)
                    let thresholdInt = try coefficientType == 0 ? r.ue() : 0
                    let threshold = try r.u(denomBits)
                    // A minimal enhancement layer (MEL) carries these exact values.
                    if offset != 0 || maxInt != 1 || maxFraction != 0 || slopeInt != 0 || slope != 0
                        || thresholdInt != 0 || threshold != 0 { isFEL = true }
                }
            }
            if isFEL {
                // Identity curves: one piece from 0 to the top of the base layer's range.
                for _ in 0 ..< 3 { w.ue(0); w.u(blBits, 0); w.u(blBits, (1 << UInt64(blBits)) - 1) }
                w.ue(0); w.ue(0)
                for _ in 0 ..< 3 {
                    w.ue(0); w.ue(0); w.u(1, 0)   // polynomial, first order, no interpolation
                    for value: Int64 in [0, 1] {
                        if coefficientType == 0 { w.se(value) }
                        w.u(denomBits, 0)
                    }
                }
            } else {
                for list in pivots {
                    w.ue(UInt64(list.count - 2))
                    for pivot in list { w.u(blBits, pivot) }
                }
                w.ue(0); w.ue(0)
                w.copy(from: data, bits: curvesStart ..< curvesEnd)
            }
        }

        if dmPresent == 1 {
            for _ in 0 ..< 3 { w.ue(try r.ue()) }   // metadata ids, scene refresh
            if reserved3 != 1 {                      // not compressed
                for _ in 0 ..< 9 { _ = try r.u(16) }
                for _ in 0 ..< 3 { _ = try r.u(32) }
                for _ in 0 ..< 9 { _ = try r.u(16) }
                // Profile 8.1 YCbCr→RGB and RGB→LMS matrices.
                for v: Int16 in [9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0] {
                    w.u(16, UInt64(UInt16(bitPattern: v)))
                }
                for v: UInt64 in [16_777_216, 134_217_728, 134_217_728] { w.u(32, v) }
                for v: UInt64 in [7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962] { w.u(16, v) }
                w.u(16, try r.u(16)); w.u(16, try r.u(16)); w.u(16, try r.u(16)); w.u(32, try r.u(32))
                w.u(5, try r.u(5))
                _ = try r.u(2); w.u(2, 0)            // signal_color_space: YCbCr
                w.u(2, try r.u(2)); w.u(2, try r.u(2))
                w.u(12, try r.u(12)); w.u(12, try r.u(12)); w.u(10, try r.u(10))
            }
            func extensionBlocks() throws {
                let count = try r.ue()
                guard count <= 64 else { throw Malformed() }
                w.ue(count)
                while !r.isAligned { guard try r.u(1) == 0 else { throw Malformed() } }
                w.align()
                for _ in 0 ..< count {
                    let length = try r.ue()
                    guard length < 4096 else { throw Malformed() }
                    let level = try r.u(8)
                    w.ue(length); w.u(8, level)
                    let start = r.position
                    try r.skip(Int(length) * 8)
                    w.copy(from: data, bits: start ..< r.position)
                }
            }
            try extensionBlocks()                    // CM v2.9
            if r.available >= 56 { try extensionBlocks() }   // CM v4.0
        }

        while !r.isAligned { guard try r.u(1) == 0 else { throw Malformed() } }
        guard r.available >= 40 else { throw Malformed() }
        let remainingStart = r.position
        try r.skip(r.available - 40)
        w.copy(from: data, bits: remainingStart ..< r.position)
        w.align()

        var out = w.bytes
        let crc = crc32(out[1...])
        out += [UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF), 0x80]
        out += [UInt8](repeating: 0, count: trailing)
        return (profile, out)
    }

    // MARK: Helpers

    private static func unescape(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var zeros = 0
        for b in bytes {
            if zeros >= 2 && b == 3 { zeros = 0; continue }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    private static func escape(_ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 8)
        var zeros = 0
        for b in bytes {
            if zeros >= 2 && b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// CRC-32/MPEG-2.
    private static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b) << 24
            for _ in 0 ..< 8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }
}

private struct RPUReader {
    let data: [UInt8]
    private(set) var position = 0

    init(_ data: [UInt8]) { self.data = data }

    var available: Int { data.count * 8 - position }
    var isAligned: Bool { position & 7 == 0 }

    mutating func u(_ n: Int) throws -> UInt64 {
        guard n <= 64, n <= available else { throw DolbyVisionRPU.Malformed() }
        var v: UInt64 = 0
        for _ in 0 ..< n {
            v = v << 1 | UInt64((data[position >> 3] >> (7 - UInt8(position & 7))) & 1)
            position += 1
        }
        return v
    }

    mutating func ue() throws -> UInt64 {
        var zeros = 0
        while try u(1) == 0 {
            zeros += 1
            if zeros > 32 { throw DolbyVisionRPU.Malformed() }
        }
        return (UInt64(1) << UInt64(zeros)) - 1 + (try u(zeros))
    }

    mutating func se() throws -> Int64 {
        let k = try ue()
        return k & 1 == 1 ? Int64((k + 1) / 2) : -Int64(k / 2)
    }

    mutating func skip(_ bits: Int) throws {
        guard bits >= 0, bits <= available else { throw DolbyVisionRPU.Malformed() }
        position += bits
    }
}

private struct RPUWriter {
    private(set) var bytes: [UInt8] = []
    private var count = 0

    mutating func bit(_ v: UInt64) {
        if count & 7 == 0 { bytes.append(0) }
        if v & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> UInt8(count & 7) }
        count += 1
    }

    mutating func u(_ n: Int, _ v: UInt64) {
        var i = n - 1
        while i >= 0 { bit(v >> UInt64(i)); i -= 1 }
    }

    mutating func ue(_ v: UInt64) {
        let x = v + 1
        let n = 64 - x.leadingZeroBitCount
        u(n - 1, 0)
        u(n, x)
    }

    mutating func se(_ v: Int64) { ue(v > 0 ? UInt64(2 * v - 1) : UInt64(-2 * v)) }

    mutating func align() { while count & 7 != 0 { bit(0) } }

    mutating func copy(from data: [UInt8], bits: Range<Int>) {
        for p in bits { bit(UInt64((data[p >> 3] >> (7 - UInt8(p & 7))) & 1)) }
    }
}
