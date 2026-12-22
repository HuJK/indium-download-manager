import Foundation

public struct MarketInfo: Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var homepage: String?

    public init(id: String, name: String, homepage: String? = nil) {
        self.id = id
        self.name = name
        self.homepage = homepage
    }
}

/// The signed market index (index.json). Dates are ISO-8601 strings in JSON whatever the coder settings.
public struct MarketIndex: Hashable, Sendable {
    public static let currentSchema = 1

    public var schema: Int
    public var market: MarketInfo
    /// Grows with every publish; clients refuse an index older than the newest one they have seen.
    public var serial: Int
    public var generatedAt: Date
    public var expiresAt: Date
    /// Every plugin the market has ever listed; pulled ones stay with `minimumVersion` set.
    public var plugins: [MarketEntry]

    public init(schema: Int = MarketIndex.currentSchema, market: MarketInfo, serial: Int, generatedAt: Date,
                expiresAt: Date, plugins: [MarketEntry]) {
        self.schema = schema
        self.market = market
        self.serial = serial
        self.generatedAt = generatedAt
        self.expiresAt = expiresAt
        self.plugins = plugins
    }

    public func fullID(of entry: MarketEntry) -> String { "\(market.id)/\(entry.id)" }

    public func entry(id: String) -> MarketEntry? { plugins.first { $0.id == id } }

    /// True when the market no longer allows this installed version.
    public func isRevoked(id: String, version: String) -> Bool { entry(id: id)?.revokes(version: version) ?? false }

    /// Each plugin's minimum version (ids local to the market), for `PluginRegistry.setMinimumVersions`.
    public var minimumVersions: [String: String] {
        var result: [String: String] = [:]
        for entry in plugins { if let minimum = entry.minimumVersion { result[entry.id] = minimum } }
        return result
    }

    /// The reason the market gave for each revocation (ids local to the market).
    public var revocationReasons: [String: String] {
        var result: [String: String] = [:]
        for entry in plugins where entry.minimumVersion != nil {
            if let reason = entry.revocationReason, !reason.isEmpty { result[entry.id] = reason }
        }
        return result
    }

    /// Entries the market still offers for installation.
    public var installablePlugins: [MarketEntry] { plugins.filter(\.isInstallable) }
}

extension MarketIndex: Codable {
    private enum CodingKeys: String, CodingKey {
        case schema, market, serial, generatedAt, expiresAt, plugins
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schema = try c.decode(Int.self, forKey: .schema)
        market = try c.decode(MarketInfo.self, forKey: .market)
        serial = try c.decode(Int.self, forKey: .serial)
        generatedAt = try Self.decodeDate(c, .generatedAt)
        expiresAt = try Self.decodeDate(c, .expiresAt)
        plugins = try c.decode([MarketEntry].self, forKey: .plugins)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(market, forKey: .market)
        try c.encode(serial, forKey: .serial)
        try c.encode(MarketDate.format(generatedAt), forKey: .generatedAt)
        try c.encode(MarketDate.format(expiresAt), forKey: .expiresAt)
        try c.encode(plugins, forKey: .plugins)
    }

    private static func decodeDate(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> Date {
        let string = try c.decode(String.self, forKey: key)
        guard let date = MarketDate.parse(string) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "not an ISO-8601 date: \(string)")
        }
        return date
    }
}

extension MarketIndex {
    /// Decodes and validates index.json. Only call this on bytes whose signature has been verified.
    public static func decode(_ data: Data) throws -> MarketIndex {
        struct SchemaProbe: Decodable { var schema: Int }
        let decoder = JSONDecoder()
        do {
            let probe = try decoder.decode(SchemaProbe.self, from: data)
            guard probe.schema == currentSchema else { throw MarketError.unsupportedSchema(probe.schema) }
            let index = try decoder.decode(MarketIndex.self, from: data)
            try index.validate()
            return index
        } catch let error as MarketError {
            throw error
        } catch {
            throw MarketError.invalidIndex(String(describing: error))
        }
    }

    /// The canonical bytes market-tool writes: pretty-printed, sorted keys, unescaped slashes.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    public func validate() throws {
        guard schema == Self.currentSchema else { throw MarketError.unsupportedSchema(schema) }
        guard MarketValidation.isValidID(market.id) else { throw MarketError.invalidIndex("invalid market id \"\(market.id)\"") }
        guard serial >= 0 else { throw MarketError.invalidIndex("negative serial") }
        var seen = Set<String>()
        for entry in plugins {
            try entry.validate()
            guard seen.insert(entry.id).inserted else { throw MarketError.invalidIndex("plugin \"\(entry.id)\" listed twice") }
        }
    }
}
