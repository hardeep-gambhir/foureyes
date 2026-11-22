// DepthWiggle: one-shot mode. From a single photo plus its disparity map (dual-camera
// depth, or a Portrait photo from the library), synthesize four views as if taken from four
// lenses side by side. Each pixel shifts in proportion to how far its depth is from the
// subject's, so the subject stays still, the background swings one way and the foreground
// the other. Occluded gaps are filled from the background side.
//
// Real parallax from a sweep is always better. This is for subjects that won't hold still.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

public struct DepthShot {
    public var photo: CIImage        // upright, origin 0
    public var disparity: CIImage    // upright, any resolution, origin 0
}

public enum DepthWiggle {
    public static func load(data: Data) -> DepthShot? {
        guard let photo = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let disp = CIImage(data: data, options: [.auxiliaryDisparity: true, .applyOrientationProperty: true])
        else { return nil }
        return DepthShot(photo: photo.transformed(by: CGAffineTransform(translationX: -photo.extent.minX, y: -photo.extent.minY)),
                         disparity: disp.transformed(by: CGAffineTransform(translationX: -disp.extent.minX, y: -disp.extent.minY)))
    }

    public struct Prepared {
        var w: Int, h: Int
        var rgba: [UInt8]
        var d: [Float]           // normalized disparity 0 (far) … 1 (near), same size as rgba
        var inner: Int           // final frame width; (w - inner) / 2 spare on each side
        var photoCrop: CGRect = .zero, photoHeight: CGFloat = 0, scale: CGFloat = 1
    }

