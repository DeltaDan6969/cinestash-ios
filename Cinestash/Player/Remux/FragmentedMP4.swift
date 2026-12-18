import Foundation

/// Builds ISO-BMFF boxes for fragmented MP4 (the format HLS streams use).
struct BoxWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes += [UInt8(v >> 8), UInt8(v & 0xFF)] }
    mutating func u32(_ v: UInt32) {
        bytes += [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(v & 0xFFFF_FFFF)) }
    mutating func fourCC(_ s: String) { bytes += Array(s.utf8.prefix(4)) }
    mutating func zeros(_ n: Int) { bytes += [UInt8](repeating: 0, count: n) }
    mutating func raw(_ b: [UInt8]) { bytes += b }

    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
        var w = BoxWriter()
        w.u32(UInt32(8 + body.count))
        w.fourCC(type)
        w.raw(body)
        return w.bytes
    }

    static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ body: [UInt8]) -> [UInt8] {
        var w = BoxWriter()
        w.u8(version)
        w.u8(UInt8((flags >> 16) & 0xFF)); w.u8(UInt8((flags >> 8) & 0xFF)); w.u8(UInt8(flags & 0xFF))
        w.raw(body)
        return box(type, w.bytes)
    }

    static let identityMatrix: [UInt32] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
}

/// The video track as it will be described to Apple's player.
struct RemuxVideoConfig {
    let sampleEntryType: String        // "hvc1", "dvh1" or "avc1"
    /// "hvcC" for HEVC, "avcC" for H.264.
    let configBoxType: String
    /// The decoder configuration record (hvcC or avcC, as the MKV's CodecPrivate holds it).
    let hvcC: [UInt8]
    let dolbyVision: DolbyVisionConfig?
    let width: Int
    let height: Int
    let timescale: UInt32
    /// Duration of one frame in `timescale` units (0 when unknown).
    let frameDuration: Int64
    /// Drop Dolby Vision enhancement-layer and metadata NAL units (types 62 and 63), leaving
    /// plain HDR10. Used for dual-layer profile 7, which Apple devices can't decode.
    var stripDolbyVisionNALs = false
    /// Convert Dolby Vision profile 7 metadata to profile 8.1 and drop the enhancement layer.
    var convertDolbyVisionToProfile81 = false
    /// 16 (PQ) or 18 (HLG): written as a colour box (BT.2020) so Apple's player knows the
    /// video is HDR and switches the screen into HDR mode. Nil for SDR and Dolby Vision profile 5.
    var colourTransfer: Int? = nil

    /// Bytes in each NAL unit's length prefix inside a sample.
    var nalLengthSize: Int {
        if configBoxType == "avcC" { return hvcC.count > 4 ? Int(hvcC[4] & 3) + 1 : 4 }
        return hvcC.count > 21 ? Int(hvcC[21] & 3) + 1 : 4
    }
}

/// One sample ready to be written into a fragment.
struct RemuxSample {
    var duration: UInt32
    var size: UInt32
    var flags: UInt32
    var compositionOffset: Int32
}

enum FragmentedMP4 {
    static let videoTrackID: UInt32 = 1
    static let audioTrackID: UInt32 = 2

    static let syncSampleFlags: UInt32 = 0x0200_0000
    static let nonSyncSampleFlags: UInt32 = 0x0101_0000

    // MARK: Init segment

    static func initSegment(video: RemuxVideoConfig, audio: RemuxAudioConfig) -> Data {
        var brands = BoxWriter()
        brands.fourCC("iso6"); brands.u32(1)
        for b in ["iso6", "iso5", "mp41", "cmfc"] { brands.fourCC(b) }
        if video.dolbyVision != nil { brands.fourCC("dby1") }
        let ftyp = BoxWriter.box("ftyp", brands.bytes)

        var mvhd = BoxWriter()
        mvhd.u32(0); mvhd.u32(0); mvhd.u32(1000); mvhd.u32(0)
        mvhd.u32(0x0001_0000); mvhd.u16(0x0100); mvhd.zeros(10)
        for m in BoxWriter.identityMatrix { mvhd.u32(m) }
        mvhd.zeros(24)
        mvhd.u32(3)
        let mvhdBox = BoxWriter.fullBox("mvhd", version: 0, flags: 0, mvhd.bytes)

        let videoTrak = trak(id: videoTrackID, isVideo: true, timescale: video.timescale,
                             width: video.width, height: video.height, sampleEntry: videoSampleEntry(video))
        let audioTrak = trak(id: audioTrackID, isVideo: false, timescale: UInt32(audio.sampleRate),
                             width: 0, height: 0, sampleEntry: audioSampleEntry(audio))

        var mvex: [UInt8] = []
        for id in [videoTrackID, audioTrackID] {
            var trex = BoxWriter()
            trex.u32(id); trex.u32(1); trex.u32(0); trex.u32(0); trex.u32(0)
            mvex += BoxWriter.fullBox("trex", version: 0, flags: 0, trex.bytes)
        }
        let moov = BoxWriter.box("moov", mvhdBox + videoTrak + audioTrak + BoxWriter.box("mvex", mvex))
        return Data(ftyp + moov)
    }

