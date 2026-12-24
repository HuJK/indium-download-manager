// swift-tools-version: 5.10
import PackageDescription

// DMCurl: the HTTP client port (DMCore's HTTPTransport) on libcurl (docs/architecture-next.md, "HTTP engines").
// On Android, Windows and Linux it is the HTTP client, with the system's libcurl. On Apple platforms it does what
// URLSession cannot (a proxy of its own, a browser's fingerprint, any certificate) with a libcurl changed for that:
// run scripts/build-curl.sh once to make Vendor/IndiumCurl.xcframework.
#if os(macOS)
let curl: [Target] = [
    .binaryTarget(name: "IndiumCurl", path: "../../Vendor/IndiumCurl.xcframework"),
    .target(name: "CCurl", dependencies: ["IndiumCurl"], path: "Sources/CCurlApple"),
]
#else
let curl: [Target] = [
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
        ]),
    ]
)
