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

    struct Frame { var i: Int; var t: Double; var pose: [Double]; var K: [Double]; var w: Int; var h: Int; var blur: Double; var torch: Int?; var settling: Bool; var normal: Bool
        var ang = 0.0, lin = 0.0
        /// Barely moving: no motion blur, and the pose is reliable.
        var still: Bool { ang < 0.35 && lin < 0.15 } }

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
        // ARKit keeps tracking while it looks for the project's room ("limited:relocalizing"): those poses
        // agree with the sample square, which was marked in the same session. When relocalization succeeds
        // the world frame jumps, so only frames before the first relocalizing <-> normal switch are used.
        var segment: Bool?                      // true = relocalizing frames, false = normal frames
        var switched = false
        var nReloc = 0
        for line in fd.split(separator: UInt8(ascii: "\n")) {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let i = j["i"] as? Int, let t = (j["t"] as? NSNumber)?.doubleValue,
                  let pose = (j["pose"] as? [NSNumber])?.map(\.doubleValue), let K = (j["K"] as? [NSNumber])?.map(\.doubleValue),
                  let w = j["w"] as? Int, let h = j["h"] as? Int else { continue }
            firstT = min(firstT, t)
            let f = Frame(i: i, t: t, pose: pose, K: K, w: w, h: h, blur: (j["blur"] as? NSNumber)?.doubleValue ?? 0,
                          torch: j["torch"] as? Int, settling: (j["torch_settling"] as? Bool) ?? false,
                          normal: ["normal", "limited:relocalizing"].contains((j["track"] as? String) ?? ""),
                          ang: (j["ang"] as? NSNumber)?.doubleValue ?? 0, lin: (j["lin"] as? NSNumber)?.doubleValue ?? 0)
            if f.normal, !switched {
                let reloc = (j["track"] as? String) == "limited:relocalizing"
                if segment == nil { segment = reloc } else if segment != reloc { switched = true }
            }
            // ambient frames only (torch off or no torch), tracked, whole square in view
            guard f.normal, !switched, f.torch != 1, !f.settling, pose.count == 16,
                  MaterialPreview.imageCorners(plane, pose: pose, K: K, w: w, h: h) != nil,
                  let b = MaterialPreview.bin(plane, camera: Vec3(pose[3], pose[7], pose[11])) else { continue }
            frames[i] = f
            if segment == true { nReloc += 1 }
            cands.append(.init(index: i, bin: b, sharpness: -f.blur))
        }
        // prefer frames taken while the phone was held still (sharper, better poses) when there are enough
        let still = cands.filter { frames[$0.index]?.still ?? false }
        let pool = Set(still.map(\.bin)).count >= 3 && still.count >= 6 ? still : cands
        let chosen = MaterialPreview.select(pool, perBin: 4, maxTotal: 36)
        Diagnostics.log("material preview: \(cands.count) candidate frames (\(nReloc) while relocalizing\(switched ? ", stopped at the world-frame jump" : "")), \(chosen.count) chosen")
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
        if !maps.sharpAlbedo.isEmpty {
            try writePNG(MaterialPreview.srgb8(maps.sharpAlbedo), n: n, channels: 3, to: d.appendingPathComponent("albedo_sharp.png"))
            try writePNG(MaterialPreview.srgb8(maps.sharpNormal, gamma: false), n: n, channels: 3, to: d.appendingPathComponent("normal_sharp.png"))
        }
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

/// How the preview is shown, chosen by the user; saved next to the maps (ondevice/material/look.json)
/// so the choices stay, and so the PC can read the intended tile size and pattern direction.
struct MaterialLook: Codable, Equatable {
    var source = "blend"          // "blend" (median of all views) | "sharp" (sharpest single view)
    var rotation = 0.0            // degrees, pattern direction on the patch
    var tileCm = 30.0             // real size of one tile of the texture
    var light = 1.0               // preview light, 0.2…2
    var shine = true              // use the roughness map
    var bumps = true              // use the normal map

    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("look.json") }
    static func load(_ dir: URL, sampleCm: Double) -> MaterialLook {
        if let d = try? Data(contentsOf: url(dir)), let l = try? JSONDecoder().decode(MaterialLook.self, from: d) { return l }
        var l = MaterialLook()
        l.tileCm = sampleCm
        return l
    }
    func save(_ dir: URL) {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? e.encode(self).write(to: MaterialLook.url(dir))
    }
}

/// The preview maps, a lit floor patch wearing them, and the controls.
struct MaterialPreviewImages: View {
    let folder: URL
    @ObservedObject private var jobs = Jobs.shared
    var body: some View {
        let d = MaterialPreviewJob.dir(folder)
        if FileManager.default.fileExists(atPath: d.appendingPathComponent("albedo.png").path) {
            MaterialPreviewPanel(dir: d)
                .id(jobs.job(folder, "materialpreview")?.status ?? "")
        }
    }
}

