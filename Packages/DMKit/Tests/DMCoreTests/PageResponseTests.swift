import XCTest
@testable import DMCore

final class PageResponseTests: XCTestCase {
    private let page = URL(string: "https://a.test/index.html")!
    private let file = URL(string: "https://a.test/get?id=1")!

    func testAttachmentsAndWhatCannotBeShownAreFiles() {
        XCTAssertTrue(PageResponse(url: file, headers: ["content-disposition": " Attachment; filename=a.txt", "content-type": "text/plain"]).isFile)
        XCTAssertFalse(PageResponse(url: file, headers: ["content-disposition": "inline", "content-type": "text/plain"]).isFile)
        XCTAssertTrue(PageResponse(url: file, headers: ["content-type": "application/octet-stream"]).isFile)
        XCTAssertTrue(PageResponse(url: file, headers: ["content-type": "application/macbinary"]).isFile)
        XCTAssertFalse(PageResponse(url: page, headers: ["content-type": "text/html; charset=utf-8"]).isFile)
        XCTAssertFalse(PageResponse(url: file, headers: ["content-type": "application/pdf"]).isFile)
        XCTAssertFalse(PageResponse(url: file, headers: ["content-type": "video/mp4", "content-length": "900000000"]).isFile)
        // No type at all: nothing to go by.
        XCTAssertFalse(PageResponse(url: file, headers: [:]).isFile)
        // WebKit's own answer wins over the list.
        XCTAssertTrue(PageResponse(url: file, headers: ["content-type": "text/plain"], canShow: false).isFile)
        XCTAssertFalse(PageResponse(url: file, headers: ["content-type": "application/x-odd"], canShow: true).isFile)
    }

    func testWhatItSaysOfTheResponse() {
        let head = PageResponse(url: file, status: 206, headers: ["content-type": "Video/MP4; codecs=x", "content-length": " 12 "], name: "a.mp4")
        XCTAssertEqual(head.type, "video/mp4")
        XCTAssertEqual(head.length, 12)
        XCTAssertEqual(head.name, "a.mp4")
        XCTAssertEqual(head.status, 206)
        XCTAssertFalse(head.isAttachment)
        XCTAssertNil(PageResponse(url: file, headers: ["content-type": " "]).type)
    }
}
