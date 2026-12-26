// SPDX-License-Identifier: GPL-3.0-or-later
// Indium's addition to the proxy (not in iDroid's WebProxyServer).

import Foundation

/// The content codings the proxy can undo. A request through the proxy asks the server only for
/// these, so a response the app takes over can reach its sink as the file the server meant;
/// a response the page gets keeps its coding, which WebKit undoes itself.
public enum WebProxyContentCoding {
    public static let decodable: Set<String> = ["gzip", "x-gzip", "deflate", "br"]

    /// `Accept-Encoding` with only the codings the proxy undoes; nil when none is left (identity).
    public static func acceptable(_ value: String) -> String? {
        let kept = value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { item in
            let name = item.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            return decodable.contains(name) || name == "identity"
        }
        return kept.isEmpty ? nil : kept.joined(separator: ", ")
    }

    /// A response's codings in the order they were applied; empty for identity.
    public static func codings(_ fields: [WebProxyHead.Field]) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame }
            .flatMap { $0.value.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && $0 != "identity" }
    }

    /// Whether the proxy can hand a response's body on decoded: no coding, or one it undoes.
    public static func canDecode(_ fields: [WebProxyHead.Field]) -> Bool {
        let all = codings(fields)
        return all.isEmpty || (all.count == 1 && decodable.contains(all[0]))
    }
}
