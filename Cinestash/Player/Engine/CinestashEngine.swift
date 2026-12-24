import Foundation
import AVFoundation
import CoreMedia
import UIKit

/// Cinestash's own player engine. It reads MKV files itself and hands the compressed video
/// and audio straight to the device's hardware decoders, with no repackaging step:
///
/// - video: HEVC, H.264 and AV1, in SDR, HDR10, HLG and Dolby Vision (profiles 5 and 8 as
///   they are; Blu-ray profile 7 converted to 8.1 on the fly);
/// - audio: Dolby Digital, Dolby Digital Plus (with Atmos) and AAC.
///
/// Frames go to an `AVSampleBufferDisplayLayer` and an `AVSampleBufferAudioRenderer`, kept in
/// step by an `AVSampleBufferRenderSynchronizer`.
@MainActor
final class CinestashEngine {
    enum State: Equatable { case buffering, playing, paused, ended, failed }

    struct AudioChoice: Identifiable, Hashable {
        let number: UInt64
        let title: String
        var id: UInt64 { number }
    }

    struct TextTrack {
        let number: UInt64
        let title: String
        let codecID: String
        let defaultDurationNs: Int64
        /// Blu-ray (PGS), DVD (VobSub) or DVB picture subtitles, drawn from `imageCues`.
        var isImage = false
    }

