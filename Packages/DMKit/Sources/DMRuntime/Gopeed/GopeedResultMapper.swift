import DMCore
import Foundation

/// Converts between TaskRequest and Gopeed's `{ url, extra: { header, method, body }, labels }`,
/// and turns `ctx.res` into a sanitized ResolvedResource.
enum GopeedResultMapper {
    static func requestJSON(_ request: TaskRequest) -> JSHostValue {
        var extra: [String: JSHostValue] = [
            "method": .string(request.method),
            "header": .object(request.headers.mapValues { .string($0) }),
        ]
        if let body = request.body { extra["body"] = .string(body) }
        return [
            "url": .string(LinkText.text(of: request.url)),
            "rawUrl": .string(LinkText.text(of: request.rawURL ?? request.url)),
            "extra": .object(extra),
            "labels": .object(request.labels.mapValues { .string($0) }),
            "proxy": proxyJSON(request.connection.proxy),
            "skipVerifyCert": .bool(request.connection.skipVerify),
        ]
    }

    /// Gopeed's `proxy`: `mode` is `follow` (what is set for everything), `none` or `custom`, the last with an address.
    private static func proxyJSON(_ proxy: String?) -> JSHostValue {
        guard let proxy else { return ["mode": .string("follow")] }
        guard proxy != ConnectionOptions.noProxy, let parts = URLComponents(string: proxy) else { return ["mode": .string("none")] }
        let host = (parts.host ?? "") + (parts.port.map { ":\($0)" } ?? "")
        // What it is called there: the names are looked up by the proxy either way.
        return ["mode": .string("custom"), "scheme": .string(parts.scheme == "socks5h" ? "socks5" : parts.scheme ?? "http"), "host": .string(host),
                "usr": .string(parts.user ?? ""), "pwd": .string(parts.password ?? "")]
    }

    private static func proxy(from value: JSHostValue?) -> String? {
        guard let object = value?.objectValue else { return nil }
        let host = scalarString(object["host"]) ?? ""
        switch scalarString(object["mode"]) {
        case "none": return ConnectionOptions.noProxy
        case "custom" where !host.isEmpty: break
        default: return nil
        }
        var parts = URLComponents(string: (scalarString(object["scheme"]).flatMap { $0.isEmpty ? nil : $0 } ?? "http") + "://" + host)
        if let user = scalarString(object["usr"]), !user.isEmpty { parts?.user = user }
        if let password = scalarString(object["pwd"]), !password.isEmpty { parts?.password = password }
        return parts?.string.flatMap { ConnectionOptions.proxy($0) }
    }

    /// `result` is `{ req: ctx.req, res: ctx.res }` after the handlers ran.
    static func resource(from result: JSHostValue, original: TaskRequest,
                         warn: (String) -> Void) -> ResolvedResource? {
        // Handlers may have edited ctx.req; files without their own req inherit the edited one.
        let base = request(from: result["req"], relativeTo: original.url, inheritedLabels: [:]) ?? original
        guard let res = result["res"]?.objectValue else { return nil }
        guard let files = res["files"]?.arrayValue, !files.isEmpty else {
            warn("ctx.res has no files")
            return nil
        }
        var resolved: [ResolvedFile] = []
        for (index, item) in files.enumerated() {
            guard let file = item.objectValue else {
                warn("ctx.res.files[\(index)] is not an object")
                continue
            }
            let fileRequest: TaskRequest
            if let req = file["req"], req.objectValue != nil {
                guard let parsed = request(from: req, relativeTo: base.url, inheritedLabels: base.labels) else {
                    warn("ctx.res.files[\(index)].req has no valid url")
                    continue
                }
                fileRequest = parsed
            } else {
                fileRequest = base
            }
            let name = scalarString(file["name"]).map { FileNames.sanitize($0, fallback: "") }.flatMap { $0.isEmpty ? nil : $0 }
                ?? FileNames.name(from: fileRequest.url)
                ?? "file-\(index + 1)"
            let size = file["size"]?.doubleValue.flatMap { $0 >= 0 && $0.isFinite ? Int64($0) : nil }
            resolved.append(ResolvedFile(name: name, path: FileNames.sanitizePath(scalarString(file["path"]) ?? ""),
                                         size: size, request: fileRequest))
        }
        guard !resolved.isEmpty else { return nil }
        let folder = scalarString(res["name"]).map { FileNames.sanitize($0, fallback: "") }.flatMap { $0.isEmpty ? nil : $0 }
        return ResolvedResource(name: folder, files: resolved)
    }

    /// Parses a Gopeed request object. `inheritedLabels` are merged under the request's own labels.
    static func request(from value: JSHostValue?, relativeTo base: URL,
                        inheritedLabels: [String: String]) -> TaskRequest? {
        guard let object = value?.objectValue, let raw = scalarString(object["url"]), !raw.isEmpty,
              let url = LinkText.url(raw, relativeTo: base), url.scheme != nil else { return nil }
        let extra = object["extra"]
        let method = scalarString(extra?["method"]).map { $0.uppercased() }.flatMap { $0.isEmpty ? nil : $0 } ?? "GET"
        let headers = (extra?["header"]?.objectValue ?? [:]).compactMapValues(scalarString)
        let body = scalarString(extra?["body"])
        var labels = inheritedLabels
        for (key, value) in object["labels"]?.objectValue ?? [:] {
            if let text = scalarString(value) { labels[key] = text }
        }
        let rawURL = scalarString(object["rawUrl"]).flatMap { URL(string: $0, relativeTo: base)?.absoluteURL }
        return TaskRequest(url: url, method: method, headers: headers, body: body, labels: labels,
                           rawURL: rawURL == url ? nil : rawURL,
                           connection: ConnectionOptions(proxy: proxy(from: object["proxy"]), skipVerify: object["skipVerifyCert"]?.boolValue ?? false))
    }

    private static func scalarString(_ value: JSHostValue?) -> String? {
        switch value {
        case .string(let s): return s
        case .number(let n): return n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }
}
