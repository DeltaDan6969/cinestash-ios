import XCTest
@testable import Cinestash

final class EndsAtTests: XCTestCase {
    func testWhenTheFilmEnds() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func end(_ position: Double, _ duration: Double, _ rate: Double = 1) -> Double? {
            Format.endDate(position: position, duration: duration, rate: rate, now: now)?.timeIntervalSince(now)
        }
        XCTAssertEqual(end(0, 6300), 6300)
        XCTAssertEqual(end(3600, 6300), 2700)
        XCTAssertEqual(end(0, 6000, 2), 3000)
        XCTAssertEqual(end(7000, 6300), 0)
        XCTAssertNil(end(0, 0))
        XCTAssertNil(end(0, .nan))
        XCTAssertNotNil(Format.endsAt(position: 0, duration: 60))
    }
}

final class BufferingTests: XCTestCase {
    private func level(buffered: Double, read: Double, audio: Double = 0, hasAudio: Bool = true) -> BufferLevel {
        BufferLevel(bufferedUntil: buffered, videoReadUntil: read, audioUntil: audio, hasAudio: hasAudio)
    }

    func testWaitsForTheCushionItAskedFor() {
        var l = level(buffered: 1.5, read: 2)
        l.videoFull = true
        XCTAssertFalse(l.videoReady(now: 0, needed: 4), "a full renderer isn't enough after a stall")
        l.videoReadUntil = 4.1
        XCTAssertTrue(l.videoReady(now: 0, needed: 4))
    }

    func testFullAudioAloneDoesNotStartTheVideo() {
        var l = level(buffered: 0.25, read: 0.25, audio: 3)
        l.audioFull = true
        XCTAssertFalse(l.videoReady(now: 0, needed: 1.2))
    }

    func testNeverWaitsForVideoThatCannotCome() {
        var l = level(buffered: 0.5, read: 0.5)
        l.readerFull = true
        XCTAssertTrue(l.videoReady(now: 0, needed: 8))
        l.videoFinished = true
        XCTAssertFalse(l.isRunningDry(now: 0.4))
    }

    func testQueueWaitsOnlyWhenBothStreamsAreFilled() {
        let q = StreamQueue<Int>(startingAt: 0, hasAudio: true)
        q.add(1, bytes: 10, at: 60, to: .video)
        XCTAssertFalse(q.isFull(now: 0), "sound is still missing, so reading must go on")
        q.add(2, bytes: 10, at: 60, to: .audio)
        XCTAssertTrue(q.isFull(now: 0))
        XCTAssertFalse(q.isFull(now: 55))
    }

    func testQueueMemoryLimit() {
        let q = StreamQueue<Int>(startingAt: 0, hasAudio: true)
        q.add(1, bytes: StreamQueue<Int>.byteLimit, at: 1, to: .video)
        XCTAssertFalse(q.isFull(now: 0))
        q.add(2, bytes: StreamQueue<Int>.hardByteLimit - StreamQueue<Int>.byteLimit, at: 2, to: .video)
        XCTAssertTrue(q.isFull(now: 0))
        guard case .frame(1) = q.next(.video) else { return XCTFail("frames come out in order") }
        XCTAssertFalse(q.isFull(now: 0))
    }

    func testQueueKeepsOrderAndEnds() {
        let q = StreamQueue<Int>(startingAt: 0, hasAudio: false)
        for i in 0 ..< 500 { q.add(i, bytes: 1, at: Double(i), to: .video) }
        q.end()
        for i in 0 ..< 500 {
            guard case .frame(let got) = q.next(.video) else { return XCTFail("ended early") }
            XCTAssertEqual(got, i)
        }
        guard case .ended = q.next(.video) else { return XCTFail("should have ended") }
    }
}

