import SwiftUI
import AVKit
import VLCKitSPM

/// Lets the VLC player be used from its own queue.
private final class VLCBox: @unchecked Sendable {
    let player = VLCMediaPlayer()
}

/// One reading of VLC's state, taken off the main thread.
private struct VLCSnapshot: Sendable {
    var state: VLCMediaPlayerState
    var time: Int32
    var fraction: Float
    var length: Double
    var hasVideo: Bool
    var audio: [VLCPlayerModel.Track]?
    var subtitles: [VLCPlayerModel.Track]?
    var currentAudio: Int32
    var currentSubtitle: Int32
}

/// Drives VLC (MobileVLCKit). Plays MKV, AVI, WebM, DTS/TrueHD/AC3 audio, PGS/ASS subtitles, etc.
///
/// Every call into VLC happens on `vlcQueue`, never on the main thread. On iOS, VLC itself
/// needs the main thread to set up video, so calling it from the main thread can lock both
/// up: the movie keeps playing but the screen stops responding.
@MainActor
final class VLCPlayerModel: ObservableObject {
    struct Track: Identifiable, Hashable, Sendable { let id: Int32; let name: String }

    enum SleepTimer: Equatable {
        case off
        case at(Date)
        case endOfEpisode
    }

    static let subtitleSizes: [(name: String, value: Int)] = [("Small", 20), ("Normal", 16), ("Large", 12), ("Extra Large", 8)]
    static let speeds: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    private let box = VLCBox()
    private let vlcQueue = DispatchQueue(label: "cinestash.vlc", qos: .userInitiated)
    let session: PlayerSession
    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var position: Double = 0      // seconds
    @Published var duration: Double = 0      // seconds
    @Published var audioTracks: [Track] = []
    @Published var subtitleTracks: [Track] = []
    @Published var currentAudio: Int32 = -1
    @Published var currentSubtitle: Int32 = -1
    @Published var failed = false
    @Published var isScrubbing = false
    @Published var rate: Float = 1
    @Published var subtitleDelay: Double = 0  // seconds
    /// Sound against the picture, in seconds (positive: later).
    @Published var audioDelay: Double = 0
    @Published var nightMode = UserDefaults.standard.bool(forKey: SettingsKeys.nightMode)
    @Published var subtitleSize = UserDefaults.standard.object(forKey: SettingsKeys.subtitleScale) as? Int ?? 16
    @Published var fillScreen = false
    @Published var sleepTimer: SleepTimer = .off {
        didSet { if sleepFading { sleepFading = false; applyOutputVolume(1) } }
    }
    @Published var showSkipIntro = false
    /// "Skip Intro" or "Skip Recap", from the chapter name.
    @Published var skipIntroTitle = "Skip Intro"
    /// Movies: the "watch next" card during the end credits.
    @Published var showSuggestion = false
    /// How subtitles look (Cinestash Player draws them; VLC gets close).
    @Published var subtitleStyle = SubtitleStyle.saved
    /// Seconds until the next episode starts, while the Up Next card is shown.
    @Published var upNextCountdown: Int?
    @Published var closed = false

    /// Downloads a subtitle file sitting next to the video (set by the coordinator).
    var loadSidecar: ((RemoteItem) async -> URL?)?
    /// Why VLC is playing a file Apple's player would show in HDR (shown briefly at the start).
    var engineNote: String?
    /// Formats for the start-up badges (Dolby Vision, HDR10, Atmos…).
    var engineFeatures: [String] = []
    /// Called once when playback stops, with the final position and duration.
    var onEnded: ((Double, Double) -> Void)?
    /// Called when an AirPlay TV is picked during playback, after this player has stopped
    /// (and saved its place), so playback can carry on on the TV at full quality.
    var onAirPlayChosen: (() -> Void)?
    private var airPlayWatcher: AirPlayWatcher?

    // MARK: Cinestash Player engine (used instead of VLC when set)

    /// Cinestash's own engine: hardware decoding with Dolby Vision, HDR and Atmos.
    let engine: CinestashEngine?
    /// The subtitle line to show over the picture (the engine doesn't draw subtitles itself).
    @Published var subtitleText: String?
    /// Styled subtitle lines, drawn the way the file says (then `subtitleText` is nil).
    @Published var styledSubtitle: ASSFrame?
    /// The picture subtitle (Blu-ray PGS, DVD VobSub) to draw over the video, if one's showing.
    @Published var subtitleImage: ImageCue?
    /// Live playback details from the engine, shown when asked for or when something's wrong.
    @Published var engineInfo: String?
    @Published var showEngineInfo = UserDefaults.standard.object(forKey: SettingsKeys.playerDebugInfo) as? Bool ?? false
    /// Why the engine stopped, shown under "This file couldn't be played."
    @Published var failureDetail: String?
    /// Called when the engine can't go on, with the position and the reason, so another player can take over.
    var onEngineFailed: ((Double, String) -> Void)?
    /// Subtitle menu id → cue list id ("mkv:3", "file:0") for the engine.
    private var engineSubtitles: [Int32: String] = [:]
    private var engineSubtitleTracks: [Track] = []
    private var activeCues: String?
    private var subtitleTimer: Timer?
    private var engineFailureHandled = false
    private let brightness = HDRBrightness()

    // MARK: Chapters, previews, Picture in Picture, Lock Screen

    /// Chapter marks (Cinestash Player), in time order.
    @Published var chapters: [MKVChapter] = []
    /// The preview picture for where the scrub bar is being dragged.
    @Published var scrubImage: CGImage?
    @Published var pipPossible = false
    @Published var pipActive = false
    private var pip: EnginePiP?
    private var nowPlaying: NowPlaying?
    private var thumbnailTask: Task<Void, Never>?
    private var lastPlayingState: Bool?

    private let url: URL
    private var resumeAt: Double
    private let onProgress: (Double, Double) -> Void
    private let onPlayNext: (PlayableItem) -> Void
    private var timer: Timer?
    private var started = false
    private var stopped = false
    private var lastReport = Date.distantPast
    /// What the user asked for (play vs pause), independent of VLC's state reporting.
    private var wantsToPlay = true
    private var lastTime: Int32 = -1
    private var lastFraction: Float = -1
    private var lastProgressAt = Date()
    /// Set once video is actually running; before that the spinner always shows.
    private var hasStarted = false
    private var introSkipped = false
    private var skipTarget: Double?
    private var upNextCancelled = false
    private var suggestionDismissed = false
    private var sleepFading = false
    private var appliedSettings = false
    /// Learning where the intro is: a run of jumps (scrubs, skips) close together.
    private var lastTickPosition: Double = -1
    private var steadyTicks = 0
    private var jumpFrom: Double?
    private var jumpLanding: Double = 0
    private var lastJumpAt = Date.distantPast
    private var ignoreNextJump = false
    /// How long this show's credits run, learned from earlier episodes.
    private lazy var learnedCreditsLength: Double? = session.isEpisode ? SkipMarkers.learnedCreditsLength(session.memoryKey) : nil
    private var advanced = false
    private var appliedRememberedTracks = false
    private var pollInFlight = false
    private var pollStartedAt = Date()
    private var tickCount = 0
    private weak var drawable: UIView?

    init(url: URL, session: PlayerSession, resumeAt: Double, engine: CinestashEngine? = nil,
         onProgress: @escaping (Double, Double) -> Void, onPlayNext: @escaping (PlayableItem) -> Void) {
        self.url = url
        self.session = session
        self.resumeAt = resumeAt
        self.engine = engine
        self.onProgress = onProgress
        self.onPlayNext = onPlayNext
    }

    private var autoPlayNext: Bool { UserDefaults.standard.object(forKey: SettingsKeys.autoPlayNext) as? Bool ?? true }

    /// Runs a VLC call on the VLC queue.
    private func vlc(_ work: @escaping @Sendable (VLCMediaPlayer) -> Void) {
        let box = self.box
        vlcQueue.async { work(box.player) }
    }

