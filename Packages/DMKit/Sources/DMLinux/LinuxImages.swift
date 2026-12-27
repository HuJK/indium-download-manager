import DMCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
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

/// The images as layers, one file per hash. An archive is checked before it is made one, and not kept.
public final class LinuxImageStore: @unchecked Sendable {
    public let folder: URL
    private let transport: any HTTPTransport

    public init(folder: URL, transport: any HTTPTransport = URLSessionTransport.shared) {
        self.folder = folder
        self.transport = transport
    }

    /// The image's layer, made of its archive first when needed.
    func layer(for image: LinuxImage) async throws -> URL {
        let layer = folder.appendingPathComponent("\(image.sha256).erofs")
        if FileManager.default.fileExists(atPath: layer.path) { return layer }
        let archive: URL
        if image.url.isFileURL {
            archive = image.url
        } else {
            let (response, _) = try await transport.send(HTTPRequest(url: image.url))
            guard (200..<300).contains(response.status) else {
                response.body.cancel()
                throw UserFacingError(L("Couldn't download the Linux image (HTTP \(response.status))"))
            }
            archive = FileManager.default.temporaryDirectory.appendingPathComponent("image-\(UUID().uuidString)")
            do { try await response.body.write(to: archive, limit: image.size) } catch {
                try? FileManager.default.removeItem(at: archive)
                // More than there should be is not the image either.
                if (error as? HTTPTransportError)?.kind == .tooLarge { throw Self.isNot(image) }
                throw error
            }
        }
        defer { if !image.url.isFileURL { try? FileManager.default.removeItem(at: archive) } }
        let (size, hash) = try Self.digest(archive)
        guard size == image.size, hash == image.sha256 else { throw Self.isNot(image) }
        try Self.make(layer, of: archive)
        return layer
    }

    private static func isNot(_ image: LinuxImage) -> UserFacingError { UserFacingError(L("The Linux image \"\(image.name)\" doesn't match its hash")) }

    /// A layer is there as a whole or not at all.
    static func make(_ layer: URL, of archive: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: layer.path) { return }
        try fm.createDirectory(at: layer.deletingLastPathComponent(), withIntermediateDirectories: true)
        let part = layer.appendingPathExtension(UUID().uuidString)
        defer { try? fm.removeItem(at: part) }
        try LinuxBackend.makeLayer(archive, at: part)
        do { try fm.moveItem(at: part, to: layer) } catch { if !fm.fileExists(atPath: layer.path) { throw error } }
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
