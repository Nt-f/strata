import Foundation

/// Minimal 3-vector (Double). The app converts from/to simd at the boundary.
public struct Vec3: Equatable, Sendable {
    public var x, y, z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
    public static let zero = Vec3(0, 0, 0)
    public static func + (a: Vec3, b: Vec3) -> Vec3 { Vec3(a.x + b.x, a.y + b.y, a.z + b.z) }
    public static func - (a: Vec3, b: Vec3) -> Vec3 { Vec3(a.x - b.x, a.y - b.y, a.z - b.z) }
    public static func * (a: Vec3, s: Double) -> Vec3 { Vec3(a.x * s, a.y * s, a.z * s) }
    public func dot(_ b: Vec3) -> Double { x * b.x + y * b.y + z * b.z }
    public var length: Double { dot(self).squareRoot() }
    public func cross(_ b: Vec3) -> Vec3 { Vec3(y * b.z - z * b.y, z * b.x - x * b.z, x * b.y - y * b.x) }
    public var normalized: Vec3 { let l = length; return l > 0 ? self * (1 / l) : self }
}

/// Rigid 4×4 transform, row-major, Double. Matches the bundle format's `pose` field.
public struct Pose: Equatable, Sendable {
    public var m: [Double]   // 16, row-major

    public init(rowMajor m: [Double]) {
        precondition(m.count == 16)
        self.m = m
    }

    /// From simd's column-major storage (`simd_float4x4.columns` flattened).
    public init(columnMajor c: [Float]) {
        precondition(c.count == 16)
        var r = [Double](repeating: 0, count: 16)
        for col in 0..<4 { for row in 0..<4 { r[row * 4 + col] = Double(c[col * 4 + row]) } }
        m = r
    }

    public static let identity = Pose(rowMajor: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])

    public subscript(row: Int, col: Int) -> Double { m[row * 4 + col] }
    public var translation: Vec3 { Vec3(m[3], m[7], m[11]) }
    /// Camera viewing direction for an ARKit camera (looks down −Z).
    public var forward: Vec3 { Vec3(-m[2], -m[6], -m[10]) }

    public static func * (a: Pose, b: Pose) -> Pose {
        var r = [Double](repeating: 0, count: 16)
        for i in 0..<4 { for j in 0..<4 {
            var s = 0.0
            for k in 0..<4 { s += a.m[i * 4 + k] * b.m[k * 4 + j] }
            r[i * 4 + j] = s
        } }
        return Pose(rowMajor: r)
    }

    /// Inverse of a rigid transform.
    public var rigidInverse: Pose {
        var r = [Double](repeating: 0, count: 16)
        for i in 0..<3 { for j in 0..<3 { r[i * 4 + j] = m[j * 4 + i] } }
        let t = translation
        for i in 0..<3 { r[i * 4 + 3] = -(r[i * 4] * t.x + r[i * 4 + 1] * t.y + r[i * 4 + 2] * t.z) }
        r[15] = 1
        return Pose(rowMajor: r)
    }

    /// Rotation angle between two poses, radians.
    public func angle(to b: Pose) -> Double {
        // trace(Ra^T Rb)
        var tr = 0.0
        for i in 0..<3 { for k in 0..<3 { tr += m[k * 4 + i] * b.m[k * 4 + i] } }
        return acos(max(-1, min(1, (tr - 1) / 2)))
    }

    public func distance(to b: Pose) -> Double { (translation - b.translation).length }
}
