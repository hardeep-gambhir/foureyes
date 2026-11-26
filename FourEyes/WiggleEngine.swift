// WiggleEngine: turns a short sideways sweep of video into a set of views that all keep the
// subject on the same pixel, so tilting the phone can scrub through real parallax.
//
// 1. Decode the clip upright and in SDR (iPhone video is often HLG HDR; reading it as SDR
//    without tone mapping is what makes it look grey). Keep a small copy for analysis.
// 2. Optical flow between consecutive frames (Vision). Track the subject point through it,
//    and measure, per step, how far the rest of the scene moved relative to the subject
//    (parallax), how much the phone rolled, and how much the subject itself moved.
// 3. Pick frames evenly spaced in accumulated parallax, in the stillest stretch of the sweep.
// 4. Pin the subject: on a face, the point between the eyes; otherwise the tapped point.
//    Shift + derotate each view so it sits on the same pixel, refined with a second,
//    higher-res flow pass around it. Crop to 4:5.
//
// Coordinates in this file are top-left origin pixels unless a name says CI (bottom-left).

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

public enum WiggleError: Error, LocalizedError {
    case noVideoTrack, tooFewFrames, decode, flow
    public var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "That file has no video."
        case .tooFewFrames: return "The clip is too short. Hold the shutter and slide for about a second."
        case .decode: return "Couldn't read that clip."
        case .flow: return "Couldn't measure motion in that clip."
        }
    }
}

public let wiggleContext = CIContext(options: [.cacheIntermediates: false])

// MARK: - Clip

/// A decoded sweep. Small frames for analysis are kept in memory; full-resolution frames are
/// decoded on demand, in one sequential pass over just the stretch that's needed.
public final class SweepClip: @unchecked Sendable {
    public let analysis: [CGImage]   // upright, small, SDR
    public let times: [CMTime]
    public let fullSize: CGSize      // upright size of the frames `full` returns
    public let aSize: CGSize
    public var fullScale: CGFloat { fullSize.width / aSize.width }

    private let asset: AVAsset
    private let track: AVAssetTrack
    private let fullComp: AVVideoComposition
    private var cache: [Int: CIImage] = [:]
    private let lock = NSLock()

    init(analysis: [CGImage], times: [CMTime], fullSize: CGSize, aSize: CGSize, asset: AVAsset, track: AVAssetTrack, fullComp: AVVideoComposition) {
        self.analysis = analysis; self.times = times; self.fullSize = fullSize; self.aSize = aSize
        self.asset = asset; self.track = track; self.fullComp = fullComp
    }

    /// Full-resolution frames for these indices (origin 0, size `fullSize`).
    public func full(_ idx: [Int]) -> [CIImage] {
        lock.lock(); defer { lock.unlock() }
        let need = Set(idx).filter { cache[$0] == nil }
        if !need.isEmpty {
            // keep memory bounded: only what this call wants survives
            cache = cache.filter { idx.contains($0.key) }
            decode(need)
        }
        return idx.map { i in
            cache[i] ?? CIImage(cgImage: analysis[i]).transformed(by: CGAffineTransform(scaleX: fullScale, y: fullScale))
        }
    }

    private func decode(_ need: Set<Int>) {
        guard let r = try? AVAssetReader(asset: asset), let lo = need.min(), let hi = need.max() else { return }
        let pad = CMTime(value: 1, timescale: 240)
        r.timeRange = CMTimeRange(start: CMTimeSubtract(times[lo], pad), end: CMTimeAdd(times[hi], pad))
        let out = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.videoComposition = fullComp
        out.alwaysCopiesSampleData = false
        guard r.canAdd(out) else { return }
        r.add(out)
        guard r.startReading() else { return }
        var left = need
        while !left.isEmpty, let sb = out.copyNextSampleBuffer() {
            let t = CMSampleBufferGetPresentationTimeStamp(sb)
            guard let i = left.first(where: { abs(CMTimeSubtract(times[$0], t).seconds) < 0.006 }),
                  let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let ci = CIImage(cvPixelBuffer: pb)
            // copy out so the reader can recycle its buffer
            if let cg = wiggleContext.createCGImage(ci, from: ci.extent) { cache[i] = CIImage(cgImage: cg) }
            left.remove(i)
        }
        r.cancelReading()
    }
}

