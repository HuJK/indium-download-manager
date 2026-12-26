import CIndiumAndroid
import DMCore
import Foundation

/// What Android's side of the app does for this one (`Core.call` in Kotlin). A name, and values as JSON both ways.
enum Kotlin: TopicScreens {
    static let pause = Duration.zero
    static func show(_ name: String, _ data: Data) { free(indium_call("show/" + name, String(decoding: data, as: UTF8.self))) }

    @discardableResult
    static func ask(_ name: String, _ values: [String: JSONValue] = [:]) -> JSONValue? {
        guard let json = try? JSONEncoder().encode(values), let answer = indium_call(name, String(decoding: json, as: UTF8.self)) else { return nil }
        defer { free(answer) }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(String(cString: answer).utf8))
    }

    /// The same for what takes a while: Kotlin answers later, with the number it was given.
    @MainActor
    static func wait(_ name: String, _ values: [String: JSONValue] = [:]) async -> JSONValue? {
        await withCheckedContinuation { reply in
            next += 1
            waiting[next] = reply
            ask(name, values.merging(["reply": .number(Double(next))]) { $1 })
        }
    }

    @MainActor private static var next = 0
    @MainActor private static var waiting: [Int: CheckedContinuation<JSONValue?, Never>] = [:]

    @MainActor
    static func answered(_ number: Int, _ value: JSONValue?) { waiting.removeValue(forKey: number)?.resume(returning: value) }

    static func log(_ text: String, error: Bool = false) { indium_log(error ? 6 : 4, text) }
}
