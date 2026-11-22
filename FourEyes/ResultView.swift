import SwiftUI

struct ResultView: View {
    @ObservedObject var job: Job
    var onDone: () -> Void
    @State private var sliderValue: Double = 0.06
    @State private var shareURL: URL?
    @State private var exporting = false
    @State private var showPivot = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { onDone() } label: { Text("← RETAKE").font(.label(13)).foregroundStyle(Palette.paper) }
                Spacer()
                if job.busy && !job.views.isEmpty { ProgressView().tint(Palette.amber).scaleEffect(0.8) }
            }
            .frame(height: 32)
            .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 14)

            preview

            if let e = job.error {
                Text(e).font(.label(12)).foregroundStyle(Palette.amber).multilineTextAlignment(.center)
                    .padding(.horizontal, 28).padding(.top, 16)
                Spacer()
            } else if !job.views.isEmpty {
                controls.padding(.horizontal, 24).padding(.top, 14)
                Spacer(minLength: 0)
                actions.padding(.horizontal, 24).padding(.bottom, 18)
            } else {
                Spacer()
            }
        }
        .onAppear { sliderValue = job.strength }
        .sheet(item: $shareURL) { url in ShareSheet(items: [url]).presentationDetents([.medium, .large]) }
    }

    private var preview: some View {
        GeometryReader { geo in
            ZStack {
                if job.views.count == 4 {
                    WiggleLoop(views: job.views)
                        .gesture(SpatialTapGesture().onEnded { v in
                            job.repin(CGPoint(x: v.location.x / geo.size.width, y: v.location.y / geo.size.height))
                            flashPivot()
                        })
                    if showPivot, let p = job.pivot {
                        Reticle().stroke(Palette.amber, lineWidth: 1.5).frame(width: 44, height: 44)
                            .position(x: p.x * geo.size.width, y: p.y * geo.size.height)
                            .transition(.opacity).allowsHitTesting(false)
                    }
                } else if job.error == nil {
                    VStack(spacing: 14) {
                        LensDots(lit: Int(job.progress * 4.999))
                        Text(job.stage.uppercased()).font(.label(12)).foregroundStyle(Palette.dim)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.width * 5 / 4)
            .background(Color.black)
            .clipped()
        }
        .aspectRatio(4.0 / 5.0, contentMode: .fit)
    }

    private func flashPivot() {
        withAnimation(.easeOut(duration: 0.1)) { showPivot = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(.easeIn(duration: 0.4)) { showPivot = false } }
    }

    private var controls: some View {
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Text("DEPTH").font(.label(12)).foregroundStyle(Palette.dim).frame(width: 54, alignment: .leading)
                Slider(value: $sliderValue, in: job.isSweep ? Job.sweepRange : Job.depthRange) { editing in
                    if !editing { job.setStrength(sliderValue) }
                }
                .tint(Palette.amber)
            }
            HStack(spacing: 12) {
                Text("LOOK").font(.label(12)).foregroundStyle(Palette.dim).frame(width: 54, alignment: .leading)
                ForEach(LookStyle.allCases) { s in
                    Button { job.setStyle(s) } label: {
                        Text(s.rawValue).font(.label(13))
                            .foregroundStyle(job.style == s ? Palette.amber : Palette.dim)
                            .padding(.trailing, 10)
                    }
                }
                Spacer()
                Text("tap photo to pin").font(.label(11)).foregroundStyle(Palette.dim)
            }
            if let h = job.hint {
                Text(h).font(.label(11)).foregroundStyle(Palette.dim).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                Task { await job.save() }
            } label: {
                Text(job.saved ? "SAVED ✓" : "SAVE").font(.label(14))
                    .frame(maxWidth: .infinity).frame(height: 50)
                    .background(Palette.paper, in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(Palette.ink)
            }
            .disabled(job.busy || job.saved)
            Button {
                exporting = true
                Task { shareURL = await job.exportMP4(); exporting = false }
            } label: {
                Text(exporting ? "…" : "SHARE").font(.label(14))
                    .frame(maxWidth: .infinity).frame(height: 50)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Palette.paper, lineWidth: 1.5))
                    .foregroundStyle(Palette.paper)
            }
            .disabled(job.busy || exporting)
            Menu {
                Button("Share as GIF") { Task { shareURL = await job.exportGIF() } }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .bold)).foregroundStyle(Palette.paper)
                    .frame(width: 44, height: 50)
            }
            .disabled(job.busy)
        }
    }
}

/// Plays the four views 1-2-3-4-3-2 at 100 ms each, like the Nishika/RETO loops.
struct WiggleLoop: View {
    let views: [UIImage]
    var body: some View {
        TimelineView(.periodic(from: .now, by: Exporter.viewDuration)) { ctx in
            let step = Int(ctx.date.timeIntervalSinceReferenceDate / Exporter.viewDuration)
            let v = Exporter.order[((step % Exporter.order.count) + Exporter.order.count) % Exporter.order.count]
            Image(uiImage: views[v]).resizable().scaledToFill()
        }
    }
}

extension URL: @retroactive Identifiable { public var id: String { absoluteString } }

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
