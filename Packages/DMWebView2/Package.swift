// swift-tools-version: 5.10
import PackageDescription

// The web engine on Windows: WebView2 (Edge's Chromium, part of the system) behind the web port (DMKit/DMWeb), as DMApple's is WebKit.
// - CWebView2:  WebView2's COM interfaces, as few calls of C; the web views' own thread
// - DMWebView2: what the port means, mostly said in the engine's DevTools protocol
// WebView2's header and loader come from its SDK (Windows/scripts/get-webview2.sh): Binaries/include, Binaries/windows-<cpu>.
let package = Package(
    name: "DMWebView2",
    products: [.library(name: "DMWebView2", targets: ["DMWebView2"])],
    dependencies: [.package(path: "../DMKit"), .package(path: "../DMSockets")],
    targets: [
        .target(name: "CWebView2", cxxSettings: [.unsafeFlags(["-I" + Context.packageDirectory + "/Binaries/include"])],
                linkerSettings: [.linkedLibrary("ole32"), .linkedLibrary("shlwapi"), .linkedLibrary("user32"), .linkedLibrary("uuid")]),
        .target(name: "DMWebView2", dependencies: [
            "CWebView2", .product(name: "DMCore", package: "DMKit"), .product(name: "DMRuntime", package: "DMKit"), .product(name: "DMWeb", package: "DMKit"),
            .product(name: "DMSniff", package: "DMKit"), .product(name: "DMSockets", package: "DMSockets"),
        ]),
        .testTarget(name: "DMWebView2Tests", dependencies: ["DMWebView2", .product(name: "DMSockets", package: "DMSockets"), .product(name: "DMTestSupport", package: "DMKit")]),
    ],
    cxxLanguageStandard: .cxx17
)
