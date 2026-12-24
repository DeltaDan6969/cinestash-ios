import SwiftUI
import LocalAuthentication

/// Optional Face ID / passcode lock. Covers everything, including a playing video,
/// with its own window whenever the app comes back from the background.
@MainActor
final class AppLock: ObservableObject {
    @Published private(set) var isLocked = false
    private var window: UIWindow?
    private var authenticating = false

    var isEnabled: Bool { Store.isProCached && UserDefaults.standard.bool(forKey: SettingsKeys.appLock) }

    static var biometryName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return String(localized: "Passcode")
        }
    }

    /// Call when the app goes to the background (or on launch).
    func lockIfEnabled() {
        guard isEnabled, !isLocked else { return }
        isLocked = true
        showWindow()
    }

    func unlock() {
        guard isLocked, !authenticating else { return }
        authenticating = true
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Unlock Cinestash")) { success, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.authenticating = false
                    if success {
                        self.isLocked = false
                        self.window?.isHidden = true
                        self.window = nil
                    }
                }
            }
        }
    }

    /// Checks the user can authenticate before turning the lock on.
    func verifyBeforeEnabling() async -> Bool {
        let context = LAContext()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Turn on the app lock"))) ?? false
    }

    private func showWindow() {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        let host = UIHostingController(rootView: LockScreen(lock: self))
        host.view.backgroundColor = .black
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
    }
}

private struct LockScreen: View {
    @ObservedObject var lock: AppLock

    var body: some View {
        VStack(spacing: 20) {
            Image("Logo")
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            Text("Cinestash is locked").font(.title3.bold())
            Button {
                lock.unlock()
            } label: {
                Label("Unlock with \(AppLock.biometryName)", systemImage: "lock.open.fill").frame(minWidth: 220)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.orange)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
        .preferredColorScheme(.dark)
        .onAppear { lock.unlock() }
    }
}
