// crash-probe <file> <how>: ends as native code would end the app.
import DMCore
import Foundation
#if canImport(Android)
import Android
#endif

let words = CommandLine.arguments
try CrashRecorder.begin(file: URL(fileURLWithPath: words[1]), about: "probe 1")
let task = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
let label = RunLabel("wasm", plugin: "market/broken", task: task)

func onThread(_ stack: Int = 1 << 20, _ work: @escaping () -> Void) -> Never {
    let thread = Thread(block: work)
    thread.stackSize = stack
    thread.start()
    while true { Thread.sleep(forTimeInterval: 1) }
}

@inline(never) func deeper(_ n: Int) -> Int {
    withUnsafeTemporaryAllocation(of: Int.self, capacity: 64) { room in
        room[n % 64] = n
        return deeper(n + 1) + room[(n + 1) % 64]
    }
}

switch words[2] {
case "memory": onThread { CrashRecorder.run(label) { UnsafeMutablePointer<Int>(bitPattern: 0x5000)!.pointee = 1 } }
case "abort": onThread { CrashRecorder.run(label) { abort() } }
case "trap": onThread { CrashRecorder.mark(label); fatalError("asked to") }
case "stack": onThread { CrashRecorder.run(label) { print(deeper(0)) } }
case "main": print(deeper(0))
#if !os(Windows)
case "sent":
    kill(getpid(), SIGSEGV)
    sleep(3)
case "sent-abort":
    kill(getpid(), SIGABRT)
    sleep(3)
#endif
case "after":
    // Over before it ends: nobody's, while something else goes on.
    onThread {
        CrashRecorder.run(label) {}
        Thread { CrashRecorder.run(RunLabel("js", plugin: "market/fine")) { Thread.sleep(forTimeInterval: 5) } }.start()
        Thread.sleep(forTimeInterval: 0.2)
        abort()
    }
case "group":
    CrashRecorder.container(7, RunLabel("linux", plugin: "market/linux"))
    CrashRecorder.container(8, RunLabel("linux", plugin: "market/other"))
    CrashRecorder.ask { 7 }
    onThread { abort() }
case "two":
    for i in 0 ..< 8 { Thread { CrashRecorder.run(RunLabel("js", plugin: "market/p\(i)")) { Thread.sleep(forTimeInterval: 0.1); UnsafeMutablePointer<Int>(bitPattern: 0x5000)!.pointee = 1 } }.start() }
    while true { Thread.sleep(forTimeInterval: 1) }
default: print("fine")
}
