import CommonCrypto
import DMCore
import DMRuntime
import Foundation

/// The platform half of `builtin/hls` (plan section 11): CommonCrypto for AES-128, our TS demuxer
/// with AVAssetWriter for TS to MP4, AVFoundation for joining video and audio.
public struct AppleStreamTools: StreamMediaTools {
    public init() {}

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
        try await TransportStreamRemuxer.remux(input, to: output)
    }

    public func merge(video: URL, audio: URL, to output: URL) async throws {
        try await MediaMerger.merge(video: video, audio: audio, output: output, args: [], logger: { _, _ in })
    }
}

enum StreamToolError: Error, LocalizedError {
    case decrypt(Int)

    var errorDescription: String? {
        switch self {
        case .decrypt(let status): return "解密失敗（金鑰不對或檔案不完整，CommonCrypto \(status)）"
        }
    }
}
