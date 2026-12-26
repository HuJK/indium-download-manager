// swift-tools-version: 5.10
import PackageDescription

// TorrentKit: BitTorrent engine (libtorrent-rasterbar) for DMCore.
// - CLibTorrent: Vendor/LibTorrent.xcframework, built by scripts/build-libtorrent.sh
//                (libtorrent + OpenSSL + Boost headers + the C bridge in Bridge/; only the bridge
//                header is public)
// - TorrentKit:  TorrentSession (thin Swift wrapper over the bridge) and TorrentEngine (DownloadEngine)
// - bt-seed:     macOS tool that seeds a file or folder on localhost for manual testing
//
// Android has the same bridge and libraries in libindiumtorrent.so (Android/scripts/build-libtorrent.sh), whose folder goes to
// the build as `-Xlinker -L...`.
#if os(macOS)
let libtorrent: Target = .binaryTarget(name: "CLibTorrent", path: "../../Vendor/LibTorrent.xcframework")
let system: [LinkerSetting] = [.linkedLibrary("c++"), .linkedFramework("CoreFoundation"), .linkedFramework("SystemConfiguration")]
#else
let libtorrent: Target = .systemLibrary(name: "CLibTorrent")
let system: [LinkerSetting] = []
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
        libtorrent,
        .target(
            name: "TorrentKit",
            dependencies: ["CLibTorrent", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit")],
            resources: [.copy("Resources/cacert.pem")],
            linkerSettings: system
        ),
        .executableTarget(name: "bt-seed", dependencies: ["TorrentKit"]),
        .testTarget(
            name: "TorrentKitTests",
            dependencies: ["TorrentKit", .product(name: "DMCore", package: "DMKit"), .product(name: "CFirewall", package: "DMKit")],
            resources: [.copy("Fixtures")]
        ),
    ]
)
