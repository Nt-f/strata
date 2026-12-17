import ARKit
import RoomPlan
import SceneKit
import StrataCore
import SwiftUI

/// Live RoomPlan model drawn in AR (walls, doors, windows, openings as tinted panels; furniture as
/// wireframe boxes) plus a top-down minimap. Colours are explained in HelpSheet.
final class RoomOverlay: ObservableObject {
    struct Seg { var a: CGPoint; var b: CGPoint; var kind: String }
    struct Box { var corners: [CGPoint] }
    @Published private(set) var segments: [Seg] = []
    @Published private(set) var boxes: [Box] = []
    @Published var visible = true { didSet { node.isHidden = !visible } }
    let node = SCNNode()

    static let colors: [String: UIColor] = [
        "wall": .systemBlue, "door": .systemOrange, "window": .systemCyan, "opening": .systemPurple,
        "floor": .systemGray, "object": .white,
    ]

    // nodes reused per RoomPlan identifier; geometry rebuilt only when the size changes
    private var nodes: [UUID: (node: SCNNode, key: String)] = [:]
    private var pending: CapturedRoom?
    private var scheduled = false
    private var lastBuild = Date.distantPast
    private static var labelCache: [String: UIImage] = [:]

    func clear() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        nodes = [:]; pending = nil
        segments = []; boxes = []
    }

    /// RoomPlan calls this many times a second; the scene is rebuilt at most ~3 times a second.
    func update(_ room: CapturedRoom) {
        let go = { [self] in
            pending = room
            guard !scheduled else { return }
            scheduled = true
            let wait = max(0, 0.33 - Date().timeIntervalSince(lastBuild))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [self] in
                scheduled = false
                lastBuild = Date()
                if let r = pending { pending = nil; build(r) }
            }
        }
        if Thread.isMainThread { go() } else { DispatchQueue.main.async(execute: go) }
    }

    private func build(_ room: CapturedRoom) {
        var seen = Set<UUID>()
        var segs: [Seg] = []
        func surface(_ s: CapturedRoom.Surface, _ kind: String) {
            seen.insert(s.identifier)
            let d = s.dimensions
            let key = String(format: "%@ %.2f %.2f", kind, d.x, d.y)
            let n = reuse(s.identifier, key) { Self.panelNode(kind: kind, width: d.x, height: d.y) }
            n.simdTransform = s.transform
            let t = s.transform
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let x = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            segs.append(Seg(a: CGPoint(x: CGFloat(c.x - x.x), y: CGFloat(c.z - x.z)),
                            b: CGPoint(x: CGFloat(c.x + x.x), y: CGFloat(c.z + x.z)), kind: kind))
        }
        room.walls.forEach { surface($0, "wall") }
        room.doors.forEach { surface($0, "door") }
        room.windows.forEach { surface($0, "window") }
        room.openings.forEach { surface($0, "opening") }
        for f in room.floors where f.polygonCorners.count >= 3 {
            seen.insert(f.identifier)
            let key = "floor " + f.polygonCorners.map { String(format: "%.2f,%.2f", $0.x, $0.y) }.joined(separator: " ")
            let n = reuse(f.identifier, key) { Self.outlineNode(f.polygonCorners, color: .systemGray, radius: 0.006) }
            n.simdTransform = f.transform
        }
        var bx: [Box] = []
        for o in room.objects {
            seen.insert(o.identifier)
            let d = o.dimensions
            let name = String(describing: o.category)
            let key = String(format: "%@ %.2f %.2f %.2f", name, d.x, d.y, d.z)
            let n = reuse(o.identifier, key) { Self.objectNode(name: name, size: d) }
            n.simdTransform = o.transform
            let t = o.transform
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let ax = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            let az = simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z) * (d.z / 2)
            bx.append(Box(corners: [c - ax - az, c + ax - az, c + ax + az, c - ax + az].map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.z)) }))
        }
        for (id, e) in nodes where !seen.contains(id) { e.node.removeFromParentNode(); nodes[id] = nil }
        segments = segs
        boxes = bx
    }

    private func reuse(_ id: UUID, _ key: String, make: () -> SCNNode) -> SCNNode {
        if let e = nodes[id], e.key == key { return e.node }
        nodes[id]?.node.removeFromParentNode()
        let n = make()
        node.addChildNode(n)
        nodes[id] = (n, key)
        return n
    }

    // MARK: node builders (local frame of the RoomPlan element: x along, y up, z out)

    private static func material(_ c: Any) -> SCNMaterial {
        let m = SCNMaterial()
        m.diffuse.contents = c
        m.lightingModel = .constant
        m.isDoubleSided = true
        return m
    }

    /// Bars between consecutive corners (closed loop), so outlines stay visible at any distance.
    static func outlineNode(_ pts: [simd_float3], color: UIColor, radius: CGFloat) -> SCNNode {
        let root = SCNNode()
        let mat = material(color)
        for i in 0..<pts.count {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            let len = simd_distance(a, b)
            guard len > 0.01 else { continue }
            let g = SCNCylinder(radius: radius, height: CGFloat(len))
            g.radialSegmentCount = 6
            g.materials = [mat]
            let n = SCNNode(geometry: g)
            n.simdPosition = (a + b) / 2
            // cylinder axis is +Y: rotate it onto a→b
            let dir = simd_normalize(b - a)
            n.simdOrientation = simd_quatf(from: simd_float3(0, 1, 0), to: dir)
            n.renderingOrder = 20
            root.addChildNode(n)
        }
        return root
    }

    static func panelNode(kind: String, width: Float, height: Float) -> SCNNode {
        let root = SCNNode()
        let color = colors[kind] ?? .white
        let w = max(0.01, width) / 2, h = max(0.01, height) / 2
        let edge: UIColor = kind == "wall" ? .white : color
        let outline = outlineNode([simd_float3(-w, -h, 0), simd_float3(w, -h, 0), simd_float3(w, h, 0), simd_float3(-w, h, 0)],
                                  color: edge, radius: kind == "wall" ? 0.008 : 0.012)
        outline.simdPosition.z = kind == "wall" ? 0 : 0.01
        root.addChildNode(outline)
        let fill = SCNPlane(width: CGFloat(w * 2), height: CGFloat(h * 2))
        let m = material(color.withAlphaComponent(kind == "wall" ? 0.10 : 0.30))
        m.writesToDepthBuffer = false
        fill.materials = [m]
        let fn = SCNNode(geometry: fill)
        fn.renderingOrder = 10
        root.addChildNode(fn)
        if kind == "wall", width > 0.4 {
            let l = label(String(format: "%.2f m", width), color: .white)
            l.simdPosition = simd_float3(0, 0, 0.03)
            root.addChildNode(l)
        } else if kind != "wall" {
            let l = label(kind.capitalized, color: color)
            l.simdPosition = simd_float3(0, h + 0.08, 0.03)
            root.addChildNode(l)
        }
        return root
    }

    static func objectNode(name: String, size d: simd_float3) -> SCNNode {
        let root = SCNNode()
        let x = d.x / 2, y = d.y / 2, z = d.z / 2
        let c = [simd_float3(-x, -y, -z), simd_float3(x, -y, -z), simd_float3(x, -y, z), simd_float3(-x, -y, z),
                 simd_float3(-x, y, -z), simd_float3(x, y, -z), simd_float3(x, y, z), simd_float3(-x, y, z)]
        root.addChildNode(outlineNode(Array(c[0..<4]), color: .systemYellow, radius: 0.005))
        root.addChildNode(outlineNode(Array(c[4..<8]), color: .systemYellow, radius: 0.005))
        for i in 0..<4 { root.addChildNode(outlineNode([c[i], c[i + 4]], color: .systemYellow, radius: 0.005)) }
        let l = label(String(format: "%@  %.1f×%.1f m", name.capitalized, d.x, d.z), color: .systemYellow)
        l.simdPosition = simd_float3(0, y + 0.1, 0)
        root.addChildNode(l)
        return root
    }

    /// Text on a camera-facing plane; images are cached per string.
    static func label(_ text: String, color: UIColor) -> SCNNode {
        let key = text + "|" + color.description
        let img: UIImage
        if let c = labelCache[key] { img = c } else {
            let font = UIFont.systemFont(ofSize: 44, weight: .bold)
            let size = (text as NSString).size(withAttributes: [.font: font])
            let r = UIGraphicsImageRenderer(size: CGSize(width: size.width + 36, height: size.height + 16))
            img = r.image { ctx in
                let rect = CGRect(origin: .zero, size: r.format.bounds.size)
                UIColor.black.withAlphaComponent(0.65).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).fill()
                (text as NSString).draw(at: CGPoint(x: 18, y: 8), withAttributes: [.font: font, .foregroundColor: color])
            }
            labelCache[key] = img
        }
        let h: CGFloat = 0.09
        let plane = SCNPlane(width: h * img.size.width / img.size.height, height: h)
        let m = material(img)
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        plane.materials = [m]
        let n = SCNNode(geometry: plane)
        n.renderingOrder = 30
        let b = SCNBillboardConstraint()
        b.freeAxes = .Y
        n.constraints = [b]
        return n
    }
}