public enum SweepLoader {
    /// Decodes up to `maxSeconds` of video for analysis. Frames above ~40 fps are thinned to every
    /// other one. `fullShort` is the short side of the full-resolution frames used for output.
    public static func load(url: URL, start: Double = 0, maxSeconds: Double = 2.0,
                            aShort: CGFloat = 480, fullShort: CGFloat = 1620) async throws -> SweepClip {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw WiggleError.noVideoTrack }
        let (transform, fps) = try await track.load(.preferredTransform, .nominalFrameRate)
        let duration = try await asset.load(.duration)

        let base = try await sdrComposition(asset)
        let upright = base.renderSize
        func comp(_ short: CGFloat) async throws -> AVMutableVideoComposition {
            let c = try await sdrComposition(asset)
            let s = min(1, short / min(upright.width, upright.height))
            let ins = AVMutableVideoCompositionInstruction()
            ins.timeRange = CMTimeRange(start: .zero, duration: duration)
            let li = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            li.setTransform(transform.concatenating(CGAffineTransform(scaleX: s, y: s)), at: .zero)
            ins.layerInstructions = [li]
            c.instructions = [ins]
            c.renderSize = CGSize(width: (upright.width * s).rounded(), height: (upright.height * s).rounded())
            return c
        }
        let small = try await comp(aShort)
        let full = try await comp(fullShort)

        let reader = try AVAssetReader(asset: asset)
        // the composition's instructions cover the asset; the read range must stay inside them
        let t0 = CMTimeMinimum(CMTime(seconds: start, preferredTimescale: 600), duration)
        let t1 = CMTimeMinimum(CMTimeAdd(t0, CMTime(seconds: maxSeconds, preferredTimescale: 600)), duration)
        reader.timeRange = CMTimeRange(start: t0, end: t1)
        let out = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.videoComposition = small
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw WiggleError.decode }

        let stride = fps > 40 ? Int((fps / 30).rounded()) : 1
        var analysis: [CGImage] = [], times: [CMTime] = []
        var i = 0
        while let sb = out.copyNextSampleBuffer() {
            defer { i += 1 }
            guard i % stride == 0, let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let ci = CIImage(cvPixelBuffer: pb)
            guard let a = wiggleContext.createCGImage(ci, from: ci.extent) else { continue }
            analysis.append(a); times.append(CMSampleBufferGetPresentationTimeStamp(sb))
        }
        if reader.status == .failed { throw WiggleError.decode }
        guard analysis.count >= 4 else { throw WiggleError.tooFewFrames }
        return SweepClip(analysis: analysis, times: times, fullSize: full.renderSize,
                         aSize: CGSize(width: analysis[0].width, height: analysis[0].height),
                         asset: asset, track: track, fullComp: full)
    }

    /// Upright composition that converts HDR (HLG / Dolby Vision) to tone-mapped Rec.709 SDR.
    static func sdrComposition(_ asset: AVAsset) async throws -> AVMutableVideoComposition {
        let c = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        c.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        c.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        c.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return c
    }
}

func scaled(_ img: CIImage, _ s: CGFloat) -> CIImage {
    let moved = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    if abs(s - 1) < 0.001 { return moved }
    let f = CIFilter.lanczosScaleTransform()
    f.inputImage = moved; f.scale = Float(s); f.aspectRatio = 1
    let o = f.outputImage!
    let r = CGRect(x: 0, y: 0, width: floor(moved.extent.width * s), height: floor(moved.extent.height * s))
    return o.cropped(to: r)
}

// MARK: - Flow

public struct FlowField {
    public let w: Int, h: Int
    public let data: [Float]       // interleaved dx, dy in *image* pixels (analysis scale), top-left origin, motion A→B
    public let imageW: CGFloat, imageH: CGFloat
    @inline(__always) func at(_ x: Int, _ y: Int) -> (Float, Float) {
        let k = (y * w + x) * 2
        return (data[k], data[k + 1])
    }
    /// sample at image coords
    func sample(_ p: CGPoint) -> (Float, Float) {
        let x = min(w - 1, max(0, Int(p.x / imageW * CGFloat(w))))
        let y = min(h - 1, max(0, Int(p.y / imageH * CGFloat(h))))
        return at(x, y)
    }
}

