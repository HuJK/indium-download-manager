import Foundation

/// Minimal "--name value" / "--name=value" parser. Repeated options keep every value.
struct Arguments {
    struct UsageError: Error, CustomStringConvertible {
        var description: String
    }

    private(set) var positionals: [String] = []
    private var options: [String: [String]] = [:]
    private var flags: Set<String> = []

    /// - Parameter flags: option names that take no value.
    init(_ arguments: [String], flags allowedFlags: Set<String> = []) throws {
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            guard argument.hasPrefix("--"), argument.count > 2 else {
                positionals.append(argument)
                continue
            }
            let body = String(argument.dropFirst(2))
            if let equals = body.firstIndex(of: "=") {
                options[String(body[..<equals]), default: []].append(String(body[body.index(after: equals)...]))
            } else if allowedFlags.contains(body) {
                flags.insert(body)
            } else if let value = iterator.next() {
                options[body, default: []].append(value)
            } else {
                throw UsageError(description: "--\(body) needs a value")
            }
        }
    }

    func value(_ name: String) -> String? { options[name]?.last }

    func values(_ name: String) -> [String] { options[name] ?? [] }

    func flag(_ name: String) -> Bool { flags.contains(name) }

    func required(_ name: String) throws -> String {
        guard let value = value(name) else { throw UsageError(description: "missing --\(name)") }
        return value
    }

    func positional(_ index: Int, _ what: String) throws -> String {
        guard index < positionals.count else { throw UsageError(description: "missing \(what)") }
        return positionals[index]
    }

    func integer(_ name: String, default defaultValue: Int? = nil) throws -> Int {
        guard let string = value(name) else {
            if let defaultValue { return defaultValue }
            throw UsageError(description: "missing --\(name)")
        }
        guard let number = Int(string) else { throw UsageError(description: "--\(name) must be an integer") }
        return number
    }
}
