import Foundation
import CoreMedia
import VideoToolbox

/// Which videos Apple's decoder is known not to take, found out before playing them.
enum AppleVideoSupport {
    /// H.264 profiles beyond 8-bit 4:2:0: High 10, High 4:2:2, High 4:4:4 and CAVLC 4:4:4.
    private static let unsupportedH264: Set<UInt8> = [110, 122, 244, 44]

    static func isUnsupportedH264(avcC: [UInt8]) -> Bool { avcC.count > 1 && unsupportedH264.contains(avcC[1]) }

    static func refuses(_ track: MKVTrack, format: CMVideoFormatDescription) -> Bool {
        // AV1 has no software decoder in our FFmpeg build, so there'd be nothing to switch to.
        guard track.codecID != "V_AV1" else { return false }
        if track.codecID == "V_MPEG4/ISO/AVC", isUnsupportedH264(avcC: Array(track.codecPrivate)) { return true }
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil, imageBufferAttributes: nil,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        // Only a plain "can't": other errors can pass, and the hardware is far better when it works.
        return status == kVTCouldNotFindVideoDecoderErr || status == kVTVideoDecoderUnsupportedDataFormatErr
    }
}
