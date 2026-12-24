import Foundation

/// Styled subtitles (ASS/SSA, common in anime): the file's named styles, and each line's own
/// overrides such as {\pos(320,40)\c&H00FFFF&}. Covers fonts, colours, outlines, shadows, placement,
/// movement, rotation and fades. Karaoke timing, clipping, animated changes and vector drawings aren't drawn.
struct ASSScript {
    var playWidth = 384.0
    var playHeight = 288.0
    /// 2: lines only break where the file says so.
    var wrapStyle = 0
    var styles: [String: ASSStyle] = [:]

    func style(_ name: String) -> ASSStyle {
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: "* "))
        return styles[name] ?? styles["Default"] ?? ASSStyle()
    }

    /// Reads [Script Info] and the styles: from a whole file, or an MKV track's set-up data.
    init(header: String) {
        var section = ""
        var format: [String] = []
        var sizes: (x: Double?, y: Double?) = (nil, nil)
        for raw in header.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{FEFF}\0"))
            if line.hasPrefix("[") { section = line.lowercased(); continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if section == "[script info]" {
                switch key {
                case "playresx": sizes.x = Double(value)
                case "playresy": sizes.y = Double(value)
                case "wrapstyle": wrapStyle = Int(value) ?? 0
                default: break
                }
            } else if section.contains("styles") {
                let fields = value.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                if key == "format" {
                    format = fields.map { $0.lowercased() }
                } else if key == "style" {
                    let (name, style) = ASSStyle.parse(fields, format: format, legacy: !section.contains("+"))
                    styles[name] = style
                }
            }
        }
        // Only one size given: the other follows from a 4:3 picture, as other players do.
        switch (sizes.x, sizes.y) {
        case let (x?, y?) where x > 0 && y > 0: (playWidth, playHeight) = (x, y)
        case let (x?, nil) where x > 0: (playWidth, playHeight) = (x, x == 1280 ? 1024 : x * 3 / 4)
        case let (nil, y?) where y > 0: (playWidth, playHeight) = (y == 1024 ? 1280 : y * 4 / 3, y)
        default: break
        }
    }
}

struct ASSColour: Equatable {
    var red = 1.0, green = 1.0, blue = 1.0
    /// 1 is solid.
    var opacity = 1.0

    /// "&HAABBGGRR" (AA: 0 is solid), "&HBBGGRR&" or a plain number.
    init?(_ raw: String) {
        let s = raw.trimmingCharacters(in: CharacterSet(charactersIn: "& "))
        let value: UInt32?
        if s.lowercased().hasPrefix("h") {
            value = UInt32(s.dropFirst().suffix(8), radix: 16)
        } else {
            value = Int64(s).map { UInt32(truncatingIfNeeded: $0) }
        }
        guard let v = value else { return nil }
        red = Double(v & 0xFF) / 255
        green = Double(v >> 8 & 0xFF) / 255
        blue = Double(v >> 16 & 0xFF) / 255
        opacity = 1 - Double(v >> 24) / 255
    }

    init(red: Double, green: Double, blue: Double, opacity: Double = 1) {
        (self.red, self.green, self.blue, self.opacity) = (red, green, blue, opacity)
    }

    static func opacity(_ raw: String) -> Double? { ASSColour(raw).map { 1 - $0.red } }

    mutating func setColour(_ other: ASSColour) { (red, green, blue) = (other.red, other.green, other.blue) }
}

/// How a piece of text looks. Sizes are in the script's own units (`playHeight` tall).
struct ASSStyle: Equatable {
    var font = "Arial"
    var size = 18.0
    var fill = ASSColour(red: 1, green: 1, blue: 1)
    var outlineColour = ASSColour(red: 0, green: 0, blue: 0)
    var shadowColour = ASSColour(red: 0, green: 0, blue: 0)
    var bold = false, italic = false, underline = false, strikeout = false
    var scaleX = 1.0, scaleY = 1.0
    var spacing = 0.0
    var angle = 0.0
    /// A box behind the text instead of an outline.
    var boxed = false
    var outline = 2.0
    var shadow = 2.0
    /// Like a number pad: 1 bottom left … 9 top right.
    var alignment = 2
    var marginLeft = 10.0, marginRight = 10.0, marginVertical = 10.0

