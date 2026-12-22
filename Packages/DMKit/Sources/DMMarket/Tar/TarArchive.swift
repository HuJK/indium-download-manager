import Foundation

/// Plugin bundles are uncompressed POSIX ustar archives holding only regular files and directories.
/// The writer is deterministic (sorted entries, mtime 0, uid/gid 0, fixed modes) so the same
/// plugin tree always produces the same SHA-256.
public enum TarArchive {
    public enum EntryKind: Hashable, Sendable {
        case file
        case directory
    }

    public struct Entry: Hashable, Sendable {
        /// Relative path with "/" separators and no trailing slash.
        public var path: String
        public var kind: EntryKind
        /// File contents; empty for directories.
        public var data: Data
        /// Written as mode 0755 instead of 0644.
        public var executable: Bool

        public init(path: String, kind: EntryKind, data: Data = Data(), executable: Bool = false) {
            self.path = path
            self.kind = kind
            self.data = data
            self.executable = executable
        }

        public static func file(_ path: String, _ data: Data, executable: Bool = false) -> Entry {
            Entry(path: path, kind: .file, data: data, executable: executable)
        }

        public static func directory(_ path: String) -> Entry {
            Entry(path: path, kind: .directory)
        }
    }

    /// Caps applied by the reader. An uncompressed archive never expands beyond its own size,
    /// so the archive size bounds the extracted size too.
    public struct Limits: Hashable, Sendable {
        public var maxArchiveSize: Int64
        public var maxEntries: Int

        public init(maxArchiveSize: Int64 = 64 << 20, maxEntries: Int = 10_000) {
            self.maxArchiveSize = maxArchiveSize
            self.maxEntries = maxEntries
        }

        public static let `default` = Limits()
        /// The most the app takes from any store; a store sets its own limit below it (`ListPolicy`).
        public static let app = Limits(maxArchiveSize: 256 << 20)
    }

    static let blockSize = 512
}

/// Field layout of a 512-byte ustar header.
struct TarHeader {
    static let typeFile = UInt8(ascii: "0")
    static let typeDirectory = UInt8(ascii: "5")

    var name: String
    var mode: Int
    var size: Int64
    var typeflag: UInt8
    var linkname = ""

    /// Encodes the header. Paths over 100 bytes are split into the ustar prefix and name fields.
    func encode() throws -> [UInt8] {
        let (prefix, shortName) = try Self.split(name)
        var block = [UInt8](repeating: 0, count: TarArchive.blockSize)
        Self.put(Array(shortName.utf8), into: &block, at: 0, width: 100)
        Self.put(Self.octal(Int64(mode), width: 8), into: &block, at: 100, width: 8)
        Self.put(Self.octal(0, width: 8), into: &block, at: 108, width: 8)    // uid
        Self.put(Self.octal(0, width: 8), into: &block, at: 116, width: 8)    // gid
        Self.put(Self.octal(size, width: 12), into: &block, at: 124, width: 12)
        Self.put(Self.octal(0, width: 12), into: &block, at: 136, width: 12)  // mtime
        block[156] = typeflag
        Self.put(Array(linkname.utf8), into: &block, at: 157, width: 100)
        Self.put(Array("ustar\0".utf8), into: &block, at: 257, width: 6)
        Self.put(Array("00".utf8), into: &block, at: 263, width: 2)
        Self.put(Array(prefix.utf8), into: &block, at: 345, width: 155)
        // The checksum is computed with its own field filled with spaces, then stored as "%06o\0 ".
        Self.put([UInt8](repeating: 0x20, count: 8), into: &block, at: 148, width: 8)
        let sum = block.reduce(0) { $0 + Int64($1) }
        Self.put(Self.octal(sum, width: 7) + [0x20], into: &block, at: 148, width: 8)
        return block
    }

    static func checksumMatches(_ block: ArraySlice<UInt8>) -> Bool {
        let base = block.startIndex
        guard let stored = parseOctal(block[(base + 148)..<(base + 156)]) else { return false }
        var unsigned: Int64 = 0
        var signed: Int64 = 0
        for (i, byte) in block.enumerated() {
            let value = (148..<156).contains(i) ? UInt8(0x20) : byte
            unsigned += Int64(value)
            signed += Int64(Int8(bitPattern: value))
        }
        return stored == unsigned || stored == signed
    }

    /// Parses a NUL/space terminated octal field. Base-256 (high bit set) is not supported.
    static func parseOctal(_ field: ArraySlice<UInt8>) -> Int64? {
        if let first = field.first, first & 0x80 != 0 { return nil }
        var value: Int64 = 0
        var sawDigit = false
        for byte in field {
            if byte == 0 || byte == 0x20 {
                if sawDigit { break } else { continue }
            }
            guard (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(byte) else { return nil }
            let (shifted, overflow) = value.multipliedReportingOverflow(by: 8)
            guard !overflow else { return nil }
            value = shifted + Int64(byte - UInt8(ascii: "0"))
            sawDigit = true
        }
        return sawDigit ? value : nil
    }

    /// Reads a NUL-terminated UTF-8 string field.
    static func string(_ field: ArraySlice<UInt8>) -> String? {
        let bytes = field.prefix { $0 != 0 }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Zero-padded octal digits followed by a NUL, filling `width` bytes.
    private static func octal(_ value: Int64, width: Int) -> [UInt8] {
        let digits = String(value, radix: 8)
        let padded = String(repeating: "0", count: max(0, width - 1 - digits.count)) + digits
        return Array(padded.utf8) + [0]
    }

    private static func put(_ bytes: [UInt8], into block: inout [UInt8], at offset: Int, width: Int) {
        for (i, byte) in bytes.prefix(width).enumerated() { block[offset + i] = byte }
    }

    private static func split(_ path: String) throws -> (prefix: String, name: String) {
        let bytes = Array(path.utf8)
        if bytes.count <= 100 { return ("", path) }
        // Split at a "/" so that the prefix fits 155 bytes and the remaining name fits 100.
        for (i, byte) in bytes.enumerated() where byte == UInt8(ascii: "/") {
            let nameCount = bytes.count - i - 1
            if i <= 155 && nameCount <= 100 && nameCount > 0 {
                let prefix = String(decoding: bytes[..<i], as: UTF8.self)
                let name = String(decoding: bytes[(i + 1)...], as: UTF8.self)
                return (prefix, name)
            }
        }
        throw MarketError.unsafePath("path too long for ustar: \(path)")
    }
}
