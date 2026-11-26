// FilmLook: the colour and texture of cheap stereo film cameras shot on consumer negative
// and scanned at a lab: soft plastic lenses, red halation around highlights, warm punchy
// colour, rolled-off highlights and grain. CLEAN keeps the phone picture, with its levels
// set. Both start by setting black and white points from the picture itself, because phone
// video comes out flat.

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

public enum LookStyle: String, CaseIterable, Identifiable {
    case film = "Film", clean = "Clean"
    public var id: String { rawValue }
}

public enum FilmLook {
    static let cubeSize = 33

    /// Grades a set of views of one picture. Levels are measured on the reference view and
    /// applied to all, so they match. Grain is the same on every view: the picture is a still
    /// you tilt, and grain that changed as you tilted would shimmer.
    public static func apply(_ views: [CIImage], style: LookStyle, seed: UInt64 = 7, ref: Int? = nil) -> [CIImage] {
        guard !views.isEmpty else { return views }
        let lv = levels(views[ref ?? views.count / 2])
        let cube = makeCube(style: style, levels: lv)
        var rng = SplitMix(seed)
        let grain = CGPoint(x: rng.nextDouble() * 4000, y: rng.nextDouble() * 4000)
        return views.map { frame($0, style: style, cube: cube, grainOffset: grain) }
    }

    static var skip: Set<String> = Set((ProcessInfo.processInfo.environment["FE_SKIP"] ?? "").split(separator: ",").map(String.init))

