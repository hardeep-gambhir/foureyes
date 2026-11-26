// Gallery: every picture is kept in the app so you can come back and tilt it.
//
// Documents/Captures/<id>/
//   meta.json    kind, pivot, depth amount, look
//   source.dat   PHOTO: the original photo with its depth (so the 3D can be rebuilt)
//   fNN.jpg      SWEEP: the pinned views, ungraded, in parallax order
//   thumb.jpg    graded preview for the grid
//   wN.jpg       the four wiggle views, small, so the grid can play them

import SwiftUI

struct CaptureMeta: Codable {
    var kind: String                 // "photo" | "sweep"
    var created: Date
    var strength: Double
    var style: String
    var pivot: [Double]?             // normalized point the picture pivots on
    var frameCount: Int?
}

struct Capture: Identifiable, Hashable {
    let dir: URL
    var id: String { dir.lastPathComponent }
    var thumb: URL { dir.appendingPathComponent("thumb.jpg") }
    static func == (a: Capture, b: Capture) -> Bool { a.dir == b.dir }
    func hash(into h: inout Hasher) { h.combine(dir) }
}

enum Gallery {
    static var root: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func newDir() -> URL {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let d = root.appendingPathComponent("\(f.string(from: Date()))-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func list() -> [Capture] {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return items.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("meta.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .map { Capture(dir: $0) }
    }

    static func meta(_ dir: URL) -> CaptureMeta? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("meta.json")) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(CaptureMeta.self, from: d)
    }

    static func save(_ m: CaptureMeta, to dir: URL) {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        try? enc.encode(m).write(to: dir.appendingPathComponent("meta.json"), options: .atomic)
    }

    static func saveThumb(_ cg: CGImage, to dir: URL) {
        if let small = shrink(cg, to: 420) { Exporter.writeJPEG(small, to: dir.appendingPathComponent("thumb.jpg"), quality: 0.85) }
    }

    /// The four wiggle views, small, for the grid.
    static func saveWiggle(_ views: [CGImage], to dir: URL) {
        for (k, v) in views.enumerated() {
            if let small = shrink(v, to: 480) { Exporter.writeJPEG(small, to: dir.appendingPathComponent("w\(k).jpg"), quality: 0.82) }
        }
    }

    static func wiggle(_ dir: URL) -> [UIImage] {
        (0..<4).compactMap { UIImage(contentsOfFile: dir.appendingPathComponent("w\($0).jpg").path) }
    }

    static func shrink(_ cg: CGImage, to w: Int) -> CGImage? {
        let h = Int(Double(cg.height) * Double(w) / Double(cg.width))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    static func delete(_ c: Capture) { try? FileManager.default.removeItem(at: c.dir) }
}

@MainActor
final class GalleryStore: ObservableObject {
    @Published var items: [Capture] = []
    @Published var latest: UIImage?

    init() { reload() }

    func reload() {
        items = Gallery.list()
        latest = items.first.flatMap { UIImage(contentsOfFile: $0.thumb.path) }
    }

    func delete(_ c: Capture) { Gallery.delete(c); reload() }
}