/// Overhead view centred on the camera, forward = up: LiDAR points coloured by height (dim = floor,
/// bright = at or above eye level) under the live RoomPlan outlines. Tap to enlarge.
struct MiniMap: View {
    @ObservedObject var overlay: RoomOverlay
    let camera: simd_float4x4?
    var points: [SIMD3<Float>] = []
    /// Enclosed unscanned spots (CoverageGaps, 25 cm cells), drawn in red.
    var gaps: [CoverageGaps.Gap] = []
    @Binding var expanded: Bool
    var body: some View {
        let side: CGFloat = expanded ? 300 : 130
        Canvas { ctx, size in
            guard let cam = camera else { return }
            let cx = CGFloat(cam.columns.3.x), cz = CGFloat(cam.columns.3.z), cy = cam.columns.3.y
            // heading: camera looks down -z; rotate the map so forward is up
            let f = simd_float3(-cam.columns.2.x, 0, -cam.columns.2.z)
            let yaw = atan2(CGFloat(f.x), CGFloat(-f.z))
            let metres: CGFloat = expanded ? 12 : 9
            let scale = min(size.width, size.height) / metres
            let cs = cos(-yaw), sn = sin(-yaw)
            func pt(_ p: CGPoint) -> CGPoint {
                let dx = p.x - cx, dz = p.y - cz
                let rx = dx * cs - dz * sn, rz = dx * sn + dz * cs
                return CGPoint(x: size.width / 2 + rx * scale, y: size.height / 2 + rz * scale)
            }
            let dot: CGFloat = expanded ? 2 : 1.5
            for p in points {
                let q = pt(CGPoint(x: CGFloat(p.x), y: CGFloat(p.z)))
                guard q.x >= 0, q.y >= 0, q.x <= size.width, q.y <= size.height else { continue }
                // height relative to the camera: floor (~-1.4 m) dark blue, eye level and up warm
                let h = Double(max(-1.6, min(0.4, p.y - cy)) + 1.6) / 2.0
                ctx.fill(Path(CGRect(x: q.x - dot / 2, y: q.y - dot / 2, width: dot, height: dot)),
                         with: .color(Color(hue: 0.62 - 0.55 * h, saturation: 0.8, brightness: 0.45 + 0.55 * h)))
            }
            let half = 0.125
            for g in gaps {
                for c in g.cells {
                    var p = Path()
                    p.addLines([pt(CGPoint(x: c.0 - half, y: c.1 - half)), pt(CGPoint(x: c.0 + half, y: c.1 - half)),
                                pt(CGPoint(x: c.0 + half, y: c.1 + half)), pt(CGPoint(x: c.0 - half, y: c.1 + half))])
                    p.closeSubpath()
                    ctx.fill(p, with: .color(.red.opacity(0.55)))
                }
            }
            for b in overlay.boxes {
                var p = Path()
                p.addLines(b.corners.map(pt))
                p.closeSubpath()
                ctx.stroke(p, with: .color(.white.opacity(0.8)), lineWidth: 1)
            }
            for s in overlay.segments {
                var p = Path()
                p.move(to: pt(s.a)); p.addLine(to: pt(s.b))
                ctx.stroke(p, with: .color(Color(RoomOverlay.colors[s.kind] ?? .white)), lineWidth: s.kind == "wall" ? 3 : 4)
            }
            var me = Path()
            me.move(to: CGPoint(x: size.width / 2, y: size.height / 2 - 8))
            me.addLine(to: CGPoint(x: size.width / 2 - 5, y: size.height / 2 + 5))
            me.addLine(to: CGPoint(x: size.width / 2 + 5, y: size.height / 2 + 5))
            me.closeSubpath()
            ctx.fill(me, with: .color(.yellow))
        }
        .frame(width: side, height: side)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.3)))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } }
        .accessibilityLabel("Overhead map")
    }
}

