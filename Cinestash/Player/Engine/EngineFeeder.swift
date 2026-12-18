import Foundation
import AVFoundation
import CoreMedia

/// Reads the file ahead of the playhead and hands frames to the renderers, off the main thread.
final class EngineFeeder: @unchecked Sendable {
    struct Status {
        /// Latest presentation time (seconds) of the video queued for the decoder.
        var bufferedUntil: Double = 0
        /// Every frame to the end of the file has been queued.
        var finished = false
        var error: String?
        /// A renderer has all it will take for now ("video" or "audio"), so there's enough to play.
        var rendererFull: String?
        var videoFrames = 0
        var audioFrames = 0
    }

    /// How far ahead of the playhead frames are queued.
    private static let queueAhead = 5.0

    /// How many parts are read ahead: about 12 s, up to 4 parts and roughly 280 MB.
    private let readAhead: Int
    /// The part being played from; reads far from it are dropped.
    private var readIndex = 0

    private let setup: EngineSetup
    private let cueStore: SubtitleCueStore
    private let log: EngineLog
    private let lock = NSLock()
    private var current = Status()
    private var generation = 0
    private var task: Task<Void, Never>?
    private var prefetched: [Int: Task<Data, Error>] = [:]
    private var videoRenderer: AVSampleBufferVideoRenderer?
    private var audioRenderer: AVSampleBufferAudioRenderer?
    private var audio: EngineAudio?
    private var synchronizer: AVSampleBufferRenderSynchronizer?
    private var plainHEVC = false
    private var pcmFormats: [String: CMAudioFormatDescription] = [:]
    private var pcmBlocks = 0
    /// "Renderer full" is normal while playing; log it once per start or seek.
    private var loggedFull: Set<String> = []
    var textTracks: [CinestashEngine.TextTrack] = []

    init(setup: EngineSetup, cueStore: SubtitleCueStore, log: EngineLog) {
        self.setup = setup
        self.cueStore = cueStore
        self.log = log
        let average = Double(setup.chunks.reduce(0) { $0 + $1.byteCount }) / Double(max(1, setup.chunks.count))
        readAhead = max(2, min(4, Int(280e6 / max(1, average))))
    }

    var status: Status { lock.withLock { current } }

    func configure(video: AVSampleBufferVideoRenderer, audio audioRenderer: AVSampleBufferAudioRenderer,
                   audioSetup: EngineAudio?, synchronizer: AVSampleBufferRenderSynchronizer) {
        lock.withLock {
            self.videoRenderer = video
            self.audioRenderer = audioRenderer
            self.audio = audioSetup
            self.synchronizer = synchronizer
        }
    }

    /// Play the HDR10 picture of a Dolby Vision stream from now on.
    func usePlainHEVC() { lock.withLock { plainHEVC = true } }

    func stop() {
        lock.withLock {
            generation += 1
            task?.cancel()
            task = nil
        }
    }

    func start(atNs target: Int64) {
        let gen: Int = lock.withLock {
            generation += 1
            current = Status(bufferedUntil: Double(target) / 1e9)
            loggedFull = []
            pcmBlocks = 0
            return generation
        }
        let task = Task.detached(priority: .userInitiated) { [self] in await self.run(from: target, generation: gen) }
        lock.withLock { self.task = task }
    }

    private func isCurrent(_ gen: Int) -> Bool { lock.withLock { generation == gen } && !Task.isCancelled }

    // MARK: Reading

