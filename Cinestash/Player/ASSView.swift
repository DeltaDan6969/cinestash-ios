import SwiftUI
import UIKit
import CoreText

/// Fonts carried inside an MKV, made available to the app while the video plays.
final class SubtitleFonts: @unchecked Sendable {
    static let shared = SubtitleFonts()
    private let lock = NSLock()
    /// Lower-case family, full and PostScript names → PostScript name.
    private var names: [String: String] = [:]
    private var registered: [CGFont] = []

    func add(_ data: Data) {
        guard let provider = CGDataProvider(data: data as CFData), let font = CGFont(provider),
              let postScript = font.postScriptName as String? else { return }
        let ct = CTFontCreateWithGraphicsFont(font, 12, nil, nil)
        // A failure usually means the font is there already.
        let added = CTFontManagerRegisterGraphicsFont(font, nil)
        lock.withLock {
            if added { registered.append(font) }
            let traits = CTFontGetSymbolicTraits(ct)
            let plain = !traits.contains(.traitBold) && !traits.contains(.traitItalic)
            let family = (CTFontCopyFamilyName(ct) as String).lowercased()
            if names[family] == nil || plain { names[family] = postScript }
            names[(CTFontCopyFullName(ct) as String).lowercased()] = postScript
            names[postScript.lowercased()] = postScript
        }
    }

    func removeAll() {
        lock.withLock {
            for font in registered { CTFontManagerUnregisterGraphicsFont(font, nil) }
            registered = []
            names = [:]
        }
    }

    func font(_ style: ASSStyle, height: CGFloat) -> UIFont {
        // A leading @ asks for vertical text, which isn't drawn.
        let name = style.font.trimmingCharacters(in: CharacterSet(charactersIn: "@ "))
        let known = lock.withLock { names[name.lowercased()] }
        var font = UIFont(name: known ?? name, size: 100)
            ?? UIFont.fontNames(forFamilyName: name).first.flatMap { UIFont(name: $0, size: 100) }
            ?? UIFont.systemFont(ofSize: 100)
        var traits = font.fontDescriptor.symbolicTraits
        if style.bold { traits.insert(.traitBold) }
        if style.italic { traits.insert(.traitItalic) }
        if traits != font.fontDescriptor.symbolicTraits, let styled = font.fontDescriptor.withSymbolicTraits(traits) {
            font = UIFont(descriptor: styled, size: 100)
        }
        // ASS sizes are the height of the line, not of the letters.
        let line = font.ascender - font.descender
        return font.withSize(height * 100 / max(1, line))
    }
}

/// Draws styled subtitle lines over the video.
struct ASSOverlay: UIViewRepresentable {
    let frame: ASSFrame
    let video: CGSize
    let fill: Bool
    /// Space the player's controls take at the bottom.
    let lift: CGFloat

    func makeUIView(context: Context) -> ASSDrawing {
        let view = ASSDrawing()
        view.isOpaque = false
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ view: ASSDrawing, context: Context) {
        view.content = (frame, video, fill, lift)
        view.setNeedsDisplay()
    }
}

/// The lines showing at one moment.
struct ASSFrame: Equatable {
    var script: ASSScript
    var events: [ASSEvent]
    var time: Double

    /// Equal when it would look the same, so nothing is redrawn for plain, still lines.
    static func == (a: ASSFrame, b: ASSFrame) -> Bool {
        a.events == b.events && (a.time == b.time || !a.events.contains(where: \.isAnimated))
    }
}

final class ASSDrawing: UIView {
    var content: (frame: ASSFrame, video: CGSize, fill: Bool, lift: CGFloat)?

    /// Where the picture is on screen.
    static func picture(video: CGSize, in screen: CGSize, fill: Bool) -> CGRect {
        guard video.width > 0, video.height > 0 else { return CGRect(origin: .zero, size: screen) }
        let ratios = (screen.width / video.width, screen.height / video.height)
        let scale = fill ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
        let size = CGSize(width: video.width * scale, height: video.height * scale)
        return CGRect(x: (screen.width - size.width) / 2, y: (screen.height - size.height) / 2, width: size.width, height: size.height)
    }

