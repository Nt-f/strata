import Foundation

/// Upright (gravity-aligned) oriented box: what the agent needs to place and size an object.
/// World frame: ARKit (+Y up, metres). `yaw` is a right-handed rotation about +Y:
/// local x = (cos yaw, 0, −sin yaw), local z = (sin yaw, 0, cos yaw). See docs/FORMAT.md.
public struct UprightBox: Equatable, Sendable, Codable {
    public var center: [Double]     // x y z (box centre, not the base)
    public var size: [Double]       // width (local x) ≥ depth (local z); height (y)
    public var yaw: Double          // radians, (−π/2, π/2]
    public var supportY: Double     // height of the surface it rests on
    public var points: Int          // points used

    public init(center: [Double], size: [Double], yaw: Double, supportY: Double, points: Int) {
        self.center = center; self.size = size; self.yaw = yaw; self.supportY = supportY; self.points = points
    }

    /// World position of a corner; signs ∈ {−1, +1} along local x, y, z.
    public func corner(_ sx: Double, _ sy: Double, _ sz: Double) -> Vec3 {
        let c = cos(yaw), s = sin(yaw)
        let hx = sx * size[0] / 2, hy = sy * size[1] / 2, hz = sz * size[2] / 2
        return Vec3(center[0] + hx * c + hz * s, center[1] + hy, center[2] - hx * s + hz * c)
    }
}

/// Fits an upright box to scan points around a tapped object.
///
/// 1. Points in a vertical cylinder around the seed.
/// 2. Support = the highest dense, wide horizontal layer below the seed (floor, or a table top
///    when the object stands on a table).
/// 3. Walls = big vertical planes running across the cylinder; their points are removed.
/// 4. The object = the 3-D connected component (voxel flood fill) containing the seed, so
///    neighbours that don't touch it are dropped.
/// 5. Orientation = the minimum-area footprint rectangle (robust to seeing only two faces),
///    extents from 0.5/99.5 percentiles.
public enum BoxFitter {
    public static func fit(points: [Vec3], seed: Vec3, radius: Double, minPoints: Int = 60) -> UprightBox? {
        var near = points.filter { p in
            let dx = p.x - seed.x, dz = p.z - seed.z
            return dx * dx + dz * dz <= radius * radius && abs(p.y - seed.y) < 2.5
        }
        guard near.count >= minPoints else { return nil }
        let support = supportHeight(near, seedY: seed.y)
        near = near.filter { $0.y > support + 0.015 }
        near = removeWalls(near, radius: radius)
        let body = component(near, seed: seed, voxel: 0.03)
        guard body.count >= minPoints / 2 else { return nil }
        return box(body, support: support)
    }

    // MARK: steps

