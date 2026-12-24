import XCTest
@testable import Cinestash

final class FileNameTests: XCTestCase {
    func testEpisodes() {
        for (name, title, season, episode) in [
            ("The.Expanse.S02E05.1080p.WEB-DL.mkv", "The Expanse", 2, 5),
            ("Friends 1x02.avi", "Friends", 1, 2),
            ("Dark Season 1 Episode 10.mp4", "Dark", 1, 10),
            ("show.s1e2.mkv", "show", 1, 2),
        ] {
            let p = FileNameParser.parse(name)
            XCTAssertEqual(p, ParsedName(kind: .episode, title: title, year: nil, season: season, episode: episode), name)
        }
        XCTAssertEqual(FileNameParser.parse("Castle 2009 S01E01.mkv"),
                       ParsedName(kind: .episode, title: "Castle", year: 2009, season: 1, episode: 1))
    }

    func testMovies() {
        XCTAssertEqual(FileNameParser.parse("Blade Runner 2049 (2017) [2160p].mkv"),
                       ParsedName(kind: .movie, title: "Blade Runner 2049", year: 2017))
        XCTAssertEqual(FileNameParser.parse("Dune.2021.2160p.UHD.BluRay.x265.mkv"),
                       ParsedName(kind: .movie, title: "Dune", year: 2021))
        XCTAssertEqual(FileNameParser.parse("Home Video.mov"), ParsedName(kind: .movie, title: "Home Video", year: nil))
    }
}

final class SubtitleTests: XCTestCase {
    func testSRT() {
        let cues = SubtitleParser.parse(Data("1\r\n00:00:01,500 --> 00:00:03,000\r\n<i>Hello</i>\r\nthere\r\n\r\n2\r\n00:01:00,000 --> 00:01:02,000\r\nBye &amp; thanks\r\n".utf8), fileName: "a.srt")
        XCTAssertEqual(cues.map(\.text), ["Hello\nthere", "Bye & thanks"])
        XCTAssertEqual(cues.map(\.start), [1.5, 60])
    }

    func testVTTTimesWithoutHours() {
        let cues = SubtitleParser.parse(Data("WEBVTT\n\n00:01.000 --> 00:02.500 line:90%\nHi\n".utf8), fileName: "a.vtt")
        XCTAssertEqual(cues.first?.end, 2.5)
    }

    func testOverlappingCuesAreJoined() {
        let store = SubtitleCueStore()
        store.set("a", [SubtitleCue(start: 0, end: 10, text: "one"), SubtitleCue(start: 5, end: 6, text: "two")])
        XCTAssertEqual(store.text("a", at: 5.5), "one\ntwo")
        XCTAssertEqual(store.text("a", at: 7), "one")
        XCTAssertNil(store.text("a", at: 11))
    }
}

final class ByteRangeTests: XCTestCase {
    func testRanges() {
        XCTAssertEqual(ByteRange.parse("bytes=0-99", size: 1000), .partial(start: 0, end: 99))
        XCTAssertEqual(ByteRange.parse("bytes=900-", size: 1000), .partial(start: 900, end: 999))
        XCTAssertEqual(ByteRange.parse("bytes=-100", size: 1000), .partial(start: 900, end: 999))
        XCTAssertEqual(ByteRange.parse("bytes=1000-", size: 1000), .unsatisfiable)
        XCTAssertEqual(ByteRange.parse(nil, size: 1000), .full)
    }
}

final class StyledSubtitleTests: XCTestCase {
    private let file = """
    [Script Info]
    PlayResX: 1280
    PlayResY: 720

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Open Sans,48,&H00FFFFFF,&H000000FF,&H00112233,&H80000000,-1,0,0,0,100,100,0,0,1,3,1,2,40,40,30,1
    Style: Sign,Impact,30,&H0000FFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,50,100,0,0,3,1,0,8,10,10,10,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:01.00,0:00:05.00,Default,,0,0,0,,Hello, {\\i1}you{\\i0}\\Nthere
    Dialogue: 5,0:00:02.00,0:00:04.00,Sign,,0,0,99,,{\\an7\\pos(100,200)\\bord4\\fscx120\\t(0,500,\\fs90)\\fad(200,400)\\c&HFF0000&}SHOP
    Dialogue: 0,0:00:02.00,0:00:04.00,Sign,,0,0,0,,{\\p1}m 0 0 l 10 10{\\p0}
    """

    private func frame(at time: Double) -> ASSFrame {
        let store = SubtitleCueStore()
        store.set("f", SubtitleParser.parse(Data(file.utf8), fileName: "a.ass"))
        store.setScript("f", ASSScript(header: file))
        return store.styled("f", at: time)!
    }

    func testStyles() {
        let script = ASSScript(header: file)
        XCTAssertEqual(script.playWidth, 1280)
        let s = script.style("Default")
        XCTAssertEqual(s.font, "Open Sans")
        XCTAssertTrue(s.bold)
        XCTAssertEqual(s.outlineColour, ASSColour(red: 0x33 / 255.0, green: 0x22 / 255.0, blue: 0x11 / 255.0))
        XCTAssertEqual(s.shadowColour.opacity, 1 - 128 / 255.0, accuracy: 0.001)
        XCTAssertEqual(script.style("Missing"), s)
    }

    func testOverridesInsideALine() {
        let e = frame(at: 1.5).events
        XCTAssertEqual(e.count, 1)
        XCTAssertEqual(e[0].runs.map(\.text), ["Hello, ", "you", "\nthere"])
        XCTAssertEqual(e[0].runs.map(\.style.italic), [false, true, false])
    }

