import ARKit
import ModelIO
import SceneKit.ModelIO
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
    @Published private(set) var meshTriangles = 0
    /// True once the user has confirmed the box: it stops refitting (no jumping while scanning) and
    /// exactly this box is saved. Size nudges also lock it.
    @Published private(set) var locked = false
    let node = SCNNode()
    private let fitQ = DispatchQueue(label: "strata.boxfit", qos: .userInitiated)
    private var fitting = false
    private var generation = 0
    private let lock = NSLock()
    private var lockedBox: UprightBox?
    private var lockedSeed: SIMD3<Float>?
    private var lockedCategory = "table"
    private var lockedFlag = false
    private var lockedExtractLater = false
    static let radius = 1.5

    static let categories = ["table", "desk", "chair", "sofa", "bed", "shelf", "cabinet", "dresser", "lamp",
                             "plant", "tv", "appliance", "other"]

    func setCategory(_ c: String) { category = c; lock.lock(); lockedCategory = c; lock.unlock() }

    func reset() {
        generation += 1
        seed = nil; box = nil; meshTriangles = 0; locked = false
        lock.lock(); lockedSeed = nil; lockedBox = nil; lockedFlag = false; lockedExtractLater = false; lock.unlock()
        node.childNodes.forEach { $0.removeFromParentNode() }
    }

    func tap(_ view: ARSCNView?, at p: CGPoint) {
        guard let h = SceneTap.hit(view, at: p) else { return }
        generation += 1
        lastFit = .distantPast
        meshTriangles = 0
        seed = h.point
        locked = false
        lock.lock(); lockedSeed = h.point; lockedBox = nil; lockedFlag = false; lock.unlock()
        box = nil
        node.childNodes.forEach { $0.removeFromParentNode() }
        let m = SceneTap.marker(color: .systemYellow)
        m.simdPosition = h.point
        node.addChildNode(m)
        refit(view)
    }

    /// Re-fits the box from the current scene mesh (call periodically while scanning).
    private var lastFit = Date.distantPast

    func refit(_ view: ARSCNView?) {
        guard let seed, !fitting, Date().timeIntervalSince(lastFit) > 1.5,
              let all = view?.session.currentFrame?.anchors.compactMap({ $0 as? ARMeshAnchor }) else { return }
        // only mesh pieces near the object: copying the whole room every tick starved ARKit
        let anchors = all.filter {
            simd_distance(SIMD3<Float>($0.transform.columns.3.x, $0.transform.columns.3.y, $0.transform.columns.3.z), seed) < Float(Self.radius) + 1.5
        }
        guard !anchors.isEmpty else { return }
        lastFit = Date()
        fitting = true
        let gen = generation
        let frozen: UprightBox? = locked ? box : nil
        fitQ.async {
            let s = Vec3(Double(seed.x), Double(seed.y), Double(seed.z))
            let pts = frozen == nil ? MeshSampler.points(anchors, center: s, radius: Self.radius) : []
            let b = frozen ?? BoxFitter.fit(points: pts, seed: s, radius: Self.radius)
            var cropped: ObjectMesh?
            if let b {
                let (V, F) = ObjectTool.sceneMesh(anchors, near: seed, radius: Float(Self.radius))
                cropped = ObjectMesh.crop(vertices: V, faces: F, box: b)
            }
            let geo = cropped.flatMap { m in b.map { ObjectTool.geometry(m, box: $0) } }
            DispatchQueue.main.async {
                self.fitting = false
                guard let b, gen == self.generation else { return }
                if !self.locked {
                    self.box = b
                    self.lock.lock(); self.lockedBox = b; self.lock.unlock()
                    self.show(b)
                }
                self.meshTriangles = cropped?.faces.count ?? 0
                self.node.childNodes.filter { $0.name == "mesh" }.forEach { $0.removeFromParentNode() }
                if let geo { let n = SCNNode(geometry: geo); n.name = "mesh"; self.node.addChildNode(n) }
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

    /// Scan-only mode: remember the aimed-at point (a hint for extracting the object later) without
    /// fitting a box on the phone. finish() then writes box null and leaves extraction to the PC.
    @discardableResult
    func markSeed(_ view: ARSCNView?, at p: CGPoint) -> Bool {
        generation += 1
        box = nil; locked = false; meshTriangles = 0
        node.childNodes.forEach { $0.removeFromParentNode() }
        let h = SceneTap.hit(view, at: p)
        seed = h?.point
        lock.lock(); lockedSeed = h?.point; lockedBox = nil; lockedFlag = false; lockedExtractLater = true; lock.unlock()
        return h != nil
    }

    /// Freezes the current box: it is what gets saved.
    func lockBox() {
        guard box != nil else { return }
        locked = true
        lock.lock(); lockedFlag = true; lock.unlock()
    }

    /// Grows or shrinks the box (metres) along width (0), height (1) or depth (2); it stays on its support.
    func nudge(axis: Int, by d: Double, view: ARSCNView?) {
        guard var b = box else { return }
        b.size[axis] = max(0.05, b.size[axis] + d)
        if axis == 1 { b.center[1] = b.supportY + b.size[1] / 2 }
        box = b
        locked = true
        lock.lock(); lockedBox = b; lockedFlag = true; lock.unlock()
        show(b)
        generation += 1
        lastFit = .distantPast
        refit(view)            // re-cut the preview mesh with the new box
    }

    /// Turns the box about the vertical axis (radians).
    func rotate(by a: Double, view: ARSCNView?) {
        guard var b = box else { return }
        b.yaw += a
        box = b
        locked = true
        lock.lock(); lockedBox = b; lockedFlag = true; lock.unlock()
        show(b)
        generation += 1
        lastFit = .distantPast
        refit(view)
    }

    var dimsText: String? {
        guard let b = box else { return nil }
        return String(format: "%.0f × %.0f × %.0f cm", b.size[0] * 100, b.size[2] * 100, b.size[1] * 100)
    }

    /// LiDAR scene mesh near a point, ARKit world metres (anchors far away are skipped).
    static func sceneMesh(_ anchors: [ARMeshAnchor], near c: SIMD3<Float>, radius: Float) -> ([Vec3], [[Int32]]) {
        var V: [Vec3] = []
        var F: [[Int32]] = []
        for a in anchors {
            let t = a.transform
            let ap = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            guard simd_distance(ap, c) < radius + 1.5 else { continue }
            let g = a.geometry
            let base = Int32(V.count)
            let vs = g.vertices
            let vp = vs.buffer.contents() + vs.offset
            for k in 0..<vs.count {
                let p = vp.advanced(by: k * vs.stride).assumingMemoryBound(to: Float.self)
                let w = t * SIMD4<Float>(p[0], p[1], p[2], 1)
                V.append(Vec3(Double(w.x), Double(w.y), Double(w.z)))
            }
            let f = g.faces
            let fp = f.buffer.contents()
            for k in 0..<f.count {
                var tri = [Int32](repeating: 0, count: 3)
                for j in 0..<3 {
                    let off = (k * 3 + j) * f.bytesPerIndex
                    let v = f.bytesPerIndex == 4 ? Int32(fp.load(fromByteOffset: off, as: UInt32.self)) : Int32(fp.load(fromByteOffset: off, as: UInt16.self))
                    tri[j] = base + v
                }
                F.append(tri)
            }
        }
        return (V, F)
    }

    /// Live preview of the cut-out mesh (world space), translucent cyan.
    static func geometry(_ m: ObjectMesh, box: UprightBox) -> SCNGeometry? {
        guard !m.faces.isEmpty else { return nil }
        let verts = m.vertices.map { v -> SCNVector3 in
            let w = ObjectMesh.toWorld(Vec3(v.x / 1000, v.y / 1000, v.z / 1000), box: box)
            return SCNVector3(Float(w.x), Float(w.y), Float(w.z))
        }
        let idx = m.faces.flatMap { $0 }
        let el = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [el])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.systemCyan.withAlphaComponent(0.45)
        mat.lightingModel = .constant
        mat.isDoubleSided = true
        mat.writesToDepthBuffer = false
        g.materials = [mat]
        return g
    }

    private static let exportQ = DispatchQueue(label: "strata.objectscan", qos: .utility)

    /// Recorder queue: object.json right away (box from the last live fit, refined once if cheap); the
    /// object's mesh files are cut and exported afterwards in the background so the save never waits on them.
    func finish(folder: URL, anchors: [ARMeshAnchor]) {
        lock.lock(); let seed = lockedSeed; var box = lockedBox; let cat = lockedCategory; let userBox = lockedFlag
        let later = lockedExtractLater; lock.unlock()
        let t0 = Date()
        var o: [String: Any] = ["category": cat, "fit_source": later ? "none" : userBox ? "user-confirmed" : "scene-mesh",
                                "fitted_at": Naming.iso(Date())]
        o["seed"] = seed.map(SceneTap.vec) ?? NSNull()
        if later {
            // plain scan: the object is cut out of mesh/mesh.ply (and the stream) later, around the seed
            o["box"] = NSNull()
            o["extract"] = "later"
            o["note"] = "scan only: extract the object from the room scan around the seed"
            SceneTap.writeJSON(o, to: folder.appendingPathComponent("object.json"))
            Diagnostics.log("object finish: scan only, seed \(seed == nil ? "none" : "set")")
            return
        }
        if !userBox, let seed, !anchors.isEmpty {
            let s = Vec3(Double(seed.x), Double(seed.y), Double(seed.z))
            if let b = BoxFitter.fit(points: MeshSampler.points(anchors, center: s, radius: Self.radius), seed: s, radius: Self.radius) { box = b }
        }
        if let b = box {
            o["box"] = ["center": b.center, "size": b.size, "yaw": b.yaw, "supportY": b.supportY, "points": b.points] as [String: Any]
            o["scan"] = ["status": "pending"]
        } else {
            o["box"] = NSNull()
            o["note"] = seed == nil ? "no object was selected (tap it or use the crosshair before recording)" : "box fit found nothing around the tap"
        }
        SceneTap.writeJSON(o, to: folder.appendingPathComponent("object.json"))
        Diagnostics.log(String(format: "object finish: box %@ in %.2f s", box == nil ? "none" : "ok", Date().timeIntervalSince(t0)))
        guard let b = box, let seed else { return }
        let base = o
        // mesh cut + files after the capture is sealed
        Self.exportQ.async {
            var o = base
            let t1 = Date()
            let (V, F) = ObjectTool.sceneMesh(anchors, near: seed, radius: Float(Self.radius))
            let m = ObjectMesh.crop(vertices: V, faces: F, box: b)
            var scan = ObjectTool.writeScan(m, to: folder)
            scan["seconds"] = Date().timeIntervalSince(t1)
            o["scan"] = scan
            SceneTap.writeJSON(o, to: folder.appendingPathComponent("object.json"))
            Diagnostics.log(String(format: "object scan: %d triangles in %.1f s", m.faces.count, Date().timeIntervalSince(t1)))
        }
    }

    /// Writes the object's own mesh: object/scan_mm.ply + scan_mm.stl (CAD frame, mm, for ScanRuler) and
    /// scan.obj (Y up, metres). The USDZ for viewing is converted separately (ModelIO can be slow).
    static func writeScan(_ m: ObjectMesh, to folder: URL) -> [String: Any] {
        let dir = folder.appendingPathComponent("object")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var o: [String: Any] = ["triangles": m.faces.count, "vertices": m.vertices.count, "triangles_in": m.trianglesIn,
                                "support_dropped": m.supportDropped, "frame": "object CAD frame (Z up), millimetres"]
        guard !m.faces.isEmpty else { o["error"] = "no mesh inside the box"; return o }
        var files: [String] = []
        do {
            try m.ply().write(to: dir.appendingPathComponent("scan_mm.ply")); files.append("object/scan_mm.ply")
            try m.stl().write(to: dir.appendingPathComponent("scan_mm.stl")); files.append("object/scan_mm.stl")
            let obj = dir.appendingPathComponent("scan.obj")
            try m.objYUpMetres().write(to: obj); files.append("object/scan.obj")
            if MDLAsset.canExportFileExtension("usdz") {
                let asset = MDLAsset(url: obj)
                try asset.export(to: dir.appendingPathComponent("scan.usdz")); files.append("object/scan.usdz")
            }
        } catch {
            o["error"] = error.localizedDescription
            Diagnostics.log("object scan export: \(error.localizedDescription)")
        }
        o["files"] = files
        return o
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

    /// Places the fixture at a screen point (the crosshair). False if nothing was hit.
    func place(_ view: ARSCNView?, at p: CGPoint) -> Bool {
        guard let h = SceneTap.hit(view, at: p) else { return false }
        position = h.point
        normal = h.normal
        measureA = nil; measureB = nil
        redraw()
        return true
    }

    /// Size: first tap = one edge, second = the opposite edge; a third tap starts over.
    func measureTap(_ view: ARSCNView?, at p: CGPoint) {
        guard let h = SceneTap.hit(view, at: p) else { return }
        if measureA == nil || measureB != nil { measureA = h.point; measureB = nil } else { measureB = h.point }
        redraw()
    }

    func clearMeasure() { measureA = nil; measureB = nil; redraw() }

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
    /// Flash the torch on/off while recording (flash-only PBR fit on the PC). Off = ambient-light fit.
    @Published var useTorch = false
    @Published var covered = Set<Int>()
    @Published var distance: Double?
    @Published private(set) var current: Int?          // bin the camera is in right now
    @Published private(set) var next: Int?             // suggested next bin
    @Published private(set) var camAz: Double?          // camera azimuth around the sample (deg, 0 = +u)
    @Published private(set) var camTilt: Double?        // camera tilt from the normal (deg)
    /// Sample square edge (m). Bigger for large patterns (planks, tiles); the guide distance scales with it.
    @Published var size: Float = 0.60 { didSet { if origin != nil { draw() } } }
    let node = SCNNode()
    private var beacons: [SCNNode] = []
    private var line: SCNNode?
    private let lock = NSLock()
    private var snapshot: [String: Any] = [:]
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    static let targets = ["floor", "wall", "ceiling", "object", "other"]
    /// 0 = straight above (tilt < 25°); 1…8 = 45° sectors at 25–65° tilt.
    static let binCount = 9
    /// Enough for a usable fit (overhead + four sides); all nine is best.
    static let goodCount = 5
    static let guideTilt: Float = 42 * .pi / 180
    /// Where the guide balls float: far enough that the whole square is in view and tracking holds.
    var guideDistance: Float { max(0.5, size * 1.1 + 0.2) }
    /// Accepted camera distance (m).
    var near: Double { 0.25 }
    var far: Double { Double(guideDistance) * 2.2 }

    /// Clears the sample square for the next sample.
    func reset() {
        origin = nil
        covered = []; holding = nil; holdBin = nil; holdStart = nil
        distance = nil
        current = nil
        next = nil
        node.childNodes.forEach { $0.removeFromParentNode() }
        beacons = []
        line = nil
    }

    func tap(_ view: ARSCNView?, at p: CGPoint) {
        guard let h = SceneTap.hit(view, at: p), let cam = view?.session.currentFrame?.camera.transform else { return }
        let n = h.normal
        let camX = SIMD3<Float>(cam.columns.0.x, cam.columns.0.y, cam.columns.0.z)
        var uu = camX - simd_dot(camX, n) * n
        if simd_length(uu) < 1e-3 { uu = simd_cross(n, SIMD3<Float>(0, 0, 1)) }
        uu = simd_normalize(uu)
        origin = h.point; normal = n; u = uu
        covered = []; holding = nil; holdBin = nil; holdStart = nil
        if appliesTo == "floor", abs(n.y) < 0.7 { appliesTo = "wall" }
        draw()
    }

    private var vAxis: SIMD3<Float> { simd_cross(normal, u) }

    /// Direction from the sample to the guide position of a bin.
    func direction(of bin: Int) -> SIMD3<Float> {
        if bin == 0 { return normal }
        let az = Float(bin - 1) * .pi / 4 + .pi / 8          // sector centre
        let side = cos(az) * u + sin(az) * vAxis
        return simd_normalize(cos(Self.guideTilt) * normal + sin(Self.guideTilt) * side)
    }

    private func draw() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        beacons = []
        guard let o = origin else { return }
        let plane = SCNPlane(width: CGFloat(size), height: CGFloat(size))
        let m = SCNMaterial()
        m.diffuse.contents = UIColor.systemGreen.withAlphaComponent(0.25)
        m.lightingModel = .constant
        m.isDoubleSided = true
        plane.materials = [m]
        let pn = SCNNode(geometry: plane)
        pn.simdOrientation = simd_quatf(simd_float3x3(columns: (u, vAxis, normal)))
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
        // guide: one ball per viewing position; walk the phone to each and hold it there, aimed at the square
        for b in 0..<Self.binCount {
            let ball = SCNNode(geometry: SCNSphere(radius: CGFloat(0.02 + guideDistance * 0.02)))
            ball.simdPosition = o + direction(of: b) * guideDistance
            node.addChildNode(ball)
            beacons.append(ball)
        }
        recolor()
    }

    private func recolor() {
        for (b, n) in beacons.enumerated() {
            let m = SCNMaterial()
            m.lightingModel = .constant
            let c: UIColor = covered.contains(b) ? .systemGreen : b == next ? .systemYellow : .white.withAlphaComponent(0.55)
            m.diffuse.contents = c
            n.geometry?.materials = [m]
            n.removeAllActions()
            n.scale = SCNVector3(1, 1, 1)
            if b == next && !covered.contains(b) {
                n.runAction(.repeatForever(.sequence([.scale(to: 1.5, duration: 0.45), .scale(to: 1.0, duration: 0.45)])))
            }
        }
        line?.removeFromParentNode()
        line = nil
        if let o = origin, let nx = next {
            let a = o + normal * 0.01, b = o + direction(of: nx) * (guideDistance - 0.03)
            let src = SCNGeometrySource(vertices: [SCNVector3(a.x, a.y, a.z), SCNVector3(b.x, b.y, b.z)])
            let el = SCNGeometryElement(indices: [UInt16(0), 1], primitiveType: .line)
            let g = SCNGeometry(sources: [src], elements: [el])
            let m = SCNMaterial(); m.diffuse.contents = UIColor.systemYellow; m.lightingModel = .constant
            g.materials = [m]
            let ln = SCNNode(geometry: g)
            node.addChildNode(ln)
            line = ln
        }
    }

    /// View-angle bin for a camera position (nil when too oblique).
    func bin(camera c: SIMD3<Float>) -> (bin: Int?, distance: Double, az: Double, tilt: Double)? {
        guard let o = origin else { return nil }
        let d = c - o
        let dist = Double(simd_length(d))
        guard dist > 1e-3 else { return nil }
        let cosT = Double(simd_dot(d, normal)) / dist
        let tilt = acos(max(-1, min(1, cosT))) * 180 / .pi
        var az = atan2(Double(simd_dot(d, vAxis)), Double(simd_dot(d, u))) * 180 / .pi
        if az < 0 { az += 360 }
        let sector = min(7, Int(az / 45))
        if tilt < 25 { return (0, dist, az, tilt) }
        if tilt < 65 { return (1 + sector, dist, az, tilt) }
        return (nil, dist, az, tilt)
    }

    /// How long the phone must be held still at a viewing position before it counts (s).
    static let settleTime = 0.7
    private var holdBin: Int?
    private var holdStart: Date?
    /// 0…1 while holding still at the next position; nil when not holding.
    @Published private(set) var holding: Double?

    /// Main-thread HUD tick. `steady`: the camera is barely moving (no motion blur).
    func update(camera: simd_float4x4, recording: Bool, steady: Bool = true) {
        let c = SIMD3<Float>(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
        guard let o = origin, let r = bin(camera: c) else { distance = nil; current = nil; return }
        distance = r.distance
        camAz = r.az
        camTilt = r.tilt
        // pointing at the square? (the sample must be near the image centre)
        let fwd = -SIMD3<Float>(camera.columns.2.x, camera.columns.2.y, camera.columns.2.z)
        let aimed = simd_dot(simd_normalize(o - c), fwd) > cos(Float(25) * .pi / 180)
        current = r.bin
        var changed = false
        if recording, aimed, steady, let b = r.bin, r.distance > near, r.distance < far, !covered.contains(b) {
            // settle: a position counts once the phone has been held still there for a moment
            if holdBin != b { holdBin = b; holdStart = Date() }
            let held = Date().timeIntervalSince(holdStart ?? Date())
            holding = min(1, held / Self.settleTime)
            if held >= Self.settleTime {
                covered.insert(b)
                haptic.impactOccurred()
                changed = true
                holdBin = nil; holdStart = nil; holding = nil
            }
        } else if holdBin != nil {
            holdBin = nil; holdStart = nil; holding = nil
        }
        // next target: the uncovered bin nearest to where the camera is now
        let here = simd_normalize(c - o)
        let nx = (0..<Self.binCount).filter { !covered.contains($0) }.max { simd_dot(direction(of: $0), here) < simd_dot(direction(of: $1), here) }
        if nx != next { next = nx; changed = true }
        if changed { recolor() }
    }

    /// Plain-language hint for the panel.
    var hint: String {
        guard origin != nil else { return "Tap a flat, evenly lit patch of the material" }
        if covered.count == Self.binCount { return "All angles covered: stop recording" }
        if let d = distance, d < near { return "Too close: back off a little" }
        if let d = distance, d > far { return String(format: "Too far: come within about %.0f cm", Double(guideDistance) * 100) }
        if let t = camTilt, t >= 65 { return "Too low: raise the phone above the square" }
        if let h = holding { return "Hold still… \(Int(h * 100))%" }
        guard let nx = next else { return "" }
        if nx == 0 { return "Hold the phone straight above the square, aimed down at it, and keep it still" }
        return "Move to the yellow ball, aim at the square and hold still (\(covered.count)/\(Self.binCount), \(Self.goodCount) is enough)"
    }

    func freeze() {
        var o: [String: Any] = ["label": label.isEmpty ? "material" : label, "applies_to": appliesTo,
                                "repeat_m": NSNull(), "exposure_locked": true, "white_balance_locked": true,
                                "grain_axis": grain, "torch_enabled": useTorch,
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
