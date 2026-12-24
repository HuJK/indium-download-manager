#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The host ops the Web API prelude is built on.
extension JSEngine {
    func installStandardOps(_ configuration: JSRuntimeConfiguration, bodies: BodyStore) {
        let logger = configuration.logger
        syncOps["log"] = { args in
            let level = args["level"]?.stringValue.flatMap(PluginLogLevel.init(rawValue:)) ?? .info
            logger(level, args["message"]?.stringValue ?? "")
            return .null
        }

        syncOps["crypto.getRandomValues"] = { args in
            let count = args["length"]?.intValue ?? 0
            guard (0...65536).contains(count) else {
                throw JSHostError("QuotaExceededError", "getRandomValues length \(count) exceeds 65536")
            }
            // The system generator is a CSPRNG on every platform we build for
            // (arc4random_buf on Apple, getrandom on Linux and Android, BCryptGenRandom on Windows).
            var generator = SystemRandomNumberGenerator()
            var bytes = [UInt8]()
            bytes.reserveCapacity(count + 7)
            while bytes.count < count {
                withUnsafeBytes(of: generator.next() as UInt64) { bytes.append(contentsOf: $0) }
            }
            bytes.removeLast(bytes.count - count)
            return .string(Data(bytes).base64EncodedString())
        }

        // crypto.subtle.digest
        syncOps["crypto.digest"] = { args in
            guard let data = args["data"]?.stringValue.flatMap({ Data(base64Encoded: $0) }) else {
                throw JSHostError.typeError("digest expects bytes")
            }
            let digest: Data
            switch args["algorithm"]?.stringValue {
            case "SHA-1": digest = Data(Insecure.SHA1.hash(data: data))
            case "SHA-256": digest = Data(SHA256.hash(data: data))
            case "SHA-384": digest = Data(SHA384.hash(data: data))
            case "SHA-512": digest = Data(SHA512.hash(data: data))
            default: throw JSHostError("NotSupportedError", "Unrecognized algorithm name")
            }
            return .string(digest.base64EncodedString())
        }

        asyncOps["sleep"] = { [executor] args, completion in
            let ms = max(0, args["ms"]?.doubleValue ?? 0)
            let timer = executor.schedule(after: ms / 1000) { completion(.success(.null)) }
            return { executor.cancel(timer: timer) }
        }

        installBodyOps(bodies)
        installFetch(configuration, bodies: bodies)
    }

    private func installBodyOps(_ bodies: BodyStore) {
        syncOps["body.read"] = { args in
            guard let id = args["id"]?.intValue, let data = bodies.take(id) else {
                throw JSHostError.typeError("body has already been consumed")
            }
            if args["as"]?.stringValue == "base64" { return .string(data.base64EncodedString()) }
            // Response.text() decodes as UTF-8, dropping a BOM and replacing invalid sequences.
            let bom = Data([0xEF, 0xBB, 0xBF])
            let text = data.starts(with: bom) ? data.dropFirst(3) : data[...]
            return .string(String(decoding: text, as: UTF8.self))
        }
        syncOps["body.clone"] = { args in
            guard let id = args["id"]?.intValue, let copy = bodies.clone(id) else {
                throw JSHostError.typeError("body has already been consumed")
            }
            return .number(Double(copy))
        }
        syncOps["body.release"] = { args in
            if let id = args["id"]?.intValue { _ = bodies.take(id) }
            return .null
        }
    }

    private func installFetch(_ configuration: JSRuntimeConfiguration, bodies: BodyStore) {
        // Both ops run on the JS thread.
        var fingerprint = configuration.connection.fingerprint
        syncOps["fetch.fingerprint"] = { args in
            fingerprint = args["name"]?.stringValue.flatMap { ["", "none"].contains($0) ? nil : $0 }
            return .null
        }
        asyncOps["fetch"] = { args, completion in
            var request: HTTPRequest
            let mode: HTTPFetch.RedirectMode
            do {
                (request, mode) = try Self.makeRequest(args, defaultTimeout: configuration.defaultTimeout)
                let connection = try ConnectionOptions(readingProxy: args["proxy"]?.stringValue ?? configuration.connection.proxy,
                                                       fingerprint: args["fingerprint"]?.stringValue ?? fingerprint,
                                                       skipVerify: args["skipVerify"]?.boolValue ?? configuration.connection.skipVerify)
                if !connection.isEmpty { request.connection = connection }
            } catch let error as UserFacingError {
                completion(.failure(JSHostError.typeError(error.message)))
                return nil
            } catch {
                completion(.failure(error))
                return nil
            }
            var policy = configuration.network
            if let task = args["task"]?.stringValue {
                guard let rules = configuration.rulesOfTask?(task) else {
                    completion(.failure(JSHostError.typeError("task \(task) is not running here")))
                    return nil
                }
                policy = policy.adding(rules)
            }
            var jar: CookieJar?
            if args["credentials"]?.stringValue == "jar" {
                guard let cookieJar = configuration.cookieJar else {
                    completion(.failure(JSHostError.typeError("credentials: 'jar' needs permissions.cookies 'managed' or 'read'")))
                    return nil
                }
                guard request.value(forHeader: "Cookie") == nil else {
                    completion(.failure(JSHostError.typeError("a Cookie header cannot be set with credentials: 'jar'")))
                    return nil
                }
                jar = cookieJar
            }
            let fetch = HTTPFetch(request: request, redirectMode: mode, transport: configuration.transport,
                                  policy: policy, maxResponseSize: configuration.maxResponseSize,
                                  cookieJar: jar) { result in
                completion(result.map { response in
                    [
                        "status": .number(Double(response.status)),
                        "statusText": .string(response.statusText),
                        "url": .string(response.url.absoluteString),
                        "redirected": .bool(response.redirected),
                        "headers": .array(response.headers.map { [.string($0.0), .string($0.1)] }),
                        "bodyId": .number(Double(bodies.put(response.body))),
                    ]
                })
            }
            fetch.start()
            return { fetch.cancel() }
        }
    }

    /// Builds the first request of a fetch from `{url, method, headers: [[k, v]], bodyText | bodyBase64, redirect}`.
    private static func makeRequest(_ args: JSHostValue, defaultTimeout: TimeInterval) throws
        -> (HTTPRequest, HTTPFetch.RedirectMode) {
        guard let raw = args["url"]?.stringValue, let url = URL(string: raw) else {
            throw JSHostError.typeError("invalid URL: \(args["url"]?.stringValue ?? "")")
        }
        let timeout = args["timeout"]?.doubleValue.map { $0 / 1000 } ?? defaultTimeout
        // Plugins manage cookies themselves through headers; the transport never shares a cookie jar.
        var request = HTTPRequest(url: url, method: args["method"]?.stringValue?.uppercased() ?? "GET", timeout: timeout)
        for pair in args["headers"]?.arrayValue ?? [] {
            guard let name = pair.arrayValue?.first?.stringValue, let value = pair.arrayValue?.last?.stringValue else {
                continue
            }
            request.headers.append(HTTPHeader(name, value))
        }
        if let text = args["bodyText"]?.stringValue {
            request.body = Data(text.utf8)
        } else if let base64 = args["bodyBase64"]?.stringValue {
            guard let data = Data(base64Encoded: base64) else { throw JSHostError.typeError("invalid request body") }
            request.body = data
        }
        let mode = args["redirect"]?.stringValue.flatMap(HTTPFetch.RedirectMode.init(rawValue:)) ?? .follow
        return (request, mode)
    }
}
