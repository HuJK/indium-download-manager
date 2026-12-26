// SPDX-License-Identifier: GPL-2.0-or-later

import DMCore
import Foundation

/// An X.509 v3 leaf certificate for one host, signed with ECDSA P-256 and
/// SHA-256 by the key it carries.
public enum WebProxyLeaf {
    public static func der(host: String, publicKey: Data, serial: [UInt8], notBefore: Date, notAfter: Date,
                    sign: (Data) throws -> Data) throws -> Data {
        let ecdsaWithSHA256 = DER.sequence([DER.oid("1.2.840.10045.4.3.2")])
        let name = DER.sequence([DER.set([DER.sequence([DER.oid("2.5.4.3"), DER.utf8(String(host.prefix(64)))])])])
        let publicKeyInfo = DER.sequence([
            DER.sequence([DER.oid("1.2.840.10045.2.1"), DER.oid("1.2.840.10045.3.1.7")]),
            DER.bitString(Array(publicKey)),
        ])
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(Array([2]))),
            DER.integer(Array([0x01] + serial.prefix(19))),
            ecdsaWithSHA256,
            name,
            DER.sequence([DER.time(notBefore), DER.time(notAfter)]),
            name,
            publicKeyInfo,
            DER.explicit(3, DER.sequence([
                // subjectAltName: the host's DNS name or IP address.
                DER.sequence([DER.oid("2.5.29.17"), DER.octetString(DER.sequence([alternativeName(host)]))]),
                // basicConstraints (critical): not a CA.
                DER.sequence([DER.oid("2.5.29.19"), DER.boolean(true), DER.octetString(DER.sequence([]))]),
                // keyUsage (critical): digitalSignature.
                DER.sequence([DER.oid("2.5.29.15"), DER.boolean(true), DER.octetString(DER.bits([0x80], unused: 7))]),
                // extKeyUsage: serverAuth.
                DER.sequence([DER.oid("2.5.29.37"), DER.octetString(DER.sequence([DER.oid("1.3.6.1.5.5.7.3.1")]))]),
            ])),
        ])
        let signature = try sign(Data(tbs))
        return Data(DER.sequence([tbs, ecdsaWithSHA256, DER.bitString(Array(signature))]))
    }

    /// The GeneralName of a host: an iPAddress for an address, else a dNSName.
    static func alternativeName(_ host: String) -> [UInt8] {
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if let address = IPAddress(bare) { return DER.tlv(0x87, address.bytes) }
        return DER.tlv(0x82, Array(host.utf8))
    }
}

/// The few DER encodings a certificate needs.
enum DER {
    static func length(_ count: Int) -> [UInt8] {
        if count < 0x80 { return [UInt8(count)] }
        var bytes: [UInt8] = []
        var rest = count
        while rest > 0 {
            bytes.insert(UInt8(rest & 0xff), at: 0)
            rest >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] { [tag] + length(content.count) + content }
    static func sequence(_ parts: [[UInt8]]) -> [UInt8] { tlv(0x30, parts.flatMap { $0 }) }
    static func set(_ parts: [[UInt8]]) -> [UInt8] { tlv(0x31, parts.flatMap { $0 }) }
    static func explicit(_ number: UInt8, _ content: [UInt8]) -> [UInt8] { tlv(0xa0 | number, content) }
    static func boolean(_ value: Bool) -> [UInt8] { tlv(0x01, [value ? 0xff : 0x00]) }
    static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x04, bytes) }
    static func utf8(_ text: String) -> [UInt8] { tlv(0x0c, Array(text.utf8)) }
    static func bitString(_ bytes: [UInt8]) -> [UInt8] { bits(bytes, unused: 0) }
    static func bits(_ bytes: [UInt8], unused: UInt8) -> [UInt8] { tlv(0x03, [unused] + bytes) }

    /// A non-negative INTEGER of big-endian magnitude `bytes`.
    static func integer(_ bytes: [UInt8]) -> [UInt8] {
        var magnitude = Array(bytes.drop { $0 == 0 })
        if magnitude.isEmpty { magnitude = [0] }
        if magnitude[0] & 0x80 != 0 { magnitude.insert(0, at: 0) }
        return tlv(0x02, magnitude)
    }

    static func oid(_ dotted: String) -> [UInt8] {
        let arcs = dotted.split(separator: ".").compactMap { UInt64($0) }
        var body: [UInt8] = [UInt8(arcs[0] * 40 + arcs[1])]
        for arc in arcs.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(arc & 0x7f)]
            var rest = arc >> 7
            while rest > 0 {
                chunk.insert(UInt8(rest & 0x7f) | 0x80, at: 0)
                rest >>= 7
            }
            body += chunk
        }
        return tlv(0x06, body)
    }

    /// UTCTime through 2049, GeneralizedTime after, as RFC 5280 asks.
    static func time(_ date: Date) -> [UInt8] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = parts.year ?? 1970
        let rest = [parts.month, parts.day, parts.hour, parts.minute, parts.second]
            .map { String(format: "%02d", $0 ?? 0) }.joined()
        if year < 2050 { return tlv(0x17, Array((String(format: "%02d", year % 100) + rest + "Z").utf8)) }
        return tlv(0x18, Array((String(format: "%04d", year) + rest + "Z").utf8))
    }
}