    private static func trak(id: UInt32, isVideo: Bool, timescale: UInt32, width: Int, height: Int,
                             sampleEntry: [UInt8]) -> [UInt8] {
        var tkhd = BoxWriter()
        tkhd.u32(0); tkhd.u32(0); tkhd.u32(id); tkhd.u32(0); tkhd.u32(0)
        tkhd.zeros(8)
        tkhd.u16(0); tkhd.u16(isVideo ? 0 : 1)       // layer, alternate group
        tkhd.u16(isVideo ? 0 : 0x0100); tkhd.u16(0)  // volume
        for m in BoxWriter.identityMatrix { tkhd.u32(m) }
        tkhd.u32(UInt32(width) << 16); tkhd.u32(UInt32(height) << 16)
        let tkhdBox = BoxWriter.fullBox("tkhd", version: 0, flags: 3, tkhd.bytes)

        var mdhd = BoxWriter()
        mdhd.u32(0); mdhd.u32(0); mdhd.u32(timescale); mdhd.u32(0)
        mdhd.u16(0x55C4); mdhd.u16(0)                // "und"
        let mdhdBox = BoxWriter.fullBox("mdhd", version: 0, flags: 0, mdhd.bytes)

        var hdlr = BoxWriter()
        hdlr.u32(0); hdlr.fourCC(isVideo ? "vide" : "soun"); hdlr.zeros(12)
        hdlr.raw(Array((isVideo ? "VideoHandler" : "SoundHandler").utf8) + [0])
        let hdlrBox = BoxWriter.fullBox("hdlr", version: 0, flags: 0, hdlr.bytes)

        let mediaHeader = isVideo
            ? BoxWriter.fullBox("vmhd", version: 0, flags: 1, [UInt8](repeating: 0, count: 8))
            : BoxWriter.fullBox("smhd", version: 0, flags: 0, [0, 0, 0, 0])
        var dref = BoxWriter()
        dref.u32(1)
        dref.raw(BoxWriter.fullBox("url ", version: 0, flags: 1, []))
        let dinf = BoxWriter.box("dinf", BoxWriter.fullBox("dref", version: 0, flags: 0, dref.bytes))

        var stsd = BoxWriter()
        stsd.u32(1)
        stsd.raw(sampleEntry)
        let stbl = BoxWriter.box("stbl",
            BoxWriter.fullBox("stsd", version: 0, flags: 0, stsd.bytes)
            + BoxWriter.fullBox("stts", version: 0, flags: 0, [0, 0, 0, 0])
            + BoxWriter.fullBox("stsc", version: 0, flags: 0, [0, 0, 0, 0])
            + BoxWriter.fullBox("stsz", version: 0, flags: 0, [0, 0, 0, 0, 0, 0, 0, 0])
            + BoxWriter.fullBox("stco", version: 0, flags: 0, [0, 0, 0, 0]))
        let minf = BoxWriter.box("minf", mediaHeader + dinf + stbl)
        let mdia = BoxWriter.box("mdia", mdhdBox + hdlrBox + minf)
        return BoxWriter.box("trak", tkhdBox + mdia)
    }

    private static func videoSampleEntry(_ v: RemuxVideoConfig) -> [UInt8] {
        var w = BoxWriter()
        w.zeros(6); w.u16(1)                         // reserved, data_reference_index
        w.u16(0); w.u16(0); w.zeros(12)              // pre_defined, reserved, pre_defined
        w.u16(UInt16(clamping: v.width)); w.u16(UInt16(clamping: v.height))
        w.u32(0x0048_0000); w.u32(0x0048_0000)       // 72 dpi
        w.u32(0); w.u16(1)                           // reserved, frame_count
        w.zeros(32)                                  // compressorname
        w.u16(0x0018); w.u16(0xFFFF)                 // depth, pre_defined = -1
        w.raw(BoxWriter.box(v.configBoxType, v.hvcC))
        if let dv = v.dolbyVision { w.raw(BoxWriter.box(dv.boxType, dv.record)) }
        if let transfer = v.colourTransfer {
            var colr = BoxWriter()
            colr.raw(Array("nclx".utf8))
            colr.u16(9); colr.u16(UInt16(transfer)); colr.u16(9)   // BT.2020 primaries and matrix
            colr.raw([0])                                           // limited range
            w.raw(BoxWriter.box("colr", colr.bytes))
        }
        return BoxWriter.box(v.sampleEntryType, w.bytes)
    }

