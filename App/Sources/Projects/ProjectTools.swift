import ARKit
import SceneKit
import StrataCore
import SwiftUI

// Per-kind capture logic for project assets. Each tool owns a few SceneKit nodes in the AR view
// and writes its asset's extra JSON file (object.json / fixture.json / material.json) when the
// recording is sealed (ARRecorder.onWillFinish, recorder queue).

enum SceneTap {
    /// World point + surface normal under a screen point (LiDAR-estimated plane, any orientation).
    static func hit(_ view: ARSCNView?, at p: CGPoint) -> (point: SIMD3<Float>, normal: SIMD3<Float>)? {
        guard let view, let q = view.raycastQuery(from: p, allowing: .estimatedPlane, alignment: .any),
              let r = view.session.raycast(q).first else { return nil }
        let t = r.worldTransform
        let n = simd_normalize(SIMD3<Float>(t.columns.1.x, t.columns.1.y, t.columns.1.z))
        return (SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z), n)
    }

    static func vec(_ v: SIMD3<Float>) -> [Double] { [Double(v.x), Double(v.y), Double(v.z)] }

    static func writeJSON(_ obj: [String: Any], to url: URL) {
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: url, options: .atomic)
        }
    }

    static func marker(color: UIColor, radius: CGFloat = 0.012) -> SCNNode {
        let s = SCNSphere(radius: radius)
        let m = SCNMaterial()
        m.diffuse.contents = color
        m.lightingModel = .constant
        s.materials = [m]
        return SCNNode(geometry: s)
    }
}

/// Scene-mesh points around a location for box fitting; faces ARKit classifies as wall, ceiling,
/// window or door are skipped (floor and tables are kept: the fitter needs the support surface).
enum MeshSampler {
    static func points(_ anchors: [ARMeshAnchor], center: Vec3, radius: Double, maxPoints: Int = 150_000) -> [Vec3] {
        var out: [Vec3] = []
        let skip: Set<UInt8> = [1, 3, 6, 7]      // ARMeshClassification: wall, ceiling, window, door
        for a in anchors {
            let g = a.geometry
            let T = a.transform
            let ac = SIMD3<Double>(Double(T.columns.3.x), Double(T.columns.3.y), Double(T.columns.3.z))
            // anchors are ~1 m chunks: skip ones far from the cylinder
            let dx = ac.x - center.x, dz = ac.z - center.z
            if (dx * dx + dz * dz).squareRoot() > radius + 2.5 { continue }
            let vs = g.vertices
            let vbase = vs.buffer.contents() + vs.offset
            var keep = [Bool](repeating: g.classification == nil, count: vs.count)
            if let cls = g.classification {
                let cbase = cls.buffer.contents() + cls.offset
                let f = g.faces
                let fbase = f.buffer.contents()
                for k in 0..<f.count {
                    let c = cbase.load(fromByteOffset: k * cls.stride, as: UInt8.self)
                    if skip.contains(c) { continue }
                    for j in 0..<3 {
                        let off = (k * 3 + j) * f.bytesPerIndex
                        let v = f.bytesPerIndex == 4 ? Int(fbase.load(fromByteOffset: off, as: UInt32.self))
                                                     : Int(fbase.load(fromByteOffset: off, as: UInt16.self))
                        if v < keep.count { keep[v] = true }
                    }
                }
            }
            for k in 0..<vs.count where keep[k] {
                let p = vbase.advanced(by: k * vs.stride).assumingMemoryBound(to: Float.self)
                let w = T * SIMD4<Float>(p[0], p[1], p[2], 1)
                let x = Double(w.x), y = Double(w.y), z = Double(w.z)
                let ex = x - center.x, ez = z - center.z
                if ex * ex + ez * ez <= radius * radius, abs(y - center.y) < 2.5 { out.append(Vec3(x, y, z)) }
            }
        }
        if out.count > maxPoints {
            let step = Double(out.count) / Double(maxPoints)
            out = (0..<maxPoints).map { out[Int(Double($0) * step)] }
        }
        return out
    }
}

