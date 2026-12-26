#if canImport(CommonCrypto)
import CommonCrypto
import CryptoKit
#else
import Crypto
import CryptoExtras
#endif
import DMCore
import Foundation

/// Hashes, HMAC and AES for programs, with the processor's instructions for them: `crypto` in Wasm/wit/indium.wit, and what
/// crypto.subtle of the scripts is made of. All of it is computed at once.
package enum ProgramCrypto {
    package static let methods: Set<String> = ["crypto.digest", "crypto.hmac", "crypto.encrypt", "crypto.decrypt"]

    /// - Parameter data: what the interface calls `data`; the other bytes are base64 in `params`.
    package static func run(_ method: String, _ params: JSHostValue, _ data: Data) throws -> Data {
        switch method {
        case "crypto.digest": return try digest(params["hash"]?.stringValue, data)
        case "crypto.hmac": return try hmac(params["hash"]?.stringValue, SymmetricKey(data: bytes(params["key"])), data)
        case "crypto.encrypt": return try cipher(params["cipher"] ?? .null, data, encrypts: true)
        case "crypto.decrypt": return try cipher(params["cipher"] ?? .null, data, encrypts: false)
        default: throw JSHostError.typeError("there is no \(method)")
        }
    }

    private static func bytes(_ value: JSHostValue?) throws -> Data {
        guard let value, !value.isNull else { return Data() }
        guard let data = value.stringValue.flatMap({ Data(base64Encoded: $0) }) else { throw JSHostError.typeError("bytes are base64") }
        return data
    }

    private static func digest(_ hash: String?, _ data: Data) throws -> Data {
        switch hash {
        case "SHA-1": return Data(Insecure.SHA1.hash(data: data))
        case "SHA-256": return Data(SHA256.hash(data: data))
        case "SHA-384": return Data(SHA384.hash(data: data))
        case "SHA-512": return Data(SHA512.hash(data: data))
        default: throw unknown
        }
    }

    private static func hmac(_ hash: String?, _ key: SymmetricKey, _ data: Data) throws -> Data {
        switch hash {
        case "SHA-1": return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: key))
        case "SHA-256": return Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
        case "SHA-384": return Data(HMAC<SHA384>.authenticationCode(for: data, using: key))
        case "SHA-512": return Data(HMAC<SHA512>.authenticationCode(for: data, using: key))
        default: throw unknown
        }
    }

    private static var unknown: JSHostError { JSHostError("NotSupportedError", "Unrecognized algorithm name") }
    private static func failed(_ why: String) -> JSHostError { JSHostError("OperationError", why) }

    private static func cipher(_ cipher: JSHostValue, _ data: Data, encrypts: Bool) throws -> Data {
        let key = try bytes(cipher["key"]), iv = try bytes(cipher["iv"])
        guard [16, 24, 32].contains(key.count) else { throw JSHostError("DataError", "An AES key has 16, 24 or 32 bytes") }
        switch cipher["name"]?.stringValue {
        case "AES-CBC":
            guard iv.count == 16 else { throw failed("The iv of AES-CBC has 16 bytes") }
            if encrypts {
                let left = 16 - data.count % 16
                return try cbc(data + Data(repeating: UInt8(left), count: left), key: key, iv: iv, encrypts: true)
            }
            guard data.count >= 16, data.count % 16 == 0 else { throw failed("Not whole blocks") }
            let plain = try cbc(data, key: key, iv: iv, encrypts: false), left = Int(plain.last!)
            guard (1...16).contains(left), plain.suffix(left).allSatisfy({ Int($0) == left }) else { throw failed("The padding is wrong") }
            return Data(plain.dropLast(left))
        case "AES-CTR":
            guard iv.count == 16 else { throw failed("The counter of AES-CTR has 16 bytes") }
            let length = cipher["counterLength"]?.intValue ?? 128
            guard (1...128).contains(length) else { throw failed("The counter's length is 1 to 128 bits") }
            return try ctr(data, key: key, counter: [UInt8](iv), length: length)
        case "AES-GCM":
            guard iv.count >= 12 else { throw JSHostError("NotSupportedError", "The iv of AES-GCM has 12 bytes or more") }
            let key = SymmetricKey(data: key), nonce = try AES.GCM.Nonce(data: iv), more = try bytes(cipher["additionalData"])
            if encrypts {
                let box = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: more)
                return box.ciphertext + box.tag
            }
            guard data.count >= 16, let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: data.dropLast(16), tag: data.suffix(16)),
                  let plain = try? AES.GCM.open(box, using: key, authenticating: more) else { throw failed("The tag is wrong") }
            return plain
        default: throw unknown
        }
    }

    /// Only the last `length` bits of the counter count, and go on from 0 behind their end. CommonCrypto counts with 64 of them, so
    /// there, too, the stream is made in two parts.
    private static func ctr(_ data: Data, key: Data, counter: [UInt8], length: Int) throws -> Data {
        /// The bits of byte `i` among the last `bits`.
        func mask(_ i: Int, _ bits: Int) -> UInt8 { UInt8((1 << min(8, max(0, bits - (15 - i) * 8))) - 1) }
        let blocks = (data.count + 15) / 16, low = (0..<16).map { mask($0, min(length, 64)) }
        guard length >= 60 || blocks <= 1 << length else { throw failed("More data than the counter has numbers") }
        // How many blocks there are up to the end of the low bits.
        let left = (8..<16).reduce(UInt64(0)) { $0 << 8 | UInt64(~counter[$1] & low[$1]) }
        guard blocks > 0, UInt64(blocks - 1) > left else { return try ctr(data, key: key, counter: Data(counter)) }
        var next = (0..<16).map { counter[$0] & ~low[$0] }
        for i in (0..<8).reversed() where length > 64 {
            let mask = mask(i, length), value = (next[i] & mask) &+ 1 & mask
            next[i] = next[i] & ~mask | value
            if value != 0 { break }
        }
        let first = (Int(left) + 1) * 16
        return try ctr(data.prefix(first), key: key, counter: Data(counter)) + ctr(data.dropFirst(first), key: key, counter: Data(next))
    }

    #if canImport(CommonCrypto)
    private static func cbc(_ data: Data, key: Data, iv: Data, encrypts: Bool) throws -> Data {
        try crypt(data, key: key, iv: iv, mode: CCMode(kCCModeCBC), encrypts ? kCCEncrypt : kCCDecrypt)
    }

    private static func ctr(_ data: Data, key: Data, counter: Data) throws -> Data {
        try crypt(data, key: key, iv: counter, mode: CCMode(kCCModeCTR), kCCEncrypt)
    }

    /// As many bytes as there are; for CBC whole blocks.
    private static func crypt(_ data: Data, key: Data, iv: Data, mode: CCMode, _ operation: Int) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var cryptor: CCCryptorRef?
        let made = key.withUnsafeBytes { key in
            iv.withUnsafeBytes { iv in
                CCCryptorCreateWithMode(CCOperation(operation), mode, CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding), iv.baseAddress, key.baseAddress, key.count,
                                        nil, 0, 0, mode == CCMode(kCCModeCTR) ? CCModeOptions(kCCModeOptionCTR_BE) : 0, &cryptor)
            }
        }
        defer { CCCryptorRelease(cryptor) }
        var out = Data(count: data.count), moved = 0
        let status = made != kCCSuccess ? made : out.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { CCCryptorUpdate(cryptor, $0.baseAddress, $0.count, out.baseAddress, out.count, &moved) }
        }
        guard status == kCCSuccess, moved == data.count else { throw failed("AES failed (\(status))") }
        return out
    }
    #else
    private static func cbc(_ data: Data, key: Data, iv: Data, encrypts: Bool) throws -> Data {
        let key = SymmetricKey(data: key), iv = try AES._CBC.IV(ivBytes: iv)
        return try encrypts ? AES._CBC.encrypt(data, using: key, iv: iv, noPadding: true) : AES._CBC.decrypt(data, using: key, iv: iv, noPadding: true)
    }

    private static func ctr(_ data: Data, key: Data, counter: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        return try AES._CTR.encrypt(data, using: SymmetricKey(data: key), nonce: AES._CTR.Nonce(nonceBytes: counter))
    }
    #endif
}
