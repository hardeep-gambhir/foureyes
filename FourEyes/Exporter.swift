// Exporter: the picture is meant to be tilted in the app. To share it elsewhere, it becomes a
// short video of the same view swaying gently side to side, as if someone were tilting it.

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

    /// Position along the swing (-1…1) for frame f of a seamless loop.
    public static func swing(_ f: Int, of total: Int) -> Double { sin(Double(f) / Double(total) * 2 * .pi) }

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

    /// Sweep frames (in parallax order) → a gentle sway, crossfading between neighbours.
    public static func writeSway(_ views: [CGImage], to url: URL, seconds: Double = 4) throws {
        let w = views[0].width, h = views[0].height
        let ci = views.map { CIImage(cgImage: $0) }
        let fps: Int32 = 30
        let total = Int(seconds * Double(fps))
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        try writeVideo(to: url, width: w, height: h, fps: fps, total: total) { f, pb in
            let img = blend(ci, at: (swing(f, of: total) + 1) / 2)
            wiggleContext.render(img, to: pb, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: cs)
        }
    }

    /// The view at position t (0…1) along the frames: a crossfade of the two nearest.
    public static func blend(_ views: [CIImage], at t: Double) -> CIImage {
        let x = min(1, max(0, t)) * Double(views.count - 1)
        let i = min(views.count - 2, Int(x)), fr = x - Double(i)
        let f = CIFilter(name: "CIDissolveTransition")!
        f.setValue(views[i], forKey: kCIInputImageKey)
        f.setValue(views[i + 1], forKey: kCIInputTargetImageKey)
        f.setValue(fr, forKey: kCIInputTimeKey)
        return f.outputImage!.cropped(to: views[0].extent)
    }

    public static func writeJPEG(_ cg: CGImage, to url: URL, quality: Double = 0.92) {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationFinalize(d)
    }
}
