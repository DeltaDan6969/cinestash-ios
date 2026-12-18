import SwiftUI
#if canImport(GoogleCast)
import GoogleCast
#endif

/// Chromecast support: finds Cast devices on the Wi-Fi and plays videos on them.
///
/// The Chromecast fetches the video from this phone over Wi-Fi (through the local stream
/// proxy), so the phone needs to stay on the same network with Cinestash open or in the
/// background for a while. MKV files with HEVC video are repackaged as HLS on the way.
@MainActor
final class CastManager: ObservableObject {
    static let shared = CastManager()

    /// True while connected to a Cast device.
    @Published private(set) var isConnected = false
    @Published private(set) var deviceName: String?
    /// True when a Chromecast is on the Wi-Fi (the Cast button only shows then).
    @Published private(set) var devicesAvailable = false

    #if canImport(GoogleCast)
    private var listener: SessionListener?
    #endif

    var isAvailable: Bool {
        #if canImport(GoogleCast)
        return true
        #else
        return false
        #endif
    }

    /// Call once at launch. Starts looking for Chromecasts on the Wi-Fi.
    func setUp() {
        #if canImport(GoogleCast)
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        options.physicalVolumeButtonsWillControlDeviceVolume = true
        // Look for Chromecasts straight away, so the Cast button appears only when there is one
        // (a hidden button would leave an empty gap in the toolbar).
        options.startDiscoveryAfterFirstTapOnCastButton = false
        GCKCastContext.setSharedInstanceWith(options)
        devicesAvailable = GCKCastContext.sharedInstance().castState != .noDevicesAvailable
        NotificationCenter.default.addObserver(forName: .gckCastStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.devicesAvailable = GCKCastContext.sharedInstance().castState != .noDevicesAvailable
            }
        }
        let listener = SessionListener { [weak self] name in
            MainActor.assumeIsolated {
                self?.isConnected = name != nil
                self?.deviceName = name
                if name == nil { LocalStreamProxy.shared.stopLAN() }
            }
        }
        GCKCastContext.sharedInstance().sessionManager.add(listener)
        self.listener = listener
        #endif
    }

    /// Sends a video to the connected Chromecast. `url` must be reachable over Wi-Fi.
    func load(url: URL, contentType: String, isHLS: Bool, title: String, subtitle: String?,
              posterPath: String?, isEpisode: Bool, startAt: Double) -> Bool {
        #if canImport(GoogleCast)
        guard let client = GCKCastContext.sharedInstance().sessionManager.currentCastSession?.remoteMediaClient else {
            return false
        }
        let metadata = GCKMediaMetadata(metadataType: isEpisode ? .tvShow : .movie)
        metadata.setString(title, forKey: kGCKMetadataKeyTitle)
        if let subtitle { metadata.setString(subtitle, forKey: kGCKMetadataKeySubtitle) }
        if let poster = TMDBClient.imageURL(posterPath, size: "w500") {
            metadata.addImage(GCKImage(url: poster, width: 500, height: 750))
        }
        let builder = GCKMediaInformationBuilder(contentURL: url)
        builder.streamType = .buffered
        builder.contentType = contentType
        builder.metadata = metadata
        if isHLS { builder.hlsVideoSegmentFormat = .FMP4 }
        let options = GCKMediaLoadOptions()
        options.playPosition = startAt
        options.autoplay = true
        client.loadMedia(builder.build(), with: options)
        GCKCastContext.sharedInstance().presentDefaultExpandedMediaControls()
        return true
        #else
        return false
        #endif
    }
}

#if canImport(GoogleCast)
private final class SessionListener: NSObject, GCKSessionManagerListener {
    let changed: (String?) -> Void
    init(changed: @escaping (String?) -> Void) { self.changed = changed }

    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKSession) {
        changed(session.device.friendlyName ?? "Chromecast")
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didResumeSession session: GCKSession) {
        changed(session.device.friendlyName ?? "Chromecast")
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKSession, withError error: Error?) {
        changed(nil)
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKSession, withError error: Error) {
        changed(nil)
    }
}
#endif

/// The standard Cast button. Takes no space at all unless a Chromecast is on the Wi-Fi.
struct CastButton: View {
    @ObservedObject private var cast = CastManager.shared

    var body: some View {
        #if canImport(GoogleCast)
        if cast.devicesAvailable || cast.isConnected {
            CastButtonRepresentable()
                .frame(width: 28, height: 28)
                .accessibilityLabel("Cast to a device")
        }
        #else
        EmptyView()
        #endif
    }
}

#if canImport(GoogleCast)
private struct CastButtonRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> GCKUICastButton {
        let button = GCKUICastButton(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
        button.tintColor = .orange
        return button
    }
    func updateUIView(_ uiView: GCKUICastButton, context: Context) {}
}
#endif
