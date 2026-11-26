import SwiftUI

/// A picture you tilt. Laid out like the Photos viewer: back and share on top, the picture,
/// then the look and depth controls.
struct PictureView: View {
    @ObservedObject var job: Job
    var onClose: () -> Void
    @State private var slider: Double = 0.5
    @State private var showMarker = false
    @State private var showTiltHint = true
    @State private var shareURL: URL?
    @State private var exporting = false
    @State private var dragging = false
    @State private var mode: ViewMode = .wiggle

    enum ViewMode: String, CaseIterable { case wiggle = "Wiggle", tilt = "Tilt" }

    var body: some View {
        VStack(spacing: 0) {
            topBar.frame(height: 44).padding(.horizontal, 8)
            picture
            if let e = job.error {
                Text(e).font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
                    .multilineTextAlignment(.center).padding(.horizontal, 32).padding(.top, 24)
                Spacer()
            } else {
                controls.padding(.horizontal, 24).padding(.top, 18)
                    .opacity(job.ready ? 1 : 0.3).disabled(!job.ready)
                Spacer(minLength: 0)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            slider = job.strength
            Tilt.shared.start()
            showTiltHint = false
        }
        .onDisappear { Tilt.shared.stop() }
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]).presentationDetents([.medium, .large]) }
    }

    private var topBar: some View {
        HStack {
            Button { onClose() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold))
                    Text("Camera").font(.system(size: 17))
                }
                .foregroundStyle(Palette.yellow)
                .frame(height: 44)
                .padding(.horizontal, 8)
            }
            Spacer()
            if job.busy && job.ready { ProgressView().tint(.white).scaleEffect(0.8) }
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
                    if exporting { ProgressView().tint(.white) } else { Image(systemName: "square.and.arrow.up").font(.system(size: 18, weight: .medium)) }
                }
                .foregroundStyle(Palette.yellow)
                .frame(width: 44, height: 44)
            }
            .disabled(!job.ready || exporting)
        }
    }

    private var picture: some View {
        GeometryReader { geo in
            ZStack {
                if mode == .wiggle && job.wiggleViews.count >= 2 {
                    WiggleView(views: job.wiggleViews)
                } else if let scene = job.scene {
                    DepthSceneView(scene: scene)
                } else if job.frames.count >= 2 {
                    FramesTiltView(frames: job.frames, range: job.frameRange)
                } else if let p = job.placeholder {
                    Image(uiImage: p).resizable().scaledToFill().blur(radius: 18).opacity(0.6)
                }
                if !job.ready && job.error == nil {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).scaleEffect(1.2)
                        Text(job.stage).font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
                        if job.kind == .sweep && job.progress > 0 && job.progress < 1 {
                            ProgressBar(progress: job.progress).frame(width: 120, height: 3)
                        }
                    }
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
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Palette.chip, in: Capsule())
                            .padding(.bottom, 14)
                    }
                    .transition(.opacity).allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.width * 5 / 4)
            .clipped()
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
        VStack(spacing: 18) {
            HStack(spacing: 8) {
                ForEach(ViewMode.allCases, id: \.self) { m in
                    Button { mode = m; if m == .tilt { showTiltHint = true; DispatchQueue.main.asyncAfter(deadline: .now() + 3) { withAnimation { showTiltHint = false } } } } label: {
                        Text(m.rawValue)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(mode == m ? .black : .white)
                            .padding(.horizontal, 16).frame(height: 32)
                            .background(mode == m ? AnyShapeStyle(Palette.yellow) : AnyShapeStyle(Color.white.opacity(0.14)), in: Capsule())
                    }
                }
                Spacer()
            }
            HStack(spacing: 8) {
                ForEach(LookStyle.allCases) { s in
                    Button { job.setStyle(s) } label: {
                        Text(s.rawValue)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(job.style == s ? .black : .white)
                            .padding(.horizontal, 16).frame(height: 32)
                            .background(job.style == s ? AnyShapeStyle(.white) : AnyShapeStyle(Color.white.opacity(0.14)), in: Capsule())
                    }
                }
                Spacer()
                if job.canRepin {
                    Text("Tap to set the still point").font(.system(size: 12)).foregroundStyle(Palette.dim)
                }
            }
            HStack(spacing: 12) {
                Image(systemName: "square.2.layers.3d.bottom.filled").font(.system(size: 14)).foregroundStyle(Palette.dim)
                Slider(value: $slider, in: 0...1) { editing in if !editing { job.setStrength(slider) } }
                    .tint(Palette.yellow)
                    .onChange(of: slider) { _, v in if job.kind == .sweep { job.strength = v } }
                Image(systemName: "square.3.layers.3d.down.right").font(.system(size: 18)).foregroundStyle(Palette.dim)
            }
            if let n = job.note {
                Text(n).font(.system(size: 12)).foregroundStyle(Palette.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