    func start(in view: UIView) {
        guard !started else { return }
        started = true
        drawable = view
        if let engine {
            startEngine(engine, in: view)
            watchForAirPlay()
            return
        }
        let url = self.url
        let fontSize = subtitleSize
        let style = subtitleStyle.vlcOptions
        vlc { player in
            player.drawable = view
            let media = VLCMedia(url: url)
            media.addOption(":network-caching=3000")
            media.addOption(":freetype-rel-fontsize=\(fontSize)")
            for option in style { media.addOption(option) }
            player.media = media
            player.play()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        setUpNowPlaying()
        loadSidecars()
    }

    /// Lock Screen, Control Center and headphone controls.
    fileprivate func setUpNowPlaying() {
        let item = session.item
        nowPlaying = NowPlaying(title: item.title, subtitle: item.subtitle, artworkPath: item.artworkPath, actions: .init(
            play: { [weak self] in if self?.isPlaying == false { self?.togglePlay() } },
            pause: { [weak self] in if self?.isPlaying == true { self?.togglePlay() } },
            toggle: { [weak self] in self?.togglePlay() },
            skip: { [weak self] seconds in self?.skip(Int32(seconds)) },
            seek: { [weak self] seconds in self?.seek(to: seconds); self?.position = seconds },
            next: session.next == nil ? nil : { [weak self] in self?.playNextNow() }))
    }

    /// Keeps the Lock Screen and the Picture in Picture window in step.
    fileprivate func updateSystemPlayback() {
        nowPlaying?.update(position: position, duration: duration, rate: rate, playing: isPlaying)
        if lastPlayingState != isPlaying {
            lastPlayingState = isPlaying
            pip?.refresh()
        }
    }

    // MARK: Chapters

    /// The chapter playing now (index into `chapters`).
    var currentChapter: Int? {
        guard !chapters.isEmpty else { return nil }
        let now = Int64(position * 1e9)
        return chapters.lastIndex { $0.startNs <= now + 500_000_000 } ?? 0
    }

    func goToChapter(_ index: Int) {
        guard chapters.indices.contains(index) else { return }
        let seconds = Double(chapters[index].startNs) / 1e9
        seek(to: seconds)
        position = seconds
    }

    func nextChapter() {
        guard let current = currentChapter, current + 1 < chapters.count else { return }
        goToChapter(current + 1)
    }

    /// Back to the start of this chapter, or the one before when already near its start.
    func previousChapter() {
        guard let current = currentChapter else { return }
        let start = Double(chapters[current].startNs) / 1e9
        goToChapter(position - start > 3 || current == 0 ? current : current - 1)
    }

    // MARK: Scrub previews

    var hasScrubPreviews: Bool { engine?.thumbnails != nil }

    /// Asks for the preview at `seconds` while the scrub bar is dragged.
    func requestScrubImage(at seconds: Double) {
        guard let maker = engine?.thumbnails else { return }
        thumbnailTask?.cancel()
        thumbnailTask = Task { [weak self] in
            let image = await maker.image(at: seconds)
            guard !Task.isCancelled, let self, self.isScrubbing, let image else { return }
            self.scrubImage = image
        }
    }

    func endScrubbing() {
        thumbnailTask?.cancel()
        thumbnailTask = nil
        scrubImage = nil
    }

    // MARK: Picture in Picture

    func togglePictureInPicture() { pip?.toggle() }

    private func loadSidecars() {
        guard let loadSidecar, !session.sidecarSubtitles.isEmpty else { return }
        let files = session.sidecarSubtitles
        let rememberedSubtitle = TrackMemory.load(session.memoryKey).subtitle
        Task {
            for (index, file) in files.enumerated() {
                guard let local = await loadSidecar(file) else { continue }
                // Turn on the first one unless the user has a remembered choice.
                let enforce = index == 0 && rememberedSubtitle == nil
                vlc { $0.addPlaybackSlave(local, type: .subtitle, enforce: enforce) }
            }
        }
    }

    /// Adds a subtitle downloaded from the internet and switches to it.
    func addSubtitle(_ file: URL) {
        if engine != nil {
            addEngineSubtitle(file, name: file.lastPathComponent, select: true)
            return
        }
        vlc { $0.addPlaybackSlave(file, type: .subtitle, enforce: true) }
    }

    /// Every half second: read VLC's state off the main thread, then update the screen.
    private func tick() {
        guard !stopped else { return }
        if engine != nil {
            engineTick()
            return
        }
        if pollInFlight {
            // VLC is busy (e.g. waiting on the network). Keep the UI usable meanwhile.
            if Date().timeIntervalSince(pollStartedAt) > 2, isBuffering, hasStarted { isBuffering = false }
            return
        }
        pollInFlight = true
        pollStartedAt = Date()
        tickCount += 1
        // Track lists change rarely; read them every 2 seconds.
        let readTracks = tickCount % 4 == 1
        let box = self.box
        vlcQueue.async { [weak self] in
            let p = box.player
            let snapshot = VLCSnapshot(
                state: p.state,
                time: p.time.intValue,
                fraction: p.position,
                length: Double(p.media?.length.intValue ?? 0) / 1000,
                hasVideo: p.hasVideoOut,
                audio: readTracks ? Self.tracks(names: p.audioTrackNames, indexes: p.audioTrackIndexes) : nil,
                subtitles: readTracks ? Self.tracks(names: p.videoSubTitlesNames, indexes: p.videoSubTitlesIndexes) : nil,
                currentAudio: p.currentAudioTrackIndex,
                currentSubtitle: p.currentVideoSubTitleIndex)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.pollInFlight = false
                    self?.apply(snapshot)
                }
            }
        }
    }

    nonisolated private static func tracks(names: [Any], indexes: [Any]) -> [Track] {
        zip(indexes, names).compactMap { index, name in
            guard let i = (index as? NSNumber)?.int32Value else { return nil }
            return Track(id: i, name: (name as? String) ?? "Track \(i)")
        }
    }

    private func apply(_ snap: VLCSnapshot) {
        guard !stopped else { return }
        let state = snap.state
        let time = snap.time

        // VLC can report "buffering" for the whole time a network stream plays,
        // so the state alone can't drive the spinner. Playback counts as running
        // once the clock or position moves, VLC says "playing", or video is on
        // screen. After that the spinner only returns for a real stall.
        if time != lastTime || abs(snap.fraction - lastFraction) > 0.00001 {
            if lastTime >= 0 && time > 0 { hasStarted = true }
            lastTime = time
            lastFraction = snap.fraction
            lastProgressAt = Date()
        }
        if state == .playing || (snap.hasVideo && time > 0) { hasStarted = true }
        let stalled = Date().timeIntervalSince(lastProgressAt) > 3
        let finished = state == .ended || state == .stopped
        let nowFailed = state == .error
        let nowBuffering = wantsToPlay && !finished && !nowFailed
            && (!hasStarted || (stalled && state != .playing))
        let nowPlaying = wantsToPlay && !finished && !nowFailed

        if isBuffering != nowBuffering { isBuffering = nowBuffering }
        if isPlaying != nowPlaying { isPlaying = nowPlaying }
        if failed != nowFailed { failed = nowFailed }
        if snap.length > 0, snap.length != duration { duration = snap.length }
        if !isScrubbing {
            let seconds = Double(max(0, time)) / 1000
            if abs(seconds - position) >= 0.25 { position = seconds }
        }

        if resumeAt > 0, duration > 0, state == .playing || state == .buffering {
            let target = Int32(resumeAt * 1000)
            vlc { $0.time = VLCTime(int: target) }
            resumeAt = 0
            ignoreNextJump = true
        }
        if let audio = snap.audio, audio != audioTracks { audioTracks = audio }
        if let subs = snap.subtitles, subs != subtitleTracks { subtitleTracks = subs }
        if currentAudio != snap.currentAudio { currentAudio = snap.currentAudio }
        if currentSubtitle != snap.currentSubtitle { currentSubtitle = snap.currentSubtitle }
        applyRememberedTracks()
        applyRememberedSettings()
        watchForJumps()

        if Date().timeIntervalSince(lastReport) > 5, position > 0 {
            lastReport = Date()
            onProgress(position, duration)
        }
        updateSystemPlayback()

        updateSkipIntro()

        // Up Next: from the start of the end credits (when known), else the last 30 seconds.
        let credits = creditsStart
        if let next = session.next, autoPlayNext, !upNextCancelled, sleepTimer != .endOfEpisode, duration > 0 {
            let cardFrom = credits.map { min($0, duration - 30) } ?? duration - 30
            let deadline = credits.map { min(duration, $0 + 20) } ?? duration
            if finished && hasStarted {
                goToNext(next)
            } else if position >= cardFrom && position > 0 {
                let left = max(0, deadline - position)
                let countdown = Int(left.rounded())
                if upNextCountdown != countdown { upNextCountdown = countdown }
                if left <= 1 { goToNext(next) }
            } else if upNextCountdown != nil {
                upNextCountdown = nil
            }
        }

        // Films: suggest what to watch next once the credits roll (never starts by itself).
        if session.next == nil, session.suggestion != nil, !suggestionDismissed, sleepTimer != .endOfEpisode, duration > 0 {
            let show = position > 0 && position >= (credits ?? duration - 25)
            if showSuggestion != show { showSuggestion = show }
        }

        // Sleep timer: the sound fades over the last 10 seconds, then the player closes.
        switch sleepTimer {
        case .at(let date):
            let left = date.timeIntervalSinceNow
            if left <= 0 {
                sleepTimer = .off
                closed = true
            } else if left <= 10 {
                sleepFading = true
                applyOutputVolume(left / 10)
            }
        case .endOfEpisode where finished && hasStarted:
            sleepTimer = .off
            closed = true
        default: break
        }
    }

    // MARK: Skip Intro, credits

    /// When the end credits start: from a chapter name, or learned from earlier episodes.
    var creditsStart: Double? {
        if let start = SkipMarkers.creditsStart(chapters: chapters, duration: duration) { return start }
        if let length = learnedCreditsLength, duration > length * 4 { return duration - length }
        return nil
    }

    /// Offers Skip Intro where the intro is: its chapter, where it was in earlier episodes, or
    /// (with nothing to go on) anywhere in the first ten minutes of an episode.
    private func updateSkipIntro() {
        var target: Double?
        var title = "Skip Intro"
        if !introSkipped, hasStarted, duration > 0 {
            if let span = SkipMarkers.intro(chapters: chapters, duration: duration) {
                if position >= span.start - 1 && position < span.end - 2 {
                    target = span.end
                    if let chapter = currentChapter, chapters[chapter].title.lowercased().contains("recap")
                        || chapters[chapter].title.lowercased().contains("previously") {
                        title = "Skip Recap"
                    }
                }
            } else if session.isEpisode, let learned = SkipMarkers.learnedIntro(session.memoryKey) {
                if position > max(2, learned.start - 30) && position < learned.end - 3 { target = learned.end }
            } else if session.isEpisode && position > 5 && position < 600 {
                let skip = UserDefaults.standard.object(forKey: SettingsKeys.skipIntroSeconds) as? Double ?? 85
                target = position + skip
            }
        }
        skipTarget = target
        if showSkipIntro != (target != nil) { showSkipIntro = target != nil }
        if skipIntroTitle != title { skipIntroTitle = title }
    }

    /// Spots the user jumping past the intro (scrubbing, double-taps, chapter skips) so later
    /// episodes of the show can offer Skip Intro at the right spot.
    private func watchForJumps() {
        guard hasStarted, !isScrubbing else { return }
        defer { lastTickPosition = position }
        guard lastTickPosition >= 0 else { return }
        let moved = position - lastTickPosition
        let expected = isPlaying ? 0.5 * Double(rate) : 0
        if abs(moved - expected) > 3 {
            if ignoreNextJump {
                ignoreNextJump = false
                jumpFrom = nil
                return
            }
            // A jump before playback has settled is the resume, not the user.
            guard steadyTicks >= 6 else { return }
            if jumpFrom == nil { jumpFrom = lastTickPosition }
            jumpLanding = position
            lastJumpAt = Date()
            steadyTicks = 0
        } else {
            steadyTicks += 1
            if let from = jumpFrom, Date().timeIntervalSince(lastJumpAt) > 3 {
                jumpFrom = nil
                if session.isEpisode, jumpLanding > from {
                    SkipMarkers.learnIntro(session.memoryKey, from: from, to: jumpLanding)
                }
            }
        }
    }

    /// Per show: fill or fit and subtitle size. Per file: audio and subtitle delays.
    private func applyRememberedSettings() {
        guard !appliedSettings, hasStarted else { return }
        appliedSettings = true
        let file = session.item.progressKey
        let show = session.memoryKey
        if let delay = PlayerMemory.value(file, "audioDelay"), delay != 0 {
            audioDelay = delay
            applyAudioDelay()
        }
        if let delay = PlayerMemory.value(file, "subtitleDelay"), delay != 0 {
            subtitleDelay = delay
            let micro = Int(delay * 1_000_000)
            if engine == nil { vlc { $0.currentVideoSubTitleDelay = micro } }
        }
        if let fill = PlayerMemory.value(show, "fill") { setFill(fill == 1, remember: false) }
        if let size = PlayerMemory.value(show, "subtitleSize"), Int(size) != subtitleSize {
            setSubtitleSize(Int(size), remember: false)
        }
    }

    /// The sleep timer's fade: a share of the chosen volume, without changing the chosen volume.
    private func applyOutputVolume(_ factor: Double) {
        let level = volume * max(0, min(1, factor))
        if let engine {
            engine.setVolume(Float(min(1, level / 100)))
        } else {
            let value = Int32(level)
            vlc { $0.audio?.volume = value }
        }
    }

    func setSleepTimer(_ timer: SleepTimer) { sleepTimer = timer }

    func extendSleepTimer(minutes: Double) {
        if case .at(let date) = sleepTimer {
            sleepTimer = .at(max(date, Date()).addingTimeInterval(minutes * 60))
        }
    }

    func dismissSuggestion() {
        suggestionDismissed = true
        showSuggestion = false
    }

    func playSuggestion() {
        if let suggestion = session.suggestion { goToNext(suggestion) }
    }

    /// Picks the audio and subtitle tracks the user chose last time for this show or movie.
    private func applyRememberedTracks() {
        guard !appliedRememberedTracks, hasStarted, !audioTracks.isEmpty else { return }
        appliedRememberedTracks = true
        let memory = TrackMemory.load(session.memoryKey)
        if let engine {
            if let name = memory.audio, let track = audioTracks.first(where: { $0.name == name }), track.id != currentAudio {
                engine.selectAudio(UInt64(track.id))
                currentAudio = track.id
            }
            if let name = memory.subtitle {
                if name == "off" {
                    chooseEngineSubtitle(nil)
                    currentSubtitle = -1
                } else if let track = subtitleTracks.first(where: { $0.name == name }) {
                    chooseEngineSubtitle(engineSubtitles[track.id])
                    currentSubtitle = track.id
                }
            }
            return
        }
        if let name = memory.audio, let track = audioTracks.first(where: { $0.name == name }) {
            let id = track.id
            vlc { $0.currentAudioTrackIndex = id }
        }
        if let name = memory.subtitle {
            if name == "off" {
                vlc { $0.currentVideoSubTitleIndex = -1 }
            } else if let track = subtitleTracks.first(where: { $0.name == name }) {
                let id = track.id
                vlc { $0.currentVideoSubTitleIndex = id }
            }
        }
    }

    func togglePlay() {
        wantsToPlay.toggle()
        let play = wantsToPlay
        if let engine {
            if play { engine.play() } else { engine.pause() }
        } else {
            vlc { if play { $0.play() } else { $0.pause() } }
        }
        lastProgressAt = Date()
        isPlaying = wantsToPlay
        if !wantsToPlay { isBuffering = false }
    }
    func skip(_ seconds: Int32) {
        if let engine {
            engine.seek(to: engine.currentTime + Double(seconds))
        } else {
            vlc { if seconds > 0 { $0.jumpForward(seconds) } else { $0.jumpBackward(-seconds) } }
        }
        position = max(0, min(duration > 0 ? duration : .infinity, position + Double(seconds)))
        lastProgressAt = Date()
    }
    func seek(to seconds: Double) {
        if let engine {
            engine.seek(to: seconds)
            lastProgressAt = Date()
            return
        }
        let target = Int32(max(0, seconds) * 1000)
        vlc { $0.time = VLCTime(int: target) }
        lastProgressAt = Date()
    }
    func skipIntro() {
        let skip = UserDefaults.standard.object(forKey: SettingsKeys.skipIntroSeconds) as? Double ?? 85
        let target = skipTarget ?? position + skip
        introSkipped = true
        showSkipIntro = false
        // Our own jump isn't something to learn from.
        ignoreNextJump = true
        seek(to: target)
        position = target
    }
    func selectAudio(_ track: Track) {
        let id = track.id
        if let engine { engine.selectAudio(UInt64(id)) } else { vlc { $0.currentAudioTrackIndex = id } }
        currentAudio = id
        TrackMemory.save(session.memoryKey, audio: track.name)
    }
    func selectSubtitle(_ track: Track) {
        let id = track.id
        if engine != nil {
            chooseEngineSubtitle(engineSubtitles[id])
            updateSubtitleText()
        } else {
            vlc { $0.currentVideoSubTitleIndex = id }
        }
        currentSubtitle = id
        // VLC lists "Disable" as track -1.
        TrackMemory.save(session.memoryKey, subtitle: id < 0 ? "off" : track.name)
    }
    func setRate(_ value: Float) {
        if let engine { engine.setRate(value) } else { vlc { $0.rate = value } }
        rate = value
    }
    func shiftSubtitles(by seconds: Double) {
        subtitleDelay = (subtitleDelay + seconds).rounded(toPlaces: 1)
        let micro = Int(subtitleDelay * 1_000_000)
        if engine == nil { vlc { $0.currentVideoSubTitleDelay = micro } }
        PlayerMemory.set(session.item.progressKey, "subtitleDelay", subtitleDelay == 0 ? nil : subtitleDelay)
    }
    func resetSubtitleDelay() {
        subtitleDelay = 0
        if engine == nil { vlc { $0.currentVideoSubTitleDelay = 0 } }
        PlayerMemory.set(session.item.progressKey, "subtitleDelay", nil)
    }
    func shiftAudio(by seconds: Double) {
        audioDelay = max(-5, min(5, (audioDelay + seconds).rounded(toPlaces: 2)))
        applyAudioDelay()
        PlayerMemory.set(session.item.progressKey, "audioDelay", audioDelay == 0 ? nil : audioDelay)
    }
    func resetAudioDelay() {
        audioDelay = 0
        applyAudioDelay()
        PlayerMemory.set(session.item.progressKey, "audioDelay", nil)
    }
    private func applyAudioDelay() {
        let delay = audioDelay
        if let engine {
            engine.setAudioDelay(delay)
        } else {
            vlc { $0.currentAudioPlaybackDelay = Int(delay * 1_000_000) }
        }
    }
    /// Night mode (Cinestash Player): remembered for next time.
    func setNightMode(_ on: Bool) {
        nightMode = on
        UserDefaults.standard.set(on, forKey: SettingsKeys.nightMode)
        engine?.setNightMode(on)
    }
    /// Sizes chosen in the player are remembered for this show (and become the default).
    func setSubtitleSize(_ value: Int, remember: Bool = true) {
        subtitleSize = value
        if remember {
            UserDefaults.standard.set(value, forKey: SettingsKeys.subtitleScale)
            PlayerMemory.set(session.memoryKey, "subtitleSize", Double(value))
        }
        guard engine == nil else { return }
        vlc { player in
            let selector = NSSelectorFromString("setTextRendererFontSize:")
            if player.responds(to: selector) { player.perform(selector, with: NSNumber(value: value)) }
        }
    }
    func setFill(_ fill: Bool, remember: Bool = true) {
        fillScreen = fill
        if remember { PlayerMemory.set(session.memoryKey, "fill", fill ? 1 : 0) }
        if let engine {
            engine.displayLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
            return
        }
        guard fill, let view = drawable else {
            vlc { $0.scaleFactor = 0 }   // 0 = fit
            return
        }
        let screenScale = view.window?.screen.scale ?? 2
        let bounds = view.bounds.size
        vlc { player in
            let video = player.videoSize
            guard video.width > 0, video.height > 0 else { return }
            let factor = max(bounds.width * screenScale / video.width, bounds.height * screenScale / video.height)
            player.scaleFactor = Float(factor)
        }
    }
    /// VLC's own volume, 0–200 (100 = normal). Tracked here so the main thread never waits on VLC.
    private var volume: Double = 100
    func changeVolume(by delta: Double) -> Double {
        volume = min(200, max(0, volume + delta * 200))
        let value = Int32(volume)
        if let engine {
            // The engine can't amplify: 0–100 sets its level, above that stays at full.
            engine.setVolume(Float(min(1, volume / 100)))
            return volume / 200
        }
        vlc { $0.audio?.volume = value }
        return volume / 200
    }
    func cancelUpNext() {
        upNextCancelled = true
        upNextCountdown = nil
    }
    func playNextNow() {
        guard let next = session.next else { return }
        // Moving on before the end: remember how long this show's credits are.
        if session.isEpisode, duration > 0 { SkipMarkers.learnCredits(session.memoryKey, remaining: duration - position) }
        goToNext(next)
    }

    private func goToNext(_ next: PlayableItem) {
        guard !advanced else { return }
        advanced = true
        upNextCountdown = nil
        stop()
        onPlayNext(next)
    }

    /// Our engine draws on this screen, so AirPlay would only mirror it (no 4K or HDR on the TV).
    /// When a TV is picked, hand the video over to it instead.
    private func watchForAirPlay() {
        airPlayWatcher = AirPlayWatcher { [weak self] active in
            guard let self, active, !AirPlayRoute.isMirroring, !self.stopped, let handOff = self.onAirPlayChosen else { return }
            self.stop()
            handOff()
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        airPlayWatcher = nil
        timer?.invalidate()
        timer = nil
        subtitleTimer?.invalidate()
        subtitleTimer = nil
        if position > 0 { onProgress(position, duration) }
        onEnded?(position, duration)
        nowPlaying?.end()
        nowPlaying = nil
        pip?.end()
        pip = nil
        endScrubbing()
        if let engine {
            Diagnostics.saveLastPlayback(title: session.item.title, fileName: session.item.file.name, report: engine.fullReport)
            engine.stop()
            brightness.end()
            return
        }
        // Stopping VLC can take a moment; do it off the main thread so closing is instant.
        let box = self.box
        vlcQueue.async {
            box.player.stop()
            box.player.drawable = nil
        }
    }
}

