// swift-tools-version: 5.10
import Foundation
import PackageDescription

// The app of Windows and Linux: all of it but its screens, which are in ../App (Kotlin). Indium.exe is this program; it starts Java,
// in its own process, for the screens.
// - CIndiumDesktop: Java and what Swift cannot ask of the system.
// - Indium:         the system's `Platform`, and what the screens show and ask. It compiles the shared app (Packages/DMApp) itself, as
//                   the Apple targets do: the folder is a link.
let crypto: [Target.Dependency] = [.product(name: "Crypto", package: "swift-crypto"), .product(name: "CryptoExtras", package: "swift-crypto")]

// BitTorrent, ed2k, FFmpeg and WebAssembly: libraries that the scripts of Windows/ and LinuxApp/ make. Without them the rest builds.
func has(_ kit: String, _ library: String) -> Bool {
    #if os(Windows)
    #if arch(arm64)
    let cpu = Context.environment["INDIUM_CPU"] ?? "arm64"
    #else
    let cpu = Context.environment["INDIUM_CPU"] ?? "x64"
    #endif
    return FileManager.default.fileExists(atPath: Context.packageDirectory + "/../../Packages/\(kit)/Binaries/windows-\(cpu)/\(library).lib")
    #else
    // The folders that the linker is given.
    return (Context.environment["INDIUM_LIBRARIES"] ?? "").split(separator: ":").contains { FileManager.default.fileExists(atPath: "\($0)/lib\(library).so") }
    #endif
}

// What Linux's desktop is asked with, the local proxy's sockets, the web engine (HAS_WEB), and FFmpeg.
#if os(Linux)
let system: [Target] = [
    .systemLibrary(name: "CGtk", pkgConfig: "gtk+-3.0", providers: [.apt(["libgtk-3-dev"])]),
    .systemLibrary(name: "CSecret", pkgConfig: "libsecret-1", providers: [.apt(["libsecret-1-dev"])]),
]
let usesSystem: [Target.Dependency] = ["CGtk", "CSecret"]
let sockets: [Package.Dependency] = [.package(path: "../../Packages/DMSockets"), .package(path: "../../Packages/DMWebKitGTK"), .package(path: "../../Packages/DMMedia")]
let usesSockets: [Target.Dependency] = [.product(name: "DMSockets", package: "DMSockets"), .product(name: "DMWebKitGTK", package: "DMWebKitGTK"), .product(name: "DMMedia", package: "DMMedia")]
let hasWeb = true
#else
let system: [Target] = [], usesSystem: [Target.Dependency] = [], hasMedia = has("DMMedia", "indiumffmpeg")
// WebView2's header comes with its SDK (Windows/scripts/get-webview2.sh).
let hasWeb = hasMedia && has("DMSockets", "indiumtls") && FileManager.default.fileExists(atPath: Context.packageDirectory + "/../../Packages/DMWebView2/Binaries/include/WebView2.h")
let kits = (hasMedia ? ["DMMedia"] : []) + (hasWeb ? ["DMSockets", "DMWebView2"] : [])
let sockets: [Package.Dependency] = kits.map { .package(path: "../../Packages/" + $0) }
let usesSockets: [Target.Dependency] = kits.map { .product(name: $0, package: $0) }
#endif

// (As Packages/DMKit has it.)
let wasm = has("DMKit", "indium_wasm") ? ["DMWasm"] : []
let peers = [("TorrentKit", "HAS_BITTORRENT", has("TorrentKit", "indiumtorrent")), ("Ed2kKit", "HAS_ED2K", has("Ed2kKit", "indiumed2k"))].filter(\.2)

let package = Package(
    name: "IndiumDesktop",
    dependencies: [
        .package(path: "../../Packages/DMKit"),
        .package(path: "../../Packages/DMCurl"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.0.0"),
    ] + sockets + peers.map { .package(path: "../../Packages/" + $0.0) },
    targets: system + [
        .target(name: "CIndiumDesktop", dependencies: usesSystem, linkerSettings: ["advapi32", "crypt32", "ole32", "powrprof", "shell32", "shlwapi", "user32", "winhttp"]
            .map { .linkedLibrary($0, .when(platforms: [.windows])) } + [.linkedLibrary("crypto", .when(platforms: [.linux]))]),
        .executableTarget(
            name: "Indium",
            dependencies: ["CIndiumDesktop", .product(name: "DMCurl", package: "DMCurl")] + crypto + usesSockets
                + peers.map { .product(name: $0.0, package: $0.0) } + (["DMCore", "DMRuntime", "DMMarket", "DMWeb", "DMSniff", "DMLinux"] + wasm).map { .product(name: $0, package: "DMKit") },
            exclude: ["DMApp/Mobile", "DMApp/Rows/README.md"],
            // As in Packages/DMApp. The app has them with its other files (App/build.gradle.kts).
            resources: [.copy("DMApp/Core/Browser/MediaSourceScript.js"), .copy("DMApp/Core/Browser/FullscreenScript.js"), .embedInCode("Player/Player.html")],
            swiftSettings: [.enableUpcomingFeature("BareSlashRegexLiterals")] + peers.map { .define($0.1) } + (hasWeb ? [.define("HAS_WEB")] : [])
        ),
    ]
)
