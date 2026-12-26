import Foundation
#if canImport(dnssd)
import dnssd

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
import CLookup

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
            guard size > 0, let (code, records) = DNSMessage.answers(in: Data(answer[..<Int(size)]), to: question) else { return done(multicast ? .noSuchName : .failed, []) }
            done(code, records)
        }
    }
}
#endif