    /// Cuts an MP4 part's samples out of its joined reads.
    private static func mp4Frames(_ samples: [MP4Sample], in data: Data, ranges: [Range<Int64>], wanted: Set<UInt64>) -> [MKVFrame] {
        var bases: [Int64] = []
        var total: Int64 = 0
        for r in ranges {
            bases.append(total)
            total += r.upperBound - r.lowerBound
        }
        var frames: [MKVFrame] = []
        frames.reserveCapacity(samples.count)
        var r = 0
        for s in samples where wanted.contains(s.track) {
            // Samples are in file order, as are the ranges.
            while r < ranges.count && s.offset >= ranges[r].upperBound { r += 1 }
            guard r < ranges.count, s.offset >= ranges[r].lowerBound else { continue }
            let from = Int(bases[r] + s.offset - ranges[r].lowerBound) + data.startIndex
            let to = from + Int(s.size)
            guard s.size > 0, to <= data.endIndex else { continue }
            frames.append(MKVFrame(track: s.track, timeNs: s.ptsNs, keyframe: s.keyframe, data: data.subdata(in: from ..< to)))
        }
        return frames
    }

    private func chunkData(_ index: Int) async throws -> Data {
        let task = prefetch(index)
        do {
            return try await task.value
        } catch {
            lock.withLock { prefetched[index] = nil }
            throw error
        }
    }

    @discardableResult
    private func prefetch(_ index: Int) -> Task<Data, Error> {
        lock.withLock {
            if let existing = prefetched[index] { return existing }
            let source = setup.source
            let ranges = setup.chunks[index].ranges
            let log = self.log
            let task = Task.detached(priority: .userInitiated) { () throws -> Data in
                let began = Date()
                do {
                    // MP4 parts can be a few separate stretches of the file: read them all at once, joined in order.
                    var data: Data
                    if ranges.count == 1 {
                        data = try await source.read(ranges[0])
                    } else {
                        let pieces = try await withThrowingTaskGroup(of: (Int, Data).self) { group -> [Data] in
                            for (i, range) in ranges.enumerated() { group.addTask { (i, try await source.read(range)) } }
                            var parts = [Data](repeating: Data(), count: ranges.count)
                            for try await (i, part) in group { parts[i] = part }
                            return parts
                        }
                        data = Data(capacity: pieces.reduce(0) { $0 + $1.count })
                        for piece in pieces { data.append(piece) }
                    }
                    let seconds = Date().timeIntervalSince(began)
                    log.add(String(format: "Read part %ld: %.1f MB in %.2f s (%.0f Mbit/s)", index, Double(data.count) / 1e6,
                                   seconds, Double(data.count) * 8 / max(0.001, seconds) / 1e6))
                    return data
                } catch {
                    if !(error is CancellationError) { log.add("Read part \(index) failed: \(error.localizedDescription)") }
                    throw error
                }
            }
            prefetched[index] = task
            // 4K chunks can be 40 MB each: keep only the few around the playhead.
            let around = readIndex, window = readAhead
            for key in prefetched.keys where key < around - 1 || key > around + window {
                prefetched[key]?.cancel()
                prefetched[key] = nil
            }
            return task
        }
    }

