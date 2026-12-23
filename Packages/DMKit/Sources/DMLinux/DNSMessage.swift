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

    /// The answer to something that is not a question we read; nil when it has no id to answer to, or is an answer itself.
    static func malformed(_ message: Data) -> Data? {
        let bytes = [UInt8](message.prefix(12))
        guard bytes.count == 12, bytes[2] & 0x80 == 0 else { return nil }
        let code: Code = bytes[2] & 0x78 != 0 ? .notDone : .malformed
        return Data([bytes[0], bytes[1], 0x80 | (bytes[2] & 0x79), 0x80 | code.rawValue, 0, 0, 0, 0, 0, 0, 0, 0])
    }
}
