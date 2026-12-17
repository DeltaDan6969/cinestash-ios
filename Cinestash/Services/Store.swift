import SwiftUI
import StoreKit

/// Cinestash Pro: a monthly auto-renewing subscription with a free trial (StoreKit 2).
@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    /// Product ID set up in App Store Connect (override with CINESTASH_PRO_PRODUCT_ID).
    static var productID: String {
        let configured = Bundle.main.object(forInfoDictionaryKey: "CinestashProProductID") as? String ?? ""
        let trimmed = configured.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.hasPrefix("$(") ? "cinestash.pro.monthly" : trimmed
    }

    /// Readable from anywhere (services, background work). Mirrors `isPro`.
    nonisolated static var isProCached: Bool { UserDefaults.standard.bool(forKey: "isPro") }

    @Published private(set) var isPro = Store.isProCached {
        didSet { UserDefaults.standard.set(isPro, forKey: "isPro") }
    }
    @Published private(set) var product: Product?
    @Published private(set) var isEligibleForTrial = true
    @Published private(set) var isPurchasing = false
    @Published var message: String?
    /// True for TestFlight and Xcode builds (never for App Store downloads).
    @Published private(set) var isTestBuild = false
    /// Tester-only switch that unlocks Pro without buying (ignored in App Store builds).
    @Published var testerUnlock = UserDefaults.standard.bool(forKey: "testerUnlockPro") {
        didSet {
            UserDefaults.standard.set(testerUnlock, forKey: "testerUnlockPro")
            Task { await refresh() }
        }
    }

    private var updates: Task<Void, Never>?

    private init() {
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                if case .verified(let transaction) = result { await transaction.finish() }
                await self?.refresh()
            }
        }
        Task {
            await detectTestBuild()
            await load()
        }
    }

    private func detectTestBuild() async {
        #if DEBUG
        isTestBuild = true
        #else
        if case .verified(let transaction) = try? await AppTransaction.shared {
            isTestBuild = transaction.environment == .sandbox || transaction.environment == .xcode
        }
        #endif
    }

    func load() async {
        do {
            product = try await Product.products(for: [Self.productID]).first
            if let subscription = product?.subscription {
                isEligibleForTrial = await subscription.isEligibleForIntroOffer
            }
        } catch {
            message = "Couldn't reach the App Store."
        }
        await refresh()
    }

    /// Re-checks what the user owns.
    func refresh() async {
        var active = false
        for await result in Transaction.currentEntitlements {
            if case .verified(let transaction) = result, transaction.productID == Self.productID,
               transaction.revocationDate == nil {
                active = true
            }
        }
        if isTestBuild && testerUnlock { active = true }
        if isPro != active { isPro = active }
    }

    func purchase() async {
        guard let product else {
            message = "Cinestash Pro isn't available right now. Try again later."
            await load()
            return
        }
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            switch try await product.purchase() {
            case .success(let result):
                if case .verified(let transaction) = result {
                    await transaction.finish()
                    await refresh()
                } else {
                    message = "The purchase couldn't be verified."
                }
            case .pending:
                message = "Your purchase is waiting for approval."
            case .userCancelled:
                break
            @unknown default:
                break
            }
        } catch {
            message = "Purchase failed: \(error.localizedDescription)"
        }
    }

    func restore() async {
        do {
            try await AppStore.sync()
            await refresh()
            message = isPro ? "Cinestash Pro restored." : "No active subscription found for this Apple ID."
        } catch {
            message = "Restore failed: \(error.localizedDescription)"
        }
    }

    // MARK: Paywall

    /// Shows the Pro screen on top of whatever is on screen (works from menus and sheets).
    func presentPaywall(reason: String? = nil) {
        guard let top = PlaybackCoordinator.topViewController() else { return }
        let host = UIHostingController(rootView: PaywallView(reason: reason).environmentObject(self))
        host.view.backgroundColor = .black
        top.present(host, animated: true)
    }

    /// Runs `action` for Pro users, otherwise shows the paywall.
    func requirePro(_ reason: String, _ action: () -> Void) {
        if isPro { action() } else { presentPaywall(reason: reason) }
    }

    var priceText: String {
        guard let product else { return "£0.99/month" }
        return "\(product.displayPrice)/month"
    }

    var trialText: String? {
        guard isEligibleForTrial, let offer = product?.subscription?.introductoryOffer,
              offer.paymentMode == .freeTrial else {
            return product == nil ? "7-day free trial" : nil
        }
        let period = offer.period
        let days = period.unit == .week ? period.value * 7 : period.unit == .day ? period.value : nil
        if let days { return "\(days)-day free trial" }
        return "Free trial"
    }
}

