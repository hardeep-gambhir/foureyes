// DepthModel: a photo plus a depth grid, ready to become a 3D surface you can tilt.
//
// Depth comes from, in order of preference:
//  1. the dual camera's disparity map (PHOTO mode, or any Portrait photo from the library),
//     with its edges snapped to the person matte when the photo has one;
//  2. for a plain photo, Vision's subject mask: the subject stands forward of a background
//     that recedes toward the top of the frame. Coarser, but any picture gets some 3D.
//
// Depth values are 0 (far) … 1 (near). Coordinates are top-left normalized unless noted.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

public struct DepthModel {
    public enum Source: String { case camera, estimated }
    public var color: CIImage        // 4:5 crop at output size, origin 0, ungraded
    public var depth: [Float]        // gw × gh, row 0 = top
    public var gw: Int, gh: Int
    public var source: Source
    public var subjectDepth: Float   // depth of the main subject (matte / mask / face), for the default pivot
    public var subjectPoint: CGPoint // where that subject is, normalized
    public var photoCrop: CGRect     // the 4:5 crop inside the original photo, normalized top-left
    /// Two layers, so tilting reveals background instead of smearing the subject's edge:
    public var backDepth: [Float] = []   // depth with near things flattened into what's behind them
    public var frontAlpha: [Float] = []  // 0 where the front surface would stretch across an edge
    public var backFill: [Float] = []    // 1 where the back layer's colour must be filled in
    public var backSource: [Float] = []  // 1 on pixels that are background, the only ones to fill from

    /// A point in the original photo (normalized top-left) → the same point in this picture.
    public func pointFromPhoto(_ q: CGPoint) -> CGPoint {
        CGPoint(x: min(1, max(0, (q.x - photoCrop.minX) / photoCrop.width)),
                y: min(1, max(0, (q.y - photoCrop.minY) / photoCrop.height)))
    }

    /// Depth at a normalized point: a high percentile in a small window, so a tap on a face
    /// pins the face rather than the background showing between strands of hair.
    public func depthAt(_ p: CGPoint) -> Float {
        let x0 = Int(p.x * CGFloat(gw - 1)), y0 = Int(p.y * CGFloat(gh - 1))
        let r = max(2, gw / 40)
        var v: [Float] = []
        for y in max(0, y0 - r)...min(gh - 1, y0 + r) { for x in max(0, x0 - r)...min(gw - 1, x0 + r) { v.append(depth[y * gw + x]) } }
        return percentile(v, 0.65)
    }
}

public struct DepthTextures {
    public var front: CGImage, back: CGImage, backdrop: CGImage
    public var full: CGImage    // the graded picture itself, for thumbnails
}

public enum DepthBuilder {
    public static let gridWidth = 240

