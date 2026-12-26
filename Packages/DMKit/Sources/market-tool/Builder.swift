import DMMarket
import Foundation
#if canImport(Android)
import Android
#endif

/// Runs a plugin's build in its container (plan section 15, how a plugin is published): the author on their computer
/// and the store's CI get the same bundle from the same commit.
///
/// What could differ is taken away: the source is exported without its `.git` (some tools write the
/// commit into their output, and the commit holds the bundle's hash), it always sits at /src, the clock
/// tools read is fixed, and nothing of the machine is visible in the container.
struct Builder {
    var recipe: BuildRecipe
    var docker = "docker"
    var work: URL

    /// A temporary folder that Docker can mount: Docker on a Mac runs in a virtual machine that sees
    /// the home folder, not the system's temporary one.
    static func workDirectory(_ given: String?) throws -> URL {
        let base: URL
        if let given {
            base = URL(fileURLWithPath: given, isDirectory: true)
        } else {
            #if os(macOS)
            base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/indium-build", isDirectory: true)
            #else
            base = FileManager.default.temporaryDirectory
            #endif
        }
        let url = base.appendingPathComponent("build-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Whom the container works as: what it makes in the folder is the author's then.
    private static var user: String {
        #if os(Windows)
        "1000:1000" // any but root: Docker gives its files to the author there
        #else
        "\(getuid()):\(getgid())"
        #endif
    }

    /// Exports the plugin's committed files, builds them if the recipe has a command, and leaves the
    /// bundle's files in `stage`.
    func build(plugin: URL, stage: URL) throws {
        let source = work.appendingPathComponent("src", isDirectory: true)
        let path = try export(plugin, to: source)
        let folder = path.isEmpty ? source : source.appendingPathComponent(path, isDirectory: true)
        if let command = recipe.command, let image = recipe.image {
            try SourceStage.clean(recipe, in: folder)
            printError("building in \(image)")
            try Shell.run([docker, "run", "--rm", "--init", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
                     "--user", Self.user, "-v", "\(source.path):/src", "-w", path.isEmpty ? "/src" : "/src/\(path)",
                     "-e", "HOME=/tmp/home", "-e", "TZ=UTC", "-e", "LC_ALL=C.UTF-8", "-e", "SOURCE_DATE_EPOCH=315532800"]
                + (recipe.platform.map { ["--platform", $0] } ?? [])
                + [image, "sh", "-euc", "mkdir -p \"$HOME\"\n\(command)"])
        }
        try SourceStage.collect(recipe, from: folder, to: stage)
    }

    /// The files git tracks (what CI will check out), without `.git`; a folder outside git as it is.
    /// Returns the plugin's path inside the repository.
    private func export(_ plugin: URL, to source: URL) throws -> String {
        let fm = FileManager.default
        guard let prefix = try? Shell.text(["git", "-C", plugin.path, "rev-parse", "--show-prefix"]),
              let root = try? Shell.text(["git", "-C", plugin.path, "rev-parse", "--show-toplevel"]) else {
            printError("warning: \(plugin.path) is not in a git repository: every file in it is used")
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            for name in try fm.contentsOfDirectory(atPath: plugin.path) where name != ".git" {
                try fm.copyItem(at: plugin.appendingPathComponent(name), to: source.appendingPathComponent(name))
            }
            return ""
        }
        if let changes = try? Shell.text(["git", "-C", plugin.path, "status", "--porcelain", "--", "."]), !changes.isEmpty {
            printError("warning: there are changes that are not committed; the store builds the commit, not them")
        }
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Shell.run(["git", "-C", root, "checkout-index", "--all", "--force", "--prefix=\(source.path)/"])
        return prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
    }
}
