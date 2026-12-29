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

extension PluginField {
    /// A value of `taskInfo` in words.
    func text(_ value: JSONValue) -> String {
        guard let number = value.numberValue, number.isFinite else { return value.boolValue.map { $0 ? L("Yes") : L("No") } ?? value.displayString }
        switch format {
        case "bytes": return Bytes.string(Int64(clamping: Int(number.rounded())))
        case "rate": return Bytes.rate(Int(number.rounded()))
        case "ratio": return number.formatted(.number.precision(.fractionLength(2)))
        default: return value.displayString
        }
    }
}
