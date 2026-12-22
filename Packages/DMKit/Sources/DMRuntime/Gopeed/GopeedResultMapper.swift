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
            "url": .string(request.url.absoluteString),
            "rawUrl": .string((request.rawURL ?? request.url).absoluteString),
            "extra": .object(extra),
            "labels": .object(request.labels.mapValues { .string($0) }),
        ]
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
              let url = URL(string: raw, relativeTo: base)?.absoluteURL, url.scheme != nil else { return nil }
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
                           rawURL: rawURL == url ? nil : rawURL)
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
