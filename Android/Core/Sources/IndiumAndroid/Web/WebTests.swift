#if INDIUM_TESTS
import DMTestSupport
import Foundation

/// The cases every web engine has to pass (DMTestSupport), on this device's web view. Each says in the log how it went.
extension Bridge {
    func testWeb(_ only: String?) {
        Task {
            let id = UUID()
            guard let cases = try? WebPortCases(web, profile: web.profile(id)) else { return Kotlin.log("web case: no server", error: true) }
            for (name, run) in cases.all where only == nil || only == name {
                let start = Date()
                do {
                    try await run()
                    Kotlin.log("web case: ok \(name) (\(Int(Date().timeIntervalSince(start) * 1000)) ms)")
                } catch { Kotlin.log("web case: FAILED \(name): \(error)", error: true) }
            }
            await web.removeProfile(id)
            Kotlin.log("web case: end")
        }
    }
}
#endif
