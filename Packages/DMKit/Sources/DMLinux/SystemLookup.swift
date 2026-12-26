#if canImport(CIndiumLinux)
import Foundation
#if canImport(dnssd)
import dnssd
#elseif os(Windows)
import CNameLookup
#elseif os(Android)
import CLookup
#else
import CIndiumLinux
import Glibc
#endif

// `SystemLookup`: one question of a container's to the system's own resolver, in the words of each system.

#if os(Windows)
/// One question to the system's resolver (the DNS client service), which knows VPNs, name rules and caches.
enum SystemLookup {
    /// Each waits for its answer.
    private static let queue = DispatchQueue(label: "indium.linux.lookup", qos: .userInitiated, attributes: .concurrent)

    private final class Found { var records: [DNSMessage.Record] = [] }

    static func run(_ question: DNSMessage.Question, multicast: Bool, _ done: @escaping @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void) {
        // The system takes a name as text: one with a dot inside a label would be another.
        guard !question.labels.isEmpty, question.labels.allSatisfy({ !$0.contains(UInt8(ascii: ".")) && !$0.contains(0) }) else { return done(.failed, []) }
        queue.async {
            let found = Found()
            let code = indium_name_lookup(question.name, question.type, { context, type, ttl, data, size in
                Unmanaged<Found>.fromOpaque(context!).takeUnretainedValue().records.append(.init(type: type, ttl: ttl, data: Data(bytes: data!, count: size)))
            }, Unmanaged.passUnretained(found).toOpaque())
            switch code {
            case 0: done(.none, found.records)
            // Over mDNS nobody says that a name does not exist: silence means it does not.
            case 2 where !multicast: done(.failed, [])
            default: done(.noSuchName, [])
            }
        }
    }
}
#elseif canImport(Darwin)
/// One question to the system's resolver (mDNSResponder), which knows VPNs, DNS profiles and caches.
final class SystemLookup: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "indium.linux.lookup", qos: .userInitiated)

    private let question: DNSMessage.Question
    /// Asked over mDNS, where nobody says that a name does not exist: silence means it does not.
    /// Programs add the machine's own domain (`.local`) to names that were not found, so this must be short.
    private let multicast: Bool
    private let done: @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void
    private var service: DNSServiceRef?
    private var records: [DNSMessage.Record] = []
    /// Kept while the system may still call back.
    private var keep: SystemLookup?

    private init(_ question: DNSMessage.Question, _ multicast: Bool, _ done: @escaping @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void) {
        self.question = question
        self.multicast = multicast
        self.done = done
    }

    static func run(_ question: DNSMessage.Question, multicast: Bool, _ done: @escaping @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void) {
        queue.async { SystemLookup(question, multicast, done).start() }
    }

    private func start() {
        // ReturnIntermediates: also says when there is no such name or record, instead of waiting for one.
        let error = DNSServiceQueryRecord(
            &service, DNSServiceFlags(kDNSServiceFlagsReturnIntermediates), 0, question.escapedName + ".", question.type, question.class,
            { _, flags, _, error, _, type, _, length, data, ttl, context in
                Unmanaged<SystemLookup>.fromOpaque(context!).takeUnretainedValue()
                    .answered(flags, error, type, data.map { Data(bytes: $0, count: Int(length)) } ?? Data(), ttl)
            }, Unmanaged.passUnretained(self).toOpaque())
        guard error == kDNSServiceErr_NoError, let service else { return done(.failed, []) }
        keep = self
        DNSServiceSetDispatchQueue(service, Self.queue)
        Self.queue.asyncAfter(deadline: .now() + (multicast ? 2 : 10)) { [weak self] in
            guard let self else { return }
            self.finish(self.multicast ? .noSuchName : .failed)
        }
    }

    private func answered(_ flags: DNSServiceFlags, _ error: DNSServiceErrorType, _ type: UInt16, _ data: Data, _ ttl: UInt32) {
        switch Int(error) {
        case kDNSServiceErr_NoError: break
        case kDNSServiceErr_NoSuchRecord: return finish(.none)
        case kDNSServiceErr_NoSuchName: return finish(.noSuchName)
        default: return finish(.failed)
        }
        // An alias on the way to the answer: the answer is given for the name that was asked.
        if type == question.type || question.type == DNSMessage.anyType {
            if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0 { records.append(.init(type: type, ttl: ttl, data: data)) }
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, !records.isEmpty { finish(.none) }
    }

    private func finish(_ code: DNSMessage.Code) {
        guard let service else { return }
        self.service = nil
        DNSServiceRefDeallocate(service)
        done(records.isEmpty ? code : .none, records)
        keep = nil
    }
}
#elseif os(Android)
/// One question to the system's resolver, which knows VPNs, Private DNS and caches.
enum SystemLookup {
    /// Each waits for its answer.
    private static let queue = DispatchQueue(label: "indium.linux.lookup", qos: .userInitiated, attributes: .concurrent)

