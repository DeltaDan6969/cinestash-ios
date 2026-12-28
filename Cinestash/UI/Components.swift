import SwiftUI

struct Artwork: View {
    let path: String?
    var size = "w342"
    var placeholderSymbol = "film"

    @State private var image: UIImage?
    @State private var loading = true

    private var url: URL? { TMDBClient.imageURL(path, size: size) }

    var body: some View {
        ZStack {
            if let image {
                // Fill whatever frame the caller gives without letting the picture's own
                // size widen the layout (that pushed whole pages off the left edge).
                Color.clear
                    .overlay { Image(uiImage: image).resizable().scaledToFill() }
                    .clipped()
                    .transition(.opacity)
            } else if loading && url != nil {
                ShimmerPlaceholder()
            } else {
                ShimmerPlaceholder(symbol: placeholderSymbol)
            }
        }
        .accessibilityHidden(true)   // decorative: the card's text says what it is
        .task(id: url) {
            guard let url else { image = nil; loading = false; return }
            if let hit = ImageCache.shared.cached(url) { image = hit; loading = false; return }
            image = nil
            loading = true
            let loaded = await ImageCache.shared.image(for: url)
            withAnimation(.easeOut(duration: 0.25)) {
                image = loaded
                loading = false
            }
        }
    }
}

struct PosterCard: View {
    let title: String
    let subtitle: String?
    let posterPath: String?
    var progress: Double? = nil
    var watched = false
    /// Unwatched-episode count shown in the corner (TV shows).
    var badge: Int? = nil
    /// Saved on the device: plays without a connection.
    var offline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Artwork(path: posterPath)
                .aspectRatio(2/3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottom) {
                    if let progress, progress > 0, !watched {
                        ProgressView(value: progress).tint(.orange).padding(6)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if offline {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption.weight(.bold))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.black, .orange)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if watched {
                        WatchedTick().padding(6)
                    } else if let badge, badge > 0 {
                        Text("\(badge)")
                            .font(.caption2.bold().monospacedDigit())
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.orange, in: Capsule())
                            .foregroundStyle(.black)
                            .padding(6)
                    }
                }
            Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityStatus)
    }

    /// "2019, watched" / "1999, 40 percent watched" / "3 unwatched"
    private var accessibilityStatus: String {
        var parts: [String] = []
        if let subtitle { parts.append(subtitle) }
        if offline { parts.append("Downloaded") }
        if watched {
            parts.append("Watched")
        } else if let progress, progress > 0 {
            parts.append("\(Int(progress * 100)) percent watched")
        }
        return parts.joined(separator: ", ")
    }
}

struct WatchedTick: View {
    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .symbolRenderingMode(.palette)
            .foregroundStyle(.black, .orange)
            .font(.title3)
            .shadow(radius: 3)
            .accessibilityLabel("Watched")
    }
}

struct EmptyStateView: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(message)
        }
    }
}

extension LibraryItem {
    func playable() -> PlayableItem {
        PlayableItem(sourceID: sourceID, file: remoteItem,
                     title: kind == .episode ? (showTitle ?? title) : title,
                     subtitle: kind == .episode ? displayTitle : year.map(String.init),
                     artworkPath: posterPath)
    }
}

/// Paste-and-check field for the TMDB key. Saving verifies the key with TMDB and,
/// if it works, starts fetching posters straight away.
struct ArtworkKeyEditor: View {
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""
    @State private var draft = ""
    @State private var checking = false
    @State private var result: String?
    @State private var succeeded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SecureField("Paste TMDB API key", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(save)
                Button(checking ? "Checking…" : "Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || checking)
            }
            if let result {
                Label(result, systemImage: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(succeeded ? .green : .orange)
            }
        }
        .onAppear { if draft.isEmpty { draft = tmdbKey } }
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !checking else { return }
        checking = true
        result = nil
        let previous = tmdbKey
        tmdbKey = key
        Task {
            defer { checking = false }
            do {
                guard let client = TMDBClient() else { throw SourceError.badResponse }
                try await client.verify()
                succeeded = true
                result = "Key works. Fetching posters…"
                scanner.refreshMetadata()
            } catch {
                tmdbKey = previous
                succeeded = false
                if case SourceError.http(let code, _) = error, code == 401 {
                    result = "TMDB rejected this key. Copy the “API Key” or the “API Read Access Token” from your TMDB API settings."
                } else {
                    result = "Couldn't reach TMDB: \(error.localizedDescription)"
                }
            }
        }
    }
}

/// Scan progress, a Stop button, and anything about artwork the user should know.
struct LibraryStatusBanner: View {
    let hasItems: Bool
    @EnvironmentObject private var scanner: LibraryScanner
    @AppStorage(SettingsKeys.tmdbKey) private var tmdbKey = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if scanner.isScanning {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(scanner.status).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    Button("Stop") { scanner.cancel() }.font(.footnote.weight(.semibold))
                }
            }
            if hasItems && AppConfig.tmdbKey == nil {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Get posters and descriptions", systemImage: "photo.on.rectangle.angled")
                        .font(.subheadline.weight(.semibold))
                    Text("Artwork comes from The Movie Database. Paste your free API key once and Cinestash fills in your library.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ArtworkKeyEditor()
                    Link("Get a free key at themoviedb.org", destination: URL(string: "https://www.themoviedb.org/settings/api")!)
                        .font(.footnote)
                }
                .padding(14)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if let notice = scanner.notice, !scanner.isScanning {
                ScanNoticeCard(notice: notice) { scanner.dismissNotice() }
            }
        }
        .padding(.horizontal)
        .animation(.snappy, value: scanner.notice)
    }
}

/// The result of a scan as a small card: an icon, a headline, the details, and a close button.
/// Good news fades away by itself after a few seconds.
struct ScanNoticeCard: View {
    let notice: ScanNotice
    var compact = false
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle().fill(tint.opacity(0.18))
                Image(systemName: symbol)
                    .font(.system(size: compact ? 15 : 17, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: compact ? 32 : 38, height: compact ? 32 : 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(notice.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(.quaternary, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
        .padding(compact ? 10 : 12)
        .background {
            if !compact {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.thinMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(tint.opacity(0.25)))
            }
        }
        .accessibilityElement(children: .combine)
        .transition(.move(edge: .top).combined(with: .opacity))
        .task(id: notice.id) {
            guard notice.clearsItself else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { onClose() }
        }
    }

    private var symbol: String {
        switch notice.kind {
        case .added: "sparkles"
        case .upToDate: "checkmark"
        case .info: "info"
        case .problem: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch notice.kind {
        case .added: .orange
        case .upToDate: .green
        case .info: .blue
        case .problem: .yellow
        }
    }
}

/// A small pop-up with an explanation and optional links ("More info").
struct InfoSheet: View {
    struct Item: Identifiable {
        let id = UUID()
        let symbol: String
        let title: String
        let text: String
    }

    let title: String
    let intro: String?
    let items: [Item]
    var links: [(title: String, url: URL)] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let intro {
                    Section { Text(intro).font(.subheadline).foregroundStyle(.secondary) }
                }
                Section {
                    ForEach(items) { item in
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.subheadline.weight(.semibold))
                                Text(item.text).font(.subheadline).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } icon: {
                            Image(systemName: item.symbol).foregroundStyle(.orange)
                        }
                        .padding(.vertical, 2)
                    }
                }
                if !links.isEmpty {
                    Section("More info") {
                        ForEach(links.indices, id: \.self) { index in
                            let link = links[index]
                            Link(destination: link.url) {
                                Label(link.title, systemImage: "arrow.up.right.square")
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
