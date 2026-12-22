#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import DMCore
import DMMarket
import Foundation

enum Commands {
    static func keygen() {
        let pair = MarketSigner.generateKeyPair()
        print("private: \(pair.privateKey)")
        print("public:  \(pair.publicKey)")
        print("fingerprint: \(MarketSource.fingerprint(ofPublicKey: pair.publicKey) ?? "?")")
        printError("Store the private key as the MARKET_SIGNING_KEY secret. Never commit it.")
    }

    /// Prints "sha256=<hex>" and "size=<n>" so CI can append them to $GITHUB_OUTPUT.
    static func pack(_ args: Arguments) throws {
        let directory = URL(fileURLWithPath: try args.positional(0, "<plugin-dir>"), isDirectory: true)
        let output = URL(fileURLWithPath: try args.positional(1, "<out.tar>"))
        let data = try TarArchive.pack(directory: directory)
        try data.write(to: output, options: .atomic)
        print("sha256=\(sha256Hex(data))")
        print("size=\(data.count)")
    }

    /// What the plugin's list takes, from the store's market.json; the defaults without one.
    private static func policy(_ args: Arguments) throws -> ListPolicy {
        guard let file = args.value("market") else { return ListPolicy() }
        return try ListPolicy.load(from: URL(fileURLWithPath: file), list: try args.required("list"))
    }

    private static func entry(_ args: Arguments) throws -> RegistryEntry {
        try RegistryEntry.load(from: URL(fileURLWithPath: try args.positional(0, "<plugins/id.json>")))
    }

    /// The plugin's bundle, built as the store does.
    static func bundle(plugin: URL, entry: RegistryEntry?, work: String?, report: String? = nil) throws -> Data {
        let recipe = try entry?.port?.build ?? BuildRecipe.load(from: plugin) ?? BuildRecipe()
        let work = try Builder.workDirectory(work)
        defer { try? FileManager.default.removeItem(at: work) }
        let files = work.appendingPathComponent("stage", isDirectory: true)
        try Builder(recipe: recipe, docker: ProcessInfo.processInfo.environment["DOCKER"] ?? "docker", work: work)
            .build(plugin: plugin, stage: files)
        if let entry, entry.isUserscript {
            // With a report (review), files without a pinned hash are listed there instead of failing.
            let result = try UserscriptPacker.pack(stage: files, entry: entry, options: .init(allowUnpinned: report != nil), fetch: Fetcher.fetch)
            if let report { try Data(result.report.utf8).write(to: URL(fileURLWithPath: report), options: .atomic) }
        } else if let entry, entry.port != nil {
            try GopeedPacker.pack(stage: files, entry: entry)
        }
        return try TarArchive.pack(directory: files)
    }

    private static func printResult(_ data: Data) {
        print("sha256=\(sha256Hex(data))")
        print("size=\(data.count)")
    }

    static func build(_ args: Arguments) throws {
        let plugin = URL(fileURLWithPath: try args.positional(0, "<plugin-dir>"), isDirectory: true)
        let entry = try args.value("entry").map { try RegistryEntry.load(from: URL(fileURLWithPath: $0)) }
        let data = try bundle(plugin: plugin, entry: entry, work: args.value("work"), report: args.value("report"))
        try data.write(to: URL(fileURLWithPath: try args.required("out")), options: .atomic)
        printResult(data)
    }

    private static func releaser(_ args: Arguments) throws -> Releaser {
        var releaser = Releaser(plugin: URL(fileURLWithPath: try args.positional(0, "<plugin-dir>"), isDirectory: true))
        releaser.key = args.value("key")
        releaser.prebuilt = args.value("prebuilt").map { URL(fileURLWithPath: $0) }
        releaser.prebuiltURL = args.value("prebuilt-url")
        releaser.closedSource = args.flag("closed-source")
        releaser.repo = args.value("repo")
        releaser.work = args.value("work")
        releaser.existing = try args.value("entry").map { try RegistryEntry.load(from: URL(fileURLWithPath: $0)) }
        return releaser
    }

    static func release(_ args: Arguments) throws {
        let made = try releaser(args).make(out: URL(fileURLWithPath: try args.required("out"), isDirectory: true))
        print("id=\(made.entry.id)")
        print("version=\(made.version)")
        print("tag=\(made.tag)")
        print("commit=\(made.entry.commit)")
        print("bundle=\(made.bundle.path)")
        print("entry=\(made.entryFile.path)")
    }

    static func publish(_ args: Arguments) throws {
        try Publisher(store: try args.required("store"), list: args.value("list") ?? "store", releaser: try releaser(args),
                      confirmed: args.flag("yes")).publish()
    }

