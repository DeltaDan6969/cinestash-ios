import SwiftUI

/// Clean format badges shown when a movie starts: Dolby Vision, HDR10, HDR10+, HLG, Atmos…
/// Drawn as text (no licensed logos), in the style of the badges on streaming apps.
struct FormatBadgeRow: View {
    let features: [String]

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(Self.clean(features).enumerated()), id: \.offset) { _, feature in
                FormatBadge(feature: feature)
            }
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.clean(features).joined(separator: ", "))
    }

    /// "Dolby Vision (converted from profile 7)" → "Dolby Vision"; drops duplicates and "SDR".
    static func clean(_ features: [String]) -> [String] {
        var seen = Set<String>()
        return features.compactMap { raw in
            let name = raw.components(separatedBy: " (")[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "SDR", seen.insert(name).inserted else { return nil }
            return name
        }
    }
}

struct FormatBadge: View {
    let feature: String

    private enum Kind { case dolbyVision, hdr10Plus, hdr10, hlg, atmos, audio }

    private var kind: Kind {
        switch feature {
        case let f where f.hasPrefix("Dolby Vision"): return .dolbyVision
        case let f where f.hasPrefix("HDR10+"): return .hdr10Plus
        case let f where f.hasPrefix("HDR"): return .hdr10
        case "HLG": return .hlg
        case let f where f.hasPrefix("Dolby Atmos"): return .atmos
        default: return .audio
        }
    }

    /// The cool blue-violet sweep used for Dolby badges.
    private static let dolbyGradient = LinearGradient(
        colors: [Color(red: 0.42, green: 0.36, blue: 1.0), Color(red: 0.75, green: 0.3, blue: 0.95),
                 Color(red: 1.0, green: 0.35, blue: 0.55)],
        startPoint: .leading, endPoint: .trailing)
    private static let hdrGradient = LinearGradient(
        colors: [.white, Color(red: 1.0, green: 0.85, blue: 0.45)], startPoint: .top, endPoint: .bottom)

    var body: some View {
        switch kind {
        case .dolbyVision: dolby("VISION")
        case .atmos: dolby("ATMOS")
        case .hdr10Plus: hdr("HDR10", plus: true)
        case .hdr10: hdr("HDR10", plus: false)
        case .hlg: hdr("HLG", plus: false)
        case .audio:
            Text(feature.uppercased())
                .font(.system(size: 12, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10).frame(height: 32)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.45), lineWidth: 1))
        }
    }

    private func dolby(_ word: String) -> some View {
        VStack(alignment: .leading, spacing: -1) {
            Text("DOLBY")
                .font(.system(size: 8.5, weight: .semibold))
                .tracking(3.2)
                .foregroundStyle(.white.opacity(0.85))
            Text(word)
                .font(.system(size: 15, weight: .heavy))
                .tracking(2)
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Self.dolbyGradient, lineWidth: 1.5))
    }

    private func hdr(_ text: String, plus: Bool) -> some View {
        HStack(alignment: .top, spacing: 1) {
            Text(text)
                .font(.system(size: 16, weight: .black))
                .italic()
                .tracking(0.5)
                .foregroundStyle(Self.hdrGradient)
            if plus {
                Text("+")
                    .font(.system(size: 13, weight: .black))
                    .foregroundStyle(Color(red: 1.0, green: 0.85, blue: 0.45))
                    .offset(y: -2)
            }
        }
        .padding(.horizontal, 11).frame(height: 32)
        .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.white.opacity(0.7), lineWidth: 1.2))
    }
}
