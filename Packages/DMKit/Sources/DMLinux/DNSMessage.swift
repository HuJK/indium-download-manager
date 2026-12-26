import Foundation

/// The little of the DNS message format (RFC 1035) a forwarding name server needs: read one question,
/// write its answers.
enum DNSMessage {
    static let anyType: UInt16 = 255

    enum Code: UInt8, Sendable { case none = 0, malformed = 1, failed = 2, noSuchName = 3, notDone = 4 }

    struct Record: Sendable, Equatable {
        var type: UInt16
        var ttl: UInt32
        var data: Data
    }

    struct Question: Sendable {
        var id: UInt16
        var recursion: Bool
        /// The labels as they came: any bytes, dots included.
        var labels: [Data]
        var type: UInt16
        var `class`: UInt16

        /// For the rules: labels joined by dots.
        var name: String { labels.map { String(decoding: $0, as: UTF8.self) }.joined(separator: ".") }

        /// For the system: dots and other special bytes inside labels escaped.
        var escapedName: String {
            labels.map { label in
                label.map { byte in
                    switch byte {
                    case UInt8(ascii: "."), UInt8(ascii: "\\"): "\\" + String(UnicodeScalar(byte))
                    case 0x21...0x7e: String(UnicodeScalar(byte))
                    default: String(format: "\\%03d", byte)
                    }
                }.joined()
            }.joined(separator: ".")
        }

        /// Nil unless it is a query with exactly one question.
        init?(_ message: Data) {
            let bytes = [UInt8](message)
            guard bytes.count >= 12, bytes[2] & 0xf8 == 0, bytes[4] == 0, bytes[5] == 1 else { return nil }
            var at = 12, labels: [Data] = [], total = 0
            while true {
                guard at < bytes.count else { return nil }
                let length = Int(bytes[at])
                at += 1
                if length == 0 { break }
                // A question's name has nothing to point back to.
                guard length <= 63, at + length <= bytes.count else { return nil }
                total += length + 1
                guard total <= 254 else { return nil }
                labels.append(Data(bytes[at..<at + length]))
                at += length
            }
            guard at + 4 <= bytes.count else { return nil }
            id = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            recursion = bytes[2] & 1 != 0
            self.labels = labels
            type = UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
            `class` = UInt16(bytes[at + 2]) << 8 | UInt16(bytes[at + 3])
        }
    }

    /// How long an answer over UDP may be: 512 bytes, or 1232 for a client that sent EDNS.
    static func udpLimit(_ query: Data) -> Int {
        let bytes = [UInt8](query.prefix(12))
        return bytes.count == 12 && (bytes[10] != 0 || bytes[11] != 0) ? 1232 : 512
    }

    /// Records that do not fit are left out and the message is marked cut short: the client asks again over TCP.
    static func reply(to question: Question, code: Code, records: [Record], limit: Int) -> Data {
        var out = Data()
        func put(_ value: UInt16) { out.append(UInt8(value >> 8)); out.append(UInt8(value & 0xff)) }
        put(question.id)
        out.append(0x80 | (question.recursion ? 1 : 0))
        out.append(0x80 | code.rawValue)
        put(1); put(0); put(0); put(0)
        for label in question.labels { out.append(UInt8(label.count)); out.append(label) }
        out.append(0)
        put(question.type); put(question.class)
        var count: UInt16 = 0
        for record in records {
            guard record.data.count <= Int(UInt16.max), out.count + 12 + record.data.count <= limit else {
                out[2] |= 0x02
                break
            }
            put(0xc00c) // the name in the question
            put(record.type); put(question.class == anyType ? 1 : question.class)
            put(UInt16(record.ttl >> 16)); put(UInt16(record.ttl & 0xffff))
            put(UInt16(record.data.count))
            out.append(record.data)
            count += 1
        }
        out[6] = UInt8(count >> 8)
        out[7] = UInt8(count & 0xff)
        return out
    }

    /// What a whole answer says: its code, and its records of the type that was asked for. Names inside of them are written
    /// out, because they may point back into the message. Nil when it cannot be read.
    static func answers(in message: Data, to question: Question) -> (Code, [Record])? {
        let bytes = [UInt8](message)
        guard bytes.count >= 12, bytes[2] & 0x80 != 0 else { return nil }
        func number(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        /// The labels of a name, and where it ends.
        func name(_ start: Int) -> (labels: [UInt8], end: Int)? {
            var labels: [UInt8] = [], at = start, end: Int?
            while at < bytes.count, labels.count < 256 {
                let length = Int(bytes[at])
                switch length {
                case 0: return (labels + [0], end ?? at + 1)
                case 0xc0...:
                    // Only backwards: no name can go round in circles.
                    guard at + 1 < bytes.count, number(at) & 0x3fff < at else { return nil }
                    end = end ?? at + 2
                    at = number(at) & 0x3fff
                case ..<64:
                    guard at + 1 + length <= bytes.count else { return nil }
                    labels += bytes[at...(at + length)]
                    at += 1 + length
                default: return nil
                }
            }
            return nil
        }
        /// How many bytes stand before the names in a record, and how many names there are.
        let named: [Int: (before: Int, names: Int)] = [2: (0, 1), 5: (0, 1), 6: (0, 2), 12: (0, 1), 15: (2, 1), 33: (6, 1)]
        var at = 12
        for _ in 0..<number(4) {
            guard let (_, end) = name(at), end + 4 <= bytes.count else { return nil }
            at = end + 4
        }
        var records: [Record] = []
        for _ in 0..<number(6) {
            guard let (_, head) = name(at), head + 10 <= bytes.count else { return nil }
            let type = number(head), data = head + 10, end = data + number(head + 8)
            guard end <= bytes.count else { return nil }
            at = end
            // An alias on the way to the answer: the answer is given for the name that was asked.
            guard type == Int(question.type) || question.type == anyType else { continue }
            var out = Array(bytes[data..<end])
            if let (before, count) = named[type] {
                guard data + before <= end else { return nil }
                out = Array(bytes[data..<(data + before)])
                var next = data + before
                for _ in 0..<count {
                    guard let (labels, after) = name(next), after <= end else { return nil }
                    out += labels
                    next = after
                }
                out += bytes[next..<end]
            }
            records.append(Record(type: UInt16(type), ttl: UInt32(number(head + 4)) << 16 | UInt32(number(head + 6)), data: Data(out)))
        }
        return (Code(rawValue: bytes[3] & 0x0f) ?? .failed, records)
    }

    /// The answer to something that is not a question we read; nil when it has no id to answer to, or is an answer itself.
    static func malformed(_ message: Data) -> Data? {
        let bytes = [UInt8](message.prefix(12))
        guard bytes.count == 12, bytes[2] & 0x80 == 0 else { return nil }
        let code: Code = bytes[2] & 0x78 != 0 ? .notDone : .malformed
        return Data([bytes[0], bytes[1], 0x80 | (bytes[2] & 0x79), 0x80 | code.rawValue, 0, 0, 0, 0, 0, 0, 0, 0])
    }
}
