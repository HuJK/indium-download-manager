import Foundation

/// The format of .torrent files and resume data: numbers (`i5e`), strings (`3:abc`), lists (`l...e`) and dictionaries
/// (`d...e`).
enum Bencoded {
    /// A dictionary without some of its entries; nil when it is none.
    static func dictionary(_ data: Data, without names: Set<String>) -> Data? {
        let data = Data(data)
        guard data.first == UInt8(ascii: "d") else { return nil }
        var result = Data("d".utf8), at = 1
        while at < data.count, data[at] != UInt8(ascii: "e") {
            guard let name = string(data, at), let end = end(data, name.upperBound, 0) else { return nil }
            if !names.contains(String(decoding: data[name], as: UTF8.self)) { result += data[at..<end] }
            at = end
        }
        return at < data.count ? result + Data("e".utf8) : nil
    }

    /// Where the bytes of a string are.
    private static func string(_ data: Data, _ start: Int) -> Range<Int>? {
        guard let colon = data[start...].prefix(12).firstIndex(of: UInt8(ascii: ":")),
              let length = Int(String(decoding: data[start..<colon], as: UTF8.self)), length >= 0, length < data.count - colon else { return nil }
        return colon + 1..<colon + 1 + length
    }

    /// Where the value ends that starts here.
    private static func end(_ data: Data, _ start: Int, _ depth: Int) -> Int? {
        guard start < data.count, depth < 100 else { return nil }
        switch data[start] {
        case UInt8(ascii: "i"): return data[start...].firstIndex(of: UInt8(ascii: "e")).map { $0 + 1 }
        case UInt8(ascii: "l"), UInt8(ascii: "d"):
            var at = start + 1
            while at < data.count, data[at] != UInt8(ascii: "e") {
                guard let next = end(data, at, depth + 1) else { return nil }
                at = next
            }
            return at < data.count ? at + 1 : nil
        default: return string(data, start)?.upperBound
        }
    }
}
