// swift-tools-version: 5.10
import Foundation
import PackageDescription

// DMCurl: the HTTP client port (DMCore's HTTPTransport) on libcurl (docs/architecture-next.md, "HTTP engines").
// On Android, Windows and Linux it is the HTTP client. On Apple platforms it does what
// URLSession cannot (a proxy of its own, a browser's fingerprint, any certificate) with a libcurl changed for that:
// run scripts/build-curl.sh once to make Vendor/IndiumCurl.xcframework.
#if os(Linux)
// The same libcurl: LinuxApp/scripts/build-curl.sh, Android/scripts/build-curl.sh (Android's is built on Linux as well). The folders of our libraries are in INDIUM_LIBRARIES, and go to the build as
// `-Xcc -I... -Xlinker -L...`. Without it the system's.
let hasOwn = (Context.environment["INDIUM_LIBRARIES"] ?? "").split(separator: ":").contains { FileManager.default.fileExists(atPath: "\($0)/libindiumcurl.so") }
#else
let hasOwn = true
#endif

#if os(macOS)
let curl: [Target] = [
    .binaryTarget(name: "IndiumCurl", path: "../../Vendor/IndiumCurl.xcframework"),
    .target(name: "CCurl", dependencies: ["IndiumCurl"], path: "Sources/CCurlApple"),
]
#elseif os(Windows)
// The same libcurl: Windows/scripts/build-curl.sh. Its folder goes to the build as `-Xcc -I...\include -Xlinker /LIBPATH:...`.
let curl: [Target] = [.target(name: "CCurl", path: "Sources/CCurlApple", linkerSettings: [.linkedLibrary("indiumcurl")])]
#else
let curl: [Target] = hasOwn ? [.target(name: "CCurl", path: "Sources/CCurlApple", linkerSettings: [.linkedLibrary("indiumcurl")])] : [
    .systemLibrary(name: "CCurl", path: "Sources/CCurl", pkgConfig: "libcurl", providers: [.apt(["libcurl4-openssl-dev"])]),
]
#endif

let package = Package(
    name: "DMCurl",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMCurl", targets: ["DMCurl"]),
    ],
    dependencies: [
        .package(path: "../DMKit"),
    ],
    targets: curl + [
        .target(name: "DMCurl", dependencies: ["CCurl", .product(name: "DMCore", package: "DMKit")]),
        .testTarget(name: "DMCurlTests", dependencies: [
            "DMCurl",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ], swiftSettings: hasOwn ? [.define("HAS_OWN_CURL")] : []),
    ]
)
