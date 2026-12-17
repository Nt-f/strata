import Foundation

/// The object's own mesh, cut out of the LiDAR scene mesh with its fitted box. Same rules and frame
/// as the PC kit (pipeline/kit.py crop_object_mesh): triangles fully inside the box + 3 cm, minus the
/// flat support surface; output in the object CAD frame (origin = box base centre, +X = box local x,
/// +Y = −box local z, +Z up), millimetres.
public struct ObjectMesh: Sendable {
    public var vertices: [Vec3]          // mm, CAD frame
    public var faces: [[Int32]]
    public var trianglesIn: Int
    public var supportDropped: Int

    public static let margin = 0.03, supportTol = 0.015, supportNY = 0.9

    /// World (ARKit metres) → CAD (metres).
    public static func toCAD(_ p: Vec3, box: UprightBox) -> Vec3 {
        let c = cos(box.yaw), s = sin(box.yaw)
        let ex = Vec3(c, 0, -s), ez = Vec3(s, 0, c)
        let base = Vec3(box.center[0], box.center[1] - box.size[1] / 2, box.center[2])
        let d = p - base
        return Vec3(d.dot(ex), -d.dot(ez), d.y)
    }

    /// CAD (metres) → world (ARKit metres).
    public static func toWorld(_ q: Vec3, box: UprightBox) -> Vec3 {
        let c = cos(box.yaw), s = sin(box.yaw)
        let base = Vec3(box.center[0], box.center[1] - box.size[1] / 2, box.center[2])
        // world = base + qx·ex − qy·ez + qz·Y
        return Vec3(base.x + q.x * c - q.y * s, base.y + q.z, base.z - q.x * s - q.y * c)
    }

    public static func crop(vertices V: [Vec3], faces F: [[Int32]], box: UprightBox) -> ObjectMesh {
        let w = box.size[0], h = box.size[1], d = box.size[2], m = margin
        let L = V.map { toCAD($0, box: box) }
        let inside = L.map { $0.x >= -w / 2 - m && $0.x <= w / 2 + m && $0.y >= -d / 2 - m && $0.y <= d / 2 + m && $0.z >= -m && $0.z <= h + m }
        var keep: [[Int32]] = []
        var dropped = 0
        for f in F {
            guard f.count == 3, inside[Int(f[0])], inside[Int(f[1])], inside[Int(f[2])] else { continue }
            let a = V[Int(f[0])], b = V[Int(f[1])], c = V[Int(f[2])]
            let n = (b - a).cross(c - a)
            let ln = max(n.length, 1e-12)
            let flat = abs(n.y) / ln > supportNY
            if flat, abs(a.y - box.supportY) < supportTol, abs(b.y - box.supportY) < supportTol, abs(c.y - box.supportY) < supportTol {
                dropped += 1
                continue
            }
            keep.append(f)
        }
        var remap = [Int32](repeating: -1, count: V.count)
        var out: [Vec3] = []
        var faces: [[Int32]] = []
        faces.reserveCapacity(keep.count)
        for f in keep {
            faces.append(f.map { i -> Int32 in
                if remap[Int(i)] < 0 { remap[Int(i)] = Int32(out.count); let p = L[Int(i)]; out.append(Vec3(p.x * 1000, p.y * 1000, p.z * 1000)) }
                return remap[Int(i)]
            })
        }
        return ObjectMesh(vertices: out, faces: faces, trianglesIn: F.count, supportDropped: dropped)
    }

    /// Binary little-endian PLY.
    public func ply(comment: String = "Strata object scan, object CAD frame (Z up), millimetres") -> Data {
        var d = Data("ply\nformat binary_little_endian 1.0\ncomment \(comment)\nelement vertex \(vertices.count)\nproperty float x\nproperty float y\nproperty float z\nelement face \(faces.count)\nproperty list uchar int vertex_indices\nend_header\n".utf8)
        for v in vertices { for x in [Float(v.x), Float(v.y), Float(v.z)] { withUnsafeBytes(of: x.bitPattern.littleEndian) { d.append(contentsOf: $0) } } }
        for f in faces {
            d.append(3)
            for i in f { withUnsafeBytes(of: i.littleEndian) { d.append(contentsOf: $0) } }
        }
        return d
    }

    /// Binary STL (what ScanRuler and slicers take).
    public func stl() -> Data {
        var d = Data(count: 80)
        withUnsafeBytes(of: UInt32(faces.count).littleEndian) { d.append(contentsOf: $0) }
        func put(_ x: Double) { withUnsafeBytes(of: Float(x).bitPattern.littleEndian) { d.append(contentsOf: $0) } }
        for f in faces {
            let a = vertices[Int(f[0])], b = vertices[Int(f[1])], c = vertices[Int(f[2])]
            let n = (b - a).cross(c - a), l = max(n.length, 1e-12)
            for x in [n.x / l, n.y / l, n.z / l, a.x, a.y, a.z, b.x, b.y, b.z, c.x, c.y, c.z] { put(x) }
            d.append(contentsOf: [0, 0])
        }
        return d
    }

    /// Wavefront OBJ in metres with Y up (for on-device viewers that expect Y-up scenes).
    public func objYUpMetres() -> Data {
        var s = "# Strata object scan, Y up, metres\n"
        s.reserveCapacity(vertices.count * 32 + faces.count * 24)
        for v in vertices { s += String(format: "v %.5f %.5f %.5f\n", v.x / 1000, v.z / 1000, -v.y / 1000) }
        for f in faces { s += "f \(f[0] + 1) \(f[1] + 1) \(f[2] + 1)\n" }
        return Data(s.utf8)
    }
}
