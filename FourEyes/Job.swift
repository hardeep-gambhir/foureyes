import SwiftUI
import Photos
import CoreImage
import CoreImage.CIFilterBuiltins

/// One picture: being made from a capture, or reopened from the gallery. Keeps what was measured
/// so the depth slider, the look and re-pinning don't re-measure anything.
@MainActor
final class Job: ObservableObject, Identifiable {
    enum Kind { case photo, sweep }
    let id = UUID()
    let kind: Kind

    @Published var busy = true
    @Published var stage = "Reading"
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var placeholder: UIImage?
    @Published var scene: DepthScene?          // PHOTO
    @Published var frames: [UIImage] = []      // SWEEP, graded, parallax order
    @Published private var photoViews: [UIImage] = []  // PHOTO: four lens positions, left to right
    @Published var strength: Double = 0.35     // 0…1, the DEPTH slider
    @Published var style: LookStyle = .film
    @Published var marker: CGPoint?            // pivot, normalized, briefly shown after a tap
    @Published var note: String?
    @Published var savedToPhotos = false

    private(set) var dir: URL?
    private var meta: CaptureMeta?
    private var gen = 0

    // PHOTO
    private var model: DepthModel?
    private var pivot: Float = 0.5
    private var pivotPoint: CGPoint?

    // SWEEP
    private var clip: SweepClip?
    private var analysis: SweepAnalysis?
    private var aligned: AlignedViews?
    private var pick: ViewPick?
    private var rawFrames: [CIImage] = []
    private var subjectA = CGPoint.zero
    private var anchor = 0

    /// Depth slider → how far the background sits behind the subject. At the default, the
    /// background moves about 3% of the width end to end, in the range of a real multi-lens camera.
    var zScale: Float { Float(0.04 + strength * 0.36) }
    var frameRange: Double { 0.3 + 0.7 * strength }
    var ready: Bool { scene != nil || frames.count >= 2 }

    /// The four views the wiggle plays, like a four-lens camera's frames, left to right.
    var wiggleViews: [UIImage] {
        if kind == .photo { return photoViews }
        guard frames.count >= 4 else { return frames }
        // four evenly spaced views across the stretch the depth slider covers
        let n = frames.count, r = frameRange
        let lo = Double(n - 1) * (0.5 - r / 2), hi = Double(n - 1) * (0.5 + r / 2)
        return (0..<4).map { frames[Int((lo + (hi - lo) * Double($0) / 3).rounded())] }
    }
    private var viewsGen = 0

    /// Re-render the PHOTO wiggle views after anything about the scene changed.
    private func refreshViews() {
        guard let scene else { return }
        viewsGen += 1; let g = viewsGen
        Task {
            let cgs = await Task.detached(priority: .userInitiated) { scene.views(count: 4, width: 1080) }.value
            guard g == viewsGen else { return }
            photoViews = cgs.map { UIImage(cgImage: $0) }
            if let dir { Task.detached(priority: .utility) { Gallery.saveWiggle(cgs, to: dir) } }
        }
    }
    var canRepin: Bool { kind == .photo || clip != nil }

    // MARK: new pictures

    init(photo data: Data, subject: CGPoint?) {
        kind = .photo
        placeholder = UIImage(data: data).flatMap { $0.preparingThumbnail(of: CGSize(width: 900, height: 1200)) }
        Task { await buildPhoto(data, subject: subject, isNew: true) }
    }

    init(sweep url: URL, subject: CGPoint, fromCamera: Bool) {
        kind = .sweep
        Task { await buildSweep(url, subject: subject, fromCamera: fromCamera) }
    }

    /// Reopen a picture from the gallery.
    init(capture: Capture) {
        let m = Gallery.meta(capture.dir)
        kind = m?.kind == "sweep" ? .sweep : .photo
        dir = capture.dir
        meta = m
        strength = m?.strength ?? 0.35
        style = LookStyle(rawValue: m?.style ?? "") ?? .film
        placeholder = UIImage(contentsOfFile: capture.thumb.path)
        Task {
            if kind == .photo, let data = try? Data(contentsOf: capture.dir.appendingPathComponent("source.dat")) {
                let p = m?.pivot.map { CGPoint(x: $0[0], y: $0[1]) }
                await buildPhoto(data, subject: nil, pivotInPicture: p, isNew: false)
            } else if kind == .sweep {
                await loadFrames(capture.dir, count: m?.frameCount ?? 0)
            } else { error = "This picture couldn't be opened."; busy = false }
        }
    }