    /// SSA counts 1–3 bottom, 5–7 top, 9–11 middle.
    static func fromLegacy(alignment a: Int) -> Int {
        switch a {
        case 5 ... 7: return a + 2
        case 9 ... 11: return a - 5
        default: return (1 ... 3).contains(a) ? a : 2
        }
    }

    static func parse(_ fields: [String], format: [String], legacy: Bool) -> (String, ASSStyle) {
        var s = ASSStyle()
        func text(_ name: String) -> String? { format.firstIndex(of: name).flatMap { $0 < fields.count ? fields[$0] : nil } }
        func number(_ name: String) -> Double? { text(name).flatMap(Double.init) }
        func flag(_ name: String) -> Bool { (number(name) ?? 0) != 0 }
        if let font = text("fontname") { s.font = font }
        s.size = number("fontsize") ?? s.size
        s.fill = text("primarycolour").flatMap(ASSColour.init) ?? s.fill
        s.shadowColour = text("backcolour").flatMap(ASSColour.init) ?? s.shadowColour
        // Old SSA files draw the outline in the back colour.
        s.outlineColour = legacy ? s.shadowColour : text("outlinecolour").flatMap(ASSColour.init) ?? s.outlineColour
        (s.bold, s.italic, s.underline, s.strikeout) = (flag("bold"), flag("italic"), flag("underline"), flag("strikeout"))
        s.scaleX = (number("scalex") ?? 100) / 100
        s.scaleY = (number("scaley") ?? 100) / 100
        s.spacing = number("spacing") ?? 0
        s.angle = number("angle") ?? 0
        s.boxed = number("borderstyle") == 3
        s.outline = number("outline") ?? s.outline
        s.shadow = number("shadow") ?? s.shadow
        let alignment = Int(number("alignment") ?? 2)
        s.alignment = legacy ? fromLegacy(alignment: alignment) : (1 ... 9).contains(alignment) ? alignment : 2
        s.marginLeft = number("marginl") ?? s.marginLeft
        s.marginRight = number("marginr") ?? s.marginRight
        s.marginVertical = number("marginv") ?? s.marginVertical
        return (text("name")?.trimmingCharacters(in: CharacterSet(charactersIn: "*")) ?? "Default", s)
    }
}

/// One line as the file has it, before its overrides are worked out.
struct ASSLine: Equatable {
    var layer = 0
    var style = "Default"
    var marginLeft = 0.0, marginRight = 0.0, marginVertical = 0.0
    var text = ""

    /// From a file's Dialogue fields.
    init(fields: [String], format: [String], text: String) {
        func value(_ name: String) -> String? { format.firstIndex(of: name).flatMap { $0 < fields.count ? fields[$0] : nil } }
        layer = value("layer").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        style = value("style") ?? "Default"
        marginLeft = value("marginl").flatMap(Double.init) ?? 0
        marginRight = value("marginr").flatMap(Double.init) ?? 0
        marginVertical = value("marginv").flatMap(Double.init) ?? 0
        self.text = text
    }

    /// From an MKV block: ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text
    init?(mkvBlock payload: String) {
        let f = payload.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false).map(String.init)
        guard f.count == 9 else { return nil }
        self.init(fields: Array(f[1 ..< 8]), format: ["layer", "style", "name", "marginl", "marginr", "marginv", "effect"], text: f[8])
    }
}

/// A line ready to draw.
struct ASSEvent: Equatable {
    struct Run: Equatable {
        var text: String
        var style: ASSStyle
    }
    struct Point: Equatable { var x: Double, y: Double }
    struct Move: Equatable { var from: Point, to: Point, start: Double, end: Double }

