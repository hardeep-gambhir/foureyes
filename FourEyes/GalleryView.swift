import SwiftUI

/// Every picture you've made, newest first, like the Photos grid. Tap one to tilt it again.
struct GalleryView: View {
    @ObservedObject var store: GalleryStore
    var onOpen: (Capture) -> Void
    @Environment(\.dismiss) private var dismiss
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                if store.items.isEmpty {
                    Text("Pictures you take appear here.")
                        .font(.system(size: 15)).foregroundStyle(Palette.dim)
                        .padding(.top, 120)
                }
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(store.items) { c in
                        Button { onOpen(c) } label: {
                            Color.clear
                                .aspectRatio(4.0 / 5.0, contentMode: .fit)
                                .overlay {
                                    if let img = UIImage(contentsOfFile: c.thumb.path) {
                                        Image(uiImage: img).resizable().scaledToFill()
                                    } else { Color.white.opacity(0.06) }
                                }
                                .clipped()
                        }
                        .contextMenu {
                            Button(role: .destructive) { store.delete(c) } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
            }
            .background(Color.black)
            .navigationTitle("Four Eyes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.fontWeight(.semibold).tint(Palette.yellow)
                }
            }
            .onAppear { store.reload() }
        }
        .preferredColorScheme(.dark)
    }
}
