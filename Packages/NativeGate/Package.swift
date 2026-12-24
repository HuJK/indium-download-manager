// swift-tools-version: 5.10
import PackageDescription

// NativeGate itself is not linked as a package: each library builds its own copy (scripts/build-libtorrent.sh,
// build-ed2k.sh, build-ffmpeg.sh). This package only tests it on the Mac.
let package = Package(
    name: "NativeGate",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CNativeGate", path: ".", exclude: ["Tests", "gate_replaces.cpp"], sources: ["gate.cpp"], publicHeadersPath: "."),
        .testTarget(name: "NativeGateTests", dependencies: ["CNativeGate"]),
    ],
    cxxLanguageStandard: .cxx17
)
