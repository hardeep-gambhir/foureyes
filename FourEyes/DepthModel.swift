// DepthModel: a photo plus a depth grid, ready to become a 3D surface you can tilt.
//
// It is built the way a multi-lens camera's views look: the subject is cut out at full
// resolution and stays put, and the background moves behind it. Nothing ever stretches across
// the subject's outline, because the outline is a matte, not a fold in a mesh.
//
// The subject comes from the person matte (Portrait photos, PHOTO mode) or Vision's subject
// mask. Background depth comes from the dual camera's disparity map, or for a plain photo,
// a floor that comes toward the camera at the bottom of the frame.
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
    /// The subject, cut out at full resolution (0…1, same extent as `color`). It is drawn as its
    /// own flat layer, so its outline is the photo's own pixels and never stretches. Nil when the
    /// photo has no clear subject; then the whole picture is one surface.
    public var matte: CIImage?
    /// The light the photo was taken in (camera brightness value), for the film look.
    public var light = SceneLight()
    /// Depth of everything behind the subject, with the subject's area filled in from around it
    /// and smoothed, so the background surface has no tears.
    public var backDepth: [Float] = []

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
    public var front: CGImage?       // the subject with the matte as alpha
    public var back: CGImage         // the picture with the subject painted out
    public var backdrop: CGImage
    public var full: CGImage         // the graded picture itself, for thumbnails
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
        let outRect = CGRect(x: 0, y: 0, width: outWidth.rounded(), height: (outWidth / aspect).rounded())
        /// Any image with the photo's framing (any resolution) → the 4:5 crop at `scale` × output size.
        func place(_ img: CIImage, scale: CGFloat) -> CIImage {
            let im = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            return im.transformed(by: CGAffineTransform(scaleX: ext.width / im.extent.width, y: ext.height / im.extent.height))
                .cropped(to: crop)
                .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
                .transformed(by: CGAffineTransform(scaleX: s * scale, y: s * scale))
        }
        let color = place(photo, scale: 1).cropped(to: outRect)

        let cropN = CGRect(x: crop.minX / ext.width, y: (ext.height - crop.maxY) / ext.height,
                           width: crop.width / ext.width, height: crop.height / ext.height)
        let gw = gridWidth, gh = Int((CGFloat(gw) / aspect).rounded())
        func grid(_ img: CIImage, blur: Float) -> [Float] {
            var g = place(img, scale: CGFloat(gw) / outWidth)
            if blur > 0 {
                let b = CIFilter.gaussianBlur(); b.inputImage = g.clampedToExtent(); b.radius = blur
                g = b.outputImage!
            }
            var out = [Float](repeating: 0, count: gw * gh)
            wiggleContext.render(g, toBitmap: &out, rowBytes: gw * 4, bounds: CGRect(x: 0, y: 0, width: gw, height: gh), format: .Rf, colorSpace: nil)
            return out
        }
        /// The same, for an image already in output space (the 4:5 crop at output size).
        func gridOut(_ img: CIImage) -> [Float] {
            let g = img.transformed(by: CGAffineTransform(scaleX: CGFloat(gw) / outRect.width, y: CGFloat(gh) / outRect.height))
            var out = [Float](repeating: 0, count: gw * gh)
            wiggleContext.render(g, toBitmap: &out, rowBytes: gw * 4, bounds: CGRect(x: 0, y: 0, width: gw, height: gh), format: .Rf, colorSpace: nil)
            return out
        }

        // The subject. Two sources, combined: the camera's person matte (hair-level edges, but
        // it can leave out things the person wears or holds, like headphones or a cup) and
        // Vision's subject lift mask (which keeps those). The lift mask only counts near the
        // person, so a chair or table across the room is never cut out with them. The result
        // is snapped to the photo's own edges (a guided filter at full output resolution),
        // then given a crisp edge with about a pixel of antialiasing.
        var person: CIImage? = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true, .applyOrientationProperty: true])
        if let m = person, coverage(grid(m, blur: 0)) < 0.01 { person = nil }
        var lift = subjectMask(photo).map { place($0, scale: 1).clampedToExtent().cropped(to: outRect) }
        if let l = lift, coverage(gridOut(l)) < 0.01 { lift = nil }
        var matteSrc: CIImage? = nil
        if let p = person {
            let pm = place(p, scale: 1).clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.5]).cropped(to: outRect)
            if let l = lift {
                let near = pm.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: outRect.width * 0.05])
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: outRect.width * 0.01]).cropped(to: outRect)
                let keep = l.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: near])
                matteSrc = pm.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: keep]).cropped(to: outRect)
            } else {
                matteSrc = pm
            }
        } else {
            matteSrc = lift
        }
        var matte: CIImage? = nil
        var mg: [Float]? = nil
        if let ms = matteSrc {
            let g = gridOut(ms)
            if coverage(g) > 0.01 && coverage(g) < 0.9 {
                mg = g
                matte = crisp(refine(ms.cropped(to: outRect), guide: color))
            }
        }

        var d: [Float]
        var source = DepthModel.Source.camera
        if let disp = CIImage(data: data, options: [.auxiliaryDisparity: true, .applyOrientationProperty: true]) {
            d = grid(disp, blur: 0.8)
            let fin = d.filter { $0.isFinite }
            guard !fin.isEmpty else { return nil }
            let lo = percentile(fin, 0.02), hi = percentile(fin, 0.98), span = max(1e-6, hi - lo)
            for i in d.indices { d[i] = d[i].isFinite ? min(1, max(0, (d[i] - lo) / span)) : 0 }
        } else {
            // No depth: a floor that comes toward the camera at the bottom of the frame.
            source = .estimated
            d = [Float](repeating: 0, count: gw * gh)
            for y in 0..<gh {
                let t = Float(y) / Float(gh - 1)
                for x in 0..<gw { d[y * gw + x] = 0.1 + 0.35 * pow(t, 1.6) }
            }
        }

        var subj: Float = percentile(d, 0.8)
        var subjPt = CGPoint(x: 0.5, y: 0.45)
        var hole = [Bool](repeating: false, count: gw * gh)
        if let m = mg {
            let inside = d.indices.filter { m[$0] > 0.5 }
            if !inside.isEmpty {
                subjPt = centroid(inside, gw: gw, gh: gh)
                subj = source == .camera ? percentile(inside.map { d[$0] }, 0.5) : 0.85
                if source == .estimated { for i in inside { d[i] = subj } }
            }
            let grown = filter(m, gw: gw, gh: gh, r: 2, op: max)
            for i in hole.indices { hole[i] = grown[i] > 0.1 }
        }
        // background depth: subject area filled from around it, then smoothed so it can't tear
        var back = pushPull(d, weight: hole.map { $0 ? 0 : 1 }, w: gw, h: gh, channels: 1)
        if mg != nil { for i in back.indices where hole[i] { back[i] = min(back[i], subj) } }
        back = box(box(back, gw: gw, gh: gh, r: 3), gw: gw, gh: gh, r: 3)

        var model = DepthModel(color: color, depth: d, gw: gw, gh: gh, source: source, subjectDepth: subj, subjectPoint: subjPt, photoCrop: cropN)
        model.matte = matte
        model.light = SceneLight(properties: photo0.properties)
        model.backDepth = back
        return model
    }

    static func coverage(_ g: [Float]) -> Float {
        Float(g.filter { $0 > 0.5 }.count) / Float(max(1, g.count))
    }

    /// Snaps a soft, low-resolution matte to the edges in the picture: a guided filter with
    /// the picture as the guide, so the outline follows the real edge of hair, an ear or a
    /// headphone band instead of the blur of an upscaled mask.
    static func refine(_ m: CIImage, guide: CIImage) -> CIImage {
        let ext = m.extent
        let r = max(4, ext.width * 0.005)
        let g = guide.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.5])
        guard let f = CIFilter(name: "CIGuidedFilter") else { return m }
        // (the filter wants finite inputs; given infinite ones it returns nothing)
        f.setValue(m.cropped(to: ext), forKey: kCIInputImageKey)
        f.setValue(g.cropped(to: ext), forKey: "inputGuideImage")
        f.setValue(r, forKey: kCIInputRadiusKey)
        f.setValue(0.0004, forKey: "inputEpsilon")
        return (f.outputImage ?? m).cropped(to: ext)
    }

    /// Soft matte → crisp edge: a steep curve around 0.5 keeps about a pixel of antialiasing.
    static func crisp(_ m: CIImage) -> CIImage {
        let k: CGFloat = 4   // slope; 0.375…0.625 → 0…1
        return m.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: 0.5 - k * 0.5, y: 0.5 - k * 0.5, z: 0.5 - k * 0.5, w: 0)])
            .applyingFilter("CIColorClamp")
    }

    /// Fill where weight is 0 from the surroundings: average down a pyramid, then blend back up,
    /// so a gap takes the colour of what borders it, smoothly, at any size.
    static func pushPull(_ v: [Float], weight: [Float], w: Int, h: Int, channels c: Int) -> [Float] {
        var levels: [(v: [Float], wt: [Float], w: Int, h: Int)] = []
        var cv = [Float](repeating: 0, count: v.count)
        for i in 0..<(w * h) { for k in 0..<c { cv[i * c + k] = v[i * c + k] * weight[i] } }
        levels.append((cv, weight, w, h))
        while levels.last!.w > 1 || levels.last!.h > 1 {
            let L = levels.last!
            let nw = (L.w + 1) / 2, nh = (L.h + 1) / 2
            var nv = [Float](repeating: 0, count: nw * nh * c), nwt = [Float](repeating: 0, count: nw * nh)
            for y in 0..<nh { for x in 0..<nw {
                var n: Float = 0
                for yy in (2 * y)..<min(L.h, 2 * y + 2) { for xx in (2 * x)..<min(L.w, 2 * x + 2) {
                    let j = yy * L.w + xx
                    nwt[y * nw + x] += L.wt[j]
                    for k in 0..<c { nv[(y * nw + x) * c + k] += L.v[j * c + k] }
                    n += 1
                } }
                nwt[y * nw + x] /= n
                for k in 0..<c { nv[(y * nw + x) * c + k] /= n }
            } }
            levels.append((nv, nwt, nw, nh))
        }
        // coarsest: plain average
        var est = [Float](repeating: 0, count: c)
        let top = levels.last!
        for k in 0..<c { est[k] = top.wt[0] > 0 ? top.v[k] / top.wt[0] : 0 }
        var up = est, uw = 1, uh = 1
        for li in Swift.stride(from: levels.count - 2, through: 0, by: -1) {
            let L = levels[li]
            var out = [Float](repeating: 0, count: L.w * L.h * c)
            for y in 0..<L.h {
                let fy = max(0, min(Float(uh - 1), (Float(y) + 0.5) / 2 - 0.5))
                let y0 = Int(fy), y1 = min(uh - 1, y0 + 1), ty = fy - Float(y0)
                for x in 0..<L.w {
                    let fx = max(0, min(Float(uw - 1), (Float(x) + 0.5) / 2 - 0.5))
                    let x0 = Int(fx), x1 = min(uw - 1, x0 + 1), tx = fx - Float(x0)
                    let i = y * L.w + x
                    let a = min(1, L.wt[i])
                    for k in 0..<c {
                        let u = (up[(y0 * uw + x0) * c + k] * (1 - tx) + up[(y0 * uw + x1) * c + k] * tx) * (1 - ty)
                              + (up[(y1 * uw + x0) * c + k] * (1 - tx) + up[(y1 * uw + x1) * c + k] * tx) * ty
                        let own = L.wt[i] > 1e-6 ? L.v[i * c + k] / L.wt[i] : u
                        out[i * c + k] = own * a + u * (1 - a)
                    }
                }
            }
            up = out; uw = L.w; uh = L.h
        }
        return up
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

    /// The textures a depth picture needs, from its graded colour: the subject cut out with
    /// its matte, the background with the subject painted out, and a blurred backdrop for the
    /// frame edges.
    public static func textures(_ m: DepthModel, graded g: CIImage) -> DepthTextures {
        let ext = g.extent
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        var front: CGImage? = nil
        var back = g
        if let matte = m.matte {
            let clear = CIImage(color: .clear).cropped(to: ext)
            let f = g.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: matte])
            front = wiggleContext.createCGImage(f, from: ext, format: .RGBA8, colorSpace: cs)
            back = fillBehind(g, matte: matte)
        }
        let small = g.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        let b = CIFilter.gaussianBlur(); b.inputImage = small.clampedToExtent(); b.radius = 10
        return DepthTextures(front: front,
                             back: wiggleContext.createCGImage(back, from: ext, format: .RGBA8, colorSpace: cs)!,
                             backdrop: wiggleContext.createCGImage(b.outputImage!.cropped(to: small.extent), from: small.extent, format: .RGBA8, colorSpace: cs)!,
                             full: wiggleContext.createCGImage(g, from: ext, format: .RGBA8, colorSpace: cs)!)
    }

    /// The background with the subject painted out. Only a thin strip of it is ever seen: what
    /// the subject uncovers as it shifts. That strip has to read as more of the same world, so
    /// near the subject's outline the background is continued with its own texture: a thin
    /// slice from just beyond the nearest edge, reflected back and forth along each row, so a
    /// wall stays that wall and leaves stay leaves without a blur. Deeper inside,
    /// where nothing is ever seen, a smooth fill takes over. The subject's area is grown a few
    /// pixels first, so no fringe of hair or skin is left behind in the background.
    static func fillBehind(_ g: CIImage, matte: CIImage) -> CIImage {
        let ext = g.extent
        let W = Int(ext.width), H = Int(ext.height)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!

        // the hole: the subject plus a margin for its fringe
        let grownImg = matte.clampedToExtent()
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: max(6, CGFloat(W) * 0.009)])
            .cropped(to: ext)
        var hole = [UInt8](repeating: 0, count: W * H)
        wiggleContext.render(grownImg, toBitmap: &hole, rowBytes: W, bounds: ext, format: .L8, colorSpace: nil)

        // smooth fill for the deep inside, at half size
        let hs: CGFloat = 0.5
        let w = Int((CGFloat(W) * hs).rounded()), h = Int((CGFloat(H) * hs).rounded())
        let sm = CGAffineTransform(scaleX: CGFloat(w) / CGFloat(W), y: CGFloat(h) / CGFloat(H))
        var mk = [UInt8](repeating: 0, count: w * h)
        wiggleContext.render(grownImg.transformed(by: sm), toBitmap: &mk, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .L8, colorSpace: nil)
        var px = [Float](repeating: 0, count: w * h * 4)
        wiggleContext.render(g.transformed(by: sm), toBitmap: &px, rowBytes: w * 16, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBAf, colorSpace: cs)
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) { for k in 0..<3 { rgb[i * 3 + k] = px[i * 4 + k] } }
        let filled = pushPull(rgb, weight: mk.map { $0 > 5 ? Float(0) : Float(1) }, w: w, h: h, channels: 3)
        var smoothPx = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(w * h) { for k in 0..<3 { smoothPx[i * 4 + k] = filled[i * 3 + k] } }
        let smoothImg = CIImage(bitmapData: Data(bytes: smoothPx, count: smoothPx.count * 4), bytesPerRow: w * 16,
                                size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: cs)
            .transformed(by: sm.inverted()).clampedToExtent().cropped(to: ext)
        var smooth = [UInt8](repeating: 0, count: W * H * 4)
        wiggleContext.render(smoothImg, toBitmap: &smooth, rowBytes: W * 4, bounds: ext, format: .RGBA8, colorSpace: cs)

        // the picture itself, full size
        var pic = [UInt8](repeating: 0, count: W * H * 4)
        wiggleContext.render(g, toBitmap: &pic, rowBytes: W * 4, bounds: ext, format: .RGBA8, colorSpace: cs)
        var out = pic

        // near the outline: mirror the background outward along each row
        let band = max(12, Int(Double(W) * 0.045))        // wider than any strip a tilt uncovers
        // sample from a little past the edge, so a dark rim or shadow hugging the subject
        // isn't reflected into a second outline
        let gap = max(3, Int(Double(W) * 0.004))
        // only a thin slice of background next to the edge is used, reflected back and forth,
        // so the fill carries that spot's texture and colour without pulling in a frame, a pole
        // or another edge from further away (which a plain mirror bends into a copy of the
        // subject's outline)
        let slice = max(6, Int(Double(W) * 0.008))
        let fade = max(6, band / 3)
        for y in 0..<H {
            let row = y * W
            var x = 0
            while x < W {
                guard hole[row + x] > 127 else { x += 1; continue }
                var e = x
                while e < W && hole[row + e] > 127 { e += 1 }
                // hole run [x, e); valid neighbours at x-1 and e
                let hasL = x > 0, hasR = e < W
                // where along the row to take each side's slice: as close to the edge as
                // possible, but past any hard edge (a frame, a pole) so it isn't repeated
                func flattest(_ left: Bool) -> Int {
                    var best = gap, bestScore = Double.infinity
                    var o = gap
                    while o <= gap + 3 * slice {
                        var lo = 255, hi = 0, ok = true
                        for q in 0..<slice {
                            let sx = left ? x - 1 - o - q : e + o + q
                            if sx < 0 || sx >= W || hole[row + sx] > 127 { ok = false; break }
                            let i = (row + sx) * 4
                            let l = (Int(pic[i]) * 54 + Int(pic[i + 1]) * 183 + Int(pic[i + 2]) * 19) >> 8
                            lo = min(lo, l); hi = max(hi, l)
                        }
                        if ok {
                            let score = Double(hi - lo) + Double(o - gap) * 0.6
                            if score < bestScore { bestScore = score; best = o }
                        }
                        o += 2
                    }
                    return best
                }
                let offL = hasL ? flattest(true) : gap, offR = hasR ? flattest(false) : gap
                for p in x..<e {
                    let dl = hasL ? p - x + 1 : Int.max, dr = hasR ? e - p : Int.max
                    let d = min(dl, dr)
                    let o = (row + p) * 4
                    guard d < band + fade else {
                        for k in 0..<3 { out[o + k] = smooth[o + k] }
                        continue
                    }
                    // reflect across the nearer edge; fall back to the other edge, then smooth
                    var src = -1
                    for side in (dl <= dr ? [0, 1] : [1, 0]) {
                        let dd = side == 0 ? p - x : e - 1 - p
                        var q = dd % (2 * slice); if q >= slice { q = 2 * slice - 1 - q }
                        let sx = side == 0 ? (x - 1 - offL) - q : e + offR + q
                        if sx >= 0 && sx < W && hole[row + sx] <= 127 { src = sx; break }
                    }
                    let t = d <= band ? 1.0 : 1 - Double(d - band) / Double(fade)
                    for k in 0..<3 {
                        let m = src >= 0 ? Double(pic[(row + src) * 4 + k]) : Double(smooth[o + k])
                        out[o + k] = UInt8(max(0, min(255, (m * t + Double(smooth[o + k]) * (1 - t)).rounded())))
                    }
                }
                x = e
            }
        }
        // blend the first few pixels of the hole with the picture beside it, so the jump
        // from skipping the rim doesn't show as a line
        for y in 0..<H {
            let row = y * W
            for xx in 1..<(W - 1) where hole[row + xx] > 127 {
                var dist = 0
                for k in 1...gap { if (xx - k >= 0 && hole[row + xx - k] <= 127) || (xx + k < W && hole[row + xx + k] <= 127) { dist = k; break } }
                guard dist > 0 else { continue }
                let o = (row + xx) * 4
                let nb = (xx - dist >= 0 && hole[row + xx - dist] <= 127) ? (row + xx - dist) * 4 : (row + xx + dist) * 4
                let t = Double(dist) / Double(gap + 1)
                for k in 0..<3 { out[o + k] = UInt8((Double(out[o + k]) * t + Double(pic[nb + k]) * (1 - t)).rounded()) }
            }
        }
        // a light vertical smoothing inside the hole only, so row-by-row mirroring doesn't
        // leave streaks where neighbouring rows reflect from different edges
        var final = out
        for y in 1..<(H - 1) {
            for xx in 0..<W where hole[y * W + xx] > 127 {
                let o = (y * W + xx) * 4
                for k in 0..<3 {
                    let v = (Int(out[o - W * 4 + k]) + 2 * Int(out[o + k]) + Int(out[o + W * 4 + k])) / 4
                    final[o + k] = UInt8(v)
                }
            }
        }
        return CIImage(bitmapData: Data(final), bytesPerRow: W * 4, size: CGSize(width: W, height: H), format: .RGBA8, colorSpace: cs)
            .cropped(to: ext)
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
