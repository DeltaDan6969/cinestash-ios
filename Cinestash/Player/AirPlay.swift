import AVFoundation
import AVKit
import SwiftUI

/// AirPlay to TVs (LG, Samsung, Sony, Vizio… with AirPlay 2, and Apple TV).
///
/// When an AirPlay device is chosen, Cinestash sends it the video itself rather than mirroring
/// the screen: the TV fetches the stream from this iPhone over Wi-Fi and decodes it, so 4K, HDR10,
/// Dolby Vision and Dolby Atmos reach the TV when it supports them. MKV files are repackaged on the
/// way (the same stream the Chromecast gets). The iPhone shows the controls.
enum AirPlayRoute {
    /// True while the iPhone's audio and video go to an AirPlay device.
    static var isActive: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    /// True while the whole screen is mirrored to a TV: Cinestash Player then shows there as it is.
    static var isMirroring: Bool {
        UIScreen.screens.count > 1
    }

    static var deviceName: String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first { $0.portType == .airPlay }?.portName
    }
}

/// Watches for an AirPlay device being picked (or dropped) while something plays.
final class AirPlayWatcher {
    private var observer: NSObjectProtocol?
    private var wasActive: Bool

    /// `changed` runs on the main thread with the new state, only when it actually changes.
    init(changed: @escaping @MainActor (Bool) -> Void) {
        wasActive = AirPlayRoute.isActive
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let active = AirPlayRoute.isActive
            guard active != self.wasActive else { return }
            self.wasActive = active
            MainActor.assumeIsolated { changed(active) }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
}

/// The AirPlay button for toolbars: pick a TV first, then everything you play goes to it.
struct AirPlayButton: View {
    var body: some View {
        AirPlayPickerRepresentable()
            .frame(width: 28, height: 28)
            .accessibilityLabel("AirPlay to a TV")
    }
}

private struct AirPlayPickerRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .orange
        view.activeTintColor = .orange
        view.prioritizesVideoDevices = true
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// The AirPlay and Cast buttons for a screen's toolbar. They float on their own, with no glass
/// capsule behind them; the Cast button only appears when a Chromecast is on the Wi-Fi.
struct TVToolbarItem: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            HStack(spacing: 16) {
                AirPlayButton()
                CastButton()
            }
            .shadow(color: .black.opacity(0.6), radius: 4)
        }
        .withoutGlassBackground()
    }
}

extension ToolbarContent {
    /// iOS 26 puts toolbar buttons on a shared glass background; this leaves it off.
    @ToolbarContentBuilder
    func withoutGlassBackground() -> some ToolbarContent {
        if #available(iOS 26.0, *) {
            sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}