    override func draw(_ rect: CGRect) {
        guard let content, let context = UIGraphicsGetCurrentContext() else { return }
        let script = content.frame.script
        let picture = Self.picture(video: content.video, in: bounds.size, fill: content.fill)
        let sx = picture.width / script.playWidth, sy = picture.height / script.playHeight
        let time = content.frame.time
        // Lines without their own place are stacked, so they don't cover each other.
        var used: [Int: CGFloat] = [:]

        for event in content.frame.events.sorted(by: { ($0.layer, $0.start) < ($1.layer, $1.start) }) {
            let opacity = event.opacity(at: time)
            guard opacity > 0, !event.runs.isEmpty else { continue }
            let column = (event.alignment - 1) % 3, row = (event.alignment - 1) / 3
            let place = event.position(at: time).map { CGPoint(x: picture.minX + $0.x * sx, y: picture.minY + $0.y * sy) }

            let left = picture.minX + event.marginLeft * sx, right = picture.maxX - event.marginRight * sx
            let width = event.wraps ? max(40, place == nil ? right - left : picture.width) : 100_000
            let text = Text(event, scale: sy, column: column, width: width)

            var box = CGRect(origin: .zero, size: text.size)
            if let place {
                box.origin = CGPoint(x: place.x - box.width * CGFloat(column) / 2, y: place.y - box.height * CGFloat(2 - row) / 2)
            } else {
                let offset = used[row, default: 0]
                switch column {
                case 0: box.origin.x = left
                case 2: box.origin.x = right - box.width
                default: box.origin.x = (left + right - box.width) / 2
                }
                let margin = event.marginVertical * sy
                switch row {
                case 0:
                    let bottom = min(picture.maxY - margin, bounds.height - max(8, content.lift))
                    box.origin.y = bottom - box.height - offset
                case 1: box.origin.y = picture.midY - box.height / 2 + offset
                default: box.origin.y = max(8, picture.minY + margin) + offset
                }
                used[row] = offset + box.height
            }

            context.saveGState()
            context.setAlpha(opacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            if event.angle != 0 {
                let pivot = event.origin.map { CGPoint(x: picture.minX + $0.x * sx, y: picture.minY + $0.y * sy) }
                    ?? place ?? CGPoint(x: box.midX, y: box.midY)
                context.translateBy(x: pivot.x, y: pivot.y)
                context.rotate(by: -event.angle * .pi / 180)
                context.translateBy(x: -pivot.x, y: -pivot.y)
            }
            text.draw(at: box.origin, in: context)
            context.endTransparencyLayer()
            context.restoreGState()
        }
    }

    /// One event laid out: its shadow, outline and fill are the same text drawn three ways.
    private struct Text {
        let fill = NSMutableAttributedString()
        let outline = NSMutableAttributedString()
        let shadow = NSMutableAttributedString()
        let size: CGSize
        private let shadowOffset: CGFloat
        private let hasOutline: Bool
        private let box: (colour: UIColor, padding: CGFloat)?

        init(_ event: ASSEvent, scale: CGFloat, column: Int, width: CGFloat) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = [.left, .center, .right][column]
            paragraph.lineBreakMode = .byWordWrapping
            var offset: CGFloat = 0
            var anyOutline = false
            for run in event.runs {
                let s = run.style
                let height = s.size * s.scaleY * scale
                let font = SubtitleFonts.shared.font(s, height: height)
                var base: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph, .kern: s.spacing * scale]
                if s.scaleY > 0, abs(s.scaleX / s.scaleY - 1) > 0.01 { base[.expansion] = log(max(0.05, s.scaleX / s.scaleY)) }
                if s.underline { base[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if s.strikeout { base[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                // Stroke widths are a percentage of the font size, centred on the letter's edge.
                let thickness = s.boxed ? 0 : s.outline * 2 * scale / max(1, font.pointSize) * 100
                fill.append(NSAttributedString(string: run.text, attributes: base.merging([.foregroundColor: UIColor(s.fill)]) { $1 }))
                var edge = base.merging([.foregroundColor: UIColor.clear]) { $1 }
                if thickness > 0 {
                    anyOutline = true
                    edge[.strokeColor] = UIColor(s.outlineColour)
                    edge[.strokeWidth] = thickness
                }
                outline.append(NSAttributedString(string: run.text, attributes: edge))
                var dark = base.merging([.foregroundColor: UIColor(s.shadowColour)]) { $1 }
                if thickness > 0 {
                    dark[.strokeColor] = UIColor(s.shadowColour)
                    dark[.strokeWidth] = -thickness
                }
                shadow.append(NSAttributedString(string: run.text, attributes: dark))
                offset = max(offset, s.shadow * scale)
            }
            shadowOffset = offset
            hasOutline = anyOutline
            box = event.runs.first.flatMap { $0.style.boxed ? (UIColor($0.style.outlineColour), $0.style.outline * scale) : nil }
            let bounds = fill.boundingRect(with: CGSize(width: width, height: 100_000),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            size = CGSize(width: ceil(bounds.width) + 1, height: ceil(bounds.height))
        }

        func draw(at origin: CGPoint, in context: CGContext) {
            let rect = CGRect(origin: origin, size: size)
            let options: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
            if let box {
                box.colour.setFill()
                context.fill(rect.insetBy(dx: -box.padding, dy: -box.padding))
            } else if shadowOffset > 0 {
                shadow.draw(with: rect.offsetBy(dx: shadowOffset, dy: shadowOffset), options: options, context: nil)
            }
            if hasOutline {
                context.setLineJoin(.round)
                outline.draw(with: rect, options: options, context: nil)
            }
            fill.draw(with: rect, options: options, context: nil)
        }
    }
}

private extension UIColor {
    convenience init(_ c: ASSColour) { self.init(red: c.red, green: c.green, blue: c.blue, alpha: c.opacity) }
}