// MARK: - Cinestash Player engine

extension VLCPlayerModel {
    fileprivate func startEngine(_ engine: CinestashEngine, in view: UIView) {
        (view as? EngineVideoView)?.videoLayer = engine.displayLayer
        let start = resumeAt
        resumeAt = 0
        duration = engine.duration
        position = start

        audioTracks = engine.audioChoices.map { Track(id: Int32(clamping: $0.number), name: $0.title) }
        currentAudio = Int32(clamping: engine.currentAudio ?? 0)
        engineSubtitleTracks = [Track(id: -1, name: "Off")]
        for t in engine.textTracks {
            let id = Int32(clamping: t.number)
            engineSubtitles[id] = "mkv:\(t.number)"
            engineSubtitleTracks.append(Track(id: id, name: t.title))
        }
        for t in engine.imageTracks {
            let id = Int32(clamping: t.number)
            engineSubtitles[id] = "img:\(t.number)"
            engineSubtitleTracks.append(Track(id: id, name: t.title))
        }
        subtitleTracks = engineSubtitleTracks
        currentSubtitle = -1

        let features = engine.features
        if !features.isEmpty {
            engineNote = "Cinestash Player · " + features.map { $0.components(separatedBy: " (").first ?? $0 }.joined(separator: " · ")
            engineFeatures = features
        }
        if features.contains(where: { $0.hasPrefix("Dolby Vision") || $0.hasPrefix("HDR") || $0.hasPrefix("HLG") }) {
            brightness.begin()
        }

        chapters = engine.chapters
        if chapters.isEmpty {
            Task { [weak self] in
                let names = await engine.loadChapterNames()
                if !names.isEmpty { self?.chapters = names }
            }
        }
        let pip = EnginePiP(engine: engine)
        pip.onSetPlaying = { [weak self] playing in
            guard let self, playing != self.isPlaying else { return }
            self.togglePlay()
        }
        pip.onSkip = { [weak self] seconds in self?.skip(Int32(seconds.rounded())) }
        pip.onActiveChanged = { [weak self] active in self?.pipActive = active }
        pip.onPossibleChanged = { [weak self] possible in self?.pipPossible = possible }
        self.pip = pip
        setUpNowPlaying()
        if nightMode { engine.setNightMode(true) }

        engine.start(at: start)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        subtitleTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateSubtitleText() }
        }
        loadEngineSidecars()
    }

    private func loadEngineSidecars() {
        guard let loadSidecar, !session.sidecarSubtitles.isEmpty else { return }
        let files = session.sidecarSubtitles
        let remembered = TrackMemory.load(session.memoryKey).subtitle
        Task {
            for (index, file) in files.enumerated() {
                guard let local = await loadSidecar(file) else { continue }
                // Turn on the first one unless the user has a remembered choice.
                addEngineSubtitle(local, name: SubtitleChoice.title(forFile: file.name),
                                  select: index == 0 && remembered == nil && activeCues == nil)
            }
        }
    }

    fileprivate func addEngineSubtitle(_ file: URL, name: String, select: Bool) {
        guard let engine, let data = try? Data(contentsOf: file) else { return }
        let cues = SubtitleParser.parse(data, fileName: file.lastPathComponent)
        guard !cues.isEmpty else { return }
        let id = Int32(10_000 + engineSubtitles.count)
        let key = "file:\(id)"
        engine.cueStore.set(key, cues)
        if cues.contains(where: { $0.styled != nil }) {
            engine.cueStore.setScript(key, ASSScript(header: SubtitleParser.decode(data)))
        }
        engineSubtitles[id] = key
        engineSubtitleTracks.append(Track(id: id, name: name))
        subtitleTracks = engineSubtitleTracks
        if select {
            chooseEngineSubtitle(key)
            currentSubtitle = id
            updateSubtitleText()
        }
    }

    /// Text subtitles come from the cue store; picture ones ("img:N") are decoded by the engine.
    fileprivate func chooseEngineSubtitle(_ key: String?) {
        guard let engine else { return }
        if let key, key.hasPrefix("img:"), let number = UInt64(key.dropFirst(4)) {
            activeCues = nil
            engine.selectImageSubtitle(number)
        } else {
            activeCues = key
            engine.selectImageSubtitle(nil)
        }
        subtitleImage = nil
    }

    fileprivate func updateSubtitleText() {
        guard let engine else { return }
        let now = engine.currentTime - subtitleDelay
        let useStyling = UserDefaults.standard.object(forKey: SettingsKeys.styledSubtitles) as? Bool ?? true
        let styled = useStyling ? activeCues.flatMap { engine.cueStore.styled($0, at: now) } : nil
        let visible = styled?.events.isEmpty == false ? styled : nil
        if visible != styledSubtitle { styledSubtitle = visible }
        let text = styled != nil ? nil : activeCues.flatMap { engine.cueStore.text($0, at: now) }
        if text != subtitleText { subtitleText = text }
        let image = engine.imageCue(at: now)
        if image?.startNs != subtitleImage?.startNs || (image == nil) != (subtitleImage == nil) { subtitleImage = image }
    }

    fileprivate func engineTick() {
        guard let engine else { return }
        engine.update()
        // Details show when turned on (Settings or the player menu), or by themselves if playback fails.
        let info = showEngineInfo || engine.state == .failed ? engine.diagnostics : nil
        if info != engineInfo { engineInfo = info }
        if engine.state == .failed {
            guard !engineFailureHandled else { return }
            engineFailureHandled = true
            let reason = engine.errorText ?? "unknown error"
            if let onEngineFailed {
                onEngineFailed(engine.currentTime, reason)
            } else {
                failureDetail = reason
                failed = true
                isBuffering = false
            }
            return
        }
        let state: VLCMediaPlayerState
        switch engine.state {
        case .playing: state = .playing
        case .paused: state = .paused
        case .buffering: state = .buffering
        case .ended: state = .ended
        case .failed: state = .error
        }
        let time = engine.currentTime
        let length = engine.duration
        let snapshot = VLCSnapshot(state: state, time: Int32(clamping: Int(time * 1000)),
                                   fraction: length > 0 ? Float(time / length) : 0, length: length,
                                   hasVideo: engine.state != .buffering, audio: audioTracks, subtitles: engineSubtitleTracks,
                                   currentAudio: Int32(clamping: engine.currentAudio ?? 0), currentSubtitle: currentSubtitle)
        apply(snapshot)
        // The engine knows exactly when it's waiting for data.
        let waiting = engine.state == .buffering
        if isBuffering != waiting { isBuffering = waiting }
    }
}

