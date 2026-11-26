import SwiftUI

/// A picture, playing its wiggle (or following the phone's tilt), floating on a blurred copy of
/// itself, with glass controls: back and share on top, view mode, look and depth below.
struct PictureView: View {
    @ObservedObject var job: Job
    var onClose: () -> Void
    @State private var slider: Double = 0.35
    @State private var showMarker = false
    @State private var showTiltHint = false
    @State private var shareURL: URL?
    @State private var exporting = false
    @State private var dragging = false
    @State private var mode: ViewMode = .wiggle

    enum ViewMode: String, CaseIterable { case wiggle = "Wiggle", tilt = "Tilt" }

    var body: some View {
        ZStack {
            AmbientBackdrop(image: job.wiggleViews.first ?? job.placeholder)
            VStack(spacing: 0) {
                topBar.padding(.horizontal, 16).padding(.top, 4)
                picture
                    .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.08), lineWidth: 1))
                    .shadow(color: .black.opacity(0.5), radius: 30, y: 16)
                    .padding(.horizontal, 14).padding(.top, 14)
                if let e = job.error {
                    Text(e).font(.system(size: 15, weight: .medium)).foregroundStyle(Palette.text)
                        .multilineTextAlignment(.center).padding(.horizontal, 32).padding(.top, 24)
                    Spacer()
                } else {
                    Spacer(minLength: 12)
                    controls.padding(.horizontal, 14).padding(.bottom, 8)
                        .opacity(job.ready ? 1 : 0.35).disabled(!job.ready)
                }
            }
        }
        .onAppear { slider = job.strength; Tilt.shared.start() }
        .onDisappear { Tilt.shared.stop() }
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]).presentationDetents([.medium, .large]) }
    }

    private var topBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack {
                GlassIcon(symbol: "chevron.left") { onClose() }
                Spacer()
                VStack(spacing: 1) {
                    Text(job.kind == .photo ? "Photo" : "Sweep").font(.serif(17, .semibold)).foregroundStyle(Palette.text)
                    Text(job.busy && job.ready ? "Updating…" : (job.ready ? "3D" : job.stage))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Palette.dim)
                        .contentTransition(.opacity)
                }
                Spacer()
                Menu {
                    Button { Task { exporting = true; await job.saveVideoToPhotos(); exporting = false } } label: {
                        Label(job.savedToPhotos ? "Saved to Photos" : "Save Video to Photos", systemImage: "square.and.arrow.down")
                    }
                    Button { Task { exporting = true; shareURL = await job.swayVideo(); exporting = false } } label: {
                        Label("Share Video…", systemImage: "square.and.arrow.up")
                    }
                } label: {
                    Group {
                        if exporting { ProgressView().tint(.white) } else {
                            Image(systemName: job.savedToPhotos ? "checkmark" : "square.and.arrow.up").font(.system(size: 16, weight: .semibold))
                        }
                    }
                    .foregroundStyle(Palette.text)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(!job.ready || exporting)
            }
        }
    }

    private var picture: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if mode == .wiggle && job.wiggleViews.count >= 2 {
                    WigglePlayer(views: job.wiggleViews)
                } else if let scene = job.scene {
                    DepthSceneView(scene: scene)
                } else if job.frames.count >= 2 {
                    FramesTiltView(frames: job.frames, range: job.frameRange)
                } else if let p = job.placeholder {
                    Image(uiImage: p).resizable().scaledToFill().blur(radius: 18).opacity(0.6)
                }
                if !job.ready && job.error == nil {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).scaleEffect(1.1)
                        Text(job.stage).font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                        if job.kind == .sweep && job.progress > 0 && job.progress < 1 {
                            ProgressBar(progress: job.progress).frame(width: 120, height: 3)
                        }
                    }
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                }
                if showMarker, let p = job.marker {
                    FocusSquare(active: true).frame(width: 60, height: 60)
                        .position(x: p.x * geo.size.width, y: p.y * geo.size.height)
                        .transition(.opacity).allowsHitTesting(false)
                }
                if job.ready && showTiltHint && mode == .tilt {
                    VStack {
                        Spacer()
                        Label("Tilt your phone", systemImage: "iphone.gen3.radiowaves.left.and.right")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.text)
                            .padding(.horizontal, 14).frame(height: 34)
                            .glassEffect(.regular, in: .capsule)
                            .padding(.bottom, 16)
                    }
                    .transition(.opacity).allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.width * 5 / 4)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    guard job.ready else { return }
                    if hypot(v.translation.width, v.translation.height) > 8 { dragging = true }
                    if dragging && mode == .tilt {
                        Tilt.shared.drag = SIMD2(max(-1, min(1, v.translation.width / (geo.size.width * 0.45))),
                                                 max(-1, min(1, v.translation.height / (geo.size.width * 0.45))))
                    }
                }
                .onEnded { v in
                    Tilt.shared.drag = nil
                    defer { dragging = false }
                    guard job.ready, !dragging, job.canRepin else { return }
                    job.repin(CGPoint(x: v.location.x / geo.size.width, y: v.location.y / geo.size.height))
                    withAnimation(.easeOut(duration: 0.1)) { showMarker = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(.easeIn(duration: 0.4)) { showMarker = false } }
                })
        }
        .aspectRatio(4.0 / 5.0, contentMode: .fit)
    }

    private var controls: some View {
        VStack(spacing: 16) {
            HStack {
                GlassSegment(options: ViewMode.allCases, selection: Binding(get: { mode }, set: { m in
                    mode = m
                    if m == .tilt {
                        withAnimation { showTiltHint = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { withAnimation { showTiltHint = false } }
                    }
                }), label: { $0.rawValue }, accent: Palette.yellow)
                Spacer()
                GlassSegment(options: LookStyle.allCases, selection: Binding(get: { job.style }, set: { job.setStyle($0) }),
                             label: { $0.rawValue })
            }
            HStack(spacing: 14) {
                Text("Flat").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.dim)
                Slider(value: $slider, in: 0...1) { editing in if !editing { job.setStrength(slider) } }
                    .tint(Palette.yellow)
                    .onChange(of: slider) { _, v in if job.kind == .sweep { job.strength = v } }
                Text("Deep").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.dim)
            }
            .padding(.horizontal, 18).frame(height: 52)
            .glassEffect(.regular, in: .capsule)
            Text(job.note ?? (job.canRepin ? "Tap the picture to choose what stays still" : " "))
                .font(.system(size: 12)).foregroundStyle(Palette.dim)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
