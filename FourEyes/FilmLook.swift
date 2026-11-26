// FilmLook: every picture gets the look of a scanned colour negative from a film camera, and
// that look follows the light the picture was taken in, the way real film does.
//
// The base, measured from the RETO / Nishika scans on hudzah.com: exposure darker than a
// phone's, deep blacks with a slight blue lift, green-leaning midtones, warm highlights that
// top out near 0.85, quiet colour, a soft lens, a red glow around bright lights, dark corners
// and grain.
//
// What the light changes (read from the photo's own metadata, the camera's brightness
// value, and from the picture):
//  - Bright sun: crisp contrast, clean colour, fine grain, cool blue shadows.
//  - Indoors: softer contrast, the room's warmth kept (film doesn't correct for a lamp the
//    way a phone does), more grain.
//  - Night: film underexposes. The picture stays dark, blacks go flat and muddy instead of
//    deep, colour drains, grain is heavy and coarse, and lights bloom with red halation.
//  - Backlit subject: exposure is metered on the subject, so a face against a bright window
//    isn't left in silhouette (film's latitude), while the window rolls off softly.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

/// The light a picture was taken in.
public struct SceneLight {
    /// APEX brightness value from the camera: about -4 at night, 3 in an office, 9 in sun.
    public var brightness: Double?

    public init(brightness: Double? = nil) { self.brightness = brightness }

    /// Reads the camera's brightness value from a photo's metadata.
    public init(properties: [String: Any]) {
        let exif = properties["{Exif}"] as? [String: Any] ?? [:]
        if let bv = exif["BrightnessValue"] as? Double {
            brightness = bv
        } else if let t = exif["ExposureTime"] as? Double, let n = exif["FNumber"] as? Double,
                  let iso = (exif["ISOSpeedRatings"] as? [Double])?.first, t > 0, iso > 0 {
            // Bv = Av + Tv - Sv
            brightness = log2(n * n) + log2(1 / t) - log2(iso / 3.125)
        }
    }

    /// 0 at night … 1 in full sun. Unknown light (a video) counts as a bright interior.
    var level: Double {
        guard let b = brightness else { return 0.5 }
        return min(1, max(0, (b + 3) / 12))
    }
}

public enum FilmLook {
    static let cubeSize = 33

    /// Everything the light decides, worked out once per picture.
    struct Look {
        var light: Double          // 0 night … 1 sun
        var target: Double         // mid-grey the exposure aims for
        var contrast: Double       // how much S-curve
        var sat: Double
        var lo: (Double, Double, Double)
        var hi: (Double, Double, Double)
        var keepCast: Double       // how much of the light's colour cast stays (0…1)
        var grain: Double
        var grainSize: Double
        var halation: Double
        var halationFrom: Double   // brightness where halation starts

        init(_ l: SceneLight) {
            let t = l.level
            func mix(_ night: Double, _ room: Double, _ sun: Double) -> Double {
                t < 0.5 ? night + (room - night) * (t / 0.5) : room + (sun - room) * ((t - 0.5) / 0.5)
            }
            light = t
            target = mix(0.24, 0.37, 0.42)
            contrast = mix(0.18, 0.36, 0.46)
            sat = mix(0.62, 0.84, 0.92)
            lo = (mix(0.060, 0.034, 0.026), mix(0.066, 0.040, 0.034), mix(0.062, 0.070, 0.080))
            hi = (mix(0.82, 0.90, 0.91), mix(0.79, 0.88, 0.90), mix(0.70, 0.82, 0.86))
            keepCast = mix(0.75, 0.6, 0.45)
            grain = mix(0.50, 0.32, 0.22)
            grainSize = mix(2.1, 1.6, 1.35)
            halation = mix(0.30, 0.16, 0.12)
            halationFrom = mix(0.55, 0.70, 0.74)
        }
    }

    /// Grades a set of views of one picture. Levels are measured on the reference view and
    /// applied to all, so they match. Grain is the same on every view: the picture is a still
    /// you tilt, and grain that changed as you tilted would shimmer. `subject` is a matte of
    /// the main subject in the reference view, for metering.
    public static func apply(_ views: [CIImage], light: SceneLight = SceneLight(), subject: CIImage? = nil,
                             seed: UInt64 = 7, ref: Int? = nil) -> [CIImage] {
        guard !views.isEmpty else { return views }
        let look = Look(light)
        let lv = levels(views[ref ?? views.count / 2], look: look, subject: subject)
        let cube = makeCube(levels: lv, look: look)
        var rng = SplitMix(seed)
        let grain = CGPoint(x: rng.nextDouble() * 4000, y: rng.nextDouble() * 4000)
        return views.map { frame($0, cube: cube, look: look, grainOffset: grain) }
    }

