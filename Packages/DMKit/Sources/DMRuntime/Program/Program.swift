import DMCore
import Foundation

/// A running program of a plug-in, whatever it is written in: a script in QuickJS, a WebAssembly component, a container
/// in the Linux environment. The app calls its methods and it calls the app's (`ProgramCalls`); both are defined once, in
/// Wasm/wit/indium.wit, and here a method is its name ("engine.start") with its arguments as JSON.
///
/// Two engines run programs: `PluginTaskEngine` one for each task, `PluginDaemonEngine` one for the whole plug-in.
@MainActor
package protocol Program: AnyObject {
    /// Calls a method. They reach the program in the order of the calls, those from before it was ready too.
    /// - Parameter patience: how long it may take; nil: as long as it works.
    /// - Returns: what ends the wait for the answer. The program goes on.
    @discardableResult
    func call(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval?,
              _ done: @escaping @MainActor (Result<JSHostValue, Error>) -> Void) -> @MainActor () -> Void
    /// A daemon is to work for a task: its folder has to be there for the program. What `engine.start` says of that.
    func take(_ task: UUID, folder: URL, rules: [FirewallRules]?) async throws -> [String: JSHostValue]
    func letGo(_ task: UUID)
    /// The app gave the folder of such a task another place; the program goes on in it.
    func moved(_ task: UUID, to folder: URL)
    /// The user changed the plug-in's firewall.
    func firewallChanged(_ plugin: InstalledPlugin)
    /// What the user set, now and whenever it changes: always before the program is told with `engine.settings`. For an environment
    /// that shows it to its programs in a way of their own besides; the others leave this out.
    func settingsChanged(_ settings: [String: JSONValue])
    /// Shows the folder of a handle at a path of the program's own, `/mnt/<id>`, for the file functions it has itself: the path.
    /// An environment that has a better way for it (Linux: mount(2)), or no files, leaves this out.
    func mount(_ id: String, _ folder: URL, writable: Bool) async throws -> String
    /// The handle is gone: so is what the environment shows of it, whoever mounted it.
    func unmount(_ id: String)
    /// Once the program sees what was done to its folders so far. An environment where it does at once leaves this out.
    func foldersAreSeen() async
    /// Ends it, after `grace` seconds in which what it was told still reaches it.
    func end(after grace: TimeInterval)
    /// Once it was told to end: comes back when it does nothing in its task's folder any more. An environment whose programs have
    /// no folder of one task leaves this out.
    func gone() async
}

extension Program {
    package func call(_ method: String, _ params: [String: JSHostValue], patience: TimeInterval) async throws -> JSHostValue {
        try await withCheckedThrowingContinuation { continuation in call(method, params, patience: patience) { continuation.resume(with: $0) } }
    }
    package func letGo(_ task: UUID) {}
    package func settingsChanged(_ settings: [String: JSONValue]) {}
    package func mount(_ id: String, _ folder: URL, writable: Bool) async throws -> String {
        throw JSHostError("NotSupportedError", "there is nothing to mount it in here")
    }
    package func unmount(_ id: String) {}
    package func foldersAreSeen() async {}
    package func gone() async {}
    package func moved(_ task: UUID, to folder: URL) {}
    package func firewallChanged(_ plugin: InstalledPlugin) {}
}

/// What it takes to start a program.
@MainActor
package struct ProgramSetup {
    package var context: PluginScriptContext
    package var area: PluginArea
    /// For its thread, and the log.
    package var name: String
    package var calls: ProgramCalls
    /// The one task it is for, and its folder; nil: a daemon, or it is only asked `engine.add`.
    package var folder: URL?
    package var isDaemon = false
    /// The one that worked in this folder before and was told to end: this one begins when it is gone.
    package var previous: (any Program)?
    /// How it connects when it does not say: as the user said for the link it is asked about.
    package var connection = ConnectionOptions()
    /// For one event of a script.
    package var timeout: TimeInterval
    /// It is over, and nobody ended it.
    package var ended: @MainActor (Error?) -> Void = { _ in }

    package init(context: PluginScriptContext, area: PluginArea, name: String, calls: ProgramCalls, timeout: TimeInterval) {
        self.context = context
        self.area = area
        self.name = name
        self.calls = calls
        self.timeout = timeout
    }
}

/// Something that comes to pass once, and those who wait for it.
package final class Event: @unchecked Sendable {
    private let lock = NSLock()
    private var isPast = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    package init() {}

    package func happened() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isPast = true
            defer { waiting = [] }
            return waiting
        }
        all.forEach { $0.resume() }
    }

    package func wait() async {
        await withCheckedContinuation { continuation in
            let isPast = lock.withLock { () -> Bool in
                if !self.isPast { waiting.append(continuation) }
                return self.isPast
            }
            if isPast { continuation.resume() }
        }
    }
}

/// Where programs run: what `env` in the manifest names.
public struct ProgramEnvironment: Sendable {
    package let start: @MainActor @Sendable (ProgramSetup) -> any Program

    package init(start: @escaping @MainActor @Sendable (ProgramSetup) -> any Program) { self.start = start }

    /// "js": QuickJS.
    public static let script = ProgramEnvironment { ScriptProgram($0) }
}
