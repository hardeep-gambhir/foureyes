// DepthScene: a PHOTO picture as a small 3D scene, built like a view through a window.
//
// Three layers, back to front:
//  - a blurred copy of the picture far behind, only ever seen at the frame edges;
//  - the background: the picture with the subject painted out, on a surface shaped by depth;
//  - the subject: a flat cut-out at the pivot depth, with a full-resolution matte for its edge.
//
// Tilting slides the camera sideways while its view stays locked on the picture frame at the
// pivot depth (an off-axis projection, like a window you look through at an angle). So
// whatever is at the pivot depth stays exactly where it is, pixel for pixel, and everything
// behind it slides the other way. Nothing at the subject's outline can stretch.

import Foundation
import SceneKit
import CoreImage

#if canImport(UIKit)
import UIKit
typealias NSColorOrUIColor = UIColor
#else
import AppKit
typealias NSColorOrUIColor = NSColor
#endif

final class DepthScene {
    let scene = SCNScene()
    let camera = SCNNode()
    private let front = SCNNode()
    private let backLayer = SCNNode()
    private let backdrop = SCNNode()
    let model: DepthModel
    static let aspect: Float = 0.8
    static let distance: Float = 3
    /// how far past the frame the background is drawn, so tilting never shows its edge
    static let zoom: Float = 1.05
    /// camera travel at full tilt
    static let travel: Float = 0.3
    private(set) var zScale: Float = 0.2
    private(set) var pivot: Float = 0.5
    private var tex: DepthTextures

    init(model: DepthModel, textures: DepthTextures, zScale: Float, pivot: Float) {
        self.model = model; self.tex = textures
        self.zScale = zScale; self.pivot = pivot
        let cam = SCNCamera()
        cam.zNear = 0.1; cam.zFar = 20
        camera.camera = cam
        scene.rootNode.addChildNode(camera)
        for n in [backdrop, backLayer, front] { scene.rootNode.addChildNode(n) }
        backdrop.renderingOrder = 0; backLayer.renderingOrder = 1; front.renderingOrder = 2
        scene.background.contents = NSColorOrUIColor.black
        rebuild()
        setTilt(.zero)
    }

    func set(textures t: DepthTextures) {
        let hadFront = tex.front != nil
        tex = t
        if hadFront != (t.front != nil) { rebuild(); return }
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
        if transparent { m.blendMode = .alpha; m.writesToDepthBuffer = false; m.readsFromDepthBuffer = false }
        return m
    }

    /// The background surface. It is drawn a little larger than the frame (edges extended
    /// outward at their own depth) so tilting never uncovers its border.
    private func surface(_ d: [Float], _ img: CGImage) -> SCNGeometry {
        let gw = model.gw, gh = model.gh, a = Self.aspect
        let pad: Float = 0.06
        var pos = [SCNVector3](), uv = [CGPoint]()
        pos.reserveCapacity(gw * gh); uv.reserveCapacity(gw * gh)
        for j in 0..<gh {
            let v = Float(j) / Float(gh - 1)
            let vy = v == 0 ? -pad : (j == gh - 1 ? 1 + pad : v)
            for i in 0..<gw {
                let u = Float(i) / Float(gw - 1)
                let ux = i == 0 ? -pad : (i == gw - 1 ? 1 + pad : u)
                pos.append(SCNVector3((ux - 0.5) * a, 0.5 - vy, (d[j * gw + i] - pivot) * zScale))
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
        g.materials = [Self.material(img)]
        return g
    }

    private func rebuild() {
        backLayer.geometry = surface(model.backDepth.isEmpty ? model.depth : model.backDepth, tex.back)
        if let f = tex.front {
            // the subject: flat, the picture's exact size, at its own depth
            let z = (model.subjectDepth - pivot) * zScale
            let k = CGFloat((Self.distance - z) / Self.distance)   // same size on screen at any depth
            let plane = SCNPlane(width: CGFloat(Self.aspect) * k, height: k)
            plane.materials = [Self.material(f, transparent: true)]
            front.geometry = plane
            front.position = SCNVector3(0, 0, z)
        } else {
            front.geometry = nil
        }
        let zb = (0 - pivot) * zScale - 0.05
        let grow = CGFloat((Self.distance - zb) / Self.distance) * 1.3
        let plane = SCNPlane(width: CGFloat(Self.aspect) * grow, height: grow)
        plane.materials = [Self.material(tex.backdrop)]
        backdrop.geometry = plane
        backdrop.position = SCNVector3(0, 0, zb)
    }

    /// Tilt -1…1. The camera moves in its own plane and keeps framing the window at z = 0.
    func setTilt(_ t: SIMD2<Double>) {
        let cx = Float(t.x) * Self.travel, cy = -Float(t.y) * Self.travel * 0.6
        let D = Self.distance
        camera.position = SCNVector3(cx, cy, D)
        guard let cam = camera.camera else { return }
        let n = Float(cam.zNear), f = Float(cam.zFar)
        let hw = Self.aspect / 2 / Self.zoom, hh = 0.5 / Self.zoom
        let l = (-hw - cx) * n / D, r = (hw - cx) * n / D
        let b = (-hh - cy) * n / D, tp = (hh - cy) * n / D
        var m = SCNMatrix4()
        m.m11 = SCNFloat(2 * n / (r - l))
        m.m22 = SCNFloat(2 * n / (tp - b))
        m.m31 = SCNFloat((r + l) / (r - l))
        m.m32 = SCNFloat((tp + b) / (tp - b))
        m.m33 = SCNFloat(-(f + n) / (f - n))
        m.m34 = -1
        m.m43 = SCNFloat(-2 * f * n / (f - n))
        cam.projectionTransform = m
    }

    /// One frame at a given tilt, for videos and tests.
    func snapshot(_ r: SCNRenderer, tilt: SIMD2<Double>, width: Int) -> CGImage? {
        setTilt(tilt)
        let h = Int((Double(width) / Double(Self.aspect)).rounded())
        let img = r.snapshot(atTime: 0, with: CGSize(width: width, height: h), antialiasingMode: .multisampling4X)
        #if canImport(UIKit)
        return img.cgImage
        #else
        return img.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    func renderer() -> SCNRenderer {
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = scene
        r.pointOfView = camera
        return r
    }

    /// A gentle sway video of this picture, for sharing.
    func writeSway(to url: URL, width: Int = 1080, seconds: Double = 4) throws {
        let copy = DepthScene(model: model, textures: tex, zScale: zScale, pivot: pivot)
        let r = copy.renderer()
        let h = Int((Double(width) / Double(Self.aspect)).rounded())
        let fps: Int32 = 30, total = Int(seconds * Double(fps))
        try Exporter.writeVideo(to: url, width: width, height: h, fps: fps, total: total) { f, pb in
            let s = Exporter.swing(f, of: total)
            guard let cg = copy.snapshot(r, tilt: SIMD2(s, 0.25 * sin(Double(f) / Double(total) * 4 * .pi)), width: width) else { return }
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
