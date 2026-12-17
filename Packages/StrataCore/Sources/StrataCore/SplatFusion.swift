import Foundation

/// Instant splat preview on the phone: LiDAR depth back-projected with the frame poses, coloured from the
/// RGB frames and fused in a voxel hash, written as a standard 3DGS PLY (SH degree 0). Not optimised: it is
/// a preview, and a dense, metric, well-coloured initialisation the PC trainer can start from.
public struct SplatFusion {
    public struct Gaussian: Sendable, Equatable {
        public var p: Vec3
        public var rgb: (Float, Float, Float)
        public var scale: Float          // metres (isotropic)
        public var opacity: Float        // 0…1
        public static func == (a: Gaussian, b: Gaussian) -> Bool { a.p == b.p && a.scale == b.scale && a.opacity == b.opacity }
    }

    struct Cell { var sx = 0.0, sy = 0.0, sz = 0.0, r: Float = 0, g: Float = 0, b: Float = 0, n: Int32 = 0, frames: Int32 = 0, lastFrame: Int32 = -1 }

    public let voxel: Double
    public let maxDepth: Double
    public private(set) var framesAdded = 0
    /// No new cells past this many (existing ones keep averaging): bounds memory and the PLY size.
    public var maxCells = Int.max
    /// Samples dropped because the cap was reached.
    public private(set) var droppedAtCap = 0
    private var cells: [Int64: Cell] = [:]

    public init(voxel: Double = 0.015, maxDepth: Double = 4.0) { self.voxel = voxel; self.maxDepth = maxDepth }

    public var count: Int { cells.count }

    private func key(_ p: Vec3) -> Int64 {
        let x = Int64((p.x / voxel).rounded(.down)) & 0x1FFFFF, y = Int64((p.y / voxel).rounded(.down)) & 0x1FFFFF, z = Int64((p.z / voxel).rounded(.down)) & 0x1FFFFF
        return (x << 42) | (y << 21) | z
    }

    /// depth: w×h metres (0 / non-finite = none); conf: w×h (0 low, 1 medium, 2 high) or nil;
    /// K: fx fy cx cy for the RGB image W×H; pose: camera→world row-major; color(x, y) in RGB pixels → linear RGB.
    /// `stride` subsamples depth pixels. `upsample` > 1 samples up×up points per depth pixel, depth
    /// interpolated bilinearly from its 2×2 neighbours and colour from the full-resolution image there
    /// (LiDAR depth is 256×192; the colour is ~7× finer). Across depth edges (neighbours more than
    /// `edgeRatio` apart) only the pixel centre is used, so no points float between foreground and background.
    public mutating func add(depth: [Float], conf: [UInt8]?, w: Int, h: Int, K: [Double], W: Int, H: Int,
                             pose: [Double], stride: Int = 2, minConfidence: UInt8 = 1, upsample: Int = 1,
                             edgeRatio: Double = 0.03,
                             color: (Int, Int) -> (Float, Float, Float)) {
        guard depth.count == w * h, K.count >= 4, pose.count == 16 else { return }
        let sx = Double(w) / Double(W), sy = Double(h) / Double(H)
        let fx = K[0] * sx, fy = K[1] * sy, cx = K[2] * sx, cy = K[3] * sy
        let f = Int32(framesAdded)
        framesAdded += 1
        let up = max(1, upsample)
        func ok(_ i: Int) -> Bool {
            let d = Double(depth[i])
            return d.isFinite && d > 0.1 && d < maxDepth && (conf?[i] ?? 2) >= minConfidence
        }
        func insert(_ uf: Double, _ vf: Double, _ d: Double) {
            // uf, vf: continuous depth-pixel coordinates (pixel centres at +0.5)
            let xc = (uf - cx) / fx * d, yc = -(vf - cy) / fy * d, zc = -d
            let p = Vec3(pose[0] * xc + pose[1] * yc + pose[2] * zc + pose[3],
                         pose[4] * xc + pose[5] * yc + pose[6] * zc + pose[7],
                         pose[8] * xc + pose[9] * yc + pose[10] * zc + pose[11])
            let px = min(W - 1, max(0, Int(uf / sx))), py = min(H - 1, max(0, Int(vf / sy)))
            let c = color(px, py)
            let k = key(p)
            let existing = cells[k]
            if existing == nil, cells.count >= maxCells { droppedAtCap += 1; return }
            var cell = existing ?? Cell()
            cell.sx += p.x; cell.sy += p.y; cell.sz += p.z
            cell.r += c.0; cell.g += c.1; cell.b += c.2
            cell.n += 1
            if cell.lastFrame != f { cell.frames += 1; cell.lastFrame = f }
            cells[k] = cell
        }
        var v = 0
        while v < h {
            var u = 0
            while u < w {
                let i = v * w + u
                if ok(i) {
                    let d0 = Double(depth[i])
                    // the 2×2 block from this pixel centre to the next ones: interpolate inside it when flat
                    if up > 1, u + 1 < w, v + 1 < h, ok(i + 1), ok(i + w), ok(i + w + 1) {
                        let d1 = Double(depth[i + 1]), d2 = Double(depth[i + w]), d3 = Double(depth[i + w + 1])
                        let lo = min(d0, d1, d2, d3), hi = max(d0, d1, d2, d3)
                        if hi - lo <= edgeRatio * lo {
                            for b in 0..<up {
                                let ty = Double(b) / Double(up)
                                for a in 0..<up {
                                    let tx = Double(a) / Double(up)
                                    let d = (d0 * (1 - tx) + d1 * tx) * (1 - ty) + (d2 * (1 - tx) + d3 * tx) * ty
                                    insert(Double(u) + 0.5 + tx, Double(v) + 0.5 + ty, d)
                                }
                            }
                            u += stride
                            continue
                        }
                    }
                    insert(Double(u) + 0.5, Double(v) + 0.5, d0)
                }
                u += stride
            }
            v += stride
        }
    }

