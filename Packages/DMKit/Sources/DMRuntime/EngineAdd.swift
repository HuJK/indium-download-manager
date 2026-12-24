import DMCore
import Foundation

/// `add`: a plugin's engine is asked about an address, or a file the user picked, before there is a task. The same
/// message everywhere: `indium.engine.onAdd(request, options)` in a script, `{ type: "call", method: "add", params: {
/// request, options } }` for a module and for a daemon in Linux.
package enum EngineAdd {
    /// The user waits as long as they like, and so may the program.
    package static let patience: TimeInterval = 24 * 3600

    /// The two arguments.
    @MainActor
    package static func params(_ offer: EngineOffer, _ seat: ProgramSeat?) -> [String: JSHostValue] {
        var request: [String: JSHostValue] = [:]
        if let file = offer.file {
            request["file"] = seat?.give(file) ?? .null
        } else {
            request = EngineOps.json(offer.request).objectValue ?? [:]
        }
        request["name"] = offer.name.map { .string($0) }
        request["size"] = offer.size.map { .number(Double($0)) }
        return ["request": .object(request), "options": .object(offer.options.compactMapValues { JSHostValue(json: $0) })]
    }

    /// Asks a daemon, which goes on whatever becomes of the question: whoever cancelled does not wait for its answer any more.
    /// - Parameter ask: sends it, and gives back what ends the wait.
    @MainActor
    package static func wait(_ ask: @MainActor (@escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void) async throws -> JSHostValue {
        let leaving = Leaving()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in leaving.leave = ask { continuation.resume(with: $0) } }
        } onCancel: {
            Task { @MainActor in leaving.leave?() }
        }
    }

    @MainActor private final class Leaving { var leave: (@MainActor () -> Void)? }

    package static func script(_ params: [String: JSHostValue]) -> String {
        "__indium_add(\((params["request"] ?? .null).jsonString), \((params["options"] ?? .null).jsonString))"
    }

    package static func answer(_ value: JSHostValue, to offer: EngineOffer, of plugin: InstalledPlugin) throws -> EngineAnswer? {
        do {
            return try EngineAnswer(json: value.decode(JSONValue.self), to: offer, plugin: plugin)
        } catch let error as SubtaskError {
            throw UserFacingError(error.localizedDescription)
        }
    }
}
