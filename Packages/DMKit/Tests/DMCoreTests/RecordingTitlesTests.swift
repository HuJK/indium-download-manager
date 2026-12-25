import XCTest
import DMCore

final class RecordingTitlesTests: XCTestCase {
    private let a = URL(string: "https://tube.test/watch?v=a"), b = URL(string: "https://tube.test/watch?v=b")

    /// "what I got is Youtube.mp4, not the title of the page".
    func testATitleThatComesOnceTheVideoPlays() {
        var titles = RecordingTitles(page: a)
        XCTAssertNil(titles.plays("1", length: 60, ended: false, at: a), "the request's name stays")
        XCTAssertEqual(titles.page(is: "Episode 3 - YouTube", at: a), "Episode 3 - YouTube")
        XCTAssertNil(titles.plays("1", length: 60, ended: true, at: a))
        // The next one, before it plays.
        XCTAssertNil(titles.page(is: "Next one - YouTube", at: b))
    }

    func testBeforeAnythingPlaysAndRightAfterTheEnd() {
        var titles = RecordingTitles(page: a)
        XCTAssertEqual(titles.page(is: "One", at: a), "One")
        XCTAssertNil(titles.plays("1", length: 3, ended: false, at: a))
        XCTAssertNil(titles.plays("1", length: 3, ended: true, at: a))
        XCTAssertEqual(titles.page(is: "Two", at: a), "Two", "the same page: a short video whose title came late")
    }

    /// A playlist: each has its own name. The ad between them, on the page of the video after it, has none.
    func testEachVideoOfAPlaylist() {
        var titles = RecordingTitles(page: a, title: "One")
        _ = titles.plays("1", length: 19, ended: true, at: a)
        XCTAssertEqual(titles.others, [:])
        _ = titles.page(is: "Two", at: b)
        _ = titles.plays("ad", length: 6, ended: true, at: b)
        _ = titles.plays("2", length: 300, ended: false, at: b)
        XCTAssertEqual(titles.others, ["1": "One"])
    }

    func testTheAdHasNoSay() {
        var titles = RecordingTitles(page: a)
        _ = titles.plays("ad", length: 8, ended: false, at: a)
        XCTAssertEqual(titles.page(is: "Ad", at: a), "Ad")
        _ = titles.plays("ad", length: 8, ended: true, at: a)
        // The address is tidied up between the two.
        XCTAssertNil(titles.page(is: "YouTube", at: b))
        XCTAssertEqual(titles.plays("video", length: 300, ended: false, at: b), "YouTube")
        XCTAssertEqual(titles.page(is: "Episode 3", at: b), "Episode 3")
        _ = titles.plays("video", length: 300, ended: true, at: b)
        // The site goes on by itself with a shorter one.
        XCTAssertNil(titles.page(is: "Short", at: a))
        XCTAssertNil(titles.plays("next", length: 40, ended: false, at: a))
        XCTAssertNil(titles.page(is: "Short 2", at: a))
    }

    func testALiveStreamGrowsPastTheAd() {
        var titles = RecordingTitles(page: a)
        _ = titles.plays("ad", length: 8, ended: false, at: a)
        _ = titles.page(is: "Ad", at: a)
        _ = titles.plays("ad", length: 8, ended: true, at: a)
        XCTAssertNil(titles.plays("live", length: 2, ended: false, at: a))
        XCTAssertNil(titles.page(is: "Live", at: a))
        XCTAssertEqual(titles.plays("live", length: 9, ended: false, at: a), "Live")
    }
}
