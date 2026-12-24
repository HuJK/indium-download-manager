import DMCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A base image the Linux environment may use: one arm64 root filesystem, pinned by its hash
/// (plan section 13 Linux environment).
public struct LinuxImage: Codable, Hashable, Sendable {
    /// "alpine:3.22.8": the name a manifest's `runtime.image` gives.
    public var name: String
    public var url: URL
    public var sha256: String
    public var size: Int64

    public init(name: String, url: URL, sha256: String, size: Int64) {
        self.name = name
        self.url = url
        self.sha256 = sha256.lowercased()
        self.size = size
    }
}

/// The images the app accepts. Decided (user, plan section 13): only light distributions
/// (Alpine, Debian, Ubuntu), always with a version (never `latest`), no multi-GB images.
/// Proposal: the app fixes the distributions and the size limit; which versions exist and their
/// hashes come from here, and later from the signed market index.
public struct LinuxImageCatalog: Sendable {
    public static let distributions: Set<String> = ["alpine", "debian", "ubuntu"]
    public static let maxSize: Int64 = 512 << 20

    public var images: [String: LinuxImage]

    public init(_ images: [LinuxImage]) {
        self.images = Dictionary(images.map { ($0.name, $0) }, uniquingKeysWith: { $1 })
    }

    /// Alpine's own minirootfs, checked against its release list (sha256 and size).
    public static let builtIn = LinuxImageCatalog([
        LinuxImage(name: "alpine:3.22.8",
                   url: URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/aarch64/alpine-minirootfs-3.22.8-aarch64.tar.gz")!,
                   sha256: "36091efacd083c1cf5a8c837272530bff4fc72db1fbfdef559f52de0d890bca4", size: 3_971_704),
    ])

    /// The image for a manifest's `runtime.image`, or why there is none.
    public func image(for reference: String) throws -> LinuxImage {
        let parts = reference.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty else {
            throw UserFacingError(L("The Linux image \"\(reference)\" has no version number"))
        }
        guard parts[1] != "latest" else {
            throw UserFacingError(L("A Linux image can't be \"latest\": what that name means changes"))
        }
        guard Self.distributions.contains(parts[0]) else {
            throw UserFacingError(L("Linux images can only be Alpine, Debian or Ubuntu, not \"\(parts[0])\""))
        }
        guard let image = images[reference] else {
            throw UserFacingError(L("There is no Linux image \"\(reference)\""))
        }
        guard image.size <= Self.maxSize else {
            throw UserFacingError(L("The Linux image \"\(reference)\" is too large"))
        }
        return image
    }
}

/// Downloaded images, one file per hash, checked before use.
public final class LinuxImageStore: @unchecked Sendable {
    public let folder: URL
    private let session: URLSession

    public init(folder: URL, session: URLSession = .shared) {
        self.folder = folder
        self.session = session
    }

    public func cached(_ image: LinuxImage) -> URL {
        folder.appendingPathComponent("\(image.sha256).tar.gz")
    }

    /// The image's file, downloaded and checked first when needed.
    public func file(for image: LinuxImage) async throws -> URL {
        let target = cached(image)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let downloaded: URL
        if image.url.isFileURL {
            downloaded = image.url
        } else {
            let (temporary, response) = try await session.download(from: image.url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temporary)
                throw UserFacingError(L("Couldn't download the Linux image (HTTP \(http.statusCode))"))
            }
            downloaded = temporary
        }
        defer { if !image.url.isFileURL { try? FileManager.default.removeItem(at: downloaded) } }
        let (size, hash) = try Self.digest(downloaded)
        guard size == image.size, hash == image.sha256 else {
            throw UserFacingError(L("The Linux image \"\(image.name)\" doesn't match its hash"))
        }
        let partial = target.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.copyItem(at: downloaded, to: partial)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
        return target
    }

    /// Size and sha256 of a file.
    public static func digest(_ url: URL) throws -> (Int64, String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: Int64 = 0
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
            size += Int64(chunk.count)
        }
        return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
