import Foundation

struct ParsedName: Equatable {
    var kind: LibraryKind
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
}

/// Turns names like "The.Expanse.S02E05.1080p.WEB-DL.mkv" or
/// "Blade Runner 2049 (2017) [2160p].mkv" into a title, year, season and episode.
enum FileNameParser {
    private static let episodePatterns = [
        "[Ss](\\d{1,2})[ ._-]?[Ee](\\d{1,3})",        // S01E02, s1e2, S01.E02
        "\\b(\\d{1,2})x(\\d{2,3})\\b",                 // 1x02
        "[Ss]eason[ ._-]?(\\d{1,2})[ ._-]*[Ee]pisode[ ._-]?(\\d{1,3})",
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let yearPattern = try! NSRegularExpression(pattern: "(?:^|[ ._(\\[-])((?:19|20)\\d{2})(?=$|[ ._)\\]-])")

    /// Words that mark the end of the title in scene-style names.
    private static let junk: Set<String> = [
        "2160p", "1080p", "1080i", "720p", "576p", "480p", "4k", "uhd", "hdr", "hdr10", "dv", "dovi",
        "bluray", "blu-ray", "bdrip", "brrip", "webrip", "web-dl", "webdl", "web", "hdtv", "dvdrip", "remux",
        "x264", "x265", "h264", "h265", "hevc", "avc", "av1", "xvid", "aac", "ac3", "dts", "truehd", "atmos",
        "ddp5", "dd5", "proper", "repack", "extended", "unrated", "remastered", "imax", "multi", "10bit",
    ]

    static func parse(_ fileName: String) -> ParsedName {
        let base = (fileName as NSString).deletingPathExtension
        let ns = base as NSString
        let full = NSRange(location: 0, length: ns.length)

        for regex in episodePatterns {
            if let m = regex.firstMatch(in: base, range: full),
               let season = Int(ns.substring(with: m.range(at: 1))),
               let episode = Int(ns.substring(with: m.range(at: 2))) {
                let before = ns.substring(to: m.range.location)
                var title = clean(before)
                var year: Int?
                if let (y, stripped) = trailingYear(title) { year = y; title = stripped }
                return ParsedName(kind: .episode, title: title.isEmpty ? clean(base) : title,
                                  year: year, season: season, episode: episode)
            }
        }

        // Movie: title is everything before the last plausible year, or before the first junk token.
        let matches = yearPattern.matches(in: base, range: full)
        if let m = matches.last(where: { $0.range(at: 1).location > 0 }) {
            let year = Int(ns.substring(with: m.range(at: 1)))
            let title = clean(ns.substring(to: m.range(at: 1).location))
            if !title.isEmpty { return ParsedName(kind: .movie, title: title, year: year) }
        }
        return ParsedName(kind: .movie, title: clean(base), year: nil)
    }

    /// Replaces separators, drops bracketed parts and cuts at the first junk word.
    static func clean(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: "\\[[^\\]]*\\]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[._]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[()]", with: " ", options: .regularExpression)
        var words: [String] = []
        for word in s.split(separator: " ") {
            if junk.contains(word.lowercased()) { break }
            words.append(String(word))
        }
        var result = words.joined(separator: " ")
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: " -–:"))
        return result
    }

    private static func trailingYear(_ title: String) -> (Int, String)? {
        let parts = title.split(separator: " ")
        guard parts.count > 1, let last = parts.last, last.count == 4, let y = Int(last), (1900...2099).contains(y) else { return nil }
        return (y, parts.dropLast().joined(separator: " "))
    }
}