    // MARK: PHOTO

    private func buildPhoto(_ data: Data, subject: CGPoint?, pivotInPicture: CGPoint? = nil, isNew: Bool) async {
        stage = "Reading depth"
        let built: DepthModel? = await Task.detached(priority: .userInitiated) { DepthBuilder.build(data: data) }.value
        guard let m = built else { error = "Couldn't read that photo."; busy = false; return }
        model = m
        let pt = pivotInPicture ?? subject.map { m.pointFromPhoto($0) }
        pivotPoint = pt
        pivot = pt.map { m.depthAt($0) } ?? m.subjectDepth
        if m.source == .estimated { note = "No depth in this photo, so the 3D is a guess from the subject's outline." }
        let tex = await grade(m, style)
        scene = DepthScene(model: m, textures: tex, zScale: zScale, pivot: pivot)
        refreshViews()
        busy = false
        if isNew {
            let d = Gallery.newDir()
            dir = d
            try? data.write(to: d.appendingPathComponent("source.dat"))
            meta = CaptureMeta(kind: "photo", created: Date(), strength: strength, style: style.rawValue, pivot: nil, frameCount: nil)
        }
        persist(thumb: tex.full)
    }

    private func grade(_ m: DepthModel, _ style: LookStyle) async -> DepthTextures {
        await Task.detached(priority: .userInitiated) {
            DepthBuilder.textures(m, graded: FilmLook.apply([m.color], style: style)[0])
        }.value
    }

    // MARK: SWEEP

    private func buildSweep(_ url: URL, subject: CGPoint, fromCamera: Bool) async {
        do {
            stage = "Reading frames"
            let clip = try await SweepLoader.load(url: url, maxSeconds: fromCamera ? 2.0 : 4.0)
            self.clip = clip
            let n = clip.analysis.count
            placeholder = UIImage(cgImage: clip.analysis[n / 2])
            stage = "Measuring parallax"
            // a tap in the viewfinder happens before the slide starts, so it marks the first frame
            anchor = fromCamera ? 0 : n / 2
            subjectA = CGPoint(x: subject.x * clip.aSize.width, y: subject.y * clip.aSize.height)
            let p0 = subjectA, anc = anchor
            let an = try await Task.detached(priority: .userInitiated) {
                try Analyzer.analyze(clip, subject: p0, anchor: anc) { p in Task { @MainActor in self.progress = p } }
            }.value
            analysis = an
            let avail = (an.parallax.max() ?? 0) - (an.parallax.min() ?? 0)
            if avail < 0.008 {
                error = "Not enough sideways movement. Slide the phone across, don't turn it."
                busy = false
                return
            }
            stage = "Lining up"
            await realign(retrack: false)
            if dir == nil {
                dir = Gallery.newDir()
                meta = CaptureMeta(kind: "sweep", created: Date(), strength: strength, style: style.rawValue, pivot: nil, frameCount: nil)
            }
            saveFrames()
        } catch {
            self.error = error.localizedDescription
            busy = false
        }
    }

    private func realign(retrack: Bool) async {
        guard let clip, var an = analysis else { return }
        busy = true
        gen += 1; let g = gen
        let subj = subjectA, anc = anchor, style = self.style
        let result = await Task.detached(priority: .userInitiated) { () -> (SweepAnalysis, ViewPick, AlignedViews, [CGImage]) in
            if retrack { Analyzer.retrack(&an, clip: clip, subject: subj, anchor: anc) }
            let avail = (an.parallax.max() ?? 0) - (an.parallax.min() ?? 0)
            // take a generous stretch once; the slider then chooses how much of it a tilt covers
            let pk = Picker.pick(an, strength: min(0.10, avail * 0.95), count: 16, anchor: anc, frameSize: clip.aSize)
            let al = Aligner.align(clip, an, pk)
            let cg = Exporter.renderCG(FilmLook.apply(al.images, style: style, ref: al.ref))
            return (an, pk, al, cg)
        }.value
        guard g == gen else { return }
        analysis = result.0; pick = result.1; aligned = result.2
        rawFrames = result.2.images
        frames = result.3.map { UIImage(cgImage: $0) }
        pivotPoint = CGPoint(x: result.2.pivotInOutput.x / result.2.size.width, y: result.2.pivotInOutput.y / result.2.size.height)
        note = result.1.maxAvailable < 0.03 ? "Small swing in this one. Slide further next time for more depth." : nil
        busy = false
    }

