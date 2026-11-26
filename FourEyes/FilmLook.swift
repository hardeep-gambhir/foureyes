// FilmLook: every picture gets the look of a scanned colour negative from a multi-lens film
// camera (the RETO / Nishika pictures on hudzah.com, measured frame by frame):
//  - blacks are lifted and milky, never pure black, and lean blue;
//  - midtones lean a little green, highlights a little warm, and the brightest point sits
//    around 0.85, so nothing is blown to white;
//  - colour is quiet (about two thirds of a phone's saturation), skin stays warm;
//  - the lens is a little soft, the brightest highlights carry a faint red halation, the
//    corners fall off, and there is fine grain.
// Exposure is pulled toward the scans' middle first, in linear light.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

public enum FilmLook {
    static let cubeSize = 33

    /// Grades a set of views of one picture. Levels are measured on the reference view and
    /// applied to all, so they match. Grain is the same on every view: the picture is a still
    /// you tilt, and grain that changed as you tilted would shimmer.
    public static func apply(_ views: [CIImage], seed: UInt64 = 7, ref: Int? = nil) -> [CIImage] {
        guard !views.isEmpty else { return views }
        let lv = levels(views[ref ?? views.count / 2])
        let cube = makeCube(levels: lv)
        var rng = SplitMix(seed)
        let grain = CGPoint(x: rng.nextDouble() * 4000, y: rng.nextDouble() * 4000)
        return views.map { frame($0, cube: cube, grainOffset: grain) }
    }

    static var skip: Set<String> = Set((ProcessInfo.processInfo.environment["FE_SKIP"] ?? "").split(separator: ",").map(String.init))

    /// Black and white points (display-referred 0…1) from a small render of the picture.
    struct Levels { var black: Double; var white: Double; var gain: Double; var wb: (Double, Double, Double) = (1, 1, 1) }

