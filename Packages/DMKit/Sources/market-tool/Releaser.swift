import DMCore
import DMMarket
import Foundation

/// An author's side of publishing (plan section 15): the bundle, the signed release commit that names it,
/// and the registry file for the store. The author's branch is not touched: the release commit is a child
/// of HEAD with the same files, held by a tag.
struct Releaser {
    struct Made {
        var entry: RegistryEntry
        var name: String
        var version: String
        var tag: String
        var root: URL
        /// The bundle, called like the release asset.
        var bundle: URL
        var entryFile: URL
    }

    struct Failure: Error, LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    var plugin: URL
    /// The SSH public key file (or what git's user.signingkey says).
    var key: String?
    /// The registry file that is in the store now: kept, but for the pointer to the new release.
    var existing: RegistryEntry?
    /// The author's own bundle: a packed file, or a folder to pack.
    var prebuilt: URL?
    var prebuiltURL: String?
    var closedSource = false
    var repo: String?
    var work: String?

    func make(out: URL) throws -> Made {
        let git = ["git", "-C", plugin.path]
        guard let top = try? Shell.text(git + ["rev-parse", "--show-toplevel"]) else {
            throw Failure("\(plugin.path) is not in a git repository")
        }
        let prefix = try Shell.text(git + ["rev-parse", "--show-prefix"])
        let path = prefix.isEmpty ? nil : String(prefix.dropLast(prefix.hasSuffix("/") ? 1 : 0))
        guard try Shell.text(git + ["status", "--porcelain", "--", "."]).isEmpty else {
            throw Failure("commit your changes first: a release is made from what is committed")
        }
        let keyFile = try signingKey(git)
        let author = try AuthorKey(openSSH: publicKey(keyFile))
        if let known = existing?.authorKey, try AuthorKey(openSSH: known) != author {
            throw Failure("this plugin is published with the author key \(try AuthorKey(openSSH: known).fingerprint), not \(author.fingerprint): "
                + "apps refuse updates signed by another key")
        }

        let data = try bundle()
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let sha256 = Commands.sha256Hex(data)
        let about = try about(data)
        let id = existing?.id ?? about.id
        let tag = path == nil ? "v\(about.version)" : "\(id)-v\(about.version)"
        guard (try? Shell.text(git + ["rev-parse", "-q", "--verify", "refs/tags/\(tag)"])) == nil else {
            throw Failure("the tag \(tag) exists: a published version never changes, so raise \"version\"")
        }
        let message = "Release \(about.name) \(about.version)\n\n\(ReleaseCommit.digestKey): sha256:\(sha256)\n"
        // Not quiet: a key with a passphrase asks for it here.
        let commit = try Shell.text(git + ["-c", "gpg.format=ssh", "-c", "user.signingkey=\(keyFile)", "commit-tree", "-S\(keyFile)",
                                           "-p", "HEAD", "-m", message, "HEAD^{tree}"], quiet: false)
        let raw = try Shell.data(git + ["cat-file", "commit", commit])

        let address = try repo ?? Self.webAddress(Shell.text(git + ["remote", "get-url", "origin"]))
        let asset = "\(id)-\(about.version).tar"
        var entry = existing ?? RegistryEntry(id: id, repo: address, commit: commit, authorKey: author.openSSH)
        entry.repo = address
        entry.commit = commit
        entry.path = path
        entry.authorKey = author.openSSH
        entry.verified = nil // about the last version's file
        entry.prebuilt = prebuilt == nil ? nil : prebuiltURL ?? "\(address)/releases/download/\(tag)/\(asset)"
        entry.closedSource = closedSource ? true : nil
        // As the store will read it.
        _ = try entry.marketEntry(bundle: data, urls: ["-"], commit: ReleaseCommit(raw: raw), limits: .app)
        try entry.validate(file: "\(id).json")

        let made = Made(entry: entry, name: about.name, version: about.version, tag: tag, root: URL(fileURLWithPath: top),
                        bundle: out.appendingPathComponent(asset), entryFile: out.appendingPathComponent("\(id).json"))
        try data.write(to: made.bundle, options: .atomic)
        try raw.write(to: out.appendingPathComponent("\(id).commit"), options: .atomic)
        try entry.encoded().write(to: made.entryFile, options: .atomic)
        try Shell.run(git + ["tag", tag, commit])
        return made
    }

