import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SourcesView: View {
    @EnvironmentObject private var registry: SourceRegistry
    @EnvironmentObject private var scanner: LibraryScanner
    @Query(sort: \SourceAccount.createdAt) private var accounts: [SourceAccount]
    @Query private var folders: [LibraryFolder]
    @Query private var libraryItems: [LibraryItem]
    @State private var showingAdd = false
    @State private var showSettings = false

    /// How many videos each library folder holds, so a scan's result is visible here.
    private var countsByFolder: [UUID: Int] {
        Dictionary(grouping: libraryItems, by: \.folderID).mapValues(\.count)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Sources") {
                    ForEach(accounts) { account in
                        NavigationLink(value: BrowseTarget(sourceID: account.id, folderID: nil, name: account.name)) {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(account.name)
                                    if !account.detail.isEmpty {
                                        Text(account.detail).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } icon: { Image(systemName: account.kind.symbol) }
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets { registry.remove(accounts[i]) }
                    }
                    Button { showingAdd = true } label: { Label("Add Source", systemImage: "plus") }
                }
                Section {
                    NavigationLink { DownloadsView() } label: {
                        Label("Downloads", systemImage: "arrow.down.circle")
                    }
                }
                if !folders.isEmpty {
                    Section {
                        ForEach(folders) { folder in
                            VStack(alignment: .leading) {
                                Text(folder.folderName)
                                Text(folderDetail(folder))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .onDelete { offsets in
                            for i in offsets { scanner.removeFolder(folders[i]) }
                        }
                        if scanner.isScanning {
                            HStack {
                                ProgressView()
                                Text(scanner.status).font(.footnote).foregroundStyle(.secondary)
                                Spacer()
                                Button("Stop") { scanner.cancel() }
                            }
                        } else {
                            if let notice = scanner.notice {
                                ScanNoticeCard(notice: notice, compact: true) { scanner.dismissNotice() }
                                    .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 12))
                            }
                            Button { scanner.scanAll() } label: {
                                Label("Rescan Library", systemImage: "arrow.clockwise")
                            }
                        }
                    } header: {
                        Text("Library Folders")
                    } footer: {
                        Text("Folders are scanned for movies and episodes. Swipe to remove.")
                    }
                }
            }
            .navigationTitle("Sources")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .navigationDestination(for: BrowseTarget.self) { FolderBrowserView(target: $0) }
            .sheet(isPresented: $showingAdd) { AddSourceView() }
            .sheet(isPresented: $showSettings) { SettingsView(isSheet: true) }
        }
    }
}

extension SourcesView {
    private func folderDetail(_ folder: LibraryFolder) -> String {
        let count = countsByFolder[folder.id] ?? 0
        var parts = [registry.account(id: folder.sourceID)?.name ?? String(localized: "Missing source")]
        parts.append(String(localized: "\(count) videos in library"))
        if let date = folder.lastScanned {
            parts.append("scanned \(date.formatted(.relative(presentation: .named)))")
        } else {
            parts.append("not scanned yet")
        }
        return parts.joined(separator: " · ")
    }
}

struct BrowseTarget: Hashable {
    let sourceID: UUID
    let folderID: String?
    let name: String
}

struct FolderBrowserView: View {
    let target: BrowseTarget
    @EnvironmentObject private var registry: SourceRegistry
    @EnvironmentObject private var playback: PlaybackCoordinator
    @EnvironmentObject private var scanner: LibraryScanner
    @State private var items: [RemoteItem] = []
    @State private var loading = true
    @State private var error: String?
    @State private var addedToLibrary = false

    var body: some View {
        List {
            ForEach(items) { item in
                if item.isFolder {
                    NavigationLink(value: BrowseTarget(sourceID: target.sourceID, folderID: item.id, name: item.name)) {
                        Label(item.name, systemImage: "folder.fill")
                    }
                } else {
                    Button {
                        let parsed = FileNameParser.parse(item.name)
                        playback.play(PlayableItem(sourceID: target.sourceID, file: item, title: parsed.title,
                                                   subtitle: parsed.kind == .episode
                                                       ? String(format: "S%02dE%02d", parsed.season ?? 0, parsed.episode ?? 0) : nil))
                    } label: {
                        HStack {
                            Label(item.name, systemImage: item.isVideo ? "play.rectangle.fill" : "doc")
                            Spacer()
                            if let size = item.size {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(!item.isVideo)
                    .foregroundStyle(item.isVideo ? .primary : .secondary)
                }
            }
        }
        .overlay {
            if loading { ProgressView() }
            else if let error { EmptyStateView(symbol: "exclamationmark.triangle", title: String(localized: "Couldn't load folder"), message: error) }
            else if items.isEmpty { EmptyStateView(symbol: "folder", title: String(localized: "Empty folder"), message: "") }
        }
        .navigationTitle(target.name)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    scanner.addFolder(sourceID: target.sourceID, folderID: target.folderID, name: target.name)
                    addedToLibrary = true
                } label: {
                    Label(addedToLibrary ? "Added" : "Add to Library", systemImage: addedToLibrary ? "checkmark" : "plus.rectangle.on.folder")
                }
                .disabled(addedToLibrary)
            }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = items.isEmpty
        defer { loading = false }
        do {
            items = try await registry.source(id: target.sourceID).sortedList(folderID: target.folderID)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