    private static func options(_ args: Arguments, previous: MarketIndex?) throws -> IndexBuilder.Options {
        .init(market: MarketInfo(id: "-", name: "-"), serial: 0, bundleURLs: ["-"], previous: previous, policy: try policy(args))
    }

    private static func previous(_ args: Arguments) throws -> MarketIndex? {
        guard let file = args.value("previous"), FileManager.default.fileExists(atPath: file) else { return nil }
        return try MarketIndex.decode(try Data(contentsOf: URL(fileURLWithPath: file)))
    }

    /// The index entry the bundle would get, with everything build-index checks about one plugin.
    private static func candidate(_ entry: RegistryEntry, _ args: Arguments) throws -> MarketEntry {
        let options = try options(args, previous: previous(args))
        try options.policy.check(entry)
        return try IndexBuilder.entry(entry, bundle: try Data(contentsOf: URL(fileURLWithPath: try args.required("bundle"))),
                                      commitFile: URL(fileURLWithPath: try args.required("commit")), options: options,
                                      published: options.previous?.entry(id: entry.id))
    }

    static func describe(_ args: Arguments) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(try candidate(try entry(args), args)), as: UTF8.self))
    }

    /// Exit 0 and "auto": nothing for a person to decide; else the reasons, exit 3.
    static func checkUpdate(_ args: Arguments) throws {
        let old = try entry(args), new = try RegistryEntry.load(from: URL(fileURLWithPath: try args.positional(1, "<new plugins/id.json>")))
        guard try policy(args).autoApprove else {
            print("this list has people look at every version (market.json \"autoApprove\")")
            exit(3)
        }
        let reasons = UpdateCheck.reasons(old: old, new: new, published: try previous(args)?.entry(id: old.id), candidate: try candidate(new, args))
        guard reasons.isEmpty else {
            reasons.forEach { print($0) }
            exit(3)
        }
        print("auto")
    }

    static func fetchPrebuilt(_ args: Arguments) throws {
        let entry = try entry(args)
        guard let url = entry.prebuilt.flatMap(URL.init(string:)) else {
            throw Arguments.UsageError(description: "\(entry.id) is not a prebuilt plugin")
        }
        let commit = try ReleaseCommit(raw: try Data(contentsOf: URL(fileURLWithPath: try args.required("commit"))))
        guard let wanted = commit.digest else { throw AuthorSignatureError.noDigest }
        let limit = try policy(args).archiveLimits.maxArchiveSize
        let data = try waiting { try await MarketClient(stateStore: MemoryKeyValueStore()).fetchFile(url, limit: limit) }
        guard sha256Hex(data) == wanted else { throw MarketError.hashMismatch(expected: wanted, actual: sha256Hex(data)) }
        try data.write(to: URL(fileURLWithPath: try args.required("out")), options: .atomic)
        printResult(data)
    }

    static func reuse(_ args: Arguments) throws {
        let entry = try entry(args)
        guard let published = try previous(args)?.entry(id: entry.id), IndexBuilder.canReuse(published, for: entry) else {
            return print("reused=false")
        }
        let data: Data
        do {
            var available = published
            available.minimumVersion = nil // pulled or not, the file is what it was
            let wanted = available
            data = try waiting { try await MarketClient(stateStore: MemoryKeyValueStore()).bundleData(wanted) }
        } catch {
            // Got again then; build-index still insists on the same file.
            printError("warning: \(entry.id): the published bundle cannot be fetched: \(error.localizedDescription)")
            return print("reused=false")
        }
        try data.write(to: URL(fileURLWithPath: try args.required("out")), options: .atomic)
        try Data(base64Encoded: published.release.commit ?? "")?.write(to: URL(fileURLWithPath: try args.required("commit-out")), options: .atomic)
        print("reused=true")
        printResult(data)
    }

    private static func waiting<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let box = Box<T>(), done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await work()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }

    static func buildIndex(_ args: Arguments) throws {
        let days = try args.integer("expires-days", default: 30)
        guard days > 0 else { throw Arguments.UsageError(description: "--expires-days must be positive") }
        let bundleURLs = args.values("bundle-url")
        guard !bundleURLs.isEmpty else { throw Arguments.UsageError(description: "missing --bundle-url") }
        let indexName = args.value("index-name") ?? "index.json"
        guard indexName.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}\.json$"#, options: .regularExpression) != nil else {
            throw Arguments.UsageError(description: "--index-name must be a plain file name ending in .json")
        }
        var previous: MarketIndex?
        if let file = args.value("previous") {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            if let publicKey = args.value("previous-pubkey") {
                let signature = try String(contentsOfFile: file + ".sig", encoding: .utf8)
                try MarketVerifier.verify(indexData: data, signature: signature, publicKey: publicKey)
            }
            previous = try MarketIndex.decode(data)
        }
        let options = IndexBuilder.Options(
            market: MarketInfo(id: try args.required("market-id"), name: try args.required("market-name"),
                               homepage: args.value("homepage")),
            serial: try args.integer("serial"),
            expiresIn: TimeInterval(days) * 86400,
            bundleURLs: bundleURLs,
            skipMissingBundles: args.flag("skip-missing"),
            indexName: indexName,
            previous: previous,
            policy: try policy(args))
        let index = try IndexBuilder.build(
            registry: URL(fileURLWithPath: try args.required("registry"), isDirectory: true),
            bundles: URL(fileURLWithPath: try args.required("bundles"), isDirectory: true),
            output: URL(fileURLWithPath: try args.required("out"), isDirectory: true),
            options: options,
            log: { printError($0) })
        print("wrote \(indexName): market=\(index.market.id) serial=\(index.serial) plugins=\(index.plugins.count) "
              + "delisted=\(index.plugins.filter(\.isDelisted).count) "
              + "minimumVersion=\(index.plugins.filter { $0.minimumVersion != nil && !$0.isDelisted }.count) "
              + "expiresAt=\(MarketDate.format(index.expiresAt))")
    }

    static func sign(_ args: Arguments) throws {
        let indexURL = URL(fileURLWithPath: try args.positional(0, "<index.json>"))
        let key: String
        if let file = args.value("key-file") {
            key = try String(contentsOfFile: file, encoding: .utf8)
        } else if let variable = args.value("key-env") {
            guard let value = ProcessInfo.processInfo.environment[variable], !value.isEmpty else {
                throw Arguments.UsageError(description: "environment variable \(variable) is empty")
            }
            key = value
        } else {
            throw Arguments.UsageError(description: "pass --key-file <file> or --key-env <VAR>")
        }
        let signature = try MarketSigner.sign(indexData: try Data(contentsOf: indexURL), privateKey: key)
        let signatureURL = URL(fileURLWithPath: indexURL.path + ".sig")
        try Data(signature.utf8).write(to: signatureURL, options: .atomic)
        print("wrote \(signatureURL.path) (key \(MarketSource.fingerprint(ofPublicKey: try MarketSigner.publicKey(forPrivateKey: key)) ?? "?"))")
    }

    static func pubkey(_ args: Arguments) throws {
        let key: String
        if let file = args.value("key-file") {
            key = try String(contentsOfFile: file, encoding: .utf8)
        } else if let variable = args.value("key-env"), let value = ProcessInfo.processInfo.environment[variable] {
            key = value
        } else {
            throw Arguments.UsageError(description: "pass --key-file <file> or --key-env <VAR>")
        }
        print(try MarketSigner.publicKey(forPrivateKey: key))
    }

    /// Runs the same checks as the app: signature, schema/validation and expiry.
    static func verify(_ args: Arguments) throws {
        let publicKey = try args.required("pubkey")
        let indexURL = URL(fileURLWithPath: try args.positional(0, "<index.json>"))
        let indexData = try Data(contentsOf: indexURL)
        let signature = try String(contentsOfFile: indexURL.path + ".sig", encoding: .utf8)
        try MarketVerifier.verify(indexData: indexData, signature: signature, publicKey: publicKey)
        let index = try MarketIndex.decode(indexData)
        guard args.flag("allow-expired") || index.expiresAt > Date() else { throw MarketError.expired(expiresAt: index.expiresAt) }
        print("OK market=\(index.market.id) serial=\(index.serial) plugins=\(index.plugins.count) "
              + "expiresAt=\(MarketDate.format(index.expiresAt)) key=\(MarketSource.fingerprint(ofPublicKey: publicKey) ?? "?")")
    }

    /// Validates registry files (plugins/<id>.json).
    static func checkEntry(_ args: Arguments) throws {
        guard !args.positionals.isEmpty else { throw Arguments.UsageError(description: "missing <plugins/id.json>") }
        let policy = try args.value("market").map { _ in try policy(args) }
        for path in args.positionals {
            let url = URL(fileURLWithPath: path)
            let entry = try RegistryEntry.load(from: url)
            try policy?.check(entry)
            print("OK \(entry.id) \(entry.isDelisted ? "delisted" : entry.origin.rawValue) \(entry.repo)@\(entry.commit)")
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// What an async call left for the thread that waits for it.
private final class Box<T: Sendable>: @unchecked Sendable { var result: Result<T, Error>? }

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
