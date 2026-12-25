import Foundation
import AVFoundation
import CoreMedia

/// Reads the file ahead of the playhead and hands frames to the renderers, off the main thread.
/// Three tasks run side by side: one reads the file into a video and an audio queue, and one
/// for each queue decodes (where needed) and feeds its renderer.
final class EngineFeeder: @unchecked Sendable {
    struct Status {
        var level = BufferLevel()
        var error: String?
        var videoFrames = 0
        /// Times the software decoder had to start leaving frames out.
        var slowdowns = 0
        var audioFrames = 0
    }

    /// How far ahead of the playhead frames are queued.
    private static let queueAhead = 5.0

    /// How many parts are read ahead: about 12 s, up to 4 parts and roughly 200 MB
    /// (the frames already cut out wait in `StreamQueue`).
    private let readAhead: Int
    /// The part being played from; reads far from it are dropped.
    private var readIndex = 0

    private let setup: EngineSetup
    private let cueStore: SubtitleCueStore
    private let imageCues: ImageCueStore
    /// The picture subtitle track being shown (PGS, VobSub, DVB); only that one is decoded.
    private var imageTrack: UInt64?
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
    /// Set once Apple's decoder has refused the video: FFmpeg decodes it instead.
    private var softwareVideo: SoftVideoSpec?
    /// Night mode: decoded sound gets its loud parts evened out and dialogue lifted.
    private var nightMode = false
    /// Audio shifted against the picture (positive: sound later), for files that are out of sync.
    private var audioOffsetNs: Int64 = 0
    private var pcmFormats: [String: CMAudioFormatDescription] = [:]
    /// "Renderer full" is normal while playing; log it once per start or seek.
    private var loggedFull: Set<String> = []
    var textTracks: [CinestashEngine.TextTrack] = []

