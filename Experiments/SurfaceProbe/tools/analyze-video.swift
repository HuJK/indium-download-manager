// Counts exposed placeholder pixels (#ff00ff) in every frame of a simulator recording or in PNG files.
// The native page covers the placeholder exactly when it is aligned, so any magenta means misalignment.
//
// usage: analyze-video <video.mp4 | image.png ...> <out.json> [x,y ...]   (x,y in pixels: colour samples)
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

struct Frame: Codable {
    var t: Double
    var magenta: Int          // magenta pixels (every 2nd pixel in each direction)
    var rows: Int             // rows (step 2) that contain magenta
    var bbox: [Int]           // minX, minY, maxX, maxY in pixels, empty if none
    var samples: [[Int]]      // RGB at the requested points
}

func scan(_ base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, bgra: Bool, points: [(Int, Int)]) -> (Int, Int, [Int], [[Int]]) {
    var count = 0, rows = 0
    var minX = width, minY = height, maxX = -1, maxY = -1
    for y in stride(from: 0, to: height, by: 2) {
        let row = base + y * bytesPerRow
        var inRow = false
        for x in stride(from: 0, to: width, by: 2) {
            let p = row + x * 4
            let r = Int(bgra ? p[2] : p[0]), g = Int(p[1]), b = Int(bgra ? p[0] : p[2])
            if r > 200 && g < 90 && b > 200 {
                count += 1
                inRow = true
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        if inRow { rows += 1 }
    }
    let samples = points.map { (x, y) -> [Int] in
        guard x >= 0, y >= 0, x < width, y < height else { return [] }
        let p = base + y * bytesPerRow + x * 4
        return bgra ? [Int(p[2]), Int(p[1]), Int(p[0])] : [Int(p[0]), Int(p[1]), Int(p[2])]
    }
    return (count, rows, maxX >= 0 ? [minX, minY, maxX, maxY] : [], samples)
}

let args = CommandLine.arguments
let inputs = args.dropFirst().filter { $0.hasSuffix(".mp4") || $0.hasSuffix(".mov") || $0.hasSuffix(".png") }
let outPath = args.dropFirst().first { $0.hasSuffix(".json") }!
let points: [(Int, Int)] = args.dropFirst().compactMap {
    let p = $0.split(separator: ",")
    guard p.count == 2, let x = Int(p[0]), let y = Int(p[1]) else { return nil }
    return (x, y)
}
var frames: [Frame] = []
for input in inputs {
    let url = URL(fileURLWithPath: input)
    if input.hasSuffix(".png") {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let r = px.withUnsafeBufferPointer { scan($0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, bgra: false, points: points) }
        frames.append(Frame(t: 0, magenta: r.0, rows: r.1, bbox: r.2, samples: r.3))
        print(input, "magenta", r.0, "rows", r.1, "bbox", r.2)
        continue
    }
    let asset = AVURLAsset(url: url)
    let sem = DispatchSemaphore(value: 0)
    var track: AVAssetTrack?
    Task { track = try? await asset.loadTracks(withMediaType: .video).first; sem.signal() }
    sem.wait()
    guard let track else { fatalError("no video track") }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    reader.add(output)
    reader.startReading()
    while let sb = output.copyNextSampleBuffer() {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let r = scan(base, width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb),
                     bytesPerRow: CVPixelBufferGetBytesPerRow(pb), bgra: true, points: points)
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        frames.append(Frame(t: t, magenta: r.0, rows: r.1, bbox: r.2, samples: r.3))
    }
}
let data = try JSONEncoder().encode(frames)
try data.write(to: URL(fileURLWithPath: outPath))
print("frames", frames.count, "with magenta", frames.filter { $0.rows > 1 }.count)