public enum Flow {
    public static var signX: Float = 1, signY: Float = 1
    /// Vision's vectors come out scaled (≈0.43–0.52 of true motion depending on accuracy and
    /// OS). Measured per image size with a known synthetic shift and cached.
    static var gains: [String: Float] = [:]
    static let gainLock = NSLock()

    public static func gain(for img: CGImage, accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy) -> Float {
        let key = "\(img.width)x\(img.height)-\(accuracy.rawValue)"
        gainLock.lock(); if let g = gains[key] { gainLock.unlock(); return g }; gainLock.unlock()
        let ci = CIImage(cgImage: img)
        let s: CGFloat = 8
        let sh = ci.clampedToExtent().transformed(by: CGAffineTransform(translationX: s, y: 0)).cropped(to: ci.extent)
        var g: Float = 1
        if let b = wiggleContext.createCGImage(sh, from: sh.extent),
           let f = try? raw(img, b, accuracy: accuracy, gain: 1) {
            let (mx, _) = Analyzer.windowMedian(f, CGPoint(x: ci.extent.midX, y: ci.extent.midY), min(ci.extent.width, ci.extent.height) * 0.3)
            if mx > 0.5 { g = Float(s) / mx }
        }
        gainLock.lock(); gains[key] = g; gainLock.unlock()
        return g
    }

    public static func compute(_ a: CGImage, _ b: CGImage, accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy = .high) throws -> FlowField {
        try raw(a, b, accuracy: accuracy, gain: gain(for: a, accuracy: accuracy))
    }

    static func raw(_ a: CGImage, _ b: CGImage, accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy, gain: Float) throws -> FlowField {
        // Vision: handler image = "from", targeted image = "to".
        let req = VNGenerateOpticalFlowRequest(targetedCGImage: b, options: [:])
        req.computationAccuracy = accuracy
        req.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
        do {
            try VNImageRequestHandler(cgImage: a, options: [:]).perform([req])
        } catch {
            // No Neural Engine/GPU path (the simulator, or a busy device): run it on the CPU.
            if let cpu = (try? req.supportedComputeStageDevices)?[.main]?.first(where: { if case .cpu = $0 { return true }; return false }) {
                req.setComputeDevice(cpu, for: .main)
                try VNImageRequestHandler(cgImage: a, options: [:]).perform([req])
            } else { throw error }
        }
        guard let obs = req.results?.first else { throw WiggleError.flow }
        let pb = obs.pixelBuffer
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!
        let sx = Float(a.width) / Float(w) * gain, sy = Float(a.height) / Float(h) * gain
        var data = [Float](repeating: 0, count: w * h * 2)
        for y in 0..<h {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
            for x in 0..<w {
                data[(y * w + x) * 2] = row[x * 2] * sx * signX
                data[(y * w + x) * 2 + 1] = row[x * 2 + 1] * sy * signY
            }
        }
        return FlowField(w: w, h: h, data: data, imageW: CGFloat(a.width), imageH: CGFloat(a.height))
    }
}

// MARK: - Analysis

public struct SweepAnalysis {
    public var flows: [FlowField]        // flows[i] : frame i → i+1
    public var sharpness: [Double]
    public var subject: [CGPoint]        // per frame, analysis px
    public var parallax: [Double]        // accumulated signed parallax, fraction of width
    public var roll: [Double]            // accumulated roll, radians
    public var subjectMotion: [Double]   // per step: how much the subject itself deformed, fraction of width
}

