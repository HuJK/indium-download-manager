// swift-tools-version: 5.10
import PackageDescription

// DMSockets: the local proxy of web pages (DMKit's DMSniff) on POSIX sockets and OpenSSL, for the platforms that have no
// Network and Security of Apple's. Linux uses the system's OpenSSL, zlib and Brotli.
// - CTLS:      TLS and content codings as state machines: bytes go in, bytes come out
// - DMSockets: the connections (SocketLink) and what the proxy asks of a platform (SocketProxyNetwork)
#if os(Windows)
// CTLS is a DLL there (Windows/scripts/build-tls.sh).
let tls: [Target] = [.systemLibrary(name: "CTLS", path: "Sources/CTLSWindows")]
let settings: [LinkerSetting] = [.unsafeFlags(["-L" + Context.packageDirectory + "/Binaries/windows-x64"])]
#else
let tls: [Target] = [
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
            "CTLS", .product(name: "DMCore", package: "DMKit"), .product(name: "DMSniff", package: "DMKit"), .product(name: "Crypto", package: "swift-crypto"),
        ], linkerSettings: settings),
        .testTarget(name: "DMSocketsTests", dependencies: [
            "DMSockets", .product(name: "DMCurl", package: "DMCurl"), .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMSniff", package: "DMKit"), .product(name: "DMTestSupport", package: "DMKit"),
        ]),
    ]
)