// MARK: - Object

final class ObjectTool: ObservableObject {
    @Published var seed: SIMD3<Float>?
    @Published var box: UprightBox?
    @Published var category = "table"
    let node = SCNNode()
    private let fitQ = DispatchQueue(label: "strata.boxfit", qos: .userInitiated)
    private var fitting = false
    private let lock = NSLock()
    private var lockedBox: UprightBox?
    private var lockedSeed: SIMD3<Float>?
    private var lockedCategory = "table"
    static let radius = 1.5

    static let categories = ["table", "desk", "chair", "sofa", "bed", "shelf", "cabinet", "dresser", "lamp",
                             "plant", "tv", "appliance", "other"]

    func setCategory(_ c: String) { category = c; lock.lock(); lockedCategory = c; lock.unlock() }

    func tap(_ view: ARSCNView?, at p: CGPoint) {
        guard let h = SceneTap.hit(view, at: p) else { return }
        seed = h.point
        lock.lock(); lockedSeed = h.point; lockedBox = nil; lock.unlock()
        box = nil
        node.childNodes.forEach { $0.removeFromParentNode() }
        let m = SceneTap.marker(color: .systemYellow)
        m.simdPosition = h.point
        node.addChildNode(m)
        refit(view)
    }

    /// Re-fits the box from the current scene mesh (call periodically while scanning).
    func refit(_ view: ARSCNView?) {
        guard let seed, !fitting, let anchors = view?.session.currentFrame?.anchors.compactMap({ $0 as? ARMeshAnchor }),
              !anchors.isEmpty else { return }
        fitting = true
        fitQ.async {
            let s = Vec3(Double(seed.x), Double(seed.y), Double(seed.z))
            let pts = MeshSampler.points(anchors, center: s, radius: Self.radius)
            let b = BoxFitter.fit(points: pts, seed: s, radius: Self.radius)
            DispatchQueue.main.async {
                self.fitting = false
                guard let b else { return }
                self.box = b
                self.lock.lock(); self.lockedBox = b; self.lock.unlock()
                self.show(b)
            }
        }
    }

    private func show(_ b: UprightBox) {
        node.childNodes.filter { $0.name == "box" }.forEach { $0.removeFromParentNode() }
        let g = SCNBox(width: CGFloat(b.size[0]), height: CGFloat(b.size[1]), length: CGFloat(b.size[2]), chamferRadius: 0)
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.systemYellow
        m.fillMode = .lines
        m.lightingModel = .constant
        m.isDoubleSided = true
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.name = "box"
        n.simdPosition = SIMD3<Float>(Float(b.center[0]), Float(b.center[1]), Float(b.center[2]))
        n.simdEulerAngles = SIMD3<Float>(0, Float(b.yaw), 0)     // right-handed about +Y, as in FORMAT.md
        node.addChildNode(n)
    }

    var dimsText: String? {
        guard let b = box else { return nil }
        return String(format: "%.0f × %.0f × %.0f cm", b.size[0] * 100, b.size[2] * 100, b.size[1] * 100)
    }

    /// Recorder queue: final fit from the latest mesh, then object.json.
    func finish(folder: URL, anchors: [ARMeshAnchor]) {
        lock.lock(); let seed = lockedSeed; var box = lockedBox; let cat = lockedCategory; lock.unlock()
        if let seed {
            let s = Vec3(Double(seed.x), Double(seed.y), Double(seed.z))
            if let b = BoxFitter.fit(points: MeshSampler.points(anchors, center: s, radius: Self.radius), seed: s, radius: Self.radius) { box = b }
        }
        var o: [String: Any] = ["category": cat, "fit_source": "scene-mesh", "fitted_at": Naming.iso(Date())]
        o["seed"] = seed.map(SceneTap.vec) ?? NSNull()
        if let b = box {
            o["box"] = ["center": b.center, "size": b.size, "yaw": b.yaw, "supportY": b.supportY, "points": b.points] as [String: Any]
        } else {
            o["box"] = NSNull()
        }
        SceneTap.writeJSON(o, to: folder.appendingPathComponent("object.json"))
    }
}