    /// Cells seen in at least `minFrames` frames (drops one-off depth noise).
    public func gaussians(minFrames: Int = 2) -> [Gaussian] {
        var out: [Gaussian] = []
        out.reserveCapacity(cells.count)
        for c in cells.values where c.frames >= minFrames {
            let n = Double(c.n), nf = Float(c.n)
            let conf = min(1, Float(c.frames) / 6)
            out.append(Gaussian(p: Vec3(c.sx / n, c.sy / n, c.sz / n), rgb: (c.r / nf, c.g / nf, c.b / nf),
                                scale: Float(voxel) * 0.6, opacity: 0.55 + 0.4 * conf))
        }
        return out
    }

    /// Standard 3DGS binary PLY: x y z nx ny nz f_dc_0..2 opacity(logit) scale_0..2(log) rot_0..3 (w x y z).
    public static func ply(_ g: [Gaussian]) -> Data {
        let props = ["x", "y", "z", "nx", "ny", "nz", "f_dc_0", "f_dc_1", "f_dc_2", "opacity", "scale_0", "scale_1", "scale_2", "rot_0", "rot_1", "rot_2", "rot_3"]
        var d = Data("ply\nformat binary_little_endian 1.0\ncomment Strata on-device splat preview (ARKit world, metres, +Y up)\nelement vertex \(g.count)\n".utf8)
        for p in props { d.append(Data("property float \(p)\n".utf8)) }
        d.append(Data("end_header\n".utf8))
        d.reserveCapacity(d.count + g.count * props.count * 4)
        let c0: Float = 0.28209479177387814
        func put(_ x: Float) { withUnsafeBytes(of: x.bitPattern.littleEndian) { d.append(contentsOf: $0) } }
        for s in g {
            put(Float(s.p.x)); put(Float(s.p.y)); put(Float(s.p.z)); put(0); put(0); put(0)
            put((s.rgb.0 - 0.5) / c0); put((s.rgb.1 - 0.5) / c0); put((s.rgb.2 - 0.5) / c0)
            let o = min(max(s.opacity, 1e-4), 1 - 1e-4)
            put(log(o / (1 - o)))
            let ls = log(max(s.scale, 1e-6)); put(ls); put(ls); put(ls)
            put(1); put(0); put(0); put(0)
        }
        return d
    }
}
