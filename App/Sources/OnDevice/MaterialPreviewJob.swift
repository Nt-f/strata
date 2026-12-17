import AVFoundation
import CoreImage
import ImageIO
import SceneKit
import StrataCore
import SwiftUI
import UniformTypeIdentifiers

/// On-device quick material fit: picks sharp frames from each viewing angle, rectifies the sample square
/// and writes ondevice/material/{albedo,roughness,normal}.png + preview.json.
enum MaterialPreviewJob {
    static let n = 512

    static func dir(_ folder: URL) -> URL { folder.appendingPathComponent("ondevice/material") }

    @MainActor static func start(folder: URL, name: String) {
        Jobs.shared.run(folder, kind: "materialpreview", title: "Material preview: \(name)") { report in
            try await run(folder: folder, report: report)
        }
    }

    struct Frame { var i: Int; var t: Double; var pose: [Double]; var K: [Double]; var w: Int; var h: Int; var blur: Double; var torch: Int?; var settling: Bool; var normal: Bool }

    static func run(folder: URL, report: @escaping @Sendable (Double, String) -> Void) async throws -> String {
        guard let md = try? Data(contentsOf: folder.appendingPathComponent("material.json")),
              let mj = try? JSONSerialization.jsonObject(with: md) as? [String: Any],
              let pl = mj["plane"] as? [String: Any],
              let o = pl["origin"] as? [Double], let nn = pl["normal"] as? [Double], let uu = pl["u"] as? [Double],
              let sz = pl["size"] as? [Double], o.count == 3, nn.count == 3, uu.count == 3, let size = sz.first else {
            throw JobError("material.json has no sample plane (tap the material before recording)")
        }
        let plane = MaterialPreview.Plane(origin: Vec3(o[0], o[1], o[2]), normal: Vec3(nn[0], nn[1], nn[2]), u: Vec3(uu[0], uu[1], uu[2]), size: size)
        report(0.02, "Reading poses…")
        guard let fd = try? Data(contentsOf: folder.appendingPathComponent("stream/frames.jsonl"), options: .mappedIfSafe) else {
            throw JobError("No stream/frames.jsonl")
        }
        var frames: [Int: Frame] = [:]
        var firstT = Double.infinity
        var cands: [MaterialPreview.Candidate] = []
        for line in fd.split(separator: UInt8(ascii: "\n")) {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let i = j["i"] as? Int, let t = (j["t"] as? NSNumber)?.doubleValue,
                  let pose = (j["pose"] as? [NSNumber])?.map(\.doubleValue), let K = (j["K"] as? [NSNumber])?.map(\.doubleValue),
                  let w = j["w"] as? Int, let h = j["h"] as? Int else { continue }
            firstT = min(firstT, t)
            let f = Frame(i: i, t: t, pose: pose, K: K, w: w, h: h, blur: (j["blur"] as? NSNumber)?.doubleValue ?? 0,
                          torch: j["torch"] as? Int, settling: (j["torch_settling"] as? Bool) ?? false,
                          normal: (j["track"] as? String) == "normal")
            // ambient frames only (torch off or no torch), tracked, whole square in view
            guard f.normal, f.torch != 1, !f.settling, pose.count == 16,
                  MaterialPreview.imageCorners(plane, pose: pose, K: K, w: w, h: h) != nil,
                  let b = MaterialPreview.bin(plane, camera: Vec3(pose[3], pose[7], pose[11])) else { continue }
            frames[i] = f
            cands.append(.init(index: i, bin: b, sharpness: -f.blur))
        }
        let chosen = MaterialPreview.select(cands, perBin: 4, maxTotal: 36)
        guard chosen.count >= 3 else { throw JobError("Only \(chosen.count) usable views of the sample: record again and visit more of the guide balls") }
        let want = Dictionary(uniqueKeysWithValues: chosen.compactMap { frames[$0].map { ($0.t, $0) } })
        let times = want.keys.sorted()
        report(0.05, "Decoding \(times.count) views…")

        // sequential decode, matching sample PTS to frame timestamps
        let asset = AVURLAsset(url: folder.appendingPathComponent("stream/rgb.mov"))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw JobError("No video in stream/rgb.mov") }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw JobError(reader.error?.localizedDescription ?? "Can't read the video") }
        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])
        var views: [[Float]] = []
        var next = 0
        var offset: Double?          // movie time − ARKit timestamp (the writer may rebase the timeline to 0)
        while next < times.count, let sb = out.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let raw = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if offset == nil { offset = raw - firstT }
            let pts = raw - (offset ?? 0)
            while next < times.count, times[next] < pts - 0.004 { next += 1 }        // missed (dropped) frame
            guard next < times.count, abs(times[next] - pts) <= 0.004, let px = CMSampleBufferGetImageBuffer(sb),
                  let f = want[times[next]] else { continue }
            next += 1
            if let v = rectify(px, f, plane, ctx: ctx) { views.append(v) }
            report(0.05 + 0.6 * Double(next) / Double(times.count), "Rectifying views \(views.count)/\(times.count)…")
        }
        reader.cancelReading()
        guard views.count >= 3 else { throw JobError("Couldn't decode enough views (\(views.count)); the video timestamps may not match frames.jsonl") }
        report(0.7, "Fitting \(views.count) views…")
        guard let maps = MaterialPreview.fit(views: views, n: n) else { throw JobError("Fit failed") }
        try Task.checkCancellation()
        let d = dir(folder)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try writePNG(MaterialPreview.srgb8(maps.albedo), n: n, channels: 3, to: d.appendingPathComponent("albedo.png"))
        try writePNG(MaterialPreview.srgb8(maps.roughness, gamma: false), n: n, channels: 1, to: d.appendingPathComponent("roughness.png"))
        try writePNG(MaterialPreview.srgb8(maps.normal, gamma: false), n: n, channels: 3, to: d.appendingPathComponent("normal.png"))
        let info: [String: Any] = ["views": maps.views, "size_m": size, "texels": n, "method": "on-device preview: views aligned (NCC shifts), median albedo, smoothed highlight-ratio roughness, luminance normal",
                                   "align_shift_texels_median": maps.alignShift,
                                   "note": "preview only; the PC material.py fit is the real one", "created": ISO8601DateFormatter().string(from: Date())]
        try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]).write(to: d.appendingPathComponent("preview.json"))
        return "Preview from \(maps.views) views"
    }

    /// Perspective-rectify the sample square of one frame into an n×n linear RGB float texture.
    static func rectify(_ px: CVPixelBuffer, _ f: Frame, _ plane: MaterialPreview.Plane, ctx: CIContext) -> [Float]? {
        let img = CIImage(cvPixelBuffer: px)
        let W = Double(CVPixelBufferGetWidth(px)), H = Double(CVPixelBufferGetHeight(px))
        // K is for (f.w, f.h); scale if the video was written at another size
        let sx = W / Double(f.w), sy = H / Double(f.h)
        guard let c = MaterialPreview.imageCorners(plane, pose: f.pose, K: f.K, w: f.w, h: f.h) else { return nil }
        func ci(_ p: (x: Double, y: Double)) -> CIVector { CIVector(x: p.x * sx, y: H - p.y * sy) }   // CI origin bottom-left
        guard let filter = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
        filter.setValue(img, forKey: kCIInputImageKey)
        filter.setValue(ci(c[0]), forKey: "inputTopLeft")
        filter.setValue(ci(c[1]), forKey: "inputTopRight")
        filter.setValue(ci(c[2]), forKey: "inputBottomRight")
        filter.setValue(ci(c[3]), forKey: "inputBottomLeft")
        guard let warped = filter.outputImage else { return nil }
        let e = warped.extent
        let scaled = warped.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(n) / e.width, y: CGFloat(n) / e.height))
        var rgba = [Float](repeating: 0, count: n * n * 4)
        rgba.withUnsafeMutableBytes { p in
            ctx.render(scaled, toBitmap: p.baseAddress!, rowBytes: n * 16, bounds: CGRect(x: 0, y: 0, width: n, height: n),
                       format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
        }
        var rgb = [Float](repeating: 0, count: n * n * 3)
        for i in 0..<(n * n) { rgb[3 * i] = rgba[4 * i]; rgb[3 * i + 1] = rgba[4 * i + 1]; rgb[3 * i + 2] = rgba[4 * i + 2] }
        return rgb
    }

    static func writePNG(_ bytes: [UInt8], n: Int, channels: Int, to url: URL) throws {
        let cs = channels == 1 ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        guard let prov = CGDataProvider(data: Data(bytes) as CFData),
              let img = CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 8 * channels, bytesPerRow: n * channels,
                                space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), provider: prov,
                                decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw JobError("PNG encode failed") }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { throw JobError("PNG write failed") }
    }
}

