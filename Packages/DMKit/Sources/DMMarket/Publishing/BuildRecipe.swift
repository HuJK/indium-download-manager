import Foundation

/// How a plugin's source becomes its bundle: `indium-build.json` in the plugin's own repository, so the
/// author and the store's CI run the very same thing (plan section 15, how a plugin is published). For a repository
/// that cannot be changed (a ported extension) the registry entry's `build` says it instead.
public struct BuildRecipe: Codable, Hashable, Sendable {
    public static let fileName = "indium-build.json"

    /// Container image the command runs in, pinned by digest ("docker.io/library/node@sha256:...").
    public var image: String?
    /// "linux/amd64" or "linux/arm64", when the result depends on it.
    public var platform: String?
    /// Shell command run in the plugin's directory, e.g. "npm ci --ignore-scripts && npm run build".
    /// Nil: the files are packed as they are.
    public var command: String?
    /// Directory (relative to the plugin's) that becomes the bundle root. Default ".".
    public var outputDir: String?
    /// If set, only these paths (relative to outputDir) go into the bundle.
    public var include: [String]?
    /// Deleted before the build so committed build output is never trusted.
    /// Defaults to [outputDir] when outputDir is not ".".
    public var clean: [String]?

    public init(image: String? = nil, platform: String? = nil, command: String? = nil, outputDir: String? = nil,
                include: [String]? = nil, clean: [String]? = nil) {
        self.image = image
        self.platform = platform
        self.command = command
        self.outputDir = outputDir
        self.include = include
        self.clean = clean
    }

    static let knownKeys: Set<String> = ["image", "platform", "command", "outputDir", "include", "clean", "$schema", "_comment"]

    public var effectiveOutputDir: String { outputDir ?? "." }

    public var effectiveClean: [String] {
        if let clean { return clean }
        return effectiveOutputDir == "." || command == nil ? [] : [effectiveOutputDir]
    }

    /// Reads the recipe in a plugin directory; nil when it has none.
    public static func load(from directory: URL) throws -> BuildRecipe? {
        let file = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: file) else { return nil }
        do {
            // A misspelt key would change the result without a word.
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            if let unknown = object.keys.sorted().first(where: { !knownKeys.contains($0) }) {
                throw MarketError.invalidRegistryEntry(file: fileName, reason: "unknown key \"\(unknown)\"")
            }
            let recipe = try JSONDecoder().decode(BuildRecipe.self, from: data)
            try recipe.validate(file: fileName)
            return recipe
        } catch let error as MarketError {
            throw error
        } catch {
            throw MarketError.invalidRegistryEntry(file: fileName, reason: String(describing: error))
        }
    }

    func validate(file: String) throws {
        func check(_ condition: Bool, _ reason: String) throws {
            if !condition { throw MarketError.invalidRegistryEntry(file: file, reason: reason) }
        }
        try check(effectiveOutputDir == "." || MarketValidation.isSafeRelativePath(effectiveOutputDir),
                  "outputDir must be a relative path")
        for path in (include ?? []) + effectiveClean {
            try check(MarketValidation.isSafeRelativePath(path), "build paths must be relative: \(path)")
        }
        try check(platform == nil || ["linux/amd64", "linux/arm64"].contains(platform!), "platform must be linux/amd64 or linux/arm64")
        guard command != nil else { return }
        try check(image.map(Self.isPinned) ?? false,
                  "a build command needs an \"image\" pinned by digest, e.g. docker.io/library/node@sha256:... (a tag can move)")
        try check(!effectiveClean.isEmpty, "\"clean\" is required when outputDir is \".\" (committed output is never trusted)")
    }

    private static func isPinned(_ image: String) -> Bool {
        let parts = image.components(separatedBy: "@sha256:")
        return parts.count == 2 && !parts[0].isEmpty && !parts[0].hasPrefix("-")
            && parts[0].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "./_:-".contains($0)) }
            && MarketValidation.isLowerHex(parts[1], length: 64)
    }
}
