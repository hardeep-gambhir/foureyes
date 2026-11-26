// Mac harness for the wiggle engine. Same source files as the app.
//   harness calibrate <image>
//   harness synth <bgImage> <fgImage> <out.mp4>      fake sweep: far bg, near fg card, hand roll + shake
//   harness run <video> <outDir> [subjX subjY] [strength] [start]
//   harness stability <outDir>                         measures subject jitter across the 4 views

import Foundation
import CoreImage
import AVFoundation

let args = CommandLine.arguments
func load(_ p: String) -> CGImage {
    let ci = CIImage(contentsOf: URL(fileURLWithPath: p), options: [.applyOrientationProperty: true])!
    return wiggleContext.createCGImage(ci, from: ci.extent)!
}
func cg(_ ci: CIImage) -> CGImage { wiggleContext.createCGImage(ci, from: ci.extent)! }
func write(_ img: CIImage, _ path: String) {
    try! wiggleContext.writeJPEGRepresentation(of: img, to: URL(fileURLWithPath: path), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
}

switch args[1] {
case "calibrate":
    let base = CIImage(cgImage: load(args[2]))
    let small = scaled(base, 480 / base.extent.width)
    let A = cg(small)
    // shift content right by 6 px and down by 4 px (top-left coords) => CI translate (6, -4)
    let shifted = small.clampedToExtent().transformed(by: CGAffineTransform(translationX: 6, y: -4)).cropped(to: small.extent)
    let f = try! Flow.compute(A, cg(shifted))
    let (mx, my) = Analyzer.windowMedian(f, CGPoint(x: small.extent.width / 2, y: small.extent.height / 2), 60)
    print("shift (+6, +4) top-left → flow median (\(mx), \(my))  flowRes \(f.w)x\(f.h)")
    // rotate clockwise on screen by 1 degree about centre: in CI (y-up) that is -1 degree
    let c = CGPoint(x: small.extent.midX, y: small.extent.midY)
    let rot = small.clampedToExtent().transformed(by: CGAffineTransform(translationX: -c.x, y: -c.y)
        .concatenating(CGAffineTransform(rotationAngle: -.pi / 180)).concatenating(CGAffineTransform(translationX: c.x, y: c.y))).cropped(to: small.extent)
    let f2 = try! Flow.compute(A, cg(rot))
    var pts: [(Float, Float)] = []
    for y in stride(from: 0, to: f2.h, by: 2) { for x in stride(from: 0, to: f2.w, by: 2) {
        let (_, dy) = f2.at(x, y); pts.append(((Float(x) + 0.5) / Float(f2.w) * Float(small.extent.width) - Float(c.x), dy)) } }
    print("clockwise 1° → slope \(Analyzer.robustSlope(pts)) rad (expect +0.01745 if dy grows with x)")

case "synth":
    // A camera sliding right past a near card (fg) in front of a far background, with hand shake and roll.
    let bg = CIImage(cgImage: load(args[2])), fgFull = CIImage(cgImage: load(args[3]))
    let W: CGFloat = 1080, H: CGFloat = 1920
    let bgS = scaled(bg, max(W * 1.6 / bg.extent.width, H * 1.3 / bg.extent.height))
    let fgS = scaled(fgFull, W * 0.42 / fgFull.extent.width)
    let url = URL(fileURLWithPath: args[4])
    try? FileManager.default.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(W), AVVideoHeightKey: Int(H)])
    let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: Int(W), kCVPixelBufferHeightKey as String: Int(H)])
    writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
    let n = 60
    for i in 0..<n {
        let t = CGFloat(i) / CGFloat(n - 1)
        let cam = (t - 0.5) * 220                        // camera x travel in "bg units"
        let shakeY = 14 * sin(t * 9), roll = 0.02 * sin(t * 6.0 + 1)   // ~1.1° roll swings
        let pan = 40 * sin(t * 4)                       // yaw, moves everything
        // far bg moves 0.15x, fg card moves 1.0x the camera travel (opposite direction)
        let bgL = bgS.transformed(by: CGAffineTransform(translationX: -(bgS.extent.width - W) / 2 - cam * 0.15 + pan, y: -(bgS.extent.height - H) / 2 + shakeY))
        let fgL = fgS.transformed(by: CGAffineTransform(translationX: W * 0.29 - cam * 1.0 + pan, y: H * 0.3 + shakeY))
        var frame = fgL.composited(over: bgL)
        let c = CGPoint(x: W / 2, y: H / 2)
        frame = frame.transformed(by: CGAffineTransform(translationX: -c.x, y: -c.y).concatenating(CGAffineTransform(rotationAngle: roll)).concatenating(CGAffineTransform(translationX: c.x, y: c.y)))
        frame = frame.cropped(to: CGRect(x: 0, y: 0, width: W, height: H))
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, ad.pixelBufferPool!, &pb)
        wiggleContext.render(frame, to: pb!)
        while !input.isReadyForMoreMediaData { usleep(1000) }
        ad.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
    }
    input.markAsFinished()
    let s = DispatchSemaphore(value: 0); writer.finishWriting { s.signal() }; s.wait()
    print("wrote \(url.path); the subject (fg card) centre starts near x=0.5 y=0.58 (top-left normalized)")

