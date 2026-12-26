// swift-tools-version: 6.0

import PackageDescription

// An experiment, not part of the app: does a web view's media loading go through a loopback proxy
// set on its data store? See README.md.
let package = Package(
    name: "WebProxyProbe",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .library(name: "ProbeCore", targets: ["ProbeCore"]),
    ],
    targets: [
        // Symbolic links to iDroid's proxy sources (GPL-2.0-or-later), made by link.sh. Nothing is copied into this project.
        .target(name: "WebProxyKit"),
        .target(name: "ProbeCore", dependencies: ["WebProxyKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "proxy-probe", dependencies: ["ProbeCore"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
