import Foundation

/// What a market's reviewer wrote for a plugin (`permissions` in the signed index) is the limit of what
/// the plugin may do, whatever its own `plugin.json` says (plan section 15, the signed entry decides the permissions).
extension AreaPermissions {
    /// From the index's JSON. The first format had `navigate` at the top level.
    public init(reviewed data: Data) throws {
        struct First: Decodable { var navigate: [HostPattern]? }
        self = try JSONDecoder().decode(AreaPermissions.self, from: data)
        if web == nil, let navigate = try JSONDecoder().decode(First.self, from: data).navigate, !navigate.isEmpty {
            web = WebPermissions(navigate: navigate)
        }
    }

    /// The part of these permissions that `limit` has too.
    public func limited(to limit: AreaPermissions) -> AreaPermissions {
        var out = self
        out.network = HostPattern.common(network, limit.network)
        out.cookies = min(cookies, limit.cookies)
        // Turning custody off gives the plugin its login: that needs review like `read`.
        out.cookiesAdjustable = cookiesAdjustable && (limit.cookiesAdjustable || limit.cookies == .read)
        out.web = limit.web.flatMap { web?.limited(to: $0) }
        out.sockets = sockets.filter(limit.sockets.contains)
        out.firewall = firewall?.limited(to: limit.rules)
        out.tasks = tasks && limit.tasks
        out.engines = engines.filter(limit.engines.contains)
        out.storage = storage && limit.storage
        return out
    }

    /// What these ask for beyond `limit`, one line each as they are written in the manifest; empty: nothing.
    public func beyond(_ limit: AreaPermissions) -> [String] {
        var out: [String] = []
        func hosts(_ name: String, _ asked: [HostPattern], _ allowed: [HostPattern]) {
            let more = asked.filter { host in !allowed.contains { $0.covers(host) } }
            if !more.isEmpty { out.append("\(name): " + more.map(\.raw).joined(separator: ", ")) }
        }
        hosts("network", network, limit.network)
        // With sockets a login that is only used is as good as read: the first time both are there is news, too.
        if readsCookies, !limit.readsCookies { out.append("cookies: read") } else if cookies > limit.cookies { out.append("cookies: \(cookies.rawValue)") }
        if cookiesAdjustable, !limit.cookiesAdjustable, limit.cookies != .read { out.append("cookiesAdjustable") }
        if let web {
            let allowed = limit.web
            hosts("web.navigate", web.navigate, allowed?.navigate ?? [])
            if web.script == "page", allowed?.script != "page" {
                out.append("web.script: page")
            } else if web.script != nil, allowed?.script == nil {
                out.append("web.script: \(web.script ?? "")")
            }
            let sniffed = (web.sniff ?? []).filter { !(allowed?.sniffs($0) ?? false) }
            if !sniffed.isEmpty { out.append("web.sniff: " + sniffed.joined(separator: ", ")) }
            if web.leaving != .off, allowed?.leaving ?? .off == .off { out.append("web.openApps") }
            if allowed?.hiddenOnly == true, web.hiddenOnly != true { out.append("web.hiddenOnly") }
            if allowed == nil, out.allSatisfy({ !$0.hasPrefix("web") }) { out.append("web") }
        }
        let sockets = sockets.filter { !limit.sockets.contains($0) }
        if !sockets.isEmpty { out.append("sockets: " + sockets.joined(separator: ", ")) }
        if let more = firewall?.beyond(limit.rules), !more.isEmpty { out.append("firewall: " + more.joined(separator: ", ")) }
        if tasks, !limit.tasks { out.append("tasks") }
        let engines = engines.filter { !limit.engines.contains($0) }
        if !engines.isEmpty { out.append("engines: " + engines.joined(separator: ", ")) }
        if storage, !limit.storage { out.append("storage") }
        return out
    }

    /// Both together: what a plugin may do in any of its areas.
    func joined(_ other: AreaPermissions) -> AreaPermissions {
        var out = self
        out.network += other.network.filter { !network.contains($0) }
        out.cookies = max(cookies, other.cookies)
        out.cookiesAdjustable = cookiesAdjustable || other.cookiesAdjustable
        if let more = other.web {
            var mine = web ?? more
            mine.navigate += more.navigate.filter { !mine.navigate.contains($0) }
            if more.script == "page" || mine.script == nil { mine.script = more.script }
            let sniff = (mine.sniff ?? []) + (more.sniff ?? []).filter { !(mine.sniff ?? []).contains($0) }
            mine.sniff = sniff.isEmpty ? nil : sniff
            if mine.leaving == .off { mine.openApps = more.openApps }
            // Only as long as every area opens hidden pages only.
            if web != nil { mine.hiddenOnly = mine.hiddenOnly == true && more.hiddenOnly == true ? true : nil }
            mine.downloads = mine.downloads ?? more.downloads
            out.web = mine
        }
        out.sockets += other.sockets.filter { !sockets.contains($0) }
        if let more = other.firewall { out.firewall = firewall.map { more.after($0) } ?? more }
        out.tasks = tasks || other.tasks
        out.engines += other.engines.filter { !engines.contains($0) }
        out.storage = storage || other.storage
        return out
    }
}

