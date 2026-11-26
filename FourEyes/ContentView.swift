import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

enum Palette {
    static let yellow = Color(red: 1.0, green: 0.84, blue: 0.04)   // the Camera app's accent
    static let chip = Color.black.opacity(0.45)
    static let dim = Color.white.opacity(0.55)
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
    @StateObject private var gallery = GalleryStore()
    @State private var job: Job?
    @State private var showGallery = false
    @State private var pickItem: PhotosPickerItem?
    @State private var importError: String?
    @State private var focusFlash = false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            camera
            if let job {
                PictureView(job: job) { close() }
                    .transition(.opacity)
                    .zIndex(1)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(job == nil)
        .onAppear {
            cam.onSweep = { url, subj in open(Job(sweep: url, subject: subj, fromCamera: true)) }
            cam.onPhoto = { data, subj in open(Job(photo: data, subject: cam.subjectTapped ? subj : nil)) }
            cam.start()
            #if DEBUG
            // debugging: launch with `-open <path>` to open a photo or video directly
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "-open"), i + 1 < args.count {
                let url = URL(fileURLWithPath: args[i + 1])
                if ["mov", "mp4"].contains(url.pathExtension.lowercased()) {
                    open(Job(sweep: url, subject: CGPoint(x: 0.5, y: 0.45), fromCamera: false))
                } else if let d = try? Data(contentsOf: url) { open(Job(photo: d, subject: nil)) }
            }
            #endif
        }
        .onChange(of: phase) { _, p in
            if p == .active, job == nil, !showGallery { cam.resume() } else if p == .background { cam.stop() }
        }
        .onChange(of: pickItem) { _, item in
            guard let item else { return }
            pickItem = nil
            Task { await importItem(item) }
        }
        .fullScreenCover(isPresented: $showGallery, onDismiss: { if job == nil { cam.resume() } }) {
            GalleryView(store: gallery) { capture in
                showGallery = false
                open(Job(capture: capture))
            }
        }
        .alert("Import", isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(importError ?? "") }
    }

    private func open(_ j: Job) {
        cam.stop()
        withAnimation(.easeOut(duration: 0.2)) { job = j }
    }

    private func close() {
        gallery.reload()
        withAnimation(.easeOut(duration: 0.2)) { job = nil }
        cam.resume()
    }

    private func importItem(_ item: PhotosPickerItem) async {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            if let m = try? await item.loadTransferable(type: Movie.self) {
                open(Job(sweep: m.url, subject: CGPoint(x: 0.5, y: 0.45), fromCamera: false))
            } else { importError = "Couldn't open that video." }
        } else if let data = try? await item.loadTransferable(type: Data.self) {
            open(Job(photo: data, subject: nil))
        } else { importError = "Couldn't open that item." }
    }

    // MARK: camera screen

    private var camera: some View {
        VStack(spacing: 0) {
            topBar.frame(height: 44).padding(.horizontal, 16)
            viewfinder
            Spacer(minLength: 8)
            modePicker.padding(.bottom, 18)
            bottomBar.padding(.horizontal, 28).padding(.bottom, 14)
        }
    }

    private var topBar: some View {
        HStack {
            Button { cam.light.toggle() } label: {
                Image(systemName: cam.mode == .sweep ? (cam.light ? "flashlight.on.fill" : "flashlight.off.fill")
                                                    : (cam.light ? "bolt.fill" : "bolt.slash.fill"))
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(cam.light ? Palette.yellow : .white)
                    .frame(width: 44, height: 44)
            }
            Spacer()
            Text("3D")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.black)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Palette.yellow, in: RoundedRectangle(cornerRadius: 4))
            Spacer()
            Color.clear.frame(width: 44, height: 44)
        }
    }

    private var hint: String {
        if cam.recording && cam.mode == .sweep { return "Keep sliding →" }
        switch cam.mode {
        case .photo: return cam.depthAvailable ? (cam.subjectTapped ? "Subject set" : "Tap your subject") : "No depth camera. Use Sweep."
        case .sweep: return "Tap subject, press, slide sideways"
        }
    }

    private var viewfinder: some View {
        GeometryReader { geo in
            ZStack {
                CameraPreview(camera: cam)
                    .gesture(SpatialTapGesture().onEnded { v in
                        cam.tap(at: v.location)
                        focusFlash = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { focusFlash = false }
                    })
                    .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { v in
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        cam.setMode(v.translation.width < 0 ? .photo : .sweep)
                    })
                if let p = cam.subjectInView {
                    FocusSquare(active: focusFlash)
                        .frame(width: 74, height: 74).position(p).allowsHitTesting(false)
                }
                VStack {
                    Text(hint)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(cam.recording ? .black : .white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(cam.recording ? AnyShapeStyle(Palette.yellow) : AnyShapeStyle(Palette.chip), in: Capsule())
                        .padding(.top, 12)
                        .animation(.easeOut(duration: 0.15), value: hint)
                    Spacer()
                    if cam.recording && cam.mode == .sweep {
                        ProgressBar(progress: cam.progress).frame(height: 3).padding(.horizontal, 40).padding(.bottom, 14)
                    } else {
                        zoomChips.padding(.bottom, 12)
                    }
                }
                .allowsHitTesting(!cam.recording)
            }
            .frame(width: geo.size.width, height: geo.size.width * 5 / 4)
            .clipped()
        }
        .aspectRatio(4.0 / 5.0, contentMode: .fit)
        .overlay {
            if cam.status == .denied || cam.status == .unavailable {
                Text(cam.status == .denied ? "Camera access is off.\nTurn it on in Settings > Four Eyes." : "Camera unavailable.")
                    .font(.system(size: 15, weight: .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
            }
        }
    }

    private var zoomChips: some View {
        HStack(spacing: 8) {
            ForEach([CGFloat(1), 2], id: \.self) { z in
                Button { cam.setZoom(z) } label: {
                    Text(cam.zoom == z ? "\(Int(z))×" : "\(Int(z))")
                        .font(.system(size: cam.zoom == z ? 13 : 11, weight: .bold))
                        .foregroundStyle(cam.zoom == z ? Palette.yellow : .white)
                        .frame(width: cam.zoom == z ? 38 : 30, height: cam.zoom == z ? 38 : 30)
                        .background(Palette.chip, in: Circle())
                }
            }
        }
        .padding(4)
        .background(Color.black.opacity(0.25), in: Capsule())
        .animation(.easeOut(duration: 0.15), value: cam.zoom)
    }

    private var modePicker: some View {
        HStack(spacing: 30) {
            ForEach(CaptureMode.allCases) { m in
                Button { cam.setMode(m) } label: {
                    Text(m.rawValue)
                        .font(.system(size: 14, weight: .semibold))
                        .kerning(1)
                        .foregroundStyle(cam.mode == m ? Palette.yellow : .white)
                }
                .disabled(cam.recording)
            }
        }
        .animation(.easeOut(duration: 0.15), value: cam.mode)
    }

    private var bottomBar: some View {
        HStack {
            Button { cam.stop(); showGallery = true } label: {
                Group {
                    if let t = gallery.latest {
                        Image(uiImage: t).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.08)
                    }
                }
                .frame(width: 50, height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white.opacity(0.25), lineWidth: 1))
            }
            Spacer()
            Shutter(mode: cam.mode, recording: cam.recording, progress: cam.progress) { cam.shutter() }
                .disabled(cam.recording || cam.status != .ready)
            Spacer()
            PhotosPicker(selection: $pickItem, matching: .any(of: [.depthEffectPhotos, .images, .videos]),
                         preferredItemEncoding: .current) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 19, weight: .medium)).foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
        }
    }
}

