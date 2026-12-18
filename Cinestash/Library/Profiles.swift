import Foundation
import SwiftUI
import SwiftData

/// Age ratings from TMDB, stored with their country ("GB:15", "US:PG-13", "US:TV-MA").
enum Rating {
    /// Where to look first: the user's country, then the US.
    static var regions: [String] {
        let region = Locale.current.region?.identifier ?? "US"
        return region == "US" ? ["US"] : [region, "US"]
    }

    static func tag(_ region: String, _ certification: String) -> String { region + ":" + certification }

    /// The rating without its country, for display ("PG-13").
    static func label(_ tagged: String?) -> String? {
        guard let tagged, let colon = tagged.firstIndex(of: ":") else { return tagged }
        return String(tagged[tagged.index(after: colon)...])
    }

    /// The youngest age a rating suits; nil when unknown ("NR", "Unrated").
    static func age(_ tagged: String?) -> Int? {
        guard let tagged else { return nil }
        let parts = tagged.split(separator: ":", maxSplits: 1).map(String.init)
        let region = parts.count == 2 ? parts[0] : "US"
        let cert = (parts.count == 2 ? parts[1] : parts[0]).uppercased().trimmingCharacters(in: .whitespaces)
        let common: [String: Int] = [
            "TV-Y": 0, "TV-Y7": 7, "TV-Y7-FV": 7, "TV-G": 0, "TV-PG": 8, "TV-14": 14, "TV-MA": 17,
        ]
        if let age = common[cert] { return age }
        let byRegion: [String: [String: Int]] = [
            "US": ["G": 0, "PG": 8, "PG-13": 13, "R": 17, "NC-17": 18],
            "GB": ["U": 0, "UC": 0, "PG": 8, "12A": 12, "12": 12, "15": 15, "18": 18, "R18": 18],
            "IE": ["G": 0, "PG": 8, "12A": 12, "15A": 15, "16": 16, "18": 18],
            "AU": ["G": 0, "PG": 8, "M": 15, "MA15+": 15, "R18+": 18, "X18+": 18],
            "NZ": ["G": 0, "PG": 8, "M": 16, "R13": 13, "R15": 15, "R16": 16, "R18": 18],
            "CA": ["G": 0, "PG": 8, "14A": 14, "18A": 18, "R": 18, "A": 18],
        ]
        if let age = byRegion[region]?[cert] ?? byRegion["US"]?[cert] { return age }
        // Most other countries use plain ages ("12", "FSK 16", "-16", "16+").
        let digits = cert.filter(\.isNumber)
        if let n = Int(digits), n <= 21 { return n }
        if ["ALL", "AL", "A", "T", "TP", "0"].contains(cert) { return 0 }
        return nil
    }
}

/// Someone who watches on this device: their own Continue Watching and watched marks. A Kids
/// profile only shows films and shows rated for their age.
struct Profile: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var isKids: Bool
    /// Kids profiles: the oldest age rating shown (7, 12, 15…).
    var maxAge: Int
    /// Kids profiles: hide titles with no known rating.
    var hideUnrated: Bool
    /// SF Symbol for the avatar.
    var symbol: String
    /// Avatar colour, as a hue (0–1).
    var hue: Double

    var color: Color { Color(hue: hue, saturation: 0.65, brightness: 0.9) }

    static let mainID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static let main = Profile(id: mainID, name: "Main", isKids: false, maxAge: 18, hideUnrated: false,
                              symbol: "person.fill", hue: 0.08)
}

