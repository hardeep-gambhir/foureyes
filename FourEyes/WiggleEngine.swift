// WiggleEngine: turns a short sideways sweep of video into a 4-view wigglegram,
// the way a 4-lens stereo film camera (Nishika N8000, Nimslo) does it in one shot.
//
// 1. Decode the clip upright, keep a small copy for analysis and a mid-res JPEG per frame.
// 2. Optical flow between consecutive frames (Vision). Track the subject point through it,
//    and measure, per step, how far the rest of the scene moved relative to the subject
//    (parallax) and how much the phone rolled.
// 3. Pick 4 frames evenly spaced in accumulated parallax, sized to the strength you ask for.
// 4. Pin the subject: shift + derotate each view so the subject sits on the same pixel,
//    refined with a second, higher-res flow pass around the subject. Crop to 4:5.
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

public struct SweepClip {
    public var frames: [Data]        // upright JPEG, mid-res
    public var analysis: [CGImage]   // upright, small
    public var times: [Double]
    public var midSize: CGSize
    public var aSize: CGSize
    public var midScale: CGFloat { midSize.width / aSize.width }
}

public enum SweepLoader {
    /// Decodes up to `maxSeconds` of video. Frames above ~40 fps are thinned to every other one.
    public static func load(url: URL, start: Double = 0, maxSeconds: Double = 2.0,
                            midLong: CGFloat = 2560, aShort: CGFloat = 480) async throws -> SweepClip {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw WiggleError.noVideoTrack }
        let (transform, fps) = try await track.load(.preferredTransform, .nominalFrameRate)
        let orient = orientation(for: transform)

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                       duration: CMTime(seconds: maxSeconds, preferredTimescale: 600))
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw WiggleError.decode }

        let stride = fps > 40 ? Int((fps / 30).rounded()) : 1
        var frames: [Data] = [], analysis: [CGImage] = [], times: [Double] = []
        var midSize = CGSize.zero, aSize = CGSize.zero
        var i = 0
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        while let sb = out.copyNextSampleBuffer() {
            defer { i += 1 }
            guard i % stride == 0, let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            let img = CIImage(cvPixelBuffer: pb).oriented(orient)
            let e = img.extent
            let long = max(e.width, e.height), short = min(e.width, e.height)
            let ms = min(1, midLong / long)
            let mid = scaled(img, ms)
            let asc = aShort / short
            let small = scaled(img, asc)
            guard let jpg = wiggleContext.jpegRepresentation(of: mid, colorSpace: cs,
                                                             options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.93]),
                  let a = wiggleContext.createCGImage(small, from: small.extent) else { continue }
            frames.append(jpg); analysis.append(a); times.append(t)
            midSize = mid.extent.size; aSize = small.extent.size
            autoreleasepool {}
        }
        if reader.status == .failed { throw WiggleError.decode }
        guard frames.count >= 4 else { throw WiggleError.tooFewFrames }
        return SweepClip(frames: frames, analysis: analysis, times: times, midSize: midSize, aSize: aSize)
    }

    static func orientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        let a = atan2(t.b, t.a) * 180 / .pi
        switch Int(a.rounded()) {
        case 90: return .right
        case -90: return .left
        case 180, -180: return .down
        default: return .up
        }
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
    /// Calibrated by `harness calibrate`: sign and scale that turn Vision's raw output into
    /// "where a pixel of A went in B", in A's pixel units.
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
        // Flow vectors come in flow-image pixels; convert to analysis-image pixels.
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
}

public enum Analyzer {
    public static func analyze(_ clip: SweepClip, subject p0: CGPoint, anchor: Int? = nil, progress: ((Double) -> Void)? = nil) throws -> SweepAnalysis {
        var flows: [FlowField] = []
        let n = clip.analysis.count
        for i in 0..<(n - 1) {
            flows.append(try Flow.compute(clip.analysis[i], clip.analysis[i + 1], accuracy: .medium))
            progress?(Double(i + 1) / Double(n - 1))
        }
        let sharp = clip.analysis.map(sharpness)
        var a = SweepAnalysis(flows: flows, sharpness: sharp, subject: [], parallax: [], roll: [])
        retrack(&a, clip: clip, subject: p0, anchor: anchor)
        return a
    }

