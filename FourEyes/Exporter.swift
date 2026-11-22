// Exporter: writes the 4 views as a looping wiggle.
// Timing matches the RETO/Nishika outputs on hudzah.com: views 1-2-3-4-3-2, each held
// 100 ms (two frames at 20 fps), repeated to fill 6 seconds.

import Foundation
import CoreImage
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

public enum Exporter {
    public static let order = [0, 1, 2, 3, 2, 1]
    public static let viewDuration = 0.1

    public static func renderCG(_ views: [CIImage]) -> [CGImage] {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        return views.compactMap { wiggleContext.createCGImage($0, from: $0.extent, format: .RGBA8, colorSpace: cs) }
    }

    public static func writeMP4(_ views: [CGImage], to url: URL, seconds: Double = 6) throws {
        try? FileManager.default.removeItem(at: url)
        let w = views[0].width, h = views[0].height
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 14_000_000,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let buffers: [CVPixelBuffer] = views.map { cg in
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pb)
            let b = pb!
            CVPixelBufferLockBaseAddress(b, [])
            let ctx = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(b), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            CVPixelBufferUnlockBaseAddress(b, [])
            return b
        }
        let fps: Int32 = 20
        let total = Int(seconds * Double(fps))
        let hold = Int((viewDuration * Double(fps)).rounded())
        for f in 0..<total {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
            let v = order[(f / hold) % order.count]
            adaptor.append(buffers[v], withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        if writer.status != .completed { throw writer.error ?? WiggleError.decode }
    }

    public static func writeGIF(_ views: [CGImage], to url: URL, width: Int = 720) throws {
        try? FileManager.default.removeItem(at: url)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, order.count, nil) else { throw WiggleError.decode }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let small = views.map { cg -> CGImage in
            let h = Int(Double(cg.height) * Double(width) / Double(cg.width))
            let ctx = CGContext(data: nil, width: width, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: h))
            return ctx.makeImage()!
        }
        for v in order {
            CGImageDestinationAddImage(dest, small[v], [kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: viewDuration, kCGImagePropertyGIFUnclampedDelayTime: viewDuration]] as CFDictionary)
        }
        if !CGImageDestinationFinalize(dest) { throw WiggleError.decode }
    }
}
