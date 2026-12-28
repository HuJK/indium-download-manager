import DMLinux
import DMTestSupport
import DMWasm
import Foundation

/// The tests run programs as iOS does: interpreted. With `INDIUM_TRANSLATE=1` they run as code of this computer, as in the
/// Mac's app: the answers are to be the same.
enum Engines {
    static let translate = ProcessInfo.processInfo.environment["INDIUM_TRANSLATE"] == "1"
    static let chosen: Void = {
        CrashesAreRecorded.begin
        guard translate else { return }
        WasmEngine.translate()
        LinuxBackend.translates = true
    }()
}
