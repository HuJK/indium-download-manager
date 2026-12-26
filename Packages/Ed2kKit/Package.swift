// swift-tools-version: 5.10
import PackageDescription

// Ed2kKit: the ed2k and Kad networks for DMCore, on njMule's engine (Rust, GPL-3.0-or-later). The full edition only.
// - Ed2k:    Vendor/Ed2k.xcframework, built by scripts/build-ed2k.sh (rust/, patch/ and Bridge/ here,
//            Packages/NativeGate; only the bridge header is public); on Android libindiumed2k.so, built by Android/scripts/build-ed2k.sh
// - Ed2kKit: Ed2kSession (thin Swift wrapper over the bridge) and Ed2kEngine (DownloadEngine)
#if os(Linux)
let library = Target.systemLibrary(name: "Ed2k")
#else
let library = Target.binaryTarget(name: "Ed2k", path: "../../Vendor/Ed2k.xcframework")
#endif

let package = Package(
    name: "Ed2kKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "Ed2kKit", targets: ["Ed2kKit"])],
    dependencies: [.package(path: "../DMKit")],
    targets: [
        library,
        .target(name: "Ed2kKit", dependencies: [
            "Ed2k", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit"),
        ]),
        .testTarget(name: "Ed2kKitTests", dependencies: [
            "Ed2kKit", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit"),
        ]),
    ]
)