    var layer = 0
    var start = 0.0
    var end = 0.0
    var runs: [Run] = []
    var alignment = 2
    var marginLeft = 0.0, marginRight = 0.0, marginVertical = 0.0
    var position: Point?
    var move: Move?
    var origin: Point?
    /// Seconds spent appearing and disappearing.
    var fadeIn = 0.0, fadeOut = 0.0
    var angle = 0.0
    var wraps = true

    var plainText: String { runs.map(\.text).joined() }
    /// Changes while it's showing, so it needs redrawing.
    var isAnimated: Bool { move != nil || fadeIn > 0 || fadeOut > 0 }

    func position(at time: Double) -> Point? {
        guard let move else { return position }
        let from = start + move.start, to = move.end > move.start ? start + move.end : end
        let share = to > from ? min(1, max(0, (time - from) / (to - from))) : 1
        return Point(x: move.from.x + (move.to.x - move.from.x) * share, y: move.from.y + (move.to.y - move.from.y) * share)
    }

    func opacity(at time: Double) -> Double {
        var o = 1.0
        if fadeIn > 0 { o = min(o, (time - start) / fadeIn) }
        if fadeOut > 0 { o = min(o, (end - time) / fadeOut) }
        return max(0, min(1, o))
    }

    init(_ line: ASSLine, start: Double, end: Double, script: ASSScript) {
        let base = script.style(line.style)
        layer = line.layer
        (self.start, self.end) = (start, end)
        alignment = base.alignment
        angle = base.angle
        marginLeft = line.marginLeft > 0 ? line.marginLeft : base.marginLeft
        marginRight = line.marginRight > 0 ? line.marginRight : base.marginRight
        marginVertical = line.marginVertical > 0 ? line.marginVertical : base.marginVertical
        wraps = script.wrapStyle != 2

        var style = base
        var drawing = false
        var aligned = false
        var rest = Substring(line.text)
        while !rest.isEmpty {
            if rest.first == "{", let close = rest.firstIndex(of: "}") {
                for tag in Self.tags(in: rest[rest.index(after: rest.startIndex) ..< close]) {
                    apply(tag, to: &style, base: base, script: script, drawing: &drawing, aligned: &aligned)
                }
                rest = rest[rest.index(after: close)...]
                continue
            }
            let next = rest.dropFirst().firstIndex(of: "{") ?? rest.endIndex
            let piece = rest[..<next]
            rest = rest[next...]
            if drawing { continue }
            let text = piece.replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: wraps ? " " : "\n").replacingOccurrences(of: "\\h", with: "\u{A0}")
            if let last = runs.indices.last, runs[last].style == style { runs[last].text += text } else { runs.append(Run(text: text, style: style)) }
        }
        if plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { runs = [] }
    }

    /// "\pos(1,2)\b1" → [("pos", "1,2"), ("b1", nil)]. Brackets inside brackets stay together.
    static func tags(in block: Substring) -> [(name: String, arguments: String?)] {
        var result: [(name: String, arguments: String?)] = []
        var i = block.startIndex
        while let slash = block[i...].firstIndex(of: "\\") {
            var j = block.index(after: slash)
            let nameStart = j
            while j < block.endIndex, block[j] != "\\", block[j] != "(" { j = block.index(after: j) }
            let name = block[nameStart ..< j].trimmingCharacters(in: .whitespaces)
            var arguments: String?
            if j < block.endIndex, block[j] == "(" {
                let open = block.index(after: j)
                var depth = 1
                j = open
                while j < block.endIndex {
                    if block[j] == "(" { depth += 1 }
                    if block[j] == ")" { depth -= 1; if depth == 0 { break } }
                    j = block.index(after: j)
                }
                arguments = String(block[open ..< j])
                if j < block.endIndex { j = block.index(after: j) }
            }
            if !name.isEmpty { result.append((name, arguments)) }
            i = j
        }
        return result
    }

    private mutating func apply(_ tag: (name: String, arguments: String?), to s: inout ASSStyle, base: ASSStyle, script: ASSScript,
                                drawing: inout Bool, aligned: inout Bool) {
        let numbers = (tag.arguments ?? "").split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        switch tag.name {
        case "pos":
            if numbers.count == 2, position == nil, move == nil { position = Point(x: numbers[0], y: numbers[1]) }
            return
        case "move":
            if numbers.count >= 4, position == nil, move == nil {
                move = Move(from: Point(x: numbers[0], y: numbers[1]), to: Point(x: numbers[2], y: numbers[3]),
                            start: numbers.count >= 6 ? numbers[4] / 1000 : 0, end: numbers.count >= 6 ? numbers[5] / 1000 : 0)
            }
            return
        case "org":
            if numbers.count == 2 { origin = Point(x: numbers[0], y: numbers[1]) }
            return
        case "fad":
            if numbers.count == 2 { (fadeIn, fadeOut) = (numbers[0] / 1000, numbers[1] / 1000) }
            return
        case "t", "clip", "iclip", "fade": return
        default: break
        }
        // Longest names first, so \fscx isn't read as \fs and \bord isn't read as \b.
        let names = ["alpha", "bord", "shad", "blur", "fscx", "fscy", "fsp", "frz", "frx", "fry", "xbord", "ybord", "xshad", "yshad", "pbo",
                     "1c", "2c", "3c", "4c", "1a", "2a", "3a", "4a", "an", "be", "fn", "fr", "fs", "fe", "kf", "ko",
                     "a", "b", "c", "i", "k", "K", "p", "q", "r", "s", "u"]
        guard let name = names.first(where: { tag.name.hasPrefix($0) }) else { return }
        // Some files put a value in brackets: \fs(20).
        let value = (tag.name.dropFirst(name.count) + (tag.arguments ?? "")).trimmingCharacters(in: .whitespaces)
        let number = Double(value)
        switch name {
        case "b": s.bold = number.map { $0 == 1 || $0 >= 600 } ?? base.bold
        case "i": s.italic = number.map { $0 != 0 } ?? base.italic
        case "u": s.underline = number.map { $0 != 0 } ?? base.underline
        case "s": s.strikeout = number.map { $0 != 0 } ?? base.strikeout
        case "fn": s.font = value.isEmpty || value == "0" ? base.font : value
        case "fs":
            if let number, value.hasPrefix("+") || value.hasPrefix("-") { s.size *= 1 + number / 10 } else { s.size = number ?? base.size }
            if s.size <= 0 { s.size = base.size }
        case "fscx": s.scaleX = number.map { $0 / 100 } ?? base.scaleX
        case "fscy": s.scaleY = number.map { $0 / 100 } ?? base.scaleY
        case "fsp": s.spacing = number ?? base.spacing
        case "fr", "frz": angle = number ?? base.angle
        case "c", "1c": s.fill.setColour(ASSColour(value) ?? base.fill)
        case "3c": s.outlineColour.setColour(ASSColour(value) ?? base.outlineColour)
        case "4c": s.shadowColour.setColour(ASSColour(value) ?? base.shadowColour)
        case "alpha":
            let o = ASSColour.opacity(value)
            s.fill.opacity = o ?? base.fill.opacity
            s.outlineColour.opacity = o ?? base.outlineColour.opacity
            s.shadowColour.opacity = o ?? base.shadowColour.opacity
        case "1a": s.fill.opacity = ASSColour.opacity(value) ?? base.fill.opacity
        case "3a": s.outlineColour.opacity = ASSColour.opacity(value) ?? base.outlineColour.opacity
        case "4a": s.shadowColour.opacity = ASSColour.opacity(value) ?? base.shadowColour.opacity
        case "bord": s.outline = number.map { max(0, $0) } ?? base.outline
        case "shad": s.shadow = number.map { max(0, $0) } ?? base.shadow
        case "an", "a":
            // The first one counts for the whole line.
            if let n = number.map({ Int($0) }), !aligned {
                aligned = true
                if name == "a" { alignment = ASSStyle.fromLegacy(alignment: n) } else if (1 ... 9).contains(n) { alignment = n }
            }
        case "r": s = value.isEmpty ? base : script.style(value)
        case "p": drawing = (number ?? 0) > 0
        case "q": wraps = number != 2
        default: break
        }
    }
}
