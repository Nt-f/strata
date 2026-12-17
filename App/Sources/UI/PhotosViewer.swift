import ImageIO
import SwiftUI
import UIKit

/// Photos saved in a capture (AR stills, Pro shots): a strip on the asset screen, a full grid, and
/// a full-size pager. AR stills are shown upright (see orientations).
enum CapturePhotos {
    static let exts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff"]

    /// Which way up each AR still is. Stills are stored as the camera sensor sees them (landscape), so a
    /// photo taken with the phone upright is sideways; the pose says where "up" was. Keyed by file URL.
    static func orientations(_ folder: URL) -> [URL: UIImage.Orientation] {
        let d = folder.appendingPathComponent("stills")
        guard let text = try? String(contentsOf: d.appendingPathComponent("stills.jsonl"), encoding: .utf8) else { return [:] }
        var out: [URL: UIImage.Orientation] = [:]
        for line in text.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let file = o["file"] as? String, let pose = o["pose"] as? [Double], pose.count == 16 else { continue }
            out[d.appendingPathComponent(file)] = orientation(pose: pose)
        }
        return out
    }

    /// World up seen in camera axes (camera x right, y up): which image edge is the top.
    static func orientation(pose: [Double]) -> UIImage.Orientation {
        let ux = pose[4], uy = pose[5]          // row 1 of R = world +Y in camera coordinates
        if abs(ux) > abs(uy) { return ux < 0 ? .right : .left }
        return uy >= 0 ? .up : .down
    }

    /// Quarter turns clockwise that make an image with this orientation upright.
    static func turns(_ o: UIImage.Orientation) -> Int {
        switch o { case .right: return 1; case .down: return 2; case .left: return 3; default: return 0 }
    }

    /// Image files in stills/ and pro/, in capture order.
    static func list(_ folder: URL) -> [URL] {
        var out: [URL] = []
        for sub in ["stills", "pro"] {
            let d = folder.appendingPathComponent(sub)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? []
            out += names.filter { exts.contains(($0 as NSString).pathExtension.lowercased()) }
                .sorted()
                .map { d.appendingPathComponent($0) }
        }
        return out
    }
}

/// Small thumbnails decoded off the main thread (ImageIO also reads DNG and HEIC).
final class ThumbCache {
    static let shared = ThumbCache()
    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "thumbs", qos: .userInitiated, attributes: .concurrent)

    func image(_ url: URL, size: CGFloat, orientation: UIImage.Orientation = .up, done: @escaping (UIImage?) -> Void) {
        let key = "\(url.path)#\(Int(size))#\(orientation.rawValue)" as NSString
        if let i = cache.object(forKey: key) { done(i); return }
        queue.async {
            var img: UIImage?
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: size * 3]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                    img = UIImage(cgImage: cg, scale: 1, orientation: orientation)
                }
            }
            if let img { self.cache.setObject(img, forKey: key) }
            DispatchQueue.main.async { done(img) }
        }
    }
}

struct Thumb: View {
    let url: URL
    var size: CGFloat = 110
    var orientation: UIImage.Orientation = .up
    @State private var img: UIImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.15))
            if let img { Image(uiImage: img).resizable().scaledToFill() } else { ProgressView() }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { if img == nil { ThumbCache.shared.image(url, size: size, orientation: orientation) { img = $0 } } }
    }
}

/// Section content for the asset screen: a scrolling strip, plus "See all".
struct PhotoStrip: View {
    let photos: [URL]
    let title: String
    var folder: URL? = nil
    @State private var open: Int?
    @State private var orient: [URL: UIImage.Orientation] = [:]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                ForEach(Array(photos.enumerated()), id: \.offset) { i, u in
                    Button { open = i } label: { Thumb(url: u, size: 96, orientation: orient[u] ?? .up) }.buttonStyle(.plain)
                }
            }
        }
        .frame(height: 96)
        .onAppear { if orient.isEmpty, let folder { orient = CapturePhotos.orientations(folder) } }
        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        if let folder, FileManager.default.fileExists(atPath: folder.appendingPathComponent("stills/stills.jsonl").path) {
            NavigationLink {
                PhotoCompareScreen(folder: folder)
            } label: {
                Label("Compare photos with 3D", systemImage: "square.split.diagonal.2x2")
            }
        }
        NavigationLink {
            PhotoGridScreen(photos: photos, title: title, orient: orient)
        } label: {
            Label("See all \(photos.count) photos", systemImage: "square.grid.3x3")
        }
        .fullScreenCover(item: Binding(get: { open.map(GalleryStart.init) }, set: { open = $0?.index })) { s in
            PhotoPager(urls: photos, start: s.index, orient: orient)
        }
    }
}

struct PhotoGridScreen: View {
    let photos: [URL]
    let title: String
    var orient: [URL: UIImage.Orientation] = [:]
    @State private var open: Int?
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 4)], spacing: 4) {
                ForEach(Array(photos.enumerated()), id: \.offset) { i, u in
                    Button { open = i } label: { Thumb(url: u, size: 104, orientation: orient[u] ?? .up) }.buttonStyle(.plain)
                }
            }
            .padding(4)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: Binding(get: { open.map(GalleryStart.init) }, set: { open = $0?.index })) { s in
            PhotoPager(urls: photos, start: s.index, orient: orient)
        }
    }
}

struct GalleryStart: Identifiable { let index: Int; var id: Int { index } }

/// Full-size photos, upright, swipe between them; Done closes.
struct PhotoPager: View {
    let urls: [URL]
    let start: Int
    let orient: [URL: UIImage.Orientation]
    @State private var page = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            TabView(selection: $page) {
                ForEach(Array(urls.enumerated()), id: \.offset) { i, u in
                    FullPhoto(url: u, orientation: orient[u] ?? .up).tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            HStack {
                Text("\(page + 1) / \(urls.count)").font(.callout.monospacedDigit()).foregroundStyle(.white)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
            }
            .padding()
        }
        .onAppear { page = start }
    }
}

struct FullPhoto: View {
    let url: URL
    let orientation: UIImage.Orientation
    @State private var img: UIImage?
    var body: some View {
        ZStack {
            if let img { Image(uiImage: img).resizable().scaledToFit() } else { ProgressView().tint(.white) }
        }
        .onAppear { if img == nil { ThumbCache.shared.image(url, size: 700, orientation: orientation) { img = $0 } } }
    }
}