    /// Crop to 4:5 at output width, with a margin on the sides for the shifts.
    public static func prepare(_ shot: DepthShot, outWidth: Int = 1080, aspect: CGFloat = 4.0 / 5.0, margin: CGFloat = 0.06) -> Prepared {
        let ext = shot.photo.extent
        // inner (final) 4:5 frame plus spare picture on both sides for the views to shift into
        let iw = min(ext.width / (1 + 2 * margin), ext.height * aspect)
        let cw = iw * (1 + 2 * margin), ch = iw / aspect
        let crop = CGRect(x: ext.midX - cw / 2, y: ext.midY - ch / 2, width: cw, height: ch)
        let outW = outWidth + 2 * Int((CGFloat(outWidth) * margin).rounded())
        let s = CGFloat(outW) / crop.width
        let outH = Int((CGFloat(outWidth) / aspect).rounded())

        let photo = shot.photo.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        // disparity up to the same grid; slight blur so edges don't stair-step
        let dsx = ext.width / shot.disparity.extent.width, dsy = ext.height / shot.disparity.extent.height
        let disp = shot.disparity
            .transformed(by: CGAffineTransform(scaleX: dsx, y: dsy))
            .cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        let blur = CIFilter.gaussianBlur(); blur.inputImage = disp.clampedToExtent(); blur.radius = 2.0
        let dImg = blur.outputImage!

        let rect = CGRect(x: 0, y: 0, width: outW, height: outH)
        var rgba = [UInt8](repeating: 0, count: outW * outH * 4)
        wiggleContext.render(photo, toBitmap: &rgba, rowBytes: outW * 4, bounds: rect, format: .RGBA8,
                             colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var d = [Float](repeating: 0, count: outW * outH)
        wiggleContext.render(dImg, toBitmap: &d, rowBytes: outW * 4, bounds: rect, format: .Rf, colorSpace: nil)
        // CI renders bottom-up relative to our row order? render(toBitmap:) writes top row first. Normalize.
        let sorted = d.filter { $0.isFinite }.sorted()
        let lo = sorted[Int(Float(sorted.count - 1) * 0.02)], hi = sorted[Int(Float(sorted.count - 1) * 0.98)]
        let span = max(1e-6, hi - lo)
        for i in 0..<d.count { d[i] = d[i].isFinite ? min(1, max(0, (d[i] - lo) / span)) : 0 }
        return Prepared(w: outW, h: outH, rgba: rgba, d: d, inner: outWidth, photoCrop: crop, photoHeight: ext.height, scale: s)
    }

    /// Photo-normalized (top-left) → final-frame normalized (top-left).
    public static func outputPoint(_ p: Prepared, fromPhotoNormalized q: CGPoint) -> CGPoint {
        let W = p.photoCrop.maxX + p.photoCrop.minX   // crop is centred, so this is the photo width
        let x = q.x * W, yCI = p.photoHeight - q.y * p.photoHeight
        let px = (x - p.photoCrop.minX) * p.scale
        let py = CGFloat(p.h) - (yCI - p.photoCrop.minY) * p.scale
        let mx = CGFloat(p.w - p.inner) / 2
        return CGPoint(x: min(1, max(0, (px - mx) / CGFloat(p.inner))), y: min(1, max(0, py / CGFloat(p.h))))
    }

    /// Disparity at a point (normalized top-left coords of the final 4:5 frame).
    public static func subjectDisparity(_ p: Prepared, at q: CGPoint, margin: CGFloat = 0.06) -> Float {
        let mx = (p.w - p.inner) / 2
        let x0 = mx + Int(q.x * CGFloat(p.w - 2 * mx)), y0 = Int(q.y * CGFloat(p.h))
        var v: [Float] = []
        let r = p.w / 40
        for y in max(0, y0 - r)..<min(p.h, y0 + r) { for x in max(0, x0 - r)..<min(p.w, x0 + r) { v.append(p.d[y * p.w + x]) } }
        return v.isEmpty ? 0.5 : percentile(v, 0.6)
    }

    /// Four views. `strength` = total background swing as a fraction of width (like the sweep).
    public static func views(_ p: Prepared, subject: CGPoint, strength: Double, margin: CGFloat = 0.06) -> [CIImage] {
        let d0 = subjectDisparity(p, at: subject, margin: margin)
        let W = p.w, H = p.h
        let mx = (W - p.inner) / 2
        let outW = W - 2 * mx
        // per unit of |d - d0|, how many pixels the extreme view shifts
        let full = Float(strength) * Float(outW)
        let offsets: [Float] = [-0.5, -1.0 / 6.0, 1.0 / 6.0, 0.5]
        return offsets.map { o -> CIImage in
            var out = [UInt8](repeating: 0, count: W * H * 4)
            var z = [Float](repeating: -1, count: W * H)
            for y in 0..<H {
                let row = y * W
                for x in 0..<W {
                    let dv = p.d[row + x]
                    let s = o * full * (dv - d0)
                    let tx = Float(x) + s
                    let xi = Int(tx.rounded(.down))
                    for xx in [xi, xi + 1] where xx >= 0 && xx < W {
                        let k = row + xx
                        if dv > z[k] {
                            z[k] = dv
                            let si = (row + x) * 4, di = k * 4
                            out[di] = p.rgba[si]; out[di + 1] = p.rgba[si + 1]; out[di + 2] = p.rgba[si + 2]; out[di + 3] = 255
                        }
                    }
                }
                // fill holes with whichever neighbour is farther away (the revealed background)
                var x = 0
                while x < W {
                    if z[row + x] >= 0 { x += 1; continue }
                    var e = x
                    while e < W && z[row + e] < 0 { e += 1 }
                    let left = x > 0 ? x - 1 : -1, right = e < W ? e : -1
                    let src: Int
                    if left < 0 { src = right } else if right < 0 { src = left } else { src = z[row + left] <= z[row + right] ? left : right }
                    if src >= 0 {
                        for k in x..<e {
                            let di = (row + k) * 4, si = (row + src) * 4
                            out[di] = out[si]; out[di + 1] = out[si + 1]; out[di + 2] = out[si + 2]; out[di + 3] = 255
                        }
                    }
                    x = e
                }
            }
            let data = Data(out)
            let img = CIImage(bitmapData: data, bytesPerRow: W * 4, size: CGSize(width: W, height: H), format: .RGBA8,
                              colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            return img.cropped(to: CGRect(x: mx, y: 0, width: outW, height: H))
                .transformed(by: CGAffineTransform(translationX: -CGFloat(mx), y: 0))
        }
    }
}
