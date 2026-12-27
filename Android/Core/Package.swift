// swift-tools-version: 5.10
import PackageDescription

// libIndium.so: all of the app but its screens, which are in ../app (Kotlin).
// - CIndiumAndroid: JNI, and Swift's main queue on Android's main thread.
// - IndiumAndroid:  Android's `Platform` and `MobileSurroundings`, and what the screens show and ask. It compiles the shared
//                   app (Packages/DMApp) itself, as the Apple targets do: the folder is a link.
/// With `INDIUM_TESTS` the library can run cases in the app itself: the shared ones for web engines (scripts/test-web.sh), and
/// those for the folders the user picked (scripts/test-files.sh).
let tests = Context.environment["INDIUM_TESTS"] != nil

let package = Package(
    name: "IndiumAndroid",
    products: [.library(name: "Indium", type: .dynamic, targets: ["IndiumAndroid"])],
    dependencies: [
        .package(path: "../../Packages/DMKit"),
        .package(path: "../../Packages/DMCurl"),
        .package(path: "../../Packages/DMMedia"),
        .package(path: "../../Packages/DMSockets"),
        .package(path: "../../Packages/TorrentKit"),
        .package(path: "../../Packages/Ed2kKit"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    ],
    targets: [
        .target(name: "CIndiumAndroid", cSettings: tests ? [.define("INDIUM_TESTS")] : [], linkerSettings: [.linkedLibrary("android"), .linkedLibrary("log")]),
        .target(
            name: "IndiumAndroid",
            dependencies: ["CIndiumAndroid", .product(name: "DMSockets", package: "DMSockets"), .product(name: "DMCurl", package: "DMCurl"), .product(name: "DMMedia", package: "DMMedia"), .product(name: "TorrentKit", package: "TorrentKit"), .product(name: "Ed2kKit", package: "Ed2kKit"),
                           .product(name: "Crypto", package: "swift-crypto"), .product(name: "CryptoExtras", package: "swift-crypto")]
                + (["DMCore", "DMRuntime", "DMMarket", "DMWeb", "DMSniff", "DMLinux", "DMWasm"] + (tests ? ["DMTestSupport"] : [])).map { .product(name: $0, package: "DMKit") },
            // (Rows: until its own pages here are gone.)
            exclude: ["DMApp/Desktop", "DMApp/Rows/README.md"],
            // As in Packages/DMApp. The app has them with its other files (app/build.gradle.kts).
            resources: [.copy("DMApp/Core/Browser/MediaSourceScript.js"), .copy("DMApp/Core/Browser/FullscreenScript.js")],
            // The full edition; there is no other one here yet (project.yml).
            swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals"), .define("HAS_BITTORRENT"), .define("HAS_ED2K")] + (tests ? [.define("INDIUM_TESTS"), .unsafeFlags(["-Xcc", "-DINDIUM_TESTS"])] : [])
        ),
    ]
)