extension FirewallRules {
    /// The rules that drop, and those that allow no more than `limit` does.
    func limited(to limit: FirewallRules) -> FirewallRules {
        FirewallRules(packets: packets.filter { rule in rule.action == .drop || limit.packets.contains { $0.covers(rule) } },
                      names: names.compactMap { rule in
                          guard rule.action == .allow else { return rule }
                          let hosts = HostPattern.common(rule.hosts, limit.allowedNames)
                          return hosts.isEmpty ? nil : Name(id: rule.id, hosts: hosts, action: .allow)
                      }, fallback: .drop)
    }

    func beyond(_ limit: FirewallRules) -> [String] {
        let hosts = allowedNames.filter { host in !limit.allowedNames.contains { $0.covers(host) } }
        let packets = packets.filter { rule in rule.action == .allow && !limit.packets.contains { $0.covers(rule) } }
        return hosts.map(\.raw) + packets.map { "\($0.direction.rawValue) \($0.transport.rawValue) " + $0.endpoints.map(\.description).joined(separator: " ") }
    }

    private var allowedNames: [HostPattern] { names.filter { $0.action == .allow }.flatMap(\.hosts) }
}

extension FirewallRules.Packet {
    /// Allows all that `other` allows. Networks are compared as written, or against every address.
    func covers(_ other: Self) -> Bool {
        action == .allow && direction == other.direction && (transport == .any || transport == other.transport)
            && other.endpoints.allSatisfy { asked in
                endpoints.contains { ($0.network == nil || $0.network == asked.network) && $0.ports.lowerBound <= asked.ports.lowerBound && $0.ports.upperBound >= asked.ports.upperBound }
            }
    }
}

extension WebPermissions {
    func limited(to limit: WebPermissions) -> WebPermissions {
        var out = self
        out.navigate = HostPattern.common(navigate, limit.navigate)
        if limit.script == nil { out.script = nil } else if limit.script != "page", script != nil { out.script = limit.script }
        out.sniff = sniff.map { asked in
            asked.contains("all") && !limit.sniffs("all") ? (limit.sniff ?? []) : asked.filter(limit.sniffs)
        }
        if limit.leaving == .off { out.openApps = nil }
        out.hiddenOnly = hiddenOnly == true || limit.hiddenOnly == true ? true : nil
        return out
    }
}

extension CookieAccess: Comparable {
    private var rank: Int {
        switch self {
        case .none: return 0
        case .managed: return 1
        case .read: return 2
        }
    }

    public static func < (a: CookieAccess, b: CookieAccess) -> Bool { a.rank < b.rank }
}

extension HostPattern {
    /// Every host `other` matches, this one matches too.
    public func covers(_ other: HostPattern) -> Bool {
        if raw == "*" || raw == other.raw { return true }
        guard raw.hasPrefix("*."), other.raw != "*" else { return false }
        let domain = String(raw.dropFirst(2))
        let name = other.raw.hasPrefix("*.") ? String(other.raw.dropFirst(2)) : other.raw
        return name == domain || name.hasSuffix("." + domain)
    }

    /// The hosts both lists match.
    static func common(_ a: [HostPattern], _ b: [HostPattern]) -> [HostPattern] {
        var out = a.filter { host in b.contains { $0.covers(host) } }
        out += b.filter { host in !out.contains(host) && a.contains { $0.covers(host) } }
        return out
    }
}

extension PluginManifest {
    /// Everything the plugin may do, over its areas.
    public var allPermissions: AreaPermissions {
        [operation, engine, runtime].compactMap { $0?.permissions }.reduce(AreaPermissions()) { $0.joined($1) }
    }

    /// Whether the programs of an area may read the cookies the plugin's login has for a site: one the area may connect to.
    /// (Areas are apart, but what they keep is not: sockets in one count for all.)
    public func readsCookies(of host: String, in area: AreaPermissions) -> Bool {
        area.cookies != .none && allPermissions.readsCookies && area.rules.action(name: host) == .allow
    }

    /// Holds every area to what the market reviewed. A converted extension or userscript never wrote
    /// permissions of its own: its conversion decides them, and the review is about the hosts.
    public mutating func limit(to reviewed: AreaPermissions) {
        let converted = compat != nil, gopeed = isGopeedCompat
        func held(_ area: PluginArea?) -> PluginArea? {
            guard var area else { return nil }
            guard converted else {
                area.permissions = area.permissions.limited(to: reviewed)
                return area
            }
            area.permissions.network = HostPattern.common(area.permissions.network, reviewed.network)
            if gopeed, var web = area.permissions.web {
                web.navigate = HostPattern.common(web.navigate, reviewed.navigate.isEmpty ? reviewed.network : reviewed.navigate)
                area.permissions.web = web
            }
            return area
        }
        operation = held(operation)
        engine = held(engine)
        runtime = held(runtime)
    }

    /// What the plugin's own manifest asks for beyond the review. A converted one asks for nothing.
    public func beyond(_ reviewed: AreaPermissions) -> [String] { compat == nil ? allPermissions.beyond(reviewed) : [] }
}
