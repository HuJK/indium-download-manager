// swift-tools-version: 5.10
import Foundation
import PackageDescription

/// swift-crypto only where CryptoKit is missing; Apple builds keep using CryptoKit.
let crypto: Target.Dependency = .product(
    name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .android, .windows]))
/// AES-CBC and AES-CTR, which are CommonCrypto's on Apple platforms.
let cryptoExtras: Target.Dependency = .product(
    name: "CryptoExtras", package: "swift-crypto", condition: .when(platforms: [.linux, .android, .windows]))

// DMKit is the cross-platform core: it builds and passes `swift test` on macOS and Linux, and uses
// no Apple-only framework. Platform differences go through the ports it defines; the Apple
// implementations live in ../DMApple.
// - DMCore:    task model, persistence, URL match patterns, network policy, plugin manifest,
//              the transfer-engine port (DownloadEngine, HandOffSource)
// - CCrash:    what was going on when native code ended the app, for the next launch
// - CQuickJS:  vendored quickjs-ng (MIT) plus a small C shim for Swift
// - DMRuntime: JS runtime (Web API prelude) and the Gopeed extension compatibility layer,
//              the web port (PluginWebPageProvider) and the media port (MediaCore)
// - DMMarket:  market index format, signature checks, plugin bundle (tar) handling
// - DMWasm:    the WASM environment (`env: "wasm"`): components for WASI 0.3, run by Wasmtime (Apache 2.0) in a
//              prebuilt library (Binaries/, made by ../../Wasm/build.sh)
// Networking uses Foundation's URLSession (FoundationNetworking off Apple platforms). Crypto uses
// CryptoKit on Apple platforms and swift-crypto, which has the same API, elsewhere.
// The iOS app (XcodeGen project one level up) links DMCore, DMRuntime, DMMarket and DMApple.
// DMLinux runs daemon plugins in the Linux environment: on Apple platforms through the ish-arm64
// fork, a prebuilt library (Binaries/, made by ../../Linux/build.sh); on Android through the same in libindium_linux.so,
// whose folder goes to the build as `-Xlinker -L...`; elsewhere it has no backend.

/// ../../Wasm/build.sh makes it, for Apple platforms (it is large, and not in the repository). Without it the rest builds:
/// the core, market-tool and their tests.
#if os(macOS)
let hasWasm = FileManager.default.fileExists(atPath: Context.packageDirectory + "/Binaries/IndiumWasm.xcframework")
let wasm: Target = .binaryTarget(name: "CIndiumWasm", path: "Binaries/IndiumWasm.xcframework")
let linux: Target = .binaryTarget(name: "CIndiumLinux", path: "Binaries/IndiumLinux.xcframework")
#else
// Android (Android/scripts/build-wasm.sh): a shared library in one of the folders INDIUM_LIBRARIES names.
let hasWasm = (Context.environment["INDIUM_LIBRARIES"] ?? "").split(separator: ":").contains { FileManager.default.fileExists(atPath: "\($0)/libindium_wasm.so") }
let wasm: Target = .systemLibrary(name: "CIndiumWasm")
let linux: Target = .systemLibrary(name: "CIndiumLinux")
#endif

let package = Package(
    name: "DMKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMCore", targets: ["DMCore"]),
        .library(name: "CFirewall", targets: ["CFirewall"]),
        .library(name: "DMRuntime", targets: ["DMRuntime"]),
        .library(name: "DMMarket", targets: ["DMMarket"]),
        .library(name: "DMWeb", targets: ["DMWeb"]),
        .library(name: "DMSniff", targets: ["DMSniff"]),
        .library(name: "DMLinux", targets: ["DMLinux"]),
        .executable(name: "market-tool", targets: ["market-tool"]),
        // Test helpers shared with ../DMCurl: a local HTTP server and the HTTPTransport cases.
        .library(name: "DMTestSupport", targets: ["DMTestSupport"]),
    ] + (hasWasm ? [.library(name: "DMWasm", targets: ["DMWasm"])] : []),
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    ],
    targets: [
        // The L3 firewall's rule table, asked from C by the Linux environment and libtorrent.
        .target(name: "CFirewall"),
        // What native code was doing when it ended the app.
        .target(name: "CCrash"),
        .target(name: "DMCore", dependencies: ["CFirewall", "CCrash"]),
        .target(
            name: "CQuickJS",
            path: "Sources/CQuickJS",
            exclude: ["LICENSE", "VERSION"],
            publicHeadersPath: "include",
            cSettings: [
                .define("_GNU_SOURCE"),
                // quickjs asserts (including the leak check in JS_FreeRuntime) stay on in debug builds only.
                .define("NDEBUG", .when(configuration: .release)),
                .unsafeFlags(["-Wno-everything"]),
            ]
        ),
        .target(
            name: "DMRuntime",
            dependencies: ["DMCore", "CQuickJS", crypto, cryptoExtras],
            resources: [.copy("JS")]
        ),
        // Web pages as every browser engine has them, and what plug-ins do with them.
        .target(name: "DMWeb", dependencies: ["DMCore", "DMRuntime"]),
        // What the local proxy of web pages reads, asks and keeps; how it connects is each platform's.
        .target(name: "DMSniff", dependencies: ["DMCore"]),
        .target(name: "DMMarket", dependencies: ["DMCore", crypto]),
        linux,
        // The system's resolver, where DMLinux cannot ask it from Swift.
        .target(name: "CLookup", linkerSettings: [.linkedLibrary("android", .when(platforms: [.android]))]),
        .target(name: "DMLinux", dependencies: [
            "CFirewall", "DMCore", "DMRuntime", crypto,
            .target(name: "CIndiumLinux", condition: .when(platforms: [.iOS, .macOS, .android])),
            .target(name: "CLookup", condition: .when(platforms: [.android])),
        ]),
        .executableTarget(name: "market-tool", dependencies: ["DMMarket", "DMCore", crypto]),
        .target(name: "DMTestSupport", dependencies: ["DMCore", "DMRuntime", "DMWeb"]),
        // Ends as native code ends the app, for CrashTests.
        .executableTarget(name: "crash-probe", dependencies: ["DMCore"], path: "Tests/CrashProbe"),
        .testTarget(name: "DMCoreTests", dependencies: ["DMCore", "DMTestSupport", "crash-probe"]),
        .testTarget(name: "DMRuntimeTests", dependencies: ["DMRuntime", "DMCore", "DMTestSupport", crypto], exclude: ["Fixtures"]),
        .testTarget(name: "DMMarketTests", dependencies: ["DMMarket", "DMCore"]),
        .testTarget(name: "DMLinuxTests", dependencies: ["DMLinux", "DMRuntime", "DMCore", "DMTestSupport", crypto], exclude: ["asker", "files", "jail"]),
    ] + (hasWasm ? [
        wasm,
        .target(name: "DMWasm", dependencies: ["DMCore", "DMRuntime", "CIndiumWasm"]),
        // One plug-in in every environment, and the same answers from each.
        .testTarget(name: "ProgramTests", dependencies: ["DMCore", "DMRuntime", "DMWasm", "DMLinux", "DMTestSupport"], exclude: ["Probe"]),
    ] : [])
)
