import DMCore
import Foundation

extension EngineRef {
    /// BitTorrent (libtorrent). Foreground only on iOS.
    public static let libtorrent = EngineRef(id: "builtin/libtorrent", displayName: "libtorrent", backgroundCapable: false)
}

extension EngineDeclaration {
    public static let libtorrent: EngineDeclaration = {
        var made = EngineDeclaration(ref: .libtorrent,
                                     accepts: [EngineAcceptRule(schemes: ["magnet"]),
                                               EngineAcceptRule(schemes: ["http", "https"], extensions: ["torrent"], alone: true)],
                                     capabilities: EngineCapabilities(background: false, resume: true, requestBody: false),
                                     forms: [.get, .file(["torrent"])])
        made.links = LinkReader("magnet") { url in
            let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "dn" }?.value ?? ""
            return .init(name: name.isEmpty ? nil : FileNames.sanitize(name))
        }
        // Nobody would stop it: a subtask is done when its files are there.
        made.subtaskOptions = ["seeding": .string("off")]
        made.libraries = ["indiumtorrent.dll", "libindiumtorrent.so"]
        return made
    }()
}