    private func run(from target: Int64, generation gen: Int) async {
        let chunks = setup.chunks
        var index = chunks.lastIndex { $0.startNs <= target } ?? 0
        let (videoRenderer, audioRenderer, audio, synchronizer, plain) = lock.withLock {
            (self.videoRenderer, self.audioRenderer, self.audio, self.synchronizer, self.plainHEVC)
        }
        guard let videoRenderer, let audioRenderer, let synchronizer else { return }
        let video = setup.video
        var wanted: Set<UInt64> = [video.trackNumber]
        if let audio { wanted.insert(audio.track.number) }
        for t in textTracks { wanted.insert(t.number) }

        var nextAudioNs: Int64 = 0
        var nextDecodedNs: Int64?
        audio?.decoder?.flush()
        // Decoded sound is sent in blocks of about 40 ms (TrueHD frames are under 1 ms each).
        var pending = Data()
        var pendingFrames = 0
        var pendingStartNs: Int64 = 0
        var pendingShape: (channels: Int, rate: Int, mask: UInt64) = (0, 0, 0)
        // Mix surround down to stereo when the output (speakers, headphones) is stereo.
        let outputChannels = AVAudioSession.sharedInstance().maximumOutputNumberOfChannels
        let downmix = audio?.decoder != nil && outputChannels < (audio?.channels ?? 0)
        if downmix, let audio {
            log.add("Sound: \(audio.channels) ch mixed down to stereo for this output (\(outputChannels) ch)")
        }
        var lastAudioBlockNs: Int64 = .min
        var newestVideo = Double(target) / 1e9
        var sentVideo = false
        var sentAudio = false
        log.add("Reading from part \(index) of \(chunks.count), \(readAhead) parts ahead")

        while index < chunks.count {
            guard isCurrent(gen) else { return }
            let data: Data
            lock.withLock { readIndex = index }
            do {
                data = try await chunkData(index)
            } catch {
                guard isCurrent(gen) else { return }
                lock.withLock { current.error = "Couldn't read the file: \(error.localizedDescription)" }
                return
            }
            for ahead in 1 ... readAhead where index + ahead < chunks.count { prefetch(index + ahead) }

            let frames = setup.chunks[index].samples.map { Self.mp4Frames($0, in: data, ranges: setup.chunks[index].ranges, wanted: wanted) }
                ?? MatroskaReader.frames(in: data, scale: setup.header.timestampScale, tracks: wanted)
            if !sentVideo {
                let videoCount = frames.filter { $0.track == video.trackNumber }.count
                let keyframes = frames.filter { $0.track == video.trackNumber && $0.keyframe }.count
                log.add("Part \(index): \(frames.count) frames (\(videoCount) video, \(keyframes) keyframes)")
            }
            for t in textTracks {
                let cues = frames.filter { $0.track == t.number }.compactMap {
                    SubtitleParser.cue(fromMKV: $0, codecID: t.codecID, defaultDurationNs: t.defaultDurationNs)
                }
                if !cues.isEmpty { cueStore.add("mkv:\(t.number)", cues) }
            }

            for frame in frames {
                if frame.track == video.trackNumber {
                    guard let sample = makeVideoSample(frame, video: video, plain: plain, hidden: frame.timeNs < target - 1_000_000)
                    else {
                        if !sentVideo { log.add("Couldn't wrap a video frame (\(frame.data.count) bytes)") }
                        continue
                    }
                    let pts = Double(frame.timeNs) / 1e9
                    guard await waitForRoom(videoRenderer.isReadyForMoreMediaData, pts: pts, synchronizer: synchronizer,
                                            generation: gen, name: "video", ready: { videoRenderer.isReadyForMoreMediaData }) else { return }
                    videoRenderer.enqueue(sample)
                    if !sentVideo {
                        sentVideo = true
                        log.add(String(format: "First video frame sent (%.2f s, keyframe: %@)", pts, frame.keyframe ? "yes" : "no"))
                    }
                    let end = pts + Double(video.frameDurationNs) / 1e9
                    newestVideo = max(newestVideo, end)
                    let newest = newestVideo
                    lock.withLock {
                        current.bufferedUntil = newest
                        current.videoFrames += 1
                    }
                } else if let audio, frame.track == audio.track.number {
                    let startNs: Int64
                    let made: CMSampleBuffer?
                    if let decoder = audio.decoder {
                        // TrueHD / DTS: decoded here. The sound runs on continuously from where it
                        // started; it's lined up with the file's times again only after a gap.
                        guard var out = decoder.decode(frame.data) else { continue }
                        if downmix { out = SoftAudioDecoder.downmixToStereo(out) }
                        let lengthNs = Int64(Double(out.frames) * 1e9 / Double(out.sampleRate))
                        let pieceNs: Int64
                        if let next = nextDecodedNs, abs(frame.timeNs - next) < 500_000_000 {
                            pieceNs = next
                        } else {
                            // DTS comes out one frame late (the decoder waits for the next frame to start).
                            pieceNs = decoder.kind == .dts ? frame.timeNs - lengthNs : frame.timeNs
                        }
                        nextDecodedNs = pieceNs + lengthNs
                        guard pieceNs >= target - 20_000_000 else { continue }

                        var ready: SoftAudioDecoder.Output?
                        var readyStart: Int64 = 0
                        let shape = (channels: out.channels, rate: out.sampleRate, mask: out.mask)
                        let pendingEnd = pendingStartNs + Int64(Double(pendingFrames) * 1e9 / Double(max(1, pendingShape.rate)))
                        if pendingFrames > 0 && (shape != pendingShape || abs(pieceNs - pendingEnd) > 2_000_000) {
                            // A change of layout or a jump in time: send what's held so far first.
                            ready = SoftAudioDecoder.Output(pcm: pending, frames: pendingFrames, channels: pendingShape.channels,
                                                            sampleRate: pendingShape.rate, mask: pendingShape.mask)
                            readyStart = pendingStartNs
                            pending = Data()
                            pendingFrames = 0
                        }
                        if pendingFrames == 0 {
                            pendingStartNs = pieceNs
                            pendingShape = shape
                        }
                        pending.append(out.pcm)
                        pendingFrames += out.frames
                        if ready == nil && pendingFrames * 25 >= out.sampleRate {
                            ready = SoftAudioDecoder.Output(pcm: pending, frames: pendingFrames, channels: pendingShape.channels,
                                                            sampleRate: pendingShape.rate, mask: pendingShape.mask)
                            readyStart = pendingStartNs
                            pending = Data()
                            pendingFrames = 0
                        }
                        guard let ready else { continue }
                        startNs = readyStart
                        made = makePCMSample(ready, atNs: readyStart, audio: audio)
                    } else if let config = audio.config {
                        // Laced frames share their block's time; space them by their length.
                        startNs = frame.timeNs == lastAudioBlockNs ? nextAudioNs : frame.timeNs
                        lastAudioBlockNs = frame.timeNs
                        let samples = config.duration(of: frame.data)
                        nextAudioNs = startNs + Int64(Double(samples) * 1e9 / Double(max(1, config.sampleRate)))
                        guard startNs >= target - 20_000_000 else { continue }
                        made = makeAudioSample(frame.data, atNs: startNs, samples: samples, audio: audio)
                    } else {
                        continue
                    }
                    guard let sample = made else { continue }
                    guard await waitForRoom(audioRenderer.isReadyForMoreMediaData, pts: Double(startNs) / 1e9,
                                            synchronizer: synchronizer, generation: gen, name: "audio",
                                            ready: { audioRenderer.isReadyForMoreMediaData }) else { return }
                    audioRenderer.enqueue(sample)
                    lock.withLock { current.audioFrames += 1 }
                    if !sentAudio {
                        sentAudio = true
                        log.add(String(format: "First audio frame sent (%.2f s, %ld bytes)", Double(startNs) / 1e9, frame.data.count))
                    }
                }
            }
            index += 1
        }
        if isCurrent(gen) {
            lock.withLock { current.finished = true }
            log.add("Reached the end of the file")
        }
    }

