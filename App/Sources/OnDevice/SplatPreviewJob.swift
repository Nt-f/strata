import AVFoundation
import Compression
import SceneKit
import StrataCore
import SwiftUI

/// Instant splat preview: fuse LiDAR depth + video colour into ondevice/splat/preview.ply (3DGS format).
enum SplatPreviewJob {
    static func output(_ folder: URL) -> URL { folder.appendingPathComponent("ondevice/splat/preview.ply") }

    @MainActor static func start(folder: URL, name: String) {
        Jobs.shared.run(folder, kind: "splat", title: "Splat preview: \(name)") { report in
            try await run(folder: folder, report: report)
        }
    }

    struct DepthRec { var i: Int; var t: Double; var w: Int; var h: Int; var depth: [Float]; var conf: [UInt8]? }

    /// Reads depth.bin records (skips a truncated tail). `want` limits which frame indices are inflated.
    static func readDepth(_ url: URL, want: Set<Int>) throws -> [Int: DepthRec] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var out: [Int: DepthRec] = [:]
        var o = 0
        while o + 28 <= data.count {
            guard data[o] == 0x53, data[o + 1] == 0x44, data[o + 2] == 0x50, data[o + 3] == 0x31 else { break }
            let i = Int(data.le32(o + 4)), t = Double(bitPattern: data.le64(o + 8))
            let w = Int(data.le16(o + 16)), h = Int(data.le16(o + 18))
            let nd = Int(data.le32(o + 20)), nc = Int(data.le32(o + 24))
            let end = o + 28 + nd + nc
            guard end <= data.count else { break }
            if want.contains(i) {
                let dz = data.subdata(in: (o + 28)..<(o + 28 + nd))
                if let raw = inflate(dz, size: w * h * 2) {
                    var depth = [Float](repeating: 0, count: w * h)
                    raw.withUnsafeBytes { p in
                        for k in 0..<(w * h) { depth[k] = Float(Float16(bitPattern: p.loadUnaligned(fromByteOffset: 2 * k, as: UInt16.self))) }
                    }
                    var conf: [UInt8]?
                    if nc > 0, let c = inflate(data.subdata(in: (o + 28 + nd)..<end), size: w * h) { conf = [UInt8](c) }
                    out[i] = DepthRec(i: i, t: t, w: w, h: h, depth: depth, conf: conf)
                }
            }
            o = end
        }
        return out
    }

    static func inflate(_ src: Data, size: Int) -> Data? {
        var dst = Data(count: size)
        let n = dst.withUnsafeMutableBytes { d in
            src.withUnsafeBytes { s in
                compression_decode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, size,
                                          s.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n == size ? dst : nil
    }

    static func run(folder: URL, report: @escaping @Sendable (Double, String) -> Void) async throws -> String {
        report(0.02, "Reading poses…")
        guard let fd = try? Data(contentsOf: folder.appendingPathComponent("stream/frames.jsonl"), options: .mappedIfSafe) else {
            throw JobError("No stream/frames.jsonl")
        }
        struct F { var i: Int; var t: Double; var pose: [Double]; var K: [Double]; var w: Int; var h: Int }
        var all: [F] = []
        var firstT = Double.infinity
        for line in fd.split(separator: UInt8(ascii: "\n")) {
            guard let j = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let i = j["i"] as? Int, let t = (j["t"] as? NSNumber)?.doubleValue,
                  let pose = (j["pose"] as? [NSNumber])?.map(\.doubleValue), let K = (j["K"] as? [NSNumber])?.map(\.doubleValue),
                  let w = j["w"] as? Int, let h = j["h"] as? Int else { continue }
            firstT = min(firstT, t)
            guard (j["d"] as? Bool) == true, (j["track"] as? String) == "normal", (j["torch"] as? Int) != 1 else { continue }
            all.append(F(i: i, t: t, pose: pose, K: K, w: w, h: h))
        }
        guard !all.isEmpty else { throw JobError("No tracked frames with depth") }
        // ~360 frames spread over the take: more views per surface → cleaner colour and fewer holes
        let step = max(1, all.count / 360)
        let picked = stride(from: 0, to: all.count, by: step).map { all[$0] }
        let byT = Dictionary(uniqueKeysWithValues: picked.map { ($0.t, $0) })
        let times = picked.map(\.t).sorted()
        report(0.05, "Reading LiDAR depth…")
        let depth = try readDepth(folder.appendingPathComponent("stream/depth.bin"), want: Set(picked.map(\.i)))
        guard !depth.isEmpty else { throw JobError("stream/depth.bin has no matching depth") }

        let asset = AVURLAsset(url: folder.appendingPathComponent("stream/rgb.mov"))
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw JobError("No video") }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw JobError(reader.error?.localizedDescription ?? "Can't read the video") }
        // depth sampled 2×2 per LiDAR pixel with colour from the full-res video; cells sized to the scan so a
        // whole room stays within memory (an object or corner gets 6 mm, a big room 11 mm), and capped
        var lo = [Double](repeating: .infinity, count: 3), hi = [Double](repeating: -.infinity, count: 3)
        for f in picked { for a in 0..<3 { let c = f.pose[3 + 4 * a]; lo[a] = min(lo[a], c); hi[a] = max(hi[a], c) } }
        let span = (0..<3).map { hi[$0] - lo[$0] }.max() ?? 0          // camera path extent, metres
        let voxel = span < 1.5 ? 0.006 : span < 4 ? 0.008 : 0.011
        var fusion = SplatFusion(voxel: voxel, maxDepth: 4.5)
        fusion.maxCells = 1_500_000
        var next = 0, offset: Double?
        var used = 0
        while next < times.count, let sb = out.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let raw = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            if offset == nil { offset = raw - firstT }
            let pts = raw - (offset ?? 0)
            while next < times.count, times[next] < pts - 0.004 { next += 1 }
            guard next < times.count, abs(times[next] - pts) <= 0.004, let px = CMSampleBufferGetImageBuffer(sb),
                  let f = byT[times[next]], let d = depth[f.i] else { continue }
            next += 1
            CVPixelBufferLockBaseAddress(px, .readOnly)
            let base = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt8.self)
            let rb = CVPixelBufferGetBytesPerRow(px)
            let W = CVPixelBufferGetWidth(px), H = CVPixelBufferGetHeight(px)
            // K is for (f.w, f.h); the video is the same stream, but scale defensively
            let ks = [f.K[0] * Double(W) / Double(f.w), f.K[1] * Double(H) / Double(f.h), f.K[2] * Double(W) / Double(f.w), f.K[3] * Double(H) / Double(f.h)]
            fusion.add(depth: d.depth, conf: d.conf, w: d.w, h: d.h, K: ks, W: W, H: H, pose: f.pose, stride: 1, upsample: 2) { x, y in
                let p = base + y * rb + x * 4
                return (srgbToLinear(p[2]), srgbToLinear(p[1]), srgbToLinear(p[0]))
            }
            CVPixelBufferUnlockBaseAddress(px, .readOnly)
            used += 1
            report(0.1 + 0.8 * Double(next) / Double(times.count), "Fusing frame \(used)/\(times.count) · \(fusion.count) cells")
        }
        reader.cancelReading()
        let g = fusion.gaussians(minFrames: 2)
        guard !g.isEmpty else { throw JobError("Nothing fused (check that the take has depth)") }
        let url = output(folder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SplatFusion.ply(g).write(to: url)
        Diagnostics.log(String(format: "splat preview: %d splats, %.0f mm cells, %d frames, %d samples dropped at the cap",
                               g.count, voxel * 1000, used, fusion.droppedAtCap))
        return "\(g.count) splats from \(used) frames"
    }

    static let lut: [Float] = (0..<256).map { i in
        let c = Float(i) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }
    @inline(__always) static func srgbToLinear(_ b: UInt8) -> Float { lut[Int(b)] }
}

