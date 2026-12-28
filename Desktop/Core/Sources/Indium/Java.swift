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

    /// - Parameter ended: on the main queue: what went wrong, if anything did.
    func start(_ ended: @escaping @Sendable (String?) -> Void) {
        let thread = Thread {
            #if os(Windows)
            indium_keys_one_by_one()
            #endif
            let words = options.map { strdup($0) }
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
