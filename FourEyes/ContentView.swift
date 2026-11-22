import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum Palette {
    static let ink = Color(red: 0.035, green: 0.035, blue: 0.035)
    static let paper = Color(red: 0.93, green: 0.90, blue: 0.84)
    static let dim = Color(red: 0.93, green: 0.90, blue: 0.84).opacity(0.45)
    static let amber = Color(red: 0.95, green: 0.68, blue: 0.24)
}

extension Font {
    static func label(_ size: CGFloat = 12) -> Font { .system(size: size, weight: .semibold, design: .monospaced) }
}

struct Movie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: dst)
            return Movie(url: dst)
        }
    }
}

struct ContentView: View {
    @StateObject private var cam = CameraModel()
    @State private var job: Job?
    @State private var pickItem: PhotosPickerItem?
    @State private var importError: String?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            Palette.ink.ignoresSafeArea()
            if let job {
                ResultView(job: job) {
                    self.job = nil
                    cam.resume()
                }
                .transition(.opacity)
            } else {
                camera
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            cam.onSweep = { url, subj in withAnimation { job = Job(sweep: url, subject: subj, anchorAtStart: true) }; cam.stop() }
            cam.onPhoto = { data, subj in withAnimation { job = Job(photo: data, subject: subj) }; cam.stop() }
            cam.start()
        }
        .onChange(of: phase) { _, p in
            if p == .active, job == nil { cam.resume() } else if p == .background { cam.stop() }
        }
        .onChange(of: pickItem) { _, item in
            guard let item else { return }
            pickItem = nil
            Task { await importItem(item) }
        }
    }

    private func importItem(_ item: PhotosPickerItem) async {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            if let m = try? await item.loadTransferable(type: Movie.self) {
                cam.stop()
                withAnimation { job = Job(sweep: m.url, subject: CGPoint(x: 0.5, y: 0.5), anchorAtStart: false) }
            } else { importError = "Couldn't open that video." }
        } else if let data = try? await item.loadTransferable(type: Data.self) {
            cam.stop()
            withAnimation { job = Job(photo: data, subject: CGPoint(x: 0.5, y: 0.5)) }
        } else { importError = "Couldn't open that item." }
    }

    private var camera: some View {
        VStack(spacing: 0) {
            topBar.frame(height: 32).padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 14)
            viewfinder
            Text(hintText)
                .font(.label(12)).foregroundStyle(Palette.dim)
                .multilineTextAlignment(.center)
                .frame(height: 44)
                .padding(.horizontal, 28).padding(.top, 14)
            Spacer(minLength: 0)
            bottomBar.padding(.horizontal, 32).padding(.bottom, 18)
        }
        .alert("Import", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(importError ?? "") }
    }

    private var hintText: String {
        if cam.recording && cam.mode == .sweep { return "keep sliding, keep the subject in frame" }
        switch cam.mode {
        case .sweep: return "Tap your subject. Press, then slide the phone sideways about a hand's width."
        case .oneShot: return cam.depthAvailable ? "Tap your subject. For people and pets who won't hold still." : "This camera has no depth. Use SWEEP."
        }
    }

    private var topBar: some View {
        HStack {
            HStack(spacing: 18) {
                ForEach(CaptureMode.allCases) { m in
                    Button { cam.setMode(m) } label: {
                        Text(m.rawValue).font(.label(13))
                            .foregroundStyle(cam.mode == m ? Palette.amber : Palette.dim)
                    }
                }
            }
            Spacer()
            Button { cam.light.toggle() } label: {
                Image(systemName: cam.mode == .sweep ? (cam.light ? "flashlight.on.fill" : "flashlight.off.fill")
                                                    : (cam.light ? "bolt.fill" : "bolt.slash.fill"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(cam.light ? Palette.amber : Palette.dim)
                    .frame(width: 40, height: 32)
            }
        }
    }

    private var viewfinder: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreview(camera: cam)
                    .gesture(SpatialTapGesture().onEnded { cam.tap(at: $0.location) })
                Brackets().stroke(Palette.paper.opacity(0.7), lineWidth: 1.5).padding(10).allowsHitTesting(false)
                if let p = cam.subjectInView {
                    Reticle().stroke(Palette.amber, lineWidth: 1.5)
                        .frame(width: 54, height: 54).position(p).allowsHitTesting(false)
                }
                if cam.recording && cam.mode == .sweep {
                    SlideCue(progress: cam.progress).allowsHitTesting(false)
                }
                VStack { LensDots(lit: cam.recording ? Int(cam.progress * 4.999) + 1 : 0).padding(.top, 18); Spacer() }
                    .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.width * 5 / 4)
            .clipped()
        }
        .aspectRatio(4.0 / 5.0, contentMode: .fit)
        .overlay {
            if cam.status == .denied || cam.status == .unavailable {
                Text(cam.status == .denied ? "Camera access is off.\nTurn it on in Settings > Four Eyes." : "Camera unavailable.")
                    .font(.label(13)).foregroundStyle(Palette.paper).multilineTextAlignment(.center)
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            PhotosPicker(selection: $pickItem, matching: .any(of: [.videos, .depthEffectPhotos, .images]),
                         preferredItemEncoding: .current) {
                Image(systemName: "photo.on.rectangle").font(.system(size: 22)).foregroundStyle(Palette.paper)
                    .frame(width: 52, height: 52)
            }
            Spacer()
            Button { cam.shutter() } label: {
                ZStack {
                    Circle().stroke(Palette.paper, lineWidth: 3).frame(width: 78, height: 78)
                    Circle().fill(cam.recording ? Palette.amber : Palette.paper).frame(width: 64, height: 64)
                        .scaleEffect(cam.recording ? 0.82 : 1)
                }
            }
            .disabled(cam.recording || cam.status != .ready)
            .animation(.easeOut(duration: 0.15), value: cam.recording)
            Spacer()
            Color.clear.frame(width: 52, height: 52)
        }
    }
}

/// Viewfinder corner marks.
struct Brackets: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path(); let l: CGFloat = 22
        for (c, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                            (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
            p.move(to: CGPoint(x: c.x + l * dx, y: c.y)); p.addLine(to: c); p.addLine(to: CGPoint(x: c.x, y: c.y + l * dy))
        }
        return p
    }
}

struct Reticle: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.addEllipse(in: r.insetBy(dx: 8, dy: 8))
        p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.midX, y: r.minY + 8))
        p.move(to: CGPoint(x: r.midX, y: r.maxY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY - 8))
        p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.minX + 8, y: r.midY))
        p.move(to: CGPoint(x: r.maxX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX - 8, y: r.midY))
        return p
    }
}

/// Four lens lights, one per view, filling as the sweep runs.
struct LensDots: View {
    let lit: Int
    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<4) { i in
                Circle().fill(i < lit ? Palette.amber : Palette.paper.opacity(0.25)).frame(width: 8, height: 8)
            }
        }
    }
}

struct SlideCue: View {
    let progress: Double
    var body: some View {
        GeometryReader { g in
            VStack(spacing: 10) {
                Spacer()
                Text("SLIDE →").font(.label(15)).foregroundStyle(Palette.paper)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Palette.ink.opacity(0.55), in: Capsule())
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.paper.opacity(0.25)).frame(height: 3)
                    Capsule().fill(Palette.amber).frame(width: (g.size.width - 80) * progress, height: 3)
                }
                .padding(.horizontal, 40)
                .padding(.bottom, 26)
            }
        }
    }
}
