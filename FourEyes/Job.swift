import SwiftUI
import Photos
import CoreImage

/// One wigglegram being made: holds the analysed sweep (or depth photo) so the strength slider,
/// re-pinning and look changes re-render without re-measuring anything.
@MainActor
final class Job: ObservableObject {
    enum Source {
        case sweep(SweepClip, SweepAnalysis)
        case depth(DepthWiggle.Prepared)
    }

    @Published var views: [UIImage] = []
    @Published var busy = true
    @Published var stage = "Reading frames"
    @Published var progress: Double = 0
    @Published var error: String?
    @Published var hint: String?
    @Published var strength: Double
    @Published var style: LookStyle = .film
    @Published var pivot: CGPoint?          // normalized in output frame, for the marker
    @Published var saved = false

    private(set) var source: Source?
    private var pick: ViewPick?
    private var aligned: AlignedViews?
    private var subjectA: CGPoint = .zero   // sweep: analysis px in frame `anchor`
    private var anchor: Int = 0
    private var subjectOut = CGPoint(x: 0.5, y: 0.5)  // depth: normalized output
    private var generation = 0
    private var rendered: [CGImage] = []
    let isSweep: Bool
    private let seed = UInt64.random(in: 1...UInt64.max / 2)

    static let sweepRange = 0.015...0.14
    static let depthRange = 0.01...0.16

    init(sweep url: URL, subject: CGPoint, anchorAtStart: Bool) {
        isSweep = true
        strength = 0.06
        Task { await loadSweep(url, subject, anchorAtStart) }
    }

    init(photo data: Data, subject: CGPoint) {
        isSweep = false
        strength = 0.07
        Task { await loadDepth(data, subject) }
    }

    private func loadSweep(_ url: URL, _ subject: CGPoint, _ anchorAtStart: Bool) async {
        do {
            stage = "Reading frames"
            let clip = try await SweepLoader.load(url: url, maxSeconds: anchorAtStart ? 2.0 : 4.0)
            stage = "Measuring parallax"
            let n = clip.analysis.count
            let anc = anchorAtStart ? 0 : n / 2
            let p0 = CGPoint(x: subject.x * clip.aSize.width, y: subject.y * clip.aSize.height)
            let an = try await Task.detached(priority: .userInitiated) {
                try Analyzer.analyze(clip, subject: p0, anchor: anc) { p in
                    Task { @MainActor in self.progress = p }
                }
            }.value
            source = .sweep(clip, an)
            subjectA = p0; anchor = anc
            let avail = (an.parallax.max() ?? 0) - (an.parallax.min() ?? 0)
            if avail < 0.008 {
                error = "Not enough sideways movement. Slide the phone across, don't turn it."
                busy = false
                return
            }
            stage = "Lining up"
            await render(repick: true)
        } catch {
            self.error = error.localizedDescription
            busy = false
        }
    }

    private func loadDepth(_ data: Data, _ subject: CGPoint) async {
        stage = "Reading depth"
        let prep: DepthWiggle.Prepared? = await Task.detached(priority: .userInitiated) {
            DepthWiggle.load(data: data).map { DepthWiggle.prepare($0) }
        }.value
        guard let prep else {
            error = "This photo has no depth data. Use a Portrait photo, or shoot a sweep."
            busy = false
            return
        }
        source = .depth(prep)
        subjectOut = DepthWiggle.outputPoint(prep, fromPhotoNormalized: subject)
        stage = "Building views"
        await render(repick: false)
    }

    func setStrength(_ s: Double) { strength = s; Task { await render(repick: true) } }
    func setStyle(_ s: LookStyle) { style = s; Task { await render(repick: false, regradeOnly: true) } }

    /// Tap on the result: make that point the still centre.
    func repin(_ n: CGPoint) {
        guard let source else { return }
        switch source {
        case .sweep(let clip, _):
            guard let al = aligned, let pick else { return }
            let mid = al.midPoint(forOutput: CGPoint(x: n.x * al.size.width, y: n.y * al.size.height), midHeight: clip.midSize.height)
            subjectA = CGPoint(x: mid.x / clip.midScale, y: mid.y / clip.midScale)
            anchor = pick.indices[1]
        case .depth:
            subjectOut = n
        }
        pivot = n
        Task { await render(repick: true, retrack: true) }
    }

    private var lastAligned: [CIImage] = []

    private func render(repick: Bool, retrack: Bool = false, regradeOnly: Bool = false) async {
        guard let source else { return }
        generation += 1
        let gen = generation
        busy = true
        let strength = self.strength, style = self.style, seed = self.seed
        switch source {
        case .sweep(let clip, var an):
            let subj = subjectA, anc = anchor
            let prevAligned = self.lastAligned
            let result = await Task.detached(priority: .userInitiated) { () -> (SweepAnalysis, ViewPick, AlignedViews?, [CIImage], [CGImage]) in
                if regradeOnly, !prevAligned.isEmpty {
                    let cg = Exporter.renderCG(FilmLook.apply(prevAligned, style: style, seed: seed))
                    return (an, ViewPick(indices: [], achieved: 0, maxAvailable: 0), nil, prevAligned, cg)
                }
                if retrack { Analyzer.retrack(&an, clip: clip, subject: subj, anchor: anc) }
                let pk = Picker.pick(an, strength: strength, anchor: anc, frameSize: clip.aSize)
                let al = Aligner.align(clip, an, pk)
                let cg = Exporter.renderCG(FilmLook.apply(al.images, style: style, seed: seed))
                return (an, pk, al, al.images, cg)
            }.value
            guard gen == generation else { return }
            if !regradeOnly {
                self.source = .sweep(clip, result.0)
                pick = result.1; aligned = result.2
                if let al = result.2 { pivot = CGPoint(x: al.pivotInOutput.x / al.size.width, y: al.pivotInOutput.y / al.size.height) }
                hint = result.1.maxAvailable < strength * 0.9 ? "That's all the depth in this sweep. Slide further next time for more." : nil
            }
            self.lastAligned = result.3
            publish(result.4)
        case .depth(let prep):
            let subj = subjectOut
            let cg = await Task.detached(priority: .userInitiated) {
                Exporter.renderCG(FilmLook.apply(DepthWiggle.views(prep, subject: subj, strength: strength), style: style, seed: seed))
            }.value
            guard gen == generation else { return }
            pivot = subj
            publish(cg)
        }
    }

    private func publish(_ cg: [CGImage]) {
        rendered = cg
        views = cg.map { UIImage(cgImage: $0) }
        busy = false
        saved = false
    }

    func exportMP4() async -> URL? {
        guard rendered.count == 4 else { return nil }
        let frames = rendered
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FourEyes-\(Int(Date().timeIntervalSince1970)).mp4")
        return await Task.detached { (try? Exporter.writeMP4(frames, to: url)) != nil ? url : nil }.value
    }

    func exportGIF() async -> URL? {
        guard rendered.count == 4 else { return nil }
        let frames = rendered
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FourEyes-\(Int(Date().timeIntervalSince1970)).gif")
        return await Task.detached { (try? Exporter.writeGIF(frames, to: url)) != nil ? url : nil }.value
    }

    func save() async {
        guard let url = await exportMP4() else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { error = "Allow Photos access in Settings to save."; return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            saved = true
        } catch { self.error = "Couldn't save: \(error.localizedDescription)" }
    }
}
