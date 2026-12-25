// swift-tools-version: 5.10
import PackageDescription

// DMMedia: ffmpeg and ffprobe inside the app (DMCore's MediaCore). Run scripts/build-ffmpeg.sh once to make
// Vendor/IndiumMedia.xcframework; Bridge/ is built into it.
let package = Package(
    name: "DMMedia",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "DMMedia", targets: ["DMMedia"])],
    dependencies: [
        .package(path: "../DMKit"),
    ],
    targets: [
        .binaryTarget(name: "IndiumMedia", path: "../../Vendor/IndiumMedia.xcframework"),
        .target(name: "DMMedia", dependencies: ["IndiumMedia", .product(name: "DMCore", package: "DMKit")]),
        .testTarget(name: "DMMediaTests", dependencies: [
            "DMMedia",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMRuntime", package: "DMKit"),
            .product(name: "DMLinux", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ], exclude: ["video"]),
    ]
)