/// Live LiDAR mesh: coloured by ARKit classification when `enabled`; always an invisible depth-only copy
/// (`occluders`) so overlays and the coloured mesh hide behind real walls and furniture; and a sparse
/// sample of world points for the overhead map.
final class LiveMesh {
    let node = SCNNode()
    let occluders = SCNNode()
    var enabled = false { didSet { node.isHidden = !enabled } }
    /// Sparse world points (x, y, z) per mesh anchor, for the overhead map (main thread).
    private(set) var points: [UUID: [SIMD3<Float>]] = [:]
    /// Centres (x, z) of the 25 cm columns each anchor's vertices occupy (all vertices, >= 2 per cell),
    /// for the gap check.
    private(set) var cells: [UUID: [SIMD2<Float>]] = [:]
    static let cell: Float = 0.25
    private var versions: [UUID: Int] = [:]          // vertex count last built per anchor
    private var busy = false
    private var last = Date.distantPast
    private let q = DispatchQueue(label: "strata.livemesh", qos: .utility)

    init() { node.isHidden = true }

    /// Colours (RGBA) by ARMeshClassification raw value; also shown in the legend.
    static let palette: [UInt8: SIMD4<Float>] = [
        0: SIMD4(0.75, 0.75, 0.75, 0.35),   // none
        1: SIMD4(0.20, 0.45, 1.00, 0.35),   // wall
        2: SIMD4(0.55, 0.35, 0.20, 0.45),   // floor
        3: SIMD4(0.90, 0.90, 1.00, 0.30),   // ceiling
        4: SIMD4(1.00, 0.80, 0.10, 0.50),   // table
        5: SIMD4(0.95, 0.30, 0.65, 0.50),   // seat
        6: SIMD4(0.20, 0.90, 0.95, 0.45),   // window
        7: SIMD4(1.00, 0.55, 0.10, 0.50),   // door
    ]

