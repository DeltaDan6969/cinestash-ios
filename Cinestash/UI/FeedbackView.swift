import SwiftUI
import UIKit

/// Settings → Send Feedback: a note plus the details that help fix a problem (app and device
/// version, the last playback log, crash reports), shared however you like (Mail, Messages…).
/// Nothing is sent anywhere until you choose where in the share sheet.
struct FeedbackView: View {
    @State private var message = ""
    @State private var includePlayback = true
    @State private var includeCrashes = true
    @State private var shareFiles: [URL] = []
    @State private var sharing = false
    private let crashCount = Diagnostics.reports().count
    private let hasPlaybackLog = Diagnostics.lastPlaybackLog() != nil

    var body: some View {
        Form {
            Section {
                TextField("What happened? What did you expect?", text: $message, axis: .vertical)
                    .lineLimit(5...14)
            } header: {
                Text("Your Message")
            }
            Section {
                LabeledContent("App", value: Self.appVersion)
                LabeledContent("Device", value: Self.deviceSummary)
                Toggle("Last Playback Log", isOn: $includePlayback).disabled(!hasPlaybackLog)
                Toggle("Crash Reports (\(crashCount))", isOn: $includeCrashes).disabled(crashCount == 0)
            } header: {
                Text("Attached")
            } footer: {
                Text("The playback log lists the file's name and formats and how it was played. No passwords, keys or account details are included.")
            }
            Section {
                Button {
                    shareFiles = makeFiles()
                    sharing = !shareFiles.isEmpty
                } label: {
                    Label("Send Feedback…", systemImage: "paperplane.fill")
                }
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !includePlayback)
            }
        }
        .navigationTitle("Send Feedback")
        .sheet(isPresented: $sharing) { ActivityView(items: shareFiles) }
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    static var deviceSummary: String {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return "\(model) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    private func makeFiles() -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Feedback", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var text = """
        Cinestash feedback
        App: \(Self.appVersion)
        Device: \(Self.deviceSummary)
        Date: \(Date().formatted(date: .abbreviated, time: .shortened))

        \(message.trimmingCharacters(in: .whitespacesAndNewlines))
        """
        if includePlayback, let log = Diagnostics.lastPlaybackLog() {
            text += "\n\n===== Last playback =====\n" + log
        }
        let note = folder.appendingPathComponent("Cinestash feedback.txt")
        try? text.write(to: note, atomically: true, encoding: .utf8)
        var files = [note]
        if includeCrashes {
            for report in Diagnostics.reports().prefix(5) {
                let copy = folder.appendingPathComponent(report.lastPathComponent)
                try? FileManager.default.copyItem(at: report, to: copy)
                files.append(copy)
            }
        }
        return files
    }
}

/// The system share sheet.
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
