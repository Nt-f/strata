import ImageIO
import QuickLook
import SwiftUI
import UIKit

/// Photos saved in a capture (AR stills, Pro shots): a strip on the asset screen, a full grid, and
/// QuickLook for full size with swiping between them.
enum CapturePhotos {
    static let exts: Set<String> = ["heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff"]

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
    private let cache = NSCache<NSURL, UIImage>()
    private let queue = DispatchQueue(label: "thumbs", qos: .userInitiated, attributes: .concurrent)

    func image(_ url: URL, size: CGFloat, done: @escaping (UIImage?) -> Void) {
        if let i = cache.object(forKey: url as NSURL) { done(i); return }
        queue.async {
            var img: UIImage?
            if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                             kCGImageSourceCreateThumbnailWithTransform: true,
                                             kCGImageSourceThumbnailMaxPixelSize: size * UIScreen.main.scale]
                if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { img = UIImage(cgImage: cg) }
            }
            if let img { self.cache.setObject(img, forKey: url as NSURL) }
            DispatchQueue.main.async { done(img) }
        }
    }
}

struct Thumb: View {
    let url: URL
    var size: CGFloat = 110
    @State private var img: UIImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Color.secondary.opacity(0.15))
            if let img { Image(uiImage: img).resizable().scaledToFill() } else { ProgressView() }
        }
        .frame(width: size, height: size)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .onAppear { if img == nil { ThumbCache.shared.image(url, size: size) { img = $0 } } }
    }
}

/// Section content for the asset screen: a scrolling strip, plus "See all".
struct PhotoStrip: View {
    let photos: [URL]
    let title: String
    var folder: URL? = nil
    @State private var open: Int?
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 6) {
                ForEach(Array(photos.enumerated()), id: \.offset) { i, u in
                    Button { open = i } label: { Thumb(url: u, size: 96) }.buttonStyle(.plain)
                }
            }
        }
        .frame(height: 96)
        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
        if let folder, FileManager.default.fileExists(atPath: folder.appendingPathComponent("stills/stills.jsonl").path) {
            NavigationLink {
                PhotoCompareScreen(folder: folder)
            } label: {
                Label("Compare photos with 3D", systemImage: "square.split.diagonal.2x2")
            }
        }
        NavigationLink {
            PhotoGridScreen(photos: photos, title: title)
        } label: {
            Label("See all \(photos.count) photos", systemImage: "square.grid.3x3")
        }
        .fullScreenCover(item: Binding(get: { open.map(GalleryStart.init) }, set: { open = $0?.index })) { s in
            PhotoGallery(urls: photos, start: s.index).ignoresSafeArea()
        }
    }
}

struct PhotoGridScreen: View {
    let photos: [URL]
    let title: String
    @State private var open: Int?
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 4)], spacing: 4) {
                ForEach(Array(photos.enumerated()), id: \.offset) { i, u in
                    Button { open = i } label: { Thumb(url: u, size: 104) }.buttonStyle(.plain)
                }
            }
            .padding(4)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: Binding(get: { open.map(GalleryStart.init) }, set: { open = $0?.index })) { s in
            PhotoGallery(urls: photos, start: s.index).ignoresSafeArea()
        }
    }
}

struct GalleryStart: Identifiable { let index: Int; var id: Int { index } }

/// Full-size photos, swipe between them; Done closes.
struct PhotoGallery: UIViewControllerRepresentable {
    let urls: [URL]
    let start: Int
    @Environment(\.dismiss) private var dismiss
    func makeUIViewController(context: Context) -> UINavigationController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        c.currentPreviewItemIndex = start
        c.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in context.coordinator.close() })
        return UINavigationController(rootViewController: c)
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}
    func makeCoordinator() -> Coord { Coord(urls) { dismiss() } }
    final class Coord: NSObject, QLPreviewControllerDataSource {
        let urls: [URL]
        let close: () -> Void
        init(_ u: [URL], close: @escaping () -> Void) { urls = u; self.close = close }
        func numberOfPreviewItems(in c: QLPreviewController) -> Int { urls.count }
        func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> QLPreviewItem { urls[i] as NSURL }
    }
}
