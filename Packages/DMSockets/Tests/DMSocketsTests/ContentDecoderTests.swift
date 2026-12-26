import DMSniff
import DMTestSupport
@testable import DMSockets
import Foundation
import XCTest

/// Bodies as servers pack them, in pieces of every size.
final class ContentDecoderTests: XCTestCase {
    /// Packed before: not every device has the tools. By name: the coding, and the bytes. "two" has two members.
    static let packed: [String: (coding: String, body: String)] = [
        "gzip": ("gzip", "H4sIAAAAAAAC/23ZO44bVwBE0dyrmCWwqti/7RiWYQOClSjR7g2HBk/aES9myDr93ve///n29fr68efXz7++ff3+449fv33/71E+H/Xz0T4fvT8fHZ+Pzs9H1+ej+/PRg4+qj4/PHwQEBUFC0BBEBBVBRtBRdFR/B3QUHUVH0VF0FB1FR9ExdAwd0z8UOoaOoWPoGDqGjqHjjY43Ot7oeOubgY43Ot7oeKPjjY43Og50HOg40HGg49BXHB0HOg50HOg40HGi40THiY4THSc6Tv1WoeNEx4mOEx0XOi50XOi40HGh40LHpR9ddFzouNBxo+NGx42OGx03Om503Oi4tR7ouNHxoONBx4OOBx0POh50POh40PFoBrmDGsKXlvClKXxpC18aw5fW8KU5fGkPXxrEl4o87SriuHPdOe/cdw48F54Tr42PRj6lVlSknY+GPlr6aOqjrY/GPlr7aO6jvc8IMBVp8qPNj0Y/Wv1o9qPdj4Y/Wv5o+vOmKVWk9Y/mP9r/CACRACICRAaIEBApIAeZrCJBIJJARIHIAhEGIg1EHIg8EIEgJ+WvIpkgQkGkgogFkQsiGEQyiGgQ2SAXX2ZUJB5EPoiAEAkhIkJkhAgJkRIiJuTm+5mKJIWICpEVIixEWoi4EHkhAkMkhjx85eQ7p146ZYbKDJUZKjNUZqjMUJmhMkNlhoav0SqSGSozVGaozFCZoTJDZYbyXIAHAz4ZUBHPBng4wNMBHg/wfIAHBDJDZYbKDB0PO1QkM1RmqMxQmaEyQ2WGygyVGSoz9M3zGxXJDJUZKjNUZqjMUJmhMkNlhsoMPXgkpSKZoTJDZYbKDJUZKjNUZqjMUJmhJ0/ZVCQzVGaozFCZoTJDZYbKDJUZKjP04sGhimSGygyVGSozVGaozFCZoTJDZYbePAtVkcxQmaEyQ2WGygyVGSozVGaozNCHx7s839UBr8wwmWEyw2SGyQyTGSYzTGaYzLDwyFpFMsNkhskMkxkmM0xmmMwwmWEyw8pTeBXJDJMZJjNMZpjMMJlhvFXgtQLvFXyxoCJeLfBugZcLvF3g9YLMMJlhMsNkhr15V6IimWEyw2SGyQyTGSYzTGaYzDCZYQevf1QkM0xmmMwwmWEyw2SGyQyTGSYz7OSNlopkhskMkxkmM0xmmMwwmWEyw2SGXbykU5HMMJlhMsNkhskMkxkmM0xmmMywm/eOKpIZJjNMZpjMMJlhMsNkhskMkxn28Cr1/0X/AsRiKRViIAAA"),
        "zlib": ("deflate", "eNpt2TuOG1cARNHcq5glsKrYv+0YlmEDgpUo0e4NhwZP2hEvZsg6/d73v//59vX6+vHn18+/vn39/uOPX799/+9RPh/189E+H70/Hx2fj87PR9fno/vz0YOPqo+Pzx8EBAVBQtAQRAQVQUbQUXRUfwd0FB1FR9FRdBQdRUfRMXQMHdM/FDqGjqFj6Bg6ho6h442ONzre6Hjrm4GONzre6Hij442ONzoOdBzoONBxoOPQVxwdBzoOdBzoONBxouNEx4mOEx0nOk79VqHjRMeJjhMdFzoudFzouNBxoeNCx6UfXXRc6LjQcaPjRseNjhsdNzpudNzouLUe6LjR8aDjQceDjgcdDzoedDzoeNDxaAa5gxrCl5bwpSl8aQtfGsOX1vClOXxpD18axJeKPO0q4rhz3Tnv3HcOPBeeE6+Nj0Y+pVZUpJ2Phj5a+mjqo62Pxj5a+2juo73PCDAVafKjzY9GP1r9aPaj3Y+GP1r+aPrzpilVpPWP5j/a/wgAkQAiAkQGiBAQKSAHmawiQSCSQESByAIRBiINRByIPBCBICflryKZIEJBpIKIBZELIhhEMohoENkgF19mVCQeRD6IgBAJISJCZIQICZESIibk5vuZiiSFiAqRFSIsRFqIuBB5IQJDJIY8fOXkO6deOmWGygyVGSozVGaozFCZoTJDZYaGr9EqkhkqM1RmqMxQmaEyQ2WG8lyABwM+GVARzwZ4OMDTAR4P8HyABwQyQ2WGygwdDztUJDNUZqjMUJmhMkNlhsoMlRkqM/TN8xsVyQyVGSozVGaozFCZoTJDZYbKDD14JKUimaEyQ2WGygyVGSozVGaozFCZoSdP2VQkM1RmqMxQmaEyQ2WGygyVGSoz9OLBoYpkhsoMlRkqM1RmqMxQmaEyQ2WG3jwLVZHMUJmhMkNlhsoMlRkqM1RmqMzQh8e7PN/VAa/MMJlhMsNkhskMkxkmM0xmmMyw8MhaRTLDZIbJDJMZJjNMZpjMMJlhMsPKU3gVyQyTGSYzTGaYzDCZYbxV4LUC7xV8saAiXi3wboGXC7xd4PWCzDCZYTLDZIa9eVeiIplhMsNkhskMkxkmM0xmmMwwmWEHr39UJDNMZpjMMJlhMsNkhskMkxkmM+zkjZaKZIbJDJMZJjNMZpjMMJlhMsNkhl28pFORzDCZYTLDZIbJDJMZJjNMZpjMsJv3jiqSGSYzTGaYzDCZYTLDZIbJDJMZ9vAq9f9F/wJl9i2/"),
        "bare": ("deflate", "bdk7jhtXAETR3KuYJbCq2L/tGJZhA4KVKNHuDYcGT9oRL2bIOv3e97//+fb1+vrx59fPv759/f7jj1+/ff/vUT4f9fPRPh+9Px8dn4/Oz0fX56P789GDj6qPj88fBAQFQULQEEQEFUFG0FF0VH8HdBQdRUfRUXQUHUVH0TF0DB3TPxQ6ho6hY+gYOoaOoeONjjc63uh465uBjjc63uh4o+ONjjc6DnQc6DjQcaDj0FccHQc6DnQc6DjQcaLjRMeJjhMdJzpO/Vah40THiY4THRc6LnRc6LjQcaHjQselH110XOi40HGj40bHjY4bHTc6bnTc6Li1Hui40fGg40HHg44HHQ86HnQ86HjQ8WgGuYMawpeW8KUpfGkLXxrDl9bwpTl8aQ9fGsSXijztKuK4c90579x3DjwXnhOvjY9GPqVWVKSdj4Y+Wvpo6qOtj8Y+Wvto7qO9zwgwFWnyo82PRj9a/Wj2o92Phj9a/mj686YpVaT1j+Y/2v8IAJEAIgJEBogQECkgB5msIkEgkkBEgcgCEQYiDUQciDwQgSAn5a8imSBCQaSCiAWRCyIYRDKIaBDZIBdfZlQkHkQ+iIAQCSEiQmSECAmREiIm5Ob7mYokhYgKkRUiLERaiLgQeSECQySGPHzl5DunXjplhsoMlRkqM1RmqMxQmaEyQ2WGhq/RKpIZKjNUZqjMUJmhMkNlhvJcgAcDPhlQEc8GeDjA0wEeD/B8gAcEMkNlhsoMHQ87VCQzVGaozFCZoTJDZYbKDJUZKjP0zfMbFckMlRkqM1RmqMxQmaEyQ2WGygw9eCSlIpmhMkNlhsoMlRkqM1RmqMxQmaEnT9lUJDNUZqjMUJmhMkNlhsoMlRkqM/TiwaGKZIbKDJUZKjNUZqjMUJmhMkNlht48C1WRzFCZoTJDZYbKDJUZKjNUZqjM0IfHuzzf1QGvzDCZYTLDZIbJDJMZJjNMZpjMsPDIWkUyw2SGyQyTGSYzTGaYzDCZYTLDylN4FckMkxkmM0xmmMwwmWG8VeC1Au8VfLGgIl4t8G6Blwu8XeD1gswwmWEyw2SGvXlXoiKZYTLDZIbJDJMZJjNMZpjMMJlhB69/VCQzTGaYzDCZYTLDZIbJDJMZJjPs5I2WimSGyQyTGSYzTGaYzDCZYTLDZIZdvKRTkcwwmWEyw2SGyQyTGSYzTGaYzLCb944qkhkmM0xmmMwwmWEyw2SGyQyTGfbwKvX/Rf8C"),
        "two": ("x-gzip", "H4sIAAAAAAAC/23XO04DMQBF0Z5VZAl+/ns7iCCQItLQsHuERDendTVHycy7fnx+3W/l9ny/fX/cb6/Pt5+Xx99Rrkf1etSuR/16NK5H83q0rkf7enTwqHp8PH8ACAQBITAEiEARMAJHhaPqd4CjwlHhqHBUOCocFY4KR4OjwdH0h4KjwdHgaHA0OBocDY4OR4ejw9H1ZsDR4ehwdDg6HB2OAceAY8Ax4Bh6xeEYcAw4BhwDjgnHhGPCMeGYcEx9q+CYcEw4JhwLjgXHgmPBseBYcCx9dOFYcCw4Nhwbjg3HhmPDseHYcGytBxwbjgPHgePAceA4cBw4DhwHjqMZ5A5qCIuWsGgKi7awaAyL1rBoDov2sGgQi0Sedok47lx3zjv3nQPPhefEa+OjkU9lrUiknY+GPlr6aOqjrY/GPlr7aO6jvU9jgEmkyY82Pxr9aPWj2Y92Pxr+aPmj6U9nU0qk9Y/mP9r/KACiAogSIGqAKAKiCshgJkukEIhKIEqBqAWiGIhqIMqBqAeiIMhk+UukJoiiIKqCKAuiLojCICqDKA2iNsjiZUYi5UHUB1EgRIUQJULUCFEkRJUQZUI272cSqRSiVIhaIYqFqBaiXIh6IQqGqBhyeOXknVOXTjVD/W+GX5Rne1UxEAAAH4sIAAAAAAAC/23Wu40VQQAAQZ8oXgi30zufTQdx6JAQ5+CQPTao3Pbaq4/319fPb3++/Pzx6/013np9fn/9/vg33opTcSluxaP4IF5vipfiUNTRpaNLR5eOLh1dOrp0NHQ0dDR0NHQ0dDR0NHQ0dDR0NHSUjtJROkpH6SgdpaN0lI7S0a2jW0e3jm4d3Tq6dXTr6NbRraNbR1NHU0dTR1NHU0dTR1NHU0dTR1NHS0dLR0tHS0dLR0tHS0dLR0tHS0dbR1tHW0dbR1tHW0dbR1tHW0dbR0dHR0dHR0dHR0dHR0dHR0dHR0dHj44eHT06enT06OjR0aOjR0ePjh4c9fameCkOxRRvxam4FLfiUdSRzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDMkMyQzJDM0H9m+AuYHAuUMRAAAA=="),
        "br": ("br", "G2EgIIzUTnfiTNQIla6DQ9IA2+ukgtkbRe2cm8XDN0sjizTAyrLKyoKz8VbX/SAPBUAIRjBYHP6JgxcSJVnRaHX4YguiJCsarQ5fakGUZEWj1eHLLYiSrGi0OnylBVGSFY1Wh69pQZRkRaPV4WtbECVZ0Wh1+LoWRElWNFodvr4FUZIVjVaH/6LbCZKiGQ6Xp080QVI0w+Hy9MkmSIpmOFyePtUESdEMh8vTp5sgKZrhcHn6TBMkRTMcLk+f0wRJ0QyHy9PnNkFSNMPh8vR5TZAUzXC4PH1+EyRFMxwuDz+ymyApmuFwefpEEyRFMxwuT59sgqRohsPl6VNNkBTNcLg8fboJkqIZDpenzzRBUjTD4fL0OU2QFM1wuDx9bhMkRTMcLk+f1wRJ0QyHy9PnN0FSNMPh8vCjugmSohkOl6dPNEFSNMPh8vTJJkiKZjhcnj7VBEnRDIfL06ebICma4XB5+kwTJEUzHC5Pn9MESdEMh8vT5zZBUjTD4fL0eU2QFM1wuDx9fhMkRTMcLm99"),
    ]
    static let lines = Data((0..<400).map { "line \($0) of the body\n" }.joined().utf8)

    func testWhatWasPackedBefore() throws {
        for (name, one) in Self.packed {
            let body = try XCTUnwrap(Data(base64Encoded: one.body))
            for pieces in [1, 7, 4096] { XCTAssertEqual(try unpack(body, one.coding, pieces: pieces), Self.lines, "\(name) in \(pieces)") }
            XCTAssertThrowsError(try unpack(body.prefix(body.count / 3), one.coding, pieces: 64), name)
        }
        XCTAssertNil(ContentDecoder("zstd"))
    }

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
