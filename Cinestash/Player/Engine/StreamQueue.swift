import Foundation

/// Frames read from the file and waiting for their decoder, in one queue for video and one for
/// audio. The reader fills both; each is emptied at its own pace, so a full video decoder never
/// holds up the sound, or the other way round.
final class StreamQueue<Frame>: @unchecked Sendable {
    enum Kind { case video, audio }
    enum Next { case frame(Frame), empty, ended }

    /// How far past the playhead both queues are filled. More than the longest wait after a stall (8 s).
    static var target: Double { 10 }
    /// Most memory the queues use…
    static var byteLimit: Int { 128 << 20 }
    /// …unless one of them is empty: then its frames are further on in the file, so read on for them.
    static var hardByteLimit: Int { 192 << 20 }

    private struct Lane {
        var items: [(frame: Frame, bytes: Int)] = []
        var head = 0
        var until: Double
        var isEmpty: Bool { head == items.count }

        mutating func take() -> (frame: Frame, bytes: Int)? {
            guard !isEmpty else { return nil }
            let item = items[head]
            head += 1
            // Let go of the frames already taken now and then, not every time.
            if head == items.count || head >= 64 {
                items.removeFirst(head)
                head = 0
            }
            return item
        }
    }

    private let lock = NSLock()
    private let hasAudio: Bool
    private var video: Lane
    private var audio: Lane
    private var bytes = 0
    private var ended = false

    init(startingAt seconds: Double, hasAudio: Bool) {
        video = Lane(until: seconds)
        audio = Lane(until: seconds)
        self.hasAudio = hasAudio
    }

    /// Whether the reader should wait before adding more.
    func isFull(now: Double) -> Bool {
        lock.withLock {
            if bytes >= Self.hardByteLimit { return true }
            let missing = video.isEmpty || (hasAudio && audio.isEmpty)
            if bytes >= Self.byteLimit && !missing { return true }
            return video.until - now >= Self.target && (!hasAudio || audio.until - now >= Self.target)
        }
    }

    func add(_ frame: Frame, bytes size: Int, at seconds: Double, to kind: Kind) {
        lock.withLock {
            bytes += size
            if kind == .video {
                video.items.append((frame, size))
                video.until = max(video.until, seconds)
            } else {
                audio.items.append((frame, size))
                audio.until = max(audio.until, seconds)
            }
        }
    }

    func next(_ kind: Kind) -> Next {
        lock.withLock {
            guard let item = kind == .video ? video.take() : audio.take() else { return ended ? .ended : .empty }
            bytes -= item.bytes
            return .frame(item.frame)
        }
    }

    func isEmpty(_ kind: Kind) -> Bool { lock.withLock { kind == .video ? video.isEmpty : audio.isEmpty } }

    /// No more frames are coming.
    func end() { lock.withLock { ended = true } }

    /// Latest video time read so far, in seconds.
    var videoUntil: Double { lock.withLock { video.until } }
}

/// What's ready to play, and the rules for starting and for stopping to wait.
struct BufferLevel {
    /// Video handed to the decoder, up to this time (seconds).
    var bufferedUntil: Double = 0
    /// Video read from the file, up to this time (including what's been handed over).
    var videoReadUntil: Double = 0
    /// Sound handed to the renderer, up to this time.
    var audioUntil: Double = 0
    var hasAudio = false
    /// The renderer has all it will take for now.
    var videoFull = false
    var audioFull = false
    /// The reader has filled its queues or reached the end of the file.
    var readerFull = false
    var videoFinished = false
    var audioFinished = false
    var finished: Bool { videoFinished && audioFinished }

    /// Enough video to play `needed` seconds. While the clock is stopped Apple's renderer may only
    /// take a second or so, so when it's full the frames waiting behind it count too.
    func videoReady(now: Double, needed: Double) -> Bool {
        if videoFinished { return true }
        let ahead = bufferedUntil - now
        if ahead >= needed { return true }
        // The reader can't go further and the decoder has had everything read: waiting won't bring more.
        if readerFull && ahead > 0.2 && videoReadUntil - bufferedUntil < 0.1 { return true }
        return videoFull && ahead > 0.2 && (readerFull || videoReadUntil - now >= needed)
    }

    func audioReady(now: Double, needed: Double) -> Bool {
        !hasAudio || audioFinished || audioFull || audioUntil - now >= min(needed, 1)
    }

    /// Too little video left to carry on.
    func isRunningDry(now: Double) -> Bool { !videoFinished && bufferedUntil - now < 0.25 }
}

/// How much work the software video decoder does. Phones decode most formats faster than they
/// play, but some (4K, 10-bit, high frame rates) can fall behind: then the frames nothing else
/// depends on are left out, so the picture gets a little less smooth instead of the film stopping.
enum DecodeEffort: Int32 {
    case full = 0, skipFrames = 1, skipFramesAndFilter = 2

    /// - ahead: seconds of decoded video ahead of the playhead.
    /// - limited: decoding is what's holding things up (frames are waiting, and the renderer took the last one at once).
    func next(ahead: Double, playing: Bool, limited: Bool) -> DecodeEffort {
        guard playing, limited else { return ahead > 0.7 || !playing ? .full : self }
        if ahead < 0.6 { return .skipFramesAndFilter }
        if ahead < 1.2 { return self == .skipFramesAndFilter && ahead < 1 ? self : .skipFrames }
        return ahead > 2 ? .full : self == .skipFramesAndFilter ? .skipFrames : self
    }
}
