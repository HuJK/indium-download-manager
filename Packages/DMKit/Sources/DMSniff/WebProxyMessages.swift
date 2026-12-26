// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

/// A request of a page through the proxy.
public struct WebProxyRequest: Sendable {
    /// The Linux user of the application whose data store sent it.
    public var uid: Int
    public var url: String
    public var method: String
    public var fields: [WebProxyHead.Field]
    /// Indium: the request's body (a form), for the handler's `answer`; nil when it has none.
    public var body: Data?

    public init(uid: Int, url: String, method: String, fields: [WebProxyHead.Field]) {
        self.uid = uid
        self.url = url
        self.method = method
        self.fields = fields
    }

    public func field(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// A main frame's document (WebKit's `Sec-Fetch-Dest`).
    public var document: Bool { field("Sec-Fetch-Dest")?.lowercased() == "document" }
    /// A page or frame load (Indium). WebKit sends `Sec-Fetch-Dest` to secure origins only, so a
    /// plain-HTTP request without it counts when it asks for HTML first, as navigations do (`fetch`
    /// and XHR ask for `*/*`).
    public var navigation: Bool {
        if let destination = field("Sec-Fetch-Dest")?.lowercased() { return ["document", "iframe"].contains(destination) }
        return field("Accept")?.lowercased().hasPrefix("text/html") == true
    }
    public var referrer: String? { field("Referer") }
}

/// An application's own response to a request: the proxy writes it as it comes.
public struct WebProxyAnswer: Sendable {
    public var status: Int
    public var fields: [WebProxyHead.Field]
    /// The body; an error ends the response short, which the page sees as a failed load.
    public var body: AsyncThrowingStream<Data, any Error>

    public init(status: Int, fields: [WebProxyHead.Field], body: AsyncThrowingStream<Data, any Error>) {
        self.status = status
        self.fields = fields
        self.body = body
    }
}

/// Where a taken-over response's body goes (Indium: plan section 10, takeover by the proxy).
public protocol WebProxySink: AnyObject, Sendable {
    /// Called first, with what stops the transfer (the app pauses or drops the download).
    func begin(cancel: @escaping @Sendable () -> Void)
    func receive(_ data: Data)
    /// The end: nil when the whole body arrived.
    func finish(_ error: (any Error)?)
}

/// What to do with a response whose head arrived (Indium).
public enum WebProxyDecision: Sendable {
    /// To the page, as always.
    case pass
    /// The body goes to the sink; the page gets the status and headers (with `X-Indium-Taken`)
    /// and then the connection closes without the body: a navigation's policy check sees the
    /// marker, a script reading the body gets an error.
    case take(any WebProxySink)
}

/// What the proxy asks the device's side about the requests it carries.
public protocol WebProxyHandler: AnyObject, Sendable {
    /// The application's response to `request`, or nil when the network answers it.
    func answer(_ request: WebProxyRequest) async -> WebProxyAnswer?
    /// Whether to go on with a server certificate (DER) the device does not trust.
    func proceed(_ request: WebProxyRequest, certificate: Data, error: WebProxyDistrust) async -> Bool
    /// A response from the network (not one the handler answered) whose head arrived: the
    /// app sees it (sniffing) and may take it over. `fields` are the server's, as received.
    func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision
    /// Indium: whether the app wants to see how the body of a response it passed begins.
    func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool
    /// The first bytes of such a body, decoded; the page gets them at the same time.
    func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data)
}

extension WebProxyHandler {
    public func wantsBeginning(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) -> Bool { false }
    public func began(_ request: WebProxyRequest, fields: [WebProxyHead.Field], with bytes: Data) {}
    public func responded(_ request: WebProxyRequest, status: Int, fields: [WebProxyHead.Field]) async -> WebProxyDecision {
        .pass
    }
}

/// The header that marks a response the app took over.
public let webProxyTakenField = "X-Indium-Taken"
