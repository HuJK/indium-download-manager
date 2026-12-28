@testable import DMCore
import Foundation

/// Engines like those the app's other parts bring (TorrentKit, Ed2kKit): the core knows nothing of them.
extension EngineRef {
    static let swarm = EngineRef(id: "builtin/swarm", displayName: "Swarm", backgroundCapable: false)
    static let flock = EngineRef(id: "builtin/flock", displayName: "Flock", backgroundCapable: false)
}

extension EngineDeclaration {
    /// Links without a host, and files whose web address is for nobody else.
    static let swarm: EngineDeclaration = {
        var made = EngineDeclaration(ref: .swarm, accepts: [EngineAcceptRule(schemes: ["swarm"]), EngineAcceptRule(schemes: ["http", "https"], extensions: ["swarm"], alone: true)],
                                     capabilities: EngineCapabilities(background: false, resume: true, requestBody: false), forms: [.get, .file(["swarm"])])
        made.links = LinkReader("swarm") { url in
            .init(name: URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "dn" }?.value)
        }
        made.subtaskOptions = ["stays": .bool(false)]
        return made
    }()

    /// Links that are no URLs, several to a task.
    static let flock: EngineDeclaration = {
        var made = EngineDeclaration(ref: .flock, accepts: [EngineAcceptRule(schemes: ["flock"])],
                                     capabilities: EngineCapabilities(background: false, resume: true, requestBody: false), forms: [.link.several, .file(["flocks"])])
        made.links = LinkReader("flock") { url in
            let words = LinkText.text(of: url).split(separator: "|")
            return words.count > 2 ? .init(name: String(words[1]), size: Int64(words[2])) : nil
        }
        made.libraries = ["Flock"]
        return made
    }()

    static let withMadeUp = EngineDeclaration.builtins + [.swarm, .flock]
}
