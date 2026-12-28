import Foundation

/// One line (or block) of subtitle text and when it shows.
struct SubtitleCue: Equatable {
    let start: Double
    let end: Double
    let text: String
    /// Styled subtitles: the line with its styling, for `ASSOverlay`.
    var styled: ASSLine? = nil
}

/// A subtitle choice offered in Apple's player.
struct SubtitleChoice: Identifiable {
    enum Origin {
        /// A file next to the video (SRT, VTT, ASS…), loaded on demand.
        case sidecar(RemoteItem)
        /// A text track inside an MKV being repackaged; cues arrive as segments are built.
        case embedded(UInt64)
        /// Downloaded from OpenSubtitles while watching.
        case loaded
    }

    let id: String
    let title: String
    let origin: Origin

    /// "Movie.en.forced.srt" → "English (Forced) · SRT".
    static func title(forFile name: String) -> String {
        let parts = name.split(separator: ".").map(String.init)
        let format = (parts.count > 1 ? parts.last! : "").uppercased()
        var language: String?
        var flags: [String] = []
        for part in parts.dropFirst().dropLast().suffix(3) {
            let lower = part.lowercased()
            if ["forced", "sdh", "cc", "hi"].contains(lower) {
                flags.append(lower == "forced" ? String(localized: "Forced") : String(localized: "SDH"))
            } else if (2...3).contains(lower.count), let named = Locale.current.localizedString(forLanguageCode: lower) {
                language = named
            }
        }
        var title = language ?? (parts.count > 1 ? parts.dropLast().joined(separator: ".") : name)
        if !flags.isEmpty { title += " (\(flags.joined(separator: ", ")))" }
        return format.isEmpty ? title : "\(title) · \(format)"
    }
}

/// Thread-safe cue storage shared by the repackager (which finds embedded cues while
/// building segments) and the player overlay (which reads them every tenth of a second).
final class SubtitleCueStore: @unchecked Sendable {
    private let lock = NSLock()
    private var cues: [String: [SubtitleCue]] = [:]
    private var scripts: [String: ASSScript] = [:]
    /// Lines already worked out, so a line that stays up isn't read again ten times a second.
    private var events: [String: [ASSEvent]] = [:]

    /// The styles a styled subtitle track uses.
    func setScript(_ id: String, _ script: ASSScript) { lock.withLock { scripts[id] = script } }

    /// The styled lines showing at `time`; nil when this track has no styling.
    func styled(_ id: String, at time: Double) -> ASSFrame? {
        lock.withLock {
            guard let script = scripts[id], let list = cues[id] else { return nil }
            // Signs can stay up for minutes under many other lines, so look at everything that has started.
            var high = list.count, low = 0
            while low < high {
                let mid = (low + high) / 2
                if list[mid].start <= time { low = mid + 1 } else { high = mid }
            }
            var showing: [ASSEvent] = []
            for cue in list[..<low] where cue.end > time {
                guard let line = cue.styled else { continue }
                let key = "\(cue.start)|\(cue.end)|\(line.style)|\(line.layer)|\(line.text)"
                if events.count > 500 { events = [:] }
                let made = events[key] ?? [ASSEvent(line, start: cue.start, end: cue.end, script: script)]
                events[key] = made
                showing += made
            }
            return ASSFrame(script: script, events: showing, time: time)
        }
    }

    func set(_ id: String, _ list: [SubtitleCue]) {
        lock.withLock { cues[id] = list.sorted { $0.start < $1.start } }
    }

    func add(_ id: String, _ list: [SubtitleCue]) {
        guard !list.isEmpty else { return }
        lock.withLock {
            var current = cues[id] ?? []
            for cue in list where !current.contains(where: { $0.start == cue.start && $0.text == cue.text && $0.styled == cue.styled }) {
                let index = current.firstIndex { $0.start > cue.start } ?? current.count
                current.insert(cue, at: index)
            }
            cues[id] = current
        }
    }

    func has(_ id: String) -> Bool { lock.withLock { cues[id] != nil } }