final class DecodeEffortTests: XCTestCase {
    func testFallsBackInStepsAndRecovers() {
        var e = DecodeEffort.full
        e = e.next(ahead: 3, playing: true, limited: true); XCTAssertEqual(e, .full)
        e = e.next(ahead: 1.1, playing: true, limited: true); XCTAssertEqual(e, .skipFrames)
        e = e.next(ahead: 0.5, playing: true, limited: true); XCTAssertEqual(e, .skipFramesAndFilter)
        e = e.next(ahead: 0.9, playing: true, limited: true); XCTAssertEqual(e, .skipFramesAndFilter)
        e = e.next(ahead: 1.5, playing: true, limited: true); XCTAssertEqual(e, .skipFrames)
        e = e.next(ahead: 2.5, playing: true, limited: true); XCTAssertEqual(e, .full)
    }

    func testNothingIsLeftOutWhenDecodingIsNotTheProblem() {
        XCTAssertEqual(DecodeEffort.full.next(ahead: 0.3, playing: true, limited: false), .full, "slow connection")
        XCTAssertEqual(DecodeEffort.skipFramesAndFilter.next(ahead: 0.1, playing: false, limited: true), .full, "paused")
        XCTAssertEqual(DecodeEffort.skipFrames.next(ahead: 1, playing: true, limited: false), .full, "renderer full")
    }
}

final class VideoSupportTests: XCTestCase {
    func testTenBitH264GoesToSoftware() {
        XCTAssertTrue(AppleVideoSupport.isUnsupportedH264(avcC: [1, 110, 0, 40]))
        XCTAssertFalse(AppleVideoSupport.isUnsupportedH264(avcC: [1, 100, 0, 40]))
        XCTAssertFalse(AppleVideoSupport.isUnsupportedH264(avcC: []))
    }
}

final class MatroskaTests: XCTestCase {
    /// Element with a one-byte size.
    private func e(_ id: [UInt8], _ body: [UInt8]) -> [UInt8] { id + [0x80 | UInt8(body.count)] + body }

    func testFramesFromACluster() {
        let video = e([0xA3], [0x81, 0x00, 0x0A, 0x80, 1, 2, 3])            // track 1, +10, keyframe
        let subtitle = e([0xA0], e([0xA1], [0x82, 0x00, 0x14, 0x00, 65]) + e([0x9B], [50]))  // track 2, +20, lasts 50
        let cluster = e([0x1F, 0x43, 0xB6, 0x75], e([0xE7], [100]) + video + subtitle)
        let frames = MatroskaReader.frames(in: Data(cluster), scale: 1_000_000, tracks: [1, 2])
        XCTAssertEqual(frames.map(\.timeNs), [110_000_000, 120_000_000])
        XCTAssertEqual(frames.map(\.keyframe), [true, true])
        XCTAssertEqual(frames[0].data, Data([1, 2, 3]))
        XCTAssertEqual(frames[1].durationNs, 50_000_000)
        XCTAssertEqual(MatroskaReader.frames(in: Data(cluster), scale: 1_000_000, tracks: [2]).count, 1)
    }

    func testCutOffDataDoesNotCrash() {
        let cluster = e([0x1F, 0x43, 0xB6, 0x75], e([0xE7], [1]) + e([0xA3], [0x81, 0, 0, 0x80, 1, 2, 3, 4]))
        for length in 0 ... cluster.count {
            _ = MatroskaReader.frames(in: Data(cluster.prefix(length)), scale: 1_000_000, tracks: [1])
        }
    }
}

final class SkipMarkerTests: XCTestCase {
    private func chapters(_ list: [(Double, String)]) -> [MKVChapter] {
        list.map { MKVChapter(startNs: Int64($0.0 * 1e9), title: $0.1) }
    }

    func testIntroAndCredits() {
        let c = chapters([(0, "Prologue"), (60, "Opening"), (150, "Part 1"), (1300, "Ending"), (1390, "Preview")])
        XCTAssertEqual(SkipMarkers.intro(chapters: c, duration: 1420), .init(start: 60, end: 150))
        XCTAssertEqual(SkipMarkers.creditsStart(chapters: c, duration: 1420), 1300)
        XCTAssertNil(SkipMarkers.intro(chapters: chapters([(0, "Chapter 1")]), duration: 1420))
    }
}
