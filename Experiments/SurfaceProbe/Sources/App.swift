import UIKit

// Wall-clock milliseconds. The web pages use performance.timeOrigin + performance.now(),
// which is the same clock, so times from both sides can be compared.
func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool { true }

    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = ProbeViewController(config: ProbeConfig.load())
        window.makeKeyAndVisible()
        self.window = window
    }
}

// Launch arguments (`-mode overlay` etc.) land in UserDefaults' argument domain.
struct ProbeConfig {
    var mode: String        // overlay: sibling view, frame from JS | scroll: inside the UI web view's scroll view | pinned: Auto Layout insets
    var layout: String      // fixed: toolbar fixed, placeholder fills the rest | scroll: UI page scrolls, placeholder in flow
    var urlbar: String      // top | bottom
    var keyboard: String    // web: leave it to WKWebView | native: app shrinks the UI web view above the keyboard
    var vv: Bool            // UI page moves the bottom bar with visualViewport
    var strip: Bool         // native domain strip
    var scenario: String
    var hop: Bool           // UI requests and events pass through the stand-in logic thread
    var collapseOnEdit: Bool
    var background: String  // detach | hidden | behind : where background tabs live
    var transition: Bool    // UI toolbar collapse animates

    static func load() -> ProbeConfig {
        let d = UserDefaults.standard
        func s(_ key: String, _ fallback: String) -> String { d.string(forKey: key) ?? fallback }
        return ProbeConfig(mode: s("mode", "overlay"), layout: s("layout", "fixed"), urlbar: s("urlbar", "top"),
                           keyboard: s("keyboard", "web"), vv: s("vv", "1") == "1", strip: s("strip", "1") == "1",
                           scenario: s("scenario", ""), hop: s("hop", "1") == "1",
                           collapseOnEdit: s("collapseOnEdit", "0") == "1", background: s("background", "detach"),
                           transition: s("transition", "1") == "1")
    }

    var dict: [String: Any] {
        ["mode": mode, "layout": layout, "urlbar": urlbar, "keyboard": keyboard, "vv": vv, "strip": strip,
         "scenario": scenario, "hop": hop, "collapseOnEdit": collapseOnEdit, "background": background,
         "transition": transition]
    }

    var uiQuery: String {
        "layout=\(layout)&urlbar=\(urlbar)&vv=\(vv ? 1 : 0)&collapse=\(collapseOnEdit ? 1 : 0)&transition=\(transition ? 1 : 0)"
            + "&ovorder=\(UserDefaults.standard.string(forKey: "ovorder") ?? "hide-first")"
            + "&closeorder=\(UserDefaults.standard.string(forKey: "closeorder") ?? "unhide-first")"
    }
}

// Collects results. live.jsonl gets every event as it happens (for interactive runs);
// report-<name>.json gets the scenario results.
final class Recorder {
    static let shared = Recorder()
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var live: FileHandle?
    var report: [String: Any] = [:]

    init() {
        let url = documents.appendingPathComponent("live.jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        live = try? FileHandle(forWritingTo: url)
    }

    func log(_ kind: String, _ fields: [String: Any] = [:]) {
        var f = clean(fields) as? [String: Any] ?? [:]
        f["k"] = kind
        f["t"] = nowMs()
        guard let data = try? JSONSerialization.data(withJSONObject: f) else { return }
        live?.write(data)
        live?.write(Data("\n".utf8))
    }

    func set(_ key: String, _ value: Any) { report[key] = clean(value) }

    func write(_ name: String) {
        let url = documents.appendingPathComponent("report-\(name).json")
        if let data = try? JSONSerialization.data(withJSONObject: clean(report), options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
        print("REPORT \(url.path)")
    }

    // JSONSerialization rejects NaN, infinity and non-JSON types.
    func clean(_ value: Any) -> Any {
        switch value {
        case let d as Double: return d.isFinite ? (d * 1000).rounded() / 1000 : NSNull()
        case let f as CGFloat: return clean(Double(f))
        case let i as Int: return i
        case let b as Bool: return b
        case let s as String: return s
        case let a as [Any]: return a.map(clean)
        case let m as [String: Any]: return m.mapValues(clean)
        case let r as CGRect: return ["x": clean(r.minX), "y": clean(r.minY), "w": clean(r.width), "h": clean(r.height)]
        case is NSNull: return NSNull()
        case let n as NSNumber: return n
        default: return "\(value)"
        }
    }
}

struct Stats {
    static func of(_ xs: [Double]) -> [String: Any] {
        guard !xs.isEmpty else { return ["n": 0] }
        let s = xs.sorted()
        func p(_ q: Double) -> Double { s[min(s.count - 1, Int(Double(s.count - 1) * q))] }
        return ["n": s.count, "min": s[0], "p50": p(0.5), "p90": p(0.9), "p99": p(0.99), "max": s[s.count - 1],
                "mean": s.reduce(0, +) / Double(s.count)]
    }
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}
