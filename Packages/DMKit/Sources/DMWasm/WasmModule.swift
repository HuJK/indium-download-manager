import CIndiumWasm
import DMCore
import DMRuntime
import Foundation

/// How programs run.
public enum WasmEngine {
    /// As code of this computer, many times as fast as interpreted: for an app that may make code while it runs, before its
    /// first program. iOS lets no app do so.
    public static func translate() { indium_wasm_translate(true) }
}

/// A plug-in's WebAssembly component, read and compiled. Its programs share it.
final class WasmModule: @unchecked Sendable {
    let pointer: UnsafeRawPointer

    /// - Parameter cache: what was compiled is kept there; compiling takes a second or two for a large one.
    init(_ file: URL, cache: URL?) throws {
        var error: UnsafeMutablePointer<CChar>?
        guard let pointer = indium_wasm_load(file.path, cache?.path, &error) else {
            defer { free(error) }
            throw JSHostError("Error", error.map { String(cString: $0) } ?? "the component cannot be read")
        }
        self.pointer = pointer
    }

    deinit { indium_wasm_unload(pointer) }

    func has(_ method: String) -> Bool { indium_wasm_has(pointer, method) }

    /// `{ imports, exports }`: each method with `{ async, params, result }`, to be compared with what the app has.
    var functions: JSHostValue {
        guard let text = indium_wasm_describe(pointer) else { return .null }
        defer { free(text) }
        return (try? JSHostValue.parse(String(cString: text))) ?? .null
    }
}

/// The modules in use, by their files.
actor WasmModules {
    static let shared = WasmModules()
    private struct Key: Hashable {
        var path: String
        var changed: Date?
        var size: Int?
    }
    private struct Known { weak var module: WasmModule? }
    private var known: [Key: Known] = [:]
    private var loading: [Key: Task<WasmModule, Error>] = [:]

    /// - Parameter name: what the compiled one is kept under; an older one of the same name goes.
    func module(_ file: URL, name: String) async throws -> WasmModule {
        let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let key = Key(path: file.path, changed: values?.contentModificationDate, size: values?.fileSize)
        if let module = known[key]?.module { return module }
        if let task = loading[key] { return try await task.value }
        let stamp = "\(Int((key.changed?.timeIntervalSince1970 ?? 0) * 1000))-\(key.size ?? 0)"
        let task = Task.detached(priority: .userInitiated) {
            try CrashRecorder.run(RunLabel("wasm", plugin: name)) { try WasmModule(file, cache: Self.cache(name, stamp)) }
        }
        loading[key] = task
        defer { loading[key] = nil }
        let module = try await task.value
        known = known.filter { $0.value.module != nil }
        known[key] = Known(module: module)
        return module
    }

    private static func cache(_ name: String, _ stamp: String) -> URL? {
        guard let folder = CompiledPrograms.folder?.appendingPathComponent(CompiledPrograms.name(name)),
            (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent != "\(stamp).cwasm" {
            try? FileManager.default.removeItem(at: old)
        }
        return folder.appendingPathComponent("\(stamp).cwasm")
    }
}

/// What was compiled of the plug-ins' components: a folder for each.
public enum CompiledPrograms {
    static var folder: URL? {
        try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("IndiumWasm")
    }

    static func name(_ id: String) -> String { id.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-.".contains($0)) ? String($0) : "_" }.joined() }

    /// Lets go of what other plug-ins left.
    public static func keep(only plugins: [String]) { keep(only: plugins, in: folder) }

    static func keep(only plugins: [String], in folder: URL?) {
        guard let folder, let all = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        let names = Set(plugins.map(name))
        for old in all where !names.contains(old.lastPathComponent) { try? FileManager.default.removeItem(at: old) }
    }
}
