// swift-tools-version: 5.10
import PackageDescription

// TorrentKit: BitTorrent engine (libtorrent-rasterbar) for DMCore.
// - CLibTorrent: Vendor/LibTorrent.xcframework, built by scripts/build-libtorrent.sh
//                (libtorrent + OpenSSL + Boost headers + the C bridge in Bridge/; only the bridge
//                header is public). On Windows a DLL, built by Windows/scripts/build-torrent.sh; on Linux
//                and Android libindiumtorrent.so, built by LinuxApp/scripts/build-libtorrent.sh and
//                Android/scripts/build-libtorrent.sh.
// - TorrentKit:  TorrentSession (thin Swift wrapper over the bridge) and TorrentEngine (DownloadEngine)
// - bt-seed:     macOS tool that seeds a file or folder on localhost for manual testing
#if os(Windows)
/// Which Windows is built for, x64 or arm64: the name of its folder in Binaries (Windows/scripts/env.ps1 says it).
#if arch(arm64)
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "arm64")
#else
let platform = "windows-" + (Context.environment["INDIUM_CPU"] ?? "x64")
#endif
let library = Target.systemLibrary(name: "CLibTorrent", path: "Sources/CLibTorrentWindows")
let settings: [LinkerSetting] = [.unsafeFlags(["-L" + Context.packageDirectory + "/Binaries/" + platform])]
#elseif os(Linux)
// Its folder goes to the build as `-Xlinker -L...`.
let library = Target.systemLibrary(name: "CLibTorrent")
let settings: [LinkerSetting] = []
#else
let library = Target.binaryTarget(name: "CLibTorrent", path: "../../Vendor/LibTorrent.xcframework")
let settings: [LinkerSetting] = [.linkedLibrary("c++"), .linkedFramework("CoreFoundation"), .linkedFramework("SystemConfiguration")]
#endif

let package = Package(
    name: "TorrentKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TorrentKit", targets: ["TorrentKit"]),
        .executable(name: "bt-seed", targets: ["bt-seed"]),
    ],
    dependencies: [
        .package(path: "../DMKit"),
    ],
    targets: [
        library,
        .target(
            name: "TorrentKit",
            dependencies: ["CLibTorrent", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit")],
            resources: [.copy("Resources/cacert.pem")],
            linkerSettings: settings
        ),
        .executableTarget(name: "bt-seed", dependencies: ["TorrentKit"]),
        .testTarget(
            name: "TorrentKitTests",
            dependencies: ["TorrentKit", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit")],
            resources: [.copy("Fixtures")]
        ),
    ]
)
