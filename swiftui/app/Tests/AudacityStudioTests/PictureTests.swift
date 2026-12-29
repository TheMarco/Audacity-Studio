import XCTest
import AVFoundation
@testable import AudacityStudio

final class PictureTests: XCTestCase {
    func testFrameTiming() throws {
        for rate in PictureRate.allCases {
            let minute = 60 * rate.nominal
            for frame in [0,1,minute-1,minute,minute+1,minute*10-9*rate.drop,969969,2_589_123] {
                let tc = rate.timecode(frame)
                XCTAssertEqual(rate.parse(tc),frame,tc)
                let sample = (rate.seconds(frame) * 48000).rounded()
                XCTAssertEqual(rate.frame(sample/48000),frame)
                XCTAssertEqual(rate.time(frame).seconds,rate.seconds(frame),accuracy:1e-9)
            }
        }
        XCTAssertEqual(PictureRate.film24.seconds(240_000),10010)
        XCTAssertEqual(PictureRate.drop30.timecode(1800),"00:01:00;02")
        XCTAssertEqual(PictureRate.drop30.timecode(17982),"00:10:00;00")
        XCTAssertEqual(PictureRate.drop60.timecode(3600),"00:01:00;04")
        XCTAssertNil(PictureRate.drop30.parse("00:01:00;01"))
        XCTAssertNil(PictureRate.film24.parse("00:01:00:24"))
        XCTAssertEqual(PictureRate.nearest(23.976),.film24)
        let g = PictureGuide(id:UUID(),name:"Slate 🎬",rate:.film24,offset:86400,movieAt:70)
        XCTAssertEqual(PictureGuide.decode(String(decoding:try JSONEncoder().encode(g),as:UTF8.self)),g)
    }
    func testBedTiming() {
        let settings = BedTiming(target:"8",tempo:"120",intro:"0.5",outro:"0.5")
        let bounds = settings.read(source:6)?.4
        XCTAssertEqual(bounds?.lowerBound ?? 0,2.511,accuracy:1e-9)
        XCTAssertEqual(bounds?.upperBound ?? 0,5.489,accuracy:1e-9)
        XCTAssertNil(settings.read(source:3))
    }
    @MainActor func testMovieHasNoSoundtrack() async throws {
        guard let path = ProcessInfo.processInfo.environment["STUDIO_TEST_MOVIE"] else {
            throw XCTSkip("Set STUDIO_TEST_MOVIE to a 24000/1001 fps test movie with a soundtrack.")
        }
        let url = URL(fileURLWithPath:path)
        let guide = PictureGuide(id:UUID(),name:url.lastPathComponent,rate:.film24)
        let key = "picture.bookmark." + guide.id.uuidString
        defer { UserDefaults.standard.removeObject(forKey:key) }
        try guide.link(to:url)
        let reopened = try XCTUnwrap(guide.resolve())
        let orig = try await AVURLAsset(url:reopened).loadTracks(withMediaType:.audio)
        XCTAssertFalse(orig.isEmpty)
        let (film,fps) = try await GuidePlayer.movie(reopened)
        XCTAssertEqual(PictureRate.nearest(Double(fps)),.film24)
        let soundtrack = try await film.loadTracks(withMediaType:.audio)
        XCTAssertTrue(soundtrack.isEmpty)
        let frame = AVAssetImageGenerator(asset:film)
        frame.requestedTimeToleranceAfter = .zero
        frame.requestedTimeToleranceBefore = .zero
        for n in [1,24,48] {
            let image = try await frame.image(at:guide.rate.time(n))
            XCTAssertEqual(guide.rate.frame(image.actualTime.seconds),n)
        }
    }
}
