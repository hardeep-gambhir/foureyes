// Exporter: to share a picture outside the app, it becomes a wiggle video in the same format
// as the reference camera's: four views, 0.1 s each, forward and back.

import Foundation
import CoreImage
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

public enum Exporter {
    public static func renderCG(_ views: [CIImage]) -> [CGImage] {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        return views.compactMap { wiggleContext.createCGImage($0, from: $0.extent, format: .RGBA8, colorSpace: cs) }
    }

    /// Writes `total` frames at `fps`, each drawn by `frame` into a BGRA pixel buffer.
    public static func writeVideo(to url: URL, width w: Int, height h: Int, fps: Int32 = 30, total: Int,
                                  frame: (Int, CVPixelBuffer) -> Void) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 16_000_000,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for f in 0..<total {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            var pb: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) }
            guard let b = pb else { continue }
            frame(f, b)
            adaptor.append(b, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        if writer.status != .completed { throw writer.error ?? WiggleError.decode }
    }

    /// The wiggle, timed like the reference camera's videos: each view held for 0.1 s and
    /// played forward and back (1-2-3-4-3-2-1-2…), hard cuts, no blending. 20 fps, 2 frames
    /// per view, 6 seconds.
    public static func wiggleOrder(_ n: Int) -> [Int] {
        n < 2 ? [0] : Array(0..<n) + Array((1..<(n - 1)).reversed())
    }

    public static func writeWiggle(_ views: [CGImage], to url: URL, seconds: Double = 6) throws {
        let w = views[0].width - views[0].width % 2, h = views[0].height - views[0].height % 2
        let ci = views.map { CIImage(cgImage: $0) }
        let order = wiggleOrder(views.count)
        let fps: Int32 = 20, hold = 2
        let total = Int(seconds * Double(fps))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        try writeVideo(to: url, width: w, height: h, fps: fps, total: total) { f, pb in
            let img = ci[order[(f / hold) % order.count]]
            wiggleContext.render(img, to: pb, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: cs)
        }
    }

    public static func writeJPEG(_ cg: CGImage, to url: URL, quality: Double = 0.92) {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(d)
    }
}