    public static func build(data: Data, outWidth: CGFloat = 1440, aspect: CGFloat = 4.0 / 5.0) -> DepthModel? {
        guard let photo0 = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let photo = photo0.transformed(by: CGAffineTransform(translationX: -photo0.extent.minX, y: -photo0.extent.minY))
        let ext = photo.extent
        let iw = min(ext.width, ext.height * aspect), ih = iw / aspect
        let crop = CGRect(x: ext.midX - iw / 2, y: ext.midY - ih / 2, width: iw, height: ih)
        let s = outWidth / iw
        let color = photo.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
            .cropped(to: CGRect(x: 0, y: 0, width: outWidth.rounded(), height: (outWidth / aspect).rounded()))

        let cropN = CGRect(x: crop.minX / ext.width, y: (ext.height - crop.maxY) / ext.height,
                           width: crop.width / ext.width, height: crop.height / ext.height)
        let gw = gridWidth, gh = Int((CGFloat(gw) / aspect).rounded())
        /// Any auxiliary image (any resolution, same framing as the photo) → the grid, row 0 = top.
        func grid(_ img: CIImage, blur: Float) -> [Float] {
            let im = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            let sx = ext.width / im.extent.width, sy = ext.height / im.extent.height
            let gs = CGFloat(gw) / iw
            var g = im.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: gs, y: gs))
            if blur > 0 {
                let b = CIFilter.gaussianBlur(); b.inputImage = g.clampedToExtent(); b.radius = blur
                g = b.outputImage!
            }
            var out = [Float](repeating: 0, count: gw * gh)
            wiggleContext.render(g, toBitmap: &out, rowBytes: gw * 4, bounds: CGRect(x: 0, y: 0, width: gw, height: gh), format: .Rf, colorSpace: nil)
            return out
        }

        if let disp = CIImage(data: data, options: [.auxiliaryDisparity: true, .applyOrientationProperty: true]) {
            var d = grid(disp, blur: 0.8)
            let fin = d.filter { $0.isFinite }
            guard !fin.isEmpty else { return nil }
            let lo = percentile(fin, 0.02), hi = percentile(fin, 0.98), span = max(1e-6, hi - lo)
            for i in d.indices { d[i] = d[i].isFinite ? min(1, max(0, (d[i] - lo) / span)) : 0 }
            var subj: Float = percentile(d, 0.8)
            var subjPt = CGPoint(x: 0.5, y: 0.45)
            // the person matte has hair-level edges; the disparity map doesn't
            if let matte = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true, .applyOrientationProperty: true]) {
                let m = grid(matte, blur: 0.5)
                let inside = d.indices.filter { m[$0] > 0.5 }
                if inside.count > d.count / 100 {
                    subj = percentile(inside.map { d[$0] }, 0.6)
                    subjPt = centroid(inside, gw: gw, gh: gh)
                    for i in d.indices { let w = min(1, max(0, m[i])); d[i] = d[i] * (1 - w) + max(d[i], subj) * w }
                }
            }
            d = refineEdges(d, gw: gw, gh: gh)
            var model = DepthModel(color: color, depth: d, gw: gw, gh: gh, source: .camera, subjectDepth: subj, subjectPoint: subjPt, photoCrop: cropN)
            layers(&model)
            return model
        }

        // No depth: subject mask over a receding background.
        var d = [Float](repeating: 0, count: gw * gh)
        for y in 0..<gh {
            let t = Float(y) / Float(gh - 1)
            for x in 0..<gw { d[y * gw + x] = 0.1 + 0.35 * pow(t, 1.6) }
        }
        var subj: Float = 0.5, subjPt = CGPoint(x: 0.5, y: 0.5)
        if let mask = subjectMask(photo) {
            let m = grid(mask, blur: 1.2)
            let inside = d.indices.filter { m[$0] > 0.5 }
            if !inside.isEmpty { subjPt = centroid(inside, gw: gw, gh: gh) }
            for i in d.indices { let w = min(1, max(0, m[i])); d[i] = d[i] * (1 - w) + 0.85 * w }
            subj = 0.85
        }
        d = refineEdges(d, gw: gw, gh: gh)
        var model = DepthModel(color: color, depth: d, gw: gw, gh: gh, source: .estimated, subjectDepth: subj, subjectPoint: subjPt, photoCrop: cropN)
        layers(&model)
        return model
    }

    /// Split into a front surface and a back surface. The back surface is the depth with near
    /// things flattened into whatever surrounds them (a min filter wider than a head), and its
    /// colour is filled in where those near things were. The front surface fades out wherever it
    /// sits just behind a big step up in depth, which is exactly where it would stretch.
    static func layers(_ m: inout DepthModel) {
        let gw = m.gw, gh = m.gh, d = m.depth
        let r = max(8, gw / 18)
        let lo = filter(d, gw: gw, gh: gh, r: r, op: min)
        var back = d.indices.map { d[$0] - lo[$0] < 0.05 ? d[$0] : lo[$0] }
        back = box(box(back, gw: gw, gh: gh, r: 3), gw: gw, gh: gh, r: 3)
        for i in back.indices { back[i] = min(back[i], d[i]) }
        let hi = filter(d, gw: gw, gh: gh, r: 3, op: max)
        func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }
        m.backDepth = back
        m.frontAlpha = d.indices.map { 1 - smooth(0.04, 0.12, hi[$0] - d[$0]) }
        m.backFill = d.indices.map { smooth(0.03, 0.10, d[$0] - back[$0]) }
        m.backSource = d.indices.map { 1 - smooth(0.02, 0.06, d[$0] - lo[$0]) }
    }

    static func filter(_ v: [Float], gw: Int, gh: Int, r: Int, op: (Float, Float) -> Float) -> [Float] {
        var a = v, b = v
        for y in 0..<gh { for x in 0..<gw {
            var m = v[y * gw + x]
            for xx in max(0, x - r)...min(gw - 1, x + r) { m = op(m, v[y * gw + xx]) }
            a[y * gw + x] = m
        } }
        for y in 0..<gh { for x in 0..<gw {
            var m = a[y * gw + x]
            for yy in max(0, y - r)...min(gh - 1, y + r) { m = op(m, a[yy * gw + x]) }
            b[y * gw + x] = m
        } }
        return b
    }

    static func box(_ v: [Float], gw: Int, gh: Int, r: Int) -> [Float] {
        var a = v, b = v
        for y in 0..<gh { for x in 0..<gw {
            var s: Float = 0; var n: Float = 0
            for xx in max(0, x - r)...min(gw - 1, x + r) { s += v[y * gw + xx]; n += 1 }
            a[y * gw + x] = s / n
        } }
        for y in 0..<gh { for x in 0..<gw {
            var s: Float = 0; var n: Float = 0
            for yy in max(0, y - r)...min(gh - 1, y + r) { s += a[yy * gw + x]; n += 1 }
            b[y * gw + x] = s / n
        } }
        return b
    }

    /// The three textures a depth picture needs, from its graded colour:
    /// front (colour with the fade-out as alpha), back (colour with near things painted out
    /// from their surroundings), and a small blurred backdrop for the frame edges.
    public static func textures(_ m: DepthModel, graded g: CIImage) -> DepthTextures {
        let ext = g.extent
        func gridImage(_ v: [Float]) -> CIImage {
            let bytes = Data(v.map { UInt8(max(0, min(255, $0 * 255))) })
            let img = CIImage(bitmapData: bytes, bytesPerRow: m.gw, size: CGSize(width: m.gw, height: m.gh), format: .L8, colorSpace: nil)
            return img.transformed(by: CGAffineTransform(scaleX: ext.width / CGFloat(m.gw), y: ext.height / CGFloat(m.gh)))
                .clampedToExtent().cropped(to: ext)
        }
        let clear = CIImage(color: .clear).cropped(to: ext)
        let front = g.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: gridImage(m.frontAlpha)])
        let back = fillBack(m, graded: g)
        let small = g.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let b = CIFilter.gaussianBlur(); b.inputImage = small.clampedToExtent(); b.radius = 10
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        return DepthTextures(front: wiggleContext.createCGImage(front, from: ext, format: .RGBA8, colorSpace: cs)!,
                             back: wiggleContext.createCGImage(back, from: ext, format: .RGBA8, colorSpace: cs)!,
                             backdrop: wiggleContext.createCGImage(b.outputImage!.cropped(to: small.extent), from: small.extent, format: .RGBA8, colorSpace: cs)!,
                             full: wiggleContext.createCGImage(g, from: ext, format: .RGBA8, colorSpace: cs)!)
    }

    /// The back layer's colour: near things painted out. Revealed background is mostly revealed
    /// sideways, so each row is filled by extending the nearest background pixel on the far side
    /// of the edge into the gap, then the fill is softened so it doesn't look streaky.
    static func fillBack(_ m: DepthModel, graded g: CIImage) -> CIImage {
        let ext = g.extent
        let W = Int(ext.width), H = Int(ext.height)
        var px = [UInt8](repeating: 0, count: W * H * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        wiggleContext.render(g, toBitmap: &px, rowBytes: W * 4, bounds: ext, format: .RGBA8, colorSpace: cs)
        var out = px
        var fillMask = [UInt8](repeating: 0, count: W * H)
        let gw = m.gw, gh = m.gh
        var left = [Int](repeating: -1, count: W), right = [Int](repeating: -1, count: W)
        var fill = [Float](repeating: 0, count: W), src = [Bool](repeating: false, count: W), dep = [Float](repeating: 0, count: W)
        for y in 0..<H {
            let gy = min(gh - 1, y * gh / H)
            for x in 0..<W {
                let gx = min(gw - 1, x * gw / W)
                let k = gy * gw + gx
                fill[x] = m.backFill[k]; src[x] = m.backSource[k] > 0.5 && m.backFill[k] < 0.2; dep[x] = m.depth[k]
            }
            var last = -1
            for x in 0..<W { if src[x] { last = x }; left[x] = last }
            last = -1
            for x in Swift.stride(from: W - 1, through: 0, by: -1) { if src[x] { last = x }; right[x] = last }
            for x in 0..<W where fill[x] > 0.02 {
                let l = left[x], r = right[x]
                var s = -1
                if l >= 0 && r >= 0 { s = dep[l] <= dep[r] ? l : r } else { s = max(l, r) }
                guard s >= 0 else { continue }
                let w = fill[x]
                let di = (y * W + x) * 4, si = (y * W + s) * 4
                for c in 0..<3 { out[di + c] = UInt8(Float(px[di + c]) * (1 - w) + Float(px[si + c]) * w) }
                fillMask[y * W + x] = UInt8(w * 255)
            }
        }
        let filled = CIImage(bitmapData: Data(out), bytesPerRow: W * 4, size: ext.size, format: .RGBA8, colorSpace: cs)
        let mask = CIImage(bitmapData: Data(fillMask), bytesPerRow: W, size: ext.size, format: .L8, colorSpace: nil)
        // soften only the filled part: mostly vertically, where row-by-row filling leaves streaks
        let soft = filled.clampedToExtent()
            .applyingFilter("CIMotionBlur", parameters: [kCIInputRadiusKey: ext.height * 0.012, kCIInputAngleKey: Double.pi / 2])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: ext.width * 0.003])
            .cropped(to: ext)
        return soft.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: filled, kCIInputMaskImageKey: mask])
    }

    /// Grow near regions by one cell (so the stretch at an edge falls on background pixels, not
    /// on the subject's outline), then soften so edges don't stair-step.
    static func refineEdges(_ d: [Float], gw: Int, gh: Int) -> [Float] {
        var g = d
        for y in 0..<gh { for x in 0..<gw {
            var m = d[y * gw + x]
            for yy in max(0, y - 1)...min(gh - 1, y + 1) { for xx in max(0, x - 1)...min(gw - 1, x + 1) { m = max(m, d[yy * gw + xx]) } }
            g[y * gw + x] = m
        } }
        var o = g
        for y in 0..<gh { for x in 0..<gw {
            var s: Float = 0, n: Float = 0
            for yy in max(0, y - 1)...min(gh - 1, y + 1) { for xx in max(0, x - 1)...min(gw - 1, x + 1) { s += g[yy * gw + xx]; n += 1 } }
            o[y * gw + x] = s / n
        } }
        return o
    }

    static func centroid(_ idx: [Int], gw: Int, gh: Int) -> CGPoint {
        var sx = 0.0, sy = 0.0
        for i in idx { sx += Double(i % gw); sy += Double(i / gw) }
        return CGPoint(x: sx / Double(idx.count) / Double(gw - 1), y: sy / Double(idx.count) / Double(gh - 1))
    }

    /// Vision's subject lift mask, as a CIImage the size of the photo.
    static func subjectMask(_ photo: CIImage) -> CIImage? {
        guard #available(iOS 17.0, macOS 14.0, *) else { return nil }
        let req = VNGenerateForegroundInstanceMaskRequest()
        let h = VNImageRequestHandler(ciImage: photo, options: [:])
        guard (try? h.perform([req])) != nil, let r = req.results?.first,
              let pb = try? r.generateScaledMaskForImage(forInstances: r.allInstances, from: h) else { return nil }
        return CIImage(cvPixelBuffer: pb)
    }
}