    /// Text showing at `time` (several overlapping cues are joined).
    func text(_ id: String, at time: Double) -> String? {
        lock.withLock {
            guard let list = cues[id], !list.isEmpty else { return nil }
            // Binary search for the last cue starting at or before `time`.
            var low = 0, high = list.count - 1, found = -1
            while low <= high {
                let mid = (low + high) / 2
                if list[mid].start <= time { found = mid; low = mid + 1 } else { high = mid - 1 }
            }
            guard found >= 0 else { return nil }
            var lines: [String] = []
            var i = found
            // Look back a little for long cues that overlap.
            while i >= 0 && i > found - 8 {
                if list[i].start <= time && list[i].end > time { lines.insert(list[i].text, at: 0) }
                i -= 1
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }
}

enum SubtitleParser {
    /// Parses SRT, WebVTT or ASS/SSA by file extension (falls back to sniffing).
    static func parse(_ data: Data, fileName: String) -> [SubtitleCue] {
        let text = decode(data)
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ext == "ass" || ext == "ssa" || text.contains("[Events]") { return parseASS(text) }
        return parseSRTorVTT(text)
    }

    static func decode(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s.replacingOccurrences(of: "\u{FEFF}", with: "") }
        if let s = String(data: data, encoding: .utf16) { return s }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    /// "00:01:02,345", "01:02.345" or "0:01:02.34" → seconds.
    static func time(_ raw: String) -> Double? {
        let parts = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard parts.count >= 2 else { return nil }
        var seconds = 0.0
        for part in parts {
            guard let v = Double(part) else { return nil }
            seconds = seconds * 60 + v
        }
        return seconds
    }

    static func parseSRTorVTT(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timing = lines[timingIndex].components(separatedBy: "-->")
            guard timing.count == 2, let start = time(timing[0]),
                  let end = time(timing[1].split(separator: " ").first.map(String.init) ?? timing[1]) else { continue }
            let body = lines[(timingIndex + 1)...].joined(separator: "\n")
            let clean = stripTags(body)
            if !clean.isEmpty { cues.append(SubtitleCue(start: start, end: max(end, start + 0.3), text: clean)) }
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func parseASS(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var format: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            // [V4+ Styles] has a Format line too; only the [Events] one has a Text field.
            if line.hasPrefix("Format:") && line.contains("Text") {
                format = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                continue
            }
            if line.hasPrefix("Format:") { continue }
            guard line.hasPrefix("Dialogue:") else { continue }
            let fieldCount = max(format.count, 10)
            let fields = line.dropFirst(9).split(separator: ",", maxSplits: fieldCount - 1, omittingEmptySubsequences: false)
                .map { String($0) }
            let startIndex = format.firstIndex(of: "start") ?? 1
            let endIndex = format.firstIndex(of: "end") ?? 2
            let textIndex = format.firstIndex(of: "text") ?? (fieldCount - 1)
            guard fields.count > textIndex, let start = time(fields[startIndex]), let end = time(fields[endIndex]) else { continue }
            let raw = fields[textIndex...].joined(separator: ",")
            let clean = cleanASSText(raw)
            if !clean.isEmpty {
                cues.append(SubtitleCue(start: start, end: end, text: clean, styled: ASSLine(fields: fields, format: format, text: raw)))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    /// Text of an MKV "S_TEXT/ASS" block: ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text
    static func mkvASSBlockText(_ payload: String) -> String {
        let fields = payload.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        return cleanASSText(fields.count == 9 ? String(fields[8]) : payload)
    }

    static func cleanASSText(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\h", with: " ")
        // Remove override blocks like {\i1} or {\pos(10,20)}.
        while let open = s.range(of: "{"), let close = s.range(of: "}", range: open.upperBound ..< s.endIndex) {
            s.removeSubrange(open.lowerBound ..< close.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripTags(_ raw: String) -> String {
        var s = raw
        while let open = s.range(of: "<"), let close = s.range(of: ">", range: open.upperBound ..< s.endIndex) {
            s.removeSubrange(open.lowerBound ..< close.upperBound)
        }
        s = cleanASSText(s)
        return s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cue for one embedded MKV subtitle frame.
    static func cue(fromMKV frame: MKVFrame, codecID: String, defaultDurationNs: Int64) -> SubtitleCue? {
        let raw = String(decoding: frame.data, as: UTF8.self)
        let text: String
        var styled: ASSLine?
        switch codecID {
        case let id where isStyled(id):
            text = mkvASSBlockText(raw)
            styled = ASSLine(mkvBlock: raw)
        default: text = stripTags(raw)
        }
        guard !text.isEmpty else { return nil }
        let start = Double(frame.timeNs) / 1e9
        let length = frame.durationNs > 0 ? frame.durationNs : (defaultDurationNs > 0 ? defaultDurationNs : 4_000_000_000)
        return SubtitleCue(start: start, end: start + Double(length) / 1e9, text: text, styled: styled)
    }

    static func isStyled(_ codecID: String) -> Bool { ["S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA"].contains(codecID) }

    static let textCodecs: Set<String> = ["S_TEXT/UTF8", "S_TEXT/ASCII", "S_TEXT/ASS", "S_TEXT/SSA", "S_ASS", "S_SSA", "S_TEXT/WEBVTT"]
}
