import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// One HTTP request a program asks for (`http.fetch`; `fetch` in a script goes the same way).
struct FetchCall: Sendable {
    var request: HTTPRequest
    var redirect: HTTPFetch.RedirectMode
    var policy: NetworkPolicy
    var jar: CookieJar?
    static let maxResponseSize = 64 << 20

    /// `{ url, method, headers, body (base64), credentials, redirect, proxy, fingerprint, skipVerify, timeout }`.
    init(wire params: JSHostValue, policy: NetworkPolicy, jar: CookieJar?) throws {
        guard let raw = params["url"]?.stringValue, let url = URL(string: raw) else {
            throw JSHostError.typeError("invalid URL: \(params["url"]?.stringValue ?? "")")
        }
        request = HTTPRequest(url: url, method: params["method"]?.stringValue?.uppercased() ?? "GET", timeout: params["timeout"]?.doubleValue ?? 60)
        if case .object(let fields)? = params["headers"] {
            for (name, value) in fields.sorted(by: { $0.key < $1.key }) { request.headers.append(HTTPHeader(name, value.stringValue ?? "")) }
        } else {
            for pair in params["headers"]?.arrayValue ?? [] {
                if let name = pair.arrayValue?.first?.stringValue, let value = pair.arrayValue?.last?.stringValue { request.headers.append(HTTPHeader(name, value)) }
            }
        }
        if let body = params["body"]?.stringValue {
            guard let data = Data(base64Encoded: body) else { throw JSHostError.typeError("invalid request body") }
            request.body = data
        }
        redirect = params["redirect"]?.stringValue.flatMap(HTTPFetch.RedirectMode.init(rawValue:)) ?? .follow
        self.policy = policy
        do {
            let connection = try ConnectionOptions(readingProxy: params["proxy"]?.stringValue, fingerprint: params["fingerprint"]?.stringValue,
                                                   skipVerify: params["skipVerify"]?.boolValue == true)
            if !connection.isEmpty { request.connection = connection }
        } catch let error as UserFacingError { throw JSHostError.typeError(error.message) }
        if params["credentials"]?.stringValue == TaskRequest.jar { self.jar = try Self.login(jar, for: request) }
    }

    /// The login, for a request that wants it.
    static func login(_ jar: CookieJar?, for request: HTTPRequest) throws -> CookieJar {
        guard let jar else { throw JSHostError.typeError("credentials: 'jar' needs permissions.cookies 'managed' or 'read'") }
        guard request.value(forHeader: "Cookie") == nil else { throw JSHostError.typeError("a Cookie header cannot be set with credentials: 'jar'") }
        return jar
    }

    func run(_ transport: any HTTPTransport) async throws -> HTTPFetch.Response {
        final class Running: @unchecked Sendable { var fetch: HTTPFetch? }
        let running = Running()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                running.fetch = HTTPFetch(request: request, redirectMode: redirect, transport: transport, policy: policy,
                                          maxResponseSize: Self.maxResponseSize, cookieJar: jar) { continuation.resume(with: $0) }
                running.fetch?.start()
            }
        } onCancel: {
            Task { @MainActor in running.fetch?.cancel() }
        }
    }
}