private extension Data {
    func le16(_ o: Int) -> UInt16 { UInt16(self[o]) | UInt16(self[o + 1]) << 8 }
    func le32(_ o: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[o + $1]) << (8 * $1) } }
    func le64(_ o: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(self[o + $1]) << (8 * $1) } }
}

/// Point-sprite viewer for the preview PLY (each splat drawn as a coloured disc).
struct SplatViewerScreen: View {
    let url: URL
    @State private var pointSize: Double = 4
    var body: some View {
        ZStack(alignment: .bottom) {
            SplatPointView(url: url, pointSize: pointSize).ignoresSafeArea()
            HStack {
                Image(systemName: "circle.fill").font(.caption2)
                Slider(value: $pointSize, in: 1...16)
                Image(systemName: "circle.fill").font(.title3)
            }
            .padding(10).background(.ultraThinMaterial, in: Capsule()).padding()
        }
        .navigationTitle("Splat preview")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SplatPointView: UIViewRepresentable {
    let url: URL
    let pointSize: Double
    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = true
        let scene = SCNScene()
        v.scene = scene
        let u = url
        DispatchQueue.global(qos: .userInitiated).async {
            guard let (pts, cols) = SplatPointView.read(u) else { return }
            let src = SCNGeometrySource(vertices: pts)
            let cd = cols.withUnsafeBufferPointer { Data(buffer: $0) }
            let cs = SCNGeometrySource(data: cd, semantic: .color, vectorCount: cols.count, usesFloatComponents: true,
                                       componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
            let idx = (0..<UInt32(pts.count)).map { $0 }
            let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .point,
                                        primitiveCount: pts.count, bytesPerIndex: 4)
            el.pointSize = 6
            el.minimumPointScreenSpaceRadius = 1
            el.maximumPointScreenSpaceRadius = 12
            let g = SCNGeometry(sources: [src, cs], elements: [el])
            let m = SCNMaterial(); m.lightingModel = .constant; g.materials = [m]
            DispatchQueue.main.async {
                let n = SCNNode(geometry: g); n.name = "splat"
                scene.rootNode.addChildNode(n)
                let (lo, hi) = n.boundingBox
                let c = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
                let r = max(0.5, simd_length(SIMD3<Float>(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)) / 2)
                let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zNear = 0.01; cam.camera?.zFar = Double(r) * 20
                cam.position = SCNVector3(c.x, c.y + r * 0.3, c.z + r * 1.2); cam.look(at: c)
                scene.rootNode.addChildNode(cam)
                v.pointOfView = cam
                ModelSceneView.turntable(v, around: c)
            }
        }
        return v
    }
    func updateUIView(_ v: SCNView, context: Context) {
        if let el = v.scene?.rootNode.childNode(withName: "splat", recursively: false)?.geometry?.elements.first {
            el.maximumPointScreenSpaceRadius = CGFloat(pointSize * 2)
            el.pointSize = CGFloat(pointSize)
        }
    }

    /// Reads x y z + f_dc (SH degree 0) of a 3DGS PLY written by SplatFusion (17 floats per vertex).
    static func read(_ url: URL) -> ([SCNVector3], [SIMD4<Float>])? {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe), let e = d.range(of: Data("end_header\n".utf8)) else { return nil }
        let header = String(decoding: d[..<e.lowerBound], as: UTF8.self)
        let props = header.split(separator: "\n").filter { $0.hasPrefix("property float ") }.map { String($0.dropFirst(15)) }
        guard let n = header.split(separator: "\n").first(where: { $0.hasPrefix("element vertex ") }).flatMap({ Int($0.dropFirst(15)) }),
              let ix = props.firstIndex(of: "x"), let ir = props.firstIndex(of: "f_dc_0") else { return nil }
        let stride = props.count * 4
        let base = e.upperBound
        guard d.count >= base + n * stride else { return nil }
        let c0: Float = 0.28209479177387814
        var pts = [SCNVector3](); pts.reserveCapacity(n)
        var cols = [SIMD4<Float>](); cols.reserveCapacity(n)
        d.withUnsafeBytes { p in
            for k in 0..<n {
                let o = base + k * stride
                func f(_ j: Int) -> Float { p.loadUnaligned(fromByteOffset: o + j * 4, as: Float.self) }
                pts.append(SCNVector3(f(ix), f(ix + 1), f(ix + 2)))
                func toSRGB(_ x: Float) -> Float { let l = max(0, min(1, x * c0 + 0.5)); return l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055 }
                cols.append(SIMD4(toSRGB(f(ir)), toSRGB(f(ir + 1)), toSRGB(f(ir + 2)), 1))
            }
        }
        return (pts, cols)
    }
}
