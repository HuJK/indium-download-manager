// SPDX-License-Identifier: GPL-3.0-or-later
// Indium's addition to the proxy (not in iDroid's WebProxyServer).

import Compression
import Foundation
import zlib

/// The content codings the proxy can undo. A request through the proxy asks the server only for
/// these, so a response the app takes over can reach its sink as the file the server meant;
/// a response the page gets keeps its coding, which WebKit undoes itself.
public enum WebProxyContentCoding {
    static let decodable: Set<String> = ["gzip", "x-gzip", "deflate", "br"]

    /// `Accept-Encoding` with only the codings the proxy undoes; nil when none is left (identity).
    public static func acceptable(_ value: String) -> String? {
        let kept = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { item in
            let name = item.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return decodable.contains(name) || name == "identity"
        }
        return kept.isEmpty ? nil : kept.joined(separator: ", ")
    }

    /// A response's codings in the order they were applied; empty for identity.
    public static func codings(_ fields: [WebProxyHead.Field]) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame }
            .flatMap { $0.value.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }
    }

    /// Whether the proxy can hand a response's body on decoded: no coding, or one it undoes.
    public static func canDecode(_ fields: [WebProxyHead.Field]) -> Bool {
        let all = codings(fields)
        return all.isEmpty || (all.count == 1 && decodable.contains(all[0]))
    }
}

/// Undoes one content coding (`gzip`, `deflate`, `br`) as the body arrives: zlib for the first
/// two, which says where the compressed data ends (a gzip body may hold several members), and
/// the Compression framework for Brotli.
final class WebProxyContentDecoder {
    enum Failure: Error { case corrupt }

    private enum Format { case gzip, deflate, brotli }

    private let format: Format
    private var zlib = z_stream()
    private var brotli = compression_stream(dst_ptr: WebProxyContentDecoder.scratch, dst_size: 0,
                                            src_ptr: UnsafePointer(WebProxyContentDecoder.scratch), src_size: 0, state: nil)
    private var open = false
    private var ended = false
    /// gzip: a member ended; another may follow.
    private var between = false
    private var pending = Data()

    init?(_ coding: String) {
        switch coding.lowercased() {
        case "gzip", "x-gzip": format = .gzip
        case "deflate": format = .deflate
        case "br": format = .brotli
        default: return nil
        }
    }

    deinit {
        guard open else { return }
        if format == .brotli { compression_stream_destroy(&brotli) } else { inflateEnd(&zlib) }
    }

    /// The decoded bytes of the next part of the body.
    func feed(_ data: Data) throws -> Data {
        pending.append(data)
        return try drain(finishing: false)
    }

    /// The rest, once the body ended.
    func finish() throws -> Data {
        let out = try drain(finishing: true)
        // The data stopped short of its end (an empty body is no file either way).
        if !ended, open || !pending.isEmpty { throw Failure.corrupt }
        return out
    }

    private func drain(finishing: Bool) throws -> Data {
        if ended {
            pending.removeAll()
            return Data()
        }
        if format == .brotli { return try decodeBrotli(finishing: finishing) }
        var out = Data()
        while !pending.isEmpty {
            if between {
                // Another member, or the end (what else follows is left out, as browsers do).
                guard pending.first == 0x1f else {
                    ended = true
                    pending.removeAll()
                    return out
                }
                between = false
            }
            if !open {
                guard let bits = try windowBits() else { return out }
                guard inflateInit2_(&zlib, bits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                    throw Failure.corrupt
                }
                open = true
            }
            let (decoded, memberEnded) = try inflateSome()
            out.append(decoded)
            guard memberEnded else { return out }
            inflateEnd(&zlib)
            open = false
            if format == .gzip {
                between = true
            } else {
                ended = true
                pending.removeAll()
            }
        }
        if finishing, between { ended = true }
        return out
    }

    /// zlib's window bits for what starts the data; nil until enough of it arrived.
    private func windowBits() throws -> Int32? {
        if format == .gzip { return 15 + 16 }
        guard pending.count >= 2 else { return nil }
        // A zlib wrapper (RFC 1950); some servers send bare deflate data instead.
        let first = pending[pending.startIndex], second = pending[pending.startIndex + 1]
        let wrapped = first & 0x0f == 8 && (Int(first) << 8 | Int(second)) % 31 == 0
        return wrapped ? 15 : -15
    }

    /// Inflates what is pending; true once the member ended (what follows stays pending).
    private func inflateSome() throws -> (Data, Bool) {
        var out = Data()
        let size = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        let input = pending
        var memberEnded = false
        let left: Int = try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            zlib.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            zlib.avail_in = uInt(raw.count)
            repeat {
                zlib.next_out = buffer
                zlib.avail_out = uInt(size)
                let status = inflate(&zlib, Z_NO_FLUSH)
                out.append(buffer, count: size - Int(zlib.avail_out))
                switch status {
                case Z_STREAM_END: memberEnded = true
                case Z_OK: break
                case Z_BUF_ERROR where zlib.avail_in == 0: break // needs more input
                default: throw Failure.corrupt
                }
            } while !memberEnded && (zlib.avail_in > 0 || zlib.avail_out == 0)
            return Int(zlib.avail_in)
        }
        pending = Data(input.suffix(left))
        return (out, memberEnded)
    }

    private func decodeBrotli(finishing: Bool) throws -> Data {
        if !open {
            guard compression_stream_init(&brotli, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else {
                throw Failure.corrupt
            }
            open = true
        }
        var out = Data()
        let size = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        let input = pending
        pending.removeAll()
        try input.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            brotli.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(Self.scratch)
            brotli.src_size = raw.count
            let flags = finishing ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            while true {
                brotli.dst_ptr = buffer
                brotli.dst_size = size
                let before = brotli.src_size
                let status = compression_stream_process(&brotli, flags)
                let produced = size - brotli.dst_size
                out.append(buffer, count: produced)
                switch status {
                case COMPRESSION_STATUS_END:
                    ended = true
                    return
                case COMPRESSION_STATUS_OK:
                    // More input to take, or output that did not fit yet.
                    if brotli.dst_size > 0, brotli.src_size == 0 || (brotli.src_size == before && produced == 0) {
                        if finishing { throw Failure.corrupt } // the data stopped short
                        return
                    }
                default:
                    throw Failure.corrupt
                }
            }
        }
        if ended {
            compression_stream_destroy(&brotli)
            open = false
        }
        return out
    }

    private static let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
}
