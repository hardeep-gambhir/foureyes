// Shared look: Apple's Liquid Glass for every control, a near-black ground, a warm white for
// text, and the Camera app's yellow used sparingly for what is selected or recording.

import SwiftUI

enum Palette {
    static let yellow = Color(red: 1.0, green: 0.84, blue: 0.04)   // the Camera app's accent
    static let ink = Color(red: 0.035, green: 0.035, blue: 0.04)
    static let text = Color(red: 0.96, green: 0.95, blue: 0.93)
    static let dim = Color.white.opacity(0.55)
    static let faint = Color.white.opacity(0.32)
    static let chip = Color.black.opacity(0.45)
}

extension Font {
    /// Editorial serif for titles, New York.
    static func serif(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

/// A round glass button with an SF Symbol.
struct GlassIcon: View {
    let symbol: String
    var size: CGFloat = 44
    var tint: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
    }
}

/// A segmented control made of glass: the options sit in one glass capsule, and the chosen
/// one carries a bright pill that slides between them.
struct GlassSegment<T: Hashable>: View {
    let options: [T]
    @Binding var selection: T
    let label: (T) -> String
    var accent: Color = Palette.text
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { o in
                let on = o == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { selection = o }
                } label: {
                    Text(label(o))
                        .font(.system(size: 13, weight: .semibold))
                        .kerning(0.2)
                        .foregroundStyle(on ? Color.black : Palette.text.opacity(0.85))
                        .padding(.horizontal, 16)
                        .frame(height: 34)
                        .background {
                            if on { Capsule().fill(accent).matchedGeometryEffect(id: "pill", in: ns) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .glassEffect(.regular, in: .capsule)
    }
}

/// Plays a picture's views like the reference camera: each held 0.1 s, forward and back.
/// `phase` lets a grid of these start on different views so they don't all tick together.
struct WigglePlayer: View {
    let views: [UIImage]
    var phase: Int = 0

    var body: some View {
        if views.count < 2 {
            if let v = views.first { Image(uiImage: v).resizable().scaledToFill() } else { Color.white.opacity(0.05) }
        } else {
            TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                let order = Exporter.wiggleOrder(views.count)
                let k = (Int((ctx.date.timeIntervalSinceReferenceDate * 10).rounded(.down)) + phase) % order.count
                Image(uiImage: views[order[k]]).resizable().scaledToFill()
            }
        }
    }
}

/// A blurred, darkened copy of a picture filling the screen behind it, so the glass has
/// colour to bend and the picture feels lit from within.
struct AmbientBackdrop: View {
    let image: UIImage?

    var body: some View {
        // the image sits in an overlay so its fill size can never change the layout
        Palette.ink
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .blur(radius: 70)
                        .saturation(1.2)
                        .opacity(0.55)
                        .transition(.opacity)
                }
            }
            .overlay(LinearGradient(colors: [.black.opacity(0.15), .black.opacity(0.65)], startPoint: .top, endPoint: .bottom))
            .clipped()
            .ignoresSafeArea()
            .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.6), value: image)
    }
}