public enum Analyzer {
    public static func analyze(_ clip: SweepClip, subject p0: CGPoint, anchor: Int? = nil, progress: ((Double) -> Void)? = nil) throws -> SweepAnalysis {
        let n = clip.analysis.count
        var flows = [FlowField?](repeating: nil, count: n - 1)
        var failure: Error?
        var done = 0
        let lock = NSLock()
        _ = Flow.gain(for: clip.analysis[0], accuracy: .medium)
        // a few at a time: Vision overlaps CPU pre/post-processing with the Neural Engine
        DispatchQueue.concurrentPerform(iterations: n - 1) { i in
            do {
                let f = try Flow.compute(clip.analysis[i], clip.analysis[i + 1], accuracy: .medium)
                lock.lock(); flows[i] = f; done += 1; let d = done; lock.unlock()
                progress?(Double(d) / Double(n - 1))
            } catch { lock.lock(); failure = error; lock.unlock() }
        }
        if let failure { throw failure }
        var sharp = [Double](repeating: 0, count: n)
        DispatchQueue.concurrentPerform(iterations: n) { i in let s = sharpness(clip.analysis[i]); lock.lock(); sharp[i] = s; lock.unlock() }
        var a = SweepAnalysis(flows: flows.map { $0! }, sharpness: sharp, subject: [], parallax: [], roll: [], subjectMotion: [])
        retrack(&a, clip: clip, subject: p0, anchor: anchor)
        return a
    }

    /// Re-run tracking/parallax for a subject point given in frame `anchor`, using cached flows.
    public static func retrack(_ a: inout SweepAnalysis, clip: SweepClip, subject p0: CGPoint, anchor: Int? = nil) {
        let W = clip.aSize.width, H = clip.aSize.height
        let n = a.flows.count + 1
        let r = min(n - 1, max(0, anchor ?? n / 2))
        let R = max(10, W * 0.045)
        func clampP(_ p: CGPoint) -> CGPoint { CGPoint(x: min(W - 1, max(0, p.x)), y: min(H - 1, max(0, p.y))) }

        var subj = [CGPoint](repeating: p0, count: n)
        for i in r..<(n - 1) {
            let (mx, my) = windowMedian(a.flows[i], subj[i], R)
            subj[i + 1] = clampP(CGPoint(x: subj[i].x + CGFloat(mx), y: subj[i].y + CGFloat(my)))
        }
        if r > 0 {
            for i in Swift.stride(from: r - 1, through: 0, by: -1) {
                var p = subj[i + 1]
                for _ in 0..<4 {
                    let (mx, my) = windowMedian(a.flows[i], p, R)
                    p = clampP(CGPoint(x: subj[i + 1].x - CGFloat(mx), y: subj[i + 1].y - CGFloat(my)))
                }
                subj[i] = p
            }
        }

        var rels: [[Float]] = [], mags: [Float] = [], thetas: [Float] = [], motion: [Double] = []
        for (i, f) in a.flows.enumerated() {
            let p = subj[i]
            let (mx, my) = windowMedian(f, p, R)
            motion.append(Double(windowSpread(f, p, R * 1.6, mx, my)) / Double(W))
            var relX: [Float] = [], ys: [(Float, Float)] = []
            let step = 6
            for y in Swift.stride(from: 0, to: f.h, by: step) {
                for x in Swift.stride(from: 0, to: f.w, by: step) {
                    let (dx, dy) = f.at(x, y)
                    relX.append(dx - mx)
                    ys.append(((Float(x) + 0.5) / Float(f.w) * Float(W) - Float(p.x), dy - my))
                }
            }
            rels.append(relX)
            mags.append(percentile(relX.map { abs($0) }, 0.85))
            thetas.append(robustSlope(ys))
        }
        let refStep = mags.indices.max(by: { mags[$0] < mags[$1] }) ?? 0
        let ref = rels[refStep]
        let inc: [Double] = rels.indices.map { i in
            var dot: Float = 0
            let a = rels[i]
            for k in 0..<min(a.count, ref.count) { dot += a[k] * ref[k] }
            return Double(dot >= 0 ? mags[i] : -mags[i]) / Double(W)
        }
        var par = [Double](repeating: 0, count: n), rol = [Double](repeating: 0, count: n)
        for i in r..<(n - 1) { par[i + 1] = par[i] + inc[i]; rol[i + 1] = rol[i] + Double(thetas[i]) }
        if r > 0 { for i in Swift.stride(from: r - 1, through: 0, by: -1) { par[i] = par[i + 1] - inc[i]; rol[i] = rol[i + 1] - Double(thetas[i]) } }
        a.subject = subj; a.parallax = par; a.roll = rol; a.subjectMotion = motion
    }