    let displayLayer = AVSampleBufferDisplayLayer()
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }

    private let setup: EngineSetup
    private let feeder: EngineFeeder
    let log: EngineLog
    private var lastLoggedState: State?
    private var lastVideoStatus: AVQueuedSampleBufferRenderingStatus = .unknown
    let cueStore: SubtitleCueStore
    let imageCues: ImageCueStore
    /// The picture subtitle track being shown, if any.
    private(set) var imageTrack: UInt64?

    /// "Dolby Vision", "Dolby Atmos", "HDR10"…
    var features: [String] {
        guard let audio = audioSetup else { return setup.features }
        if audio.decoder != nil { return setup.features + [audio.label] }
        return setup.features + (audio.isAtmos ? ["Dolby Atmos"] : [])
    }
    let audioChoices: [AudioChoice]
    let textTracks: [TextTrack]
    let imageTracks: [TextTrack]
    private(set) var audioSetup: EngineAudio?
    var currentAudio: UInt64? { audioSetup?.track.number }
    var duration: Double { Double(setup.header.durationNs) / 1e9 }
    /// The video's pixel size, for "fill screen".
    var videoSize: CGSize { CGSize(width: setup.video.width, height: setup.video.height) }

    /// What the TV should switch its picture mode to; nil when FFmpeg makes the picture.
    var displayFormat: (format: CMVideoFormatDescription, frameRate: Float)? {
        guard setup.video.soft == nil, setup.video.frameDurationNs > 0 else { return nil }
        return (setup.video.format, Float(1e9 / Double(setup.video.frameDurationNs)))
    }

    private(set) var state: State = .buffering
    private(set) var errorText: String?
    private var wantsToPlay = true
    private var rate: Float = 1
    private var observers: [NSObjectProtocol] = []
    /// Set once the first picture has been shown, so a later decoder failure can try plain HDR10.
    private var triedPlainHEVC = false
    /// Set once FFmpeg has taken over from Apple's decoder.
    private var softwareVideo: SoftVideoSpec?
    private var inBackground = false
    private var resumeAt: Double?
    private var lastRecovery: Date?
    private var bufferingSince: Date?
    private var startedAt = Date()
    /// Chapter marks from the file, in time order (empty when it has none).
    private(set) var chapters: [MKVChapter]
    /// Scrub bar previews (nil when the video is decoded by FFmpeg).
    private(set) lazy var thumbnails: ThumbnailMaker? = ThumbnailMaker(setup: setup)
    /// Set while Picture in Picture is showing: playback carries on with the app in the background.
    var keepsPlayingInBackground = false
    /// Night mode: the sound is decoded here so it can be evened out (Atmos plays as its 5.1/7.1 mix).
    private(set) var nightMode = false
    /// Sound shifted against the picture, in seconds (positive: later).
    private(set) var audioDelay: Double = 0
    /// Seconds of video queued before playing starts: short after a start or seek, longer after
    /// running out mid-film (so a slow connection doesn't stop and start every few seconds).
    private var neededAhead = 1.2
    private var stalls = 0
    /// When there was enough video to start but not yet enough sound.
    private var waitingForSoundSince: Date?
    private var didStart = false
    private var fontTask: Task<Void, Never>?

    private init(setup: EngineSetup, log: EngineLog) {
        self.setup = setup
        self.log = log
        chapters = setup.header.chapters ?? []
        let store = SubtitleCueStore()
        cueStore = store
        let images = ImageCueStore()
        imageCues = images
        feeder = EngineFeeder(setup: setup, cueStore: store, imageCues: images, log: log)
        audioChoices = setup.playableAudio.map { AudioChoice(number: $0.number, title: RemuxTrackChoice.label($0)) }
        textTracks = setup.header.tracks
            .filter { $0.kind == .subtitle && SubtitleParser.textCodecs.contains($0.codecID) && $0.framesReadable }
            .map { TextTrack(number: $0.number, title: RemuxTrackChoice.label($0), codecID: $0.codecID,
                             defaultDurationNs: Int64($0.defaultDurationNs)) }
        imageTracks = setup.header.tracks
            .filter { $0.kind == .subtitle && SoftSubtitleDecoder.canDecode($0.codecID) && $0.framesReadable }
            .map { TextTrack(number: $0.number, title: RemuxTrackChoice.label($0), codecID: $0.codecID,
                             defaultDurationNs: Int64($0.defaultDurationNs), isImage: true) }
        audioSetup = setup.initialAudio
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        // Ask for HDR output where the SDK offers it (iOS 17+: `wantsExtendedDynamicRangeContent`).
        let edr = NSSelectorFromString("setWantsExtendedDynamicRangeContent:")
        if displayLayer.responds(to: edr) { displayLayer.setValue(true, forKey: "wantsExtendedDynamicRangeContent") }
        // iOS 26: `preferredDynamicRange = .high`.
        let range = NSSelectorFromString("setPreferredDynamicRange:")
        if displayLayer.responds(to: range) { displayLayer.setValue("high", forKey: "preferredDynamicRange") }
        synchronizer.addRenderer(videoRenderer)
        synchronizer.addRenderer(audioRenderer)
        feeder.textTracks = textTracks
        for track in setup.header.tracks where track.kind == .subtitle && SubtitleParser.isStyled(track.codecID) {
            store.setScript("mkv:\(track.number)", ASSScript(header: String(decoding: track.codecPrivate, as: UTF8.self)))
        }
        feeder.configure(video: videoRenderer, audio: audioRenderer, audioSetup: audioSetup, synchronizer: synchronizer)

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteredBackground() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            },
        ]
    }

    /// Reads the file's header and decides how to play it. Throws when this engine can't
    /// play the file, so the caller can use another player.
    static func open(url: URL, cacheKey: String, log: EngineLog = EngineLog()) async throws -> CinestashEngine {
        log.add(url.isFileURL ? "Opening downloaded file" : "Opening stream")
        let source: RemuxByteSource = url.isFileURL ? try FileByteSource(url: url) : try await HTTPByteSource.open(url)
        log.add(String(format: "File size %.2f GB", Double(source.size) / 1e9))
        let setup = try await EngineSetup.make(source: source, cacheKey: cacheKey, log: log)
        return CinestashEngine(setup: setup, log: log)
    }

    // MARK: Playback

    /// Loads the fonts the file brings for its styled subtitles, alongside playback.
    private func loadSubtitleFonts() {
        guard let at = setup.header.attachmentsAt, textTracks.contains(where: { SubtitleParser.isStyled($0.codecID) }) else { return }
        let source = setup.source, log = self.log
        fontTask = Task.detached(priority: .utility) {
            let fonts = await MatroskaReader.fonts(source, at: at)
            guard !Task.isCancelled else { return }
            for font in fonts { SubtitleFonts.shared.add(font) }
            log.add("Subtitle fonts in the file: \(fonts.count)")
        }
    }

    func start(at seconds: Double) {
        if !didStart { loadSubtitleFonts() }
        startedAt = Date()
        didStart = true
        log.add(String(format: "Start at %.1f s", seconds))
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        let at = max(0, min(seconds, max(0, duration - 5)))
        guard nightMode, let track = audioSetup?.track else {
            restart(at: at)
            return
        }
        // Night mode was on from the start: switch to decoded sound first.
        synchronizer.setRate(0, time: CMTime(seconds: at, preferredTimescale: 90_000))
        Task {
            await useAudio(track)
            restart(at: at)
        }
    }

    /// Turns night mode on or off (before or during playback).
    func setNightMode(_ on: Bool) {
        guard on != nightMode else { return }
        nightMode = on
        feeder.setNightMode(on)
        log.add("Night mode " + (on ? "on" : "off"))
        guard didStart, let track = audioSetup?.track else { return }
        let time = currentTime
        Task {
            await useAudio(track)
            restart(at: time)
        }
    }

    /// Moves the sound later (positive) or earlier than the picture.
    func setAudioDelay(_ seconds: Double) {
        guard seconds != audioDelay else { return }
        audioDelay = seconds
        feeder.setAudioOffset(ns: Int64(seconds * 1e9))
        log.add(String(format: "Audio delay %+.2f s", seconds))
        if didStart { restart(at: currentTime) }
    }

    /// Sets up `track`'s sound, decoded here when night mode needs it.
    private func useAudio(_ track: MKVTrack) async {
        guard let original = setup.playableAudio.first(where: { $0.number == track.number }) else { return }
        var chosen = original
        if nightMode, !SoftAudioDecoder.canDecode(original) {
            var decoded = original
            switch original.codecID {
            case "A_EAC3": decoded.codecID = "FF/eac3"
            case "A_AC3": decoded.codecID = "FF/ac3"
            case let id where id.hasPrefix("A_AAC"): decoded.codecID = "FF/aac"
            default: break
            }
            if SoftAudioDecoder.canDecode(decoded) { chosen = decoded }
        }
        var made = await setup.audioSetup(for: chosen)
        if made == nil, chosen.codecID != original.codecID { made = await setup.audioSetup(for: original) }
        guard let audio = made else { return }
        audioSetup = audio
        feeder.configure(video: videoRenderer, audio: audioRenderer, audioSetup: audio, synchronizer: synchronizer)
    }

    var currentTime: Double {
        let t = synchronizer.currentTime().seconds
        return t.isFinite ? max(0, t) : 0
    }

    var isPlaying: Bool { wantsToPlay && state != .ended && state != .failed }

    func play() {
        wantsToPlay = true
        if state == .paused { state = .playing; synchronizer.rate = rate }
        if state == .ended { restart(at: 0) }
    }

    func pause() {
        wantsToPlay = false
        synchronizer.rate = 0
        if state == .playing { state = .paused }
    }

    func seek(to seconds: Double) {
        log.add(String(format: "Seek to %.1f s", seconds))
        restart(at: max(0, min(seconds, max(0, duration - 1))))
    }

    func setRate(_ value: Float) {
        rate = value
        if state == .playing { synchronizer.rate = value }
    }

    func setVolume(_ value: Float) { audioRenderer.volume = value }

    func selectAudio(_ number: UInt64) {
        guard number != audioSetup?.track.number,
              let track = setup.playableAudio.first(where: { $0.number == number }) else { return }
        let time = currentTime
        Task {
            await self.useAudio(track)
            guard self.audioSetup?.track.number == number else { return }
            self.restart(at: time)
        }
    }

    /// Shows a picture subtitle track (nil: none). Only the chosen one is decoded, so reading
    /// starts again from the current time to pick up its pictures.
    func selectImageSubtitle(_ number: UInt64?) {
        guard number != imageTrack else { return }
        imageTrack = number
        feeder.setImageTrack(number)
        if let number { imageCues.clear(number) }
        guard number != nil else { return }
        restart(at: currentTime)
    }

    /// The picture subtitle showing now, if any.
    func imageCue(at seconds: Double) -> ImageCue? {
        guard let imageTrack else { return nil }
        return imageCues.cue(imageTrack, atNs: Int64(seconds * 1e9))
    }

    func stop() {
        fontTask?.cancel()
        SubtitleFonts.shared.removeAll()
        feeder.stop()
        synchronizer.rate = 0
        videoRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        audioRenderer.flush()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Called a few times a second by the player model: handles stalls, the end and errors.
    func update() {
        guard state != .failed else { return }
        if videoRenderer.status == .failed {
            // iOS stops the decoder when the app is in the background or another app takes
            // the video hardware: not a real failure, so pick up where we were once back.
            let code = (videoRenderer.error as NSError?)?.code
            if inBackground { return }
            if code == AVError.Code.operationInterrupted.rawValue || code == AVError.Code.mediaServicesWereReset.rawValue {
                recoverFromInterruption()
                return
            }
            handleDecoderFailure(videoRenderer.error)
            return
        }
        if audioRenderer.status == .failed {
            let code = (audioRenderer.error as NSError?)?.code
            if inBackground { return }
            if code == AVError.Code.operationInterrupted.rawValue || code == AVError.Code.mediaServicesWereReset.rawValue {
                recoverFromInterruption()
                return
            }
            // Carry on without sound rather than stop the picture.
            errorText = "Sound stopped: \(audioRenderer.error?.localizedDescription ?? "unknown error")"
        }
        let now = currentTime
        let status = feeder.status
        if let readError = status.error {
            state = .failed
            errorText = readError
            synchronizer.rate = 0
            return
        }
        let level = status.level
        let ahead = level.bufferedUntil - now
        defer {
            if state != lastLoggedState {
                log.add(String(format: "State: %@ (clock %.2f s, %.2f s ahead%@)", "\(state)", currentTime, ahead,
                               level.videoFull ? ", video renderer full" : ""))
                lastLoggedState = state
            }
        }
        if videoRenderer.status != lastVideoStatus {
            lastVideoStatus = videoRenderer.status
            log.add("Video decoder: " + (lastVideoStatus == .rendering ? "rendering" : lastVideoStatus == .failed ? "FAILED" : "idle"))
        }
        if state == .buffering {
            if bufferingSince == nil { bufferingSince = Date() }
        } else {
            bufferingSince = nil
        }
        switch state {
        case .playing:
            if level.finished && now >= level.bufferedUntil - 0.05 {
                state = .ended
                synchronizer.rate = 0
            } else if level.isRunningDry(now: now) {
                state = .buffering
                synchronizer.rate = 0
                // Ran dry mid-film: wait for a bigger cushion next time, more after each stall.
                stalls += 1
                neededAhead = min(8, 2.5 + 1.5 * Double(stalls - 1))
                log.add(String(format: "Ran out of data (stall %ld); waiting for %.1f s", stalls, neededAhead))
            }
        case .buffering:
            guard level.videoReady(now: now, needed: neededAhead) else {
                waitingForSoundSince = nil
                break
            }
            // Don't start silent, but don't wait long either: some files have stretches with no sound.
            let since = waitingForSoundSince ?? Date()
            waitingForSoundSince = since
            if level.audioReady(now: now, needed: neededAhead) || Date().timeIntervalSince(since) > 1.5 {
                waitingForSoundSince = nil
                state = wantsToPlay ? .playing : .paused
                synchronizer.rate = wantsToPlay ? rate : 0
            }
        case .paused, .ended, .failed:
            break
        }
    }

    /// Seconds spent waiting for data so far (0 when not waiting).
    var bufferingSeconds: Double { bufferingSince.map { Date().timeIntervalSince($0) } ?? 0 }

    /// Everything in the details panel plus the whole log, for copying.
    var fullReport: String {
        let summary = diagnostics.components(separatedBy: "\n— Log —").first ?? ""
        return "Cinestash Player\n" + summary + "\n— Full log —\n" + log.all.joined(separator: "\n")
    }

    /// What the engine is doing, for the on-screen playback info.
    var diagnostics: String {
        let status = feeder.status
        let now = currentTime
        func describe(_ s: AVQueuedSampleBufferRenderingStatus) -> String {
            switch s {
            case .rendering: return "rendering"
            case .failed: return "FAILED"
            default: return "idle"
            }
        }
        let codec = CMFormatDescriptionGetMediaSubType(setup.video.format)
        let fourCC = String(bytes: (0 ..< 4).map { UInt8(truncatingIfNeeded: codec >> (24 - 8 * $0)) }, encoding: .ascii) ?? "?"
        var videoName = fourCC
        if let soft = softwareVideo ?? setup.video.soft { videoName = soft.label + " (FFmpeg)" }
        var lines = [
            "State: \(state)  ·  wants to play: \(wantsToPlay)  ·  clock rate: \(synchronizer.rate)",
            String(format: "Time %.2f s  ·  queued up to %.2f s (%.2f s ahead)", now, status.level.bufferedUntil,
                   status.level.bufferedUntil - now),
            String(format: "Read from file up to %.2f s  ·  sound sent up to %.2f s", status.level.videoReadUntil, status.level.audioUntil),
            "Frames sent: \(status.videoFrames) video, \(status.audioFrames) audio  ·  all sent: \(status.level.finished)",
            "Video \(videoName) \(setup.video.width)×\(setup.video.height): \(describe(videoRenderer.status)), "
                + "takes more: \(videoRenderer.isReadyForMoreMediaData)",
            "Audio \(audioSetup?.track.codecID ?? "none"): \(describe(audioRenderer.status)), "
                + "takes more: \(audioRenderer.isReadyForMoreMediaData)",
        ]
        if status.slowdowns > 0 { lines.append("Left out frames to keep up: \(status.slowdowns) times since the last seek") }
        if status.level.videoFull { lines.append("Video renderer is full") }
        if status.level.audioFull { lines.append("Audio renderer is full") }
        if bufferingSeconds > 0 { lines.append(String(format: "Waiting for data for %.0f s", bufferingSeconds)) }
        if let error = videoRenderer.error { lines.append("Video error: \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)") }
        if let error = audioRenderer.error { lines.append("Audio error: \((error as NSError).domain) \((error as NSError).code) \(error.localizedDescription)") }
        if let errorText { lines.append("Note: \(errorText)") }
        if let error = status.error { lines.append("Read error: \(error)") }
        lines.append("— Log —")
        lines += log.recent(14)
        return lines.joined(separator: "\n")
    }

    /// MP4 files with a QuickTime chapter track: reads the chapter names (small samples) once
    /// playback has started. Returns the chapters, also kept in `chapters`.
    func loadChapterNames() async -> [MKVChapter] {
        let samples = Array(setup.chapterSamples.prefix(300))
        guard chapters.isEmpty, !samples.isEmpty else { return chapters }
        let source = setup.source
        var list: [MKVChapter] = []
        let low = samples.map(\.offset).min() ?? 0
        let high = samples.map { $0.offset + Int64($0.size) }.max() ?? 0
        if high - low <= 1 << 20, let data = try? await source.read(low ..< high) {
            for sample in samples {
                let from = Int(sample.offset - low) + data.startIndex
                let to = from + Int(sample.size)
                guard to <= data.endIndex else { continue }
                list.append(MKVChapter(startNs: sample.ptsNs, title: MP4Reader.chapterTitle(data.subdata(in: from ..< to))))
            }
        } else {
            for sample in samples {
                guard let data = try? await source.read(sample.offset ..< sample.offset + Int64(sample.size)) else { continue }
                list.append(MKVChapter(startNs: sample.ptsNs, title: MP4Reader.chapterTitle(data)))
            }
        }
        chapters = MKVChapter.tidy(list)
        log.add("Chapters: \(chapters.count)")
        return chapters
    }

    // MARK: Internals

    private func restart(at seconds: Double) {
        // A start or a seek only needs a short cushion (the read-ahead carries on meanwhile).
        neededAhead = stalls > 2 ? 2.5 : 1.2
        waitingForSoundSince = nil
        feeder.stop()
        videoRenderer.flush()
        audioRenderer.flush()
        synchronizer.setRate(0, time: CMTime(seconds: seconds, preferredTimescale: 90_000))
        if state != .failed { state = .buffering }
        feeder.start(atNs: Int64(seconds * 1e9))
    }

    private func handleDecoderFailure(_ error: Error?) {
        let detail = (error as NSError?).map { "\($0.localizedDescription) (\($0.domain) \($0.code))" } ?? "unknown error"
        log.add("Video decoder failed: \(detail)")
        // A Dolby Vision stream the decoder won't take: try its HDR10 picture instead.
        if !triedPlainHEVC, setup.video.isDolbyVision {
            triedPlainHEVC = true
            feeder.usePlainHEVC()
            restart(at: currentTime)
            errorText = String(localized: "Dolby Vision wasn't accepted by the decoder (\(detail)); playing its HDR10 picture.")
            return
        }
        // Anything else it won't take is decoded by FFmpeg. Not Dolby Vision, which only Apple's decoder shows properly.
        if !setup.video.isDolbyVision, setup.video.soft == nil, softwareVideo == nil, let spec = setup.softwareFallback {
            softwareVideo = spec
            thumbnails = nil
            log.add("Switching to the software \(spec.label) decoder")
            feeder.useSoftwareVideo(spec)
            restart(at: currentTime)
            return
        }
        state = .failed
        errorText = String(localized: "The video decoder stopped: \(detail)")
        synchronizer.rate = 0
    }

    private func enteredBackground() {
        // Picture in Picture: keep going.
        guard !keepsPlayingInBackground else { return }
        inBackground = true
        resumeAt = currentTime
        if wantsToPlay { synchronizer.rate = 0 }
        log.add(String(format: "App in background at %.1f s", resumeAt ?? 0))
    }

    private func becameActive() {
        guard inBackground else { return }
        inBackground = false
        // The decoder is torn down while the app is away; start it again where we were.
        if videoRenderer.status == .failed || videoRenderer.requiresFlushToResumeDecoding
            || state == .playing || state == .buffering {
            recoverFromInterruption()
        }
    }

    /// Restarts the decoders at the last good position after iOS interrupted them.
    private func recoverFromInterruption() {
        guard state != .failed && state != .ended else { return }
        if let last = lastRecovery, Date().timeIntervalSince(last) < 2 { return }
        lastRecovery = Date()
        let at = resumeAt ?? currentTime
        resumeAt = nil
        let detail = (videoRenderer.error as NSError?).map { "\($0.localizedDescription) (\($0.code))" } ?? "app back on screen"
        log.add(String(format: "Restarting decoders at %.1f s: %@", at, detail))
        errorText = nil
        restart(at: at)
    }
}