    private func bundle() throws -> Data {
        if let prebuilt {
            var isFolder: ObjCBool = false
            guard FileManager.default.fileExists(atPath: prebuilt.path, isDirectory: &isFolder) else { throw Failure("\(prebuilt.path) is missing") }
            return isFolder.boolValue ? try TarArchive.pack(directory: prebuilt) : try Data(contentsOf: prebuilt)
        }
        guard !closedSource else { throw Failure("--closed-source needs --prebuilt: there is no source to build from") }
        return try Commands.bundle(plugin: plugin, entry: existing, work: work)
    }

    /// Id, name and version from the bundle's own files, before there is an entry to read them with.
    private func about(_ data: Data) throws -> (id: String, name: String, version: String) {
        let files = try TarArchive.read(data, limits: .app)
        func file(_ name: String) -> Data? { files.first { $0.path == name }?.data }
        if existing?.port?.compat == GopeedConversion.compat, let manifest = file("manifest.json")
            .flatMap({ try? JSONDecoder().decode(GopeedManifestSummary.self, from: $0) }), let version = manifest.version {
            return (manifest.name, existing?.port?.name ?? manifest.title ?? manifest.name, version)
        }
        guard let json = file("plugin.json") else { throw Failure("the bundle has no plugin.json at its top") }
        var manifest = try JSONDecoder().decode(PluginManifest.self, from: json)
        manifest.locales = try PluginTexts.read(files: files.filter { $0.kind == .file }.map { ($0.path, $0.data) }) ?? manifest.locales
        for unused in manifest.unusedTexts { printError("warning: \(unused) is not in plugin.json") }
        return (manifest.id, manifest.name, manifest.version)
    }

    private func signingKey(_ git: [String]) throws -> String {
        if let key { return URL(fileURLWithPath: NSString(string: key).expandingTildeInPath).path } // absolute: git runs elsewhere
        if (try? Shell.text(git + ["config", "gpg.format"])) == "ssh", let key = try? Shell.text(git + ["config", "user.signingkey"]), !key.isEmpty {
            return key.hasPrefix("key::") ? key : NSString(string: key).expandingTildeInPath
        }
        throw Failure("which key signs your releases? Pass --key <file.pub>; make one with: ssh-keygen -t ed25519 -f ~/.ssh/indium-release")
    }

    private func publicKey(_ key: String) throws -> String {
        if key.hasPrefix("key::") { return String(key.dropFirst(5)) }
        for file in [key, key + ".pub"] {
            if let text = try? String(contentsOfFile: file, encoding: .utf8), text.hasPrefix("ssh-") { return text }
        }
        throw Failure("\(key) is not an SSH public key file")
    }

    /// "git@github.com:a/b.git" and the like as the https address other people see.
    static func webAddress(_ remote: String) throws -> String {
        var text = remote
        if let at = text.firstIndex(of: "@"), !text.contains("://"), let colon = text[at...].firstIndex(of: ":") {
            text = "https://" + text[text.index(after: at)..<colon] + "/" + text[text.index(after: colon)...]
        } else if text.hasPrefix("ssh://"), let url = URL(string: text), let host = url.host {
            text = "https://\(host)\(url.path)"
        }
        if text.hasSuffix(".git") { text = String(text.dropLast(4)) }
        guard text.hasPrefix("https://") else { throw Failure("the remote \(remote) has no https address: pass --repo https://...") }
        return text
    }
}

/// `market-tool publish`: a release, pushed, and a pull request to the store. Uses GitHub's `gh`.
struct Publisher {
    var store: String
    var list: String
    var releaser: Releaser
    var confirmed: Bool

