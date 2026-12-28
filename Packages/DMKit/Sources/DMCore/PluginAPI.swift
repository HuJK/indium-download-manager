import Foundation

/// What plug-ins are written against: `indium.*`, the functions of Wasm/wit/indium.wit, and `plugin.json`.
public enum PluginAPI {
    /// The first number goes up when a change may break a plug-in that was written before: something is gone, has another
    /// name or means something else. The second one when something was added, the third one when something was mended.
    public static let version = PluginAPIVersion(1, 0, 0)
}

/// `1.0.0`, always with its three numbers.
public struct PluginAPIVersion: Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public let major, minor, patch: Int

    public init(_ major: Int, _ minor: Int, _ patch: Int) { (self.major, self.minor, self.patch) = (major, minor, patch) }

    public init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in Int(part).flatMap { String($0) == part && $0 >= 0 ? $0 : nil } }
        guard parts.count == 3, numbers.count == 3 else { return nil }
        self.init(numbers[0], numbers[1], numbers[2])
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (a: Self, b: Self) -> Bool { (a.major, a.minor, a.patch) < (b.major, b.minor, b.patch) }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let version = Self(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\"\(text)\" is not an API version like \"1.0.0\""))
        }
        self = version
    }

    public func encode(to encoder: Encoder) throws {
        var one = encoder.singleValueContainer()
        try one.encode(description)
    }
}

/// The versions a plug-in works with (`apiVersion` in `plugin.json`): `"1.2.0"`, or `{ "min": "1.2.0", "max": "2.0.0" }`.
/// Those after `max` with the same first number are among them: they only have more.
public struct PluginAPIRange: Codable, Hashable, Sendable, CustomStringConvertible {
    public let min: PluginAPIVersion
    public let max: PluginAPIVersion

    /// Of a plug-in that does not say.
    public static let first = PluginAPIRange(min: PluginAPIVersion(1, 0, 0), max: PluginAPIVersion(1, 0, 0))

    init(min: PluginAPIVersion, max: PluginAPIVersion) { (self.min, self.max) = (min, max) }

    public func contains(_ version: PluginAPIVersion) -> Bool { min <= version && version.major <= max.major }

    public var description: String { min == max ? "\(min)" : "\(min)-\(max)" }

    private enum CodingKeys: String, CodingKey { case min, max }

    public init(from decoder: Decoder) throws {
        if let both = try? decoder.container(keyedBy: CodingKeys.self) {
            (min, max) = (try both.decode(PluginAPIVersion.self, forKey: .min), try both.decode(PluginAPIVersion.self, forKey: .max))
        } else {
            min = try decoder.singleValueContainer().decode(PluginAPIVersion.self)
            max = min
        }
        guard min <= max else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "apiVersion: \(min) is after \(max)"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if min == max {
            var one = encoder.singleValueContainer()
            try one.encode(min)
        } else {
            var both = encoder.container(keyedBy: CodingKeys.self)
            try both.encode(min, forKey: .min)
            try both.encode(max, forKey: .max)
        }
    }
}

extension PluginManifest {
    /// Whether it works with this version of the API. What the app itself converted (`compat`) always does.
    public func runs(on api: PluginAPIVersion) -> Bool { compat != nil || (apiVersion ?? .first).contains(api) }

    func check(api: PluginAPIVersion) throws {
        guard !runs(on: api) else { return }
        throw UserFacingError(L("\"\(name)\" needs plug-in API \((apiVersion ?? .first).description); this version has \(api.description)"))
    }
}