    private static func audioSampleEntry(_ a: RemuxAudioConfig) -> [UInt8] {
        var w = BoxWriter()
        w.zeros(6); w.u16(1)
        w.zeros(8)                                   // version, revision, vendor
        w.u16(UInt16(clamping: a.channels)); w.u16(16)
        w.u16(0); w.u16(0)
        w.u32(UInt32(min(a.sampleRate, 65535)) << 16)
        w.raw(BoxWriter.box(a.configBox.type, a.configBox.payload))
        return BoxWriter.box(a.sampleEntryType, w.bytes)
    }

    // MARK: Media segment

    struct TrackRun {
        let trackID: UInt32
        let baseDecodeTime: UInt64
        let samples: [RemuxSample]
        let data: [Data]
    }

    static func mediaSegment(sequence: UInt32, runs: [TrackRun]) -> Data {
        let runs = runs.filter { !$0.samples.isEmpty }
        func moof(offsets: [Int32]) -> [UInt8] {
            var mfhd = BoxWriter()
            mfhd.u32(sequence)
            var body = BoxWriter.fullBox("mfhd", version: 0, flags: 0, mfhd.bytes)
            for (index, run) in runs.enumerated() {
                var tfhd = BoxWriter()
                tfhd.u32(run.trackID)
                var tfdt = BoxWriter()
                tfdt.u64(run.baseDecodeTime)
                var trun = BoxWriter()
                trun.u32(UInt32(run.samples.count))
                trun.i32(offsets[index])
                for s in run.samples {
                    trun.u32(s.duration); trun.u32(s.size); trun.u32(s.flags); trun.i32(s.compositionOffset)
                }
                body += BoxWriter.box("traf",
                    BoxWriter.fullBox("tfhd", version: 0, flags: 0x02_0000, tfhd.bytes)     // default-base-is-moof
                    + BoxWriter.fullBox("tfdt", version: 1, flags: 0, tfdt.bytes)
                    + BoxWriter.fullBox("trun", version: 1, flags: 0x000F01, trun.bytes))   // offset, duration, size, flags, cts
            }
            return BoxWriter.box("moof", body)
        }

        let moofSize = moof(offsets: Array(repeating: 0, count: runs.count)).count
        var offsets: [Int32] = []
        var cursor = moofSize + 8
        for run in runs {
            offsets.append(Int32(cursor))
            cursor += run.data.reduce(0) { $0 + $1.count }
        }
        var out = Data(moof(offsets: offsets))
        var header = BoxWriter()
        header.u32(UInt32(8 + cursor - moofSize - 8)); header.fourCC("mdat")
        out.append(contentsOf: header.bytes)
        for run in runs { for d in run.data { out.append(d) } }
        return out
    }

    // MARK: Codec strings for HLS

    /// "avc1.PPCCLL" from an avcC record (profile, constraint flags, level).
    static func avcCodecString(_ avcC: [UInt8]) -> String? {
        guard avcC.count >= 4, avcC[0] == 1 else { return nil }
        return String(format: "avc1.%02X%02X%02X", avcC[1], avcC[2], avcC[3])
    }

    /// "hvc1.2.4.L153.B0" from an HEVCDecoderConfigurationRecord.
    static func hevcCodecString(_ hvcC: [UInt8], prefix: String = "hvc1") -> String? {
        guard hvcC.count >= 13 else { return nil }
        let space = Int(hvcC[1] >> 6)
        let tier = (hvcC[1] >> 5) & 1
        let profile = Int(hvcC[1] & 0x1F)
        var compat: UInt32 = 0
        for i in 0 ..< 4 { compat = compat << 8 | UInt32(hvcC[2 + i]) }
        var reversed: UInt32 = 0
        for i in 0 ..< 32 where (compat >> UInt32(i)) & 1 == 1 { reversed |= 1 << UInt32(31 - i) }
        let level = Int(hvcC[12])
        var constraints = Array(hvcC[6 ..< 12])
        while let last = constraints.last, last == 0 { constraints.removeLast() }
        var s = "\(prefix).\(["", "A", "B", "C"][space])\(profile).\(String(reversed, radix: 16, uppercase: true))."
        s += "\(tier == 1 ? "H" : "L")\(level)"
        for c in constraints { s += "." + String(c, radix: 16, uppercase: true) }
        return s
    }

    /// Profile, level and base-layer compatibility from a dvcC/dvvC record.
    static func dolbyVisionInfo(_ record: [UInt8]) -> (profile: Int, level: Int, compatibility: Int)? {
        guard record.count >= 5 else { return nil }
        let profile = Int(record[2] >> 1)
        let level = Int(record[2] & 1) << 5 | Int(record[3] >> 3)
        let compatibility = Int(record[4] >> 4)
        return (profile, level, compatibility)
    }
}
