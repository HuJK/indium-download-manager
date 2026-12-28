// crash-probe <file> <how>: ends as native code would end the app.
import DMCore
import Foundation
#if canImport(Android)
import Android
#elseif os(Windows)
import WinSDK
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

func fault() { UnsafeMutablePointer<Int>(bitPattern: 0x5000)!.pointee = 1 }

#if os(Windows)
/// Code that is made while the program runs, and does not say how to get out of it (as the Linux environment's): it calls `work`, or without
/// one goes wrong itself.
func made(_ work: (@convention(c) () -> Void)?) {
    #if arch(arm64)
    let words: [UInt32] = work == nil ? [0xa9be_7bfd, 0xaa1f_03fe, 0xd28a_0001, 0xf900_0021, 0xa8c2_7bfd, 0xd65f_03c0] : [0xa9be_7bfd, 0xd63f_0000, 0xa8c2_7bfd, 0xd65f_03c0]
    let code = words.withUnsafeBytes(Array.init)
    #else
    let code: [UInt8] = [0x48, 0x83, 0xec, 0x28] + (work == nil ? [0x48, 0xc7, 0x04, 0x25, 0, 0x50, 0, 0, 1, 0, 0, 0] : [0xff, 0xd1]) + [0x48, 0x83, 0xc4, 0x28, 0xc3]
    #endif
    let place = VirtualAlloc(nil, 4096, DWORD(MEM_COMMIT | MEM_RESERVE), DWORD(PAGE_EXECUTE_READWRITE))!
    place.copyMemory(from: code, byteCount: code.count)
    FlushInstructionCache(GetCurrentProcess(), place, 4096)
    unsafeBitCast(place, to: (@convention(c) ((@convention(c) () -> Void)?) -> Void).self)(work)
}
#endif

switch words[2] {
case "memory": onThread { CrashRecorder.run(label) { fault() } }
#if os(Windows)
case "made": onThread { CrashRecorder.run(label) { made(nil) } }
case "made-calls": onThread { CrashRecorder.run(label) { made { fault() } } }
#endif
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
    for i in 0 ..< 8 { Thread { CrashRecorder.run(RunLabel("js", plugin: "market/p\(i)")) { Thread.sleep(forTimeInterval: 0.1); fault() } }.start() }
    while true { Thread.sleep(forTimeInterval: 1) }
default: print("fine")
}