    static func windowMedian(_ f: FlowField, _ p: CGPoint, _ r: CGFloat) -> (Float, Float) {
        var xs: [Float] = [], ys: [Float] = []
        let x0 = Int((p.x - r) / f.imageW * CGFloat(f.w)), x1 = Int((p.x + r) / f.imageW * CGFloat(f.w))
        let y0 = Int((p.y - r) / f.imageH * CGFloat(f.h)), y1 = Int((p.y + r) / f.imageH * CGFloat(f.h))
        for y in max(0, y0)...min(f.h - 1, max(0, y1)) {
            for x in max(0, x0)...min(f.w - 1, max(0, x1)) {
                let (dx, dy) = f.at(x, y); xs.append(dx); ys.append(dy)
            }
        }
        if xs.isEmpty { return f.sample(p) }
        return (median(xs), median(ys))
    }

    /// Median distance of the flow around `p` from its median: how non-rigidly the subject moved
    /// (a head turning, a hand waving). A still subject gives ~flow noise.
    static func windowSpread(_ f: FlowField, _ p: CGPoint, _ r: CGFloat, _ mx: Float, _ my: Float) -> Float {
        var d: [Float] = []
        let x0 = Int((p.x - r) / f.imageW * CGFloat(f.w)), x1 = Int((p.x + r) / f.imageW * CGFloat(f.w))
        let y0 = Int((p.y - r) / f.imageH * CGFloat(f.h)), y1 = Int((p.y + r) / f.imageH * CGFloat(f.h))
        for y in Swift.stride(from: max(0, y0), through: min(f.h - 1, max(0, y1)), by: 2) {
            for x in Swift.stride(from: max(0, x0), through: min(f.w - 1, max(0, x1)), by: 2) {
                let (dx, dy) = f.at(x, y); d.append(hypot(dx - mx, dy - my))
            }
        }
        return median(d)
    }

    /// slope of dy against x, robust to parallax outliers (iteratively reweighted)
    static func robustSlope(_ pts: [(Float, Float)]) -> Float {
        guard pts.count > 10 else { return 0 }
        var w = [Float](repeating: 1, count: pts.count)
        var a: Float = 0, b: Float = 0
        for _ in 0..<5 {
            var sw: Float = 0, sx: Float = 0, sy: Float = 0, sxx: Float = 0, sxy: Float = 0
            for (i, q) in pts.enumerated() {
                let wi = w[i]; sw += wi; sx += wi * q.0; sy += wi * q.1; sxx += wi * q.0 * q.0; sxy += wi * q.0 * q.1
            }
            let d = sw * sxx - sx * sx
            if abs(d) < 1e-6 { break }
            b = (sw * sxy - sx * sy) / d
            a = (sy - b * sx) / sw
            let res = pts.map { abs($0.1 - (a + b * $0.0)) }
            let s = max(0.05, median(res) * 1.5)
            for i in 0..<pts.count { w[i] = res[i] <= s ? 1 : s / res[i] }
        }
        return b
    }