    /// Re-run tracking/parallax for a subject point given in frame `anchor`, using cached flows.
    /// Tracks forward and backward from the anchor. Cheap (no new flow).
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
                // find p with p + flow_i(p) = subj[i+1]
                var p = subj[i + 1]
                for _ in 0..<4 {
                    let (mx, my) = windowMedian(a.flows[i], p, R)
                    p = clampP(CGPoint(x: subj[i + 1].x - CGFloat(mx), y: subj[i + 1].y - CGFloat(my)))
                }
                subj[i] = p
            }
        }

        // per step: parallax field relative to the subject, and roll
        var rels: [[Float]] = [], mags: [Float] = [], thetas: [Float] = []
        for (i, f) in a.flows.enumerated() {
            let p = subj[i]
            let (mx, my) = windowMedian(f, p, R)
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
        // sign each step against the strongest step's pattern, so foreground/background balance
        // can't flip the direction of travel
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
        a.subject = subj; a.parallax = par; a.roll = rol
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

// MARK: - Picking the four views

public struct ViewPick {
    public var indices: [Int]        // 4 frame indices, in sweep order
    public var achieved: Double      // parallax spread actually achieved (fraction of width)
    public var maxAvailable: Double
}

public enum Picker {
    /// `strength` is the target parallax spread across all four views, as a fraction of frame width
    /// (measured on the 85th-percentile background motion relative to the subject).
    public static func pick(_ a: SweepAnalysis, strength: Double, anchor: Int? = nil, frameSize: CGSize? = nil) -> ViewPick {
        let c = a.parallax, n = c.count
        let lo = c.min()!, hi = c.max()!
        let maxAvail = hi - lo
        let sharpMed = Double(median(a.sharpness.map { Float($0) }))
        func blurPenalty(_ i: Int) -> Double { max(0, 1 - a.sharpness[i] / max(1e-6, sharpMed)) }

        // the subject has to stay well inside the picture in every chosen view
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
                    // shortest time span wins (less subject movement), sharp endpoints preferred
                    let near = anchor.map { abs(Double(i + j) / 2 - Double($0)) * 0.15 } ?? 0
                    let score = Double(j - i) + 3 * (blurPenalty(i) + blurPenalty(j)) + near
                    if best == nil || score < best!.2 { best = (i, j, score) }
                    break
                }
            }
        }
        let (ii, jj): (Int, Int) = best.map { ($0.0, $0.1) } ?? {
            // not enough parallax anywhere: use the widest spread among frames that keep the subject in view
            let ok = (0..<n).filter(inside)
            let pool = ok.count >= 4 ? ok : Array(0..<n)
            let a0 = pool.min(by: { c[$0] < c[$1] })!, b0 = pool.max(by: { c[$0] < c[$1] })!
            return (min(a0, b0), max(a0, b0))
        }()
        var i0w = ii, j0w = jj
        while j0w - i0w < 3 { if i0w > 0 { i0w -= 1 }; if j0w - i0w < 3 && j0w < n - 1 { j0w += 1 } }
        let (i0, j0) = (i0w, j0w)
        let span = c[j0] - c[i0]
        var idx = [i0]
        for k in 1...2 {
            let target = c[i0] + span * Double(k) / 3
            let lowB = idx.last! + 1, highB = j0 - (3 - k)
            guard lowB <= highB else { idx.append(min(j0 - 1, lowB)); continue }
            // nearest to the target, nudged toward sharper frames
            var bi = lowB, bs = Double.infinity
            for m in lowB...highB {
                let s = abs(c[m] - target) / max(1e-6, abs(span) / 3) + 0.5 * blurPenalty(m)
                if s < bs { bs = s; bi = m }
            }
            idx.append(bi)
        }
        idx.append(j0)
        // guarantee distinct, increasing
        for k in 1..<4 where idx[k] <= idx[k - 1] { idx[k] = min(n - 1, idx[k - 1] + 1) }
        return ViewPick(indices: idx, achieved: abs(c[idx[3]] - c[idx[0]]), maxAvailable: maxAvail)
    }
}

// MARK: - Alignment and crop

public struct AlignedViews {
    public var images: [CIImage]     // 4 views, aligned, cropped, scaled to output size, origin 0
    public var size: CGSize
    public var pivotInOutput: CGPoint  // top-left origin
    public var crop: CGRect = .zero    // in the reference mid-res frame, CI coords
    public var outScale: CGFloat = 1

    /// A point in the output (top-left px) → the same point in the reference view's mid-res frame
    /// (top-left px). The reference view is untransformed, only cropped and scaled.
    public func midPoint(forOutput p: CGPoint, midHeight: CGFloat) -> CGPoint {
        let x = crop.minX + p.x / outScale
        let yCI = crop.minY + (size.height - p.y) / outScale
        return CGPoint(x: x, y: midHeight - yCI)
    }
}

