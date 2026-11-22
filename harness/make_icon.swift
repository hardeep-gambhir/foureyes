import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
// App icon: the front of a 4-lens stereo camera. Black body, a brushed gold strip, four lenses
// in a row, each catching light from a slightly different angle.
let s = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
ctx.setFillColor(c(0.06, 0.058, 0.055)); ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
// gold strip
let strip = CGRect(x: 0, y: 352, width: 1024, height: 320)
let gold = CGGradient(colorsSpace: cs, colors: [c(0.62, 0.47, 0.2), c(0.86, 0.7, 0.38), c(0.58, 0.43, 0.18)] as CFArray, locations: [0, 0.5, 1])!
ctx.saveGState(); ctx.addRect(strip); ctx.clip()
ctx.drawLinearGradient(gold, start: CGPoint(x: 0, y: strip.minY), end: CGPoint(x: 0, y: strip.maxY), options: []); ctx.restoreGState()
let cy: CGFloat = 512, r: CGFloat = 104
for i in 0..<4 {
    let cx = 176 + CGFloat(i) * 224
    ctx.setFillColor(c(0.12, 0.115, 0.11)); ctx.fillEllipse(in: CGRect(x: cx - r - 14, y: cy - r - 14, width: 2 * r + 28, height: 2 * r + 28))
    ctx.setFillColor(c(0.02, 0.02, 0.025)); ctx.fillEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
    let glass = CGGradient(colorsSpace: cs, colors: [c(0.16, 0.2, 0.3), c(0.03, 0.03, 0.05)] as CFArray, locations: [0, 1])!
    ctx.saveGState(); ctx.addEllipse(in: CGRect(x: cx - r * 0.72, y: cy - r * 0.72, width: r * 1.44, height: r * 1.44)); ctx.clip()
    ctx.drawRadialGradient(glass, startCenter: CGPoint(x: cx, y: cy), startRadius: 0, endCenter: CGPoint(x: cx, y: cy), endRadius: r * 0.72, options: [])
    ctx.restoreGState()
    // highlight shifts across the four lenses: the parallax, in miniature
    let hx = cx - 34 + CGFloat(i) * 22
    ctx.setFillColor(c(1, 1, 1, 0.55)); ctx.fillEllipse(in: CGRect(x: hx - 16, y: cy + 26, width: 32, height: 24))
    ctx.setFillColor(c(0.95, 0.68, 0.24, 0.5)); ctx.fillEllipse(in: CGRect(x: cx + 18 - CGFloat(i) * 10, y: cy - 46, width: 14, height: 11))
}
let img = ctx.makeImage()!
let out = URL(fileURLWithPath: CommandLine.arguments[1])
let d = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
