import Foundation

/// Decides when to fire an automatic full-resolution still while recording.
/// Fires once the camera has moved `stride` metres or turned `strideAngle` radians since the
/// last still, but only while it is steady enough for a sharp frame.
public struct StillTrigger: Sendable {
    public var stride: Double
    public var strideAngle: Double
    public var maxAngSpeed: Double     // rad/s
    public var maxLinSpeed: Double     // m/s
    public var minInterval: Double     // s
    private var lastPose: Pose?
    private var lastTime = -Double.infinity
    public private(set) var count = 0

    public init(stride: Double = 0.15, strideAngle: Double = 10 * .pi / 180,
                maxAngSpeed: Double = 0.35, maxLinSpeed: Double = 0.35, minInterval: Double = 0.4) {
        self.stride = stride; self.strideAngle = strideAngle; self.maxAngSpeed = maxAngSpeed
        self.maxLinSpeed = maxLinSpeed; self.minInterval = minInterval
    }

    /// Progress toward the next still, 0…1+ (for the UI ring).
    public func progress(pose: Pose) -> Double {
        guard let l = lastPose else { return 1 }
        return max(pose.distance(to: l) / stride, pose.angle(to: l) / strideAngle)
    }

    public func shouldFire(t: Double, pose: Pose, tracking: Bool, angSpeed: Double, linSpeed: Double) -> Bool {
        guard tracking, t - lastTime >= minInterval, angSpeed <= maxAngSpeed, linSpeed <= maxLinSpeed else { return false }
        return progress(pose: pose) >= 1
    }

    public mutating func didFire(t: Double, pose: Pose) {
        lastPose = pose
        lastTime = t
        count += 1
    }
}

/// Voxel coverage map: which surfaces have been seen, and from how many distinct directions.
/// Splats need every surface seen from several angles; this drives the heat-map overlay and
/// the "go look over there" hint.
public final class CoverageMap {
    public struct Cell { public var hits: UInt32; public var dirs: UInt32 }
    public let voxel: Double
    public let wantDirections: Int
    public private(set) var cells: [Int64: Cell] = [:]
    private static let bins: [Vec3] = {            // 26 directions: cube faces, edges and corners
        var b: [Vec3] = []
        for x in -1...1 { for y in -1...1 { for z in -1...1 where !(x == 0 && y == 0 && z == 0) {
            b.append(Vec3(Double(x), Double(y), Double(z)).normalized)
        } } }
        return b
    }()

    public init(voxel: Double = 0.10, wantDirections: Int = 5) {
        self.voxel = voxel
        self.wantDirections = wantDirections
    }

    @inline(__always) func key(_ p: Vec3) -> Int64 {
        let x = Int64(floor(p.x / voxel)) & 0x1fffff, y = Int64(floor(p.y / voxel)) & 0x1fffff, z = Int64(floor(p.z / voxel)) & 0x1fffff
        return (x << 42) | (y << 21) | z
    }

    public func center(of key: Int64) -> Vec3 {
        func s(_ v: Int64) -> Double { Double(v >= 0x100000 ? v - 0x200000 : v) }
        return Vec3((s((key >> 42) & 0x1fffff) + 0.5) * voxel, (s((key >> 21) & 0x1fffff) + 0.5) * voxel, (s(key & 0x1fffff) + 0.5) * voxel)
    }

    static func bin(_ d: Vec3) -> Int {
        var best = 0, bestDot = -2.0
        for (i, b) in bins.enumerated() { let v = b.dot(d); if v > bestDot { bestDot = v; best = i } }
        return best
    }

    /// Adds world points observed from `camera` (world position).
    public func insert(points: [Vec3], camera: Vec3) {
        for p in points {
            let k = key(p)
            let bit = UInt32(1) << UInt32(CoverageMap.bin((camera - p).normalized))
            if var c = cells[k] {
                c.hits &+= 1
                c.dirs |= bit
                cells[k] = c
            } else {
                cells[k] = Cell(hits: 1, dirs: bit)
            }
        }
    }

    /// 0…1 per cell: distinct viewing directions relative to the goal.
    public func score(_ c: Cell) -> Double { min(1, Double(c.dirs.nonzeroBitCount) / Double(wantDirections)) }

    /// Fraction of seen cells that are well covered.
    public var coverage: Double {
        guard !cells.isEmpty else { return 0 }
        return Double(cells.values.filter { score($0) >= 1 }.count) / Double(cells.count)
    }

    /// World direction (unit, horizontal) from the camera toward the bulk of under-covered cells
    /// within `radius`, or nil if everything nearby is covered.
    public func hint(from camera: Vec3, radius: Double = 4) -> Vec3? {
        var acc = Vec3.zero, n = 0
        for (k, c) in cells where score(c) < 0.6 {
            let p = center(of: k), d = p - camera
            let l = d.length
            if l < radius && l > 0.3 { acc = acc + d * (1 / l); n += 1 }
        }
        guard n >= 20 else { return nil }
        let h = Vec3(acc.x, 0, acc.z)
        return h.length > 1e-6 ? h.normalized : nil
    }

    public func removeAll() { cells.removeAll(keepingCapacity: true) }
}
