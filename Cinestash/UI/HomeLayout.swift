import SwiftUI

/// Which rows Home shows, in what order, and the films and shows pinned to Favourites.
@MainActor
final class HomeLayout: ObservableObject {
    static let shared = HomeLayout()

    struct Row: Codable, Identifiable, Hashable {
        let id: String
        var hidden: Bool
    }

    /// The built-in rows, in their default order.
    static let builtIn: [(id: String, title: String)] = [
        ("favourites", String(localized: "Favourites")),
        ("continue", String(localized: "Continue Watching")),
        ("upNext", String(localized: "Up Next")),
        ("recent", String(localized: "Recently Watched")),
        ("watchlist", String(localized: "Watchlist")),
        ("because", String(localized: "Because You Watched…")),
        ("newMovies", String(localized: "New Movies")),
        ("newShows", String(localized: "New TV Shows")),
        ("premium", String(localized: "Unwatched in 4K & HDR")),
        ("short", String(localized: "Short on Time")),
        ("topRated", String(localized: "Top Rated in Your Library")),
        ("downloaded", String(localized: "Downloaded")),
    ]

    @Published private(set) var rows: [Row] = []
    /// "m:<movie group>" or "s:<show group>", in the order pinned.
    @Published private(set) var pinned: [String] = []

    private static let rowsKey = "homeRows"
    private static let pinnedKey = "homePinned"

    private init() {
        rows = UserDefaults.standard.data(forKey: Self.rowsKey).flatMap { try? JSONDecoder().decode([Row].self, from: $0) } ?? []
        pinned = UserDefaults.standard.stringArray(forKey: Self.pinnedKey) ?? []
        addMissing()
    }

    /// Rows added in a later version (or saved filters) go in their default place.
    private func addMissing() {
        for (index, row) in Self.builtIn.enumerated() where !rows.contains(where: { $0.id == row.id }) {
            rows.insert(Row(id: row.id, hidden: false), at: min(index, rows.count))
        }
        for filter in SavedFilters.shared.rows {
            let id = "filter:" + filter.id.uuidString
            if !rows.contains(where: { $0.id == id }) { rows.append(Row(id: id, hidden: false)) }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rows) { UserDefaults.standard.set(data, forKey: Self.rowsKey) }
    }

    var visibleRowIDs: [String] {
        let filters = Set(SavedFilters.shared.rows.map { "filter:" + $0.id.uuidString })
        return rows.filter { !$0.hidden && (!$0.id.hasPrefix("filter:") || filters.contains($0.id)) }.map(\.id)
    }

    func title(for id: String) -> String {
        if let row = Self.builtIn.first(where: { $0.id == id }) { return row.title }
        if id.hasPrefix("filter:"), let filter = SavedFilters.shared.rows.first(where: { "filter:" + $0.id.uuidString == id }) {
            return filter.name
        }
        return id
    }

    func ensure(rowID: String) {
        guard !rows.contains(where: { $0.id == rowID }) else { return }
        rows.append(Row(id: rowID, hidden: false))
        save()
    }

    func move(from source: IndexSet, to destination: Int) {
        rows.move(fromOffsets: source, toOffset: destination)
        save()
    }

    func setHidden(_ id: String, _ hidden: Bool) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].hidden = hidden
        save()
    }

    func remove(_ id: String) {
        rows.removeAll { $0.id == id }
        save()
    }

    func reset() {
        rows = []
        addMissing()
        save()
    }

    // MARK: Favourites

    func isPinned(_ id: String) -> Bool { pinned.contains(id) }

    func togglePin(_ id: String) {
        if let i = pinned.firstIndex(of: id) { pinned.remove(at: i) } else { pinned.append(id) }
        UserDefaults.standard.set(pinned, forKey: Self.pinnedKey)
    }
}

/// Home → ⋯ → Edit Home: drag rows into order, hide the ones you don't use.
struct EditHomeView: View {
    @ObservedObject private var layout = HomeLayout.shared
    @ObservedObject private var filters = SavedFilters.shared
    @Environment(\.dismiss) private var dismiss

    private var rows: [HomeLayout.Row] {
        let ids = Set(filters.rows.map { "filter:" + $0.id.uuidString })
        return layout.rows.filter { !$0.id.hasPrefix("filter:") || ids.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows) { row in
                        HStack {
                            Button {
                                layout.setHidden(row.id, !row.hidden)
                            } label: {
                                Image(systemName: row.hidden ? "eye.slash" : "eye")
                                    .foregroundStyle(row.hidden ? Color.secondary : Color.orange)
                                    .frame(width: 28)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(row.hidden ? "Show row" : "Hide row")
                            Text(layout.title(for: row.id))
                                .foregroundStyle(row.hidden ? .secondary : .primary)
                            if row.id.hasPrefix("filter:") {
                                Image(systemName: "line.3.horizontal.decrease.circle").foregroundStyle(.secondary)
                            }
                        }
                        .deleteDisabled(!row.id.hasPrefix("filter:"))
                    }
                    .onMove { source, destination in
                        // Map positions in the shown list back to the full list.
                        let shown = rows
                        let moving = source.map { shown[$0].id }
                        guard let first = moving.first, let from = layout.rows.firstIndex(where: { $0.id == first }) else { return }
                        let targetID = destination < shown.count ? shown[destination].id : nil
                        let to = targetID.flatMap { id in layout.rows.firstIndex { $0.id == id } } ?? layout.rows.count
                        layout.move(from: IndexSet(integer: from), to: to)
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            let id = rows[index].id
                            if let uuid = UUID(uuidString: String(id.dropFirst("filter:".count))) { filters.remove(uuid) }
                            layout.remove(id)
                        }
                    }
                } footer: {
                    Text("Drag to reorder. Tap the eye to hide a row. Make your own rows in Movies → Sort & Filter → More Filters, and pin films or shows to Favourites from their page.")
                }
                Section {
                    Button("Reset to Default") { layout.reset() }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Edit Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
