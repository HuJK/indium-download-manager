import Foundation

/// The call stacks of the system's reports (MetricKit's JSON), as `CrashReport` writes its own.
public enum SystemStack {
    private struct Tree: Decodable {
        struct Stack: Decodable {
            var threadAttributed: Bool?
            var callStackRootFrames: [Frame]?
        }
        struct Frame: Decodable {
            var binaryName: String?
            var binaryUUID: String?
            var offsetIntoBinaryTextSegment: UInt64?
            var subFrames: [Frame]?
        }
        var callStacks: [Stack]
    }

    /// Of the thread it ended on, the innermost first.
    public static func lines(_ json: Data, limit: Int = 64) -> [String] {
        guard let tree = try? JSONDecoder().decode(Tree.self, from: json) else { return [] }
        let stack = tree.callStacks.first { $0.threadAttributed == true } ?? tree.callStacks.first
        var frame = stack?.callStackRootFrames?.first, lines: [String] = [], builds: [String: String] = [:]
        while let f = frame, lines.count < limit {
            let name = f.binaryName ?? "?"
            lines.append("\(lines.count) \(name) +0x\(String(f.offsetIntoBinaryTextSegment ?? 0, radix: 16))")
            if let id = f.binaryUUID { builds[name] = id.replacingOccurrences(of: "-", with: "").lowercased() }
            frame = f.subFrames?.first
        }
        return lines + builds.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
    }
}
