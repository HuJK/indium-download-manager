// swift-tools-version: 5.10
import PackageDescription

// DMMedia: ffmpeg and ffprobe inside the app (DMCore's MediaCore). Run scripts/build-ffmpeg.sh once to make
// Vendor/IndiumMedia.xcframework; Bridge/ is built into it. Android has the same in libindiumffmpeg.so, made by
// Android/scripts/build-ffmpeg.sh, and what is behind the Linux environment's /dev/video* in libindium_media.so
// (build-platform.sh); their folders go to the build as `-Xlinker -L...`.
#if os(macOS)
let media: Target = .binaryTarget(name: "IndiumMedia", path: "../../Vendor/IndiumMedia.xcframework")
let sockets: [Target.Dependency] = [], testsForApple: [String] = []
#else
let media: Target = .systemLibrary(name: "IndiumMedia")
/// Films are given out over the local proxy's sockets (`PlayerNetwork`).
let sockets: [Target.Dependency] = [.product(name: "DMSniff", package: "DMKit")], testsForApple = ["MediaStreamTests.swift"]
#endif

let package = Package(
    name: "DMMedia",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "DMMedia", targets: ["DMMedia"])],
    dependencies: [
        .package(path: "../DMKit"),
    ],
    targets: [
        media,
        .target(name: "DMMedia", dependencies: ["IndiumMedia", .product(name: "DMCore", package: "DMKit")] + sockets),
        .testTarget(name: "DMMediaTests", dependencies: [
            "DMMedia",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMRuntime", package: "DMKit"),
            .product(name: "DMLinux", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ], exclude: ["video"] + testsForApple),
    ]
)
