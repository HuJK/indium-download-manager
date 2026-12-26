// swift-tools-version: 5.10
import PackageDescription

// The web engine on Linux: WebKitGTK behind the web port (DMKit/DMWeb), as DMApple's is WebKit.
// - DMWebKitGTK:      the app's half. GTK has a thread of its own (the screens'), Swift's main actor another.
// - IndiumWebProcess: a library that WebKit loads into its web processes: what WebKitGTK does not offer to an app.
// - CWebKitSupport:   GTK's calls with any number of arguments, which Swift cannot make.
let package = Package(
    name: "DMWebKitGTK",
    products: [
        .library(name: "DMWebKitGTK", targets: ["DMWebKitGTK"]),
        .library(name: "IndiumWebProcess", type: .dynamic, targets: ["IndiumWebProcess"]),
    ],
    dependencies: [.package(path: "../DMKit"), .package(path: "../DMSockets")],
    targets: [
        .systemLibrary(name: "CWebKitGTK", pkgConfig: "webkit2gtk-4.1", providers: [.apt(["libwebkit2gtk-4.1-dev"])]),
        .systemLibrary(name: "CWebProcess", pkgConfig: "webkit2gtk-web-extension-4.1", providers: [.apt(["libwebkit2gtk-4.1-dev"])]),
        .target(name: "CWebKitSupport", dependencies: ["CWebKitGTK"], linkerSettings: [.linkedLibrary("X11"), .linkedLibrary("Xext")]),
        .target(name: "IndiumWebProcess", dependencies: ["CWebProcess"]),
        .target(name: "DMWebKitGTK", dependencies: ["CWebKitGTK", "CWebKitSupport", .product(name: "DMCore", package: "DMKit"), .product(name: "DMRuntime", package: "DMKit"), .product(name: "DMWeb", package: "DMKit")]),
        .testTarget(name: "DMWebKitGTKTests", dependencies: ["DMWebKitGTK", "CWebKitGTK", .product(name: "DMSockets", package: "DMSockets"), .product(name: "DMTestSupport", package: "DMKit")]),
    ]
)