    static func sharpness(_ img: CGImage) -> Double {
        let w = img.width, h = img.height
        var g = [UInt8](repeating: 0, count: w * h)
        let ctx = CGContext(data: &g, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0.0, sum2 = 0.0, n = 0.0
        for y in Swift.stride(from: 1, to: h - 1, by: 2) {
            for x in Swift.stride(from: 1, to: w - 1, by: 2) {
                let c = Int(g[y * w + x])
                let l = Int(g[y * w + x - 1]) + Int(g[y * w + x + 1]) + Int(g[(y - 1) * w + x]) + Int(g[(y + 1) * w + x]) - 4 * c
                let v = Double(l); sum += v; sum2 += v * v; n += 1
            }
        }
        let m = sum / n
        return sum2 / n - m * m
    }
}

func median(_ v: [Float]) -> Float { percentile(v, 0.5) }
func percentile(_ v: [Float], _ q: Float) -> Float {
    guard !v.isEmpty else { return 0 }
    let s = v.sorted()
    return s[min(s.count - 1, max(0, Int(Float(s.count - 1) * q)))]
}

// MARK: - Picking the views

public struct ViewPick {
    public var indices: [Int]        // frame indices, in parallax order, distinct
    public var achieved: Double      // parallax spread actually achieved (fraction of width)
    public var maxAvailable: Double
}

public enum Picker {
    /// `strength` is the target parallax spread across the views, as a fraction of frame width
    /// (measured on the 85th-percentile background motion relative to the subject).
    /// Picks the stretch of the sweep that reaches it with the least subject movement.
    public static func pick(_ a: SweepAnalysis, strength: Double, count: Int = 4, anchor: Int? = nil, frameSize: CGSize? = nil) -> ViewPick {
        let c = a.parallax, n = c.count
        let lo = c.min()!, hi = c.max()!
        let maxAvail = hi - lo
        let sharpMed = Double(median(a.sharpness.map { Float($0) }))
        func blurPenalty(_ i: Int) -> Double { max(0, 1 - a.sharpness[i] / max(1e-6, sharpMed)) }
        var motionPrefix = [0.0]
        for m in a.subjectMotion { motionPrefix.append(motionPrefix.last! + m) }

        func inside(_ i: Int) -> Bool {
            guard let fs = frameSize else { return true }
            let p = a.subject[i]
            return p.x > fs.width * 0.12 && p.x < fs.width * 0.88 && p.y > fs.height * 0.08 && p.y < fs.height * 0.92
        }
        var best: (Int, Int, Double)? = nil
        if maxAvail > strength {
            for i in 0..<n {
                guard inside(i) else { continue }
                for j in (i + 1)..<n where abs(c[j] - c[i]) >= strength {
                    guard (i...j).allSatisfy(inside) else { break }
                    // short and still wins: frames of time span, plus how much the subject moved
                    // (0.002 of width per step ≈ one frame), sharp endpoints preferred
                    let moved = (motionPrefix[j] - motionPrefix[i]) / 0.002
                    let near = anchor.map { abs(Double(i + j) / 2 - Double($0)) * 0.1 } ?? 0
                    let score = Double(j - i) + moved + 3 * (blurPenalty(i) + blurPenalty(j)) + near
                    if best == nil || score < best!.2 { best = (i, j, score) }
                    break
                }
            }
        }
        let (ii, jj): (Int, Int) = best.map { ($0.0, $0.1) } ?? {
            let ok = (0..<n).filter(inside)
            let pool = ok.count >= 2 ? ok : Array(0..<n)
            let a0 = pool.min(by: { c[$0] < c[$1] })!, b0 = pool.max(by: { c[$0] < c[$1] })!
            return (min(a0, b0), max(a0, b0))
        }()
        let want = min(count, n)
        var i0 = ii, j0 = jj
        while j0 - i0 < want - 1 { if i0 > 0 { i0 -= 1 }; if j0 - i0 < want - 1 && j0 < n - 1 { j0 += 1 } }
        let span = c[j0] - c[i0]
        var idx = [i0]
        if want > 2 {
            for k in 1..<(want - 1) {
                let target = c[i0] + span * Double(k) / Double(want - 1)
                let lowB = idx.last! + 1, highB = j0 - (want - 1 - k)
                guard lowB <= highB else { idx.append(min(j0 - 1, lowB)); continue }
                var bi = lowB, bs = Double.infinity
                for m in lowB...highB {
                    let s = abs(c[m] - target) / max(1e-6, abs(span) / Double(want - 1)) + 0.5 * blurPenalty(m)
                    if s < bs { bs = s; bi = m }
                }
                idx.append(bi)
            }
        }
        idx.append(j0)
        for k in 1..<idx.count where idx[k] <= idx[k - 1] { idx[k] = min(n - 1, idx[k - 1] + 1) }
        // parallax order: so the first view is always the same end of the swing
        if c[idx.last!] < c[idx.first!] { idx.reverse() }
        return ViewPick(indices: idx, achieved: abs(c[idx.last!] - c[idx.first!]), maxAvailable: maxAvail)
    }
}

// MARK: - Faces

public enum Face {
    /// The point between the eyes of the face nearest `p` (full px, top-left), if `p` is on or
    /// near a face. That's where a viewer looks, so it's the point to hold still.
    public static func eyes(in img: CIImage, near p: CGPoint) -> CGPoint? {
        let s = min(1, 1280 / max(img.extent.width, img.extent.height))
        let small = scaled(img, s)
        guard let cg = wiggleContext.createCGImage(small, from: small.extent) else { return nil }
        let req = VNDetectFaceLandmarksRequest()
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        let q = CGPoint(x: p.x * s, y: p.y * s)
        var best: (CGPoint, CGFloat)?
        for f in req.results ?? [] {
            let bb = f.boundingBox
            let box = CGRect(x: bb.minX * W, y: (1 - bb.maxY) * H, width: bb.width * W, height: bb.height * H)
            guard box.insetBy(dx: -box.width, dy: -box.height).contains(q) else { continue }
            guard let lm = f.landmarks, let l = lm.leftPupil ?? lm.leftEye, let r = lm.rightPupil ?? lm.rightEye else { continue }
            func centre(_ reg: VNFaceLandmarkRegion2D) -> CGPoint {
                let pts = reg.pointsInImage(imageSize: CGSize(width: W, height: H))
                let x = pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y = pts.map(\.y).reduce(0, +) / CGFloat(pts.count)
                return CGPoint(x: x, y: H - y)
            }
            let a = centre(l), b = centre(r)
            let e = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let d = hypot(e.x - q.x, e.y - q.y)
            if best == nil || d < best!.1 { best = (e, d) }
        }
        return best.map { CGPoint(x: $0.0.x / s, y: $0.0.y / s) }
    }
}

// MARK: - Alignment and crop

public struct AlignedViews {
    public var images: [CIImage]     // aligned, cropped, scaled to output size, origin 0
    public var size: CGSize
    public var pivotInOutput: CGPoint  // top-left origin
    public var crop: CGRect = .zero    // in the reference full-res frame, CI coords
    public var outScale: CGFloat = 1
    public var ref: Int = 0            // which of `images` is untransformed
    public var onFace = false

