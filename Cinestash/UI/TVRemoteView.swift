import SwiftUI

/// Controls Cinestash on a linked LG TV: arrows, OK, back, play/pause, skip, and typing.
struct TVRemoteView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tvs = LinkedTVs.shared
    @State private var selectedID: String?
    @State private var text = ""
    @State private var problem: String?
    @State private var lastSentText = ""
    @State private var typingTask: Task<Void, Never>?
    @FocusState private var typing: Bool

    private var tv: LinkedTV? { tvs.all.first { $0.id == selectedID } ?? tvs.all.first }

    var body: some View {
        NavigationStack {
            Group {
                if tvs.all.isEmpty {
                    ContentUnavailableView {
                        Label("No TV linked", systemImage: "tv")
                    } description: {
                        Text("On the TV, open Cinestash, then Settings, Linked iPhones, Link an iPhone, and scan the code with the iPhone Camera.")
                    }
                } else {
                    remote
                }
            }
            .navigationTitle("TV Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if tvs.all.count > 1 {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            ForEach(tvs.all) { item in
                                Button(item.name + " · " + (item.host.split(separator: ":").first.map(String.init) ?? item.host)) { selectedID = item.id }
                            }
                        } label: { Image(systemName: "tv") }
                    }
                }
            }
        }
    }

    private var remote: some View {
        ScrollView {
            VStack(spacing: 28) {
                HStack {
                    TextField("Type on the TV (search, names…)", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit { sendText(text, then: "ok") }
                    if !text.isEmpty {
                        Button { text = ""; sendText("") } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: text) { _, new in
                    // Sends a moment after typing stops, so each letter doesn't make a round trip.
                    typingTask?.cancel()
                    typingTask = Task {
                        try? await Task.sleep(for: .milliseconds(350))
                        if !Task.isCancelled { sendText(new) }
                    }
                }

                dPad

                HStack(spacing: 22) {
                    roundButton("chevron.backward", label: "Back") { press("back") }
                    roundButton("house", label: "Home") { press("home") }
                    roundButton("playpause.fill", label: "Play or pause") { press("playpause") }
                }
                HStack(spacing: 22) {
                    roundButton("gobackward.10", label: "Back 10 seconds") { press("rw") }
                    roundButton("captions.bubble", label: "Subtitles") { press("red") }
                    roundButton("speaker.wave.2", label: "Sound") { press("green") }
                    roundButton("goforward.30", label: "Forward 30 seconds") { press("ff") }
                }

                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.leading)
                }
                Text("Cinestash needs to be open on the TV. What you watch on the TV's main profile is shared with this iPhone each time you open the app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private var dPad: some View {
        ZStack {
            Circle().fill(.quaternary).frame(width: 260, height: 260)
            VStack(spacing: 0) {
                arrow("chevron.up", "up")
                HStack(spacing: 0) {
                    arrow("chevron.left", "left")
                    Button { press("ok") } label: {
                        Text("OK").font(.title2.weight(.semibold))
                            .frame(width: 100, height: 100)
                            .background(Circle().fill(.thinMaterial))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("OK")
                    arrow("chevron.right", "right")
                }
                arrow("chevron.down", "down")
            }
        }
        .padding(.vertical, 8)
    }

    private func arrow(_ symbol: String, _ key: String) -> some View {
        Button { press(key) } label: {
            Image(systemName: symbol).font(.title2.weight(.semibold)).frame(width: 80, height: 80).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(key.capitalized)
    }

    private func roundButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title3).frame(width: 64, height: 64).background(Circle().fill(.quaternary))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func press(_ key: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        send(["type": "key", "key": key])
    }

    private func sendText(_ value: String, then key: String? = nil) {
        guard value != lastSentText || key != nil else { return }
        lastSentText = value
        send(["type": "text", "text": value])
        if let key { send(["type": "key", "key": key]) }
    }

    private func send(_ message: [String: Any]) {
        guard let tv else { return }
        // Values are copied as JSON-safe pieces so the task doesn't capture a non-Sendable dictionary.
        let data = try? JSONSerialization.data(withJSONObject: message)
        Task {
            guard let data, let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            do {
                _ = try await tv.send(body)
                problem = nil
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
