// swift-tools-version: 5.10
import Foundation
import PackageDescription

// DMSockets: the local proxy of web pages (DMKit's DMSniff) on POSIX sockets and OpenSSL, for the platforms that have no
// Network and Security of Apple's. Linux uses the system's OpenSSL, zlib and Brotli; Android has CTLS in its libindiumcurl.so,
// with the BoringSSL and the Brotli that are in there (Android/scripts/build-curl.sh).
// - CTLS:      TLS and content codings as state machines: bytes go in, bytes come out
// - DMSockets: the connections (SocketLink), what the proxy asks of a platform (SocketProxyNetwork), and the one proxy for all of an app's
//              web views, where there can be no more (Crossing)
#if os(Windows)
/// Which Windows is built for, x64 or arm64: the name of its folder in Binaries (Windows/scripts/env.ps1 says it).
#if arch(arm64)
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "arm64")
#else
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "x64")
#endif
// CTLS is a DLL there (Windows/scripts/build-tls.sh).
let tls: [Target] = [.systemLibrary(name: "CTLS", path: "Sources/CTLSWindows")]
let settings: [LinkerSetting] = [.unsafeFlags(["-L" + Context.packageDirectory + "/Binaries/" + platform])]
#else
// (Android is built on Linux as well: its folders are in INDIUM_LIBRARIES.)
let isInCurl = (Context.environment["INDIUM_LIBRARIES"] ?? "").split(separator: ":").contains { FileManager.default.fileExists(atPath: "\($0)/../include/indiumcurl/ctls.h") }
let tls: [Target] = isInCurl ? [.systemLibrary(name: "CTLS", path: "Sources/CTLSAndroid")] : [
    .systemLibrary(name: "COpenSSL", pkgConfig: "openssl", providers: [.apt(["libssl-dev"])]),
    .target(name: "CTLS", dependencies: ["COpenSSL"], linkerSettings: [.linkedLibrary("ssl"), .linkedLibrary("crypto"), .linkedLibrary("z"), .linkedLibrary("brotlidec")]),
]
let settings: [LinkerSetting] = []
#endif

let package = Package(
    name: "DMSockets",
    products: [.library(name: "DMSockets", targets: ["DMSockets"])],
    dependencies: [
        .package(path: "../DMKit"),
        .package(path: "../DMCurl"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    ],
    targets: tls + [
        .target(name: "DMSockets", dependencies: [
            "CTLS", .product(name: "DMCore", package: "DMKit"), .product(name: "DMSniff", package: "DMKit"), .product(name: "DMWeb", package: "DMKit"), .product(name: "Crypto", package: "swift-crypto"),
        ], linkerSettings: settings),
        .testTarget(name: "DMSocketsTests", dependencies: [
            "DMSockets", .product(name: "DMCurl", package: "DMCurl"), .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMSniff", package: "DMKit"), .product(name: "DMWeb", package: "DMKit"), .product(name: "DMTestSupport", package: "DMKit"),
        ]),
    ]
)