/// Hosts the engine's picture layer and keeps it the size of the view.
final class EngineVideoView: UIView {
    var videoLayer: CALayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let videoLayer { layer.addSublayer(videoLayer) }
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer?.frame = bounds
        CATransaction.commit()
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let p = pow(10, Double(places))
        return (self * p).rounded() / p
    }
}

private struct VLCDrawable: UIViewRepresentable {
    let model: VLCPlayerModel
    func makeUIView(context: Context) -> UIView {
        let view: UIView = model.engine != nil ? EngineVideoView() : UIView()
        view.backgroundColor = .black
        // VLC renders into this view; it must not swallow taps meant for our controls.
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async { model.start(in: view) }
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// AirPlay button (audio, or screen mirroring for video).
private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.prioritizesVideoDevices = true
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct VLCPlayerScreen: View {
    /// Where a picture subtitle goes on screen: its canvas (usually 1920×1080) is scaled to the
    /// video's width and centred on it, so it lines up even when black bars were cropped off.
    static func place(_ cue: ImageCue, video: CGSize, screen: CGSize, fill: Bool, lift: CGFloat) -> CGRect {
        let source = video.width > 0 && video.height > 0 ? video : cue.canvas
        guard source.width > 0, source.height > 0, cue.canvas.width > 0, cue.canvas.height > 0 else { return .zero }
        let fit = fill ? max(screen.width / source.width, screen.height / source.height)
                       : min(screen.width / source.width, screen.height / source.height)
        let shown = CGSize(width: source.width * fit, height: source.height * fit)
        let scale = shown.width / cue.canvas.width
        let originY = screen.height / 2 - cue.canvas.height * scale / 2
        let originX = (screen.width - shown.width) / 2
        var rect = CGRect(x: originX + cue.rect.minX * scale, y: originY + cue.rect.minY * scale,
                          width: cue.rect.width * scale, height: cue.rect.height * scale)
        // Keep it on screen, and above the controls when they're showing.
        let bottom = screen.height - 12 - lift
        if rect.maxY > bottom && rect.minY > screen.height / 2 { rect.origin.y = bottom - rect.height }
        rect.origin.y = max(8, rect.origin.y)
        return rect
    }

    @ObservedObject var model: VLCPlayerModel
    let title: String
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var showOnlineSubtitles = false
    @State private var showSubtitleTiming = false
    @State private var showAudioSync = false
    @State private var showSubtitleStyle = false
    /// Brief on-screen feedback for gestures ("+10s", volume, brightness).
    @State private var hud: (symbol: String, text: String)?
    @State private var hudTask: Task<Void, Never>?
    @State private var dragStart: (isLeft: Bool, value: Double)?
    @State private var tapFeedback = 0
    @State private var showEngineNote = true

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                keyboardShortcuts
                VLCDrawable(model: model).ignoresSafeArea()
                    .allowsHitTesting(false)
                    // During the end credits the picture shrinks to a corner, next to the Up Next card.
                    .clipShape(RoundedRectangle(cornerRadius: shrinkVideo ? 24 : 0))
                    .scaleEffect(shrinkVideo ? 0.45 : 1, anchor: .topLeading)
                    .offset(x: shrinkVideo ? 32 : 0, y: shrinkVideo ? 32 : 0)
                    .animation(.spring(duration: 0.5), value: shrinkVideo)

                // Picture subtitles, placed over the video as they were on the disc.
                if let engine = model.engine, let cue = model.subtitleImage, let image = cue.image {
                    GeometryReader { full in
                        let place = Self.place(cue, video: engine.videoSize, screen: full.size, fill: model.fillScreen,
                                               lift: showControls ? 90 : 0)
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .frame(width: place.width, height: place.height)
                            .position(x: place.midX, y: place.midY)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                }

                if let engine = model.engine, !shrinkVideo, let styled = model.styledSubtitle {
                    ASSOverlay(frame: styled, video: engine.videoSize, fill: model.fillScreen, lift: showControls ? 120 : 0)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityElement()
                        .accessibilityLabel(styled.events.map(\.plainText).joined(separator: "\n"))
                }

                // The Cinestash engine's subtitles (VLC draws its own into the picture).
                if model.engine != nil, !shrinkVideo, let line = model.subtitleText {
                    VStack {
                        Spacer()
                        StyledSubtitle(text: line, style: model.subtitleStyle,
                                       size: max(14, geo.size.height / CGFloat(model.subtitleSize) * 0.6))
                            .padding(.horizontal, 40)
                            .padding(.bottom, (showControls ? 120 : 36) + geo.size.height * model.subtitleStyle.lift)
                    }
                    .allowsHitTesting(false)
                }

                // A transparent layer for gestures: tap shows/hides controls, double-tap
                // skips, vertical swipes set brightness (left) and volume (right), pinch fills.
                Color.clear
                    .contentShape(Rectangle())
                    .ignoresSafeArea()
                    .onTapGesture(count: 2, coordinateSpace: .local) { location in
                        let forward = location.x > geo.size.width / 2
                        model.skip(forward ? 10 : -10)
                        tapFeedback += 1
                        flash(forward ? "goforward.10" : "gobackward.10", forward ? "+10s" : "−10s")
                    }
                    .onTapGesture { withAnimation { showControls.toggle() }; scheduleHide() }
                    .gesture(verticalDrag(in: geo.size))
                    .simultaneousGesture(MagnifyGesture().onEnded { value in
                        if value.magnification > 1.1, !model.fillScreen {
                            model.setFill(true); flash("arrow.up.left.and.arrow.down.right", "Fill Screen")
                        } else if value.magnification < 0.9, model.fillScreen {
                            model.setFill(false); flash("arrow.down.right.and.arrow.up.left", "Fit to Screen")
                        }
                    })

                if model.isBuffering && !model.failed {
                    ProgressView().controlSize(.large).tint(.white)
                        .allowsHitTesting(false)
                }
                if model.failed {
                    VStack(spacing: 16) {
                        Text("This file couldn't be played.").foregroundStyle(.white)
                        if let detail = model.failureDetail {
                            Text(detail).font(.footnote).foregroundStyle(.white.opacity(0.8))
                                .multilineTextAlignment(.center).frame(maxWidth: 520)
                        }
                        Button("Close") { close() }.buttonStyle(.borderedProminent)
                    }
                }
                if let info = model.engineInfo {
                    VStack {
                        HStack {
                            Text(info)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(10)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
                                .textSelection(.enabled)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.top, 110)
                    .padding(.leading, 20)
                    .allowsHitTesting(false)
                }
                if let hud {
                    Label(hud.text, systemImage: hud.symbol)
                        .font(.headline)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
                if showControls { controls.transition(.opacity) }

                if let note = model.engineNote, showEngineNote, model.engineFeatures.isEmpty {
                    // A message rather than badges (e.g. why VLC is playing this file).
                    VStack {
                        Label(note, systemImage: "info.circle")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .frame(maxWidth: 560)
                            .padding(.top, 70)
                            .padding(.horizontal, 24)
                            .onTapGesture { withAnimation { showEngineNote = false } }
                        Spacer()
                    }
                    .transition(.opacity)
                    .task {
                        // Long enough to read (or screenshot); tap to hide sooner.
                        try? await Task.sleep(nanoseconds: 20_000_000_000)
                        withAnimation { showEngineNote = false }
                    }
                } else if let note = model.engineNote, showEngineNote {
                    VStack(alignment: .trailing, spacing: 8) {
                        FormatBadgeRow(features: model.engineFeatures)
                        Text("Cinestash Player")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.75))
                            .shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                        Spacer()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(note)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.top, 70)
                    .padding(.trailing, 28)
                    .onTapGesture { withAnimation { showEngineNote = false } }
                    .transition(.opacity)
                    .task {
                        // Like other players: shown briefly at the start; tap to hide sooner.
                        try? await Task.sleep(nanoseconds: 7_000_000_000)
                        withAnimation { showEngineNote = false }
                    }
                }

                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        if let countdown = model.upNextCountdown, let next = model.session.next {
                            upNextCard(next, countdown: countdown)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        } else if model.showSuggestion, let suggestion = model.session.suggestion {
                            suggestionCard(suggestion)
                                .transition(.move(edge: .trailing).combined(with: .opacity))
                        } else if model.showSkipIntro {
                            Button { model.skipIntro(); tapFeedback += 1 } label: {
                                Label(model.skipIntroTitle, systemImage: "forward.fill")
                                    .font(.headline)
                                    .padding(.horizontal, 18).padding(.vertical, 12)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                            }
                            .foregroundStyle(.white)
                        }
                    }
                    .padding(.trailing, 24)
                    .padding(.bottom, showControls ? 110 : 40)
                }
            }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        .sensoryFeedback(.impact(weight: .light), trigger: tapFeedback)
        .onAppear { scheduleHide() }
        .onChange(of: model.closed) { _, closed in if closed { close() } }
        .sheet(isPresented: $showOnlineSubtitles) {
            OnlineSubtitlesView(session: model.session) { model.addSubtitle($0) }
        }
        .sheet(isPresented: $showSubtitleTiming) {
            SubtitleTimingView(model: model).presentationDetents([.height(220)])
        }
        .sheet(isPresented: $showAudioSync) {
            AudioSyncView(model: model).presentationDetents([.height(220)])
        }
        .sheet(isPresented: $showSubtitleStyle) {
            NavigationStack {
                SubtitleStyleView(style: $model.subtitleStyle)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSubtitleStyle = false } } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// The picture shrinks while an Up Next or suggestion card is showing.
    private var shrinkVideo: Bool {
        model.upNextCountdown != nil || model.showSuggestion
    }