/// The Camera app's shutter: white ring, white disc for PHOTO, red disc for SWEEP that shrinks
/// to a rounded square while recording, with a yellow progress ring.
struct Shutter: View {
    let mode: CaptureMode
    let recording: Bool
    let progress: Double
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                if recording {
                    Circle().trim(from: 0, to: progress)
                        .stroke(Palette.yellow, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90)).frame(width: 78, height: 78)
                }
                RoundedRectangle(cornerRadius: recording ? 8 : 33)
                    .fill(mode == .sweep ? Color(red: 1, green: 0.23, blue: 0.19) : .white)
                    .frame(width: recording ? 30 : 66, height: recording ? 30 : 66)
                    .scaleEffect(pressed ? 0.9 : 1)
            }
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in pressed = true }.onEnded { _ in pressed = false })
        .animation(.easeOut(duration: 0.18), value: recording)
        .animation(.easeOut(duration: 0.1), value: pressed)
    }
}

/// The Camera app's focus box: yellow square with ticks on each side.
struct FocusSquare: View {
    let active: Bool
    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
            var p = Path(r)
            let t: CGFloat = 6
            p.move(to: CGPoint(x: r.midX, y: r.minY)); p.addLine(to: CGPoint(x: r.midX, y: r.minY + t))
            p.move(to: CGPoint(x: r.midX, y: r.maxY)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY - t))
            p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.minX + t, y: r.midY))
            p.move(to: CGPoint(x: r.maxX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX - t, y: r.midY))
            ctx.stroke(p, with: .color(Palette.yellow), lineWidth: 1.2)
        }
        .scaleEffect(active ? 1 : 0.8)
        .opacity(active ? 1 : 0.55)
        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: active)
    }
}

struct ProgressBar: View {
    let progress: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3))
                Capsule().fill(Palette.yellow).frame(width: g.size.width * progress)
            }
        }
    }
}
