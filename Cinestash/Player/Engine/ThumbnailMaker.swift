import Foundation
import CoreMedia
import CoreImage
import VideoToolbox

/// Small preview pictures for the scrub bar. For a time, it finds the nearest keyframe before it,
/// reads only that frame (MP4) or the start of its cluster (MKV), and decodes it on its own
/// decoder, so playback isn't disturbed. HDR and Dolby Vision frames come out as SDR pictures.
actor ThumbnailMaker {
    private enum Spot {
        case sample(MP4Sample)
        case cluster(start: Int64, end: Int64)
    }

    private let setup: EngineSetup
    private let spots: [(timeNs: Int64, spot: Spot)]
    private var cache: [Int: CGImage] = [:]
    private var order: [Int] = []
    private var session: VTDecompressionSession?
    private var sessionFailed = false
    private let context = CIContext(options: [.cacheIntermediates: false])
    /// The newest request; older ones still waiting are dropped.
    private var latest = 0
    private static let width: CGFloat = 320

    /// Nil when the video is decoded by FFmpeg or read through FFmpeg (no thumbnails then).
    init?(setup: EngineSetup) {
        guard setup.video.soft == nil, setup.demuxer == nil else { return nil }
        self.setup = setup
        let video = setup.video.trackNumber
        if setup.chunks.contains(where: { $0.samples != nil }) {
            let keyframes = setup.chunks.flatMap { $0.samples ?? [] }.filter { $0.track == video && $0.keyframe }
            spots = keyframes.sorted { $0.ptsNs < $1.ptsNs }.map { (timeNs: $0.ptsNs, spot: Spot.sample($0)) }
        } else {
            let cues = setup.header.cues
            var list: [(timeNs: Int64, spot: Spot)] = []
            for (i, cue) in cues.enumerated() {
                let next = i + 1 < cues.count ? cues[i + 1].clusterPosition : setup.header.clustersEnd
                let end = min(next, cue.clusterPosition + 4 << 20, setup.source.size)
                if end > cue.clusterPosition { list.append((timeNs: cue.timeNs, spot: Spot.cluster(start: cue.clusterPosition, end: end))) }
            }
            spots = list.sorted { $0.timeNs < $1.timeNs }
        }
        if spots.isEmpty { return nil }
    }

    /// The picture nearest before `seconds`, or nil (superseded by a newer request, or it failed).
    func image(at seconds: Double) async -> CGImage? {
        let index = spotIndex(atNs: Int64(seconds * 1e9))
        if let cached = cache[index] { return cached }
        latest += 1
        let ticket = latest
        // Let a quick drag settle before reading anything.
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard ticket == latest else { return cache[index] }
        guard let image = await make(index) else { return nil }
        cache[index] = image
        order.append(index)
        if order.count > 120 { cache[order.removeFirst()] = nil }
        return image
    }

    private func spotIndex(atNs time: Int64) -> Int {
        var low = 0, high = spots.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if spots[mid].timeNs <= time { low = mid } else { high = mid - 1 }
        }
        return low
    }

    private func make(_ index: Int) async -> CGImage? {
        guard !sessionFailed else { return nil }
        let video = setup.video
        var frame: Data?
        var timeNs = spots[index].timeNs
        switch spots[index].spot {
        case .sample(let sample):
            frame = try? await setup.source.read(sample.offset ..< sample.offset + Int64(sample.size))
        case .cluster(let start, let end):
            guard let data = try? await setup.source.read(start ..< end) else { return nil }
            let frames = MatroskaReader.frames(in: data, scale: setup.header.timestampScale, tracks: [video.trackNumber])
            if let first = frames.first(where: { $0.keyframe }) ?? frames.first {
                let track = setup.header.tracks.first { $0.number == video.trackNumber }
                if let track, track.hasContentEncoding { frame = track.decodedFrame(first.data) } else { frame = first.data }
                timeNs = first.timeNs
            }
        }
        guard var payload = frame, !payload.isEmpty else { return nil }
        if video.isDolbyVision || video.stripDolbyVision || video.convertDolbyVision {
            payload = HLSRemuxSession.removeDolbyVisionNALs(payload, lengthSize: video.lengthSize)
        }
        let format = video.plainFormat ?? video.format
        guard let session = makeSession(format), let sample = Self.sampleBuffer(payload, format: format, timeNs: timeNs) else { return nil }
        let box = PixelBox()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { box.set(image) }
        }
        VTDecompressionSessionFinishDelayedFrames(session)
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard status == noErr, let pixels = box.get() else { return nil }
        return render(pixels)
    }

    private func makeSession(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
        if let session { return session }
        var made: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                                                  decoderSpecification: nil, imageBufferAttributes: nil,
                                                  outputCallback: nil, decompressionSessionOut: &made)
        guard status == noErr, let made else {
            sessionFailed = true
            return nil
        }
        session = made
        return made
    }

    /// Scaled down to thumbnail size, in standard range (CoreImage maps HDR down using the colour tags).
    private func render(_ pixels: CVImageBuffer) -> CGImage? {
        var image = CIImage(cvImageBuffer: pixels)
        let extent = image.extent
        guard extent.width > 0 else { return nil }
        let scale = Self.width / extent.width
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        return context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: srgb)
    }

    private static func sampleBuffer(_ data: Data, format: CMVideoFormatDescription, timeNs: Int64) -> CMSampleBuffer? {
        let length = data.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied: OSStatus = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: timeNs, timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                               sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }
}

/// Holds the decoded picture handed back by VideoToolbox's callback.
private final class PixelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var image: CVImageBuffer?
    func set(_ value: CVImageBuffer) { lock.withLock { image = value } }
    func get() -> CVImageBuffer? { lock.withLock { image } }
}
