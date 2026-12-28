import CIndiumDesktop
import Foundation

/// Java, in this process.
struct Java: Sendable {
    var home: URL
    var libraries: URL
    /// What is not Java's in them, if it is apart (App/build.gradle.kts).
    var natives: URL
    var mainClass: String

    /// Dropped files come in an event of AWT's, which it refuses to make where it is told that there is no screen.
    private var headless: String {
        #if os(Windows)
        "false"
        #else
        "true"
        #endif
    }

    /// What it writes when native code ends the program on one of its own threads: into the app's folder, not to wherever the program was started
    /// from. On Windows it ends all then, unless it is told to leave that to the system: only so the app's own record is written, too.
    private func reports(_ folder: URL) -> [String] {
        let file = "-XX:ErrorFile=" + folder.appendingPathComponent("java-%p.txt").nativePath
        #if os(Windows)
        return [file, "-XX:+UseOSErrorReporting"]
        #else
        return [file]
        #endif
    }

    private var options: [String] {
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
            "-Djava.awt.headless=" + headless,
        ] + (FileManager.default.fileExists(atPath: natives.path) ? ["-Djava.library.path=" + natives.nativePath, "-Dskiko.library.path=" + natives.nativePath] : [])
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
            indium_keys_one_by_one()
            #endif
            let words = (options + reports(log)).map { strdup($0) }
            let failure = words.map { UnsafePointer($0) }.withUnsafeBufferPointer {
                indium_java_run(library.nativePath, $0.baseAddress, Int32(words.count), mainClass)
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