    private func suggestionCard(_ movie: PlayableItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Artwork(path: movie.artworkPath)
                .frame(width: 80, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 8) {
                Text(model.session.suggestionReason ?? "Watch Next").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    .lineLimit(2)
                Text(movie.title).font(.headline).lineLimit(2)
                if let year = movie.subtitle { Text(year).font(.caption).foregroundStyle(.white.opacity(0.7)) }
                HStack {
                    Button { model.playSuggestion() } label: { Label("Play", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                    Button("Not Now") { model.dismissSuggestion() }
                        .buttonStyle(.bordered)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: 360, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func upNextCard(_ next: PlayableItem, countdown: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Up Next in \(countdown)s").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            Text(next.subtitle ?? next.title).font(.headline).lineLimit(2)
            HStack {
                Button { model.playNextNow() } label: { Label("Play Now", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                Button("Cancel") { model.cancelUpNext() }
                    .buttonStyle(.bordered)
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(maxWidth: 300, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func verticalDrag(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { value in
                guard abs(value.translation.height) > abs(value.translation.width) else { return }
                if dragStart == nil {
                    let isLeft = value.startLocation.x < size.width / 2
                    dragStart = (isLeft: isLeft, value: isLeft ? Double(UIScreen.main.brightness) : 0)
                }
                guard let start = dragStart else { return }
                let delta = Double(-value.translation.height / max(size.height, 1))
                if start.isLeft {
                    let brightness = min(1, max(0, start.value + delta))
                    UIScreen.main.brightness = CGFloat(brightness)
                    flash("sun.max.fill", "\(Int(brightness * 100))%")
                } else {
                    let step = delta - start.value
                    dragStart = (isLeft: false, value: Double(delta))
                    let volume = model.changeVolume(by: step)
                    flash(volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", "\(Int(volume * 200))%")
                }
            }
            .onEnded { _ in dragStart = nil }
    }

    /// iPad keyboard: space plays/pauses, arrows skip and change volume, F fills, [ ] change
    /// chapter, P starts Picture in Picture, Esc closes. Hold ⌘ to see them listed.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("Play/Pause") {
                model.togglePlay()
                flash(model.isPlaying ? "play.fill" : "pause.fill", model.isPlaying ? "Play" : "Paused")
            }
            .keyboardShortcut(.space, modifiers: [])
            Button("Back 10 Seconds") { model.skip(-10); flash("gobackward.10", "−10s") }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Forward 10 Seconds") { model.skip(10); flash("goforward.10", "+10s") }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Button("Back 1 Minute") { model.skip(-60); flash("gobackward.60", "−1m") }
                .keyboardShortcut(.leftArrow, modifiers: .shift)
            Button("Forward 1 Minute") { model.skip(60); flash("goforward.60", "+1m") }
                .keyboardShortcut(.rightArrow, modifiers: .shift)
            Button("Volume Up") { keyVolume(0.05) }
                .keyboardShortcut(.upArrow, modifiers: [])
            Button("Volume Down") { keyVolume(-0.05) }
                .keyboardShortcut(.downArrow, modifiers: [])
            Button(model.fillScreen ? "Fit to Screen" : "Fill Screen") { model.setFill(!model.fillScreen) }
                .keyboardShortcut("f", modifiers: [])
            if !model.chapters.isEmpty {
                Button("Previous Chapter") { model.previousChapter(); flash("backward.end.fill", "Chapter") }
                    .keyboardShortcut("[", modifiers: [])
                Button("Next Chapter") { model.nextChapter(); flash("forward.end.fill", "Chapter") }
                    .keyboardShortcut("]", modifiers: [])
            }
            if model.pipPossible {
                Button("Picture in Picture") { model.togglePictureInPicture() }
                    .keyboardShortcut("p", modifiers: [])
            }
            Button("Close Player") { close() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    private func keyVolume(_ step: Double) {
        let volume = model.changeVolume(by: step)
        flash(volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", "\(Int(volume * 200))%")
    }

    private func flash(_ symbol: String, _ text: String) {
        withAnimation(.easeOut(duration: 0.15)) { hud = (symbol, text) }
        hudTask?.cancel()
        hudTask = Task {
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { withAnimation { hud = nil } }
        }
    }

    private var controls: some View {
        VStack {
            HStack(spacing: 16) {
                Button { close() } label: { Image(systemName: "xmark").font(.title2.weight(.semibold)) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    if let subtitle = model.session.item.subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                    }
                }
                Spacer()
                if model.pipPossible || model.pipActive {
                    Button { model.togglePictureInPicture() } label: {
                        Image(systemName: model.pipActive ? "pip.exit" : "pip.enter").font(.title3)
                    }
                    .accessibilityLabel("Picture in Picture")
                }
                RoutePicker().frame(width: 30, height: 30)
                if !model.chapters.isEmpty { chapterMenu }
                trackMenus
                moreMenu
            }
            .padding()
            Spacer()
            HStack(spacing: 48) {
                if !model.chapters.isEmpty {
                    Button { model.previousChapter(); tapFeedback += 1; scheduleHide() } label: { Image(systemName: "backward.end.fill").font(.system(size: 22)) }
                        .accessibilityLabel("Previous Chapter")
                }
                Button { model.skip(-10); scheduleHide() } label: { Image(systemName: "gobackward.10") }
                Button { model.togglePlay(); tapFeedback += 1; scheduleHide() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 44))
                }
                Button { model.skip(30); scheduleHide() } label: { Image(systemName: "goforward.30") }
                if !model.chapters.isEmpty {
                    Button { model.nextChapter(); tapFeedback += 1; scheduleHide() } label: { Image(systemName: "forward.end.fill").font(.system(size: 22)) }
                        .accessibilityLabel("Next Chapter")
                }
            }
            .font(.system(size: 30))
            Spacer()
            VStack(spacing: 4) {
                scrubBar
                HStack {
                    Text(Self.format(model.position))
                    if let index = model.currentChapter {
                        Text(model.chapters[index].title).lineLimit(1).foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer()
                    if model.rate != 1 { Text("\(Self.rateText(model.rate))×").foregroundStyle(.orange) }
                    if case .at(let date) = model.sleepTimer {
                        // Counts down live: "Sleep 23:10".
                        Label { Text(timerInterval: Date()...max(date, Date()), countsDown: true) } icon: {
                            Image(systemName: "moon.zzz.fill")
                        }
                        .foregroundStyle(.orange)
                    } else if model.sleepTimer == .endOfEpisode {
                        Image(systemName: "moon.zzz.fill").foregroundStyle(.orange)
                    }
                    Spacer()
                    Text("-" + Self.format(max(0, model.duration - model.position)))
                }
                .font(.caption.monospacedDigit())
            }
            .padding()
        }
        .foregroundStyle(.white)
        .background(LinearGradient(colors: [.black.opacity(0.7), .clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
        .contentShape(Rectangle())
        // Tapping anywhere that isn't a button hides the controls again.
        .onTapGesture { withAnimation { showControls = false } }
    }

    /// The timeline, with chapter marks and, while dragging, a preview picture of where you'll land.
    private var scrubBar: some View {
        let length = max(model.duration, 1)
        return Slider(value: Binding(get: { model.position }, set: { model.position = $0 }), in: 0...length) { editing in
            model.isScrubbing = editing
            if editing {
                model.requestScrubImage(at: model.position)
            } else {
                model.endScrubbing()
                model.seek(to: model.position)
            }
            scheduleHide()
        }
        .onChange(of: model.position) { _, value in
            if model.isScrubbing { model.requestScrubImage(at: value) }
        }
        // A light tick each time scrubbing crosses into another chapter.
        .sensoryFeedback(.selection, trigger: model.currentChapter) { _, _ in model.isScrubbing }
        .background {
            GeometryReader { geo in
                // The track runs between the thumb's centre at each end.
                let inset: CGFloat = 14
                let width = max(1, geo.size.width - inset * 2)
                ForEach(Array(model.chapters.enumerated()), id: \.offset) { index, chapter in
                    if index > 0 {
                        Capsule()
                            .fill(.white.opacity(0.85))
                            .frame(width: 2, height: 8)
                            .position(x: inset + width * CGFloat(Double(chapter.startNs) / 1e9 / length), y: geo.size.height / 2)
                    }
                }
            }
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            if model.isScrubbing {
                GeometryReader { geo in
                    let inset: CGFloat = 14
                    let width = max(1, geo.size.width - inset * 2)
                    let x = inset + width * CGFloat(min(1, max(0, model.position / length)))
                    let cardWidth: CGFloat = model.scrubImage == nil ? 120 : 220
                    let clamped = min(max(x, cardWidth / 2), geo.size.width - cardWidth / 2)
                    VStack(spacing: 6) {
                        if let image = model.scrubImage {
                            Image(decorative: image, scale: 1)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: cardWidth)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.8), lineWidth: 1.5))
                        }
                        VStack(spacing: 1) {
                            Text(Self.format(model.position)).font(.subheadline.monospacedDigit().weight(.semibold))
                            if let index = model.currentChapter {
                                Text(model.chapters[index].title).font(.caption2).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.6), in: Capsule())
                    }
                    .frame(width: cardWidth)
                    .shadow(color: .black.opacity(0.5), radius: 8)
                    .position(x: clamped, y: -(model.scrubImage == nil ? 24 : 24 + cardWidth * 9 / 32))
                }
                .allowsHitTesting(false)
            }
        }
    }

    private var chapterMenu: some View {
        Menu {
            ForEach(Array(model.chapters.enumerated()), id: \.offset) { index, chapter in
                Button { model.goToChapter(index); tapFeedback += 1; scheduleHide() } label: {
                    let label = "\(chapter.title)  ·  \(Self.format(Double(chapter.startNs) / 1e9))"
                    if index == model.currentChapter { Label(label, systemImage: "checkmark") } else { Text(label) }
                }
            }
        } label: { Image(systemName: "list.bullet.rectangle").font(.title3) }
        .accessibilityLabel("Chapters")
    }

    private var trackMenus: some View {
        HStack(spacing: 20) {
            Menu {
                Section {
                    ForEach(model.audioTracks) { track in
                        Button { model.selectAudio(track) } label: {
                            if track.id == model.currentAudio { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                        }
                    }
                }
                Section {
                    if model.engine != nil {
                        Toggle(isOn: Binding(get: { model.nightMode }, set: { model.setNightMode($0) })) {
                            Label("Night Mode", systemImage: "moon.stars")
                        }
                    }
                    Button("Audio Sync…", systemImage: "waveform.path") { showAudioSync = true }
                }
            } label: { Image(systemName: "speaker.wave.2.fill") }

            Menu {
                Section {
                    ForEach(model.subtitleTracks) { track in
                        Button { model.selectSubtitle(track) } label: {
                            if track.id == model.currentSubtitle { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                        }
                    }
                }
                Section {
                    Button("Search Online…", systemImage: "magnifyingglass") { showOnlineSubtitles = true }
                    Button("Timing…", systemImage: "clock.arrow.2.circlepath") { showSubtitleTiming = true }
                    Button("Style…", systemImage: "textformat") { showSubtitleStyle = true }
                    Menu("Size") {
                        ForEach(VLCPlayerModel.subtitleSizes, id: \.value) { size in
                            Button { model.setSubtitleSize(size.value) } label: {
                                if model.subtitleSize == size.value { Label(size.name, systemImage: "checkmark") } else { Text(size.name) }
                            }
                        }
                    }
                }
            } label: { Image(systemName: "captions.bubble.fill") }
        }
        .font(.title3)
    }

    private var moreMenu: some View {
        Menu {
            Menu("Playback Speed") {
                ForEach(VLCPlayerModel.speeds, id: \.self) { speed in
                    Button { model.setRate(speed) } label: {
                        if model.rate == speed { Label("\(Self.rateText(speed))×", systemImage: "checkmark") } else { Text("\(Self.rateText(speed))×") }
                    }
                }
            }
            Menu("Sleep Timer", systemImage: "moon.zzz") {
                if case .at = model.sleepTimer {
                    Button("Add 15 Minutes", systemImage: "plus") { model.extendSleepTimer(minutes: 15) }
                }
                Button("Off") { model.setSleepTimer(.off) }
                ForEach([15, 30, 45, 60, 90, 120], id: \.self) { minutes in
                    Button(minutes < 120 ? "\(minutes) minutes" : "2 hours") {
                        model.setSleepTimer(.at(Date().addingTimeInterval(Double(minutes) * 60)))
                    }
                }
                Button(model.session.isEpisode ? "End of Episode" : "End of Movie") { model.setSleepTimer(.endOfEpisode) }
            }
            if let engine = model.engine {
                Button(model.showEngineInfo ? "Hide Playback Details" : "Show Playback Details", systemImage: "info.circle") {
                    model.showEngineInfo.toggle()
                }
                Button("Copy Playback Details", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = engine.fullReport
                    flash("doc.on.doc", "Copied")
                }
            }
            Button(model.fillScreen ? "Fit to Screen" : "Fill Screen",
                   systemImage: model.fillScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                model.setFill(!model.fillScreen)
            }
            if let next = model.session.next {
                Button("Next Episode", systemImage: "forward.end.fill") { _ = next; model.playNextNow() }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.title3) }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && model.isPlaying && !model.isScrubbing {
                withAnimation { showControls = false }
            }
        }
    }

    private func close() {
        model.stop()
        PlaybackCoordinator.topViewController()?.dismiss(animated: true)
    }

    static func rateText(_ rate: Float) -> String {
        rate == rate.rounded() ? String(Int(rate)) : String(format: "%g", rate)
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Nudge subtitles earlier or later when they're out of sync.
struct SubtitleTimingView: View {
    @ObservedObject var model: VLCPlayerModel

    var body: some View {
        VStack(spacing: 18) {
            Text("Subtitle Timing").font(.headline)
            Text(model.subtitleDelay == 0 ? "In sync" : String(format: "%+.1f s", model.subtitleDelay))
                .font(.title2.monospacedDigit().bold())
            HStack(spacing: 14) {
                Button("−0.5s") { model.shiftSubtitles(by: -0.5) }
                Button("−0.1s") { model.shiftSubtitles(by: -0.1) }
                Button("Reset") { model.resetSubtitleDelay() }
                Button("+0.1s") { model.shiftSubtitles(by: 0.1) }
                Button("+0.5s") { model.shiftSubtitles(by: 0.5) }
            }
            .buttonStyle(.bordered)
            Text("Positive shows subtitles later.").font(.caption).foregroundStyle(.secondary)
        }
        .padding()
    }
}

/// Moves the sound earlier or later when it doesn't match the picture.
struct AudioSyncView: View {
    @ObservedObject var model: VLCPlayerModel

    var body: some View {
        VStack(spacing: 18) {
            Text("Audio Sync").font(.headline)
            Text(model.audioDelay == 0 ? "In sync" : String(format: "%+.2f s", model.audioDelay))
                .font(.title2.monospacedDigit().bold())
            HStack(spacing: 14) {
                Button("−0.1s") { model.shiftAudio(by: -0.1) }
                Button("−0.02s") { model.shiftAudio(by: -0.02) }
                Button("Reset") { model.resetAudioDelay() }
                Button("+0.02s") { model.shiftAudio(by: 0.02) }
                Button("+0.1s") { model.shiftAudio(by: 0.1) }
            }
            .buttonStyle(.bordered)
            Text("Positive plays the sound later. Use it when voices come before lips move.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
    }
}

/// Searches opensubtitles.com for the playing movie or episode.
struct OnlineSubtitlesView: View {
    let session: PlayerSession
    let onPick: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKeys.subtitleLanguages) private var languages = "en"
    @State private var results: [OpenSubtitlesClient.Result] = []
    @State private var loading = false
    @State private var message: String?
    @State private var downloading: Int?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Languages (e.g. en,es)", text: $languages)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
                ForEach(results) { result in
                    Button { Task { await pick(result) } } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(result.release.isEmpty ? result.fileName : result.release).font(.subheadline).lineLimit(2)
                                HStack(spacing: 8) {
                                    Text(result.language.uppercased()).bold()
                                    Label("\(result.downloads)", systemImage: "arrow.down.circle")
                                    if result.hearingImpaired { Image(systemName: "ear") }
                                }
                                .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if downloading == result.id { ProgressView() }
                        }
                    }
                    .disabled(downloading != nil)
                }
            }
            .overlay { if loading { ProgressView() } }
            .navigationTitle("Subtitles Online")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task { await search() }
        }
    }

    private func search() async {
        guard Store.shared.isPro else {
            message = "Searching subtitles online is part of Cinestash Pro."
            Store.shared.presentPaywall(reason: "Subtitles Online")
            return
        }
        guard let client = OpenSubtitlesClient() else {
            message = "Add a free opensubtitles.com API key in Settings → Subtitles to search online."
            return
        }
        loading = true
        defer { loading = false }
        do {
            results = try await client.search(movieTMDB: session.movieTMDB, showTMDB: session.showTMDB,
                                              season: session.season, episode: session.episode,
                                              query: session.searchTitle, languages: languages)
            message = results.isEmpty ? "No subtitles found." : nil
        } catch {
            message = "Search failed: \(error.localizedDescription)"
        }
    }

    private func pick(_ result: OpenSubtitlesClient.Result) async {
        guard let client = OpenSubtitlesClient() else { return }
        downloading = result.id
        defer { downloading = nil }
        do {
            let file = try await client.download(result)
            onPick(file)
            dismiss()
        } catch SourceError.http(let code, _) where code == 406 || code == 429 {
            message = "Daily download limit reached. Sign in with an opensubtitles.com account in Settings for more."
        } catch {
            message = "Download failed: \(error.localizedDescription)"
        }
    }
}
