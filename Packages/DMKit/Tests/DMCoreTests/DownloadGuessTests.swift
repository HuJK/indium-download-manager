import XCTest
@testable import DMCore

final class DownloadGuessTests: XCTestCase {
    private let page = URL(string: "https://a.test/index.html")!
    private let file = URL(string: "https://a.test/get?id=1")!

    func testTheDefaultsTakeAttachmentsAndWhatCannotBeShown() {
        let guess = DownloadGuess()
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-disposition": "attachment; filename=a.txt",
                                                                  "content-type": "text/plain"])))
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: ["content-disposition": "inline", "content-type": "text/plain"])))
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-type": "application/octet-stream"])))
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-type": "application/macbinary"])))
        XCTAssertFalse(guess.isDownload(.init(url: page, headers: ["content-type": "text/html; charset=utf-8"])))
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: ["content-type": "application/pdf"])))
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: ["content-type": "video/mp4", "content-length": "900000000"])))
        // No type at all: nothing to go by.
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: [:])))
        // WebKit's own answer wins over the list.
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-type": "text/plain"], canShow: false)))
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: ["content-type": "application/x-odd"], canShow: true)))
    }

    func testEachRuleCanBeTurnedOff() {
        let off = DownloadGuess(attachment: false, undisplayable: false)
        XCTAssertFalse(off.isDownload(.init(url: file, headers: ["content-disposition": "attachment", "content-type": "application/zip"])))
        XCTAssertFalse(off.isDownload(.init(url: file, headers: ["content-type": "application/zip"], canShow: false)))
    }

    func testSizeAndExtensions() {
        let guess = DownloadGuess(sizeOver: 50_000_000, extensions: ["pdf", "mp4"])
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-type": "text/plain", "content-length": "50000001"])))
        XCTAssertFalse(guess.isDownload(.init(url: file, headers: ["content-type": "text/plain", "content-length": "50000000"])))
        XCTAssertTrue(guess.isDownload(.init(url: URL(string: "https://a.test/doc.PDF")!, headers: ["content-type": "application/pdf"])))
        XCTAssertTrue(guess.isDownload(.init(url: file, headers: ["content-type": "video/mp4"], name: "clip.mp4")))
        XCTAssertFalse(guess.isDownload(.init(url: page, headers: ["content-type": "text/html"])))
    }

    func testExtensionsAsTyped() {
        XCTAssertEqual(DownloadGuess.extensions(from: ".zip, ISO  apk，.zip、tar.gz"), ["zip", "iso", "apk", "tar.gz"])
        XCTAssertEqual(DownloadGuess.extensions(from: "  "), [])
    }

    func testOlderSavedSettingsStillDecode() throws {
        let saved = try JSONDecoder().decode(DownloadGuess.self, from: Data(#"{"sizeOver":100}"#.utf8))
        XCTAssertEqual(saved, DownloadGuess(sizeOver: 100))
    }
}
