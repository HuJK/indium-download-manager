import DMCore
import Foundation

extension EngineRef {
    /// The ed2k and Kad networks (njMule). Foreground only on iOS.
    public static let ed2k = EngineRef(id: "builtin/ed2k", displayName: "ed2k", backgroundCapable: false)
}

extension EngineDeclaration {
    /// Links to files; the name and the size are in them.
    public static let ed2k: EngineDeclaration = {
        var made = EngineDeclaration(ref: .ed2k, accepts: [EngineAcceptRule(schemes: [Ed2kLink.scheme])],
                                     capabilities: EngineCapabilities(background: false, resume: true, requestBody: false),
                                     forms: [.link.several, .file(["emulecollection"])])
        made.links = LinkReader(Ed2kLink.scheme) { url in Ed2kLink(url).map { .init(name: $0.name, size: $0.size) } }
        made.libraries = ["Ed2k", "indiumed2k.dll", "libindiumed2k.so"]
        return made
    }()
}
