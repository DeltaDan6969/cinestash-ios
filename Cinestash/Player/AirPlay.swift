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