    /// Waits until the renderer takes more and the frame is within `queueAhead` of the playhead.
    /// Returns false if this read was cancelled meanwhile.
    private func waitForRoom(_ initiallyReady: Bool, pts: Double, synchronizer: AVSampleBufferRenderSynchronizer,
                             generation gen: Int, name: String, ready: () -> Bool) async -> Bool {
        var isReady = initiallyReady
        while true {
            guard isCurrent(gen) else { return false }
            let now = synchronizer.currentTime().seconds
            if isReady && (!now.isFinite || pts - now < Self.queueAhead) {
                lock.withLock { if current.rendererFull != nil { current.rendererFull = nil } }
                return true
            }
            // While paused for buffering, Apple's renderers only take a second or two before
            // saying they're full. That's enough to start: say so, or playback never begins.
            if !isReady {
                let first: Bool = lock.withLock {
                    current.rendererFull = name
                    return loggedFull.insert(name).inserted
                }
                if first { log.add("\(name.capitalized) renderer full") }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
            isReady = ready()
        }
    }

    // MARK: Sample buffers

    private func makeVideoSample(_ frame: MKVFrame, video: EngineVideo, plain: Bool, hidden: Bool) -> CMSampleBuffer? {
        let payload: Data
        if plain || video.stripDolbyVision {
            payload = HLSRemuxSession.removeDolbyVisionNALs(frame.data, lengthSize: video.lengthSize)
        } else if video.convertDolbyVision {
            payload = DolbyVisionRPU.convertSample(frame.data, lengthSize: video.lengthSize)
        } else {
            payload = frame.data
        }
        let format = plain ? (video.plainFormat ?? video.format) : video.format
        guard !payload.isEmpty, let block = Self.blockBuffer(payload) else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: video.frameDurationNs, timescale: 1_000_000_000),
                                        presentationTimeStamp: CMTime(value: frame.timeNs, timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var size = payload.count
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                               sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                               sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { return nil }
        if !frame.keyframe { Self.mark(sample, kCMSampleAttachmentKey_NotSync) }
        // Frames before a seek target are decoded (later frames depend on them) but not shown.
        if hidden { Self.mark(sample, kCMSampleAttachmentKey_DoNotDisplay) }
        return sample
    }

    private func makeAudioSample(_ data: Data, atNs start: Int64, samples: Int, audio: EngineAudio) -> CMSampleBuffer? {
        guard !data.isEmpty, let block = Self.blockBuffer(data) else { return nil }
        let framesPerPacket = Int(CMAudioFormatDescriptionGetStreamBasicDescription(audio.format)?.pointee.mFramesPerPacket ?? 0)
        var packet = AudioStreamPacketDescription(mStartOffset: 0,
                                                  mVariableFramesInPacket: samples == framesPerPacket ? 0 : UInt32(samples),
                                                  mDataByteSize: UInt32(data.count))
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: audio.format, sampleCount: 1,
            presentationTimeStamp: CMTime(value: start, timescale: 1_000_000_000),
            packetDescriptions: &packet, sampleBufferOut: &sample)
        return status == noErr ? sample : nil
    }

