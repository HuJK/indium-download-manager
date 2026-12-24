import CommonCrypto
import DMCore
import DMRuntime
import Foundation

/// The platform half of `builtin/hls` (plan section 11): CommonCrypto for AES-128, the media core for TS to MP4 and
/// for joining video and audio.
public struct AppleStreamTools: StreamMediaTools {
    private let media: any MediaCore
    public init(media: any MediaCore) { self.media = media }

    public func decryptAES128CBC(_ data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else { throw StreamError.badKey }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                key.withUnsafeBytes { k in
                    iv.withUnsafeBytes { v in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                k.baseAddress, key.count, v.baseAddress, d.baseAddress, data.count,
                                o.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw StreamToolError.decrypt(Int(status)) }
        out.count = written
        return out
    }

    public func remuxTransportStream(_ input: URL, to output: URL) async throws {
        // Timed metadata and the like have no place in an MP4.
        try await media.join([MediaInput(input, ["v:0?", "a?"])], to: output, format: "mp4")
    }

    public func merge(video: URL, audio: URL, to output: URL) async throws {
        try await media.join([MediaInput(video, ["v:0"]), MediaInput(audio, ["a:0"])], to: output, format: "mp4")
    }
}

enum StreamToolError: Error, LocalizedError {
    case decrypt(Int)

    var errorDescription: String? {
        switch self {
        case .decrypt(let status): return L("Decryption failed (wrong key or incomplete file, CommonCrypto \(status))")
        }
    }
}