    /// A point in the output (top-left px) → the same point in the reference view's full-res
    /// frame (top-left px). The reference view is untransformed, only cropped and scaled.
    public func sourcePoint(forOutput p: CGPoint, frameHeight: CGFloat) -> CGPoint {
        let x = crop.minX + p.x / outScale
        let yCI = crop.minY + (size.height - p.y) / outScale
        return CGPoint(x: x, y: frameHeight - yCI)
    }
}

public enum Aligner {
    public static func align(_ clip: SweepClip, _ a: SweepAnalysis, _ pick: ViewPick,
                             outWidth: CGFloat = 1080, aspect: CGFloat = 4.0 / 5.0, snapToFace: Bool = true) -> AlignedViews {
        let m = clip.fullScale
        let H = clip.fullSize.height, W = clip.fullSize.width
        let n = pick.indices.count
        let ref = n / 2
        var pts = pick.indices.map { CGPoint(x: a.subject[$0].x * m, y: a.subject[$0].y * m) }
        let rolls = pick.indices.map { a.roll[$0] - a.roll[pick.indices[ref]] }
        let views = clip.full(pick.indices)

        // On a face, hold the point between the eyes still: track it per view with landmarks.
        var onFace = false
        if snapToFace, let e0 = Face.eyes(in: views[ref], near: pts[ref]) {
            var eyes: [CGPoint?] = Array(repeating: nil, count: n)
            eyes[ref] = e0
            let eyeLock = NSLock()
            DispatchQueue.concurrentPerform(iterations: n) { k in
                guard k != ref else { return }
                let e = Face.eyes(in: views[k], near: CGPoint(x: pts[k].x + e0.x - pts[ref].x, y: pts[k].y + e0.y - pts[ref].y))
                eyeLock.lock(); eyes[k] = e; eyeLock.unlock()
            }
            if eyes.allSatisfy({ $0 != nil }) { pts = eyes.map { $0! }; onFace = true }
        }

        // Refinement: flow between the reference view and each view, on a patch around the pin,
        // after the coarse alignment. Residual median motion corrects the pin.
        var fixes = [CGPoint?](repeating: nil, count: n)
        let fixLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: n) { k in
            guard k != ref else { return }
            let d = residual(views[ref], pts[ref], views[k], pts[k], rolls[k], frameH: H, tight: onFace)
            fixLock.lock(); fixes[k] = d; fixLock.unlock()
        }
        for k in 0..<n { if let d = fixes[k] { pts[k].x += d.x; pts[k].y += d.y } }

