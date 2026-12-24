// swift-tools-version: 5.10
import PackageDescription

/// swift-crypto only where CryptoKit is missing; Apple builds keep using CryptoKit.
let crypto: Target.Dependency = .product(
    name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .android, .windows]))

// DMKit is the cross-platform core: it builds and passes `swift test` on macOS and Linux, and uses
// no Apple-only framework. Platform differences go through the ports it defines; the Apple
// implementations live in ../DMApple.
// - DMCore:    task model, persistence, URL match patterns, network policy, plugin manifest,
//              the transfer-engine port (DownloadEngine, HandOffSource)
// - CQuickJS:  vendored quickjs-ng (MIT) plus a small C shim for Swift
// - DMRuntime: JS runtime (Web API prelude) and the Gopeed extension compatibility layer,
//              the web port (PluginWebPageProvider) and the media port (MediaCore)
// - DMMarket:  market index format, signature checks, plugin bundle (tar) handling
// - DMWasm:    the WASM environment's interpreter back end (WasmKit, MIT): WASI preview 1 plus the
//              `indium` imports, for engine areas with `env: "wasm"`
// Networking uses Foundation's URLSession (FoundationNetworking off Apple platforms). Crypto uses
// CryptoKit on Apple platforms and swift-crypto, which has the same API, elsewhere.
// The iOS app (XcodeGen project one level up) links DMCore, DMRuntime, DMMarket and DMApple.
// DMLinux runs daemon plugins in the Linux environment: on Apple platforms through the ish-arm64
// fork, a prebuilt library (Binaries/, made by ../../Linux/build.sh); elsewhere it has no backend.
let package = Package(
    name: "DMKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMCore", targets: ["DMCore"]),
        .library(name: "CFirewall", targets: ["CFirewall"]),
        .library(name: "DMRuntime", targets: ["DMRuntime"]),
        .library(name: "DMMarket", targets: ["DMMarket"]),
        .library(name: "DMWasm", targets: ["DMWasm"]),
        .library(name: "DMLinux", targets: ["DMLinux"]),
        .executable(name: "market-tool", targets: ["market-tool"]),
        // Test helpers shared with ../DMCurl: a local HTTP server and the HTTPTransport cases.
        .library(name: "DMTestSupport", targets: ["DMTestSupport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
        // 0.2.x is the last WasmKit that runs on iOS 17 (0.3.0 and later need iOS 18 and macOS 15).
        .package(url: "https://github.com/swiftwasm/WasmKit.git", exact: "0.2.2"),
        // WasmKit 0.2.x's SystemExtras does not build against swift-system 1.6 and later (`Stat`).
        .package(url: "https://github.com/apple/swift-system.git", "1.5.0"..<"1.6.0"),
    ],
    targets: [
        // The L3 firewall's rule table, asked from C by the Linux environment and libtorrent.
        .target(name: "CFirewall"),
        .target(name: "DMCore", dependencies: ["CFirewall"]),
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
            dependencies: ["DMCore", "CQuickJS", crypto],
            resources: [.copy("JS")]
        ),
        .target(name: "DMMarket", dependencies: ["DMCore", crypto]),
        .target(name: "DMWasm", dependencies: [
            "DMCore", "DMRuntime",
            .product(name: "WasmKit", package: "WasmKit"),
            .product(name: "WasmKitWASI", package: "WasmKit"),
            .product(name: "SystemPackage", package: "swift-system"),
        ]),
        .binaryTarget(name: "CIndiumLinux", path: "Binaries/IndiumLinux.xcframework"),
        .target(name: "DMLinux", dependencies: [
            "CFirewall", "DMCore", "DMRuntime", crypto,
            .target(name: "CIndiumLinux", condition: .when(platforms: [.iOS, .macOS])),
        ]),
        .executableTarget(name: "market-tool", dependencies: ["DMMarket", "DMCore", crypto]),
        .target(name: "DMTestSupport", dependencies: ["DMCore"]),
        .testTarget(name: "DMCoreTests", dependencies: ["DMCore", "DMTestSupport"]),
        .testTarget(name: "DMRuntimeTests", dependencies: ["DMRuntime", "DMCore", "DMTestSupport", crypto], exclude: ["Fixtures"]),
        .testTarget(name: "DMMarketTests", dependencies: ["DMMarket", "DMCore"]),
        .testTarget(name: "DMLinuxTests", dependencies: ["DMLinux", "DMRuntime", "DMCore", "DMTestSupport", crypto], exclude: ["asker", "jail"]),
        .testTarget(name: "DMWasmTests", dependencies: [
            "DMWasm", "DMCore", "DMRuntime", "DMTestSupport", .product(name: "WAT", package: "WasmKit"),
        ]),
    ]
)
