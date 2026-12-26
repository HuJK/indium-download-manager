import AVFoundation
import DMCore
import UniformTypeIdentifiers

/// A file the system's player reads by itself, while it is still on its way: what is asked for and not there yet is
/// waited for.
final class ArrivingAsset: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// An answer ends after so much, or so long. The player asks for all there is up to the end, and while an answer goes on,
    /// it waits for that one: also when the user has gone elsewhere meanwhile. It asks again for what it still wants.
    private static let answer = (bytes: 4 << 20, time: Duration.seconds(1))

    let asset: AVURLAsset
    private let file: ArrivingFile
    private let type: String
    private let queue = DispatchQueue(label: "indium.arriving-asset")
    // On `queue`.
    private var work: [ObjectIdentifier: Task<Void, Never>] = [:]

    init(_ file: ArrivingFile, name: String) {
        self.file = file
        let kind = (name as NSString).pathExtension
        type = (UTType(filenameExtension: kind) ?? .mpeg4Movie).identifier
        // A scheme nobody knows: the system asks here.
        asset = AVURLAsset(url: URL(string: "indium-file://\(file.entry.uuidString)/file.\(kind.lowercased())")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func stop() {
        queue.async { [self] in
            work.values.forEach { $0.cancel() }
            work = [:]
        }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        nonisolated(unsafe) let request = request
        let id = ObjectIdentifier(request)
        work[id] = Task { [weak self, file, type] in
            do {
                try await Self.answer(request, file, type)
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
            self?.queue.async { self?.work[id] = nil }
        }
        return true
    }

    func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        work.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    private static func answer(_ request: AVAssetResourceLoadingRequest, _ file: ArrivingFile, _ type: String) async throws {
        let size = try await file.size()
        if let about = request.contentInformationRequest {
            about.contentType = type
            about.contentLength = size
            about.isByteRangeAccessSupported = true
        }
        guard let wanted = request.dataRequest else { return }
        var left = wanted.requestsAllDataToEndOfResource ? size - wanted.requestedOffset : Int64(wanted.requestedLength), given = 0
        let reader = file.reader(from: wanted.requestedOffset), began = ContinuousClock.now
        var finished = false
        defer { reader.close(finished: finished) }
        while left > 0, let data = try await reader.next(Int(clamping: left)) {
            try Task.checkCancellation()
            wanted.respond(with: data)
            left -= Int64(data.count)
            given += data.count
            if given >= answer.bytes || began.duration(to: .now) >= answer.time { break }
        }
        finished = true
    }
}
