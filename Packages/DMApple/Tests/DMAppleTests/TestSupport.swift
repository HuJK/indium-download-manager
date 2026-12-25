import DMCore
import Foundation

enum TestFixtures {
    /// DMKit's runtime test fixtures (plugins, media, test site), shared with these tests rather than copied.
    static let runtime = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()                    // DMAppleTests
        .deletingLastPathComponent()                    // Tests
        .deletingLastPathComponent()                    // DMApple
        .deletingLastPathComponent()                    // Packages
        .appendingPathComponent("DMKit/Tests/DMRuntimeTests/Fixtures", isDirectory: true)
}

final class LogCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(PluginLogLevel, String)] = []

    var logger: PluginLogger {
        PluginLogger { [self] line in lock.withLock { storage.append((line.level, line.text)) } }
    }

    var entries: [(PluginLogLevel, String)] { lock.withLock { storage } }
}
