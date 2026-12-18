import SwiftUI
import SwiftData
import Charts

/// Your viewing in numbers: hours watched, films and episodes, favourite genres and shows,
/// and a month-by-month chart. Pick a year for a Year in Review.
struct StatsView: View {
    @Query private var progress: [PlaybackProgress]
    @Query private var items: [LibraryItem]
    @State private var year = Calendar.current.component(.year, from: Date())

    private struct Watched {
        let item: LibraryItem?
        let record: PlaybackProgress
        /// Seconds actually watched (all of it when finished).
        var seconds: Double { record.isWatched ? max(record.duration, record.position) : record.position }
    }

    private var byKey: [String: LibraryItem] {
        Dictionary(items.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Everything played in the chosen year (the last time it was played counts).
    private var watched: [Watched] {
        let lookup = byKey
        let calendar = Calendar.current
        return progress
            .filter { ($0.isWatched || $0.position > 60) && calendar.component(.year, from: $0.updatedAt) == year }
            .map { Watched(item: lookup[$0.key], record: $0) }
    }

    private var years: [Int] {
        let calendar = Calendar.current
        let all = Set(progress.filter { $0.isWatched || $0.position > 60 }.map { calendar.component(.year, from: $0.updatedAt) })
        let now = calendar.component(.year, from: Date())
        return Array(all.union([now])).sorted(by: >)
    }

    var body: some View {
        let list = watched
        let hours = list.reduce(0) { $0 + $1.seconds } / 3600
        let films = list.filter { $0.item?.kind == .movie && $0.record.isWatched }
        let episodes = list.filter { $0.item?.kind == .episode && $0.record.isWatched }
        List {
            Section {
                Picker("Year", selection: $year) {
                    ForEach(years, id: \.self) { Text(String($0)).tag($0) }
                }
                .pickerStyle(.menu)
            }

            Section {
                HStack(spacing: 0) {
                    stat(String(format: hours >= 100 ? "%.0f" : "%.1f", hours), "hours")
                    Divider()
                    stat("\(films.count)", films.count == 1 ? "film" : "films")
                    Divider()
                    stat("\(episodes.count)", episodes.count == 1 ? "episode" : "episodes")
                }
                .frame(height: 70)
            }

            if !list.isEmpty {
                Section("By Month") {
                    Chart(monthly(list), id: \.month) { entry in
                        BarMark(x: .value("Month", entry.label), y: .value("Hours", entry.hours))
                            .foregroundStyle(.orange.gradient)
                            .cornerRadius(3)
                    }
                    .chartYAxisLabel("Hours")
                    .frame(height: 180)
                    .padding(.vertical, 6)
                }
            }

            let genres = topGenres(list)
            if !genres.isEmpty {
                Section("Favourite Genres") {
                    ForEach(Array(genres.enumerated()), id: \.element.name) { index, genre in
                        HStack {
                            Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                            Text(genre.name)
                            Spacer()
                            Text("\(genre.count) watched").foregroundStyle(.secondary)
                        }
                    }
                }
            }

            let shows = topShows(list)
            if !shows.isEmpty {
                Section("Most-Watched Shows") {
                    ForEach(shows, id: \.title) { show in
                        HStack(spacing: 12) {
                            Artwork(path: show.posterPath, size: "w185").frame(width: 36, height: 54)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                            Text(show.title)
                            Spacer()
                            Text("\(show.episodes) ep · \(Format.duration(show.seconds))").foregroundStyle(.secondary).font(.subheadline)
                        }
                    }
                }
            }

            if let longest = films.max(by: { $0.seconds < $1.seconds }), let item = longest.item {
                Section("Longest Film") {
                    HStack(spacing: 12) {
                        Artwork(path: item.posterPath, size: "w185").frame(width: 36, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                        Text(item.title)
                        Spacer()
                        Text(Format.duration(longest.seconds)).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Your Library") {
                let movies = items.filter { $0.kind == .movie }.oneVersionEach()
                let showCount = Set(items.filter { $0.kind == .episode }.map(\.showGroupKey)).count
                LabeledContent("Films", value: "\(movies.count)")
                LabeledContent("TV shows", value: "\(showCount)")
                LabeledContent("Episodes", value: "\(items.filter { $0.kind == .episode }.count)")
                LabeledContent("Total size", value: Format.size(items.reduce(0) { $0 + $1.size }))
                let premium = movies.filter { !$0.qualityTags.isDisjoint(with: [.uhd, .hdr, .dolbyVision]) }.count
                if premium > 0 { LabeledContent("In 4K or HDR", value: "\(premium) films") }
            }
        }
        .overlay {
            if list.isEmpty && progress.isEmpty {
                ContentUnavailableView("No Stats Yet", systemImage: "chart.bar",
                                       description: Text("Watch something and your stats show up here."))
            }
        }
        .navigationTitle(year == Calendar.current.component(.year, from: Date()) ? "Your Stats" : "\(String(year)) in Review")
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.title.bold().monospacedDigit()).foregroundStyle(.orange)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private struct Month { let month: Int; let label: String; let hours: Double }

    private func monthly(_ list: [Watched]) -> [Month] {
        let calendar = Calendar.current
        var hours = [Int: Double]()
        for entry in list { hours[calendar.component(.month, from: entry.record.updatedAt), default: 0] += entry.seconds / 3600 }
        let symbols = calendar.shortMonthSymbols
        return (1...12).map { Month(month: $0, label: symbols[$0 - 1], hours: hours[$0] ?? 0) }
    }

    private func topGenres(_ list: [Watched]) -> [(name: String, count: Int)] {
        var counts = [String: Int]()
        for entry in list where entry.record.isWatched {
            for genre in entry.item?.genreList ?? [] { counts[genre, default: 0] += 1 }
        }
        return counts.sorted { $0.value > $1.value }.prefix(5).map { (name: $0.key, count: $0.value) }
    }

    private struct ShowStat { let title: String; let posterPath: String?; let episodes: Int; let seconds: Double }

    private func topShows(_ list: [Watched]) -> [ShowStat] {
        let episodes = list.filter { $0.item?.kind == .episode }
        let grouped = Dictionary(grouping: episodes) { $0.item?.showGroupKey ?? "" }
        return grouped.compactMap { _, entries -> ShowStat? in
            guard let first = entries.first?.item else { return nil }
            return ShowStat(title: first.showTitle ?? first.title, posterPath: first.posterPath,
                            episodes: entries.filter { $0.record.isWatched }.count,
                            seconds: entries.reduce(0) { $0 + $1.seconds })
        }
        .sorted { $0.seconds > $1.seconds }
        .prefix(5)
        .map { $0 }
    }
}
