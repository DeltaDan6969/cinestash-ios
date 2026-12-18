import AVKit
import UIKit

/// Picture in Picture for Cinestash Player: the engine's picture layer shown in a floating
/// window. Starts by itself when you leave the app while a film is playing, or from the
/// player's button.
@MainActor
final class EnginePiP: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private(set) var controller: AVPictureInPictureController?
    private weak var engine: CinestashEngine?
    /// Play (true) or pause (false) asked for from the floating window.
    var onSetPlaying: ((Bool) -> Void)?
    /// Skip forward or back by this many seconds, from the floating window.
    var onSkip: ((Double) -> Void)?
    var onActiveChanged: ((Bool) -> Void)?
    private var possibleObservation: NSKeyValueObservation?
    var onPossibleChanged: ((Bool) -> Void)?

    init(engine: CinestashEngine) {
        self.engine = engine
        super.init()
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: engine.displayLayer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            let possible = controller.isPictureInPicturePossible
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onPossibleChanged?(possible) } }
        }
    }

    var isActive: Bool { controller?.isPictureInPictureActive ?? false }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() } else { controller.startPictureInPicture() }
    }

    /// Tells the floating window that play/pause or the length changed.
    func refresh() { controller?.invalidatePlaybackState() }

    func end() {
        possibleObservation = nil
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.delegate = nil
        controller = nil
        engine?.keepsPlayingInBackground = false
    }

    // MARK: Playback (asked by the floating window)

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        MainActor.assumeIsolated { onSetPlaying?(playing) }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        let duration: Double = MainActor.assumeIsolated { engine?.duration ?? 0 }
        guard duration > 0 else { return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity) }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { !(engine?.isPlaying ?? false) }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        let seconds = skipInterval.seconds
        MainActor.assumeIsolated { if seconds.isFinite { onSkip?(seconds) } }
        completionHandler()
    }

    nonisolated func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    // MARK: Window

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.keepsPlayingInBackground = true
            engine?.log.add("Picture in Picture started")
            onActiveChanged?(true)
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            engine?.keepsPlayingInBackground = false
            engine?.log.add("Picture in Picture ended")
            // Closed with the window's X while the app is away: stop the sound too.
            if UIApplication.shared.applicationState != .active { onSetPlaying?(false) }
            onActiveChanged?(false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        let message = error.localizedDescription
        MainActor.assumeIsolated {
            engine?.keepsPlayingInBackground = false
            engine?.log.add("Picture in Picture couldn't start: \(message)")
            onActiveChanged?(false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        // The player screen stays open underneath, so there's nothing to bring back.
        completionHandler(true)
    }
}