    private func loadFrames(_ dir: URL, count: Int) async {
        let style = self.style
        let loaded: [CIImage] = (0..<count).compactMap { CIImage(contentsOf: dir.appendingPathComponent(String(format: "f%02d.jpg", $0))) }
        guard loaded.count >= 2 else { error = "This picture couldn't be opened."; busy = false; return }
        rawFrames = loaded
        let cg = await Task.detached(priority: .userInitiated) { Exporter.renderCG(FilmLook.apply(loaded, style: style)) }.value
        frames = cg.map { UIImage(cgImage: $0) }
        busy = false
    }

    private func saveFrames() {
        guard let dir else { return }
        let raw = rawFrames
        Task.detached(priority: .utility) {
            let cgs = Exporter.renderCG(raw)
            for (k, c) in cgs.enumerated() { Exporter.writeJPEG(c, to: dir.appendingPathComponent(String(format: "f%02d.jpg", k)), quality: 0.93) }
        }
        meta?.frameCount = raw.count
        persist(thumb: frames.isEmpty ? nil : frames[frames.count / 2].cgImage)
        let w = wiggleViews.compactMap(\.cgImage)
        Task.detached(priority: .utility) { Gallery.saveWiggle(w, to: dir) }
    }

    // MARK: edits

    func setStrength(_ s: Double) {
        strength = s
        scene?.set(zScale: zScale, pivot: pivot)
        refreshViews()
        persist(thumb: nil)
    }

    func setStyle(_ s: LookStyle) {
        guard s != style else { return }
        style = s
        gen += 1; let g = gen
        Task {
            if let m = model {
                let tex = await grade(m, s)
                guard g == gen else { return }
                scene?.set(textures: tex)
                refreshViews()
                persist(thumb: tex.full)
            } else if !rawFrames.isEmpty {
                let raw = rawFrames, ref = aligned?.ref
                let cg = await Task.detached(priority: .userInitiated) { Exporter.renderCG(FilmLook.apply(raw, style: s, ref: ref)) }.value
                guard g == gen else { return }
                frames = cg.map { UIImage(cgImage: $0) }
                persist(thumb: cg[cg.count / 2])
                if let dir { let w = wiggleViews.compactMap(\.cgImage); Task.detached(priority: .utility) { Gallery.saveWiggle(w, to: dir) } }
            }
        }
    }

    /// Tap on the picture: make that point the one that stays still.
    func repin(_ n: CGPoint) {
        marker = n
        switch kind {
        case .photo:
            guard let m = model else { return }
            pivotPoint = n
            pivot = m.depthAt(n)
            scene?.set(zScale: zScale, pivot: pivot)
            refreshViews()
            persist(thumb: nil)
        case .sweep:
            guard let clip, let al = aligned, let pick else { return }
            let src = al.sourcePoint(forOutput: CGPoint(x: n.x * al.size.width, y: n.y * al.size.height), frameHeight: clip.fullSize.height)
            subjectA = CGPoint(x: src.x / clip.fullScale, y: src.y / clip.fullScale)
            anchor = pick.indices[al.ref]
            Task { await realign(retrack: true); saveFrames() }
        }
    }

    private func persist(thumb: CGImage?) {
        guard let dir, var m = meta else { return }
        m.strength = strength; m.style = style.rawValue
        m.pivot = pivotPoint.map { [Double($0.x), Double($0.y)] }
        meta = m
        Gallery.save(m, to: dir)
        if let thumb { Gallery.saveThumb(thumb, to: dir) }
    }

    // MARK: sharing

    /// The picture as a wiggle video in the reference camera's format, for sharing.
    func swayVideo() async -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FourEyes-\(Int(Date().timeIntervalSince1970)).mp4")
        let cgs = wiggleViews.compactMap(\.cgImage)
        guard cgs.count >= 2 else { return nil }
        return await Task.detached { (try? Exporter.writeWiggle(cgs, to: url)) != nil ? url : nil }.value
    }

    func saveVideoToPhotos() async {
        guard let url = await swayVideo() else { error = "Couldn't make the video."; return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { note = "Allow Photos access in Settings to save."; return }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url) }
            savedToPhotos = true
        } catch { note = "Couldn't save: \(error.localizedDescription)" }
    }
}