    /// Decoded PCM, in the track's format unless the stream changed layout part-way.
    private func makePCMSample(_ out: SoftAudioDecoder.Output, atNs start: Int64, audio: EngineAudio) -> CMSampleBuffer? {
        var format = audio.format
        if out.channels != audio.channels || out.sampleRate != audio.sampleRate {
            let key = "\(out.channels)/\(out.sampleRate)/\(out.mask)"
            if let cached = lock.withLock({ pcmFormats[key] }) {
                format = cached
            } else if let made = SoftAudioDecoder.pcmFormat(channels: out.channels, sampleRate: out.sampleRate, mask: out.mask) {
                lock.withLock { pcmFormats[key] = made }
                log.add("Decoded sound is \(out.channels) ch at \(out.sampleRate) Hz")
                format = made
            } else {
                return nil
            }
        }
        let (pcm, peak) = SoftAudioDecoder.int16(out.pcm)
        let blocks: Int = lock.withLock {
            pcmBlocks += 1
            return pcmBlocks
        }
        // How loud the decoded sound is: shows whether the decoder gives real sound or silence.
        if blocks <= 3 || blocks % 250 == 0 {
            log.add(String(format: "Sound block %ld at %.2f s: %ld frames, level %.0f%%", blocks, Double(start) / 1e9,
                           out.frames, Double(peak) * 100))
        }
        guard let block = Self.blockBuffer(pcm) else { return nil }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: out.frames,
            presentationTimeStamp: CMTime(value: start, timescale: 1_000_000_000),
            packetDescriptions: nil, sampleBufferOut: &sample)
        if status != noErr { log.add("Couldn't wrap decoded sound (error \(status))") }
        return status == noErr ? sample : nil
    }

    private static func blockBuffer(_ data: Data) -> CMBlockBuffer? {
        let length = data.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let status: OSStatus = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        return status == noErr ? block : nil
    }

    private static func mark(_ sample: CMSampleBuffer, _ key: CFString) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let yes: CFBoolean = kCFBooleanTrue
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(), Unmanaged.passUnretained(yes).toOpaque())
    }
}