    /// Writes depth only, pushed 3 cm away from the camera so the real surface's own overlays still pass.
    static let occluderMaterial: SCNMaterial = {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.isDoubleSided = true
        m.colorBufferWriteMask = []
        m.writesToDepthBuffer = true
        m.readsFromDepthBuffer = true
        m.shaderModifiers = [.geometry: """
        float4 pv = scn_node.modelViewTransform * _geometry.position;
        float d = max(length(pv.xyz), 0.05);
        pv.xyz *= (d + 0.03) / d;
        _geometry.position = scn_node.inverseModelViewTransform * pv;
        """]
        return m
    }()

    var pointCount: Int { points.values.reduce(0) { $0 + $1.count } }

    func update(_ frame: ARFrame?) {
        guard !busy, Date().timeIntervalSince(last) > 1.0, let frame else { return }
        last = Date()
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        // anchors ARKit merged or dropped: their nodes, occluders and points go too
        let live = Set(anchors.map { $0.identifier })
        for id in versions.keys where !live.contains(id) {
            node.childNode(withName: id.uuidString, recursively: false)?.removeFromParentNode()
            occluders.childNode(withName: id.uuidString, recursively: false)?.removeFromParentNode()
            points[id] = nil
            cells[id] = nil
            versions[id] = nil
        }
        let todo = anchors.filter { versions[$0.identifier] != $0.geometry.vertices.count }
        guard !todo.isEmpty else { return }
        busy = true
        q.async {
            var built: [(UUID, LiveMesh.Built, Int)] = []
            for a in todo.prefix(24) {
                if let b = LiveMesh.build(a) { built.append((a.identifier, b, a.geometry.vertices.count)) }
            }
            DispatchQueue.main.async {
                for (id, b, count) in built {
                    let key = id.uuidString
                    self.node.childNode(withName: key, recursively: false)?.removeFromParentNode()
                    self.occluders.childNode(withName: key, recursively: false)?.removeFromParentNode()
                    b.colour.name = key
                    b.occluder.name = key
                    self.node.addChildNode(b.colour)
                    self.occluders.addChildNode(b.occluder)
                    self.points[id] = b.points
                    self.cells[id] = b.cells
                    self.versions[id] = count
                }
                self.busy = false
            }
        }
    }

    struct Built { let colour: SCNNode; let occluder: SCNNode; let points: [SIMD3<Float>]; let cells: [SIMD2<Float>] }

