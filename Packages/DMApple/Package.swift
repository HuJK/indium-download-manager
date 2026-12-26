// swift-tools-version: 5.10
import PackageDescription

// DMApple: the Apple adapter layer. It implements DMKit's platform ports with Apple frameworks:
// - URLSessionEngine:  background URLSession transfer engine (DownloadEngine, HandOffSource)
// - WebKitEngine:      web pages (DMWeb's port) with WebKit
// - AppleStreamTools:  what `builtin/hls` needs of the platform (StreamMediaTools), on the media core (DMMedia)
// DMKit itself stays free of Apple-only frameworks so the core builds and tests on Linux too.
let package = Package(
    name: "DMApple",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMApple", targets: ["DMApple"]),
        .library(name: "DMProxy", targets: ["DMProxy"]),
    ],
    dependencies: [
        .package(path: "../DMKit"),
        // The tests run the real FFmpeg (scripts/build-ffmpeg.sh); the library only knows the port.
        .package(path: "../DMMedia"),
    ],
    targets: [
        .target(
            name: "DMApple",
            dependencies: [
                "DMProxy",
                .product(name: "DMCore", package: "DMKit"),
                .product(name: "DMSniff", package: "DMKit"),
                .product(name: "DMRuntime", package: "DMKit"),
                .product(name: "DMWeb", package: "DMKit"),
            ]
        ),
        // The local proxy of the web area (plan section 10: sniffing and taking over downloads), on Network and Security.
        // Copied from iDroid's WebProxyServer (GPL-2.0-or-later, used here under GPLv3); see its README.
        .target(name: "DMProxy", dependencies: [.product(name: "DMSniff", package: "DMKit")], exclude: ["README.md"]),
        .testTarget(
            name: "DMAppleTests",
            dependencies: [
                "DMApple",
                "DMProxy",
                .product(name: "DMSniff", package: "DMKit"),
                .product(name: "DMMedia", package: "DMMedia"),
                .product(name: "DMCore", package: "DMKit"),
                .product(name: "DMRuntime", package: "DMKit"),
                .product(name: "DMWeb", package: "DMKit"),
                .product(name: "DMTestSupport", package: "DMKit"),
            ],
            exclude: ["Fixtures"]
        ),
    ]
)
