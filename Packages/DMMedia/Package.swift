// swift-tools-version: 5.10
import PackageDescription

// DMMedia: ffmpeg and ffprobe inside the app (DMCore's MediaCore). Run scripts/build-ffmpeg.sh once to make
// Vendor/IndiumMedia.xcframework; Bridge/ is built into it. Android and Linux have the same in
// libindiumffmpeg.so (Android/scripts/build-ffmpeg.sh, LinuxApp/scripts/build-ffmpeg.sh), and what is behind the Linux
// environment's /dev/video* in libindium_media.so (build-platform.sh); their folders go to the build as `-Xlinker -L...`.
// Windows has both as DLLs in Binaries/windows-<cpu> (Windows/scripts/build-ffmpeg.sh).
#if os(macOS)
let media: Target = .binaryTarget(name: "IndiumMedia", path: "../../Vendor/IndiumMedia.xcframework")
let sockets: [Target.Dependency] = [], testsForApple: [String] = []
let client: [Package.Dependency] = [], usesClient: [Target.Dependency] = []
let settings: [LinkerSetting] = []
#else
let media: Target = .systemLibrary(name: "IndiumMedia")
#if os(Windows)
/// Which Windows is built for, x64 or arm64: the name of its folder in Binaries (Windows/scripts/env.ps1 says it).
#if arch(arm64)
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "arm64")
#else
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "x64")
#endif
/// What the app asks with there; its tests take it as well.
let client: [Package.Dependency] = [.package(path: "../DMCurl")], usesClient: [Target.Dependency] = [.product(name: "DMCurl", package: "DMCurl")]
let settings: [LinkerSetting] = [.unsafeFlags(["-L" + Context.packageDirectory + "/Binaries/" + platform])]
#else
let client: [Package.Dependency] = [], usesClient: [Target.Dependency] = []
let settings: [LinkerSetting] = []
#endif
/// Films are given out over the local proxy's sockets (`PlayerNetwork`).
let sockets: [Target.Dependency] = [.product(name: "DMSniff", package: "DMKit")], testsForApple = ["MediaStreamTests.swift"]
#endif

let package = Package(
    name: "DMMedia",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "DMMedia", targets: ["DMMedia"])],
    dependencies: [
        .package(path: "../DMKit"),
    ] + client,
    targets: [
        media,
        .target(name: "DMMedia", dependencies: ["IndiumMedia", .product(name: "DMCore", package: "DMKit")] + sockets, linkerSettings: settings),
        .testTarget(name: "DMMediaTests", dependencies: [
            "DMMedia",
            .product(name: "DMCore", package: "DMKit"),
            .product(name: "DMRuntime", package: "DMKit"),
            .product(name: "DMLinux", package: "DMKit"),
            .product(name: "DMTestSupport", package: "DMKit"),
        ] + usesClient, exclude: ["video"] + testsForApple),
    ]
)