struct MaterialPreviewPanel: View {
    let dir: URL
    @State private var look = MaterialLook()
    @State private var sampleCm = 30.0
    @State private var hasSharp = false
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MaterialPatchView(dir: dir, look: look)
                .frame(height: 240)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            if loaded { controls }
            maps
        }
        .onAppear(perform: load)
        .onChange(of: look) { _, l in l.save(dir) }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasSharp {
                Picker("Texture", selection: $look.source) {
                    Text("Blend of all views").tag("blend")
                    Text("Sharpest photo").tag("sharp")
                }
                .pickerStyle(.segmented)
            }
            row("sun.max", "Light") { Slider(value: $look.light, in: 0.2...2) }
            row("rotate.right", "Turn \(Int(look.rotation))°") {
                HStack {
                    Slider(value: $look.rotation, in: -180...180, step: 1)
                    Button("90°") { look.rotation = look.rotation >= 90 ? look.rotation - 270 : look.rotation + 90 }
                        .buttonStyle(.bordered).font(.caption)
                }
            }
            row("ruler", "Tile \(Int(look.tileCm)) cm") { Slider(value: $look.tileCm, in: 5...200, step: 1) }
            HStack {
                Toggle("Shine", isOn: $look.shine)
                Toggle("Bumps", isOn: $look.bumps)
            }
            .font(.callout)
            Text("Sample measured \(Int(sampleCm.rounded())) cm across. Drag the preview to look around.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row<C: View>(_ icon: String, _ label: String, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 20)
            Text(label).font(.caption.monospacedDigit()).frame(width: 84, alignment: .leading)
            c()
        }
    }

    private var maps: some View {
        HStack(spacing: 6) {
            ForEach(MaterialPatchView.files(look), id: \.self) { f in
                VStack(spacing: 2) {
                    if let ui = UIImage(contentsOfFile: dir.appendingPathComponent(f).path) {
                        Image(uiImage: ui).resizable().aspectRatio(1, contentMode: .fit).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                    Text(MaterialPatchView.label(f)).font(.caption2)
                }
            }
        }
    }

    private func load() {
        if let d = try? Data(contentsOf: dir.appendingPathComponent("preview.json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let m = (j["size_m"] as? NSNumber)?.doubleValue {
            sampleCm = m * 100
        }
        hasSharp = FileManager.default.fileExists(atPath: dir.appendingPathComponent("albedo_sharp.png").path)
        look = MaterialLook.load(dir, sampleCm: sampleCm)
        if !hasSharp { look.source = "blend" }
        loaded = true
    }
}

/// The maps on a 1.2 m floor patch, tilted like a floor seen while standing, under a soft light that
/// circles so shine and bumps show.
struct MaterialPatchView: UIViewRepresentable {
    let dir: URL
    let look: MaterialLook
    static let patchM = 1.2

    static func files(_ l: MaterialLook) -> [String] {
        let sharp = l.source == "sharp"
        return [sharp ? "albedo_sharp.png" : "albedo.png", "roughness.png", sharp ? "normal_sharp.png" : "normal.png"]
    }
    static func label(_ f: String) -> String {
        f.hasPrefix("albedo") ? "colour" : f.hasPrefix("rough") ? "roughness" : "normal"
    }

    final class Coord {
        let material = SCNMaterial()
        let key = SCNLight(), fill = SCNLight()
        var shown: [String] = []
    }
    func makeCoordinator() -> Coord { Coord() }

    func makeUIView(context: Context) -> SCNView {
        let c = context.coordinator
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = true
        v.autoenablesDefaultLighting = false
        v.antialiasingMode = .multisampling4X
        let s = SCNScene()
        let g = SCNPlane(width: CGFloat(Self.patchM), height: CGFloat(Self.patchM))
        c.material.lightingModel = .physicallyBased
        c.material.metalness.contents = 0.0
        for p in [c.material.diffuse, c.material.roughness, c.material.normal] {
            p.wrapS = .repeat; p.wrapT = .repeat
            p.mipFilter = .linear
        }
        g.materials = [c.material]
        let patch = SCNNode(geometry: g)
        patch.eulerAngles = SCNVector3(-Float.pi / 2 * 0.62, 0, 0)
        s.rootNode.addChildNode(patch)
        let orbit = SCNNode()
        let key = SCNNode(); key.light = c.key; c.key.type = .omni
        key.position = SCNVector3(0.8, 0.9, 0.8)
        orbit.addChildNode(key)
        orbit.runAction(.repeatForever(.rotateBy(x: 0, y: CGFloat.pi * 2, z: 0, duration: 8)))
        s.rootNode.addChildNode(orbit)
        let amb = SCNNode(); amb.light = c.fill; c.fill.type = .ambient
        s.rootNode.addChildNode(amb)
        let cam = SCNNode(); cam.camera = SCNCamera(); cam.position = SCNVector3(0, 0.1, 1.45)
        s.rootNode.addChildNode(cam)
        v.scene = s
        v.pointOfView = cam
        ModelSceneView.turntable(v, around: SCNVector3(0, 0, 0))
        apply(c)
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) { apply(context.coordinator) }

    private func apply(_ c: Coord) {
        let f = Self.files(look)
        if c.shown != f {
            c.shown = f
            c.material.diffuse.contents = UIImage(contentsOfFile: dir.appendingPathComponent(f[0]).path)
        }
        if look.shine {
            c.material.roughness.contents = UIImage(contentsOfFile: dir.appendingPathComponent(f[1]).path)
        } else {
            c.material.roughness.contents = NSNumber(value: 0.85)
        }
        if look.bumps {
            c.material.normal.contents = UIImage(contentsOfFile: dir.appendingPathComponent(f[2]).path)
        } else {
            c.material.normal.contents = nil
        }
        // tiles across the patch, then the pattern turned about the patch centre
        let reps = Float(Self.patchM * 100 / max(1, look.tileCm))
        var t = SCNMatrix4MakeTranslation(-0.5, -0.5, 0)
        t = SCNMatrix4Mult(t, SCNMatrix4MakeRotation(Float(look.rotation * .pi / 180), 0, 0, 1))
        t = SCNMatrix4Mult(t, SCNMatrix4MakeScale(reps, reps, 1))
        for p in [c.material.diffuse, c.material.roughness, c.material.normal] { p.contentsTransform = t }
        // soft enough that light materials (white oak, pale tile) don't burn out at the default
        c.key.intensity = CGFloat(380 * look.light)
        c.fill.intensity = CGFloat(160 * look.light)
    }
}
