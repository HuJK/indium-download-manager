// bt-seed: seeds a file or folder from this computer for manual testing. iOS simulators share the
// Mac's localhost, so the printed magnet link (with x.pe=<host>:<port>) works from the app
// without trackers or DHT.
//
//   swift run bt-seed <file-or-folder> [--port 6881] [--host 127.0.0.1] [--torrent out.torrent]
//                     [--upload-limit KiB/s] [--v1-only] [--seed-mode] [--tracker URL]...
//                     [--web-seed URL]...
import Foundation
import TorrentKit

#if os(macOS) || os(Linux) || os(Windows)
struct Arguments {
    var path: String?
    var port = 6881
    var host = "127.0.0.1"
    var torrentOut: String?
    var uploadLimitKiB = 0
    var v1Only = false
    var seedMode = false
    var trackers: [String] = []
    var webSeeds: [String] = []
}

func usage() -> Never {
    let text = """
    usage: bt-seed <file-or-folder> [options]
      --port N              listen port (default 6881, 0 = random)
      --host IP             address to listen on and put in the magnet (default 127.0.0.1;
                            use the Mac's LAN address to test from a real device)
      --torrent FILE        also write the .torrent file
      --upload-limit KIB    upload limit in KiB/s, applies to local peers too (default unlimited)
      --v1-only             make a v1 torrent instead of a hybrid v1+v2 one
      --seed-mode           skip the initial hash check
      --tracker URL         put this announce URL in the torrent (repeatable), e.g. the dev
                            server's http://localhost:8765/announce, so a .torrent file finds the seed
      --web-seed URL        put this BEP 19 web seed in the torrent (repeatable): the file's own URL,
                            or for a folder the URL of the directory that holds it

    """
    FileHandle.standardError.write(text.data(using: .utf8)!)
    exit(2)
}

func parseArguments() -> Arguments {
    var args = Arguments()
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let arg = it.next() {
        switch arg {
        case "--port": args.port = it.next().flatMap { Int($0) } ?? { usage() }()
        case "--host": args.host = it.next() ?? { usage() }()
        case "--torrent": args.torrentOut = it.next() ?? { usage() }()
        case "--upload-limit": args.uploadLimitKiB = it.next().flatMap { Int($0) } ?? { usage() }()
        case "--v1-only": args.v1Only = true
        case "--seed-mode": args.seedMode = true
        case "--tracker": args.trackers.append(it.next() ?? { usage() }())
        case "--web-seed": args.webSeeds.append(it.next() ?? { usage() }())
        case "-h", "--help": usage()
        default:
            if arg.hasPrefix("-") || args.path != nil { usage() }
            args.path = arg
        }
    }
    if args.path == nil { usage() }
    return args
}

func formatBytes(_ n: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .binary
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: n)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("bt-seed: \(message)\n".data(using: .utf8)!)
    exit(1)
}

#if os(Windows)
setvbuf(stdout, nil, _IONBF, 0)
#else
setvbuf(stdout, nil, _IOLBF, 0)
#endif
let args = parseArguments()
let target = URL(fileURLWithPath: args.path!).standardizedFileURL
guard FileManager.default.fileExists(atPath: target.path) else { fail("\(target.path) does not exist") }

print("libtorrent \(TorrentSession.libtorrentVersion), \(TorrentSession.tlsVersion)")
print("hashing \(target.path)...")
let torrentData: Data
do {
    torrentData = try TorrentSession.createTorrent(at: target, v1Only: args.v1Only, trackers: args.trackers,
                                                   webSeeds: args.webSeeds, creator: "bt-seed")
} catch {
    fail("cannot create torrent: \(error.localizedDescription)")
}
if let out = args.torrentOut {
    do {
        try torrentData.write(to: URL(fileURLWithPath: out))
        print("wrote \(out)")
    } catch {
        fail("cannot write \(out): \(error.localizedDescription)")
    }
}

let session: TorrentSession
let torrent: TorrentID
do {
    session = try TorrentSession(settings: .localOnly(host: args.host, port: args.port))
    torrent = try session.add(TorrentAddParams(torrentData: torrentData,
                                               savePath: target.deletingLastPathComponent().path,
                                               seedMode: args.seedMode,
                                               uploadLimit: args.uploadLimitKiB * 1024))
} catch {
    fail(error.localizedDescription)
}

// Wait for the check to finish: a seed that has not verified its data cannot serve it.
var status = session.status(torrent)
while let st = status, st.isChecking || !st.hasMetadata {
    Thread.sleep(forTimeInterval: 0.2)
    status = session.status(torrent)
}
guard let ready = status else { fail("torrent vanished") }
if let error = ready.error { fail(error) }
if !ready.isSeeding {
    fail("the data does not match (\(Int(ready.progress * 100))% verified); is the folder complete?")
}

let port = session.listenPort
guard port != 0 else { fail("not listening (is port \(args.port) in use?)") }
let host = args.host.contains(":") ? "[\(args.host)]" : args.host
let magnet = (session.magnetLink(torrent) ?? "") + "&x.pe=\(host):\(port)"
print("seeding \(session.name(torrent) ?? target.lastPathComponent) on \(host):\(port)")
print("")
print(magnet)
print("")
print("Ctrl-C to stop.")

#if !os(Windows)
signal(SIGINT, SIG_IGN)
let stop = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
stop.setEventHandler {
    print("\nstopping...")
    session.shutdown()
    exit(0)
}
stop.resume()
#endif

let timer = DispatchSource.makeTimerSource(queue: .main)
var lastLine = ""
timer.schedule(deadline: .now() + 2, repeating: 2)
timer.setEventHandler {
    _ = session.popAlerts()
    guard let st = session.status(torrent) else { return }
    let line = "\(st.error ?? "")\(st.isPaused ? "paused  " : "")peers \(st.peers)  up \(formatBytes(Int64(st.uploadRate)))/s  uploaded \(formatBytes(st.allTimeUpload))"
    if line != lastLine {
        print(line)
        lastLine = line
    }
}
timer.resume()
dispatchMain()
#else
print("bt-seed runs on computers only")
#endif
