import CIndiumDesktop
import DMCore
import Foundation

/// Java, in this process.
struct Java: Sendable {
    var home: URL
    var libraries: URL
    /// What is not Java's in them, if it is apart (App/build.gradle.kts).
    var natives: URL
    var mainClass: String

    /// Dropped files come in an event of AWT's, which it refuses to make where it is told that there is no screen. (On Linux it would go to X11
    /// for one, which not every desktop has: the screens tell it otherwise for a moment, Main.kt.)
    private var screen: [String] {
        #if os(Windows)
        ["-Djava.awt.headless=false"]
        #else
        ["-Djava.awt.headless=true", "--add-opens=java.desktop/java.awt=ALL-UNNAMED"]
        #endif
    }

    private func options(_ log: URL) -> [String] {
        #if os(Windows)
        let separator = ";"
        #else
        let separator = ":"
        #endif
        let jars = ((try? FileManager.default.contentsOfDirectory(at: libraries, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "jar" }
        return [
            "-Djava.class.path=" + jars.map(\.nativePath).sorted().joined(separator: separator),
            "--enable-native-access=ALL-UNNAMED",
            // The screens are all there is in Java: little, and mostly short-lived.
            "-XX:+UseSerialGC", "-Xms32m", "-Xmx384m", "-XX:TieredStopAtLevel=1",
            // What it writes when native code ends the program on one of its threads: not to wherever the program was started from.
            "-XX:ErrorFile=" + log.appendingPathComponent("java-%p.txt").nativePath,
        ] + screen + (FileManager.default.fileExists(atPath: natives.path) ? ["-Djava.library.path=" + natives.nativePath, "-Dskiko.library.path=" + natives.nativePath] : [])
    }

    private var library: URL {
        #if os(Windows)
        home.appendingPathComponent("bin/server/jvm.dll")
        #else
        home.appendingPathComponent("lib/server/libjvm.so")
        #endif
    }

    /// - Parameters:
    ///   - log: the app's folder for what it writes down.
    ///   - ended: on the main queue: what went wrong, if anything did.
    func start(log: URL, _ ended: @escaping @Sendable (String?) -> Void) {
        let thread = Thread {
            #if os(Windows)
            // Nobody else hears of that: then it ends all by itself.
            let givesUp = CrashRecorder.givesUp
            let listens: (@convention(c) () -> Void)? = { CrashRecorder.again() }
            // (Not where the screens have it in a jar: only as they are developed.)
            _ = indium_window_keys(natives.appendingPathComponent("nucleus_tao.dll").nativePath)
            #else
            let givesUp: (@convention(c) () -> Void)? = nil
            let listens: (@convention(c) () -> Void)? = nil
            #endif
            let words = options(log).map { strdup($0) }
            let failure = words.map { UnsafePointer($0) }.withUnsafeBufferPointer {
                indium_java_run(library.nativePath, $0.baseAddress, Int32(words.count), mainClass, givesUp, listens)
            }.map { text in
                defer { free(text) }
                return String(cString: text)
            }
            words.forEach { free($0) }
            DispatchQueue.main.async { ended(failure) }
            // Java wants the thread it was started on.
            while true { Thread.sleep(forTimeInterval: 3600) }
        }
        thread.name = "screens"
        thread.stackSize = 8 << 20
        thread.start()
    }
}