@MainActor
final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()

    @Published private(set) var profiles: [Profile]
    @Published private(set) var current: Profile

    private static let listKey = "profiles"
    private static let currentKey = "currentProfile"
    private static let pinKey = "parentPIN"

    /// True while the main profile is in use: only it syncs with iCloud and Trakt.
    nonisolated static var isMain: Bool {
        (UserDefaults.standard.string(forKey: currentKey).flatMap(UUID.init) ?? Profile.mainID) == Profile.mainID
    }

    private init() {
        var list = (UserDefaults.standard.data(forKey: Self.listKey))
            .flatMap { try? JSONDecoder().decode([Profile].self, from: $0) } ?? []
        if !list.contains(where: { $0.id == Profile.mainID }) { list.insert(.main, at: 0) }
        profiles = list
        let id = UserDefaults.standard.string(forKey: Self.currentKey).flatMap(UUID.init) ?? Profile.mainID
        current = list.first { $0.id == id } ?? .main
    }

    private func saveList() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: Self.listKey) }
    }

    // MARK: Parent PIN (needed to leave a Kids profile or change profiles from one)

    var parentPIN: String? {
        get { UserDefaults.standard.string(forKey: Self.pinKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pinKey) }
    }

    // MARK: Editing

    func add(_ profile: Profile) {
        profiles.append(profile)
        saveList()
    }

    func update(_ profile: Profile) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[i] = profile
        if current.id == profile.id { current = profile }
        saveList()
    }

    func delete(_ profile: Profile, context: ModelContext) {
        guard profile.id != Profile.mainID else { return }
        if current.id == profile.id { switchTo(.main, context: context) }
        profiles.removeAll { $0.id == profile.id }
        try? FileManager.default.removeItem(at: Self.snapshotFile(profile.id))
        saveList()
    }

    // MARK: Switching

    /// Each profile's watch history is kept in its own file while another profile is in use.
    private struct Snapshot: Codable {
        let key: String
        let sourceID: UUID
        let fileID: String
        let fileName: String
        let title: String
        let subtitle: String?
        let artworkPath: String?
        let position: Double
        let duration: Double
        let updatedAt: Date
        let watched: Bool?
        let audioLanguage: String?
        let subtitleLanguage: String?
    }

    private static func snapshotFile(_ id: UUID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Profiles", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(id.uuidString + ".json")
    }

    /// Puts away this profile's Continue Watching and watched marks and brings back the other's.
    func switchTo(_ profile: Profile, context: ModelContext) {
        guard profile.id != current.id else { return }
        let records = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let snapshot = records.map {
            Snapshot(key: $0.key, sourceID: $0.sourceID, fileID: $0.fileID, fileName: $0.fileName, title: $0.title,
                     subtitle: $0.subtitle, artworkPath: $0.artworkPath, position: $0.position, duration: $0.duration,
                     updatedAt: $0.updatedAt, watched: $0.watched, audioLanguage: $0.audioLanguage,
                     subtitleLanguage: $0.subtitleLanguage)
        }
        // Written safely first, so nothing is lost if the app stops half-way.
        guard let data = try? JSONEncoder().encode(snapshot),
              (try? data.write(to: Self.snapshotFile(current.id), options: .atomic)) != nil else { return }
        for record in records { context.delete(record) }
        if let saved = try? Data(contentsOf: Self.snapshotFile(profile.id)),
           let list = try? JSONDecoder().decode([Snapshot].self, from: saved) {
            for s in list {
                let record = PlaybackProgress(key: s.key, sourceID: s.sourceID, fileID: s.fileID, fileName: s.fileName, title: s.title)
                record.subtitle = s.subtitle
                record.artworkPath = s.artworkPath
                record.position = s.position
                record.duration = s.duration
                record.updatedAt = s.updatedAt
                record.watched = s.watched
                record.audioLanguage = s.audioLanguage
                record.subtitleLanguage = s.subtitleLanguage
                context.insert(record)
            }
        }
        try? context.save()
        current = profile
        UserDefaults.standard.set(profile.id.uuidString, forKey: Self.currentKey)
        // Back on the main profile: catch up with other devices.
        if profile.id == Profile.mainID { AppServices.shared.sync.pull() }
        AppServices.shared.widget.scheduleUpdate()
    }

    /// Whether the current profile may see this film or show.
    nonisolated static func allows(_ item: LibraryItem, profile: Profile) -> Bool {
        guard profile.isKids else { return true }
        guard let age = Rating.age(item.certification) else { return !profile.hideUnrated }
        return age <= profile.maxAge
    }
}

extension Array where Element == LibraryItem {
    /// Only what the current profile may see (everything, unless it's a Kids profile).
    @MainActor
    func allowedForProfile() -> [LibraryItem] {
        let profile = ProfileStore.shared.current
        guard profile.isKids else { return self }
        return filter { ProfileStore.allows($0, profile: profile) }
    }
}

// MARK: - Screens

/// Choose who's watching (from Home).
struct ProfilePicker: View {
    @ObservedObject private var store = ProfileStore.shared
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var askingPIN: Profile?
    @State private var pin = ""
    @State private var wrongPIN = false
    @State private var switched = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 20)], spacing: 24) {
                    ForEach(store.profiles) { profile in
                        Button { choose(profile) } label: {
                            VStack(spacing: 8) {
                                ProfileAvatar(profile: profile, size: 84)
                                    .overlay {
                                        if profile.id == store.current.id {
                                            Circle().stroke(.orange, lineWidth: 3).padding(-4)
                                        }
                                    }
                                Text(profile.name).font(.headline)
                                if profile.isKids {
                                    Text("Kids · up to \(profile.maxAge)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(24)
            }
            .navigationTitle("Who's Watching?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !store.current.isKids {
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink { ProfilesSettingsView() } label: { Text("Edit") }
                    }
                }
            }
            .sensoryFeedback(.success, trigger: switched)
            .alert("Parent PIN", isPresented: Binding(get: { askingPIN != nil }, set: { if !$0 { askingPIN = nil } })) {
                SecureField("PIN", text: $pin).keyboardType(.numberPad)
                Button("Cancel", role: .cancel) { pin = "" }
                Button("OK") {
                    if pin == store.parentPIN, let profile = askingPIN {
                        apply(profile)
                    } else {
                        wrongPIN = true
                    }
                    pin = ""
                }
            } message: {
                Text("Enter the parent PIN to leave the Kids profile.")
            }
            .alert("Wrong PIN", isPresented: $wrongPIN) { Button("OK", role: .cancel) {} }
        }
    }

    private func choose(_ profile: Profile) {
        guard profile.id != store.current.id else { dismiss(); return }
        if store.current.isKids, let pin = store.parentPIN, !pin.isEmpty {
            askingPIN = profile
        } else {
            apply(profile)
        }
    }

    private func apply(_ profile: Profile) {
        store.switchTo(profile, context: context)
        switched += 1
        dismiss()
    }
}

