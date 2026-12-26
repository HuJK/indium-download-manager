import Foundation

extension Bundle {
    /// The app's own files, and its texts. Set once, before anything else, where the system has no such folder for a program
    /// (Android: they are in the package file, and the app unpacks them).
    public nonisolated(unsafe) static var app = Bundle.main
}

extension Locale {
    /// The languages the user reads, best first. Set together with `Bundle.app`, where Foundation cannot tell.
    public nonisolated(unsafe) static var appLanguages = Locale.preferredLanguages
}

/// A text the user sees, written in English in the code. The English is the key: `L("Install \(name)")` looks up
/// "Install %@" in the app's string table, the same as SwiftUI does with the literals it is given. Where there is
/// no table (tests, tools, other platforms for now) the English itself is shown. `scripts/check-localization.py`
/// finds the keys by reading the code, so a literal must be written inside the `L(...)`.
///
/// The code is plain ASCII: curly quotes and the like are in the table's own English.
///
/// The same English may need other words elsewhere: what follows `||` tells the translators which one it is
/// and is never shown ("Firewall||settings": the row in the settings; "Firewall": the feature).
public struct LocalText: ExpressibleByStringInterpolation, Sendable {
    enum Argument: Sendable {
        case text(String)
        case count(Int64)
    }

    var key: String
    var arguments: [Argument]

    public init(stringLiteral value: String) {
        key = value
        arguments = []
    }

    public init(stringInterpolation: StringInterpolation) {
        // Without arguments nothing is formatted, so a "%" is only a "%".
        arguments = stringInterpolation.arguments
        key = arguments.isEmpty ? stringInterpolation.plain : stringInterpolation.format
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var plain = ""
        var format = ""
        var arguments: [Argument] = []

        public init(literalCapacity: Int, interpolationCount: Int) {}

        public mutating func appendLiteral(_ literal: String) {
            plain += literal
            format += literal.replacingOccurrences(of: "%", with: "%%")
        }

        /// How many: the translation may depend on it ("1 task", "2 tasks"). `\(count: n)` is "%lld".
        public mutating func appendInterpolation(count value: some BinaryInteger) {
            format += "%lld"
            arguments.append(.count(Int64(clamping: value)))
        }

        /// Everything else is "%@", numbers too (a port, a status code).
        public mutating func appendInterpolation(_ value: some CustomStringConvertible) {
            format += "%@"
            arguments.append(.text(value.description))
        }

        @_disfavoredOverload
        public mutating func appendInterpolation(_ value: any Error) {
            appendInterpolation("\(value)" as String)
        }
    }

    /// The text in the app's language.
    var string: String {
        let format = Bundle.app.localizedString(forKey: key, value: Self.original(of: key), table: nil)
        guard !arguments.isEmpty else { return format }
        #if canImport(Darwin)
        // Only the system's formatting knows the plural forms of the string catalog.
        return String(format: format, arguments: arguments.map { argument -> CVarArg in
            switch argument {
            case .text(let text): return text
            case .count(let count): return count
            }
        })
        #else
        return Self.fill(format, arguments)
        #endif
    }

    static func original(of key: String) -> String {
        key.range(of: "||").map { String(key[..<$0.lowerBound]) } ?? key
    }

    /// `%@`, `%lld`, `%2$@` and `%%`, without the system's formatting.
    static func fill(_ format: String, _ arguments: [Argument]) -> String {
        var out = "", rest = Substring(format), next = 0
        while let percent = rest.firstIndex(of: "%") {
            out += rest[..<percent]
            rest = rest[rest.index(after: percent)...]
            if rest.first == "%" {
                out += "%"
                rest = rest.dropFirst()
                continue
            }
            var index = next
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            if !digits.isEmpty, rest.dropFirst(digits.count).first == "$", let position = Int(digits) {
                index = position - 1
                rest = rest.dropFirst(digits.count + 1)
            } else {
                next += 1
            }
            guard let kind = ["@", "lld"].first(where: { rest.hasPrefix($0) }), arguments.indices.contains(index) else {
                out += "%"
                continue
            }
            rest = rest.dropFirst(kind.count)
            switch arguments[index] {
            case .text(let text): out += text
            case .count(let count): out += String(count)
            }
        }
        return out + rest
    }
}

/// The text in the app's language, for everything that is a `String` and not a SwiftUI literal.
public func L(_ text: LocalText) -> String { text.string }

extension Sequence where Element: StringProtocol {
    /// "a, b, c", with the separator of the language.
    public func joinedAsList() -> String { joined(separator: L(", ")) }
}