/// The preview maps + a lit floor patch wearing them.
struct MaterialPreviewImages: View {
    let folder: URL
    @ObservedObject private var jobs = Jobs.shared
    var body: some View {
        let d = MaterialPreviewJob.dir(folder)
        if FileManager.default.fileExists(atPath: d.appendingPathComponent("albedo.png").path) {
            VStack(alignment: .leading, spacing: 8) {
                MaterialSphere(dir: d).frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 12))
                HStack(spacing: 6) {
                    ForEach(["albedo", "roughness", "normal"], id: \.self) { m in
                        VStack(spacing: 2) {
                            if let ui = UIImage(contentsOfFile: d.appendingPathComponent("\(m).png").path) {
                                Image(uiImage: ui).resizable().aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            Text(m).font(.caption2)
                        }
                    }
                }
            }
            .id(jobs.job(folder, "materialpreview")?.status ?? "")
        }
    }
}

/// The preview maps on a flat patch (2×2 repeats of the sample, tilted like a floor seen while
/// standing) under a light that circles, so colour, shine and bumps all show. A sphere pinches a flat
/// texture at its poles, which made every sample look like a pinwheel.
struct MaterialSphere: UIViewRepresentable {
    let dir: URL
    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = true
        v.autoenablesDefaultLighting = false
        v.antialiasingMode = .multisampling4X
        let s = SCNScene()
        let g = SCNPlane(width: 2, height: 2)
        let m = SCNMaterial()
        m.lightingModel = .physicallyBased
        m.diffuse.contents = UIImage(contentsOfFile: dir.appendingPathComponent("albedo.png").path)
        m.roughness.contents = UIImage(contentsOfFile: dir.appendingPathComponent("roughness.png").path)
        m.normal.contents = UIImage(contentsOfFile: dir.appendingPathComponent("normal.png").path)
        m.metalness.contents = 0.0
        for p in [m.diffuse, m.roughness, m.normal] {
            p.wrapS = .repeat; p.wrapT = .repeat
            p.contentsTransform = SCNMatrix4MakeScale(2, 2, 1)
            p.mipFilter = .linear
        }
        g.materials = [m]
        let patch = SCNNode(geometry: g)
        patch.eulerAngles = SCNVector3(-Float.pi / 2 * 0.62, 0, 0)          // tilted away, like a floor ahead of you
        s.rootNode.addChildNode(patch)
        // a light circling the patch: highlights sweep across, so shine (roughness) is visible
        let orbit = SCNNode()
        let key = SCNNode(); key.light = SCNLight(); key.light?.type = .omni; key.light?.intensity = 900
        key.position = SCNVector3(1.2, 1.0, 1.2)
        orbit.addChildNode(key)
        orbit.runAction(.repeatForever(.rotateBy(x: 0, y: CGFloat.pi * 2, z: 0, duration: 6)))
        s.rootNode.addChildNode(orbit)
        let amb = SCNNode(); amb.light = SCNLight(); amb.light?.type = .ambient; amb.light?.intensity = 300
        s.rootNode.addChildNode(amb)
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.position = SCNVector3(0, 0.15, 2.4)
        s.rootNode.addChildNode(cam)
        v.scene = s
        v.pointOfView = cam
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {}
}
