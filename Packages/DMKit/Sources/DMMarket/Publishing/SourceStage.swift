import Foundation

/// The files between a plugin's source and its bundle. Paths come from the recipe and the files from the
/// plugin's own build, so nothing here follows a symbolic link out of the working directory.
public enum SourceStage {
    /// `path` inside `root`, refusing one that goes through a symbolic link.
    static func resolve(_ path: String, in root: URL) throws -> URL {
        var url = root
        for part in path.split(separator: "/") where part != "." {
            url.appendPathComponent(String(part))
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
                throw MarketError.unsafePath("\(path) goes through a symbolic link")
            }
        }
        return url
    }

    /// Deletes what the recipe says is build output, so nothing committed is taken for a result.
    public static func clean(_ recipe: BuildRecipe, in plugin: URL) throws {
        for path in recipe.effectiveClean {
            let url = try resolve(path, in: plugin)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }

    /// Copies exactly what goes into the bundle to `stage` (created). The recipe itself stays out.
    public static func collect(_ recipe: BuildRecipe, from plugin: URL, to stage: URL) throws {
        let fm = FileManager.default
        let output = try resolve(recipe.effectiveOutputDir, in: plugin)
        var isFolder: ObjCBool = false
        guard fm.fileExists(atPath: output.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw MarketError.fileSystem("the build made no \"\(recipe.effectiveOutputDir)\" directory")
        }
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        let wanted = try recipe.include ?? fm.contentsOfDirectory(atPath: output.path).sorted()
        for path in wanted where !(recipe.include == nil && [".git", BuildRecipe.fileName].contains(path)) {
            let from = recipe.include == nil ? output.appendingPathComponent(path) : try resolve(path, in: output)
            guard fm.fileExists(atPath: from.path) else { throw MarketError.fileSystem("the build made no \"\(path)\"") }
            let to = stage.appendingPathComponent(path)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Links are copied as links; `TarArchive.pack` refuses them.
            try fm.copyItem(at: from, to: to)
        }
    }
}