struct ProfileAvatar: View {
    let profile: Profile
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: profile.symbol)
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(profile.color.gradient, in: Circle())
            .accessibilityLabel(profile.name)
    }
}

/// Settings → Profiles: add, edit and remove profiles, and set the parent PIN.
struct ProfilesSettingsView: View {
    @ObservedObject private var store = ProfileStore.shared
    @Environment(\.modelContext) private var context
    @State private var editing: Profile?
    @State private var pinText = ""

    var body: some View {
        Form {
            Section {
                ForEach(store.profiles) { profile in
                    Button { editing = profile } label: {
                        HStack(spacing: 12) {
                            ProfileAvatar(profile: profile, size: 36)
                            VStack(alignment: .leading) {
                                Text(profile.name).foregroundStyle(.primary)
                                Text(profile.isKids ? "Kids · ratings up to \(profile.maxAge)" : "Everything")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if profile.id == store.current.id { Image(systemName: "checkmark").foregroundStyle(.orange) }
                        }
                    }
                }
                .onDelete { offsets in
                    let doomed = offsets.map { store.profiles[$0] }.filter { $0.id != Profile.mainID }
                    for profile in doomed { store.delete(profile, context: context) }
                }
                Button("Add Profile", systemImage: "plus") {
                    editing = Profile(id: UUID(), name: "", isKids: false, maxAge: 12, hideUnrated: true,
                                      symbol: ["face.smiling", "star.fill", "heart.fill", "moon.fill", "leaf.fill"].randomElement()!,
                                      hue: Double.random(in: 0...1))
                }
            } footer: {
                Text("Each profile has its own Continue Watching and watched marks. Only the Main profile syncs with iCloud and Trakt.")
            }
            Section {
                SecureField("Parent PIN (4 digits)", text: $pinText)
                    .keyboardType(.numberPad)
                    .onChange(of: pinText) { _, value in
                        let digits = String(value.filter(\.isNumber).prefix(8))
                        if digits != value { pinText = digits }
                        store.parentPIN = digits.isEmpty ? nil : digits
                    }
            } header: {
                Text("Parent PIN")
            } footer: {
                Text("Needed to leave a Kids profile. Leave empty for none.")
            }
        }
        .navigationTitle("Profiles")
        .onAppear { pinText = store.parentPIN ?? "" }
        .sheet(item: $editing) { profile in
            ProfileEditor(profile: profile, isNew: !store.profiles.contains { $0.id == profile.id })
        }
    }
}

struct ProfileEditor: View {
    @State var profile: Profile
    let isNew: Bool
    @ObservedObject private var store = ProfileStore.shared
    @Environment(\.dismiss) private var dismiss

    private static let symbols = ["person.fill", "face.smiling", "star.fill", "heart.fill", "moon.fill", "leaf.fill",
                                  "pawprint.fill", "gamecontroller.fill", "film.fill", "sparkles"]
    private static let ages: [(Int, String)] = [(0, "All ages (U, G, TV-Y)"), (7, "7 and up"), (8, "PG"),
                                                (12, "12 and up"), (13, "PG-13"), (15, "15 and up"), (16, "16 and up")]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        ProfileAvatar(profile: profile, size: 84)
                        Spacer()
                    }
                    TextField("Name", text: $profile.name)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(Self.symbols, id: \.self) { symbol in
                                Button { profile.symbol = symbol } label: {
                                    Image(systemName: symbol).font(.title3)
                                        .frame(width: 40, height: 40)
                                        .background(profile.symbol == symbol ? profile.color.opacity(0.35) : .clear, in: Circle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    Slider(value: $profile.hue, in: 0...1) { Text("Colour") }
                        .tint(profile.color)
                }
                if profile.id != Profile.mainID {
                    Section {
                        Toggle("Kids Profile", isOn: $profile.isKids)
                        if profile.isKids {
                            Picker("Show ratings up to", selection: $profile.maxAge) {
                                ForEach(Self.ages.indices, id: \.self) { i in
                                    Text(Self.ages[i].1).tag(Self.ages[i].0)
                                }
                            }
                            Toggle("Hide titles with no rating", isOn: $profile.hideUnrated)
                        }
                    } footer: {
                        Text("Ratings come from The Movie Database for your country (or the US when yours has none).")
                    }
                }
            }
            .navigationTitle(isNew ? "New Profile" : "Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        profile.name = profile.name.trimmingCharacters(in: .whitespaces)
                        if isNew { store.add(profile) } else { store.update(profile) }
                        dismiss()
                    }
                    .disabled(profile.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}
