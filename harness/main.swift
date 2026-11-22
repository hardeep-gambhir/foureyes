// Mac harness for the wiggle engine. Same source files as the app.
//   harness calibrate <image>
//   harness synth <bgImage> <fgImage> <out.mp4>      fake sweep: far bg, near fg card, hand roll + shake
//   harness run <video> <outDir> [subjX subjY] [strength] [start] [style]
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
    let url = URL(fileURLWithPath: args[2]); let out = args[3]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let sx = args.count > 5 ? Double(args[4])! : 0.5, sy = args.count > 5 ? Double(args[5])! : 0.5
    let strength = args.count > 6 ? Double(args[6])! : 0.06
    let start = args.count > 7 ? Double(args[7])! : 0
    let style = args.count > 8 ? LookStyle(rawValue: args[8].uppercased()) ?? .film : .film
    let t0 = Date()
    let sem = DispatchSemaphore(value: 0)
    var clipOpt: SweepClip?
    Task { clipOpt = try? await SweepLoader.load(url: url, start: start, maxSeconds: 2.0); sem.signal() }
    sem.wait()
    guard let clip = clipOpt else { print("load failed"); exit(1) }
    print("frames \(clip.frames.count) mid \(clip.midSize) a \(clip.aSize)  load \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
    let p0 = CGPoint(x: sx * clip.aSize.width, y: sy * clip.aSize.height)
    let t1 = Date()
    let an = try! Analyzer.analyze(clip, subject: p0)
    print("analyze \(String(format: "%.2f", Date().timeIntervalSince(t1)))s")
    print("parallax:", an.parallax.map { String(format: "%.3f", $0) }.joined(separator: " "))
    print("roll(deg):", an.roll.map { String(format: "%.2f", $0 * 180 / .pi) }.joined(separator: " "))
    let pick = Picker.pick(an, strength: strength, anchor: clip.frames.count / 2, frameSize: clip.aSize)
    print("pick \(pick.indices) achieved \(String(format: "%.3f", pick.achieved)) max \(String(format: "%.3f", pick.maxAvailable))")
    let t2 = Date()
    let al = Aligner.align(clip, an, pick)
    let graded = FilmLook.apply(al.images, style: style)
    let cgs = Exporter.renderCG(graded)
    print("subject in view1 (normalized):", an.subject[pick.indices[1]].x / clip.aSize.width, an.subject[pick.indices[1]].y / clip.aSize.height)
    print("align+render \(String(format: "%.2f", Date().timeIntervalSince(t2)))s  pivot \(al.pivotInOutput)")
    for (k, c) in cgs.enumerated() { write(CIImage(cgImage: c), "\(out)/view\(k).jpg") }
    for (k, c) in Exporter.renderCG(al.images).enumerated() { write(CIImage(cgImage: c), "\(out)/raw\(k).jpg") }
    try! Exporter.writeMP4(cgs, to: URL(fileURLWithPath: "\(out)/wiggle.mp4"))
    try! Exporter.writeGIF(cgs, to: URL(fileURLWithPath: "\(out)/wiggle.gif"))
    print("wrote \(out)")

case "stability":
    // flow from raw1 to the others, around the pivot (passed as normalized x y)
    let out = args[2]; let px = Double(args[3])!, py = Double(args[4])!
    let r = (0..<4).map { load("\(out)/raw\($0).jpg") }
    for k in [0, 2, 3] {
        let f = try! Flow.compute(r[1], r[k])
        let p = CGPoint(x: px * Double(r[1].width), y: py * Double(r[1].height))
        let (mx, my) = Analyzer.windowMedian(f, p, CGFloat(r[1].width) * 0.04)
        print("view\(k) vs view1 at pivot: (\(String(format: "%.2f", mx)), \(String(format: "%.2f", my))) px of \(r[1].width)")
    }
case "depth":
    let data = try! Data(contentsOf: URL(fileURLWithPath: args[2])); let out = args[3]
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let sx = Double(args[4])!, sy = Double(args[5])!, strength = Double(args[6])!
    let t0 = Date()
    let shot = DepthWiggle.load(data: data)!
    print("photo \(shot.photo.extent) disparity \(shot.disparity.extent)")
    let prep = DepthWiggle.prepare(shot)
    let v = DepthWiggle.views(prep, subject: CGPoint(x: sx, y: sy), strength: strength)
    let cgs = Exporter.renderCG(FilmLook.apply(v, style: .film))
    print("depth views \(String(format: "%.2f", Date().timeIntervalSince(t0)))s size \(cgs[0].width)x\(cgs[0].height)")
    for (k, c) in cgs.enumerated() { write(CIImage(cgImage: c), "\(out)/view\(k).jpg") }
    var dm = prep.d.map { UInt8($0 * 255) }
    let dimg = CIImage(bitmapData: Data(dm), bytesPerRow: prep.w, size: CGSize(width: prep.w, height: prep.h), format: .L8, colorSpace: nil)
    _ = dm.count; dm = []
    write(dimg, "\(out)/depth.jpg")
    try! Exporter.writeMP4(cgs, to: URL(fileURLWithPath: "\(out)/wiggle.mp4"))
    try! Exporter.writeGIF(cgs, to: URL(fileURLWithPath: "\(out)/wiggle.gif"))

default: print("unknown")
}
