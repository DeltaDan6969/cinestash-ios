import SwiftUI

/// How subtitles look: font, colour, outline or box, and how high they sit.
/// Cinestash Player draws them exactly like this; the VLC fallback gets as close as it can.
struct SubtitleStyle: Codable, Equatable {
    enum Typeface: String, Codable, CaseIterable, Identifiable {
        case standard, rounded, serif, monospaced
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: "Standard"
            case .rounded: "Rounded"
            case .serif: "Serif"
            case .monospaced: "Typewriter"
            }
        }
        var design: Font.Design {
            switch self {
            case .standard: .default
            case .rounded: .rounded
            case .serif: .serif
            case .monospaced: .monospaced
            }
        }
    }

    enum Colour: String, Codable, CaseIterable, Identifiable {
        case white, yellow, cyan, green, pink
        var id: String { rawValue }
        var title: String { rawValue.capitalized }
        var color: Color {
            switch self {
            case .white: .white
            case .yellow: Color(red: 1, green: 0.9, blue: 0.2)
            case .cyan: Color(red: 0.4, green: 0.9, blue: 1)
            case .green: Color(red: 0.5, green: 1, blue: 0.5)
            case .pink: Color(red: 1, green: 0.6, blue: 0.85)
            }
        }
        /// For VLC's freetype renderer (0xRRGGBB as a number).
        var rgb: Int {
            switch self {
            case .white: 0xFFFFFF
            case .yellow: 0xFFE633
            case .cyan: 0x66E6FF
            case .green: 0x80FF80
            case .pink: 0xFF99D9
            }
        }
    }

    enum Backdrop: String, Codable, CaseIterable, Identifiable {
        case shadow, outline, box, none
        var id: String { rawValue }
        var title: String {
            switch self {
            case .shadow: "Drop Shadow"
            case .outline: "Outline"
            case .box: "Dark Box"
            case .none: "None"
            }
        }
    }

    var typeface: Typeface = .standard
    var colour: Colour = .white
    var backdrop: Backdrop = .shadow
    var bold = true
    /// How far above the bottom, as a share of the screen height (0 = the usual spot).
    var lift: Double = 0

    private static let key = "subtitleStyle"

    static var saved: SubtitleStyle {
        get {
            UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(SubtitleStyle.self, from: $0) } ?? SubtitleStyle()
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) }
        }
    }

    /// Options for the VLC fallback player.
    var vlcOptions: [String] {
        var options = [":freetype-color=\(colour.rgb)"]
        if bold { options.append(":freetype-bold") }
        switch backdrop {
        case .box:
            options += [":freetype-background-opacity=170", ":freetype-background-color=0", ":freetype-outline-thickness=0"]
        case .outline:
            options.append(":freetype-outline-thickness=6")
        case .shadow:
            options += [":freetype-shadow-opacity=200", ":freetype-outline-thickness=2"]
        case .none:
            options += [":freetype-outline-thickness=0", ":freetype-shadow-opacity=0"]
        }
        return options
    }
}

/// One subtitle line drawn in the chosen style.
struct StyledSubtitle: View {
    let text: String
    let style: SubtitleStyle
    let size: CGFloat

    var body: some View {
        let label = Text(text)
            .font(.system(size: size, weight: style.bold ? .semibold : .regular, design: style.typeface.design))
            .foregroundStyle(style.colour.color)
            .multilineTextAlignment(.center)
        switch style.backdrop {
        case .shadow:
            label
                .shadow(color: .black, radius: 2)
                .shadow(color: .black.opacity(0.8), radius: 6)
        case .outline:
            // Four tight shadows read as an outline.
            label
                .shadow(color: .black, radius: 0, x: 1.5, y: 1.5)
                .shadow(color: .black, radius: 0, x: -1.5, y: -1.5)
                .shadow(color: .black, radius: 0, x: 1.5, y: -1.5)
                .shadow(color: .black, radius: 0, x: -1.5, y: 1.5)
        case .box:
            label
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        case .none:
            label
        }
    }
}

/// Settings → Subtitle Style, and the player's Subtitles → Style… sheet.
struct SubtitleStyleView: View {
    @AppStorage(SettingsKeys.styledSubtitles) private var styledSubtitles = true
    @Binding var style: SubtitleStyle
    var onChange: ((SubtitleStyle) -> Void)?

    var body: some View {
        Form {
            Section {
                ZStack(alignment: .bottom) {
                    LinearGradient(colors: [Color(red: 0.25, green: 0.35, blue: 0.5), Color(red: 0.75, green: 0.65, blue: 0.5)],
                                   startPoint: .top, endPoint: .bottom)
                    StyledSubtitle(text: "Where are you going?\nI'll be right back.", style: style, size: 18)
                        .padding(.bottom, 12 + 120 * style.lift)
                }
                .frame(height: 170)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .listRowInsets(EdgeInsets())
            }
            Section {
                Picker("Font", selection: $style.typeface) {
                    ForEach(SubtitleStyle.Typeface.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Bold", isOn: $style.bold)
                Picker("Colour", selection: $style.colour) {
                    ForEach(SubtitleStyle.Colour.allCases) { Text($0.title).tag($0) }
                }
                Picker("Background", selection: $style.backdrop) {
                    ForEach(SubtitleStyle.Backdrop.allCases) { Text($0.title).tag($0) }
                }
                VStack(alignment: .leading) {
                    Text("Position")
                    Slider(value: $style.lift, in: 0...0.3) {
                        Text("Position")
                    } minimumValueLabel: {
                        Image(systemName: "arrow.down.to.line")
                    } maximumValueLabel: {
                        Image(systemName: "arrow.up")
                    }
                }
            } footer: {
                Text("Size is in the player's Subtitles menu. The VLC fallback player uses colour, bold and background only.")
            }
            Section {
                Toggle("Use the File's Own Styling", isOn: $styledSubtitles)
            } footer: {
                Text("Some subtitles, often in anime, come with their own fonts, colours and positions. Turn this off to show them in your style instead.")
            }
            Section {
                Button("Reset to Default") { style = SubtitleStyle() }
            }
        }
        .navigationTitle("Subtitle Style")
        .onChange(of: style) { _, value in
            SubtitleStyle.saved = value
            onChange?(value)
        }
    }
}

/// Settings entry: keeps its own copy of the saved style.
struct SubtitleStyleSettings: View {
    @State private var style = SubtitleStyle.saved
    var body: some View { SubtitleStyleView(style: $style) }
}
