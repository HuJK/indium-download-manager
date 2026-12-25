import Foundation

/// The kinds of things the app has for a program, which works with them by a code. One rule for all, in every environment
/// (Wasm/wit/indium.wit): a handle is `{ kind, id, ... }`, and what can be done with it are the functions of the interface
/// with its kind's name, each with the `id` first. An environment that knows nothing else has all of it this way; what it
/// makes of a handle besides (an object, a folder of its file system) is its own, and may be left out.
public enum HandleKind: String, CaseIterable, Sendable {
    case page, tab, file, folder, task, subtask

    package var operations: [String] {
        switch self {
        case .page: ["navigate", "state", "back", "forward", "reload", "stop", "evaluate", "addScript", "record", "close"]
        case .tab: ["navigate", "state", "back", "forward", "reload", "stop", "evaluate", "activate", "requests", "close"]
        case .file: ["read", "save"]
        case .folder: ["info", "list", "read", "write", "make", "move", "remove"]
        case .task: ["add", "info", "pause", "resume"]
        case .subtask: ["pause", "resume", "remove"]
        }
    }

    package static let methods = allCases.flatMap { kind in kind.operations.map { "\(kind.rawValue).\($0)" } }

    /// A handle as programs are told of it. `rest`: what it was when it was given.
    public func handle(_ id: String, _ rest: [String: JSHostValue] = [:]) -> JSHostValue {
        .object(rest.merging(["kind": .string(rawValue), "id": .string(id)]) { $1 })
    }

    public func gone(_ why: String? = nil) -> JSHostError { JSHostError("InvalidStateError", why ?? "the \(rawValue) is gone") }
}
