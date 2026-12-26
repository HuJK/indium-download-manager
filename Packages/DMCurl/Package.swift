// swift-tools-version: 5.10
import PackageDescription

// DMCurl: the HTTP client port (DMCore's HTTPTransport) on libcurl (docs/architecture-next.md, "HTTP engines").
// On Android, Windows and Linux it is the HTTP client; Windows and Linux use the system's libcurl. On Apple platforms it
// does what URLSession cannot (a proxy of its own, a browser's fingerprint, any certificate) with a libcurl changed for
// that: run scripts/build-curl.sh once to make Vendor/IndiumCurl.xcframework. Android has the same libcurl, made by
// Android/scripts/build-curl.sh; its folder goes to the build as `-Xcc -I.../include -Xlinker -L.../lib`.
#if os(macOS)
let curl: [Target] = [
    .binaryTarget(name: "IndiumCurl", path: "../../Vendor/IndiumCurl.xcframework"),
    .target(name: "CCurl", dependencies: ["IndiumCurl"], path: "Sources/CCurlApple"),
]
let used: [Target.Dependency] = ["CCurl"]
#else
let curl: [Target] = [
    .systemLibrary(name: "CCurl", path: "Sources/CCurl", pkgConfig: "libcurl", providers: [.apt(["libcurl4-openssl-dev"])]),
    .target(name: "CCurlAndroid", path: "Sources/CCurlApple", linkerSettings: [.linkedLibrary("indiumcurl", .when(platforms: [.android]))]),
]
let used: [Target.Dependency] = [
    .target(name: "CCurl", condition: .when(platforms: [.linux, .windows])),
    .target(name: "CCurlAndroid", condition: .when(platforms: [.android])),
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
        .target(name: "DMCurl", dependencies: used + [.product(name: "DMCore", package: "DMKit")]),
        .testTarget(name: "DMCurlTests", dependencies: [
            "DMCurl",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ]),
    ]
)
