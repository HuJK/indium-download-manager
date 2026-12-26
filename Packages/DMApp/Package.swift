// swift-tools-version: 5.10
import Foundation
import PackageDescription

// DMApp: the app without its screens, for every platform (docs/architecture-next.md, one logic for five platforms).
// - Core:    tasks, engines, plug-ins, market, local proxy, web pages. It knows nothing of windows.
// - Window:  what one window has: tabs, a message, the new-task form.
// - Mobile:  the shell of a phone, with one window. Desktop: that of a computer, with many.
// - Rows:    pages made of rows, for the screens that Kotlin draws (Android, Windows, Linux). FilePlayer.swift in it needs DMMedia, which
//            the programs have and this package has not.
// Apple's app targets compile the folder themselves (project.yml); this package is for the others. That it builds on Linux
// is the proof that nothing of Apple's is in it.

let crypto: Target.Dependency = .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .android, .windows]))

/// As in ../DMKit: the WASM environment is there where its library is.
#if os(macOS)
let hasWasm = FileManager.default.fileExists(atPath: Context.packageDirectory + "/../DMKit/Binaries/IndiumWasm.xcframework")
#else
let hasWasm = false
#endif

let package = Package(
    name: "DMApp",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "DMApp", targets: ["DMApp"]),
    ],
    dependencies: [
        .package(path: "../DMKit"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    ],
    targets: [
        .target(
            name: "DMApp",
            dependencies: (["DMCore", "DMRuntime", "DMMarket", "DMWeb", "DMSniff", "DMLinux"] + (hasWasm ? ["DMWasm"] : []))
                .map { .product(name: $0, package: "DMKit") } + [crypto],
            exclude: ["Rows/README.md"],
            resources: [.copy("Core/Browser/MediaSourceScript.js"), .copy("Core/Browser/FullscreenScript.js")],
            // As in the app targets (project.yml).
            swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals")]
        ),
    ]
)
