import Foundation

/// Where a video's intro and end credits are. Read from chapter names when the file has them
/// ("Opening Credits", "Intro", "End Credits"), otherwise learned per show from where the user
/// jumped past the intro or moved on to the next episode in earlier episodes.
enum SkipMarkers {
    struct Span: Equatable {
        let start: Double
        let end: Double
    }

    // MARK: From chapters

    private static func words(_ title: String) -> String {
        " " + title.lowercased().replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ") + " "
    }

    private static func isIntro(_ title: String) -> Bool {
        let t = words(title)
        return ["intro", "opening", "title sequence", "main title", " op ", "theme song", "recap", "previously"]
            .contains { t.contains($0) }
    }

    private static func isCredits(_ title: String) -> Bool {
        let t = words(title)
        guard !t.contains("opening") else { return false }
        return ["credits", "ending", "end titles", "closing", "outro", " ed ", "post credits"].contains { t.contains($0) }
    }

    /// The intro chapter: it must start in the first 40% and last between 10 seconds and 5 minutes.
    static func intro(chapters: [MKVChapter], duration: Double) -> Span? {
        guard duration > 0 else { return nil }
        for (index, chapter) in chapters.enumerated() where isIntro(chapter.title) {
            let start = Double(chapter.startNs) / 1e9
            let end = index + 1 < chapters.count ? Double(chapters[index + 1].startNs) / 1e9 : duration
            if start < duration * 0.4, (10...300).contains(end - start) { return Span(start: start, end: end) }
        }
        return nil
    }

    /// When the end credits start: the first credits chapter in the last quarter.
    static func creditsStart(chapters: [MKVChapter], duration: Double) -> Double? {
        guard duration > 0 else { return nil }
        return chapters.lazy
            .filter { isCredits($0.title) }
            .map { Double($0.startNs) / 1e9 }
            .first { $0 >= duration * 0.75 && $0 < duration - 5 }
    }

    // MARK: Learned per show

    private static let key = "skipMarkers"

    private static var all: [String: [String: Double]] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    /// Where the intro was for this show last time.
    static func learnedIntro(_ show: String) -> Span? {
        guard let entry = all[show], let start = entry["introStart"], let end = entry["introEnd"], end > start else { return nil }
        return Span(start: start, end: end)
    }

    /// The user jumped from `from` to `to` early in an episode: remember it as the intro.
    static func learnIntro(_ show: String, from: Double, to: Double) {
        guard to - from >= 20, to - from <= 240, from < 600 else { return }
        var entry = all[show] ?? [:]
        // Close to what was seen before: average, so the mark settles on the right spot.
        if let oldEnd = entry["introEnd"], abs(oldEnd - to) < 20, let oldStart = entry["introStart"] {
            entry["introStart"] = (oldStart + from) / 2
            entry["introEnd"] = (oldEnd + to) / 2
        } else {
            entry["introStart"] = from
            entry["introEnd"] = to
        }
        all[show] = entry
    }

    /// How long this show's end credits usually run.
    static func learnedCreditsLength(_ show: String) -> Double? {
        all[show]?["credits"]
    }

    /// The user went to the next episode with `remaining` seconds left: that's the credits.
    static func learnCredits(_ show: String, remaining: Double) {
        guard remaining >= 20, remaining <= 600 else { return }
        var entry = all[show] ?? [:]
        if let old = entry["credits"], abs(old - remaining) < 30 {
            entry["credits"] = (old + remaining) / 2
        } else {
            entry["credits"] = remaining
        }
        all[show] = entry
    }
}

/// Settings remembered per show (or per film), so a show with quiet dialogue or odd framing
/// plays the way it did last time. Delays are remembered per file, since sync problems usually
/// belong to one copy of a video.
enum PlayerMemory {
    private static let key = "playerMemory"

    private static var all: [String: [String: Double]] {
        get { UserDefaults.standard.dictionary(forKey: key) as? [String: [String: Double]] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }

    static func value(_ id: String, _ name: String) -> Double? { all[id]?[name] }

    static func set(_ id: String, _ name: String, _ value: Double?) {
        var entries = all
        var entry = entries[id] ?? [:]
        entry[name] = value
        entries[id] = entry.isEmpty ? nil : entry
        all = entries
    }
}