public enum Aligner {
    public static func align(_ clip: SweepClip, _ a: SweepAnalysis, _ pick: ViewPick,
                             outWidth: CGFloat = 1080, aspect: CGFloat = 4.0 / 5.0) -> AlignedViews {
        let m = clip.midScale
        let H = clip.midSize.height, W = clip.midSize.width
        let ref = 1
        var pts = pick.indices.map { CGPoint(x: a.subject[$0].x * m, y: a.subject[$0].y * m) }
        let rolls = pick.indices.map { a.roll[$0] - a.roll[pick.indices[ref]] }
        let mids = pick.indices.map { CIImage(data: clip.frames[$0])! }

        // Refinement: flow between the reference view and each view, on a patch around the subject,
        // after the coarse alignment has been applied. Residual median motion corrects the pin.
        for k in 0..<4 where k != ref {
            if let d = residual(mids[ref], pts[ref], mids[k], pts[k], rolls[k], midH: H) {
                pts[k].x += d.x; pts[k].y += d.y
            }
        }

        // Transforms in CI coords (bottom-left origin).
        func ci(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x, y: H - p.y) }
        let pin = ci(pts[ref])
        let tfs: [CGAffineTransform] = (0..<4).map { k in
            let s = ci(pts[k])
            // Vision/top-left roll θ (dy grows with x) is a clockwise-on-screen rotation; in
            // y-up coordinates that is rotation by -θ, so undo with +θ.
            return CGAffineTransform(translationX: -s.x, y: -s.y)
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(rolls[k])))
                .concatenating(CGAffineTransform(translationX: pin.x, y: pin.y))
        }

        // Largest crop of the given aspect, centred as close to the frame centre as possible,
        // whose corners lie inside every transformed view.
        let src = CGRect(x: 0, y: 0, width: W, height: H)
        func fits(_ r: CGRect) -> Bool {
            for t in tfs {
                let inv = t.inverted()
                for c in [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                          CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)] {
                    let q = c.applying(inv)
                    if !src.insetBy(dx: -0.5, dy: -0.5).contains(q) { return false }
                }
            }
            return true
        }
        let maxW = min(W, H * aspect)
        var center = CGPoint(x: W / 2, y: H / 2)
        // bias the crop centre a little toward the subject so it isn't lost at the edge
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
        let out = mids.enumerated().map { (k, img) -> CIImage in
            img.clampedToExtent()
                .transformed(by: tfs[k])
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: outS, y: outS))
                .cropped(to: CGRect(origin: .zero, size: size))
        }
        let pivotCI = CGPoint(x: (pin.x - crop.minX) * outS, y: (pin.y - crop.minY) * outS)
        return AlignedViews(images: out, size: size, pivotInOutput: CGPoint(x: pivotCI.x, y: size.height - pivotCI.y), crop: crop, outScale: outS)
    }

    /// Residual subject motion between ref and view k after coarse alignment, in mid-res px (top-left).
    static func residual(_ refImg: CIImage, _ pr: CGPoint, _ img: CIImage, _ pk: CGPoint, _ roll: Double, midH: CGFloat) -> CGPoint? {
        let side: CGFloat = min(refImg.extent.width, refImg.extent.height) * 0.42
        let out: CGFloat = 384
        let s = out / side
        func patch(_ im: CIImage, _ p: CGPoint, _ th: Double) -> CGImage? {
            let c = CGPoint(x: p.x, y: midH - p.y)
            let t = CGAffineTransform(translationX: -c.x, y: -c.y)
                .concatenating(CGAffineTransform(rotationAngle: CGFloat(th)))
                .concatenating(CGAffineTransform(scaleX: s, y: s))
                .concatenating(CGAffineTransform(translationX: out / 2, y: out / 2))
            let r = im.clampedToExtent().transformed(by: t).cropped(to: CGRect(x: 0, y: 0, width: out, height: out))
            return wiggleContext.createCGImage(r, from: r.extent)
        }
        guard let A = patch(refImg, pr, 0), let B = patch(img, pk, roll),
              let f = try? Flow.compute(A, B) else { return nil }
        let (dx, dy) = Analyzer.windowMedian(f, CGPoint(x: out / 2, y: out / 2), out * 0.16)
        // motion in the patch → in mid px, then undo the patch rotation
        let c = cos(-roll), sn = sin(-roll)
        let ux = Double(dx) / Double(s), uy = Double(dy) / Double(s)
        // patch is y-up rotated by +roll in CI; in top-left coords that's rotation by -roll
        let rx = ux * c + uy * sn, ry = -ux * sn + uy * c
        if abs(rx) > Double(side) * 0.2 || abs(ry) > Double(side) * 0.2 { return nil }
        return CGPoint(x: rx, y: ry)
    }
}