    func publish() throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("indium-publish-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let clone = work.appendingPathComponent("store")
        try Shell.run(["gh", "repo", "clone", store, clone.path, "--", "--depth", "1", "--quiet"])
        let folder = clone.appendingPathComponent("lists/\(list)/plugins")
        guard FileManager.default.fileExists(atPath: folder.path) else { throw Releaser.Failure("\(store) has no list \"\(list)\"") }

        var releaser = self.releaser
        if let id = (try? PluginManifest.load(from: releaser.plugin))?.id {
            let file = folder.appendingPathComponent("\(id).json")
            if FileManager.default.fileExists(atPath: file.path) { releaser.existing = try RegistryEntry.load(from: file) }
        }
        let made = try releaser.make(out: work.appendingPathComponent("release"))
        do {
            try ListPolicy.load(from: clone.appendingPathComponent("market.json"), list: list).check(made.entry)
            printError("""

            \(made.name) \(made.version), signed by \(try AuthorKey(openSSH: made.entry.authorKey ?? "").fingerprint)
            This will:
              - push the tag \(made.tag) to \(made.entry.repo)
            \(made.entry.prebuilt == nil ? "" : "  - make the GitHub release \(made.tag) there with \(made.bundle.lastPathComponent)\n")\
              - open a pull request at \(store): lists/\(list)/plugins/\(made.entry.id).json
            """)
            guard confirmed || Self.ask("Go on?") else { throw Releaser.Failure("nothing was published") }
        } catch {
            // The tag is only here so far: without it the version can be released again.
            try? Shell.run(["git", "-C", made.root.path, "tag", "-d", made.tag])
            throw error
        }
        try Shell.run(["git", "-C", made.root.path, "push", "origin", "refs/tags/\(made.tag)"])
        if made.entry.prebuilt != nil, releaser.prebuiltURL == nil {
            try Shell.run(["gh", "release", "create", made.tag, made.bundle.path, "--repo", Self.name(made.entry.repo), "--title",
                           "\(made.name) \(made.version)", "--notes", "", "--verify-tag"])
        }
        try openPullRequest(made, clone: clone, folder: folder, isUpdate: releaser.existing != nil)
    }

    private func openPullRequest(_ made: Releaser.Made, clone: URL, folder: URL, isUpdate: Bool) throws {
        let branch = "publish/\(made.entry.id)-\(made.version)"
        let file = folder.appendingPathComponent("\(made.entry.id).json")
        try made.entry.encoded().write(to: file, options: .atomic)
        try Shell.run(["git", "checkout", "-q", "-b", branch], in: clone)
        try Shell.run(["git", "add", file.path], in: clone)
        try Shell.run(["git", "commit", "-q", "-m", "\(made.name) \(made.version)"], in: clone)
        let permission = try Shell.text(["gh", "repo", "view", store, "--json", "viewerPermission", "--jq", ".viewerPermission"])
        var head = branch, remote = "origin"
        if !["ADMIN", "MAINTAIN", "WRITE"].contains(permission) {
            try Shell.run(["gh", "repo", "fork", "--remote", "--remote-name", "fork"], in: clone)
            remote = "fork"
            head = try Shell.text(["gh", "api", "user", "--jq", ".login"]) + ":" + branch
        }
        try Shell.run(["git", "push", "-q", remote, branch], in: clone)
        let body = "\(isUpdate ? "Update" : "New plugin"): \(made.entry.repo) at `\(made.entry.commit)`"
            + (made.entry.prebuilt == nil ? "" : "\n\nPrebuilt by the author" + (made.entry.closedSource == true ? ", closed source." : "."))
        print(try Shell.text(["gh", "pr", "create", "--repo", store, "--head", head, "--title", "\(made.name) \(made.version)", "--body", body],
                             in: clone, quiet: false))
    }

    private static func name(_ address: String) -> String { URL(string: address).map { String($0.path.dropFirst()) } ?? address }

    private static func ask(_ question: String) -> Bool {
        FileHandle.standardError.write(Data("\(question) [y/N] ".utf8))
        return ["y", "yes"].contains(readLine()?.lowercased() ?? "")
    }
}