    func testPlacedSign() throws {
        let e = try XCTUnwrap(frame(at: 3).events.first { $0.layer == 5 })
        XCTAssertEqual(e.position, .init(x: 100, y: 200))
        XCTAssertEqual(e.alignment, 7)
        XCTAssertEqual(e.marginVertical, 99)
        let s = e.runs[0].style
        XCTAssertEqual(s.size, 30, "animated changes are left out")
        XCTAssertEqual(s.outline, 4)
        XCTAssertEqual(s.scaleX, 1.2)
        XCTAssertFalse(s.bold)
        XCTAssertEqual(s.fill, ASSColour(red: 0, green: 0, blue: 1))
        XCTAssertEqual(e.opacity(at: 2.1), 0.5, accuracy: 0.001)
        XCTAssertEqual(e.opacity(at: 3), 1)
        XCTAssertEqual(e.opacity(at: 3.9), 0.25, accuracy: 0.001)
    }

    func testDrawingsAreNotShownAsText() {
        XCTAssertFalse(frame(at: 3).events.contains { $0.plainText.contains("m 0 0") })
    }

    func testMKVBlockAndMovement() throws {
        let line = try XCTUnwrap(ASSLine(mkvBlock: "12,1,Sign,,0,0,0,,{\\move(0,0,100,50,0,1000)}Hi, all"))
        let e = ASSEvent(line, start: 10, end: 14, script: ASSScript(header: file))
        XCTAssertEqual(e.plainText, "Hi, all")
        XCTAssertEqual(e.position(at: 10.5), .init(x: 50, y: 25))
        XCTAssertEqual(e.position(at: 13), .init(x: 100, y: 50))
    }

    func testBrokenTagsDoNotCrash() {
        for text in ["{\\", "{\\pos(", "{\\pos(1)}a", "{\\t(\\fs(", "{\\c}{\\fs}{\\fn}x", "{unclosed", "}{", "{\\fs-99}y"] {
            _ = ASSEvent(ASSLine(fields: [], format: [], text: text), start: 0, end: 1, script: ASSScript(header: ""))
        }
    }

    /// Draws a line and checks something appears where it should.
    @MainActor func testDrawsAtTheBottom() throws {
        let view = ASSDrawing(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        view.isOpaque = false
        view.content = (frame(at: 1.5), CGSize(width: 1280, height: 720), false, 0)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in view.draw(view.bounds) }
        let shot = XCTAttachment(image: image)
        shot.lifetime = .keepAlways
        add(shot)
        let cg = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: 640 * 360 * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: 640, height: 360, bitsPerComponent: 8, bytesPerRow: 640 * 4,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 640, height: 360))
        func drawn(_ rows: Range<Int>) -> Int { rows.reduce(0) { n, y in n + (0 ..< 640).filter { pixels[(y * 640 + $0) * 4 + 3] > 0 }.count } }
        XCTAssertEqual(drawn(0 ..< 200), 0)
        XCTAssertGreaterThan(drawn(260 ..< 350), 500)
    }
}

final class MediaServerTests: XCTestCase {
    func testNamesAreRecognisedByTheLibrary() {
        let e = MediaServerNames.episode(show: "Castle (2009)", season: 1, episode: 2, title: "Nanny/McDead", ext: "mkv")
        XCTAssertEqual(FileNameParser.parse(e), ParsedName(kind: .episode, title: "Castle", year: 2009, season: 1, episode: 2))
        let m = MediaServerNames.movie("2012", year: 2009, ext: "mp4")
        XCTAssertEqual(FileNameParser.parse(m), ParsedName(kind: .movie, title: "2012", year: 2009))
    }

    func testYearIsNotAddedTwice() {
        XCTAssertEqual(MediaServerNames.movie("Film (2017)", year: 2026, ext: "mkv"), "Film (2017).mkv")
    }

    func testExtensions() {
        XCTAssertEqual(MediaServerNames.ext(path: "C:\\Films\\a.mp4", container: "mov,mp4,m4a"), "mp4")
        XCTAssertEqual(MediaServerNames.ext(path: nil, container: "mov,mp4,m4a"), "mov")
        XCTAssertEqual(MediaServerNames.ext(path: "/a/film.iso", container: nil), "mkv")
    }

    func testAddresses() {
        XCTAssertEqual(MediaServerNames.serverURL("192.168.1.5", port: 8096)?.absoluteString, "http://192.168.1.5:8096")
        XCTAssertEqual(MediaServerNames.serverURL("https://tv.example.com/jf/", port: 8096)?.absoluteString, "https://tv.example.com/jf")
        XCTAssertNil(MediaServerNames.serverURL("", port: 8096))
        XCTAssertEqual(SMBSource.Address("\\\\nas\\My Films\\4K")?.path, "My Films/4K")
        XCTAssertEqual(SMBSource.Address("smb://nas.local/Movies/")?.server, "nas.local")
        XCTAssertEqual(SMBSource.Address("nas")?.path, "")
        XCTAssertNil(SMBSource.Address("  "))
    }
}

final class LanguageTests: XCTestCase {
    func testTranslationsAndPlurals() throws {
        let path = try XCTUnwrap(Bundle.main.path(forResource: "de", ofType: "lproj"))
        let german = try XCTUnwrap(Bundle(path: path))
        let locale = Locale(identifier: "de")
        XCTAssertEqual(String(localized: "Movies", bundle: german, locale: locale), "Filme")
        XCTAssertEqual(String(localized: "\(1) episodes", bundle: german, locale: locale), "1 Folge")
        XCTAssertEqual(String(localized: "\(3) episodes", bundle: german, locale: locale), "3 Folgen")
        let took = "3s"
        XCTAssertEqual(String(localized: "Added \(1) new videos to your library (\(took)).", bundle: german, locale: locale),
                       "1 neues Video zur Mediathek hinzugefügt (3s).")
    }
}
