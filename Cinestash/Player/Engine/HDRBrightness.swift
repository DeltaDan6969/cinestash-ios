import UIKit

/// Turns the screen up to full while HDR plays (Settings → Full Brightness for HDR), and puts
/// it back afterwards. Undone while the app is in the background and redone on return.
@MainActor
final class HDRBrightness {
    private var saved: CGFloat?
    private weak var screen: UIScreen?
    private var observers: [NSObjectProtocol] = []
    private var active = false

    func begin() {
        guard !active, UserDefaults.standard.object(forKey: SettingsKeys.hdrFullBrightness) as? Bool ?? true else { return }
        let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
        guard let screen = scene?.screen else { return }
        active = true
        self.screen = screen
        apply()
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.undo() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            },
        ]
    }

    func end() {
        undo()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        active = false
    }

    private func apply() {
        guard active, let screen, saved == nil else { return }
        saved = screen.brightness
        screen.brightness = 1
        // Ask again once the screen has switched into HDR, in case the first request was dropped.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard self?.saved != nil, screen.brightness < 0.99 else { return }
            screen.brightness = 1
        }
    }

    private func undo() {
        guard let screen, let value = saved else { return }
        saved = nil
        // Leave it if the user changed the brightness themselves meanwhile.
        guard screen.brightness > 0.99 else { return }
        screen.brightness = value
        // iPadOS can ignore the change while the HDR picture is still on screen, so ask again.
        for delay in [0.5, 1.2, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard self?.saved == nil, screen.brightness > 0.99 else { return }
                screen.brightness = value
            }
        }
    }
}
