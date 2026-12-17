import Foundation

/// Reads colour information from the HEVC stream itself (its SPS), for files whose MKV
/// header doesn't say whether they're HDR.
enum HEVCInfo {
    /// Transfer characteristics from the SPS in an hvcC record: 16 = PQ (HDR10/Dolby Vision),
    /// 18 = HLG, 1 = SDR. Nil when the stream doesn't say.
    static func transfer(hvcC: [UInt8]) -> Int? {
        guard let sps = firstNAL(type: 33, in: hvcC) else { return nil }
        return transfer(sps: sps)
    }

    /// The first NAL unit of a type from an hvcC record's arrays.
    static func firstNAL(type: UInt8, in hvcC: [UInt8]) -> [UInt8]? {
        guard hvcC.count > 23 else { return nil }
        var i = 23
        for _ in 0 ..< Int(hvcC[22]) {
            guard i + 3 <= hvcC.count else { return nil }
            let nalType = hvcC[i] & 0x3F
            let count = Int(hvcC[i + 1]) << 8 | Int(hvcC[i + 2])
            i += 3
            for _ in 0 ..< count {
                guard i + 2 <= hvcC.count else { return nil }
                let length = Int(hvcC[i]) << 8 | Int(hvcC[i + 1])
                i += 2
                guard i + length <= hvcC.count else { return nil }
                if nalType == type { return Array(hvcC[i ..< i + length]) }
                i += length
            }
        }
        return nil
    }

    /// Removes emulation-prevention bytes (00 00 03 → 00 00).
    private static func unescape(_ nal: ArraySlice<UInt8>) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(nal.count)
        var zeros = 0
        for byte in nal {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    // Follows the SPS syntax in ITU-T H.265 section 7.3.2.2 as far as the VUI colour description.
    static func transfer(sps nal: [UInt8]) -> Int? {
        guard nal.count > 3 else { return nil }
        var b = BitReader(unescape(nal[2...]))
        b.skip(4)
        let maxSubLayers = Int(b.read(3))
        b.skip(1)
        b.skip(96)   // general profile, tier and level
        var profilePresent: [Bool] = []
        var levelPresent: [Bool] = []
        for _ in 0 ..< maxSubLayers {
            profilePresent.append(b.flag())
            levelPresent.append(b.flag())
        }
        if maxSubLayers > 0 { for _ in maxSubLayers ..< 8 { b.skip(2) } }
        for i in 0 ..< maxSubLayers {
            if profilePresent[i] { b.skip(88) }
            if levelPresent[i] { b.skip(8) }
        }
        _ = b.ue()                       // sps_seq_parameter_set_id
        if b.ue() == 3 { b.skip(1) }     // chroma_format_idc, separate_colour_plane_flag
        _ = b.ue(); _ = b.ue()           // width, height
        if b.flag() { for _ in 0 ..< 4 { _ = b.ue() } }   // conformance window
        _ = b.ue(); _ = b.ue()           // bit depths
        let log2MaxPOC = b.ue() + 4
        let orderingAll = b.flag()
        for _ in (orderingAll ? 0 : maxSubLayers) ... maxSubLayers { _ = b.ue(); _ = b.ue(); _ = b.ue() }
        for _ in 0 ..< 6 { _ = b.ue() }  // block sizes, transform hierarchy depths
        if b.flag(), b.flag() {          // scaling_list_enabled, sps_scaling_list_data_present
            for sizeID in 0 ..< 4 {
                for _ in stride(from: 0, to: 6, by: sizeID == 3 ? 3 : 1) {
                    if !b.flag() {
                        _ = b.ue()
                    } else {
                        let coefficients = min(64, 1 << (4 + (sizeID << 1)))
                        if sizeID > 1 { _ = b.ue() }
                        for _ in 0 ..< coefficients { _ = b.ue() }
                    }
                }
            }
        }
        b.skip(2)                        // amp, sample adaptive offset
        if b.flag() { b.skip(8); _ = b.ue(); _ = b.ue(); b.skip(1) }   // PCM
        let sets = b.ue()
        guard sets <= 64 else { return nil }
        var deltaPocs: [Int] = []
        for index in 0 ..< sets {
            let predicted = index != 0 && b.flag()
            if predicted {
                b.skip(1); _ = b.ue()
                var count = 0
                for _ in 0 ... deltaPocs[index - 1] {
                    let used = b.flag()
                    let useDelta = used ? true : b.flag()
                    if used || useDelta { count += 1 }
                }
                deltaPocs.append(count)
            } else {
                let negative = b.ue(), positive = b.ue()
                guard negative + positive <= 32 else { return nil }
                for _ in 0 ..< negative + positive { _ = b.ue(); b.skip(1) }
                deltaPocs.append(negative + positive)
            }
        }
        if b.flag() {                    // long-term reference pictures
            let count = b.ue()
            guard count <= 32 else { return nil }
            for _ in 0 ..< count { b.skip(log2MaxPOC + 1) }
        }
        b.skip(2)                        // temporal MVP, strong intra smoothing
        guard b.flag() else { return nil }                       // vui_parameters_present
        if b.flag(), b.read(8) == 255 { b.skip(32) }             // aspect ratio
        if b.flag() { b.skip(1) }                                // overscan
        guard b.flag() else { return nil }                       // video_signal_type_present
        b.skip(4)
        guard b.flag() else { return nil }                       // colour_description_present
        b.skip(8)
        let transfer = Int(b.read(8))
        return b.remaining >= 0 ? transfer : nil
    }
}

extension BitReader {
    /// Exp-Golomb unsigned value. (Signed values are skipped with this too: same length.)
    mutating func ue() -> Int {
        var zeros = 0
        while !flag() {
            zeros += 1
            if zeros > 31 || remaining <= 0 { return 0 }
        }
        return (1 << zeros) - 1 + Int(read(zeros))
    }
}
