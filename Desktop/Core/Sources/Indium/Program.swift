import CIndiumDesktop
import DMCore
import DMLinux
#if canImport(DMMedia)
import DMMedia
#endif
#if canImport(DMWasm)
import DMWasm
#endif
import Foundation

/// Indium.exe. The first thread is Swift's main thread, with all of the app; the screens have a thread of their own, in Java.
/// (Packaged for Windows this is indium_app.dll, which Indium.exe loads into itself once Microsoft's runtime is there: Windows/starter/Indium.c.)
///
///     Indium.exe               the program
///     app/files/               texts, scripts, plug-ins, licences (`Bundle.app`)
///     app/lib/*.jar            the screens
///     app/native/              what is not Java's in them
///     app/portable             this copy keeps all that is its own beside itself, in Data/ (Windows/scripts/package.ps1)
///     runtime/                 Java
@main
enum Program {
    static func main() {
        #if canImport(DMMedia)
        // Not the app, but a trial of the video hardware for it (`FFmpeg.guardVideo`).
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == FFmpeg.trial { FFmpeg.tryVideo(CommandLine.arguments[2]) }
        #endif
        let program = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        // As it is called may be a name in the path.
        let folder = (Bundle.main.executableURL ?? program).deletingLastPathComponent()
        let surroundings = ProcessInfo.processInfo.environment
        func place(_ variable: String, _ path: String) -> URL {
            // While it is worked on, the parts are elsewhere.
            surroundings[variable].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? folder.appendingPathComponent(path, isDirectory: true)
        }
        let screens = Java(home: place("INDIUM_JAVA", "runtime"), libraries: place("INDIUM_SCREENS", "app/lib"), natives: place("INDIUM_NATIVE", "app/native"),
                              mainClass: surroundings["INDIUM_MAIN"] ?? "org/hujk/indium/MainKt")
        let own = surroundings["INDIUM_HOME"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? (FileManager.default.fileExists(atPath: folder.appendingPathComponent("app/portable").path) ? folder.appendingPathComponent("Data", isDirectory: true) : nil)
        // The one that runs opens it. One with files of its own is another program.
        let opens = CommandLine.arguments.dropFirst().map { strdup($0) }
        let name = own.map { $0.path.utf8.reduce(5381) { ($0 &* 33) ^ Int($1) } }.map { "\($0)" } ?? "app"
        guard opens.map({ UnsafePointer($0) }).withUnsafeBufferPointer({ indium_first(name, $0.baseAddress, Int32($0.count)) }) else { exit(0) }
        // A computer lets a program make code: plug-ins run as such (the iPhone interprets them).
        #if canImport(DMWasm)
        WasmEngine.translate()
        #endif
        LinuxBackend.translates = true
        let log = MainActor.assumeIsolated {
            let files = place("INDIUM_FILES", "app/files")
            #if os(Linux)
            let places = DesktopPlatform.Places(resources: files, own: own, webProcess: place("INDIUM_WEB_PROCESS", "app/web-process"))
            #else
            let places = DesktopPlatform.Places(resources: files, own: own, program: place("INDIUM_LIBRARIES", ""))
            #endif
            Bridge.begin(places, opening: Array(CommandLine.arguments.dropFirst()))
            return Bridge.shared.model.layout.supportRoot.appendingPathComponent("Log", isDirectory: true)
        }
        screens.start(log: log) { failure in
            // It ends by itself only when something is wrong; else `Bridge.end` ends all.
            MainActor.assumeIsolated { Bridge.shared.end(failure) }
        }
        RunLoop.main.run()
    }
}