    /// Black and white points (display-referred 0…1) from a small render of the picture.
    static func levels(_ img: CIImage) -> (Double, Double) {
        let e = img.extent
        let s = 96 / max(e.width, e.height)
        let small = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).transformed(by: CGAffineTransform(scaleX: s, y: s))
        let w = max(1, Int(e.width * s)), h = max(1, Int(e.height * s))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        wiggleContext.render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                             format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var lum: [Float] = []
        lum.reserveCapacity(w * h)
        for i in 0..<(w * h) {
            let r = Float(px[i * 4]), g = Float(px[i * 4 + 1]), b = Float(px[i * 4 + 2])
            lum.append((0.2126 * r + 0.7152 * g + 0.0722 * b) / 255)
        }
        let lo = Double(percentile(lum, 0.004)), hi = Double(percentile(lum, 0.996))
        // stretch most of the way, never all the way: a dark scene should stay dark
        let b = min(0.10, lo) * 0.85
        let wp = max(0.85, hi); let wv = wp + (1 - wp) * 0.5
        return (b, max(b + 0.3, wv))
    }

    static func frame(_ input: CIImage, style: LookStyle, cube: Data, grainOffset: CGPoint) -> CIImage {
        let ext = input.extent
        let scale = ext.width / 1080
        var img = input
        let film = style == .film

        if film {
            // plastic lens: a touch of softness
            let soft = CIFilter.gaussianBlur(); soft.inputImage = img.clampedToExtent(); soft.radius = Float(0.55 * scale)
            img = soft.outputImage!.cropped(to: ext)

            // halation: highlights bleed red-orange into the emulsion
            let hl = CIFilter.colorMatrix()
            hl.inputImage = img
            hl.rVector = CIVector(x: 0.6, y: 0.3, z: 0.1, w: 0)
            hl.gVector = CIVector(x: 0.6, y: 0.3, z: 0.1, w: 0)
            hl.bVector = CIVector(x: 0.6, y: 0.3, z: 0.1, w: 0)
            hl.biasVector = CIVector(x: -0.8, y: -0.8, z: -0.8, w: 0)
            let clamp = CIFilter.colorClamp(); clamp.inputImage = hl.outputImage
            clamp.minComponents = CIVector(x: 0, y: 0, z: 0, w: 1); clamp.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
            let hb = CIFilter.gaussianBlur(); hb.inputImage = clamp.outputImage!.clampedToExtent(); hb.radius = Float(16 * scale)
            let tint = CIFilter.colorMatrix(); tint.inputImage = hb.outputImage!.cropped(to: ext)
            tint.rVector = CIVector(x: 0.6, y: 0, z: 0, w: 0)
            tint.gVector = CIVector(x: 0.16, y: 0, z: 0, w: 0)
            tint.bVector = CIVector(x: 0.05, y: 0, z: 0, w: 0)
            let add = CIFilter.additionCompositing(); add.inputImage = tint.outputImage; add.backgroundImage = img
            if !skip.contains("hal") { img = add.outputImage!.cropped(to: ext) }
        } else {
            let sh = CIFilter.sharpenLuminance(); sh.inputImage = img; sh.sharpness = 0.35; sh.radius = Float(1.2 * scale)
            img = sh.outputImage!.cropped(to: ext)
        }

        // levels + colour, as a 3D LUT in display-referred sRGB
        let lut = CIFilter.colorCubeWithColorSpace()
        lut.inputImage = img; lut.cubeDimension = Float(cubeSize); lut.cubeData = cube
        lut.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if !skip.contains("lut") { img = lut.outputImage!.cropped(to: ext) }

        guard film else { return img }

        let vig = CIFilter.vignette(); vig.inputImage = img; vig.intensity = 0.5; vig.radius = Float(1.5 * scale)
        img = vig.outputImage!.cropped(to: ext)

        // grain: soft clumps, multiplicative in linear light so it reads evenly
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: -grainOffset.x, y: -grainOffset.y))
            .transformed(by: CGAffineTransform(scaleX: 1.6 * scale, y: 1.6 * scale))
        let nb = CIFilter.gaussianBlur(); nb.inputImage = noise.settingAlphaOne(in: .infinite); nb.radius = Float(0.7 * scale)
        let amp: CGFloat = 0.42
        let mono = CIFilter.colorMatrix(); mono.inputImage = nb.outputImage!.cropped(to: ext)
        let v = CIVector(x: amp / 3, y: amp / 3, z: amp / 3, w: 0)
        mono.rVector = v; mono.gVector = v; mono.bVector = v
        mono.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        mono.biasVector = CIVector(x: 1 - amp / 2, y: 1 - amp / 2, z: 1 - amp / 2, w: 1)
        let g = CIFilter.multiplyCompositing(); g.inputImage = mono.outputImage; g.backgroundImage = img
        if !skip.contains("grain") { img = g.outputImage!.cropped(to: ext) }
        return img
    }

    /// FILM: consumer colour negative, scanned warm and punchy: deep but not crushed blacks,
    /// rich colour, reds toward orange, greens toward teal, highlights rolling off creamy.
    static func gradeFilm(_ r0: Double, _ g0: Double, _ b0: Double) -> (Double, Double, Double) {
        var r = r0, g = g0, b = b0
        // warm balance
        r *= 1.03; b *= 0.95
        let l0 = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let sat = 1.10
        r = l0 + (r - l0) * sat; g = l0 + (g - l0) * sat; b = l0 + (b - l0) * sat
        // reds lean orange, greens lean teal
        g += 0.04 * max(0, r - g) * (1 - b)
        b += 0.03 * max(0, g - r) * max(0, g - b)
        func tone(_ x: Double) -> Double {
            let x = min(1.1, max(0, x))
            let s = x * x * (3 - 2 * x)
            let c = 0.45 * x + 0.55 * s
            // creamy roll-off: highlights compress instead of clipping
            let k = 0.72
            let shoulder = c > k ? k + (1 - k) * (1 - exp(-(c - k) / (1 - k) * 1.6)) / (1 - exp(-1.6)) * 0.97 : c
            return 0.02 + shoulder * 0.965
        }
        r = tone(r); g = tone(g); b = tone(b)
        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // tint the shadows only where there is something to tint; near-black stays neutral
        let sh = pow(max(0, 1 - l), 2.0) * min(1, l * 5), hi = pow(max(0, l), 2.0)
        r += -0.012 * sh + 0.030 * hi
        g += 0.006 * sh + 0.012 * hi
        b += 0.010 * sh - 0.035 * hi
        return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
    }

    /// CLEAN: the phone picture with its levels set and a little more depth.
    static func gradeClean(_ r0: Double, _ g0: Double, _ b0: Double) -> (Double, Double, Double) {
        var r = r0, g = g0, b = b0
        let l0 = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let mx = max(r, g, b), mn = min(r, g, b)
        let sat = 1.0 + 0.12 * (1 - (mx - mn))   // vibrance: lift muted colours more
        r = l0 + (r - l0) * sat; g = l0 + (g - l0) * sat; b = l0 + (b - l0) * sat
        func tone(_ x: Double) -> Double {
            let x = min(1, max(0, x))
            return 0.75 * x + 0.25 * x * x * (3 - 2 * x)
        }
        return (tone(r), tone(g), tone(b))
    }

    static func makeCube(style: LookStyle, levels: (Double, Double)) -> Data {
        let n = cubeSize
        let (bp, wp) = levels
        var f = [Float](repeating: 0, count: n * n * n * 4)
        var k = 0
        func lv(_ x: Double) -> Double { max(0, (x - bp) / (wp - bp)) }
        for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {
            let r = lv(Double(ri) / Double(n - 1)), g = lv(Double(gi) / Double(n - 1)), b = lv(Double(bi) / Double(n - 1))
            let o = style == .film ? gradeFilm(r, g, b) : gradeClean(r, g, b)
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
