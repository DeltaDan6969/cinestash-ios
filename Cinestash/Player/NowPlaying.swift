import MediaPlayer
import UIKit

/// What's playing, on the Lock Screen, in Control Center and on headphones and AirPods:
/// title, poster, progress, and play/pause, skip and scrub.
@MainActor
final class NowPlaying {
    struct Actions {
        var play: () -> Void
        var pause: () -> Void
        var toggle: () -> Void
        var skip: (Double) -> Void
        var seek: (Double) -> Void
        var next: (() -> Void)?
    }

    private var info: [String: Any] = [:]
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lastPlaying: Bool?
    private var lastRate: Float = 1
    private var lastUpdate = Date.distantPast
    private var lastPosition: Double = 0
    private var ended = false

    init(title: String, subtitle: String?, artworkPath: String?, actions: Actions) {
        info[MPMediaItemPropertyTitle] = title
        if let subtitle { info[MPMediaItemPropertyArtist] = subtitle }
        info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
        info[MPNowPlayingInfoPropertyPlaybackRate] = 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, _ action: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: action)))
        }
        add(center.playCommand) { _ in MainActor.assumeIsolated { actions.play() }; return .success }
        add(center.pauseCommand) { _ in MainActor.assumeIsolated { actions.pause() }; return .success }
        add(center.togglePlayPauseCommand) { _ in MainActor.assumeIsolated { actions.toggle() }; return .success }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        add(center.skipForwardCommand) { event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            MainActor.assumeIsolated { actions.skip(interval) }
            return .success
        }
        add(center.skipBackwardCommand) { event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            MainActor.assumeIsolated { actions.skip(-interval) }
            return .success
        }
        add(center.changePlaybackPositionCommand) { event in
            guard let time = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            MainActor.assumeIsolated { actions.seek(time) }
            return .success
        }
        if let next = actions.next {
            add(center.nextTrackCommand) { _ in MainActor.assumeIsolated { next() }; return .success }
        } else {
            center.nextTrackCommand.isEnabled = false
        }
        center.previousTrackCommand.isEnabled = false

        if let url = TMDBClient.imageURL(artworkPath, size: "w500") {
            Task { [weak self] in
                guard let image = await ImageCache.shared.image(for: url) else { return }
                self?.setArtwork(image)
            }
        }
    }

    private func setArtwork(_ image: UIImage) {
        guard !ended else { return }
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// Called a couple of times a second; only passes changes (and a resync every 10 s) to the system.
    func update(position: Double, duration: Double, rate: Float, playing: Bool) {
        guard !ended else { return }
        let expected = lastPosition + (lastPlaying == true ? Date().timeIntervalSince(lastUpdate) * Double(lastRate) : 0)
        let jumped = abs(expected - position) > 2
        guard playing != lastPlaying || rate != lastRate || jumped || Date().timeIntervalSince(lastUpdate) > 10 else { return }
        lastPlaying = playing
        lastRate = rate
        lastUpdate = Date()
        lastPosition = position
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? Double(rate) : 0.0
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
    }

    /// Clears the Lock Screen and stops listening to the buttons.
    func end() {
        guard !ended else { return }
        ended = true
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }
}
