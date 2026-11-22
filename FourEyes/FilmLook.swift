// FilmLook: the colour and texture of cheap 4-lens stereo cameras shot on consumer
// negative and scanned at a lab. Soft plastic lenses, red halation around highlights,
// lifted blacks, cool shadows, warm highlights, slightly muted colour, and grain that is
// different on every frame (which is part of why the loop "breathes").

import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins

public enum LookStyle: String, CaseIterable, Identifiable {
    case film = "FILM", clean = "CLEAN"
    public var id: String { rawValue }
}

public enum FilmLook {
    static let cubeSize = 33
    static let cube: Data = makeCube()

    public static func apply(_ views: [CIImage], style: LookStyle, seed: UInt64 = 7) -> [CIImage] {
        guard style == .film else { return views }
        var rng = SplitMix(seed)
        return views.enumerated().map { (k, v) in
            let ev = Float(rng.nextDouble() * 0.08 - 0.04)   // lenses never match exactly
            return frame(v, index: k, ev: ev, grainOffset: CGPoint(x: rng.nextDouble() * 4000, y: rng.nextDouble() * 4000))
        }
    }

    static var skip: Set<String> = Set((ProcessInfo.processInfo.environment["FE_SKIP"] ?? "").split(separator: ",").map(String.init))

    static func frame(_ input: CIImage, index: Int, ev: Float, grainOffset: CGPoint) -> CIImage {
        let ext = input.extent
        let scale = ext.width / 1080
        var img = input

        // plastic lens: a touch of softness and glow
        let soft = CIFilter.gaussianBlur(); soft.inputImage = img.clampedToExtent(); soft.radius = Float(0.9 * scale)
        img = soft.outputImage!.cropped(to: ext)

        let expo = CIFilter.exposureAdjust(); expo.inputImage = img; expo.ev = ev
        img = expo.outputImage!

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
        tint.rVector = CIVector(x: 0.55, y: 0, z: 0, w: 0)
        tint.gVector = CIVector(x: 0.14, y: 0, z: 0, w: 0)
        tint.bVector = CIVector(x: 0.05, y: 0, z: 0, w: 0)
        let add = CIFilter.additionCompositing(); add.inputImage = tint.outputImage; add.backgroundImage = img
        if !skip.contains("hal") { img = add.outputImage!.cropped(to: ext) }

        // colour: the negative-scan grade, as a 3D LUT
        let lut = CIFilter.colorCubeWithColorSpace()
        lut.inputImage = img; lut.cubeDimension = Float(cubeSize); lut.cubeData = cube
        lut.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        if !skip.contains("lut") { img = lut.outputImage! }

        // fall-off toward the corners
        let vig = CIFilter.vignette(); vig.inputImage = img; vig.intensity = 0.45; vig.radius = Float(1.5 * scale)
        img = vig.outputImage!

        // grain: soft clumps, new pattern each frame
        let noise = CIFilter.randomGenerator().outputImage!
            .transformed(by: CGAffineTransform(translationX: -grainOffset.x, y: -grainOffset.y))
            .transformed(by: CGAffineTransform(scaleX: 1.7 * scale, y: 1.7 * scale))
        let nb = CIFilter.gaussianBlur(); nb.inputImage = noise.settingAlphaOne(in: .infinite); nb.radius = Float(0.8 * scale)
        // multiplicative in linear light, so it reads evenly from shadows to highlights;
        // averaging three uniform channels gives a softer, film-like distribution
        let amp: CGFloat = 0.55
        let mono = CIFilter.colorMatrix(); mono.inputImage = nb.outputImage!.cropped(to: ext)
        let v = CIVector(x: amp / 3, y: amp / 3, z: amp / 3, w: 0)
        mono.rVector = v; mono.gVector = v; mono.bVector = v
        mono.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        mono.biasVector = CIVector(x: 1 - amp / 2, y: 1 - amp / 2, z: 1 - amp / 2, w: 1)
        let g = CIFilter.multiplyCompositing(); g.inputImage = mono.outputImage; g.backgroundImage = img
        if !skip.contains("grain") { img = g.outputImage!.cropped(to: ext) }
        return img
    }

    /// The grade, in display-referred sRGB.
    static func grade(_ r0: Double, _ g0: Double, _ b0: Double) -> (Double, Double, Double) {
        var r = r0, g = g0, b = b0
        // muted colour
        let l0 = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let sat = 1.04
        r = l0 + (r - l0) * sat; g = l0 + (g - l0) * sat; b = l0 + (b - l0) * sat
        // reds lean orange, greens lean minty
        g += 0.03 * max(0, r - g) * (1 - b)
        b += 0.04 * max(0, g - r) * (1 - b)
        // tone: lifted toe, gentle S, rolled shoulder
        func tone(_ x: Double) -> Double {
            let x = min(1.08, max(0, x))
            let s = x * x * (3 - 2 * x)
            let c = 0.38 * x + 0.62 * s
            let shoulder = c > 0.84 ? 0.84 + (c - 0.84) * 0.65 : c
            return 0.028 + shoulder * 0.95
        }
        r = tone(r); g = tone(g); b = tone(b)
        // split tone: cyan-blue shadows, warm highlights
        let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let sh = pow(max(0, 1 - l), 2.2), hi = pow(max(0, l), 2.0)
        r += -0.040 * sh + 0.030 * hi
        g += 0.018 * sh + 0.012 * hi
        b += 0.050 * sh - 0.035 * hi
        return (min(1, max(0, r)), min(1, max(0, g)), min(1, max(0, b)))
    }

    static func makeCube() -> Data {
        let n = cubeSize
        var f = [Float](repeating: 0, count: n * n * n * 4)
        var k = 0
        for bi in 0..<n { for gi in 0..<n { for ri in 0..<n {
            let (r, g, b) = grade(Double(ri) / Double(n - 1), Double(gi) / Double(n - 1), Double(bi) / Double(n - 1))
            f[k] = Float(r); f[k + 1] = Float(g); f[k + 2] = Float(b); f[k + 3] = 1; k += 4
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