    static func build(_ a: ARMeshAnchor) -> Built? {
        let g = a.geometry
        let vs = g.vertices, fs = g.faces
        guard vs.count > 0, fs.count > 0 else { return nil }
        var verts = [SCNVector3](repeating: SCNVector3(0, 0, 0), count: vs.count)
        var pts: [SIMD3<Float>] = []
        var occupied: [SIMD2<Int32>: Int] = [:]
        let step = max(1, vs.count / 300)
        let vp = vs.buffer.contents() + vs.offset
        for k in 0..<vs.count {
            let p = vp.advanced(by: k * vs.stride).assumingMemoryBound(to: Float.self)
            verts[k] = SCNVector3(p[0], p[1], p[2])
            let w = a.transform * SIMD4<Float>(p[0], p[1], p[2], 1)
            occupied[SIMD2<Int32>(Int32((w.x / cell).rounded(.down)), Int32((w.z / cell).rounded(.down))), default: 0] += 1
            if k % step == 0 { pts.append(SIMD3<Float>(w.x, w.y, w.z)) }
        }
        let cellCentres = occupied.filter { $0.value >= 2 }.map { SIMD2<Float>((Float($0.key.x) + 0.5) * cell, (Float($0.key.y) + 0.5) * cell) }
        var idx = [UInt32](repeating: 0, count: fs.count * 3)
        let fp = fs.buffer.contents()
        for k in 0..<(fs.count * 3) {
            idx[k] = fs.bytesPerIndex == 4 ? fp.load(fromByteOffset: k * 4, as: UInt32.self) : UInt32(fp.load(fromByteOffset: k * 2, as: UInt16.self))
        }
        var cols = [SIMD4<Float>](repeating: palette[0]!, count: vs.count)
        if let cl = g.classification {
            let cp = cl.buffer.contents() + cl.offset
            for f in 0..<fs.count {
                let c = palette[cp.load(fromByteOffset: f * cl.stride, as: UInt8.self)] ?? palette[0]!
                for j in 0..<3 { cols[Int(idx[3 * f + j])] = c }
            }
        }
        let vsrc = SCNGeometrySource(vertices: verts)
        let cs = SCNGeometrySource(data: cols.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color, vectorCount: cols.count,
                                   usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles,
                                    primitiveCount: fs.count, bytesPerIndex: 4)
        let geo = SCNGeometry(sources: [vsrc, cs], elements: [el])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.isDoubleSided = true
        m.transparencyMode = .singleLayer
        m.writesToDepthBuffer = false
        geo.materials = [m]
        let n = SCNNode(geometry: geo)
        n.simdTransform = a.transform
        n.renderingOrder = 5
        let og = SCNGeometry(sources: [vsrc], elements: [el])
        og.materials = [occluderMaterial]
        let o = SCNNode(geometry: og)
        o.simdTransform = a.transform
        o.renderingOrder = -10
        return Built(colour: n, occluder: o, points: pts, cells: cellCentres)
    }
}

/// Small camera frustums where stills were taken, so coverage is visible while shooting.
final class StillMarkers {
    let node = SCNNode()
    private let haptic = UIImpactFeedbackGenerator(style: .soft)
    private lazy var geometry: SCNGeometry = {
        // pyramid: apex at the camera, base 6 cm ahead (−Z), 4:3
        let a = SCNVector3(0, 0, 0)
        let w: Float = 0.025, h: Float = 0.019, z: Float = -0.06
        let c = [SCNVector3(-w, h, z), SCNVector3(w, h, z), SCNVector3(w, -h, z), SCNVector3(-w, -h, z)]
        let src = SCNGeometrySource(vertices: [a] + c)
        let idx: [UInt16] = [0, 1, 0, 2, 0, 3, 0, 4, 1, 2, 2, 3, 3, 4, 4, 1]
        let g = SCNGeometry(sources: [src], elements: [SCNGeometryElement(indices: idx, primitiveType: .line)])
        let m = SCNMaterial(); m.diffuse.contents = UIColor.systemYellow; m.lightingModel = .constant
        g.materials = [m]
        return g
    }()

    func add(_ t: simd_float4x4) {
        let n = SCNNode(geometry: geometry)
        n.simdTransform = t
        node.addChildNode(n)
        if node.childNodes.count > 400 { node.childNodes.first?.removeFromParentNode() }
        haptic.impactOccurred(intensity: 0.5)
    }

    func clear() { node.childNodes.forEach { $0.removeFromParentNode() } }
}