        func ci(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: H - p.y) }
        let pin = ci(pts[ref])
        let tfs: [CGAffineTransform] = (0..<n).map { k in
            let s = ci(pts[k])
            // Vision/top-left roll θ (dy grows with x) is a clockwise-on-screen rotation; in
            // y-up coordinates that is rotation by -θ, so undo with +θ.
            return CGAffineTransform(translationX: -s.x, y: -s.y)
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(rolls[k])))
                .concatenating(CGAffineTransform(translationX: pin.x, y: pin.y))
        }

        // Largest crop of the given aspect whose corners lie inside every transformed view.
        let src = CGRect(x: 0, y: 0, width: W, height: H)
        func fits(_ r: CGRect) -> Bool {
            for t in tfs {
                let inv = t.inverted()
                for c in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                          CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)] {
                    if !src.insetBy(dx: -0.5, dy: -0.5).contains(c.applying(inv)) { return false }
                }
            }
            return true
        }
        let maxW = min(W, H * aspect)
        var center = CGPoint(x: W / 2, y: H / 2)
        center.x += (pin.x - center.x) * 0.35
        center.y += (pin.y - center.y) * 0.35
        var lo: CGFloat = 0.2, hi: CGFloat = 1.0
        func rect(_ s: CGFloat, _ c: CGPoint) -> CGRect {
            let w = maxW * s, h = w / aspect
            var r = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
            r.origin.x = min(max(0, r.origin.x), W - w); r.origin.y = min(max(0, r.origin.y), H - h)
            return r
        }
        for _ in 0..<24 { let mid = (lo + hi) / 2; if fits(rect(mid, center)) { lo = mid } else { hi = mid } }
        let crop = rect(lo, center)
        let outS = outWidth / crop.width
        let size = CGSize(width: outWidth.rounded(), height: (outWidth / aspect).rounded())
        let out = views.enumerated().map { (k, img) -> CIImage in
            img.clampedToExtent()
                .transformed(by: tfs[k])
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: outS, y: outS))
                .cropped(to: CGRect(origin: .zero, size: size))
        }
        let pivotCI = CGPoint(x: (pin.x - crop.minX) * outS, y: (pin.y - crop.minY) * outS)
        return AlignedViews(images: out, size: size, pivotInOutput: CGPoint(x: pivotCI.x, y: size.height - pivotCI.y),
                            crop: crop, outScale: outS, ref: ref, onFace: onFace)
    }

    /// Residual motion at the pin between ref and view k after coarse alignment, in full px (top-left).
    static func residual(_ refImg: CIImage, _ pr: CGPoint, _ img: CIImage, _ pk: CGPoint, _ roll: Double, frameH: CGFloat, tight: Bool) -> CGPoint? {
        let side: CGFloat = min(refImg.extent.width, refImg.extent.height) * (tight ? 0.24 : 0.42)
        let out: CGFloat = 384
        let s = out / side
        func patch(_ im: CIImage, _ p: CGPoint, _ th: Double) -> CGImage? {
            let c = CGPoint(x: p.x, y: frameH - p.y)
            let t = CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(th)))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: out / 2, y: out / 2))
            let r = im.clampedToExtent().transformed(by: t).cropped(to: CGRect(x: 0, y: 0, width: out, height: out))
            return wiggleContext.createCGImage(r, from: r.extent)
        }
        guard let A = patch(refImg, pr, 0), let B = patch(img, pk, roll),
              let f = try? Flow.compute(A, B) else { return nil }
        let (dx, dy) = Analyzer.windowMedian(f, CGPoint(x: out / 2, y: out / 2), out * (tight ? 0.12 : 0.16))
        let c = cos(-roll), sn = sin(-roll)
        let ux = Double(dx) / Double(s), uy = Double(dy) / Double(s)
        let rx = ux * c + uy * sn, ry = -ux * sn + uy * c
        if abs(rx) > Double(side) * 0.2 || abs(ry) > Double(side) * 0.2 { return nil }
        return CGPoint(x: rx, y: ry)
    }
}