// MARK: - Fixture

final class FixtureTool: ObservableObject {
    @Published var category = "smoke detector"
    @Published var position: SIMD3<Float>?
    @Published var normal: SIMD3<Float>?
    @Published var measuring = false
    @Published var measureA: SIMD3<Float>?
    @Published var measureB: SIMD3<Float>?
    let node = SCNNode()
    private let lock = NSLock()
    private var snapshot: [String: Any] = [:]

    static let categories = ["smoke detector", "vent", "outlet", "switch", "light", "sprinkler", "thermostat",
                             "sensor", "speaker", "camera", "handle", "other"]

    var length: Double? {
        guard let a = measureA, let b = measureB else { return nil }
        return Double(simd_distance(a, b))
    }

    /// Returns true when this tap placed the fixture (the caller then starts recording).
    func tap(_ view: ARSCNView?, at p: CGPoint) -> Bool {
        guard let h = SceneTap.hit(view, at: p) else { return false }
        if measuring {
            if measureA == nil || measureB != nil { measureA = h.point; measureB = nil } else { measureB = h.point }
            redraw()
            return false
        }
        position = h.point
        normal = h.normal
        measureA = nil; measureB = nil
        redraw()
        return true
    }

    func reset() {
        position = nil; normal = nil; measureA = nil; measureB = nil; measuring = false
        node.childNodes.forEach { $0.removeFromParentNode() }
    }

    private func redraw() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        if let p = position {
            let m = SceneTap.marker(color: .systemTeal, radius: 0.015)
            m.simdPosition = p
            node.addChildNode(m)
        }
        for q in [measureA, measureB].compactMap({ $0 }) {
            let m = SceneTap.marker(color: .systemPink, radius: 0.008)
            m.simdPosition = q
            node.addChildNode(m)
        }
    }

    /// Main thread, right before stop(): freeze what fixture.json will contain.
    func freeze() {
        var o: [String: Any] = ["category": category]
        o["position"] = position.map(SceneTap.vec) ?? NSNull()
        o["normal"] = normal.map(SceneTap.vec) ?? NSNull()
        if let a = measureA, let b = measureB {
            o["measure"] = ["a": SceneTap.vec(a), "b": SceneTap.vec(b), "length": Double(simd_distance(a, b))] as [String: Any]
        } else {
            o["measure"] = NSNull()
        }
        lock.lock(); snapshot = o; lock.unlock()
    }

    /// Recorder queue.
    func finish(folder: URL, stills: Int) {
        lock.lock(); var o = snapshot; lock.unlock()
        o["stills"] = Array(0..<stills)
        SceneTap.writeJSON(o, to: folder.appendingPathComponent("fixture.json"))
    }
}

// MARK: - Material

final class MaterialTool: ObservableObject {
    @Published var origin: SIMD3<Float>?
    @Published var normal = SIMD3<Float>(0, 1, 0)
    @Published var u = SIMD3<Float>(1, 0, 0)
    @Published var label = ""
    @Published var appliesTo = "floor"
    /// Wood grain / pattern direction: "u" = left↔right on screen when tapped, "v" = up↕down, "none".
    @Published var grain = "none"
    @Published var covered = Set<Int>()
    @Published var distance: Double?
    let size: Float = 0.30
    let node = SCNNode()
    private let lock = NSLock()
    private var snapshot: [String: Any] = [:]

    static let targets = ["floor", "wall", "ceiling", "object", "other"]
    static let binCount = 17

