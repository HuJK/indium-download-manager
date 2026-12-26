import DMSniff
import DMTestSupport
@testable import DMSockets
import Foundation
import XCTest

/// Bodies as servers pack them, in pieces of every size.
final class ContentDecoderTests: XCTestCase {
    private let text = Data(String(repeating: "Indium takes the file the server meant. ", count: 400).utf8)

    /// The computer's own tools pack it.
    private func pack(_ command: String) throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try text.write(to: folder.appendingPathComponent("in"))
        let process = Process()
        #if os(Windows)
        let python = "python"
        #else
        let python = "python3"
        #endif
        let isThere = process.set(python, ["-I", "-c", "import zlib,gzip;d=open('in','rb').read();open('out','wb').write(" + command + ")"])
        guard isThere else { throw XCTSkip("python is needed") }
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: folder.appendingPathComponent("out"))
    }

    private func unpack(_ data: Data, _ coding: String, pieces: Int) throws -> Data {
        let decoder = try XCTUnwrap(ContentDecoder(coding))
        var out = Data(), at = 0
        while at < data.count {
            out += try decoder.feed(data[at..<min(at + pieces, data.count)])
            at += pieces
        }
        return out + (try decoder.finish())
    }

    func testEveryKindInEveryPiece() throws {
        let bodies: [(String, Data, Data)] = [
            ("gzip", try pack("gzip.compress(d)"), text),
            ("x-gzip", try pack("gzip.compress(d)+gzip.compress(b'and more')"), text + Data("and more".utf8)),
            ("gzip", try pack("gzip.compress(d)+b'what else follows'"), text),
            ("deflate", try pack("zlib.compress(d)"), text),
            ("deflate", try pack("(lambda c:c.compress(d)+c.flush())(zlib.compressobj(9,8,-15))"), text),
            // Packed by Apple's Compression.
            ("br", try XCTUnwrap(Data(base64Encoded: "G38+AICqqqrq/3Tlw0kvd70cBUBZQAVURQ6L6gAcjAWRmCQGuNMm8mYse46Ww0JvQu2SuTwSNgDF/Ew4JXpAWw==")), text),
        ]
        for (coding, packed, plain) in bodies {
            for pieces in [1, 2, 3, 100, 1 << 20] { XCTAssertEqual(try unpack(packed, coding, pieces: pieces), plain, "\(coding) in \(pieces)") }
        }
    }

    func testWhatIsBrokenSaysSo() throws {
        let gzip = try pack("gzip.compress(d)")
        XCTAssertThrowsError(try unpack(gzip.dropLast(9), "gzip", pieces: 64), "cut off")
        var other = gzip
        other[other.startIndex + 40] ^= 0xff
        XCTAssertThrowsError(try unpack(other, "gzip", pieces: 1 << 20))
        XCTAssertThrowsError(try unpack(Data(), "gzip", pieces: 1), "nothing is no file")
        XCTAssertThrowsError(try unpack(Data("plain text".utf8), "br", pieces: 1 << 20))
        XCTAssertNil(ContentDecoder("zstd"))
        for coding in WebProxyContentCoding.decodable { XCTAssertNotNil(ContentDecoder(coding), coding) }
    }
}