    static var skip: Set<String> = Set((ProcessInfo.processInfo.environment["FE_SKIP"] ?? "").split(separator: ",").map(String.init))

    struct Levels { var black: Double; var white: Double; var gain: Double; var wb: (Double, Double, Double) = (1, 1, 1) }

    /// Black point, white point, exposure and colour balance, from a small render of the
    /// picture (and of the subject, when there is one).
    static func levels(_ img: CIImage, look: Look, subject: CIImage?) -> Levels {
        let e = img.extent
        let s = 96 / max(e.width, e.height)
        let toSmall = CGAffineTransform(translationX: -e.minX, y: -e.minY).concatenating(CGAffineTransform(scaleX: s, y: s))
        let w = max(1, Int(e.width * s)), h = max(1, Int(e.height * s))
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        wiggleContext.render(img.transformed(by: toSmall), toBitmap: &px, rowBytes: w * 4, bounds: bounds,
                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var mask = [UInt8](repeating: 0, count: w * h)
        if let subject {
            wiggleContext.render(subject.transformed(by: toSmall), toBitmap: &mask, rowBytes: w, bounds: bounds, format: .L8, colorSpace: nil)
        }
        var lum: [Float] = [], subj: [Float] = [], rest: [Float] = []
        lum.reserveCapacity(w * h)
        var sum = (0.0, 0.0, 0.0), n = 0.0
        for i in 0..<(w * h) {
            let r = Float(px[i * 4]), g = Float(px[i * 4 + 1]), b = Float(px[i * 4 + 2])
            let l = (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255
            lum.append(l)
            if mask[i] > 128 { subj.append(l) } else { rest.append(l) }
            if l > 0.15 && l < 0.85 {   // the light's colour, measured on the midtones (linear)
                sum.0 += pow(Double(r) / 255, 2.2); sum.1 += pow(Double(g) / 255, 2.2); sum.2 += pow(Double(b) / 255, 2.2); n += 1
            }
        }
        let lo = Double(percentile(lum, 0.004)), hi = Double(percentile(lum, 0.996))
        // black point most of the way; white point only for dim pictures (never pushes
        // already-bright highlights toward clipping)
        let b = min(0.10, lo) * 0.85
        let wp = max(b + 0.3, max(0.92, hi))
        // meter: the whole frame, but if the subject is much darker than its surroundings
        // (backlit), weight the subject so it comes out of the shadow
        var med = Double(percentile(lum, 0.5))
        if subj.count > 30 && rest.count > 30 {
            let sm = Double(percentile(subj, 0.5)), rm = Double(percentile(rest, 0.5))
            let backlit = min(1, max(0, (rm / max(0.02, sm) - 1.4) / 1.6))   // 0 below 1.4×, 1 at 3×
            med = med + (sm - med) * (0.3 + 0.4 * backlit)
        }
        let m = max(0.02, (med - b) / (wp - b))
        // exposure toward the light's mid-grey, gently and in linear light, so a night shot
        // stays darker than a sunny one
        let target = look.target * pow(m / look.target, 0.4)
        let gain = min(1.6, max(0.5, pow(target, 2.2) / pow(m, 2.2)))
        // colour: remove part of the light's cast. Film keeps more of it indoors and at night
        // (a lamp-lit room stays warm), less in daylight, where a lab scan would neutralise it.
        var wb = (1.0, 1.0, 1.0)
        if n > 10 {
            let avg = (sum.0 + sum.1 + sum.2) / 3
            let remove = 1 - look.keepCast
            func k(_ c: Double) -> Double { min(1.25, max(0.8, pow(avg / max(1e-4, c), remove))) }
            wb = (k(sum.0), k(sum.1), k(sum.2))
        }
        return Levels(black: b, white: wp, gain: gain, wb: wb)
    }

    static func frame(_ input: CIImage, cube: Data, look: Look, grainOffset: CGPoint) -> CIImage {
        let ext = input.extent
        let scale = ext.width / 1080
        var img = input
        // plastic lens: a touch of softness, a little more in dim light (wide open)
        let soft = CIFilter.gaussianBlur(); soft.inputImage = img.clampedToExtent()
        soft.radius = Float((0.55 + 0.35 * (1 - look.light)) * scale)
        img = soft.outputImage!.cropped(to: ext)

        // levels + colour, as a 3D LUT in display-referred sRGB
        let lut = CIFilter.colorCubeWithColorSpace()
        lut.inputImage = img; lut.cubeDimension = Float(cubeSize); lut.cubeData = cube
        lut.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if !skip.contains("lut") { img = lut.outputImage!.cropped(to: ext) }

        // halation: a red-orange glow around bright lights. Screen-blended after the grade, so
        // it can tint but never push anything to white. Stronger at night, where lamps and
        // signs are the brightest things in frame.
        let hl = CIFilter.colorMatrix()
        hl.inputImage = img
        let lw = CIVector(x: 0.2126 * 5, y: 0.7152 * 5, z: 0.0722 * 5, w: 0)
        hl.rVector = lw; hl.gVector = lw; hl.bVector = lw
        let from = CGFloat(look.halationFrom)
        hl.biasVector = CIVector(x: -from * 5, y: -from * 5, z: -from * 5, w: 0)
        let clamp = CIFilter.colorClamp(); clamp.inputImage = hl.outputImage
        clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1); clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        let hb = CIFilter.gaussianBlur(); hb.inputImage = clamp.outputImage!.clampedToExtent(); hb.radius = Float(14 * scale)
        let tint = CIFilter.colorMatrix(); tint.inputImage = hb.outputImage!.cropped(to: ext)
        let hs = CGFloat(look.halation)
        tint.rVector = CIVector(x: hs, y: 0, z: 0, w: 0)
        tint.gVector = CIVector(x: hs * 0.28, y: 0, z: 0, w: 0)
        tint.bVector = CIVector(x: hs * 0.07, y: 0, z: 0, w: 0)
        tint.aVector = CIVector(x: 0, y: 0, z: 0, w: 0); tint.biasVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        let scr = CIFilter.screenBlendMode(); scr.inputImage = tint.outputImage; scr.backgroundImage = img
        if !skip.contains("hal") { img = scr.outputImage!.cropped(to: ext) }

        let vig = CIFilter.vignette(); vig.inputImage = img; vig.intensity = 0.6; vig.radius = Float(1.5 * scale)
        img = vig.outputImage!.cropped(to: ext)

        // grain: soft clumps, multiplicative so it reads evenly; mostly shared across the
        // channels with a little of its own per channel, like dye clouds. Heavier and coarser
        // the less light there was.
        let gs = CGFloat(look.grainSize)
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: -grainOffset.x, y: -grainOffset.y))
            .transformed(by: CGAffineTransform(scaleX: gs * scale, y: gs * scale))
        let nb = CIFilter.gaussianBlur(); nb.inputImage = noise.settingAlphaOne(in: .infinite); nb.radius = Float(0.45 * gs * scale)
        let amp = CGFloat(look.grain), own: CGFloat = 0.25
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
    static func gradeFilm(_ r0: Double, _ g0: Double, _ b0: Double, look: Look) -> (Double, Double, Double) {
        var r = r0, g = g0, b = b0
        let l0 = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // quiet colour, quieter still in the shadows
        let sat = look.sat * (0.9 + 0.1 * min(1, l0 / 0.5))
        r = l0 + (r - l0) * sat; g = l0 + (g - l0) * sat; b = l0 + (b - l0) * sat
        let k = look.contrast
        func tone(_ x: Double) -> Double {
            let x = min(1.6, max(0, x))
            let xs = min(1, x)
            let c = (1 - k) * x + k * xs * xs * (3 - 2 * xs)
            return shoulder(c, knee: 0.66, top: 1.0)
        }
        r = tone(r); g = tone(g); b = tone(b)
        // the scan's ends: black and white points with the light's tint
        r = look.lo.0 + (look.hi.0 - look.lo.0) * r
        g = look.lo.1 + (look.hi.1 - look.lo.1) * g
        b = look.lo.2 + (look.hi.2 - look.lo.2) * b
        // a little green in the midtones
        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let mid = max(0, 1 - abs(l - 0.45) / 0.3)
        r -= 0.012 * mid; g += 0.018 * mid; b -= 0.004 * mid
        return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
    }

    static func makeCube(levels: Levels, look: Look) -> Data {
        let n = cubeSize
        let bp = levels.black, wp = levels.white, gain = levels.gain
        var f = [Float](repeating: 0, count: n * n * n * 4)
        var k = 0
        let wb = levels.wb
        func lv(_ x: Double, _ k: Double) -> Double { pow(pow(max(0, (x - bp) / (wp - bp)), 2.2) * gain * k, 1 / 2.2) }
        for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {
            let o = gradeFilm(lv(Double(ri) / Double(n - 1), wb.0), lv(Double(gi) / Double(n - 1), wb.1),
                              lv(Double(bi) / Double(n - 1), wb.2), look: look)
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