struct PaywallView: View {
    var reason: String?
    @EnvironmentObject private var store: Store

    private let features: [(String, String, String)] = [
        ("arrow.down.circle.fill", "Downloads", "Save movies and episodes to watch offline."),
        ("icloud.fill", "iCloud Sync", "Pick up where you left off on iPhone and iPad."),
        ("captions.bubble.fill", "Subtitles Online", "Find subtitles in any language in seconds."),
        ("checkmark.seal.fill", "Trakt", "Track everything you watch automatically."),
        ("faceid", "App Lock", "Keep your library private with Face ID."),
        ("heart.fill", "Support an indie app", "Help keep Cinestash ad-free and improving."),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack {
                    Spacer()
                    Button { close() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Close")
                }
                Image("Logo")
                    .resizable()
                    .frame(width: 96, height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .shadow(color: .orange.opacity(0.5), radius: 24)
                VStack(spacing: 6) {
                    Text("Cinestash Pro").font(.largeTitle.bold())
                    if let reason {
                        Text("\(reason) is part of Pro.").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(features, id: \.1) { feature in
                        let (symbol, title, detail) = feature
                        HStack(alignment: .top, spacing: 14) {
                            Image(systemName: symbol)
                                .font(.title3)
                                .foregroundStyle(LinearGradient(colors: [.orange, .pink], startPoint: .top, endPoint: .bottom))
                                .frame(width: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).font(.headline)
                                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))

                if store.isPro {
                    Label("You're Pro. Thank you!", systemImage: "checkmark.seal.fill")
                        .font(.headline).foregroundStyle(.orange)
                } else {
                    VStack(spacing: 10) {
                        Button {
                            Task {
                                await store.purchase()
                                if store.isPro { close() }
                            }
                        } label: {
                            VStack(spacing: 2) {
                                Text(store.trialText != nil ? "Start Free Trial" : "Subscribe").font(.headline)
                                Text(store.trialText.map { "\($0), then \(store.priceText)" } ?? store.priceText)
                                    .font(.caption)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.large)
                        .disabled(store.isPurchasing)
                        .overlay { if store.isPurchasing { ProgressView() } }

                        Text("Cancel anytime in Settings › Apple ID › Subscriptions. The subscription renews automatically each month unless cancelled at least 24 hours before the end of the current period.")
                            .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                if let message = store.message {
                    Text(message).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                }
                HStack(spacing: 18) {
                    Button("Restore Purchases") { Task { await store.restore() } }
                    Link("Terms", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                    if let privacy = AppConfig.privacyPolicyURL { Link("Privacy", destination: privacy) }
                }
                .font(.footnote)
            }
            .padding(24)
        }
        .background(
            RadialGradient(colors: [Color(red: 0.2, green: 0.09, blue: 0.31), .black], center: .top, startRadius: 0, endRadius: 600)
                .ignoresSafeArea()
        )
        .preferredColorScheme(.dark)
        .task { if store.product == nil { await store.load() } }
    }

    private func close() {
        store.message = nil
        // Works whether shown as a SwiftUI sheet or presented from UIKit.
        PlaybackCoordinator.topViewController()?.dismiss(animated: true)
    }
}

/// Small "PRO" tag for locked settings.
struct ProBadge: View {
    var body: some View {
        Text("PRO")
            .font(.caption2.weight(.heavy))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(LinearGradient(colors: [.orange, .pink], startPoint: .leading, endPoint: .trailing), in: Capsule())
            .foregroundStyle(.black)
    }
}
