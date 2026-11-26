import SwiftUI

/// Every picture you've made, newest first, grouped by day. Each card plays its own wiggle,
/// the way the pictures on hudzah.com sit in a grid all moving at once.
struct GalleryView: View {
    @ObservedObject var store: GalleryStore
    var onOpen: (Capture) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var cards: [Card] = []
    private let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    struct Card: Identifiable {
        let capture: Capture
        let views: [UIImage]
        let date: Date
        let kind: String
        var id: String { capture.id }
    }

    var body: some View {
        ZStack(alignment: .top) {
            AmbientBackdrop(image: cards.first?.views.first).opacity(0.7)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Gallery").font(.serif(38, .medium)).foregroundStyle(Palette.text)
                    Text(cards.isEmpty ? " " : "\(cards.count) \(cards.count == 1 ? "picture" : "pictures")")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.dim)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.top, 72).padding(.bottom, 18)

                if cards.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "camera.aperture").font(.system(size: 34, weight: .light)).foregroundStyle(Palette.faint)
                        Text("Pictures you take appear here.").font(.serif(17)).foregroundStyle(Palette.dim)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 120)
                }

                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(sections, id: \.0) { title, items in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(title).font(.serif(20, .medium)).foregroundStyle(Palette.text)
                                .padding(.horizontal, 6)
                            LazyVGrid(columns: cols, spacing: 10) {
                                ForEach(Array(items.enumerated()), id: \.1.id) { i, c in
                                    card(c, phase: i * 2)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 40)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)

            HStack {
                Spacer()
                GlassIcon(symbol: "xmark") { dismiss() }
            }
            .padding(.horizontal, 16).padding(.top, 8)
        }
        .preferredColorScheme(.dark)
        .onAppear { store.reload(); load() }
        .onChange(of: store.items) { _, _ in load() }
    }

    private func card(_ c: Card, phase: Int) -> some View {
        Button { onOpen(c.capture) } label: {
            Color.clear
                .aspectRatio(4.0 / 5.0, contentMode: .fit)
                .overlay { WigglePlayer(views: c.views, phase: phase) }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(alignment: .bottomLeading) {
                    Text(c.date.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .padding(.horizontal, 9).frame(height: 24)
                        .glassEffect(.regular, in: .capsule)
                        .padding(8)
                }
                .overlay(alignment: .topTrailing) {
                    if c.kind == "sweep" {
                        Image(systemName: "arrow.left.and.right").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Palette.text)
                            .frame(width: 24, height: 24)
                            .glassEffect(.regular, in: .circle)
                            .padding(8)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.07), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(role: .destructive) { store.delete(c.capture) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private var sections: [(String, [Card])] {
        let cal = Calendar.current
        var out: [(String, [Card])] = []
        for c in cards {
            let t: String
            if cal.isDateInToday(c.date) { t = "Today" }
            else if cal.isDateInYesterday(c.date) { t = "Yesterday" }
            else { t = c.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()) }
            if out.last?.0 == t { out[out.count - 1].1.append(c) } else { out.append((t, [c])) }
        }
        return out
    }

    private func load() {
        cards = store.items.map { cap in
            let m = Gallery.meta(cap.dir)
            var v = Gallery.wiggle(cap.dir)
            if v.isEmpty, let t = UIImage(contentsOfFile: cap.thumb.path) { v = [t] }
            return Card(capture: cap, views: v, date: m?.created ?? Date(), kind: m?.kind ?? "photo")
        }
    }
}
