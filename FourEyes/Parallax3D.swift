// Parallax3D: the picture as something you hold. Tilting the phone moves a virtual camera on a
// small arc around the subject, so the subject stays put while the background slides one way
// and anything in front of the subject slides the other, the way a hologram card behaves.
//
// PHOTO pictures are a DepthScene (DepthScene.swift).
// SWEEP pictures are real views from the slide; tilting steps through them.

import SwiftUI
import SceneKit
import CoreMotion
import AVFoundation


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
            // step between real views, the way the camera's lenses do; blending two views
            // would put a double outline on everything that isn't the subject
            let i = min(frames.count - 1, max(0, Int((pos * Double(frames.count - 1)).rounded())))
            Image(uiImage: frames[i]).resizable().scaledToFill()
        }
    }
}

// MARK: - Wiggle

/// Four views played like the reference camera's videos: each held 0.1 s, forward and back
/// (1-2-3-4-3-2-1-2…), hard cuts. The subject stays put; everything else rocks around it.
struct WiggleView: View {
    let views: [UIImage]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
            let order = Exporter.wiggleOrder(views.count)
            let k = Int((ctx.date.timeIntervalSinceReferenceDate * 10).rounded(.down)) % order.count
            Image(uiImage: views[order[k]]).resizable().scaledToFill()
        }
    }
}
