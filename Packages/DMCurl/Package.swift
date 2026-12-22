// swift-tools-version: 5.10
import PackageDescription

// DMCurl: the HTTP client port (DMCore's HTTPTransport) on libcurl, for every platform except Apple's
// (docs/architecture-next.md, 「HTTP 引擎」). Apple builds keep URLSessionTransport; the iOS app does
// not link this package. It builds on macOS too (the SDK ships libcurl), which is handy for tests.
let package = Package(
    name: "DMCurl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DMCurl", targets: ["DMCurl"]),
    ],
    dependencies: [
        .package(path: "../DMKit"),
    ],
    targets: [
        .systemLibrary(
            name: "CCurl",
            path: "Sources/CCurl",
            pkgConfig: "libcurl",
            providers: [.apt(["libcurl4-openssl-dev"])]
        ),
        .target(name: "DMCurl", dependencies: ["CCurl", .product(name: "DMCore", package: "DMKit")]),
        .testTarget(name: "DMCurlTests", dependencies: [
            "DMCurl",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ]),
    ]
)
