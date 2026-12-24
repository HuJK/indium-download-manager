import DMCore
import Foundation

/// A list of ed2k files (`.emulecollection`): a text with one link a line, or eMule's own format, which is a version, tags
/// of the list (its name, its author), and tags of each file (its hash, size and name). All numbers are little-endian. A
/// signature may follow; it is not looked at.
struct Ed2kCollection {
    var name: String?
    var links: [Ed2kLink]

    init?(_ data: Data) {
        if let read = Self.binary(data) {
            self = read
        } else {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            self.init(name: nil, links: text.split(whereSeparator: \.isNewline).compactMap { Ed2kLink(String($0)) })
        }
        var known = Set<String>()
        links.removeAll { !known.insert($0.hash).inserted }
        if links.isEmpty { return nil }
    }

    private init(name: String?, links: [Ed2kLink]) {
        self.name = name
        self.links = links
    }

    // MARK: eMule's format

    private enum Value {
        case text(String), number(UInt64), hash(Data), other
        var text: String? { if case .text(let text) = self { return text } else { return nil } }
    }

    /// The names of the tags that say something here.
    private enum Tag { static let name: UInt8 = 0x01, size: UInt8 = 0x02, hash: UInt8 = 0x28, sizeHigh: UInt8 = 0x3A }

    private static func binary(_ data: Data) -> Ed2kCollection? {
        var reader = Reader(data)
        guard let version = reader.number(4), version == 1 || version == 2, let head = reader.tags(), let count = reader.number(4) else { return nil }
        var links: [Ed2kLink] = []
        for _ in 0..<count {
            // What was cut off: the files before it count.
            guard let tags = reader.tags() else { break }
            guard case .hash(let hash)? = tags[Tag.hash], case .number(var size)? = tags[Tag.size], let name = tags[Tag.name]?.text else { continue }
            if case .number(let high)? = tags[Tag.sizeHigh], high <= UInt32.max { size |= high << 32 }
            // The bar is what a link is divided by.
            let clean = name.replacingOccurrences(of: "|", with: "_").replacingOccurrences(of: "%", with: "%25")
            guard let link = Ed2kLink("ed2k://|file|\(clean)|\(size)|\(hash.map { String(format: "%02X", $0) }.joined())|/") else { continue }
            links.append(link)
        }
        return Ed2kCollection(name: head[Tag.name]?.text, links: links)
    }

    private struct Reader {
        private var rest: Data.SubSequence
        init(_ data: Data) { rest = data[...] }

        private mutating func bytes(_ count: Int) -> Data? {
            guard count >= 0, count <= rest.count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return Data(rest.prefix(count))
        }

        mutating func number(_ count: Int) -> UInt64? { bytes(count)?.reversed().reduce(0) { $0 << 8 | UInt64($1) } }

        private mutating func text(_ count: Int) -> Value? {
            guard var data = bytes(count) else { return nil }
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
            return .text(String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? "")
        }

        /// How many, and then the tags, by their names.
        mutating func tags() -> [UInt8: Value]? {
            guard let count = number(4), count <= 1000 else { return nil }
            var tags: [UInt8: Value] = [:]
            for _ in 0..<count {
                guard let tag = tag() else { return nil }
                if let name = tag.name { tags[name] = tag.value }
            }
            return tags
        }

        /// A type, a name (one byte, or a text), and what the type says.
        private mutating func tag() -> (name: UInt8?, value: Value)? {
            guard let kind = number(1) else { return nil }
            var name: UInt8?
            if kind & 0x80 != 0 {
                guard let id = number(1) else { return nil }
                name = UInt8(id)
            } else {
                guard let length = number(2), let bytes = bytes(Int(length)) else { return nil }
                name = length == 1 ? bytes.first : nil
            }
            let value: Value?
            switch kind & 0x7F {
            case 0x01: value = bytes(16).map(Value.hash)
            case 0x02: value = number(2).flatMap { text(Int($0)) }
            case 0x03, 0x04: value = number(4).map(Value.number)
            case 0x05, 0x09: value = number(1).map(Value.number)
            case 0x06: value = number(2).flatMap { bytes(Int($0) / 8 + 1) }.map { _ in .other }
            case 0x07: value = number(4).flatMap { bytes(Int($0)) }.map { _ in .other }
            case 0x08: value = number(2).map(Value.number)
            case 0x0A: value = number(1).flatMap { bytes(Int($0)) }.map { _ in .other }
            case 0x0B: value = number(8).map(Value.number)
            case let short where (0x11...0x20).contains(short): value = text(Int(short) - 0x10)
            default: value = nil
            }
            return value.map { (name, $0) }
        }
    }
}
