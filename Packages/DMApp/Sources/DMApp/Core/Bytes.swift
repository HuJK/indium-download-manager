import DMCore
import Foundation

/// File sizes for display: "0 KB" rather than ByteCountFormatter's "Zero KB".
enum Bytes {
    private static let formatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f
    }()

    static func string(_ count: Int64) -> String { formatter.string(fromByteCount: count) }

    static func rate(_ bytesPerSecond: Int) -> String { L("\(string(Int64(bytesPerSecond)))/s") }
}