    static func pct(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let i = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * q).rounded())))
        return sorted[i]
    }

    /// Highest horizontal layer below the seed that is dense (≥ 4 % of the cylinder's points, 1 cm
    /// bins, merged with neighbours) and wide (its points spread ≥ 25 cm). Falls back to the lowest points.
    static func supportHeight(_ pts: [Vec3], seedY: Double) -> Double {
        let below = pts.filter { $0.y < seedY - 0.02 }
        guard below.count >= 20 else { return (pts.map(\.y).min() ?? seedY) }
        var bins: [Int: [Vec3]] = [:]
        for p in below { bins[Int((p.y / 0.01).rounded(.down)), default: []].append(p) }
        let need = max(20, pts.count / 25)
        for k in bins.keys.sorted(by: >) {
            let layer = (bins[k - 1] ?? []) + (bins[k] ?? []) + (bins[k + 1] ?? [])
            guard layer.count >= need else { continue }
            let xs = layer.map(\.x).sorted(), zs = layer.map(\.z).sorted()
            let spread = max(pct(xs, 0.95) - pct(xs, 0.05), pct(zs, 0.95) - pct(zs, 0.05))
            guard spread >= 0.25 else { continue }
            let best = [k - 1, k, k + 1].max { (bins[$0]?.count ?? 0) < (bins[$1]?.count ?? 0) }!
            return pct((bins[best] ?? []).map(\.y).sorted(), 0.5)
        }
        return pct(below.map(\.y).sorted(), 0.02)
    }

    /// Removes up to two vertical planes that run across most of the cylinder (walls, cupboard
    /// fronts behind the object). A plane counts as a wall when its inliers span ≥ 1.5 × radius
    /// horizontally; an object's own face is shorter than that when radius > object size.
    static func removeWalls(_ pts: [Vec3], radius: Double) -> [Vec3] {
        var rest = pts
        var rng = SplitMix(seed: 0x5eed)
        for _ in 0..<2 {
            guard rest.count >= 40 else { break }
            var bestIn: [Int] = []
            for _ in 0..<200 {
                let a = rest[Int(rng.next() % UInt64(rest.count))], b = rest[Int(rng.next() % UInt64(rest.count))]
                let dx = b.x - a.x, dz = b.z - a.z
                let l = (dx * dx + dz * dz).squareRoot()
                guard l > 0.1 else { continue }
                let nx = -dz / l, nz = dx / l
                var inl: [Int] = []
                for (i, p) in rest.enumerated() where abs((p.x - a.x) * nx + (p.z - a.z) * nz) < 0.02 { inl.append(i) }
                if inl.count > bestIn.count { bestIn = inl }
            }
            guard bestIn.count >= 30 else { break }
            let ps = bestIn.map { rest[$0] }
            let (dx, dz) = principalXZ(ps)
            let along = ps.map { $0.x * dx + $0.z * dz }.sorted()
            guard pct(along, 0.98) - pct(along, 0.02) >= 1.5 * radius else { break }
            let drop = Set(bestIn)
            rest = rest.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
        }
        return rest
    }

    static func principalXZ(_ ps: [Vec3]) -> (Double, Double) {
        let n = Double(ps.count)
        let mx = ps.reduce(0) { $0 + $1.x } / n, mz = ps.reduce(0) { $0 + $1.z } / n
        var sxx = 0.0, szz = 0.0, sxz = 0.0
        for p in ps { let a = p.x - mx, b = p.z - mz; sxx += a * a; szz += b * b; sxz += a * b }
        let th = 0.5 * atan2(2 * sxz, sxx - szz)
        return (cos(th), sin(th))
    }

    /// Voxel component containing (or nearest to) the seed; gaps of one voxel are bridged.
    static func component(_ pts: [Vec3], seed: Vec3, voxel: Double) -> [Vec3] {
        guard !pts.isEmpty else { return [] }
        struct K: Hashable { var x, y, z: Int }
        func key(_ p: Vec3) -> K {
            K(x: Int((p.x / voxel).rounded(.down)), y: Int((p.y / voxel).rounded(.down)), z: Int((p.z / voxel).rounded(.down)))
        }
        func d2(_ a: Vec3) -> Double { (a.x - seed.x) * (a.x - seed.x) + (a.y - seed.y) * (a.y - seed.y) + (a.z - seed.z) * (a.z - seed.z) }
        var cells: [K: [Int]] = [:]
        for (i, p) in pts.enumerated() { cells[key(p), default: []].append(i) }
        var start = key(seed)
        if cells[start] == nil { start = key(pts.min { d2($0) < d2($1) }!) }
        var seen: Set<K> = [start]
        var stack = [start]
        var out: [Int] = []
        while let c = stack.popLast() {
            out += cells[c] ?? []
            for dx in -2...2 { for dy in -2...2 { for dz in -2...2 {
                let n = K(x: c.x + dx, y: c.y + dy, z: c.z + dz)
                if cells[n] != nil, !seen.contains(n) { seen.insert(n); stack.append(n) }
            } } }
        }
        return out.map { pts[$0] }
    }

    /// Minimum-area footprint rectangle (0.5° search over 90°) with robust extents.
    static func box(_ body: [Vec3], support: Double) -> UprightBox {
        let lo = 0.005, hi = 0.995
        // local x = (c, 0, −s), local z = (s, 0, c): u = p·x̂, v = p·ẑ
        func extents(_ yaw: Double) -> (u0: Double, u1: Double, v0: Double, v1: Double) {
            let c = cos(yaw), s = sin(yaw)
            let u = body.map { $0.x * c - $0.z * s }.sorted()
            let v = body.map { $0.x * s + $0.z * c }.sorted()
            return (pct(u, lo), pct(u, hi), pct(v, lo), pct(v, hi))
        }
        var best = (area: Double.infinity, yaw: 0.0)
        for step in 0..<180 {
            let th = Double(step) * 0.5 * .pi / 180
            let e = extents(th)
            let area = (e.u1 - e.u0) * (e.v1 - e.v0)
            if area < best.area { best = (area, th) }
        }
        var yaw = best.yaw
        var e = extents(yaw)
        if e.v1 - e.v0 > e.u1 - e.u0 { yaw += .pi / 2; e = extents(yaw) }   // width (x) ≥ depth (z)
        while yaw > .pi / 2 { yaw -= .pi }
        while yaw <= -.pi / 2 { yaw += .pi }
        e = extents(yaw)
        let c = cos(yaw), s = sin(yaw)
        let cu = (e.u0 + e.u1) / 2, cv = (e.v0 + e.v1) / 2
        let top = pct(body.map(\.y).sorted(), hi)
        let h = max(0.005, top - support)
        return UprightBox(center: [cu * c + cv * s, support + h / 2, -cu * s + cv * c], size: [e.u1 - e.u0, h, e.v1 - e.v0],
                          yaw: yaw, supportY: support, points: body.count)
    }
}

/// Small deterministic PRNG (tests and RANSAC must be reproducible).
public struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