    init(setup: EngineSetup, cueStore: SubtitleCueStore, imageCues: ImageCueStore, log: EngineLog) {
        self.setup = setup
        self.cueStore = cueStore
        self.imageCues = imageCues
        self.log = log
        let average = Double(setup.chunks.reduce(0) { $0 + $1.byteCount }) / Double(max(1, setup.chunks.count))
        readAhead = max(2, min(4, Int(200e6 / max(1, average))))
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

    /// Decode this picture subtitle track from the next start on (nil: none).
    func setImageTrack(_ number: UInt64?) { lock.withLock { imageTrack = number } }

    /// Play the HDR10 picture of a Dolby Vision stream from now on.
    func usePlainHEVC() { lock.withLock { plainHEVC = true } }

    /// Decode the video with FFmpeg from the next start on.
    func useSoftwareVideo(_ spec: SoftVideoSpec) { lock.withLock { softwareVideo = spec } }

    /// Takes effect from the next start or seek.
    func setNightMode(_ on: Bool) { lock.withLock { nightMode = on } }

    /// Takes effect from the next start or seek.
    func setAudioOffset(ns: Int64) { lock.withLock { audioOffsetNs = ns } }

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
            let at = Double(target) / 1e9
            current = Status(level: BufferLevel(bufferedUntil: at, videoReadUntil: at, audioUntil: at, hasAudio: audio != nil))
            loggedFull = []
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

    /// One start or seek's state. The video task alone changes the video parts, and the audio task the audio parts.
    private final class Pass: @unchecked Sendable {
        let queue: StreamQueue<MKVFrame>
        let gen: Int
        let target: Int64
        let videoRenderer: AVSampleBufferVideoRenderer
        let audioRenderer: AVSampleBufferAudioRenderer
        let synchronizer: AVSampleBufferRenderSynchronizer
        let audio: EngineAudio?
        let plain: Bool
        /// Mix surround down to stereo when the output (speakers, headphones) is stereo.
        let downmix: Bool
        let softVideo: SoftVideoDecoder?
        /// Night mode processing for decoded sound (nil when off).
        let night: NightProcessor?
        let audioOffsetNs: Int64
        let imageTrack: MKVTrack?
        let imageDecoder: SoftSubtitleDecoder?
        let tracks: [UInt64: MKVTrack]
        let wanted: Set<UInt64>
        var nextAudioNs: Int64 = 0
        var nextDecodedNs: Int64?
        // Decoded sound is sent in blocks of about 40 ms (TrueHD frames are under 1 ms each).
        var pending = Data()
        var pendingFrames = 0
        var pendingStartNs: Int64 = 0
        var pendingShape: (channels: Int, rate: Int, mask: UInt64) = (0, 0, 0)
        var lastAudioBlockNs: Int64 = .min
        var newestVideo: Double
        var effort = DecodeEffort.full
        /// The renderer made the last picture wait: decoding is comfortably ahead.
        var videoWaited = false
        var sentVideo = false
        var sentAudio = false
        var lastPictureFormat: CMVideoFormatDescription?

        init(gen: Int, target: Int64, videoRenderer: AVSampleBufferVideoRenderer, audioRenderer: AVSampleBufferAudioRenderer,
             synchronizer: AVSampleBufferRenderSynchronizer, audio: EngineAudio?, plain: Bool, downmix: Bool,
             softVideo: SoftVideoDecoder?, night: NightProcessor?, audioOffsetNs: Int64,
             imageTrack: MKVTrack?, imageDecoder: SoftSubtitleDecoder?,
             tracks: [UInt64: MKVTrack], wanted: Set<UInt64>) {
            queue = StreamQueue(startingAt: Double(target) / 1e9, hasAudio: audio != nil)
            self.gen = gen
            self.target = target
            self.videoRenderer = videoRenderer
            self.audioRenderer = audioRenderer
            self.synchronizer = synchronizer
            self.audio = audio
            self.plain = plain
            self.downmix = downmix
            self.softVideo = softVideo
            self.night = night
            self.audioOffsetNs = audioOffsetNs
            self.imageTrack = imageTrack
            self.imageDecoder = imageDecoder
            self.tracks = tracks
            self.wanted = wanted
            newestVideo = Double(target) / 1e9
        }
    }

    private func run(from target: Int64, generation gen: Int) async {
        let (videoRenderer, audioRenderer, audio, synchronizer, plain, imageNumber) = lock.withLock {
            (self.videoRenderer, self.audioRenderer, self.audio, self.synchronizer, self.plainHEVC, self.imageTrack)
        }
        let (night, audioOffsetNs, softwareVideo) = lock.withLock { (self.nightMode, self.audioOffsetNs, self.softwareVideo) }
        guard let videoRenderer, let audioRenderer, let synchronizer else { return }
        let video = setup.video
        var wanted: Set<UInt64> = [video.trackNumber]
        if let audio { wanted.insert(audio.track.number) }
        for t in textTracks { wanted.insert(t.number) }
        var tracks: [UInt64: MKVTrack] = [:]
        for t in setup.header.tracks { tracks[t.number] = t }

        audio?.decoder?.flush()
        let outputChannels = AVAudioSession.sharedInstance().maximumOutputNumberOfChannels
        let downmix = audio?.decoder != nil && outputChannels < (audio?.channels ?? 0)
        if downmix, let audio {
            log.add("Sound: \(audio.channels) ch mixed down to stereo for this output (\(outputChannels) ch)")
        }

        var softVideo: SoftVideoDecoder?
        if let spec = softwareVideo ?? video.soft {
            softVideo = SoftVideoDecoder(spec: spec, width: video.width, height: video.height, frameDurationNs: video.frameDurationNs)
            guard let softVideo else {
                lock.withLock { current.error = "Couldn't start the \(spec.label) decoder" }
                return
            }
            log.add("\(spec.label) decoder: " + (softVideo.usesHardware ? "VideoToolbox (hardware) if supported" : "software"))
        }

        var imageTrack: MKVTrack?
        var imageDecoder: SoftSubtitleDecoder?
        if let imageNumber, let track = tracks[imageNumber] {
            imageDecoder = SoftSubtitleDecoder(codecID: track.codecID, codecPrivate: track.codecPrivate,
                                               videoWidth: video.width, videoHeight: video.height)
            if imageDecoder != nil {
                imageTrack = track
                wanted.insert(imageNumber)
            } else {
                log.add("Couldn't start the picture subtitle decoder for \(track.codecID)")
            }
        }

        let pass = Pass(gen: gen, target: target, videoRenderer: videoRenderer, audioRenderer: audioRenderer,
                        synchronizer: synchronizer, audio: audio, plain: plain, downmix: downmix, softVideo: softVideo,
                        night: night && audio?.decoder != nil ? NightProcessor() : nil, audioOffsetNs: audioOffsetNs,
                        imageTrack: imageTrack, imageDecoder: imageDecoder, tracks: tracks, wanted: wanted)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                let complete: Bool
                if let demuxer = self.setup.demuxer {
                    complete = await self.runDemux(demuxer, pass)
                } else {
                    complete = await self.runChunks(pass)
                }
                // After an error or a seek the queues stay open; the other tasks stop by themselves.
                guard complete else { return }
                self.update(pass.gen) { $0.level.readerFull = true }
                pass.queue.end()
            }
            group.addTask { await self.runVideo(pass) }
            group.addTask { await self.runAudio(pass) }
        }
        if isCurrent(gen), status.level.finished { log.add("Reached the end of the file") }
    }

    /// Changes the status, unless another start or seek has taken over.
    private func update(_ gen: Int, _ change: (inout Status) -> Void) {
        lock.withLock { if generation == gen { change(&current) } }
    }

    /// The next frame in a queue, waiting for the reader if needed. Nil at the end or if this read was cancelled.
    private func nextFrame(_ kind: StreamQueue<MKVFrame>.Kind, _ p: Pass) async -> MKVFrame? {
        while isCurrent(p.gen) {
            switch p.queue.next(kind) {
            case .frame(let frame): return unpacked(frame, p)
            case .ended: return nil
            case .empty:
                if status.error != nil { return nil }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        return nil
    }

    private func runVideo(_ p: Pass) async {
        while let frame = await nextFrame(.video, p) {
            guard await feedVideo(frame, p) else { return }
        }
        await finishVideo(p)
    }

    private func runAudio(_ p: Pass) async {
        if let audio = p.audio {
            while let frame = await nextFrame(.audio, p) {
                guard await feedAudio(frame, audio: audio, p) else { return }
            }
        }
        await finishAudio(p)
    }

    /// MKV and MP4: parts of about 4 s read straight from the file.
    private func runChunks(_ p: Pass) async -> Bool {
        let chunks = setup.chunks
        var index = chunks.lastIndex { $0.startNs <= p.target } ?? 0
        log.add("Reading from part \(index) of \(chunks.count), \(readAhead) parts ahead")
        var loggedPart = false
        while index < chunks.count {
            guard isCurrent(p.gen) else { return false }
            let data: Data
            lock.withLock { readIndex = index }
            do {
                data = try await chunkData(index)
            } catch {
                guard isCurrent(p.gen) else { return false }
                update(p.gen) { $0.error = "Couldn't read the file: \(error.localizedDescription)" }
                return false
            }
            for ahead in 1 ... readAhead where index + ahead < chunks.count { prefetch(index + ahead) }

            let frames = setup.chunks[index].samples.map { Self.mp4Frames($0, in: data, ranges: setup.chunks[index].ranges, wanted: p.wanted) }
                ?? MatroskaReader.frames(in: data, scale: setup.header.timestampScale, tracks: p.wanted)
            if !loggedPart {
                loggedPart = true
                let videoCount = frames.filter { $0.track == setup.video.trackNumber }.count
                let keyframes = frames.filter { $0.track == setup.video.trackNumber && $0.keyframe }.count
                log.add("Part \(index): \(frames.count) frames (\(videoCount) video, \(keyframes) keyframes)")
            }
            for frame in frames {
                guard await queue(frame, p) else { return false }
            }
            index += 1
        }
        return true
    }

    /// Other containers, read by FFmpeg packet by packet.
    private func runDemux(_ demuxer: FFDemuxer, _ p: Pass) async -> Bool {
        await demuxer.seek(toNs: p.target)
        log.add(String(format: "Reading with FFmpeg from %.1f s", Double(p.target) / 1e9))
        var lastTimes: [Int: Int64] = [:]
        var count = 0
        while true {
            guard isCurrent(p.gen) else { return false }
            let gen = p.gen
            let (packets, ended, error) = await demuxer.read(48, isCurrent: { [weak self] in self?.isCurrent(gen) ?? false })
            guard isCurrent(p.gen) else { return false }
            if let error {
                update(p.gen) { $0.error = "Couldn't read the file: \(error)" }
                return false
            }
            for packet in packets {
                let number = UInt64(packet.stream + 1)
                guard p.wanted.contains(number) else { continue }
                let time = (packet.ptsUs ?? packet.dtsUs).map { $0 * 1000 } ?? lastTimes[packet.stream] ?? 0
                lastTimes[packet.stream] = time
                var frame = MKVFrame(track: number, timeNs: time, keyframe: packet.keyframe, data: packet.data,
                                     durationNs: packet.durationUs * 1000)
                frame.dtsNs = packet.dtsUs.map { $0 * 1000 }
                frame.ptsKnown = packet.ptsUs != nil
                if count < 3 && number == setup.video.trackNumber {
                    count += 1
                    log.add(String(format: "Video packet at %.2f s (%ld bytes, keyframe: %@)", Double(time) / 1e9,
                                   packet.data.count, packet.keyframe ? "yes" : "no"))
                }
                guard await queue(frame, p) else { return false }
            }
            if ended { break }
        }
        return true
    }

    /// The end of the video: the last pictures held in the decoder.
    private func finishVideo(_ p: Pass) async {
        guard isCurrent(p.gen), status.error == nil else { return }
        if let soft = p.softVideo {
            for picture in soft.decode(nil, ptsNs: nil, dtsNs: nil, keyframe: false) {
                guard await enqueuePicture(picture, p) else { return }
            }
        }
        update(p.gen) { $0.level.videoFinished = true }
    }

    /// The end of the sound: the last block held back.
    private func finishAudio(_ p: Pass) async {
        guard isCurrent(p.gen), status.error == nil else { return }
        if p.pendingFrames > 0, let audio = p.audio {
            let out = SoftAudioDecoder.Output(pcm: p.pending, frames: p.pendingFrames, channels: p.pendingShape.channels,
                                              sampleRate: p.pendingShape.rate, mask: p.pendingShape.mask)
            if let sample = makePCMSample(out, atNs: p.pendingStartNs, audio: audio) {
                guard await waitForRoom(.audio, pts: Double(p.pendingStartNs) / 1e9, p),
                      enqueueAudio(sample, p) else { return }
            }
            p.pending = Data()
            p.pendingFrames = 0
        }
        update(p.gen) { $0.level.audioFinished = true }
    }

    /// Undoes the track's compression or header stripping, if it has any.
    private func unpacked(_ input: MKVFrame, _ p: Pass) -> MKVFrame {
        guard let track = p.tracks[input.track], track.hasContentEncoding else { return input }
        return MKVFrame(track: input.track, timeNs: input.timeNs, keyframe: input.keyframe,
                        data: track.decodedFrame(input.data), durationNs: input.durationNs,
                        dtsNs: input.dtsNs, ptsKnown: input.ptsKnown)
    }

    /// Reader: puts a video or audio frame in its queue, waiting while both are well filled, and
    /// stores subtitles straight away. Returns false if this read was cancelled.
    private func queue(_ input: MKVFrame, _ p: Pass) async -> Bool {
        let isVideo = input.track == setup.video.trackNumber
        if isVideo || input.track == p.audio?.track.number {
            var waited = false
            while p.queue.isFull(now: clock(p)) {
                guard isCurrent(p.gen) else { return false }
                if !waited {
                    waited = true
                    update(p.gen) { $0.level.readerFull = true }
                }
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            guard isCurrent(p.gen) else { return false }
            p.queue.add(input, bytes: input.data.count, at: Double(input.timeNs) / 1e9, to: isVideo ? .video : .audio)
            let readUntil = p.queue.videoUntil
            update(p.gen) {
                $0.level.videoReadUntil = readUntil
                $0.level.readerFull = false
            }
            return true
        }
        let frame = unpacked(input, p)
        guard !frame.data.isEmpty else { return true }
        if let imageTrack = p.imageTrack, frame.track == imageTrack.number {
            if let cue = p.imageDecoder?.decode(frame.data, ptsNs: frame.timeNs, durationNs: frame.durationNs) {
                imageCues.add(imageTrack.number, cue)
            }
            return true
        }
        if let t = textTracks.first(where: { $0.number == frame.track }),
           let cue = SubtitleParser.cue(fromMKV: frame, codecID: t.codecID, defaultDurationNs: t.defaultDurationNs) {
            cueStore.add("mkv:\(t.number)", [cue])
        }
        return true
    }

    /// The playhead, or the start point until the clock is running.
    private func clock(_ p: Pass) -> Double {
        let now = p.synchronizer.currentTime().seconds
        return now.isFinite ? now : Double(p.target) / 1e9
    }

    /// Hands one video frame to its decoder. Returns false if this read was cancelled.
    private func feedVideo(_ frame: MKVFrame, _ p: Pass) async -> Bool {
        guard !frame.data.isEmpty else { return true }
        let video = setup.video
        if let soft = p.softVideo {
            adjustEffort(soft, p)
            let pictures = soft.decode(frame.data, ptsNs: frame.ptsKnown ? frame.timeNs : nil, dtsNs: frame.dtsNs,
                                       keyframe: frame.keyframe)
            for picture in pictures {
                guard await enqueuePicture(picture, p) else { return false }
            }
            return true
        }
        guard let sample = makeVideoSample(frame, video: video, plain: p.plain, hidden: frame.timeNs < p.target - 1_000_000)
        else {
            if !p.sentVideo { log.add("Couldn't wrap a video frame (\(frame.data.count) bytes)") }
            return true
        }
        let pts = Double(frame.timeNs) / 1e9
        guard await waitForRoom(.video, pts: pts, p), enqueueVideo(sample, p) else { return false }
        if !p.sentVideo {
            p.sentVideo = true
            log.add(String(format: "First video frame sent (%.2f s, keyframe: %@)", pts, frame.keyframe ? "yes" : "no"))
        }
        noteVideo(until: pts + Double(video.frameDurationNs) / 1e9, p)
        return true
    }

    /// Leaves out frames while software decoding can't keep up, and goes back to all of them once it can.
    private func adjustEffort(_ soft: SoftVideoDecoder, _ p: Pass) {
        let next = p.effort.next(ahead: p.newestVideo - clock(p), playing: p.synchronizer.rate > 0,
                                 limited: !p.videoWaited && !p.queue.isEmpty(.video))
        guard next != p.effort else { return }
        if p.effort == .full {
            update(p.gen) { $0.slowdowns += 1 }
            log.add("Decoding can't keep up: leaving out some frames")
        }
        p.effort = next
        soft.set(next)
    }

    private func noteVideo(until end: Double, _ p: Pass) {
        p.newestVideo = max(p.newestVideo, end)
        let newest = p.newestVideo
        update(p.gen) {
            $0.level.bufferedUntil = newest
            $0.videoFrames += 1
        }
    }

    // Handing over happens under the lock, so nothing from before a seek arrives after its flush.
    private func enqueueVideo(_ sample: CMSampleBuffer, _ p: Pass) -> Bool {
        lock.withLock {
            guard generation == p.gen else { return false }
            p.videoRenderer.enqueue(sample)
            return true
        }
    }

    private func enqueueAudio(_ sample: CMSampleBuffer, _ p: Pass) -> Bool {
        lock.withLock {
            guard generation == p.gen else { return false }
            p.audioRenderer.enqueue(sample)
            return true
        }
    }

    /// A picture from FFmpeg's decoder: shown unless it's before the seek target.
    private func enqueuePicture(_ picture: SoftVideoDecoder.Picture, _ p: Pass) async -> Bool {
        guard picture.ptsNs >= p.target - 1_000_000 else { return true }
        let video = setup.video
        if p.lastPictureFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(p.lastPictureFormat!, imageBuffer: picture.buffer) {
            var made: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: picture.buffer,
                                                         formatDescriptionOut: &made)
            p.lastPictureFormat = made
        }
        guard let format = p.lastPictureFormat else { return true }
        var timing = CMSampleTimingInfo(duration: CMTime(value: video.frameDurationNs, timescale: 1_000_000_000),
                                        presentationTimeStamp: CMTime(value: picture.ptsNs, timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: picture.buffer,
                                                       formatDescription: format, sampleTiming: &timing,
                                                       sampleBufferOut: &sample) == noErr, let sample else { return true }
        let pts = Double(picture.ptsNs) / 1e9
        guard await waitForRoom(.video, pts: pts, p), enqueueVideo(sample, p) else { return false }
        if !p.sentVideo {
            p.sentVideo = true
            log.add(String(format: "First decoded picture sent (%.2f s, %ld×%ld)", pts,
                           CVPixelBufferGetWidth(picture.buffer), CVPixelBufferGetHeight(picture.buffer)))
        }
        noteVideo(until: pts + Double(video.frameDurationNs) / 1e9, p)
        return true
    }

    private func feedAudio(_ frame: MKVFrame, audio: EngineAudio, _ p: Pass) async -> Bool {
        guard !frame.data.isEmpty else { return true }
        let startNs: Int64
        let made: CMSampleBuffer?
        if let decoder = audio.decoder {
            // Decoded here. The sound runs on continuously from where it started; it's lined up
            // with the file's times again only after a gap.
            guard var out = decoder.decode(frame.data) else { return true }
            if let night = p.night { out = night.process(out) }
            out = p.downmix ? SoftAudioDecoder.downmixToStereo(out) : SoftAudioDecoder.limitPeaks(out)
            let lengthNs = Int64(Double(out.frames) * 1e9 / Double(out.sampleRate))
            let pieceNs: Int64
            if let next = p.nextDecodedNs, abs(frame.timeNs - next) < 500_000_000 {
                pieceNs = next
            } else {
                // DTS comes out one frame late (the parser waits for the next frame to start).
                pieceNs = decoder.kind == .dts ? frame.timeNs - lengthNs : frame.timeNs
            }
            p.nextDecodedNs = pieceNs + lengthNs
            guard pieceNs >= p.target - 20_000_000 else { return true }

            var ready: SoftAudioDecoder.Output?
            var readyStart: Int64 = 0
            let shape = (channels: out.channels, rate: out.sampleRate, mask: out.mask)
            let pendingEnd = p.pendingStartNs + Int64(Double(p.pendingFrames) * 1e9 / Double(max(1, p.pendingShape.rate)))
            if p.pendingFrames > 0 && (shape != p.pendingShape || abs(pieceNs - pendingEnd) > 2_000_000) {
                // A change of layout or a jump in time: send what's held so far first.
                ready = SoftAudioDecoder.Output(pcm: p.pending, frames: p.pendingFrames, channels: p.pendingShape.channels,
                                                sampleRate: p.pendingShape.rate, mask: p.pendingShape.mask)
                readyStart = p.pendingStartNs
                p.pending = Data()
                p.pendingFrames = 0
            }
            if p.pendingFrames == 0 {
                p.pendingStartNs = pieceNs
                p.pendingShape = shape
            }
            p.pending.append(out.pcm)
            p.pendingFrames += out.frames
            if ready == nil && p.pendingFrames * 25 >= out.sampleRate {
                ready = SoftAudioDecoder.Output(pcm: p.pending, frames: p.pendingFrames, channels: p.pendingShape.channels,
                                                sampleRate: p.pendingShape.rate, mask: p.pendingShape.mask)
                readyStart = p.pendingStartNs
                p.pending = Data()
                p.pendingFrames = 0
            }
            guard let ready else { return true }
            startNs = readyStart + p.audioOffsetNs
            made = makePCMSample(ready, atNs: startNs, audio: audio)
        } else if let config = audio.config {
            // Laced frames share their block's time; space them by their length. The file's times are
            // rounded (often to the millisecond), so a packet that follows on closely is placed exactly
            // where the last one ended: tiny gaps and overlaps make Apple's renderer patch the sound,
            // which is heard as crackling. The file's time is used again only after a real jump.
            if frame.timeNs == p.lastAudioBlockNs || (p.nextAudioNs > 0 && abs(frame.timeNs - p.nextAudioNs) < 15_000_000) {
                startNs = p.nextAudioNs
            } else {
                startNs = frame.timeNs
            }
            p.lastAudioBlockNs = frame.timeNs
            let samples = config.duration(of: frame.data)
            p.nextAudioNs = startNs + Int64(Double(samples) * 1e9 / Double(max(1, config.sampleRate)))
            guard startNs >= p.target - 20_000_000 else { return true }
            made = makeAudioSample(frame.data, atNs: startNs + p.audioOffsetNs, samples: samples, audio: audio)
        } else {
            return true
        }
        guard let sample = made else { return true }
        let shownNs = audio.decoder != nil ? startNs : startNs + p.audioOffsetNs
        guard await waitForRoom(.audio, pts: Double(shownNs) / 1e9, p), enqueueAudio(sample, p) else { return false }
        update(p.gen) {
            $0.level.audioUntil = max($0.level.audioUntil, Double(shownNs) / 1e9)
            $0.audioFrames += 1
        }
        if !p.sentAudio {
            p.sentAudio = true
            log.add(String(format: "First audio frame sent (%.2f s, %ld bytes)", Double(startNs) / 1e9, frame.data.count))
        }
        return true
    }

    /// Waits until the renderer takes more and the frame is within `queueAhead` of the playhead.
    /// Returns false if this read was cancelled meanwhile.
    private func waitForRoom(_ kind: StreamQueue<MKVFrame>.Kind, pts: Double, _ p: Pass) async -> Bool {
        let full: WritableKeyPath<Status, Bool> = kind == .video ? \.level.videoFull : \.level.audioFull
        var waited = false
        while true {
            guard isCurrent(p.gen) else { return false }
            let isReady = kind == .video ? p.videoRenderer.isReadyForMoreMediaData : p.audioRenderer.isReadyForMoreMediaData
            if isReady && pts - clock(p) < Self.queueAhead {
                if kind == .video { p.videoWaited = waited }
                if waited { update(p.gen) { $0[keyPath: full] = false } }
                return true
            }
            // While paused for buffering, Apple's renderers only take a second or two before
            // saying they're full: say so, or playback never begins.
            if !waited {
                waited = true
                update(p.gen) { $0[keyPath: full] = true }
            }
            if !isReady {
                let name = kind == .video ? "Video" : "Audio"
                if lock.withLock({ loggedFull.insert(name).inserted }) { log.add("\(name) renderer full") }
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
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
        guard let block = Self.blockBuffer(out.pcm) else { return nil }
        var sample: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: out.frames,
            presentationTimeStamp: CMTime(value: start, timescale: 1_000_000_000),
            packetDescriptions: nil, sampleBufferOut: &sample)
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
