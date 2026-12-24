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
