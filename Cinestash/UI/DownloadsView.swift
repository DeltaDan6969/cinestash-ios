import SwiftUI
import SwiftData

struct DownloadsView: View {
    @EnvironmentObject private var downloads: DownloadManager
    @EnvironmentObject private var playback: PlaybackCoordinator
    @Query(sort: \DownloadRecord.createdAt, order: .reverse) private var records: [DownloadRecord]
    @State private var confirmDeleteAll = false
    @AppStorage(SettingsKeys.autoDeleteWatched) private var autoDeleteWatched = false
    @AppStorage(SettingsKeys.downloadLimitGB) private var limitGB = 0

    private var active: [DownloadRecord] {
        records.filter { $0.state == .downloading || $0.state == .queued || $0.state == .paused }
    }
    private var done: [DownloadRecord] { records.filter { $0.state == .done } }
    private var failed: [DownloadRecord] { records.filter { $0.state == .failed } }

    var body: some View {
        List {
            Section {
                let used = ByteCountFormatter.string(fromByteCount: downloads.usedBytes, countStyle: .file)
                let free = ByteCountFormatter.string(fromByteCount: downloads.freeBytes, countStyle: .file)
                LabeledContent("Used by downloads", value: used)
                LabeledContent("Free on this device", value: free)
                Picker("Storage Limit", selection: $limitGB) {
                    Text("No Limit").tag(0)
                    ForEach([10, 25, 50, 100, 200], id: \.self) { Text("\($0) GB").tag($0) }
                }
                Toggle("Delete After Watching", isOn: $autoDeleteWatched)
                    .onChange(of: autoDeleteWatched) { _, on in if on { downloads.removeAllWatched() } }
            } footer: {
                Text("Downloaded videos play without internet. You'll also find them in the Files app: On My iPhone › Cinestash › Downloads. "
                     + backgroundNote
                     + "With Delete After Watching on, a download is removed once you finish it.")
            }
            if !active.isEmpty {
                Section("Downloading") {
                    ForEach(active) { record in
                        HStack(spacing: 12) {
                            thumb(record)
                            VStack(alignment: .leading, spacing: 6) {
                                title(record)
                                if record.state == .queued {
                                    Text("Waiting…").font(.caption).foregroundStyle(.secondary)
                                } else if record.state == .paused {
                                    ProgressView(value: record.expectedBytes > 0 ? Double(record.bytes) / Double(record.expectedBytes) : 0)
                                        .tint(.secondary)
                                    Text("Paused · \(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: record.expectedBytes, countStyle: .file))")
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                } else {
                                    ProgressView(value: downloads.progress[record.key] ?? 0).tint(.orange)
                                    Text(downloads.transfers[record.key].map {
                                        "\(Int(($0.fraction * 100).rounded(.down)))% · \($0.summary)"
                                    } ?? "Starting…")
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                    .lineLimit(1).minimumScaleFactor(0.7)   // one line, so the row doesn't change height
                                }
                            }
                            Button {
                                if record.state == .paused { downloads.resume(record.key) } else { downloads.pause(record.key) }
                            } label: {
                                Image(systemName: record.state == .paused ? "play.circle.fill" : "pause.circle.fill")
                                    .font(.title3).foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(record.state == .paused ? "Resume download" : "Pause download")
                            Button { downloads.cancel(record.key) } label: {
                                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel download")
                        }
                    }
                }
            }
            if !failed.isEmpty {
                Section("Failed") {
                    ForEach(failed) { record in
                        HStack(spacing: 12) {
                            thumb(record)
                            VStack(alignment: .leading, spacing: 4) {
                                title(record)
                                Text(record.errorMessage ?? String(localized: "Download failed.")).font(.caption).foregroundStyle(.orange).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Button { retry(record) } label: {
                                Image(systemName: "arrow.clockwise.circle.fill").font(.title2).foregroundStyle(.orange)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Retry download")
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { downloads.delete(record.key) }
                            Button("Retry") { retry(record) }.tint(.orange)
                        }
                    }
                }
            }
            if !done.isEmpty {
                Section("On This Device") {
                    ForEach(done) { record in
                        Button {
                            playback.play(PlayableItem(sourceID: record.sourceID,
                                                       file: RemoteItem(id: record.fileID, name: record.fileName, isFolder: false,
                                                                        size: record.bytes, modified: nil),
                                                       title: record.title, subtitle: record.subtitle, artworkPath: record.artworkPath))
                        } label: {
                            HStack(spacing: 12) {
                                thumb(record)
                                VStack(alignment: .leading, spacing: 4) {
                                    title(record)
                                    Text(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(.orange)
                            }
                        }
                        .buttonStyle(.plain)
                        .swipeActions { Button("Delete", role: .destructive) { downloads.delete(record.key) } }
                    }
                }
            }
        }
        .overlay {
            if records.isEmpty {
                EmptyStateView(symbol: "arrow.down.circle", title: String(localized: "No downloads"),
                               message: String(localized: "Use the Download button on a movie, or long-press an episode, to save it for offline viewing."))
            }
        }
        .navigationTitle("Downloads")
        .onAppear { downloads.forgetMissingFiles() }
        .toolbar {
            if !records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if active.contains(where: { $0.state != .paused }) {
                            Button("Pause All", systemImage: "pause.circle") { downloads.pauseAll() }
                        }
                        if active.contains(where: { $0.state == .paused }) {
                            Button("Resume All", systemImage: "play.circle") { downloads.resumeAll() }
                        }
                        Button("Delete All", systemImage: "trash", role: .destructive) { confirmDeleteAll = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("More")
                }
            }
        }
        .confirmationDialog("Delete all downloads?", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
            Button("Delete All", role: .destructive) { downloads.deleteAll() }
        }
    }

    private var backgroundNote: String {
        if #available(iOS 26.0, *) {
            return String(localized: "Downloads carry on while you use other apps, unless you swipe Cinestash closed. ")
        }
        return String(localized: "Downloads continue briefly in the background and resume when you open Cinestash again. ")
    }

    private func retry(_ record: DownloadRecord) {
        let key = record.key
        let context = record.modelContext
        if let item = try? context?.fetch(FetchDescriptor<LibraryItem>(predicate: #Predicate<LibraryItem> { $0.key == key })).first {
            downloads.download([item])
        } else {
            downloads.resume(key)
        }
    }

    private func thumb(_ record: DownloadRecord) -> some View {
        Artwork(path: record.artworkPath, size: "w185")
            .frame(width: 44, height: 66)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func title(_ record: DownloadRecord) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(record.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            if let subtitle = record.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
    }
}

/// Download / remove menu entries for library items.
struct DownloadMenu: View {
    let items: [LibraryItem]
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        let _ = downloads.revision
        let states = items.map { downloads.state(of: $0.key) }
        if items.count == 1, let state = states.first! {
            switch state {
            case .done:
                Button("Remove Download", systemImage: "trash") { downloads.delete(items[0].key) }
            case .downloading, .queued:
                Button("Pause Download", systemImage: "pause.circle") { downloads.pause(items[0].key) }
                Button("Cancel Download", systemImage: "xmark.circle") { downloads.cancel(items[0].key) }
            case .paused:
                Button("Resume Download", systemImage: "play.circle") { downloads.resume(items[0].key) }
                Button("Cancel Download", systemImage: "xmark.circle") { downloads.cancel(items[0].key) }
            case .failed:
                Button("Retry Download", systemImage: "arrow.clockwise") {
                    Store.shared.requirePro(String(localized: "Downloads")) { downloads.download(items) }
                }
            }
        } else {
            Button(items.count == 1 ? "Download" : "Download \(items.count) Episodes", systemImage: "arrow.down.circle") {
                Store.shared.requirePro(String(localized: "Downloads")) { downloads.download(items) }
            }
        }
    }
}

/// Small badge showing a download's state.
struct DownloadBadge: View {
    let key: String
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        let _ = downloads.revision
        switch downloads.state(of: key) {
        case .done:
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.orange)
        case .downloading:
            DownloadRing(fraction: downloads.progress[key] ?? 0).frame(width: 16, height: 16)
        case .queued:
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
        case .paused:
            Image(systemName: "pause.circle").foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}

/// A determinate progress ring (SwiftUI's circular ProgressView only spins on iOS).
struct DownloadRing: View {
    let fraction: Double
    var lineWidth: CGFloat = 2.5

    var body: some View {
        ZStack {
            Circle().stroke(Color.orange.opacity(0.25), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.02, fraction))
                .stroke(Color.orange, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.linear(duration: 0.4), value: fraction)
        }
        .accessibilityElement()
        .accessibilityLabel("Downloading")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

/// The download control on a movie's page: a button, live progress, or "Downloaded".
struct DownloadStatusRow: View {
    let item: LibraryItem
    @EnvironmentObject private var downloads: DownloadManager

    var body: some View {
        let _ = downloads.revision
        let key = item.key
        switch downloads.state(of: key) {
        case .downloading:
            let transfer = downloads.transfers[key]
            let fraction = downloads.progress[key] ?? 0
            HStack(spacing: 12) {
                ZStack {
                    DownloadRing(fraction: fraction, lineWidth: 3.5)
                    Text("\(Int((fraction * 100).rounded(.down)))%")
                        .font(.system(size: 11, weight: .bold)).monospacedDigit()
                }
                .frame(width: 42, height: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downloading").font(.subheadline.weight(.semibold))
                    Text(transfer?.summary ?? "Starting…")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    if let transfer {
                        Text("\(ByteCountFormatter.string(fromByteCount: transfer.written, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: transfer.expected, countStyle: .file))")
                            .font(.caption2).foregroundStyle(.tertiary).monospacedDigit()
                    }
                }
                Spacer()
                Button { downloads.pause(key) } label: {
                    Image(systemName: "pause.circle.fill").font(.title2).foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pause download")
                Button { downloads.cancel(key) } label: {
                    Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel download")
            }
            .padding(12)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        case .paused:
            HStack(spacing: 8) {
                Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
                Text("Download paused").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Resume") { downloads.resume(key) }.font(.subheadline.weight(.semibold))
                Button("Cancel", role: .destructive) { downloads.cancel(key) }.font(.subheadline)
            }
        case .queued:
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                Text("Waiting to download…").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { downloads.cancel(key) }.font(.subheadline)
            }
        case .done:
            Menu { DownloadMenu(items: [item]) } label: {
                Label("Downloaded", systemImage: "arrow.down.circle.fill").font(.subheadline.weight(.semibold))
            }
        case .failed:
            VStack(alignment: .leading, spacing: 6) {
                Label("Download stopped", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                if let message = downloads.errorMessage(of: key) {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 16) {
                    Button("Retry") { Store.shared.requirePro(String(localized: "Downloads")) { downloads.download([item]) } }
                        .font(.subheadline.weight(.semibold))
                    Button("Remove", role: .destructive) { downloads.delete(key) }.font(.subheadline)
                }
            }
        default:
            Menu { DownloadMenu(items: [item]) } label: {
                Label("Download", systemImage: "arrow.down.circle").font(.subheadline.weight(.semibold))
            }
        }
    }
}