    func tap(_ view: ARSCNView?, at p: CGPoint) {
        guard let h = SceneTap.hit(view, at: p), let cam = view?.session.currentFrame?.camera.transform else { return }
        let n = h.normal
        let camX = SIMD3<Float>(cam.columns.0.x, cam.columns.0.y, cam.columns.0.z)
        var uu = camX - simd_dot(camX, n) * n
        if simd_length(uu) < 1e-3 { uu = simd_cross(n, SIMD3<Float>(0, 0, 1)) }
        uu = simd_normalize(uu)
        origin = h.point; normal = n; u = uu
        covered = []
        if appliesTo == "floor", abs(n.y) < 0.7 { appliesTo = "wall" }
        draw()
    }

    private func draw() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        guard let o = origin else { return }
        let plane = SCNPlane(width: CGFloat(size), height: CGFloat(size))
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.systemGreen.withAlphaComponent(0.25)
        m.lightingModel = .constant
        m.isDoubleSided = true
        plane.materials = [m]
        let pn = SCNNode(geometry: plane)
        let v = simd_cross(normal, u)
        pn.simdOrientation = simd_quatf(simd_float3x3(columns: (u, v, normal)))
        pn.simdPosition = o + normal * 0.002
        node.addChildNode(pn)
        let edge = SCNBox(width: CGFloat(size), height: CGFloat(size), length: 0.001, chamferRadius: 0)
        let em = SCNMaterial()
        em.diffuse.contents = UIColor.systemGreen
        em.fillMode = .lines
        em.lightingModel = .constant
        edge.materials = [em]
        let en = SCNNode(geometry: edge)
        en.simdOrientation = pn.simdOrientation
        en.simdPosition = pn.simdPosition
        node.addChildNode(en)
    }

    /// View-angle bin (0 = within 20° of the normal, 1…8 = 20–40°, 9…16 = 40–60°) for a camera position.
    func bin(camera c: SIMD3<Float>) -> (bin: Int?, distance: Double)? {
        guard let o = origin else { return nil }
        let d = c - o
        let dist = Double(simd_length(d))
        guard dist > 1e-3 else { return nil }
        let cosT = Double(simd_dot(d, normal)) / dist
        let theta = acos(max(-1, min(1, cosT))) * 180 / .pi
        let v = simd_cross(normal, u)
        var az = atan2(Double(simd_dot(d, v)), Double(simd_dot(d, u))) * 180 / .pi
        if az < 0 { az += 360 }
        let sector = min(7, Int(az / 45))
        if theta < 20 { return (0, dist) }
        if theta < 40 { return (1 + sector, dist) }
        if theta < 60 { return (9 + sector, dist) }
        return (nil, dist)
    }

    /// Main-thread HUD tick.
    func update(camera: simd_float4x4, recording: Bool) {
        let c = SIMD3<Float>(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
        guard let r = bin(camera: c) else { distance = nil; return }
        distance = r.distance
        if recording, let b = r.bin, r.distance > 0.15, r.distance < 0.5, !covered.contains(b) { covered.insert(b) }
    }

    func freeze() {
        var o: [String: Any] = ["label": label.isEmpty ? "material" : label, "applies_to": appliesTo,
                                "repeat_m": NSNull(), "exposure_locked": true, "white_balance_locked": true,
                                "grain_axis": grain,
                                "angle_bins_covered": covered.count, "angle_bins_total": Self.binCount]
        if let p = origin {
            o["plane"] = ["origin": SceneTap.vec(p), "normal": SceneTap.vec(normal), "u": SceneTap.vec(u),
                          "size": [Double(size), Double(size)]] as [String: Any]
        } else {
            o["plane"] = NSNull()
        }
        lock.lock(); snapshot = o; lock.unlock()
    }

    /// Recorder queue.
    func finish(folder: URL, torch: [String: Any]) {
        lock.lock(); var o = snapshot; lock.unlock()
        o["torch"] = torch
        SceneTap.writeJSON(o, to: folder.appendingPathComponent("material.json"))
    }
}
