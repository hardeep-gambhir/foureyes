// Parallax3D: the picture as something you hold. Tilting the phone moves a virtual camera on a
// small arc around the subject, so the subject stays put while the background slides one way
// and anything in front of the subject slides the other, the way a hologram card behaves.
//
// PHOTO pictures are a mesh displaced by the depth grid, with the pivot depth at z = 0.
// SWEEP pictures are real views from the slide; tilting crossfades through them.

import SwiftUI
import SceneKit
import CoreMotion
import AVFoundation

#if canImport(UIKit)
typealias NSColorOrUIColor = UIColor
#else
typealias NSColorOrUIColor = NSColor
#endif

// MARK: - Tilt

/// Phone tilt, smoothed, as -1…1 on each axis. The neutral position follows how you hold the
/// phone over a few seconds, so it works lying in bed as well as standing. A drag on the picture
/// overrides it (and is the only input in the simulator).
final class Tilt {
    static let shared = Tilt()
    private let mm = CMMotionManager()
    private let lock = NSLock()
    private var base: SIMD2<Double>?
    private var raw = SIMD2<Double>(0, 0)
    private var value = SIMD2<Double>(0, 0)
    private var users = 0
    var drag: SIMD2<Double>? {
        get { lock.lock(); defer { lock.unlock() }; return _drag }
        set { lock.lock(); _drag = newValue; lock.unlock() }
    }
    private var _drag: SIMD2<Double>?

    func start() {
        users += 1
        guard users == 1, mm.isDeviceMotionAvailable else { return }
        mm.deviceMotionUpdateInterval = 1.0 / 60
        mm.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let g = m?.gravity else { return }
            let roll = asin(max(-1, min(1, g.x)))
            let pitch = atan2(-g.z, -g.y)
            let a = SIMD2(roll, pitch)
            self.lock.lock()
            if self.base == nil { self.base = a }
            self.base! += (a - self.base!) * 0.005
            self.raw = (a - self.base!) / 0.26   // ~15° of tilt is the full swing
            self.lock.unlock()
        }
    }

    func stop() {
        users = max(0, users - 1)
        if users == 0 { mm.stopDeviceMotionUpdates(); lock.lock(); base = nil; raw = .zero; lock.unlock() }
    }

    /// Advance the smoothing one display frame and return the current tilt.
    func step() -> SIMD2<Double> {
        lock.lock(); defer { lock.unlock() }
        let target = _drag ?? SIMD2(max(-1, min(1, raw.x)), max(-1, min(1, raw.y)))
        value += (target - value) * 0.16
        return value
    }
}

// MARK: - Depth scene

final class DepthScene {
    let scene = SCNScene()
    let camera = SCNNode()
    private let front = SCNNode()
    private let backLayer = SCNNode()
    private let backdrop = SCNNode()
    let model: DepthModel
    static let aspect: Float = 0.8
    static let distance: Float = 3
    static let zoom: Float = 1.12
    private(set) var zScale: Float = 0.6
    private(set) var pivot: Float = 0.5
    private var tex: DepthTextures

    init(model: DepthModel, textures: DepthTextures, zScale: Float, pivot: Float) {
        self.model = model; self.tex = textures
        self.zScale = zScale; self.pivot = pivot
        let cam = SCNCamera()
        cam.projectionDirection = .vertical
        cam.fieldOfView = CGFloat(2 * atan(0.5 / Self.distance) * 180 / .pi / Self.zoom)
        cam.zNear = 0.1; cam.zFar = 20
        camera.camera = cam
        camera.position = SCNVector3(0, 0, Self.distance)
        scene.rootNode.addChildNode(camera)
        for n in [backdrop, backLayer, front] { scene.rootNode.addChildNode(n) }
        backdrop.renderingOrder = 0; backLayer.renderingOrder = 1; front.renderingOrder = 2
        scene.background.contents = NSColorOrUIColor.black
        rebuild()
    }

    func set(textures t: DepthTextures) {
        tex = t
        front.geometry?.firstMaterial?.diffuse.contents = t.front
        backLayer.geometry?.firstMaterial?.diffuse.contents = t.back
        backdrop.geometry?.firstMaterial?.diffuse.contents = t.backdrop
    }

    func set(zScale z: Float, pivot p: Float) {
        guard z != zScale || p != pivot else { return }
        zScale = z; pivot = p
        rebuild()
    }

