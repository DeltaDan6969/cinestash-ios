import SwiftUI
import SwiftData
import AVKit

/// Opens videos and keeps their progress.
@MainActor
final class TVPlayback: ObservableObject {
    @Published var current: TVSession?
    @Published var isOpening = false
    @Published var error: String?
    private let registry: SourceRegistry
    private let context: ModelContext

    init(registry: SourceRegistry, context: ModelContext) {
        self.registry = registry
        self.context = context
    }

    func play(_ item: PlayableItem, fromStart: Bool = false) {
        guard !isOpening else { return }
        isOpening = true
        Task {
            defer { isOpening = false }
            do {
                let request = try await registry.source(id: item.sourceID).playbackRequest(for: item.file)
                let url = request.needsProxy ? try await LocalStreamProxy.shared.localURL(for: request) : request.url
                let engine = try await CinestashEngine.open(url: url, cacheKey: item.progressKey)
                let record = progress(for: item)
                let resume = fromStart || record.isWatched || !record.isInProgress ? 0 : record.position
                current = TVSession(item: item, engine: engine, resumeAt: resume, library: library(item), playback: self)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func library(_ item: PlayableItem) -> LibraryItem? {
        let key = item.progressKey
        return try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first
    }

    func next(after item: LibraryItem) -> PlayableItem? {
        guard item.kind == .episode else { return nil }
        let episodes = ((try? context.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? [])
            .filter { $0.showGroupKey == item.showGroupKey }.sortedByEpisode()
        guard let index = episodes.firstIndex(where: { $0.key == item.key }), index + 1 < episodes.count else { return nil }
        return episodes[index + 1].playable()
    }

    func sidecar(_ file: RemoteItem, sourceID: UUID) async -> Data? {
        guard let request = try? await registry.source(id: sourceID).playbackRequest(for: file) else { return nil }
        guard request.needsProxy else { return try? await HTTP.send(URLRequest(url: request.url)) }
        guard let url = try? await LocalStreamProxy.shared.localURL(for: request) else { return nil }
        return try? await HTTP.send(URLRequest(url: url))
    }

    private func progress(for item: PlayableItem) -> PlaybackProgress {
        let key = item.progressKey
        if let found = try? context.fetch(FetchDescriptor<PlaybackProgress>(predicate: #Predicate<PlaybackProgress> { $0.key == key })).first {
            return found
        }
        let record = PlaybackProgress(key: key, sourceID: item.sourceID, fileID: item.file.id, fileName: item.file.name, title: item.title)
        record.subtitle = item.subtitle
        record.artworkPath = item.artworkPath
        context.insert(record)
        return record
    }

    func save(_ item: PlayableItem, position: Double, duration: Double, final: Bool) {
        let record = progress(for: item)
        record.position = position
        if duration > 0 { record.duration = duration }
        if duration > 0, position >= duration * 0.93 { record.watched = true } else if position > 30 { record.watched = nil }
        record.updatedAt = Date()
        try? context.save()
        if final { TVBackup.save(context) }
    }
}

/// One video being played.
@MainActor
final class TVSession: ObservableObject, Identifiable {
    struct Track: Identifiable, Hashable { let id: String; let title: String }

    let item: PlayableItem
    let engine: CinestashEngine
    let next: PlayableItem?
    private let playback: TVPlayback
    private let resumeAt: Double
    /// Where audio and subtitle choices are remembered: the show for episodes, the film otherwise.
    private let memoryKey: String
    private let sidecars: [RemoteItem]

    @Published var position = 0.0
    @Published var state = CinestashEngine.State.buffering
    @Published var subtitles: [Track] = [Track(id: "off", title: String(localized: "Off"))]
    @Published var subtitle = "off"
    @Published var line: String?
    @Published var styled: ASSFrame?
    @Published var image: ImageCue?
    @Published var finished = false
    /// Seconds until the next episode starts.
    @Published var countdown: Int?
    private var cancelledNext = false
    private var timer: Timer?
    private var lastSave = Date()
    private var stopped = false

    init(item: PlayableItem, engine: CinestashEngine, resumeAt: Double, library: LibraryItem?, playback: TVPlayback) {
        self.item = item
        self.engine = engine
        self.resumeAt = resumeAt
        self.playback = playback
        next = library.flatMap(playback.next(after:))
        memoryKey = library.map { $0.kind == .episode ? $0.showGroupKey : $0.key } ?? item.progressKey
        sidecars = library?.subtitleFiles ?? []
        subtitles += engine.textTracks.map { Track(id: "mkv:\($0.number)", title: $0.title) }
            + engine.imageTracks.map { Track(id: "img:\($0.number)", title: $0.title) }
    }

    func start() {
        guard timer == nil, !stopped else { return }
        let memory = TrackMemory.load(memoryKey)
        engine.start(at: resumeAt)
        if let audio = memory.audio, let track = engine.audioChoices.first(where: { $0.title == audio }) { engine.selectAudio(track.number) }
        if let name = memory.subtitle, let track = subtitles.first(where: { $0.title == name }) { choose(track, remember: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        Task {
            for file in sidecars {
                guard let data = await playback.sidecar(file, sourceID: item.sourceID), !stopped else { continue }
                let cues = SubtitleParser.parse(data, fileName: file.name)
                guard !cues.isEmpty else { continue }
                let track = Track(id: "file:" + file.id, title: SubtitleChoice.title(forFile: file.name))
                engine.cueStore.set(track.id, cues)
                if cues.contains(where: { $0.styled != nil }) {
                    engine.cueStore.setScript(track.id, ASSScript(header: SubtitleParser.decode(data)))
                }
                subtitles.append(track)
                // As on the iPhone: the first file next to the video comes on by itself.
                if subtitle == "off", memory.subtitle == nil || memory.subtitle == track.title { choose(track, remember: false) }
            }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        timer?.invalidate()
        if position > 0 { playback.save(item, position: position, duration: engine.duration, final: true) }
        engine.stop()
    }

    private func tick() {
        guard !stopped else { return }
        engine.update()
        if state != engine.state { state = engine.state }
        let now = engine.currentTime
        if abs(now - position) >= 0.5 { position = now }

        let text = subtitle != "off" && !subtitle.hasPrefix("img:")
        let frame = text ? engine.cueStore.styled(subtitle, at: now) : nil
        let visible = frame?.events.isEmpty == false ? frame : nil
        if visible != styled { styled = visible }
        let plain = text && frame == nil ? engine.cueStore.text(subtitle, at: now) : nil
        if plain != line { line = plain }
        let picture = engine.imageCue(at: now)
        if picture?.startNs != image?.startNs { image = picture }

        if Date().timeIntervalSince(lastSave) > 10, position > 0, state == .playing {
            lastSave = Date()
            playback.save(item, position: position, duration: engine.duration, final: false)
        }
        if next != nil, !cancelledNext, engine.duration > 60 {
            let left = engine.duration - now
            let value = left <= 20 ? max(0, Int(left)) : nil
            if countdown != value { countdown = value }
        }
        if state == .ended, !finished {
            if next != nil, !cancelledNext { playNext() } else { finished = true }
        }
    }

    func playNext() {
        guard let next else { return }
        stop()
        finished = true
        // Once this player's screen has closed.
        Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            playback.play(next)
        }
    }

    func cancelNext() {
        cancelledNext = true
        countdown = nil
    }

    func toggle() { if engine.isPlaying { engine.pause() } else { engine.play() } }

    func skip(_ seconds: Double) {
        let target = max(0, min(engine.duration, position + seconds))
        engine.seek(to: target)
        position = target
    }

    func chooseAudio(_ track: CinestashEngine.AudioChoice) {
        engine.selectAudio(track.number)
        TrackMemory.save(memoryKey, audio: track.title)
        objectWillChange.send()
    }

    func choose(_ track: Track, remember: Bool = true) {
        subtitle = track.id
        engine.selectImageSubtitle(track.id.hasPrefix("img:") ? UInt64(track.id.dropFirst(4)) : nil)
        if remember { TrackMemory.save(memoryKey, subtitle: track.id == "off" ? "off" : track.title) }
    }
}

/// The engine's picture. Also asks the TV for the video's own mode (Dolby Vision, HDR, 24 Hz) when the
/// person has Match Content turned on in Apple TV's settings.
private struct TVVideo: UIViewRepresentable {
    let engine: CinestashEngine

    final class Surface: UIView {
        let picture = EngineVideoView()
        var format: (format: CMVideoFormatDescription, frameRate: Float)?
        private weak var display: AVDisplayManager?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let manager = window?.avDisplayManager, let format, manager.isDisplayCriteriaMatchingEnabled else { return }
            display = manager
            manager.preferredDisplayCriteria = AVDisplayCriteria(refreshRate: format.frameRate, formatDescription: format.format)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            picture.frame = bounds
        }

        func resetDisplay() { display?.preferredDisplayCriteria = nil }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.backgroundColor = .black
        view.addSubview(view.picture)
        view.picture.videoLayer = engine.displayLayer
        view.format = engine.displayFormat
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {}

    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.resetDisplay() }
}

struct TVPlayerView: View {
    @StateObject var session: TVSession
    @Environment(\.dismiss) private var dismiss
    @State private var showControls = true
    @State private var showOptions = false
    @State private var hide: Task<Void, Never>?
    @FocusState private var focused: Bool

    init(session: TVSession) { _session = StateObject(wrappedValue: session) }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                TVVideo(engine: session.engine)
                subtitles(in: geo.size)
                if !showOptions {
                    Color.clear.contentShape(Rectangle())
                        .focusable()
                        .focused($focused)
                        .onTapGesture { session.toggle(); reveal() }
                        .onMoveCommand { direction in
                            switch direction {
                            case .left: session.skip(-10); reveal()
                            case .right: session.skip(10); reveal()
                            case .down: showOptions = true
                            default: reveal()
                            }
                        }
                        .accessibilityLabel("Video")
                }
                if session.state == .buffering { ProgressView().scaleEffect(1.6) }
                if session.state == .failed {
                    VStack(spacing: 24) {
                        Text("This file couldn't be played.").font(.title3)
                        Text(session.engine.errorText ?? "").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if showControls && !showOptions { controls }
                if let countdown = session.countdown, let next = session.next, !showOptions {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Next episode in \(countdown)").font(.headline)
                        Text(next.subtitle ?? next.title).foregroundStyle(.secondary)
                    }
                    .padding(30).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(80)
                }
                if showOptions { options }
            }
        }
        .ignoresSafeArea()
        .onPlayPauseCommand { session.toggle(); reveal() }
        .onExitCommand {
            if showOptions { showOptions = false; focused = true } else if session.countdown != nil { session.cancelNext() } else { close() }
        }
        .onAppear { session.start(); focused = true; reveal() }
        .onDisappear { session.stop() }
        .onChange(of: session.finished) { _, done in if done { close() } }
        .onChange(of: showOptions) { _, open in if !open { focused = true } }
    }

    private func close() {
        session.stop()
        dismiss()
    }

    private func reveal() {
        showControls = true
        hide?.cancel()
        hide = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled, session.state == .playing { withAnimation { showControls = false } }
        }
    }

    @ViewBuilder private func subtitles(in size: CGSize) -> some View {
        if let image = session.image, let picture = image.image {
            let place = image.place(video: session.engine.videoSize, screen: size, fill: false, lift: 0)
            Image(decorative: picture, scale: 1).resizable()
                .frame(width: place.width, height: place.height).position(x: place.midX, y: place.midY)
        }
        if let styled = session.styled {
            ASSOverlay(frame: styled, video: session.engine.videoSize, fill: false, lift: 0).allowsHitTesting(false)
        }
        if let line = session.line {
            VStack {
                Spacer()
                StyledSubtitle(text: line, style: SubtitleStyle.saved, size: 48).padding(.bottom, 80)
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            HStack(alignment: .bottom) {
                VStack(alignment: .leading) {
                    Text(session.item.title).font(.title3.bold())
                    if let subtitle = session.item.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    TimelineView(.periodic(from: .now, by: 1)) { clock in
                        if let ends = Format.endsAt(position: session.position, duration: session.engine.duration, now: clock.date) {
                            Text(ends).font(.callout.monospacedDigit())
                        }
                    }
                    Text(session.engine.features.joined(separator: " · ")).font(.caption)
                }
            }
            ProgressView(value: min(1, session.position / max(1, session.engine.duration))).tint(.orange)
            HStack {
                Text(time(session.position))
                Spacer()
                Text("Press down for sound and subtitles").foregroundStyle(.secondary)
                Spacer()
                Text("-" + time(max(0, session.engine.duration - session.position)))
            }
            .font(.caption.monospacedDigit())
        }
        .padding(80)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .center, endPoint: .bottom))
        .allowsHitTesting(false)
    }

    private var options: some View {
        HStack(alignment: .top, spacing: 60) {
            list("Sound") {
                ForEach(session.engine.audioChoices) { track in
                    choice(track.title, on: track.number == session.engine.currentAudio) { session.chooseAudio(track) }
                }
            }
            list("Subtitles") {
                ForEach(session.subtitles) { track in
                    choice(track.title, on: track.id == session.subtitle) { session.choose(track) }
                }
            }
        }
        .padding(60)
        .frame(maxWidth: .infinity, maxHeight: 560)
        .background(.ultraThinMaterial)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func list<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.headline)
            ScrollView { VStack(spacing: 16) { content() }.padding(20) }
        }
        .focusSection()
    }

    private func choice(_ title: String, on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { Text(title).lineLimit(1); Spacer(); if on { Image(systemName: "checkmark") } }.frame(maxWidth: .infinity)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func time(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