    static func levels(_ img: CIImage) -> Levels {
        let e = img.extent
        let s = 96 / max(e.width, e.height)
        let small = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).transformed(by: CGAffineTransform(scaleX: s, y: s))
        let w = max(1, Int(e.width * s)), h = max(1, Int(e.height * s))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        wiggleContext.render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var lum: [Float] = []
        lum.reserveCapacity(w * h)
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for i in 0..<(w * h) {
            let r = Float(px[i * 4]), g = Float(px[i * 4 + 1]), b = Float(px[i * 4 + 2])
            let l = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
            lum.append(l)
            if l > 0.15 && l < 0.85 {   // the colour cast, measured on the midtones (linear)
                sum.0 += pow(Double(r) / 255, 2.2); sum.1 += pow(Double(g) / 255, 2.2); sum.2 += pow(Double(b) / 255, 2.2); n += 1
            }
        }
        let lo = Double(percentile(lum, 0.004)), hi = Double(percentile(lum, 0.996))
        let med = Double(percentile(lum, 0.5))
        // black point most of the way; white point only for dim pictures (never pushes
        // already-bright highlights toward clipping)
        let b = min(0.10, lo) * 0.85
        let wp = max(b + 0.3, max(0.92, hi))
        // exposure: bring the middle toward 0.45, gently, in linear light; a night shot stays
        // darker than a sunny one
        let m = max(0.02, (med - b) / (wp - b))
        let target = 0.49 * pow(m / 0.49, 0.35)
        let gain = min(1.5, max(0.55, pow(target, 2.2) / pow(m, 2.2)))
        // take out about half of the light's colour cast, like a lab scan does; a warm room
        // stays a little warm, but skin and walls stop going orange
        var wb = (1.0, 1.0, 1.0)
        if n > 10 {
            let avg = (sum.0 + sum.1 + sum.2) / 3
            func k(_ c: Double) -> Double { min(1.25, max(0.8, pow(avg / max(1e-4, c), 0.5))) }
            wb = (k(sum.0), k(sum.1), k(sum.2))
        }
        return Levels(black: b, white: wp, gain: gain, wb: wb)
    }

    static func frame(_ input: CIImage, cube: Data, grainOffset: CGPoint) -> CIImage {
        let ext = input.extent
        let scale = ext.width / 1080
        var img = input
        // plastic lens: a touch of softness
        let soft = CIFilter.gaussianBlur(); soft.inputImage = img.clampedToExtent(); soft.radius = Float(0.6 * scale)
        img = soft.outputImage!.cropped(to: ext)

        // levels + colour, as a 3D LUT in display-referred sRGB
        let lut = CIFilter.colorCubeWithColorSpace()
        lut.inputImage = img; lut.cubeDimension = Float(cubeSize); lut.cubeData = cube
        lut.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if !skip.contains("lut") { img = lut.outputImage!.cropped(to: ext) }

        // halation: a faint red-orange glow around the brightest highlights. Screen-blended
        // after the grade at low strength, so it can tint but never push anything to white.
        let hl = CIFilter.colorMatrix()
        hl.inputImage = img
        let lw = CIVector(x: 0.2126 * 5, y: 0.7152 * 5, z: 0.0722 * 5, w: 0)
        hl.rVector = lw; hl.gVector = lw; hl.bVector = lw
        hl.biasVector = CIVector(x: -0.72 * 5, y: -0.72 * 5, z: -0.72 * 5, w: 0)
        let clamp = CIFilter.colorClamp(); clamp.inputImage = hl.outputImage
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1); clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let hb = CIFilter.gaussianBlur(); hb.inputImage = clamp.outputImage!.clampedToExtent(); hb.radius = Float(14 * scale)
        let tint = CIFilter.colorMatrix(); tint.inputImage = hb.outputImage!.cropped(to: ext)
        tint.rVector = CIVector(x: 0.14, y: 0, z: 0, w: 0)
        tint.gVector = CIVector(x: 0.04, y: 0, z: 0, w: 0)
        tint.bVector = CIVector(x: 0.01, y: 0, z: 0, w: 0)
        tint.aVector = CIVector(x: 0, y: 0, z: 0, w: 0); tint.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let scr = CIFilter.screenBlendMode(); scr.inputImage = tint.outputImage; scr.backgroundImage = img
        if !skip.contains("hal") { img = scr.outputImage!.cropped(to: ext) }

        let vig = CIFilter.vignette(); vig.inputImage = img; vig.intensity = 0.35; vig.radius = Float(1.5 * scale)
        img = vig.outputImage!.cropped(to: ext)

        // grain: soft clumps, multiplicative so it reads evenly; mostly shared across the
        // channels with a little of its own per channel, like dye clouds
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: -grainOffset.x, y: -grainOffset.y))
            .transformed(by: CGAffineTransform(scaleX: 1.5 * scale, y: 1.5 * scale))
        let nb = CIFilter.gaussianBlur(); nb.inputImage = noise.settingAlphaOne(in: .infinite); nb.radius = Float(0.65 * scale)
        let amp: CGFloat = 0.30, own: CGFloat = 0.25
        let shared = (1 - own) * amp / 3
        let mono = CIFilter.colorMatrix(); mono.inputImage = nb.outputImage!.cropped(to: ext)
        mono.rVector = CIVector(x: shared + own * amp, y: shared, z: shared, w: 0)
        mono.gVector = CIVector(x: shared, y: shared + own * amp, z: shared, w: 0)
        mono.bVector = CIVector(x: shared, y: shared, z: shared + own * amp, w: 0)
        mono.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        let mid = (3 * shared + own * amp) / 2
        mono.biasVector = CIVector(x: 1 - mid, y: 1 - mid, z: 1 - mid, w: 1)
        let g = CIFilter.multiplyCompositing(); g.inputImage = mono.outputImage; g.backgroundImage = img
        if !skip.contains("grain") { img = g.outputImage!.cropped(to: ext) }
        let cc = CIFilter.colorClamp(); cc.inputImage = img
        cc.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0); cc.maxComponents = CIVector(x: 0.95, y: 0.95, z: 0.95, w: 1)
        return cc.outputImage!.cropped(to: ext)
    }

    /// Highlight roll-off: linear below `knee`, then easing toward `top`, so a white window
    /// lands near `top` instead of clipping.
    static func shoulder(_ c: Double, knee: Double, top: Double) -> Double {
        guard c > knee else { return c }
        let span = top - knee
        return knee + span * (1 - exp(-(c - knee) / span))
    }

    /// The negative-scan colour, on levelled display values 0…1.
    static func gradeFilm(_ r0: Double, _ g0: Double, _ b0: Double) -> (Double, Double, Double) {
        var r = r0, g = g0, b = b0
        let l0 = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // quiet colour, quieter still in the shadows (a scan's shadows go grey-blue)
        let sat = 0.76 + 0.12 * min(1, l0 / 0.5)
        r = l0 + (r - l0) * sat; g = l0 + (g - l0) * sat; b = l0 + (b - l0) * sat
        // soft contrast with a long toe
        func tone(_ x: Double) -> Double {
            let x = min(1.6, max(0, x))
            let xs = min(1, x)
            let c = 0.75 * x + 0.25 * xs * xs * (3 - 2 * xs)
            return shoulder(c, knee: 0.7, top: 1.06)
        }
        r = tone(r); g = tone(g); b = tone(b)
        // the scan's ends: blacks lifted to a blue-grey, the top to a warm 0.9
        let lo = (r: 0.055, g: 0.070, b: 0.130)
        let hi = (r: 0.930, g: 0.920, b: 0.880)
        r = lo.r + (hi.r - lo.r) * r
        g = lo.g + (hi.g - lo.g) * g
        b = lo.b + (hi.b - lo.b) * b
        // a little green in the midtones
        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let mid = max(0, 1 - abs(l - 0.45) / 0.3)
        r -= 0.012 * mid; g += 0.018 * mid; b -= 0.004 * mid
        return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
    }

    static func makeCube(levels: Levels) -> Data {
        let n = cubeSize
        let bp = levels.black, wp = levels.white, gain = levels.gain
        var f = [Float](repeating: 0, count: n * n * n * 4)
        var k = 0
        let wb = levels.wb
        func lv(_ x: Double, _ k: Double) -> Double { pow(pow(max(0, (x - bp) / (wp - bp)), 2.2) * gain * k, 1 / 2.2) }
        for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {
            let o = gradeFilm(lv(Double(ri) / Double(n - 1), wb.0), lv(Double(gi) / Double(n - 1), wb.1), lv(Double(bi) / Double(n - 1), wb.2))
            f[k] = Float(o.0); f[k + 1] = Float(o.1); f[k + 2] = Float(o.2); f[k + 3] = 1; k += 4
        } } }
        return f.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

struct SplitMix {
    var s: UInt64
    init(_ seed: UInt64) { s = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        s &+= 0x9E3779B97F4A7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    mutating func nextDouble() -> Double { Double(next() >> 11) / Double(1 << 53) }
}