    static func run(_ question: DNSMessage.Question, multicast: Bool, _ done: @escaping @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void) {
        // The resolver asks a server even for this one, which is nobody's (RFC 6761).
        let name = question.name.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") {
            let own: [UInt16: Data] = [1: Data([127, 0, 0, 1]), 28: Data([UInt8](repeating: 0, count: 15) + [1])]
            return done(.none, own[question.type].map { [.init(type: question.type, ttl: 86400, data: $0)] } ?? [])
        }
        queue.async {
            var answer = [UInt8](repeating: 0, count: 65535)
            // Asked over mDNS, where nobody says that a name does not exist, silence means it does not.
            let size = indium_lookup(question.escapedName, Int32(question.class), Int32(question.type), &answer, Int32(answer.count), multicast ? 2000 : 10000)
            guard size > 0, let records = DNSMessage.records(of: question.type, in: Array(answer.prefix(Int(size)))) else { return done(multicast ? .noSuchName : .failed, []) }
            done(DNSMessage.Code(rawValue: answer[3] & 0x0f) ?? .failed, records)
        }
    }
}
#else
/// One question to the system: addresses as every program gets them (VPNs, mDNS and the system's cache, where it has them),
/// everything else from the name servers it uses.
enum SystemLookup {
    private static let queue = DispatchQueue(label: "indium.linux.lookup", qos: .userInitiated, attributes: .concurrent)
    /// `getaddrinfo` does not say for how long an address is good.
    private static let seconds: UInt32 = 60

    static func run(_ question: DNSMessage.Question, multicast: Bool, _ done: @escaping @Sendable (DNSMessage.Code, [DNSMessage.Record]) -> Void) {
        queue.async {
            // The dot: this name and no other, no matter what the system adds to short ones.
            let name = question.escapedName + "."
            let answer = switch question.type {
            case 1: addresses(name, AF_INET, type: question.type)
            case 28: addresses(name, AF_INET6, type: question.type)
            default: ask(name, question)
            }
            done(answer.0, answer.1)
        }
    }

    private static func addresses(_ name: String, _ family: Int32, type: UInt16) -> (DNSMessage.Code, [DNSMessage.Record]) {
        var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
        (hints.ai_family, hints.ai_socktype) = (family, Int32(SOCK_STREAM.rawValue))
        let result = getaddrinfo(name, nil, &hints, &list)
        guard result == 0 else {
            switch result {
            case EAI_NONAME: return (.noSuchName, [])
            // There is such a name, with addresses of the other kind only.
            case -5, -9: return (.none, []) // EAI_NODATA, EAI_ADDRFAMILY
            default: return (.failed, [])
            }
        }
        defer { freeaddrinfo(list) }
        var records: [DNSMessage.Record] = []
        for item in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let address = item?.pointee.ai_addr else { continue }
            let data = family == AF_INET
                ? address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) } }
                : address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) } }
            records.append(.init(type: type, ttl: seconds, data: data))
        }
        return (.none, records)
    }

    private static func ask(_ name: String, _ question: DNSMessage.Question) -> (DNSMessage.Code, [DNSMessage.Record]) {
        var answer = [UInt8](repeating: 0, count: 65535)
        let length = indium_dns_query(name, Int32(question.class), Int32(question.type), &answer, Int32(answer.count))
        guard length > 0 else {
            switch -length {
            case HOST_NOT_FOUND: return (.noSuchName, [])
            case NO_DATA: return (.none, [])
            default: return (.failed, [])
            }
        }
        guard let records = DNSMessage.records(of: question.type, in: Array(answer.prefix(Int(length)))) else { return (.failed, []) }
        return (.none, records)
    }
}
#endif
#endif
