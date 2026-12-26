import CIndiumDesktop
import DMCore
import DMLinux
#if canImport(DMWasm)
import DMWasm
#endif
import Foundation

/// Indium.exe. The first thread is Swift's main thread, with all of the app; the screens have a thread of their own, in Java.
///
///     Indium.exe               the program
///     app/files/               texts, scripts, plug-ins, licences (`Bundle.app`)
///     app/lib/*.jar            the screens
///     runtime/                 Java
@main
enum Program {
    static func main() {
        let program = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        // As it is called may be a name in the path.
        let folder = (Bundle.main.executableURL ?? program).deletingLastPathComponent()
        let surroundings = ProcessInfo.processInfo.environment
        func place(_ variable: String, _ path: String) -> URL {
            // While it is worked on, the parts are elsewhere.
            surroundings[variable].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? folder.appendingPathComponent(path, isDirectory: true)
        }
        let screens = Java(home: place("INDIUM_JAVA", "runtime"), libraries: place("INDIUM_SCREENS", "app/lib"),
                              mainClass: surroundings["INDIUM_MAIN"] ?? "org/hujk/indium/MainKt")
        // The one that runs opens it. One with files of its own (while it is worked on) is another program.
        let opens = CommandLine.arguments.dropFirst().map { strdup($0) }
        let name = surroundings["INDIUM_HOME"].map { $0.utf8.reduce(5381) { ($0 &* 33) ^ Int($1) } }.map { "\($0)" } ?? "app"
        guard opens.map({ UnsafePointer($0) }).withUnsafeBufferPointer({ indium_first(name, $0.baseAddress, Int32($0.count)) }) else { exit(0) }
        // A computer lets a program make code: plug-ins run as such (the iPhone interprets them).
        #if canImport(DMWasm)
        WasmEngine.translate()
        #endif
        LinuxBackend.translates = true
        MainActor.assumeIsolated {
            let files = place("INDIUM_FILES", "app/files"), own = surroundings["INDIUM_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            #if os(Linux)
            let places = DesktopPlatform.Places(resources: files, own: own, webProcess: place("INDIUM_WEB_PROCESS", "app/web-process"))
            #else
            let places = DesktopPlatform.Places(resources: files, own: own, program: place("INDIUM_LIBRARIES", ""))
            #endif
            Bridge.begin(places, opening: Array(CommandLine.arguments.dropFirst()))
        }
        screens.start { failure in
            // It ends by itself only when something is wrong; else `Bridge.end` ends all.
            MainActor.assumeIsolated { Bridge.shared.end(failure) }
        }
        RunLoop.main.run()
    }
}