case "run":
    // harness run <video> <outDir> [subjX subjY] [strength] [count]
    let url = URL(fileURLWithPath: args[2]); let out = args[3]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let sx = args.count > 5 ? Double(args[4])! : 0.5, sy = args.count > 5 ? Double(args[5])! : 0.5
    let strength = args.count > 6 ? Double(args[6])! : 0.06
    let count = args.count > 7 ? Int(args[7])! : 12
    let t0 = Date()
    let sem = DispatchSemaphore(value: 0)
    var clipOpt: SweepClip?
    var loadErr: Error?
    Task { do { clipOpt = try await SweepLoader.load(url: url, maxSeconds: 2.0) } catch { loadErr = error }; sem.signal() }
    sem.wait()
    guard let clip = clipOpt else { print("load failed \(String(describing: loadErr))"); exit(1) }
    print("frames \(clip.analysis.count) full \(clip.fullSize) a \(clip.aSize)  load \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    let p0 = CGPoint(x: sx * clip.aSize.width, y: sy * clip.aSize.height)
    let t1 = Date()
    let anc = clip.analysis.count / 2
    let an = try! Analyzer.analyze(clip, subject: p0, anchor: anc)
    print("analyze \(String(format: "%.2f", Date().timeIntervalSince(t1)))s")
    print("parallax:", an.parallax.map { String(format: "%.3f", $0) }.joined(separator: " "))
    print("motion  :", an.subjectMotion.map { String(format: "%.4f", $0) }.joined(separator: " "))
    let pick = Picker.pick(an, strength: strength, count: count, anchor: anc, frameSize: clip.aSize)
    print("pick \(pick.indices) achieved \(String(format: "%.3f", pick.achieved)) max \(String(format: "%.3f", pick.maxAvailable))")
    let t2 = Date()
    let al = Aligner.align(clip, an, pick)
    print("align \(String(format: "%.2f", Date().timeIntervalSince(t2)))s onFace \(al.onFace) pivot \(al.pivotInOutput) crop \(al.crop.size)")
    let t3 = Date()
    let cgs = Exporter.renderCG(FilmLook.apply(al.images, ref: al.ref))
    print("grade+render \(String(format: "%.2f", Date().timeIntervalSince(t3)))s  total \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    for (k, c) in cgs.enumerated() { write(CIImage(cgImage: c), "\(out)/view\(k).jpg") }
    for (k, c) in Exporter.renderCG(al.images).enumerated() { write(CIImage(cgImage: c), "\(out)/raw\(k).jpg") }
    print("pivot normalized \(al.pivotInOutput.x / al.size.width) \(al.pivotInOutput.y / al.size.height)")
    try! Exporter.writeWiggle(cgs, to: URL(fileURLWithPath: "\(out)/wiggle.mp4"))
    print("wrote \(out)")

case "stability":
    // harness stability <outDir> pivotX pivotY : subject drift of every raw view against the middle one
    let out = args[2]; let px = Double(args[3])!, py = Double(args[4])!
    var r: [CGImage] = []
    while FileManager.default.fileExists(atPath: "\(out)/raw\(r.count).jpg") { r.append(load("\(out)/raw\(r.count).jpg")) }
    let m = r.count / 2
    var worst: Float = 0
    for k in r.indices where k != m {
        let f = try! Flow.compute(r[m], r[k])
        let p = CGPoint(x: px * Double(r[m].width), y: py * Double(r[m].height))
        let (mx, my) = Analyzer.windowMedian(f, p, CGFloat(r[m].width) * 0.04)
        worst = max(worst, hypot(mx, my))
        print("view\(k) vs view\(m) at pivot: (\(String(format: "%.2f", mx)), \(String(format: "%.2f", my))) px of \(r[m].width)")
    }
    print("worst \(String(format: "%.2f", worst)) px")

case "depth":
    // harness depth <photo> <outDir> : depth grid, subject depth, graded colour
    let data = try! Data(contentsOf: URL(fileURLWithPath: args[2])); let out = args[3]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let t0 = Date()
    guard let m = DepthBuilder.build(data: data) else { print("no model"); exit(1) }
    print("build \(String(format: "%.2f", Date().timeIntervalSince(t0)))s source \(m.source) grid \(m.gw)x\(m.gh) subject \(m.subjectDepth) at \(m.subjectPoint) crop \(m.photoCrop)")
    let g = Exporter.renderCG(FilmLook.apply([m.color]))[0]
    write(CIImage(cgImage: g), "\(out)/color.jpg")
    let dimg = CIImage(bitmapData: Data(m.depth.map { UInt8(max(0, min(255, $0 * 255))) }), bytesPerRow: m.gw,
                       size: CGSize(width: m.gw, height: m.gh), format: .L8, colorSpace: nil)
    // bitmap rows are top-first; CIImage is bottom-up, so flip for viewing
    write(dimg, "\(out)/depth.jpg")

case "render":
    // harness render <photo> <outDir> [strength] : the PHOTO 3D scene at five tilts,
    // the textures, and how far the subject moved between the extreme tilts (should be ~0)
    let data = try! Data(contentsOf: URL(fileURLWithPath: args[2])); let out = args[3]
    let strength = args.count > 4 ? Double(args[4])! : 0.35
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    var t0 = Date()
    guard let m = DepthBuilder.build(data: data) else { print("no model"); exit(1) }
    print("build \(String(format: "%.2f", Date().timeIntervalSince(t0)))s source \(m.source) matte \(m.matte != nil) subject \(m.subjectDepth)")
    t0 = Date()
    print("light bv \(m.light.brightness.map { String(format: "%.1f", $0) } ?? "-") level \(String(format: "%.2f", m.light.level))")
    let tex = DepthBuilder.textures(m, graded: FilmLook.apply([m.color], light: m.light, subject: m.matte)[0])
    print("textures \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    Exporter.writeJPEG(tex.back, to: URL(fileURLWithPath: "\(out)/back.jpg"))
    if let f = tex.front {
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "\(out)/front.png") as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, f, nil); CGImageDestinationFinalize(d)
    }
    let sc = DepthScene(model: m, textures: tex, zScale: Float(0.04 + strength * 0.36), pivot: m.subjectDepth)
    let r = sc.renderer()
    for (k, tx) in [-1.0, -0.5, 0, 0.5, 1].enumerated() {
        let cg = sc.snapshot(r, tilt: SIMD2(tx, 0), width: 720)!
        Exporter.writeJPEG(cg, to: URL(fileURLWithPath: "\(out)/tilt\(k).jpg"))
    }
    let vs = sc.views(count: 4, width: 1080)
    for (k, v) in vs.enumerated() { Exporter.writeJPEG(v, to: URL(fileURLWithPath: "\(out)/view\(k).jpg")) }
    try! Exporter.writeWiggle(vs, to: URL(fileURLWithPath: "\(out)/wiggle.mp4"))

default: print("unknown")
}
