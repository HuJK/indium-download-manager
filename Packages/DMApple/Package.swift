// swift-tools-version: 5.10
import PackageDescription

// DMApple: the Apple adapter layer. It implements DMKit's platform ports with Apple frameworks:
// - URLSessionEngine:  background URLSession transfer engine (DownloadEngine, HandOffSource)
// - PluginWebPages:    WKWebView pages for `gopeed.runtime.webview` (PluginWebPageProvider)
// - AppleStreamTools:  what `builtin/hls` needs of the platform (StreamMediaTools), on the media core (DMMedia)
// DMKit itself stays free of Apple-only frameworks so the core builds and tests on Linux too.
let package = Package(
    name: "DMApple",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMApple", targets: ["DMApple"]),
        .library(name: "DMSniff", targets: ["DMSniff"]),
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
                "DMSniff",
                .product(name: "DMCore", package: "DMKit"),
                .product(name: "DMRuntime", package: "DMKit"),
            ]
        ),
        // The local proxy of the web area (plan section 10: sniffing and taking over downloads).
        // Copied from iDroid's WebProxyServer (GPL-2.0-or-later, used here under GPLv3); see its README.
        .target(name: "DMSniff", exclude: ["README.md"]),
        .testTarget(
            name: "DMAppleTests",
            dependencies: [
                "DMApple",
                "DMSniff",
                .product(name: "DMMedia", package: "DMMedia"),
                .product(name: "DMCore", package: "DMKit"),
                .product(name: "DMRuntime", package: "DMKit"),
                .product(name: "DMTestSupport", package: "DMKit"),
            ],
            exclude: ["Fixtures"]
        ),
    ]
)
