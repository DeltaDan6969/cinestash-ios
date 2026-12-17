import SwiftUI
import VLCKitSPM

/// Drives VLC (MobileVLCKit). Plays MKV, AVI, WebM, DTS/TrueHD/AC3 audio, PGS/ASS subtitles, etc.
@MainActor
final class VLCPlayerModel: ObservableObject {
    struct Track: Identifiable, Hashable { let id: Int32; let name: String }

    let player = VLCMediaPlayer()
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

    private let url: URL
    private var resumeAt: Double
    private let onProgress: (Double, Double) -> Void
    private var timer: Timer?
    private var lastReport = Date.distantPast
    /// What the user asked for (play vs pause), independent of VLC's state reporting.
    private var wantsToPlay = true
    private var lastTime: Int32 = -1
    private var lastFraction: Float = -1
    private var lastProgressAt = Date()
    /// Set once video is actually running; before that the spinner always shows.
    private var hasStarted = false

    init(url: URL, resumeAt: Double, onProgress: @escaping (Double, Double) -> Void) {
        self.url = url
        self.resumeAt = resumeAt
        self.onProgress = onProgress
    }

    func start(in view: UIView) {
        guard player.media == nil else { return }
        player.drawable = view
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=3000")
        player.media = media
        player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let state = player.state
        let time = player.time.intValue

        // VLC can report "buffering" for the whole time a network stream plays,
        // so the state alone can't drive the spinner. Playback counts as running
        // once the clock or position moves, VLC says "playing", or video is on
        // screen. After that the spinner only returns for a real stall.
        let fraction = player.position
        if time != lastTime || abs(fraction - lastFraction) > 0.00001 {
            if lastTime >= 0 && time > 0 { hasStarted = true }
            lastTime = time
            lastFraction = fraction
            lastProgressAt = Date()
        }
        if state == .playing || (player.hasVideoOut && time > 0) { hasStarted = true }
        let stalled = Date().timeIntervalSince(lastProgressAt) > 3
        let finished = state == .ended || state == .stopped
        let nowFailed = state == .error
        let nowBuffering = wantsToPlay && !finished && !nowFailed
            && (!hasStarted || (stalled && state != .playing))
        let nowPlaying = wantsToPlay && !finished && !nowFailed

        if isBuffering != nowBuffering { isBuffering = nowBuffering }
        if isPlaying != nowPlaying { isPlaying = nowPlaying }
        if failed != nowFailed { failed = nowFailed }
        let length = Double(player.media?.length.intValue ?? 0) / 1000
        if length > 0, length != duration { duration = length }
        if !isScrubbing {
            let seconds = Double(max(0, time)) / 1000
            if abs(seconds - position) >= 0.25 { position = seconds }
        }

        if resumeAt > 0, duration > 0, state == .playing || state == .buffering {
            player.time = VLCTime(int: Int32(resumeAt * 1000))
            resumeAt = 0
        }
        refreshTracks()
        if Date().timeIntervalSince(lastReport) > 5, position > 0 {
            lastReport = Date()
            onProgress(position, duration)
        }
    }

    private func refreshTracks() {
        func tracks(names: [Any], indexes: [Any]) -> [Track] {
            zip(indexes, names).compactMap { index, name in
                guard let i = (index as? NSNumber)?.int32Value else { return nil }
                return Track(id: i, name: (name as? String) ?? "Track \(i)")
            }
        }
        let audio = tracks(names: player.audioTrackNames, indexes: player.audioTrackIndexes)
        let subs = tracks(names: player.videoSubTitlesNames, indexes: player.videoSubTitlesIndexes)
        if audio != audioTracks { audioTracks = audio }
        if subs != subtitleTracks { subtitleTracks = subs }
        currentAudio = player.currentAudioTrackIndex
        currentSubtitle = player.currentVideoSubTitleIndex
    }

    func togglePlay() {
        wantsToPlay.toggle()
        if wantsToPlay { player.play() } else { player.pause() }
        lastProgressAt = Date()
        isPlaying = wantsToPlay
        if !wantsToPlay { isBuffering = false }
    }
    func skip(_ seconds: Int32) {
        if seconds > 0 { player.jumpForward(seconds) } else { player.jumpBackward(-seconds) }
        lastProgressAt = Date()
    }
    func seek(to seconds: Double) {
        player.time = VLCTime(int: Int32(seconds * 1000))
        lastProgressAt = Date()
    }
    func selectAudio(_ id: Int32) { player.currentAudioTrackIndex = id }
    func selectSubtitle(_ id: Int32) { player.currentVideoSubTitleIndex = id }

    func stop() {
        timer?.invalidate()
        timer = nil
        onProgress(position, duration)
        player.stop()
        player.drawable = nil
    }
}

private struct VLCDrawable: UIViewRepresentable {
    let model: VLCPlayerModel
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        // VLC renders into this view; it must not swallow taps meant for our controls.
        view.isUserInteractionEnabled = false
        DispatchQueue.main.async { model.start(in: view) }
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct VLCPlayerScreen: View {
    @ObservedObject var model: VLCPlayerModel
    let title: String
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VLCDrawable(model: model).ignoresSafeArea()
                .allowsHitTesting(false)

            // A transparent layer that always receives taps to show/hide the controls.
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture { withAnimation { showControls.toggle() }; scheduleHide() }

            if model.isBuffering && !model.failed {
                ProgressView().controlSize(.large).tint(.white)
                    .allowsHitTesting(false)
            }
            if model.failed {
                VStack(spacing: 16) {
                    Text("This file couldn't be played.").foregroundStyle(.white)
                    Button("Close") { close() }.buttonStyle(.borderedProminent)
                }
            }
            if showControls { controls.transition(.opacity) }
        }
        .statusBarHidden(!showControls)
        .persistentSystemOverlays(.hidden)
        .onAppear { scheduleHide() }
    }

    private var controls: some View {
        VStack {
            HStack(spacing: 16) {
                Button { close() } label: { Image(systemName: "xmark").font(.title2.weight(.semibold)) }
                Text(title).font(.headline).lineLimit(1)
                Spacer()
                trackMenus
            }
            .padding()
            Spacer()
            HStack(spacing: 48) {
                Button { model.skip(-10); scheduleHide() } label: { Image(systemName: "gobackward.10") }
                Button { model.togglePlay(); scheduleHide() } label: {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 44))
                }
                Button { model.skip(30); scheduleHide() } label: { Image(systemName: "goforward.30") }
            }
            .font(.system(size: 30))
            Spacer()
            VStack(spacing: 4) {
                Slider(value: Binding(get: { model.position }, set: { model.position = $0 }),
                       in: 0...max(model.duration, 1)) { editing in
                    model.isScrubbing = editing
                    if !editing { model.seek(to: model.position) }
                    scheduleHide()
                }
                HStack {
                    Text(Self.format(model.position))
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

    private var trackMenus: some View {
        HStack(spacing: 20) {
            Menu {
                ForEach(model.audioTracks) { track in
                    Button { model.selectAudio(track.id) } label: {
                        if track.id == model.currentAudio { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                    }
                }
            } label: { Image(systemName: "speaker.wave.2.fill") }
            .disabled(model.audioTracks.count < 2)

            Menu {
                ForEach(model.subtitleTracks) { track in
                    Button { model.selectSubtitle(track.id) } label: {
                        if track.id == model.currentSubtitle { Label(track.name, systemImage: "checkmark") } else { Text(track.name) }
                    }
                }
            } label: { Image(systemName: "captions.bubble.fill") }
            .disabled(model.subtitleTracks.isEmpty)
        }
        .font(.title3)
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

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
