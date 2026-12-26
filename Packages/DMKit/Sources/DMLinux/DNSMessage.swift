import Foundation

/// The little of the DNS message format (RFC 1035) a forwarding name server needs: read one question,
/// write its answers, and read those of another server.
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

    /// The records of a type (`anyType`: all) in a server's answer, whole: a name in one no longer points into the message.
    /// Aliases on the way are left out, as the answer is given for the name that was asked. Nil: not an answer.
    static func records(of type: UInt16, in message: [UInt8]) -> [Record]? {
        guard message.count >= 12, message[2] & 0x80 != 0 else { return nil }
        func number(_ at: Int) -> Int? { at + 2 <= message.count ? Int(message[at]) << 8 | Int(message[at + 1]) : nil }
        /// The name at a place, and where it ends there.
        func name(_ start: Int) -> (Data, Int)? {
            var out = Data(), at = start, end: Int?
            while at < message.count {
                let length = Int(message[at])
                if length == 0 { return (out + [0], end ?? at + 1) }
                if length & 0xc0 == 0xc0 {
                    // Only ever back, or it would never end.
                    guard let to = number(at), to & 0x3fff < at else { return nil }
                    end = end ?? at + 2
                    at = to & 0x3fff
                } else {
                    guard length <= 63, at + 1 + length <= message.count, out.count + length + 2 <= 255 else { return nil }
                    out.append(contentsOf: message[at...at + length])
                    at += 1 + length
                }
            }
            return nil
        }
        guard let questions = number(4), let answers = number(6) else { return nil }
        var at = 12, found: [Record] = []
        for _ in 0..<questions {
            guard let (_, end) = name(at) else { return nil }
            at = end + 4
        }
        for _ in 0..<answers {
            guard let (_, head) = name(at), let kind = number(head), let high = number(head + 4), let low = number(head + 6),
                  let length = number(head + 8), head + 10 + length <= message.count else { return nil }
            let start = head + 10, end = start + length
            at = end
            guard type == anyType || kind == Int(type) else { continue }
            // How many bytes there are before the names, and how many names.
            let (before, names) = switch kind {
            case 2, 5, 12, 39: (0, 1) // NS, CNAME, PTR, DNAME
            case 15: (2, 1) // MX
            case 33: (6, 1) // SRV
            case 6: (0, 2) // SOA
            default: (length, 0)
            }
            guard before <= length else { return nil }
            var data = Data(message[start..<start + before]), next = start + before
            for _ in 0..<names {
                guard let (whole, after) = name(next), after <= end else { return nil }
                data.append(whole)
                next = after
            }
            data.append(contentsOf: message[next..<end])
            found.append(Record(type: UInt16(kind), ttl: UInt32(high) << 16 | UInt32(low), data: data))
        }
        return found
    }

    /// The answer to something that is not a question we read; nil when it has no id to answer to, or is an answer itself.
    static func malformed(_ message: Data) -> Data? {
        let bytes = [UInt8](message.prefix(12))
        guard bytes.count == 12, bytes[2] & 0x80 == 0 else { return nil }
        let code: Code = bytes[2] & 0x78 != 0 ? .notDone : .malformed
        return Data([bytes[0], bytes[1], 0x80 | (bytes[2] & 0x79), 0x80 | code.rawValue, 0, 0, 0, 0, 0, 0, 0, 0])
    }
}
