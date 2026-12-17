import AppIntents
import SwiftData

/// A TV show in the library, for Siri and Shortcuts.
struct ShowEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "TV Show"
    static let defaultQuery = ShowQuery()

    let id: String
    let title: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct ShowQuery: EntityStringQuery {
    @MainActor
    private func allShows() -> [ShowEntity] {
        guard let services = AppServices.shared else { return [] }
        let episodes = (try? services.container.mainContext.fetch(FetchDescriptor<LibraryItem>(
            predicate: #Predicate<LibraryItem> { $0.kindRaw == "episode" }))) ?? []
        return ShowGroup.groups(from: episodes)
            .map { ShowEntity(id: $0.id, title: $0.title) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    @MainActor
    func entities(for identifiers: [String]) async throws -> [ShowEntity] {
        allShows().filter { identifiers.contains($0.id) }
    }

    @MainActor
    func entities(matching string: String) async throws -> [ShowEntity] {
        allShows().filter { $0.title.localizedCaseInsensitiveContains(string) }
    }

    @MainActor
    func suggestedEntities() async throws -> [ShowEntity] { allShows() }
}

struct ContinueWatchingIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue Watching"
    static let description = IntentDescription("Resumes the last thing you were watching in Cinestash.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let services = AppServices.shared, services.continueWatching() else {
            return .result(dialog: "There's nothing to continue.")
        }
        return .result(dialog: "Resuming.")
    }
}

struct PlayNextEpisodeIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Next Episode"
    static let description = IntentDescription("Plays the next unwatched episode of a show.")
    static let openAppWhenRun = true

    @Parameter(title: "Show")
    var show: ShowEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let services = AppServices.shared, services.playNextEpisode(showKey: show.id) else {
            return .result(dialog: "I couldn't find an episode to play.")
        }
        return .result(dialog: "Playing \(show.title).")
    }
}

struct CinestashShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: ContinueWatchingIntent(),
                    phrases: ["Continue watching in \(.applicationName)",
                              "Resume \(.applicationName)"],
                    shortTitle: "Continue Watching",
                    systemImageName: "play.fill")
        AppShortcut(intent: PlayNextEpisodeIntent(),
                    phrases: ["Play the next episode of \(\.$show) in \(.applicationName)",
                              "Watch \(\.$show) on \(.applicationName)"],
                    shortTitle: "Play Next Episode",
                    systemImageName: "tv")
    }
}
