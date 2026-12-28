import DMCore
import Foundation

/// A create-task request may be for another plugin's engine (user decision 2026-12-23, the plugin's areas): the
/// interface that makes it names the engine, by the plugin's id. It has to have declared that
/// (`permissions.engines`, which the user saw when installing), and its login data does not go along.
extension PluginTaskProposal {
    @MainActor public func admitted(by registry: PluginRegistry) throws -> PluginTaskProposal {
        guard let name = engine else { return self }
        var out = self
        // The shared Task of the Gopeed extensions: only their results go there.
        if name == EngineRef.gopeed.id { throw EngineSelectionError.unknownEngine(name) }
        if let other = try registry.engine(named: name, by: plugin) {
            out.engine = other
            for i in files.indices { out.files[i].request = files[i].request.withoutLogin }
        }
        // Only the parameters that engine defined.
        if handle == nil, let owner = out.engine.flatMap(registry.plugin) {
            for i in files.indices { out.files[i].request = out.files[i].request.limited(to: owner.engineForm) }
        }
        return out
    }
}

extension PluginRegistry {
    /// The id of the other plugin's engine that `plugin` names; nil when it is a built-in one or its own.
    public func engine(named name: String, by plugin: InstalledPlugin) throws -> String? {
        if name.hasPrefix("builtin/") || name == plugin.engineRef?.id { return nil }
        // Under one manifest id the plugin's own source comes first ("official/unpack", "local/unpack").
        let found = enabledPlugins.filter { $0.engineRef != nil && ($0.id == name || $0.manifest.id == name) }
        let other = found.first { $0.id == name } ?? found.first { $0.namespace == plugin.namespace } ?? found.first
        let manifest = plugin.manifest
        let declared = Set([manifest.operation, manifest.runtime].compactMap { $0?.permissions.engines }.joined())
        guard declared.contains(name) || other.map({ declared.contains($0.id) || declared.contains($0.manifest.id) }) == true else {
            throw UserFacingError(L("\"\(manifest.name)\" doesn't declare that it uses the engine of \"\(other?.manifest.name ?? name)\" (permissions.engines)"))
        }
        if other == nil, let there = plugins.first(where: { ($0.id == name || $0.manifest.id == name) && isIncompatible($0.id) }) {
            throw UserFacingError(L("\"\(there.manifest.name)\": \(L("Not supported by this version"))"))
        }
        guard let other, let ref = other.engineRef else { throw UserFacingError(L("Install and enable the plug-in \"\(name)\" first; \"\(manifest.name)\" uses its engine")) }
        return ref.id
    }
}

extension TaskRequest {
    /// Without the login of the plugin that made it.
    public var withoutLogin: TaskRequest {
        var request = self
        request.cookies = nil
        request.headers = headers.filter { !["cookie", "authorization"].contains($0.key.lowercased()) }
        return request
    }
}
