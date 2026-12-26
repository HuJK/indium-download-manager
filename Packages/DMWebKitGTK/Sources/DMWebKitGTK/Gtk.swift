import CWebKitGTK
import CWebKitSupport
import Foundation

/// GTK's thread, which has the windows and WebKit. Swift's main actor is another one: what goes from one to the other arrives
/// in order, and the main actor never waits for GTK.
enum Gtk {
    private final class Work {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }

    /// Later, on GTK's thread, after all that was asked before.
    static func run(_ work: @escaping () -> Void) {
        g_idle_add_full(G_PRIORITY_DEFAULT, { data in
            Unmanaged<Work>.fromOpaque(data!).takeRetainedValue().run()
            return 0
        }, Unmanaged.passRetained(Work(work)).toOpaque(), nil)
    }

    /// Later, on the main actor.
    static func tell(_ work: @escaping @MainActor () -> Void) { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }

    /// GTK's thread waits for an answer: only where GTK itself wants one at once.
    static func ask<Value>(_ work: @escaping @MainActor () -> Value) -> Value {
        nonisolated(unsafe) var value: Value?
        DispatchQueue.main.sync { MainActor.assumeIsolated { value = work() } }
        return value!
    }

    // MARK: Calls that answer later

    private final class Answer {
        let take: (OpaquePointer?) -> Void
        init(_ take: @escaping (OpaquePointer?) -> Void) { self.take = take }
    }

    static let answered: GAsyncReadyCallback = { _, result, data in Unmanaged<Answer>.fromOpaque(data!).takeRetainedValue().take(result) }
    static func later(_ take: @escaping (OpaquePointer?) -> Void) -> gpointer { Unmanaged.passRetained(Answer(take)).toOpaque() }

    // MARK: Objects

    /// A signal's handler, whatever it takes.
    typealias Handler = @convention(c) () -> Void

    static func connect(_ object: UnsafeMutableRawPointer, _ signal: String, _ target: AnyObject, _ handler: @escaping Handler) {
        _ = indium_connect(object, signal, handler, Unmanaged.passUnretained(target).toOpaque())
    }

    static func unref(_ object: UnsafeMutableRawPointer) { g_object_unref(object) }

    static func string(_ text: UnsafePointer<CChar>?) -> String { text.map { String(cString: $0) } ?? "" }

    /// Texts and flags for the web process.
    static func values(_ parts: Value...) -> OpaquePointer? { Value.tuple(parts).variant }

    enum Value {
        case text(String), flag(Bool), number(Int64), tuple([Value]), list([Value], of: String)

        var variant: OpaquePointer? {
            switch self {
            case .text(let text): return g_variant_new_string(text.replacingOccurrences(of: "\0", with: ""))
            case .flag(let flag): return g_variant_new_boolean(flag ? 1 : 0)
            case .number(let number): return g_variant_new_int64(gint64(number))
            case .tuple(let parts):
                var made: [OpaquePointer?] = parts.map(\.variant)
                return g_variant_new_tuple(&made, gsize(made.count))
            case .list(let values, let type):
                var made: [OpaquePointer?] = values.map(\.variant)
                let kind = g_variant_type_new(type)
                defer { g_variant_type_free(kind) }
                return g_variant_new_array(kind, &made, gsize(made.count))
            }
        }
    }

    /// The parts of what the web process sent.
    struct Parts {
        let variant: OpaquePointer?

        private func child<Result>(_ index: Int, _ read: (OpaquePointer) -> Result) -> Result? {
            guard let variant, index < Int(g_variant_n_children(variant)), let part = g_variant_get_child_value(variant, gsize(index)) else { return nil }
            defer { g_variant_unref(part) }
            return read(part)
        }
        func text(_ index: Int) -> String { child(index) { Gtk.string(g_variant_get_string($0, nil)) } ?? "" }
        func flag(_ index: Int) -> Bool { child(index) { g_variant_get_boolean($0) != 0 } ?? false }
        func number(_ index: Int) -> Int64 { child(index) { Int64(g_variant_get_int64($0)) } ?? 0 }
    }
}