    private static func material(_ img: CGImage, transparent: Bool = false) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = img
        m.diffuse.mipFilter = .linear
        m.diffuse.minificationFilter = .linear
        m.diffuse.magnificationFilter = .linear
        m.diffuse.wrapS = .clamp; m.diffuse.wrapT = .clamp
        m.isDoubleSided = true
        if transparent { m.blendMode = .alpha; m.transparencyMode = .aOne; m.writesToDepthBuffer = false }
        return m
    }

    private func surface(_ d: [Float], _ img: CGImage, transparent: Bool) -> SCNGeometry {
        let gw = model.gw, gh = model.gh, a = Self.aspect
        var pos = [SCNVector3](), uv = [CGPoint]()
        pos.reserveCapacity(gw * gh); uv.reserveCapacity(gw * gh)
        for j in 0..<gh {
            let v = Float(j) / Float(gh - 1)
            for i in 0..<gw {
                let u = Float(i) / Float(gw - 1)
                pos.append(SCNVector3((u - 0.5) * a, 0.5 - v, (d[j * gw + i] - pivot) * zScale))
                uv.append(CGPoint(x: CGFloat(u), y: CGFloat(v)))
            }
        }
        var idx = [Int32]()
        idx.reserveCapacity((gw - 1) * (gh - 1) * 6)
        for j in 0..<(gh - 1) {
            for i in 0..<(gw - 1) {
                let k = j * gw + i
                let a0 = Int32(k), a1 = Int32(k + 1), b0 = Int32(k + gw), b1 = Int32(k + gw + 1)
                idx += [a0, b0, a1, a1, b0, b1]
            }
        }
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: pos), SCNGeometrySource(textureCoordinates: uv)],
                            elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
        g.materials = [Self.material(img, transparent: transparent)]
        return g
    }

    private func rebuild() {
        backLayer.geometry = surface(model.backDepth.isEmpty ? model.depth : model.backDepth, tex.back, transparent: false)
        front.geometry = surface(model.depth, tex.front, transparent: true)
        // backdrop: the picture, blurred, just behind the farthest point, big enough to cover the frame
        let zb = (0 - pivot) * zScale - 0.05
        let grow = CGFloat((Self.distance - zb) / Self.distance) * 1.3
        let plane = SCNPlane(width: CGFloat(Self.aspect) * grow, height: grow)
        plane.materials = [Self.material(tex.backdrop)]
        backdrop.geometry = plane
        backdrop.position = SCNVector3(0, 0, zb)
    }

    /// Tilt -1…1 → camera on a small arc around the pivot.
    func setTilt(_ t: SIMD2<Double>) {
        let amp: Float = 0.28
        camera.position = SCNVector3(Float(t.x) * amp, -Float(t.y) * amp * 0.6, Self.distance)
        camera.look(at: SCNVector3(0, 0, 0))
    }

    /// A gentle sway video of this picture, for sharing.
    func writeSway(to url: URL, width: Int = 1080, seconds: Double = 4) throws {
        let copy = DepthScene(model: model, textures: tex, zScale: zScale, pivot: pivot)
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = copy.scene
        r.pointOfView = copy.camera
        let h = Int((Double(width) / Double(Self.aspect)).rounded())
        let fps: Int32 = 30, total = Int(seconds * Double(fps))
        try Exporter.writeVideo(to: url, width: width, height: h, fps: fps, total: total) { f, pb in
            let s = Exporter.swing(f, of: total)
            copy.setTilt(SIMD2(s, 0.25 * sin(Double(f) / Double(total) * 4 * .pi)))
            let img = r.snapshot(atTime: Double(f) / Double(fps), with: CGSize(width: width, height: h), antialiasingMode: .multisampling4X)
            guard let cg = img.cgImage else { return }
            CVPixelBufferLockBaseAddress(pb, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: h, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.interpolationQuality = .high
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: h))
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
        }
    }
}

struct DepthSceneView: UIViewRepresentable {
    let scene: DepthScene

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        #if targetEnvironment(simulator)
        v.antialiasingMode = .none
        #else
        v.antialiasingMode = .multisampling4X
        #endif
        v.preferredFramesPerSecond = 60
        v.rendersContinuously = true
        v.isPlaying = true
        v.delegate = context.coordinator
        v.scene = scene.scene
        v.pointOfView = scene.camera
        context.coordinator.scene = scene
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        if v.scene !== scene.scene { v.scene = scene.scene; v.pointOfView = scene.camera }
        context.coordinator.scene = scene
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, SCNSceneRendererDelegate {
        var scene: DepthScene?
        func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
            scene?.setTilt(Tilt.shared.step())
        }
    }
}

// MARK: - Sweep frames

/// Real views from a sweep, in parallax order. Tilt picks the position along them.
struct FramesTiltView: View {
    let frames: [UIImage]
    /// how much of the sweep the full tilt covers, 0…1
    let range: Double

    var body: some View {
        TimelineView(.animation) { _ in
            let t = Tilt.shared.step()
            let pos = min(1, max(0, 0.5 + t.x * range / 2))
            let x = pos * Double(frames.count - 1)
            let i = min(frames.count - 2, max(0, Int(x)))
            let fr = x - Double(i)
            ZStack {
                Image(uiImage: frames[i]).resizable().scaledToFill()
                Image(uiImage: frames[i + 1]).resizable().scaledToFill().opacity(fr)
            }
        }
    }
}
